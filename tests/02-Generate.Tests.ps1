# Generate-Payloads end to end: the full repo scenario matrix, guardrails,
# id allocation. Later files (03, 04) reuse run-A on purpose.

$gen = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))

$script:OutRootA = Join-Path $TestTmp 'out'
$script:StateA   = Join-Path $TestTmp 'state-gen'
$script:RunA     = Join-Path $script:OutRootA 'run-A'

# The shipped registry is WM-only, so a full run is the MATRIX: scenarios x
# their applicable statuses x 1 queue. Since 2026-09-06 the registry comes
# from the owner's scenarios-template.xlsx (tools/Import-ScenarioSheet.ps1):
# most rows run at all four statuses, the PDRY/RDRY rows at two, the
# MODIFY-only "ADD using MODIFY" row at PLANNED alone, and seven rows carry a
# MODIFY2. So the expected counts are DERIVED from the registry, never
# multiplied out from a scenario count.
$script:MatrixStatuses = @(Get-HarnessOperationalStatuses).Count      # 4
$script:ShippedRegistry = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv'))
$script:ShippedScenarios = $script:ShippedRegistry.Count
$script:MatrixCases    = 0
$script:MatrixMessages = 0
foreach ($s in $script:ShippedRegistry) {
    $script:MatrixCases    += $s.ApplicableStatuses.Count
    $script:MatrixMessages += $s.ApplicableStatuses.Count * $s.ActionSequence.Count
}

# Resolve one FIELD=VALUE from a shipped scenario's spec column, tokens and
# all, so a test asserts what the registry SAYS rather than a copied literal.
function Get-ShippedSpecValue {
    param([string]$ScenarioId, [string]$Column, [string]$Field)
    $row = @($script:ShippedRegistry | Where-Object { $_.ScenarioId -eq $ScenarioId })[0]
    if ($null -eq $row) { throw "scenario $ScenarioId is not in the shipped registry" }
    foreach ($pair in @(ConvertFrom-FieldSpec -Text (Get-RowValue $row.Row0 $Column))) {
        if ($pair.Field -eq $Field) { return (Resolve-HarnessTokens -Text ([string]$pair.Value) -TokenMap @{ SHIPMENT_ID = '00000000'; SCENARIO_ID = $ScenarioId }) }
    }
    throw "scenario $ScenarioId does not set $Field in $Column"
}

