# Generate-Payloads end to end: the full repo scenario matrix, guardrails,
# id allocation. Later files (03, 04) reuse run-A on purpose.

$gen = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))

$script:OutRootA = Join-Path $TestTmp 'out'
$script:StateA   = Join-Path $TestTmp 'state-gen'
$script:RunA     = Join-Path $script:OutRootA 'run-A'

# The shipped registry is WM-only and every scenario is applicable to all four
# settable statuses, so a full run is the MATRIX: 8 scenarios x 4 statuses x 1
# queue = 32 test cases. Seven scenarios send ADD+MODIFY, S08 sends a second
# MODIFY: 7x4x2 + 1x4x3 = 68 messages. S07 allocates a second id per case.
$script:MatrixStatuses = @(Get-HarnessOperationalStatuses).Count      # 4
$script:MatrixCases    = 8 * $script:MatrixStatuses                  # 32

It 'generates the full matrix: 8 scenarios x 4 statuses x WM' {
    & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-A' 6>$null
    $m = Get-RunManifest $script:RunA
    Assert-Equal 68 $m.Count 'messages (7x4x2 + 1x4x3)'
    $addIds = @($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $script:MatrixCases $addIds.Count 'one ADD id per test case'
    # 32 cases + one extra for each of S07's four never-added MODIFYs = 36.
    Assert-Equal '90000037' ((Get-Content (Join-Path $script:StateA 'next_id.txt') -Raw).Trim()) '36 ids burned'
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

It 'the never-added scenario gives its MODIFY a different, freshly allocated id' {
    $m = Get-RunManifest $script:RunA
    foreach ($st in (Get-HarnessOperationalStatuses)) {
        $add = @($m | Where-Object { $_.ScenarioId -eq 'S07_NEVER_ADDED' -and $_.Status -eq $st -and $_.MsgType -eq 'ADD' })[0]
        $mod = @($m | Where-Object { $_.ScenarioId -eq 'S07_NEVER_ADDED' -and $_.Status -eq $st -and $_.MsgType -eq 'MODIFY' })[0]
        Assert-True ($add.LegacyShipNum -ne $mod.LegacyShipNum) "modify id differs at $st"
        Assert-Match $mod.LegacyShipNum '^\d{8}$'
    }
}

It 'the double-modify scenario has ADD, MODIFY and MODIFY2 in sequence order' {
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S08_DOUBLE_MODIFY' -and $_.Status -eq 'TENDERED' } |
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
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S01_BASELINE' -and $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    Assert-Equal ((Get-Date).Date.AddDays(7).ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'PICKUP_DATE_1') 'TODAY+7'
    Assert-Equal $baseline.Substring(56, 6) $rec.Substring(56, 6) 'HHMMSS after pickup untouched'
    Assert-Equal ((Get-Date).Date.AddDays(9).ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'DELIVERY_DATE_1') 'TODAY+9'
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
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-past' 6>$null } 'not in the future'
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

It 'delay columns land in the manifest (ADD gap vs scenario gap)' {
    $m = Get-RunManifest $script:RunA
    $s1 = @($m | Where-Object { $_.ScenarioId -eq 'S01_BASELINE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal '0' $s1[0].DelayAfterSeconds 'test config gap 0 after ADD'
    Assert-Equal '0' $s1[1].DelayAfterSeconds 'scenario gap 0 after last'
}
