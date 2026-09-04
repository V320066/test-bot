# Loader validation failures: fieldmap.csv and config.json must fail loudly,
# and the scenarios.csv columns added 2026-08-27 (name, expected_status) must
# be validated BEFORE any shipment id is burned.

$gen = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$fmDir = Join-Path $TestTmp 'fieldmaps'
New-Item -ItemType Directory -Force -Path $fmDir | Out-Null

function New-FieldMapCsv {
    param([string]$Name, [string[]]$Lines)
    $p = Join-Path $fmDir $Name
    Set-Content -Path $p -Value $Lines -Encoding ASCII
    return $p
}

It 'fieldmap loader: a missing file throws' {
    Assert-Throws { Import-HarnessFieldMap -Path (Join-Path $fmDir 'no-such.csv') } 'fieldmap not found'
}

It 'fieldmap loader: a duplicate field name throws' {
    $p = New-FieldMapCsv 'dup.csv' @('field,offset,length,justify,pad', 'A,1,4,L,', 'A,5,4,L,')
    Assert-Throws { Import-HarnessFieldMap -Path $p } 'duplicate field'
}

It 'fieldmap loader: a map with no usable rows throws' {
    $p = New-FieldMapCsv 'empty.csv' @('field,offset,length,justify,pad', ',1,4,L,', 'B,5,0,L,')
    Assert-Throws { Import-HarnessFieldMap -Path $p } 'contains no fields'
}

It 'fieldmap loader: zero-length rows are skipped, valid rows kept' {
    $p = New-FieldMapCsv 'mixed.csv' @('field,offset,length,justify,pad', 'GOOD,1,4,R,0', 'ZERO,5,0,L,')
    $m = Import-HarnessFieldMap -Path $p
    Assert-Equal 1 $m.Count 'only the usable row survives'
    Assert-True $m.ContainsKey('GOOD')
    Assert-Equal 'R' $m['GOOD'].Justify
    Assert-Equal '0' $m['GOOD'].Pad
}

It 'fieldmap loader: justify defaults to L and pad to space when the columns are absent' {
    $p = New-FieldMapCsv 'minimal.csv' @('field,offset,length', 'M,3,2')
    $m = Import-HarnessFieldMap -Path $p
    Assert-Equal 'L' $m['M'].Justify
    Assert-Equal ' ' $m['M'].Pad
}

It 'config loader: a missing file throws' {
    Assert-Throws { Import-HarnessConfig -Path (Join-Path $fmDir 'no-config.json') } 'config not found'
}

# ---- scenarios.csv new columns, exercised through the generator -----------
$hdrNew = 'scenario_id,name,description,queue,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates,expected_status'
function New-ScenarioCsv10 {
    param([string]$Name, [string[]]$Rows)
    $p = Join-Path $TestTmp $Name
    Set-Content -Path $p -Value (@($hdrNew) + $Rows) -Encoding UTF8
    return $p
}
$outRoot10 = Join-Path $TestTmp 'out-10'
$state10   = Join-Path $TestTmp 'state-10'

It 'an invalid expected_status fails the run BEFORE any id is burned' {
    $csv = New-ScenarioCsv10 'badstatus.csv' @('X1,n,a,LA,,,,,,,,MAYBE')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-badstatus' 6>$null } 'expected_status'
    Assert-True (-not (Test-Path (Join-Path $state10 'next_id.txt'))) 'no watermark written - no id burned'
}

It 'name and expected_status flow into the manifest, case-normalised' {
    $csv = New-ScenarioCsv10 'newcols.csv' @('X2,My label,a,LA,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,,present')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-newcols' 6>$null
    $m = Get-RunManifest (Join-Path $outRoot10 'run-newcols')
    Assert-Equal 'My label' $m[0].Name
    Assert-Equal 'PRESENT' $m[0].ExpectedStatus
}