It 'generates the full matrix: every shipped scenario x its applicable statuses x WM' {
    # 27 same-destination rows (2026-09-06; 26 since 2026-09-29, when the
    # Load Sequence row was replaced from Sheet1 as the normal-flow group)
    # plus the different-destination rows (12 on 2026-09-07); the sheet is
    # the source, so only the first group's size is pinned and the rest is
    # read from the registry.
    $same = @($script:ShippedRegistry | Where-Object { $_.Description -like 'same destination - *' })
    Assert-Equal 24 $same.Count 'the registry holds the 24 same-destination owner-sheet scenarios (27 on 2026-09-06; S27, S23 and S22 now come from Sheet1)'
    Assert-Equal 3 @($script:ShippedRegistry | Where-Object { $_.Description -like 'normal flow*' }).Count 'three normal-flow rows (S27, S23, S22 from Sheet1, 2026-09-29)'
    Assert-True ($script:ShippedScenarios -ge 27) 'plus the different-destination rows'
    & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir $script:StateA -RunId 'run-A' 6>$null
    $m = Get-RunManifest $script:RunA
    Assert-Equal $script:MatrixMessages $m.Count 'messages: one per action of every test case'
    $caseIds = @($m | ForEach-Object { Get-RowValue $_ 'TestCaseId' } | Sort-Object -Unique)
    Assert-Equal $script:MatrixCases $caseIds.Count 'one test case per scenario x applicable status'
    $shipIds = @($m | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $script:MatrixCases $shipIds.Count 'one shipment id per test case'
    $expectedNext = 90000001 + $script:MatrixCases
    Assert-Equal ([string]$expectedNext) ((Get-Content (Join-Path $script:StateA 'next_id.txt') -Raw).Trim()) 'one id burned per test case, nothing more'
}

It 'the sheet-shaped rows land as declared: two-status rows, the MODIFY-only row, the MODIFY2 rows' {
    $m = Get-RunManifest $script:RunA
    $pdry = @($m | Where-Object { $_.ScenarioId -eq 'S17_PDRY_PICK_DELIVERY_CHANGE' } | ForEach-Object { $_.Status } | Sort-Object -Unique)
    Assert-Equal 'TENDER_ACCEPTED,TENDERED' ($pdry -join ',') 'a "Tendered, Tender Accepted" sheet row runs at exactly those two'
    $addUsingModify = @($m | Where-Object { $_.ScenarioId -eq 'S26_ADD_USING_MODIFY' })
    Assert-Equal 1 $addUsingModify.Count 'MODIFY-only at PLANNED is a single message'
    Assert-Equal 'MODIFY' $addUsingModify[0].MsgType
    Assert-Equal 'PLANNED' $addUsingModify[0].Status
    $swap = @($m | Where-Object { $_.ScenarioId -eq 'S13_SWAP_PDCN_DRY_REFER' -and $_.Status -eq 'OPEN' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD,MODIFY,MODIFY2' (@($swap | ForEach-Object { $_.MsgType }) -join ',') 'a swap row is ADD, MODIFY, MODIFY2'
}

It 'every scenario runs once per settable status, each its own test case' {
    $m = Get-RunManifest $script:RunA
    $s2 = @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.MsgType -eq 'ADD' })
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
        Assert-Equal ('S01_NON_ALC@' + $r.Status) (Get-RowValue $r 'TestCaseId')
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
    # 3 scenarios x 4 statuses = 12 cases, plus one extra id per never-added MODIFY = 16.
    Assert-Equal '90000017' ((Get-Content (Join-Path $TestTmp 'state-shapes/next_id.txt') -Raw).Trim()) '16 ids burned'
}

It 'the double-modify shape (modify2_fields) has ADD, MODIFY and MODIFY2 in sequence order' {
    $m = Get-RunManifest $script:RunShapes
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'X_DOUBLE_MODIFY' -and $_.Status -eq 'TENDERED' } |
              Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD,MODIFY,MODIFY2' (@($rows | ForEach-Object { $_.MsgType }) -join ',')
    Assert-Equal 1 (@($rows | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)).Count 'same ship id across all three'
}

It 'a third MODIFY (modify3_fields) follows MODIFY2 and stacks on it - the destination chain shape' {
    # The owner's DESTINATIONS sheet (2026-09-07): one ADD then 2 to 5
    # MODIFYs, each changing the destination again. Every MODIFYn must carry
    # its own edit on top of every earlier MODIFY's, so the payloads are read
    # back and the destination checked message by message.
    $m = Get-RunManifest $script:RunShapes
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'X_TRIPLE_MODIFY' -and $_.Status -eq 'OPEN' } |
              Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD,MODIFY,MODIFY2,MODIFY3' (@($rows | ForEach-Object { $_.MsgType }) -join ',')
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' (Get-RowValue $rows[0] 'ActionSequence')
    Assert-Equal 1 (@($rows | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)).Count 'same ship id across all four'
    $want = @{ ADD = '21200'; MODIFY = '40920'; MODIFY2 = '30500'; MODIFY3 = '13733' }
    foreach ($row in $rows) {
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunShapes $row.File)))
        Assert-Equal $want[[string]$row.MsgType] (Get-RecordField $rec $fm 'DESTINATION') "$($row.MsgType) carries its own destination"
        if ($row.MsgType -ne 'ADD') { Assert-Equal 'MODIFY' ((Get-PayloadAction -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunShapes $row.File)))).Trim()) "$($row.MsgType) is a MODIFY on the wire" }
    }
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
        # The envelope Action follows the manifest's EnvelopeAction: ADD for
        # an ADD and for a stop-add MODIFY kind (stop_add_actions - a new
        # destination arrives as an ADD in real traffic), MODIFY otherwise.
        $env = (Get-RowValue $row 'EnvelopeAction')
        if ($env -eq 'ADD') { Assert-True ($text.IndexOf('<Action>ADD   </Action>') -ge 0) "padded ADD in $($row.File)" }
        else                { Assert-True ($text.IndexOf('<Action>MODIFY</Action>') -ge 0) "MODIFY in $($row.File)" }
        if ($row.MsgType -eq 'ADD') { Assert-Equal 'ADD' $env "$($row.File): an ADD is always Action ADD" }
    }
}

