# Generate-Payloads end to end: the full repo scenario matrix, guardrails,
# id allocation. Later files (03, 04) reuse run-A on purpose.

$gen = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))

$script:OutRootA = Join-Path $TestTmp 'out'
$script:StateA   = Join-Path $TestTmp 'state-gen'
$script:RunA     = Join-Path $script:OutRootA 'run-A'

# The shipped registry is WM-only and every scenario is applicable to all four
# settable statuses, so a full run is the MATRIX: scenarios x 4 statuses x 1
# queue. Every shipped scenario sends ADD+MODIFY. The count is read from the
# registry rather than hard-coded: the owner trims and grows it (2026-09-03:
# baseline, never-added and double-modify were removed, leaving 5).
$script:MatrixStatuses = @(Get-HarnessOperationalStatuses).Count      # 4
$script:ShippedScenarios = @(Import-Csv -Path (Join-Path $RepoRoot 'scenarios.csv') | Where-Object { (Get-RowValue $_ 'enabled') -ne 'N' }).Count
$script:MatrixCases    = $script:ShippedScenarios * $script:MatrixStatuses

It 'generates the full matrix: every shipped scenario x 4 statuses x WM' {
    Assert-Equal 6 $script:ShippedScenarios 'the registry holds 6 scenarios (owner, 2026-09-03: 5 kept + the pull-date change)'
    & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-A' 6>$null
    $m = Get-RunManifest $script:RunA
    Assert-Equal ($script:MatrixCases * 2) $m.Count 'messages: ADD + MODIFY per test case'
    $addIds = @($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $script:MatrixCases $addIds.Count 'one ADD id per test case'
    $expectedNext = 90000001 + $script:MatrixCases
    Assert-Equal ([string]$expectedNext) ((Get-Content (Join-Path $script:StateA 'next_id.txt') -Raw).Trim()) 'one id burned per test case, nothing more'
}

It 'every scenario runs once per settable status, each its own test case' {
    $m = Get-RunManifest $script:RunA
    $s2 = @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.MsgType -eq 'ADD' })
    Assert-Equal $script:MatrixStatuses $s2.Count 'one ADD per status'
    $sts = @($s2 | ForEach-Object { $_.Status } | Sort-Object -Unique)
    Assert-Equal $script:MatrixStatuses $sts.Count 'all four statuses, no repeats'
    foreach ($want in (Get-HarnessOperationalStatuses)) { Assert-True ($sts -contains $want) "missing $want" }
    # Each scenario x status pair gets its OWN shipment - that is what makes
    # them separate test cases rather than one case reused.
    $ids = @($s2 | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $script:MatrixStatuses $ids.Count 'a distinct shipment id per status'
    # And the case id names both halves.
    foreach ($r in $s2) {
        Assert-Equal ('S02_NONALC_FLIP@' + $r.Status) (Get-RowValue $r 'TestCaseId')
    }
}

It 'the registry targets WM only - the LA side is deliberately not sent' {
    $m = Get-RunManifest $script:RunA
    $queues = @($m | ForEach-Object { $_.Queue } | Sort-Object -Unique)
    Assert-Equal 'PCS.WM.I2.PAYLOAD' ($queues -join ',') 'WM only'
}