It 'a scenarios.csv without the new columns still generates (old contract intact)' {
    $hdrOld = 'scenario_id,description,queue,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates'
    $p = Join-Path $TestTmp 'oldcols.csv'
    Set-Content -Path $p -Value @($hdrOld, 'X3,a,LA,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,') -Encoding UTF8
    # -Statuses pins the run to one status so this stays a test about the old
    # COLUMN contract rather than about the size of the status matrix.
    & $gen -ConfigPath $TestConfig -ScenarioCsv $p -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-oldcols' -Statuses TENDERED 6>$null
    $m = Get-RunManifest (Join-Path $outRoot10 'run-oldcols')
    Assert-Equal 2 $m.Count 'ADD + MODIFY generated'
    Assert-Equal '' (Get-RowValue $m[0] 'Name')
    Assert-Equal '' (Get-RowValue $m[0] 'ExpectedStatus')
    Assert-Equal 'ADD;MODIFY' (Get-RowValue $m[0] 'ActionSequence') 'sequence derived when the column is absent'
}

# ---- the scenario registry loader ------------------------------------------
# Header carrying every column, so a row can exercise any of them.
$hdrFull = 'scenario_id,enabled,name,description,queue,required_status,action_sequence,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates,expected_status'
function New-RegistryCsv {
    param([string]$Name, [string[]]$Rows)
    $p = Join-Path $TestTmp $Name
    Set-Content -Path $p -Value (@($hdrFull) + $Rows) -Encoding UTF8
    return $p
}
$fmReal  = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$cfgReal = Import-HarnessConfig -Path $TestConfig
function Import-Registry {
    param([string]$Path, [switch]$IncludeDisabled)
    return @(Import-HarnessScenarios -Path $Path -FieldMap $fmReal -Config $cfgReal -IncludeDisabled:$IncludeDisabled)
}

It 'the loader names the CSV row and line a bad value sits on' {
    # Two good rows first, so a row number that is merely "1" cannot pass.
    $csv = New-RegistryCsv 'rownum.csv' @(
        'R1,Y,a,d,LA,,,,,,,,,,',
        'R2,Y,a,d,LA,,,,,,,,,,',
        'R3,Y,a,d,LA,NOT_A_STATUS,,,,,,,,,')
    # Assert-Throws matches by regex, so the parentheses need escaping.
    Assert-Throws { Import-Registry $csv } 'row 3 \(line 4\)'
    Assert-Throws { Import-Registry $csv } 'applicable_statuses'
}

It 'applicable_statuses defaults to every settable status - the matrix model' {
    # EVERY scenario runs against EVERY settable status unless it says
    # otherwise, so blank means all four rather than none.
    $all = @(Get-HarnessOperationalStatuses)
    $blank = @(Import-Registry (New-RegistryCsv 'app-blank.csv' @('R1,Y,a,d,LA,,,,,,,,,,')))
    Assert-Equal $all.Count $blank[0].ApplicableStatuses.Count 'blank = all settable statuses'
    foreach ($s in $all) { Assert-True ($blank[0].ApplicableStatuses -contains $s) "missing $s" }
}

It 'a scenario unique to one status lists only that status' {
    $one = @(Import-Registry (New-RegistryCsv 'app-one.csv' @('R1,Y,a,d,LA,tendered,,,,,,,,,')))
    Assert-Equal 'TENDERED' ($one[0].ApplicableStatuses -join ';') 'case-normalised, single entry'

    $two = @(Import-Registry (New-RegistryCsv 'app-two.csv' @('R1,Y,a,d,LA,OPEN;TENDER_ACCEPTED,,,,,,,,,')))
    Assert-Equal 'OPEN;TENDER_ACCEPTED' ($two[0].ApplicableStatuses -join ';') 'a delimited subset'

    Assert-Throws { Import-Registry (New-RegistryCsv 'app-bad.csv' @('R1,Y,a,d,LA,SHIPPED,,,,,,,,,')) } 'applicable_statuses must be a'
    Assert-Throws { Import-Registry (New-RegistryCsv 'app-dup.csv' @('R1,Y,a,d,LA,OPEN;OPEN,,,,,,,,,')) } 'repeats'
}