It 'the shipped registry: on the DD rows the second stop is a SETUP message before the push, Action MODIFY; S27 (Sheet1, 2026-09-29) is the normal flow' {
    # 2026-09-24 (owner): a second stop sent AFTER the push to TENDERED /
    # TENDER_ACCEPTED never attached (database fact, TODO.md 2026-09-22), so
    # the DESTINATIONS rows now send it in the setup round - ADDs, settle,
    # setups, settle, push - with the sheet's Action (MODIFY, never the
    # 2026-09-14 Action ADD that dropped the loads to OPEN). S27 (FILL IN
    # HERE) adds its second destination as its LAST message, so it cannot
    # be setup: nothing would be left for the test after the push.
    $m = Get-RunManifest $script:RunA
    $s28 = @($m | Where-Object { $_.ScenarioId -eq 'S28_DD_ALCHOHOL_CHANGE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' (@($s28 | ForEach-Object { $_.MsgType }) -join ';')
    Assert-Equal 'ADD;SETUP;MODIFY;MODIFY' (@($s28 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'the stop-2 message is setup (ADD phase, before the push)'
    Assert-Equal 'ADD;MODIFY;MODIFY;MODIFY' (@($s28 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'with the sheet''s Action'
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $s28[1].File)))
    Assert-Equal '002' (Get-RecordField $rec $fm 'LOAD_SEQ_130') 'the first MODIFY is still the second stop'
    # The DD load-sequence row S39 sent EVERY MODIFY as setup from
    # 2026-09-24 ("send all modify before operational status changes") to
    # 2026-09-30 evening, when the owner moved it back to the NORMAL flow:
    # "send add then do operational status change then send all the modify
    # in modify stage after operational change phase together with other
    # modify" - ADD, push, then MODIFY (stop 2) and MODIFY2 (stop 3) in the
    # MODIFY rounds (import tool -NormalFlowOn, default '*LOAD*SEQUENCE*').
    # S27_LOAD_SEQUENCE is the owner's Sheet1 pair since 2026-09-29 (it
    # replaced the FILL IN HERE row of the same name): the NORMAL flow -
    # ADD, push, then ONE MODIFY adding stop 2 ("first send add then
    # change operational status and then send modify").
    $s27 = @($m | Where-Object { $_.ScenarioId -eq 'S27_LOAD_SEQUENCE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY' (@($s27 | ForEach-Object { $_.MsgType }) -join ';') 'S27: one ADD, one MODIFY'
    Assert-Equal 'ADD;MODIFY' (@($s27 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'S27: the stop-2 MODIFY is in the MODIFY phase, after the push - no setup'
    Assert-Equal 'ADD;MODIFY' (@($s27 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'the new stop goes as a MODIFY'
    $rec27 = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $s27[1].File)))
    Assert-Equal '002' (Get-RecordField $rec27 $fm 'LOAD_SEQ_130') 'S27: the MODIFY is the second stop'
    $s39 = @($m | Where-Object { $_.ScenarioId -eq 'S39_DD_LOAD_STOP_SEQUENCE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY;MODIFY2' (@($s39 | ForEach-Object { $_.MsgType }) -join ';') 'S39: ADD, stop 2, stop 3'
    Assert-Equal 'ADD;MODIFY;MODIFY' (@($s39 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'S39: both stops are in the MODIFY phase, after the push - no setup (owner, 2026-09-30 evening)'
    Assert-Equal 'ADD;MODIFY;MODIFY' (@($s39 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'S39: the new stops go as MODIFYs'
    $rec39 = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $s39[2].File)))
    Assert-Equal '003' (Get-RecordField $rec39 $fm 'LOAD_SEQ_130') 'S39: MODIFY2 is the third stop'
    $setups = @($m | Where-Object { (Get-RowValue $_ 'Phase') -eq 'SETUP' })
    Assert-True ($setups.Count -gt 0) 'the DD rows have setup messages'
    Assert-Equal 0 @($setups | Where-Object { $_.ScenarioId -notlike 'S*_DD_*' }).Count 'only DD rows carry a setup message'
    Assert-Equal 0 @($setups | Where-Object { $_.ScenarioId -like '*LOAD*SEQUENCE*' }).Count 'no load-sequence row is setup any more (S27 since 2026-09-29, S39 since 2026-09-30 evening)'
    Assert-Equal 0 @($setups | Where-Object { $_.MsgType -ne 'MODIFY' }).Count 'the setup message is always the first MODIFY (the second stop)'
    Assert-Equal 0 @($m | Where-Object { $_.MsgType -ne 'ADD' -and (Get-RowValue $_ 'EnvelopeAction') -eq 'ADD' }).Count 'no MODIFY kind travels as an ADD'
}

$script:RunSetup = Join-Path $script:OutRootA 'run-setup'
It 'stop-add and setup messages land in the manifest: Phase and EnvelopeAction follow the registry columns (fixture)' {
    # The mechanism stays, switched on per row by setup_actions /
    # stop_add_actions; it is proven from a fixture now that the shipped
    # registry no longer uses it.
    & $gen -ConfigPath $TestConfig -ScenarioCsv (Join-Path $RepoRoot 'tests/fixtures/scenarios-setup.csv') `
        -OutRoot $script:OutRootA -StateDir (Join-Path $TestTmp 'state-setup') -RunId 'run-setup' 6>$null
    $m = Get-RunManifest $script:RunSetup
    $x1 = @($m | Where-Object { $_.ScenarioId -eq 'X_SETUP_STOP2' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY;MODIFY2' (@($x1 | ForEach-Object { $_.MsgType }) -join ';')
    Assert-Equal 'ADD;SETUP;MODIFY' (@($x1 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'the stop-2 message is SETUP'
    Assert-Equal 'ADD;ADD;MODIFY' (@($x1 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'and travels as an ADD'
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunSetup $x1[1].File)))
    Assert-Equal '002' (Get-RecordField $rec $fm 'LOAD_SEQ_130') 'the setup message is the second stop'
    $x2 = @($m | Where-Object { $_.ScenarioId -eq 'X_STOPADD_TEST' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY;MODIFY' (@($x2 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'adding the destination IS the test - no setup'
    Assert-Equal 'ADD;MODIFY;ADD' (@($x2 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'but the new stop goes as an ADD'
    # Every MODIFY setup (2026-09-24, the load-sequence shape): no MODIFY phase.
    $x4 = @($m | Where-Object { $_.ScenarioId -eq 'X_SETUP_ALL' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY;MODIFY2' (@($x4 | ForEach-Object { $_.MsgType }) -join ';')
    Assert-Equal 'ADD;SETUP;SETUP' (@($x4 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';') 'stop 2 and stop 3 are both setup'
    Assert-Equal 'ADD;MODIFY;MODIFY' (@($x4 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';') 'with the sheet''s Action'
    $x3 = @($m | Where-Object { $_.ScenarioId -eq 'X_PLAIN' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 'ADD;MODIFY' (@($x3 | ForEach-Object { Get-RowValue $_ 'Phase' }) -join ';')
    Assert-Equal 'ADD;MODIFY' (@($x3 | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';')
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
    # The owner's Non Alc payload picks up and delivers on ONE day (same-day
    # delivery is real traffic), so the delivery expectation is read from the
    # registry rather than assumed to be pickup + n.
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    Assert-Equal ((Get-Date).Date.ToString('yyyyMMdd')) (Get-RecordField $rec $fm 'PICKUP_DATE_1') 'pickup TODAY (owner rule)'
    Assert-Equal $baseline.Substring(56, 6) $rec.Substring(56, 6) 'HHMMSS after pickup untouched'
    Assert-Equal (Get-ShippedSpecValue 'S01_NON_ALC' 'fields' 'DELIVERY_DATE_1') (Get-RecordField $rec $fm 'DELIVERY_DATE_1') 'delivery as the registry says'
}

It 'DATE_197 (the pull date) is derived from the pickup date on every message, and moves only when the pickup moves' {
    # Owner rule 2026-09-03: the standalone 8-char date must ALWAYS match the
    # pickup date. So it is today on an ADD picking up today, the same on the
    # MODIFY, and different only on the date-change scenario.
    $m = Get-RunManifest $script:RunA
    foreach ($row in @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.Status -eq 'TENDERED' })) {
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
        Assert-Equal (Get-RecordField $rec $fm 'PICKUP_DATE_1') (Get-RecordField $rec $fm 'DATE_197') "$($row.MsgType): DATE_197 = pickup"
        Assert-True (@($row.AppliedFields -split ';') -contains 'DATE_197') "$($row.MsgType): the derived write is declared for Test-Payload"
    }
    $dc = @($m | Where-Object { $_.ScenarioId -eq 'S02_PICKUP_DELIVERY' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    $addRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $dc[0].File)))
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $dc[1].File)))
    Assert-Equal (Get-RecordField $addRec $fm 'PICKUP_DATE_1') (Get-RecordField $addRec $fm 'DATE_197') 'ADD follows its pickup'
    Assert-Equal (Get-RecordField $modRec $fm 'PICKUP_DATE_1') (Get-RecordField $modRec $fm 'DATE_197') 'MODIFY follows ITS pickup'
    Assert-True ((Get-RecordField $addRec $fm 'DATE_197') -ne (Get-RecordField $modRec $fm 'DATE_197')) 'and the date-change scenario moves it'
}

It 'every ADD picks up TODAY and delivers TODAY+7 - the owner date policy, whatever the sheet payload carried' {
    # Owner rule 2026-09-06: dates are never copied from the sheet.
    $m = Get-RunManifest $script:RunA
    $today = ConvertTo-HarnessDate -Date (Get-Date).Date
    $week  = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(7)
    foreach ($row in @($m | Where-Object { $_.MsgType -eq 'ADD' -and $_.Status -eq 'TENDERED' })) {
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
        Assert-Equal $today $rec.Substring(48, 8) "$($row.ScenarioId): pickup earliest today"
        Assert-Equal $today $rec.Substring(62, 8) "$($row.ScenarioId): pickup latest today"
        Assert-Equal $week  $rec.Substring(76, 8) "$($row.ScenarioId): delivery earliest today+7"
        Assert-Equal $week  $rec.Substring(90, 8) "$($row.ScenarioId): delivery latest today+7"
        Assert-Equal $today (Get-RecordField $rec $fm 'DATE_197') "$($row.ScenarioId): pull date = pickup"
    }
}

It 'only the pull-date and date-and-time rows move dates on a MODIFY; every other MODIFY keeps the ADD dates' {
    # S07 and S27 carried date moves in the sheet; the owner said those are
    # not date test cases, so the tool drops them.
    $m = Get-RunManifest $script:RunA
    $movers = @()
    foreach ($row in @($m | Where-Object { $_.MsgType -ne 'ADD' -and $_.Status -eq 'TENDERED' })) {
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
        $today = ConvertTo-HarnessDate -Date (Get-Date).Date
        if ($rec.Substring(48, 8) -ne $today) { $movers += $row.ScenarioId }
    }
    $movers = @($movers | Sort-Object -Unique)
    Assert-Equal 'S02_PICKUP_DELIVERY,S03_PULL_DATE,S17_PDRY_PICK_DELIVERY_CHANGE,S18_RDRY_PICK_DELIVERY_CHANGE,S19_PDRY_PULL_DATE,S20_RDRY_PULL_DATE,S31_DD_DATE_AND_TIME,S32_DD_PULL_DATE' ($movers -join ',') 'exactly the date test cases move the pickup'
}

It 'the pull-date scenario moves ONLY the two pickup DATES +2 days on its MODIFY; times and delivery stamps are byte-identical to the ADD' {
    # Owner rule 2026-09-06 for pull-date rows: "change the first dates and
    # only that". The pull date (DATE_197) follows the pickup. Expected values
    # are read from the registry.
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S03_PULL_DATE' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal 2 $rows.Count
    $addRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[0].File)))
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[1].File)))
    $today = ConvertTo-HarnessDate -Date (Get-Date).Date
    $moved = Get-ShippedSpecValue 'S03_PULL_DATE' 'modify_fields' 'PICKUP_DATE_1'
    Assert-Equal (ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(2)) $moved 'pickup moves +2 days'
    Assert-True ((Get-RowValue (@($script:ShippedRegistry | Where-Object { $_.ScenarioId -eq 'S03_PULL_DATE' })[0].Row0) 'modify_fields') -notmatch '_TIME_') 'the registry touches no time on a pull-date MODIFY'
    Assert-Equal ($today + $baseline.Substring(56, 6)) $addRec.Substring(48, 14) 'ADD pickup earliest: today at the record time'
    Assert-Equal ($moved + $addRec.Substring(56, 6)) $modRec.Substring(48, 14) 'MODIFY pickup earliest: date moved, time as the ADD'
    Assert-Equal ($moved + $addRec.Substring(70, 6)) $modRec.Substring(62, 14) 'MODIFY pickup latest: date moved, time as the ADD'
    Assert-Equal $addRec.Substring(76, 28) $modRec.Substring(76, 28) 'both delivery stamps untouched by the MODIFY'
    Assert-Equal $today (Get-RecordField $addRec $fm 'DATE_197') 'pull date = pickup on the ADD'
    # Every real pull-date MODIFY in payloads/raw leaves DATE_197 where the
    # ADD put it while the pickup pair moves (2026-09-14), so the registry
    # pins it and the derivation does not move it.
    Assert-Equal $today (Get-RecordField $modRec $fm 'DATE_197') 'the pull date stays at the ADD value on a pull-date MODIFY'
    Assert-Equal $addRec.Length $modRec.Length 'width unchanged'
}

It 'the pickup/delivery date-and-time scenario moves both pairs +2 days and sets the times on its MODIFY' {
    # Owner rule 2026-09-06 for date-and-time rows: pickup today+2 at 12:00,
    # delivery today+9 at 06:00 / 06:01. Read back from the registry.
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S02_PICKUP_DELIVERY' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[1].File)))
    $p = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(2); $d = ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(9)
    Assert-Equal $p (Get-ShippedSpecValue 'S02_PICKUP_DELIVERY' 'modify_fields' 'PICKUP_DATE_1') 'registry: pickup +2'
    Assert-Equal $d (Get-ShippedSpecValue 'S02_PICKUP_DELIVERY' 'modify_fields' 'DELIVERY_DATE_1') 'registry: delivery +2 (today+9)'
    foreach ($x in @(@('PICKUP_DATE_1', 'PICKUP_TIME_1', 48), @('PICKUP_DATE_2', 'PICKUP_TIME_2', 62), @('DELIVERY_DATE_1', 'DELIVERY_TIME_1', 76), @('DELIVERY_DATE_2', 'DELIVERY_TIME_2', 90))) {
        $want = (Get-ShippedSpecValue 'S02_PICKUP_DELIVERY' 'modify_fields' $x[0]) + (Get-ShippedSpecValue 'S02_PICKUP_DELIVERY' 'modify_fields' $x[1])
        Assert-Equal $want $modRec.Substring($x[2], 14) "$($x[0]) stamp as the registry says"
    }
    Assert-Equal ($p + '120000') $modRec.Substring(48, 14) 'pickup earliest today+2 12:00'
    Assert-Equal ($d + '060100') $modRec.Substring(90, 14) 'delivery latest today+9 06:01'
    Assert-Equal $p (Get-RecordField $modRec $fm 'DATE_197') 'pull date follows the pickup'
}

It 'the four stamps are pickup-pickup-delivery-delivery, so pickup dates land at 49 and 63 and delivery at 77 and 91' {
    # The map had 63 and 77 mislabelled until 2026-09-03, which put the
    # delivery date into the pickup-latest slot on every generated payload.
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.MsgType -eq 'ADD' })[0]
    $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $row.File)))
    $p = (Get-Date).Date.ToString('yyyyMMdd'); $d = Get-ShippedSpecValue 'S01_NON_ALC' 'fields' 'DELIVERY_DATE_1'
    Assert-Equal $p $rec.Substring(48, 8) 'offset 49: pickup earliest'
    Assert-Equal $p $rec.Substring(62, 8) 'offset 63: pickup latest'
    Assert-Equal $d $rec.Substring(76, 8) 'offset 77: delivery earliest'
    Assert-Equal $d $rec.Substring(90, 8) 'offset 91: delivery latest'
    Assert-Equal $baseline.Substring(56, 6) $rec.Substring(56, 6) 'pickup time untouched when no scenario sets it'
}

It 'a whole PDCN slot can be set from the registry, including a BLANK slot whose leading spaces are data' {
    # The sheet rows delete legs by writing the empty-slot shape (9 spaces,
    # zeros, a space). ConvertFrom-FieldSpec keeps everything after the '=',
    # so the leading spaces survive the CSV and the slot is exact.
    $m = Get-RunManifest $script:RunA
    $rows = @($m | Where-Object { $_.ScenarioId -eq 'S12_DELETE_DRY_LEGS_COMM_DRYDRAUGHT' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    $addRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[0].File)))
    $modRec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $script:RunA $rows[1].File)))
    $want = (Get-ShippedSpecValue 'S12_DELETE_DRY_LEGS_COMM_DRYDRAUGHT' 'modify_fields' 'PDCN3_SLOT').PadRight(31)
    Assert-Equal 31 $want.Length 'a slot is 31 wide'
    Assert-Match $want '^\s{9}0{12}\.0{8}\s$' 'the registry value is the empty-slot shape'
    Assert-Equal $want (Get-RecordField $modRec $fm 'PDCN3_SLOT') 'MODIFY leg 3 blanked exactly'
    Assert-True ((Get-RecordField $addRec $fm 'PDCN3_SLOT') -ne $want) 'the ADD still had the leg'
}

It 'AppliedFields lists exactly what was written (defaults + scenario)' {
    $m = Get-RunManifest $script:RunA
    $row = @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.MsgType -eq 'MODIFY' })[0]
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
    $s1 = @($m | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.Status -eq 'TENDERED' } | Sort-Object { [int]$_.Seq })
    Assert-Equal '0' $s1[0].DelayAfterSeconds 'test config gap 0 after ADD'
    Assert-Equal '0' $s1[1].DelayAfterSeconds 'scenario gap 0 after last'
}