# The never-added and double-MODIFY SHAPES are still supported by the
# generator even though the owner removed those scenarios from the shipped
# registry (2026-09-03). They are proven from a fixture so the registry can be
# edited freely without losing the coverage.
$script:RunShapes = Join-Path $script:OutRootA 'run-shapes'
It 'the never-added shape (modify_ship_id=NEW) gives its MODIFY a different, freshly allocated id' {
    & $gen -ConfigPath $TestConfig -ScenarioCsv (Join-Path $RepoRoot 'tests/fixtures/scenarios-shapes.csv') `
        -OutRoot $script:OutRootA -StateDir (Join-Path $TestTmp 'state-shapes') -RunId 'run-shapes' 6>$null
    $m = Get-RunManifest $script:RunShapes
    foreach ($st in (Get-HarnessOperationalStatuses)) {
        $add = @($m | Where-Object { $_.ScenarioId -eq 'X_NEVER_ADDED' -and $_.Status -eq $st -and $_.MsgType -eq 'ADD' })[0]
        $mod = @($m | Where-Object { $_.ScenarioId -eq 'X_NEVER_ADDED' -and $_.Status -eq $st -and $_.MsgType -eq 'MODIFY' })[0]
        Assert-True ($add.LegacyShipNum -ne $mod.LegacyShipNum) "modify id differs at $st"
        Assert-Match $mod.LegacyShipNum '^\d{8}$'
    }
    # 2 scenarios x 4 statuses = 8 cases, plus one extra id per never-added MODIFY = 12.
    Assert-Equal '90000013' ((Get-Content (Join-Path $TestTmp 'state-shapes/next_id.txt') -Raw).Trim()) '12 ids burned'
}

It 'the double-modify shape (modify2_fields) has ADD, MODIFY and MODIFY2 in sequence order' {
    $m = Get-RunManifest $script:RunShapes
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'X_DOUBLE_MODIFY' -and $_.Status -eq 'TENDERED' } |
              Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD,MODIFY,MODIFY2' (@($rows | ForEach-Object { $_.MsgType }) -join ',')
    Assert-Equal 1 (@($rows | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)).Count 'same ship id across all three'
}

It 'a BOTH scenario still lands once per queue - the code path is intact' {
    # The shipped registry is WM-only by owner decision, but BOTH is still
    # supported, so it keeps its own fixture rather than losing coverage.
    $p = Join-Path $TestTmp 'both-queues.csv'
    Set-Content -Path $p -Encoding UTF8 -Value @(
        'scenario_id,queue,applicable_statuses,fields',
        'B1,BOTH,TENDERED,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}}')
    & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir $script:StateA `
        -ScenarioCsv $p -RunId 'run-both' 6>$null
    $m = @(Get-RunManifest (Join-Path $script:OutRootA 'run-both') | Where-Object { $_.MsgType -eq 'ADD' })
    Assert-Equal 2 $m.Count 'one ADD per side'
    Assert-True ($m[0].Queue -ne $m[1].Queue) 'different queues'
    Assert-True ($m[0].LegacyShipNum -ne $m[1].LegacyShipNum) 'different ids per side'
}

It 'every payload file exists with clean bytes and the right Action' {
    $m = Get-RunManifest $script:RunA
    foreach ($row in $m) {
        $p = Join-Path $script:RunA $row.File
        Assert-True (Test-Path $p) "missing $($row.File)"
        Assert-Equal 0 (@(Test-PayloadFileBytes -Path $p)).Count "bytes of $($row.File)"
        $text = [System.IO.File]::ReadAllText($p)
        if ($row.MsgType -eq 'ADD') { Assert-True ($text.IndexOf('<Action>ADD   </Action>') -ge 0) "padded ADD in $($row.File)" }
        else                        { Assert-True ($text.IndexOf('<Action>MODIFY</Action>') -ge 0) "MODIFY in $($row.File)" }
    }
}

It 'records carry the manifest ship number at both offsets, length 3341' {
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    Assert-Equal 3341 $rec.Length
    Assert-Equal $row.LegacyShipNum (Get-RecordField $rec $fm 'SHIP_NUM_A')
    Assert-Equal $row.LegacyShipNum (Get-RecordField $rec $fm 'SHIP_NUM_B')
}

It 'dates were stamped only in the YYYYMMDD window - HHMMSS preserved from baseline' {
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    Assert-Equal ((Get-Date).Date.ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'PICKUP_DATE_1') 'pickup TODAY (owner rule)'
    Assert-Equal $baseline.Substring(56, 6) $rec.Substring(56, 6) 'HHMMSS after pickup untouched'
    Assert-Equal ((Get-Date).Date.AddDays(9).ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'DELIVERY_DATE_1') 'TODAY+9'
}

It 'DATE_197 (the pull date) is derived from the pickup date on every message, and moves only when the pickup moves' {
    # Owner rule 2026-09-03: the standalone 8-char date must ALWAYS match the
    # pickup date. So it is today on an ADD picking up today, the same on the
    # MODIFY, and different only on the date-change scenario.
    $m = Get-RunManifest $script:RunA
    foreach ($row in @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.Status -eq 'TENDERED' })) {
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
        Assert-Equal (Get-RecordField $rec $fm 'PICKUP_DATE_1') (Get-RecordField $rec $fm 'DATE_197') "$($row.MsgType): DATE_197 = pickup"
        Assert-True (@($row.AppliedFields -split ';') -contains 'DATE_197') "$($row.MsgType): the derived write is declared for Test-Payload"
    }
    $dc = @($m | Where-Object { $_.ScenarioId -eq 'S05_DATE_CHANGE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    $addRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $dc[0].File)))
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $dc[1].File)))
    Assert-Equal (Get-RecordField $addRec $fm 'PICKUP_DATE_1') (Get-RecordField $addRec $fm 'DATE_197') 'ADD follows its pickup'
    Assert-Equal (Get-RecordField $modRec $fm 'PICKUP_DATE_1') (Get-RecordField $modRec $fm 'DATE_197') 'MODIFY follows ITS pickup'
    Assert-True ((Get-RecordField $addRec $fm 'DATE_197') -ne (Get-RecordField $modRec $fm 'DATE_197')) 'and the date-change scenario moves it'
}