It 'an older CSV using required_status still loads, read as a one-element list' {
    $p = Join-Path $TestTmp 'legacy-required.csv'
    Set-Content -Path $p -Encoding UTF8 -Value @(
        'scenario_id,queue,required_status,fields',
        'R1,LA,TENDERED,')
    $rows = @(Import-HarnessScenarios -Path $p -FieldMap $fmReal -Config $cfgReal)
    Assert-Equal 'TENDERED' ($rows[0].ApplicableStatuses -join ';') 'the old single value becomes a one-status list'
}

It 'enabled drops a row from the run but -IncludeDisabled still returns it' {
    $csv = New-RegistryCsv 'enabled.csv' @('R1,Y,a,d,LA,,,,,,,,,,', 'R2,N,a,d,LA,,,,,,,,,,')
    # @() around the call: a single-element array unrolls to a scalar on return,
    # and a bare PSCustomObject has no .Count in 5.1.
    $on = @(Import-Registry $csv)
    Assert-Equal 1 $on.Count 'the disabled row is dropped'
    Assert-Equal 'R1' $on[0].ScenarioId
    $all = @(Import-Registry $csv -IncludeDisabled)
    Assert-Equal 2 $all.Count 'both rows come back'
    Assert-True (-not $all[1].Enabled) 'R2 is flagged disabled'
    Assert-Throws { Import-Registry (New-RegistryCsv 'alloff.csv' @('R1,N,a,d,LA,,,,,,,,,,')) } 'no enabled scenarios'
    Assert-Throws { Import-Registry (New-RegistryCsv 'enbad.csv' @('R1,perhaps,a,d,LA,,,,,,,,,,')) } 'enabled'
}

It 'action_sequence is derived when blank and honoured when set' {
    $derived = Import-Registry (New-RegistryCsv 'seq-blank.csv' @('R1,Y,a,d,LA,,,,,,,,,,'))
    Assert-Equal 'ADD;MODIFY' ($derived[0].ActionSequence -join ';') 'blank derives ADD;MODIFY'

    $withMod2 = Import-Registry (New-RegistryCsv 'seq-mod2.csv' @('R1,Y,a,d,LA,,,,,,DESTINATION=30500,,,,'))
    Assert-Equal 'ADD;MODIFY;MODIFY2' ($withMod2[0].ActionSequence -join ';') 'modify2_fields adds MODIFY2'

    $explicit = Import-Registry (New-RegistryCsv 'seq-add.csv' @('R1,Y,a,d,LA,,ADD,,,,,,,,'))
    Assert-Equal 'ADD' ($explicit[0].ActionSequence -join ';') 'an ADD-only scenario needs no code change'

    Assert-Throws { Import-Registry (New-RegistryCsv 'seq-bad.csv' @('R1,Y,a,d,LA,,ADD;DELETE,,,,,,,,')) } 'action_sequence must be'
    Assert-Throws { Import-Registry (New-RegistryCsv 'seq-dup.csv' @('R1,Y,a,d,LA,,ADD;ADD,,,,,,,,')) } 'repeats'
    # The trap this guards: modify2_fields set but the sequence omits MODIFY2,
    # which would silently drop the second MODIFY the row asked for.
    Assert-Throws { Import-Registry (New-RegistryCsv 'seq-drop.csv' @('R1,Y,a,d,LA,,ADD;MODIFY,,,,DESTINATION=30500,,,,')) } 'silently dropped'
}

It 'an ADD-only scenario generates one message and no MODIFY' {
    $csv = New-RegistryCsv 'addonly.csv' @('X4,Y,ADD only,d,LA,TENDERED,ADD,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,,')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-addonly' 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot10 'run-addonly'))
    Assert-Equal 1 $m.Count 'exactly one message'
    Assert-Equal 'ADD' $m[0].MsgType
    Assert-Equal 'ADD' (Get-RowValue $m[0] 'ActionSequence')
}

It 'the loader rejects unknown fields and over-wide values with the row, before any id is burned' {
    $state = Join-Path $TestTmp 'state-10-noburn'
    $bad = New-RegistryCsv 'fieldbad.csv' @('R1,Y,a,d,LA,,,NOT_A_FIELD=1,,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $bad -OutRoot $outRoot10 -StateDir $state -RunId 'run-fieldbad' 6>$null } 'not in fieldmap.csv'
    $wide = New-RegistryCsv 'widebad.csv' @('R1,Y,a,d,LA,,,DESTINATION=123456,,,,,,,')
    Assert-Throws { & $gen -ConfigPath $TestConfig -ScenarioCsv $wide -OutRoot $outRoot10 -StateDir $state -RunId 'run-widebad' 6>$null } 'the field is only 5 wide'
    Assert-True (-not (Test-Path (Join-Path $state 'next_id.txt'))) 'no watermark written - no id burned'
}

It 'a token value is measured after resolution, not as raw {{TODAY+7}}' {
    # PICKUP_DATE_1 is 8 wide; the literal token is 11 chars. Measuring the
    # raw text would reject every date scenario in the shipped registry.
    $csv = New-RegistryCsv 'tokenwidth.csv' @('R1,Y,a,d,LA,,,PICKUP_DATE_1={{TODAY+7}};DELIVERY_DATE_1={{TODAY+9}},,,,,,,')
    Assert-Equal 1 (@(Import-Registry $csv)).Count 'an 11-char token fitting an 8-wide field is fine'
}

It 'status, test case id and action sequence reach the manifest' {
    $csv = New-RegistryCsv 'reqman.csv' @('X5,Y,Tendered case,d,LA,tendered,,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,,')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-reqman' 6>$null
    $m = Get-RunManifest (Join-Path $outRoot10 'run-reqman')
    Assert-Equal 'TENDERED' (Get-RowValue $m[0] 'Status')
    Assert-Equal 'X5@TENDERED' (Get-RowValue $m[0] 'TestCaseId') 'scenario_id@STATUS'
    Assert-Equal 'ADD;MODIFY' (Get-RowValue $m[0] 'ActionSequence')
}

It 'a scenario applicable to two statuses becomes two test cases with two shipments' {
    $csv = New-RegistryCsv 'twostat.csv' @('X6,Y,Two statuses,d,LA,PLANNED;TENDERED,,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,,')
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 -RunId 'run-twostat' 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot10 'run-twostat'))
    $adds = @($m | Where-Object { $_.MsgType -eq 'ADD' })
    Assert-Equal 2 $adds.Count 'one test case per applicable status'
    $ids = @($adds | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal 2 $ids.Count 'each case gets its own shipment'
    $cases = @($adds | ForEach-Object { Get-RowValue $_ 'TestCaseId' } | Sort-Object)
    Assert-Equal 'X6@PLANNED,X6@TENDERED' ($cases -join ',')
}

It 'a status the scenario is not applicable to produces no case for it' {
    $csv = New-RegistryCsv 'notapp.csv' @('X7,Y,Tendered only,d,LA,TENDERED,,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,,')
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot10 -StateDir $state10 `
            -RunId 'run-notapp' -Statuses OPEN 6>$null
    } 'none of the selected scenarios are applicable'
}

It 'the shipped scenarios.csv loads clean against the real fieldmap' {
    $rows = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv') -FieldMap $fmReal -Config $cfgReal -IncludeDisabled)
    # The count tracks the file, not a magic number: the owner trims and grows
    # the registry (5 rows since 2026-09-03). Every row must survive.
    $raw = @(Import-Csv -Path (Join-Path $RepoRoot 'scenarios.csv')).Count
    Assert-Equal $raw $rows.Count 'every shipped scenario survives validation'
    Assert-True ($rows.Count -ge 1) 'the registry is not empty'
    foreach ($r in $rows) {
        Assert-True ($r.ActionSequence.Count -ge 1) "$($r.ScenarioId) has an action sequence"
        Assert-True ($r.Name -ne '') "$($r.ScenarioId) carries a name"
        Assert-True ($r.ApplicableStatuses.Count -ge 1) "$($r.ScenarioId) has at least one applicable status"
        # The owner's decision: WM only, no BOTH.
        Assert-Equal 'WM' $r.Queue "$($r.ScenarioId) must target WM only"
    }
}