It 'the pull-date scenario moves ONLY the pickup pair on its MODIFY; the delivery stamps are byte-identical to the ADD' {
    # prompt.md SCENARIO 2. The pull date (DATE_197) follows the pickup.
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S07_PULL_DATE_CHANGE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 2 $rows.Count
    $addRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[0].File)))
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[1].File)))
    $today = ConvertTo-HarnessDate -Date (Get-Date).Date
    $tomorrow = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(1)
    Assert-Equal ($today + $baseline.Substring(56, 6)) $addRec.Substring(48, 14) 'ADD pickup earliest: today at the record time'
    Assert-Equal ($tomorrow + '110000') $modRec.Substring(48, 14) 'MODIFY pickup earliest: tomorrow 11:00'
    Assert-Equal ($tomorrow + '110000') $modRec.Substring(62, 14) 'MODIFY pickup latest: tomorrow 11:00'
    Assert-Equal $addRec.Substring(76, 28) $modRec.Substring(76, 28) 'both delivery stamps untouched by the MODIFY'
    Assert-Equal $today (Get-RecordField $addRec $fm 'DATE_197') 'pull date = pickup on the ADD'
    Assert-Equal $tomorrow (Get-RecordField $modRec $fm 'DATE_197') 'pull date follows the moved pickup on the MODIFY'
    Assert-Equal $addRec.Length $modRec.Length 'width unchanged'
}

It 'the date/time-change scenario moves both pairs, dates AND times, on its MODIFY' {
    # prompt.md SCENARIO 1.
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S05_DATE_CHANGE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[1].File)))
    $p = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(2); $d = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(11)
    Assert-Equal ($p + '120000') $modRec.Substring(48, 14) 'pickup earliest'
    Assert-Equal ($p + '120000') $modRec.Substring(62, 14) 'pickup latest'
    Assert-Equal ($d + '060000') $modRec.Substring(76, 14) 'delivery earliest'
    Assert-Equal ($d + '060100') $modRec.Substring(90, 14) 'delivery latest'
    Assert-Equal $p (Get-RecordField $modRec $fm 'DATE_197') 'pull date follows the pickup'
}

It 'the four stamps are pickup-pickup-delivery-delivery, so pickup dates land at 49 and 63 and delivery at 77 and 91' {
    # The map had 63 and 77 mislabelled until 2026-09-03, which put the
    # delivery date into the pickup-latest slot on every generated payload.
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    $p = (Get-Date).Date.ToString('yyyyMMdd'); $d = (Get-Date).Date.AddDays(9).ToString('yyyyMMdd')
    Assert-Equal $p $rec.Substring(48, 8) 'offset 49: pickup earliest'
    Assert-Equal $p $rec.Substring(62, 8) 'offset 63: pickup latest'
    Assert-Equal $d $rec.Substring(76, 8) 'offset 77: delivery earliest'
    Assert-Equal $d $rec.Substring(90, 8) 'offset 91: delivery latest'
    Assert-Equal $baseline.Substring(56, 6) $rec.Substring(56, 6) 'pickup time untouched when no scenario sets it'
}

It 'AppliedFields lists exactly what was written (defaults + scenario)' {
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.MsgType -eq 'MODIFY' })[0]
    $f = @($row.AppliedFields -split ';')
    foreach ($x in @('SHIP_NUM_A','SHIP_NUM_B','NON_ALC_FLAG','PICKUP_DATE_1')) {
        Assert-True ($f -contains $x) "AppliedFields missing $x"
    }
}

It 'a second run with the same RunId refuses to overwrite the manifest' {
    Assert-Throws { & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-A' 6>$null } 'already has a manifest'
}

# ---- guardrail failures, each from a crafted csv --------------------------
$hdr = 'scenario_id,description,queue,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates'
function New-ScenarioCsv {
    # These fixtures each probe ONE guardrail, so they are pinned to a single
    # status: without it every row would fan out across the whole matrix and
    # the message counts here would be about the matrix rather than the
    # guardrail. The matrix itself is covered by the run-A tests above.
    param([string]$Name, [string[]]$Rows, [string]$Status = 'TENDERED')
    $p = Join-Path $TestTmp $Name
    $pinned = @()
    foreach ($r in $Rows) { $pinned += ($r + ',' + $Status) }
    Set-Content -Path $p -Value (@($hdr + ',applicable_statuses') + $pinned) -Encoding UTF8
    return $p
}

It 'duplicate scenario_id fails the run (guardrail 5)' {
    $csv = New-ScenarioCsv 'dup.csv' @('D1,a,LA,,,,,,,', 'D1,b,LA,,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-dup' 6>$null } 'duplicate scenario_id'
}

It 'an unknown field name fails the run (guardrail 4)' {
    $csv = New-ScenarioCsv 'unknown.csv' @('U1,a,LA,NOT_A_FIELD=1,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-unknown' 6>$null } 'not in fieldmap'
}

It 'an unresolved token fails the run (guardrail 3)' {
    $csv = New-ScenarioCsv 'token.csv' @('T1,a,LA,SECOND_NUM={{NOPE}},,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-token' 6>$null } 'Unresolved token'
}

It 'a too-long value throws rather than truncating (guardrail 2)' {
    $csv = New-ScenarioCsv 'long.csv' @('L1,a,LA,DESTINATION=123456,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-long' 6>$null } 'but the field is only 5 wide'
}

It 'a past date fails the run unless allow_invalid_dates=Y' {
    $csv = New-ScenarioCsv 'past.csv' @('P1,a,LA,PICKUP_DATE_1=20200101,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-past' 6>$null } 'is in the past'
    $csv2 = New-ScenarioCsv 'past-ok.csv' @('P2,a,LA,PICKUP_DATE_1=20200101,,,,,,Y')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv2 -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-past-ok' 6>$null
    Assert-Equal 2 (Get-RunManifest (Join-Path $script:OutRootA 'run-past-ok')).Count 'generated with warning'
}

It 'a bad modify_ship_id or delay_seconds fails fast' {
    $csv = New-ScenarioCsv 'badship.csv' @('B1,a,LA,,,,,'+'12345,,')   # 5 digits
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-badship' 6>$null } 'modify_ship_id'
    $csv2 = New-ScenarioCsv 'baddelay.csv' @('B2,a,LA,,,,,,x,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv2 -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-baddelay' 6>$null } 'delay_seconds'
}

It 'an unknown queue label fails fast' {
    $csv = New-ScenarioCsv 'badq.csv' @('Q1,a,NOPE,,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-badq' 6>$null } 'Unknown queue'
}

It 'the id pool is consumed before the watermark' {
    $sd = Join-Path $TestTmp 'state-pool'
    New-Item -ItemType Directory -Force -Path $sd | Out-Null
    Set-Content -Path (Join-Path $sd 'id-pool.txt') -Value "66000001`n66000002`n66000003" -Encoding ASCII
    $csv = New-ScenarioCsv 'pool.csv' @('POOL1,a,LA,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $sd -RunId 'run-pool' 6>$null
    $m = Get-RunManifest (Join-Path $script:OutRootA 'run-pool')
    Assert-Equal '66000001' $m[0].LegacyShipNum 'pool id used'
    $left = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 2 $left.Count 'pool shrank by one'
}

It 'an explicit DATE_197 in a scenario overrides the derivation, and time fields are settable and validated' {
    $csv = New-ScenarioCsv 'derived.csv' @(
        'D1,explicit,WM,PICKUP_DATE_1={{TODAY}};PICKUP_DATE_2={{TODAY}};DELIVERY_DATE_1={{TODAY+2}};DELIVERY_DATE_2={{TODAY+2}};DATE_197={{TODAY-1}};PICKUP_TIME_1=100000;PICKUP_TIME_2=100000;DELIVERY_TIME_1=040000;DELIVERY_TIME_2=040100,,,,,,')
    $out = Join-Path $TestTmp 'out-derived'
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $out -StateDir (Join-Path $TestTmp 'state-derived') -RunId 'run-derived' -Statuses TENDERED 6>$null
    $m = Get-RunManifest (Join-Path $out 'run-derived')
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path (Join-Path $out 'run-derived') $m[0].File)))
    Assert-Equal ((Get-Date).Date.ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'PICKUP_DATE_1') 'pickup TODAY is allowed - today is not the past'
    Assert-Equal ((Get-Date).Date.AddDays(-1).ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'DATE_197') 'explicit value wins over the derivation'
    Assert-Equal '100000' $rec.Substring(56, 6) 'pickup time written'
    Assert-Equal '040100' $rec.Substring(98, 6) 'delivery latest time written'
    $bad = New-ScenarioCsv 'badtime.csv' @('D2,bad time,WM,PICKUP_DATE_1={{TODAY}};DELIVERY_DATE_1={{TODAY+2}};PICKUP_TIME_1=250000,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $bad -OutRoot $out -StateDir (Join-Path $TestTmp 'state-derived') -RunId 'run-badtime' -Statuses TENDERED 6>$null } 'valid HHMMSS'
}

It 'delay columns land in the manifest (ADD gap vs scenario gap)' {
    $m = Get-RunManifest $script:RunA
    $s1 = @($m | Where-Object { $_.ScenarioId -eq 'S02_NONALC_FLIP' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal '0' $s1[0].DelayAfterSeconds 'test config gap 0 after ADD'
    Assert-Equal '0' $s1[1].DelayAfterSeconds 'scenario gap 0 after last'
}
