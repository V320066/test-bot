# PERFORMANCE RUNS ON EXISTING SHIPMENTS, AND THE EDI FLOWS (owner,
# 2026-10-14 evening: "no sending adds - i want to do to existing shipments
# the modify and modify non ssm and for adds send adds ... task 2 is adding
# 3 more to performance testing that is edi ... with which operational
# status with in transit meaning 335 and what has to be changed so take
# existing shipments change those field that is usually shipment number and
# carrier code and then send them").
#
# Pins lib/Performance.Common.ps1 with a FAKE database transport (Invoke-
# DbQuery -Invoker) and sandbox run folders: the status map, the EDI
# registry and its payload proof, the existing-shipment queries and
# selection, the MODIFY-only registry (no id burned), the EDI run files
# through Test-Payload, New-PerformanceRun's shape and the UI wiring.
# Nothing here talks to MQ or a real database.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
. (Join-Path $RepoRoot 'lib/Performance.Common.ps1')

$dir20 = Join-Path $TestTmp 'perf-20'
$null = New-Item -ItemType Directory -Force -Path $dir20
$cfg20 = Import-HarnessConfig -Path $TestConfig
$raw20 = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
$fm20 = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$maps20 = @{ 'SSM' = $fm20 }
foreach ($fn in @(Get-HarnessFamilyNames -Config $cfg20 | Where-Object { $_ -ne 'SSM' })) {
    $fp = (Get-HarnessFamily -Config $cfg20 -Name $fn -HarnessRoot $RepoRoot).FieldMapPath
    if ($fp -and (Test-Path $fp)) { $maps20[$fn] = Import-HarnessFieldMap -Path $fp }
}
$ediCsv20 = Join-Path $RepoRoot 'scenarios-edi.csv'

function New-DbSettings20 {
    # Load-database settings the fake transport can serve: the repo config
    # with a host (Run-Tests blanks it) and the engine asked for.
    param([string]$Type = 'oracle')
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $c.loadDatabase.host = 'tms.example'
    if ($Type -eq 'sqlserver') {
        $c.loadDatabase.type = 'sqlserver'
        if (-not $c.loadDatabase.PSObject.Properties['databaseName']) { Add-Member -InputObject $c.loadDatabase -MemberType NoteProperty -Name databaseName -Value 'db' } else { $c.loadDatabase.databaseName = 'db' }
    }
    return (Get-LoadDbSettings -Config $c)
}
function New-FakeDb {
    # An invoker that answers the existing-shipment query from $Table
    # (key -> @(load, status, carrier)) and the pool query with $Pool rows,
    # and records every call.
    param([hashtable]$Table = @{}, [object[]]$Pool = @())
    $calls = New-Object System.Collections.ArrayList
    $sb = {
        param($url, $user, $sql, $binds)
        [void]$calls.Add([pscustomobject]@{ Sql = $sql; Binds = @($binds) })
        $lines = @("COLS`tSHPM_NUM`tLD_LEG_ID`tCUR_OPTLSTAT_ID`tCARR_CD")
        $n = 0
        if ($sql -match 'IN \(') {
            foreach ($b in @($binds)) {
                if ($Table.ContainsKey([string]$b)) { $v = $Table[[string]$b]; $lines += ("ROW`t{0}`t{1}`t{2}`t{3}" -f $b, $v[0], $v[1], $v[2]); $n++ }
            }
        } else {
            foreach ($p in @($Pool)) { $lines += ("ROW`t{0}`t{1}`t{2}`t{3}" -f $p[0], $p[1], $p[2], $p[3]); $n++ }
        }
        $lines += "END`t$n"
        return $lines
    }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $sb; Calls = $calls }
}

It 'the status map: 335 / "Intransit - 335" / IN_TRANSIT / Tendered all resolve through config statusIdMap; nonsense is refused' {
    $map = Get-HarnessStatusIdMap -Config $raw20
    Assert-Equal 'IN_TRANSIT' $map['335']; Assert-Equal 'PLANNED' $map['305']; Assert-Equal 'TENDERED' $map['310']
    Assert-Equal 335 (Resolve-HarnessStatus -Config $raw20 -Text 'Intransit - 335').Id
    Assert-Equal 'IN_TRANSIT' (Resolve-HarnessStatus -Config $raw20 -Text 'Intransit - 335').Name
    Assert-Equal 'TENDERED' (Resolve-HarnessStatus -Config $raw20 -Text 'Tendered').Name
    Assert-Equal 305 (Resolve-HarnessStatus -Config $raw20 -Text 'planned').Id
    Assert-Equal 'IN_TRANSIT' (Resolve-HarnessStatus -Config $raw20 -Text 'in transit').Name
    Assert-Throws { Resolve-HarnessStatus -Config $raw20 -Text 'teleported' } 'not an operational status'
    Assert-Equal 'PLANNED' (Get-PerformanceKindStatus -Config $raw20 -KindInfo (Get-PerformanceKind MODIFY_SSM)) 'config.performance.kinds.MODIFY_SSM.status'
    Assert-Equal 'OPEN' (Get-PerformanceKindStatus -Config $raw20 -KindInfo (Get-PerformanceKind MODIFY_NONSSM))
    Assert-Equal '' (Get-PerformanceKindStatus -Config $raw20 -KindInfo (Get-PerformanceKind ADD_SSM)) 'an ADD kind lands where its family says'
}

It 'the shipped EDI registry: four rows from the owner''s sheet in two kinds - the 214s (A, AA) at IN_TRANSIT, the 990s (D, A) at TENDERED - each naming the elements that take the shipment''s number and carrier; the rows of a kind are different payloads' {
    if (-not (Test-Path $ediCsv20)) { return }
    $rows = @(Import-EdiScenarios -Path $ediCsv20 -Config $raw20)
    Assert-Equal 4 $rows.Count
    Assert-Equal 'EDI_214_A;EDI214_AA;EDI_990_D;EDI_990_A' (@($rows | ForEach-Object { $_.ScenarioId }) -join ';')
    Assert-Equal 'IN_TRANSIT;IN_TRANSIT;TENDERED;TENDERED' (@($rows | ForEach-Object { $_.Status }) -join ';')
    Assert-Equal 'EDI214;EDI214;EDI990;EDI990' (@($rows | ForEach-Object { $_.Action }) -join ';')
    Assert-Equal 'EDI_214;EDI_214;EDI_990;EDI_990' (@($rows | ForEach-Object { $_.Kind }) -join ';') 'the kind column: one kind per flow (owner, 2026-10-28: combine the 214s, combine the 990s)'
    Assert-True ($rows[2].Payload -cne $rows[3].Payload) 'the two 990s differ (TenderActionCode D / A)'
    Assert-True ($rows[0].Payload -cne $rows[1].Payload) 'the two 214s differ'
    Assert-Match $rows[2].Payload '<TenderActionCode>D</TenderActionCode>'; Assert-Match $rows[3].Payload '<TenderActionCode>A</TenderActionCode>'
    foreach ($r in $rows) {
        Assert-True ($r.Payload.StartsWith('<?xml')) "$($r.ScenarioId): a whole XML message"
        Assert-True ($r.Payload.IndexOf('<Data>') -lt 0) 'never a <Data> record'
        Assert-True ($r.ChangeElements -contains 'Number') "$($r.ScenarioId) takes the shipment number"
        Assert-True ($r.ChangeElements -contains 'ScacCd') "$($r.ScenarioId) takes the carrier"
        foreach ($e in $r.ChangeElements) { Assert-True ([regex]::Matches($r.Payload, "<$e>[^<]+</$e>").Count -gt 0) "$($r.ScenarioId): <$e> has a value in the template" }
        foreach ($e in $r.ChangeElements) { $null = Get-EdiElementSource -Config $raw20 -Element $e }   # every listed element is mapped in config
    }
    Assert-True ($rows[1].ChangeElements -contains 'OrderNum') 'the AA flow also stamps the order number'
    Assert-True ($rows[2].ChangeElements -contains 'AppSenderId') 'the 990 also stamps the application sender'
    Assert-Equal ($rows[2].ChangeElements -join ';') ($rows[3].ChangeElements -join ';') 'the two 990s change the same elements (owner: "changes remains the same like shipment number and carrier")'
    # Kinds: one per KIND of the registry (since 2026-10-28 the rows of one
    # flow share it), MODIFY-phase messages, no ADD (the TU kinds, one per
    # enabled row of scenarios-tu.csv, come after them - tests/21).
    $kinds = @(Get-AllPerformanceKinds -Config $raw20 -HarnessRoot $RepoRoot)
    $tuCount = 0
    if (Test-Path (Join-Path $RepoRoot 'scenarios-tu.csv')) { $tuCount = @(Get-TuPerformanceKinds -Config $raw20 -HarnessRoot $RepoRoot).Count }
    $budexCount = 0
    if (Test-Path (Join-Path $RepoRoot 'scenarios-budex.csv')) { $budexCount = @(Get-BudexPerformanceKinds -Config $raw20 -HarnessRoot $RepoRoot).Count }
    Assert-Equal (6 + $tuCount + $budexCount) $kinds.Count '4 built in + 2 EDI (the 214s, the 990s) + the TU kinds (several enabled rows may share one since 2026-10-27) + the Budex kinds (2026-11-03, tests/22)'
    Assert-Equal 'EDI_214;EDI_990' (@($kinds | Where-Object { $_.RegistryKey -eq 'edi' } | ForEach-Object { $_.Kind }) -join ';')
    foreach ($k in @($kinds | Where-Object { $_.RegistryKey -eq 'edi' })) {
        Assert-Equal 'MODIFY' $k.MsgType; Assert-True ($null -ne $k.Edi); Assert-True (Test-PerformanceKindIsFlow $k) 'an EDI kind is one flow'
        Assert-Equal 2 @($k.Rows).Count "$($k.Kind) carries both rows"
        Assert-Equal $k.Rows[0].ScenarioId $k.Edi.ScenarioId 'Edi / Flow is the first row'
        Assert-Match $k.Description 'dealt in turn, an equal share each'
    }
    Assert-Equal 'EDI 214' (@($kinds | Where-Object { $_.Kind -eq 'EDI_214' })[0].Label); Assert-Equal 'EDI 990' (@($kinds | Where-Object { $_.Kind -eq 'EDI_990' })[0].Label)
    Assert-Equal 'EDI_214_A;EDI214_AA' (@(@($kinds | Where-Object { $_.Kind -eq 'EDI_214' })[0].Rows | ForEach-Object { $_.ScenarioId }) -join ';')
    Assert-Equal 'EDI_990_D;EDI_990_A' (@(@($kinds | Where-Object { $_.Kind -eq 'EDI_990' })[0].Rows | ForEach-Object { $_.ScenarioId }) -join ';')
    Assert-True (-not (Test-PerformanceKindIsFlow (Get-PerformanceKind MODIFY_SSM))) 'a built-in kind is not'
    Assert-Equal 'EDI_990' (Get-AnyPerformanceKind -Config $raw20 -Kind 'EDI 990' -HarnessRoot $RepoRoot).Kind 'the label resolves too'
    # Group-EdiRowsByKind refuses a kind whose rows disagree or repeat a payload.
    $a = $rows[2]; $b = $rows[3]
    $dup = $b.PSObject.Copy(); $dup.Payload = $a.Payload
    Assert-Throws { Group-EdiRowsByKind -Rows @($a, $dup) } 'SAME payload byte for byte'
    $other = $b.PSObject.Copy(); $other.Status = 'IN_TRANSIT'
    Assert-Throws { Group-EdiRowsByKind -Rows @($a, $other) } 'different statuses'
    $mixed = $rows[0].PSObject.Copy(); $mixed.Kind = 'EDI_990'; $mixed.Status = $a.Status
    Assert-Throws { Group-EdiRowsByKind -Rows @($a, $mixed) } 'different Actions'
    # An older registry without the kind column: every row its own kind, as before.
    $old = Join-Path $dir20 'edi-old.csv'
    $src = @(Import-Csv $ediCsv20)
    $src | Select-Object scenario_id, enabled, name, status, action, change_elements, payload | Export-Csv -Path $old -NoTypeInformation -Encoding ASCII
    Assert-Equal 'EDI_214_A;EDI214_AA;EDI_990_D;EDI_990_A' (@(Import-EdiScenarios -Path $old -Config $raw20 | ForEach-Object { $_.Kind }) -join ';')
    # Drift: the shipped file is what the tool derives from the sheet.
    $sheet = Join-Path $RepoRoot 'scenarios-template.xlsx'
    if (Test-Path $sheet) {
        $derived = Join-Path $dir20 'edi-derived.csv'
        & (Join-Path $RepoRoot 'tools/Import-EdiSheet.ps1') -SheetPath $sheet -OutPath $derived -ConfigPath $TestConfig -Force 6>$null
        Assert-Equal ([System.IO.File]::ReadAllText($ediCsv20)) ([System.IO.File]::ReadAllText($derived)) 'scenarios-edi.csv drifted from the EDI sheet - re-run tools\Import-EdiSheet.ps1 -OutPath scenarios-edi.csv -Force'
    }
}

It 'New-EdiPayload replaces only the listed elements'' values - every occurrence with a value, empty ones untouched - and Test-EdiPayload proves it, failing any other byte' {
    $tpl = '<?xml version="1.0"?><S><PCSHeader><Action>EDI214</Action></PCSHeader><Shipment><Number>41910950</Number></Shipment><TenderCarrier><ScacCd>WENF</ScacCd></TenderCarrier><HaulCarrier><ScacCd/></HaulCarrier><EquipmentOwnerCd>WENF</EquipmentOwnerCd><StopOrders><OrderNum>41910950</OrderNum></StopOrders></S>'
    $els = @('Number', 'ScacCd', 'EquipmentOwnerCd')
    $b = New-EdiPayload -Template $tpl -Elements $els -ShipmentNumber '95001234' -Carrier 'NAFL' -Config $raw20
    Assert-Equal ($els -join ';') ($b.Applied -join ';')
    Assert-Match $b.Text '<Number>95001234</Number>'
    Assert-Match $b.Text '<TenderCarrier><ScacCd>NAFL</ScacCd></TenderCarrier>'
    Assert-Match $b.Text '<HaulCarrier><ScacCd/></HaulCarrier>' 'an empty element stays empty'
    Assert-Match $b.Text '<EquipmentOwnerCd>NAFL</EquipmentOwnerCd>'
    Assert-Match $b.Text '<OrderNum>41910950</OrderNum>' 'an element not listed keeps the template value'
    Assert-Equal 0 @(Test-EdiPayload -PayloadText $b.Text -TemplateText $tpl -Elements $els -ShipmentNumber '95001234' -Carrier 'NAFL' -Config $raw20).Count 'the proof passes'
    # A byte moved elsewhere fails; a wrong value in a listed element fails; a non-XML payload fails.
    $bad = $b.Text.Replace('<Action>EDI214</Action>', '<Action>EDI215</Action>')
    Assert-Match (@(Test-EdiPayload -PayloadText $bad -TemplateText $tpl -Elements $els -ShipmentNumber '95001234' -Carrier 'NAFL' -Config $raw20) -join ' | ') 'outside the allowed element'
    Assert-Match (@(Test-EdiPayload -PayloadText $b.Text -TemplateText $tpl -Elements $els -ShipmentNumber '95009999' -Carrier 'NAFL' -Config $raw20) -join ' | ') '<Number> is \[95001234\] but the shipment says \[95009999\]'
    Assert-Match (@(Test-EdiPayload -PayloadText ($b.Text + '<x>') -TemplateText $tpl -Elements $els -ShipmentNumber '95001234' -Carrier 'NAFL' -Config $raw20) -join ' | ') 'not well-formed XML'
    Assert-Throws { New-EdiPayload -Template $tpl -Elements @('Number', 'Nope') -ShipmentNumber '1' -Carrier 'X' -Config $raw20 } 'elementSources does not say what <Nope> takes'
    Assert-Throws { New-EdiPayload -Template $tpl -Elements @('ScacCd') -ShipmentNumber '1' -Carrier '' -Config $raw20 } 'carrier code, which is blank'
    Assert-Throws { New-EdiPayload -Template '<S><Number/></S>' -Elements @('Number') -ShipmentNumber '1' -Carrier 'X' -Config $raw20 } 'no <Number> with a value'
}

It 'Get-ExistingShipmentsFromDb asks for the family keys in chunks and reports load, status name and carrier per shipment; Get-DbShipmentPool takes the newest SSM-shaped keys at a status, by engine' {
    $ld = New-DbSettings20
    $fake = New-FakeDb -Table @{ 'S95000001_1_1' = @('23700001', '305', 'WENL'); 'S95000003_1_1' = @('23700003', '300', 'NAFL') }
    $db = Get-ExistingShipmentsFromDb -Settings $ld -ShipmentNumbers @('95000001', '95000002', '95000003') -Config $raw20 -Invoker $fake.Invoker
    Assert-Equal 2 $db.Count 'two of three exist'
    Assert-Equal '23700001' $db['95000001'].LoadId; Assert-Equal 'PLANNED' $db['95000001'].StatusName; Assert-Equal 'WENL' $db['95000001'].Carrier
    Assert-Equal 'OPEN' $db['95000003'].StatusName
    Assert-True (-not $db.ContainsKey('95000002'))
    Assert-Equal 1 $fake.Calls.Count 'one chunk'
    Assert-Match $fake.Calls[0].Sql 'SHPM_NUM IN \(\?, \?, \?\)' 'one mark per key, bound - never interpolated'
    Assert-Equal 'S95000001_1_1;S95000002_1_1;S95000003_1_1' ($fake.Calls[0].Binds -join ';') 'the family key shape'
    # The pool: newest first, only S<8>_1_1 keys with a carrier, N taken, fewer refused by name.
    $pool = New-FakeDb -Pool @(@('S31325861_1_1', '23707953', '335', 'ENLH'), @('0219234373', '1', '335', 'BVBM'), @('S31325860_2_1', '2', '335', 'X'), @('S31324328_1_1', '23707822', '335', ''), @('S31324327_1_1', '23707821', '335', 'BVBE'))
    $got = @(Get-DbShipmentPool -Settings $ld -StatusId 335 -Count 2 -Config $raw20 -Invoker $pool.Invoker)
    Assert-Equal '31325861;31324327' (@($got | ForEach-Object { $_.ShipmentNumber }) -join ';') 'numeric and _2_1 keys and a carrier-less row are skipped'
    Assert-Equal 'IN_TRANSIT' $got[0].StatusName; Assert-Equal 'ENLH' $got[0].Carrier; Assert-Equal '23707953' $got[0].LoadId
    Assert-Match $pool.Calls[0].Sql 'ROWNUM <= 50' 'oracle: the limit in the text, at least 50'
    Assert-Equal '335' ($pool.Calls[0].Binds -join ';') 'the status is the one bind'
    Assert-Match $pool.Calls[0].Sql "LIKE 'S________\\_1\\_1' ESCAPE" 'the key shape is filtered in the database'
    Assert-Throws { Get-DbShipmentPool -Settings $ld -StatusId 335 -Count 3 -Config $raw20 -Invoker $pool.Invoker } 'only 2 shipment\(s\) at status 335'
    $ldS = New-DbSettings20 -Type sqlserver
    $poolS = New-FakeDb -Pool @(, @('S31325861_1_1', '1', '310', 'A'))
    $null = @(Get-DbShipmentPool -Settings $ldS -StatusId 310 -Count 1 -Config $raw20 -Invoker $poolS.Invoker)
    Assert-Match $poolS.Calls[0].Sql '^SELECT TOP \(50\) ' 'sqlserver: TOP with the number in the text (a string bind is refused by the server)'
    Assert-Equal '310' ($poolS.Calls[0].Binds -join ';')
}

It 'Get-HarnessCreatedShipments reads every ADD the harness sent (newest run first, one entry per shipment) with its creating scenario''s fields resolved as of the run''s day; Select-ExistingShipments keeps those in the database at the status, with a load, and counts the rest' {
    $outRoot = Join-Path $dir20 'out-created'
    foreach ($spec in @(@('run-20261001-120000', 'S01_NON_ALC', '95000001'), @('run-20261001-120000', 'S06_WEIGHT', '95000002'), @('run-20261010-090000', 'S01_NON_ALC_P001', '95000003'), @('run-20261010-090000', 'S99_UNKNOWN', '95000004'))) {
        $rd = Join-Path $outRoot $spec[0]
        $null = New-Item -ItemType Directory -Force -Path $rd
        $mp = Join-Path $rd 'manifest.csv'
        $hdr = '"RunId","Seq","ScenarioId","TestCaseId","Status","Name","Queue","QueueLabel","MsgType","LegacyShipNum","File","Family"'
        if (-not (Test-Path $mp)) { Set-Content -Path $mp -Value $hdr -Encoding Ascii }
        Add-Content -Path $mp -Value ('"{0}","1","{1}","{1}@PLANNED","PLANNED","n","Q.ONE","WM","ADD","{2}","f.xml",""' -f $spec[0], $spec[1], $spec[2]) -Encoding Ascii
        Add-Content -Path $mp -Value ('"{0}","2","{1}","{1}@PLANNED","PLANNED","n","Q.ONE","WM","MODIFY","{2}","g.xml",""' -f $spec[0], $spec[1], $spec[2]) -Encoding Ascii
    }
    # The performance run carries its own registry copy with the cut row.
    $perfCsv = Join-Path (Join-Path $outRoot 'run-20261010-090000') 'scenarios-performance.csv'
    Set-Content -Path $perfCsv -Value 'scenario_id,fields,family' -Encoding Ascii
    Add-Content -Path $perfCsv -Value 'S01_NON_ALC_P001,PICKUP_DATE_1={{TODAY}};DELIVERY_DATE_1={{TODAY+7}},' -Encoding Ascii
    $created = @(Get-HarnessCreatedShipments -OutRoot $outRoot -Families @('SSM') -Config $raw20 -HarnessRoot $RepoRoot)
    Assert-Equal '95000003;95000004;95000001;95000002' (@($created | ForEach-Object { $_.ShipmentNumber }) -join ';') 'newest run first, ADD rows only'
    $p001 = $created | Where-Object { $_.ShipmentNumber -eq '95000003' }
    Assert-Equal 'PICKUP_DATE_1=20261010;DELIVERY_DATE_1=20261017' $p001.Fields 'tokens resolved as of the run day (2026-10-10), not today'
    Assert-Equal 'run-20261010-090000' $p001.RunId
    $s01 = $created | Where-Object { $_.ShipmentNumber -eq '95000001' }
    Assert-True ($null -ne $s01.Fields) 'a regression row is found in the shipped registry'
    Assert-Equal $s01.Fields (Resolve-FieldSpecAsOf -Text (@(Import-Csv (Join-Path $RepoRoot 'scenarios.csv') | Where-Object { $_.scenario_id -eq 'S01_NON_ALC' })[0].fields) -Date ([datetime]'2026-10-01') -Config $raw20)
    Assert-True ($null -eq ($created | Where-Object { $_.ShipmentNumber -eq '95000004' }).Fields) 'an unknown creating scenario leaves Fields empty'
    $db = @{
        '95000001' = [pscustomobject]@{ ShipmentNumber = '95000001'; LoadId = '1'; StatusId = '305'; StatusName = 'PLANNED'; Carrier = 'WENL' }
        '95000002' = [pscustomobject]@{ ShipmentNumber = '95000002'; LoadId = '2'; StatusId = '300'; StatusName = 'OPEN'; Carrier = 'WENL' }
        '95000003' = [pscustomobject]@{ ShipmentNumber = '95000003'; LoadId = '3'; StatusId = '305'; StatusName = 'PLANNED'; Carrier = 'NAFL' }
        '95000004' = [pscustomobject]@{ ShipmentNumber = '95000004'; LoadId = '4'; StatusId = '305'; StatusName = 'PLANNED'; Carrier = 'NAFL' }
    }
    $sel = Select-ExistingShipments -Created $created -DbRows $db -Status PLANNED -Count 5
    Assert-Equal '95000003;95000001' (@($sel.Taken | ForEach-Object { $_.ShipmentNumber }) -join ';') 'in the database, at PLANNED, with a load, with a scenario on file - newest first'
    Assert-Equal 1 $sel.Why['at another status']; Assert-Equal 1 $sel.ByStatus['OPEN']
    Assert-Equal 1 $sel.Why['creating scenario not on file']
    Assert-Equal 0 $sel.Why['not in the database (or no load)']
    $sel1 = Select-ExistingShipments -Created $created -DbRows $db -Status PLANNED -Count 1
    Assert-Equal 1 @($sel1.Taken).Count 'N taken'
    # The MODIFY-only registry: the creator's fields, the ticked MODIFY cycled, modify_ship_id, no ADD; loads back; Generate burns no id.
    $mods = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv') -FieldMap $fm20 -Config $cfg20 | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' })
    $reg = New-ExistingShipmentRegistry -Existing $sel.Taken -ModifyScenarios $mods -Status PLANNED -OutPath (Join-Path $dir20 'existing.csv') -Config $cfg20 -FieldMap $fm20 -FieldMaps $maps20
    Assert-Equal 2 $reg.Count
    $rows = @(Import-HarnessScenarios -Path $reg.Path -FieldMap $fm20 -Config $cfg20)
    Assert-Equal 'S01_NON_ALC_P001_X001' $rows[0].ScenarioId; Assert-Equal '95000003' $rows[0].ModifyShipId
    Assert-Equal 'MODIFY' ($rows[0].ActionSequence -join ';') 'no ADD'
    Assert-Equal 'PLANNED' ($rows[0].ApplicableStatuses -join ';')
    Assert-Equal 'PICKUP_DATE_1=20261010;DELIVERY_DATE_1=20261017' (Get-RowValue $rows[0].Row0 'fields') 'the record TMS holds'
    Assert-Equal 'NON_ALC_FLAG=N' (Get-RowValue $rows[0].Row0 'modify_fields') 'the ticked change'
    Assert-Equal 'S01_NON_ALC' $reg.Rows[0].Modify
    $genOut = Join-Path $dir20 'gen-out'; $genState = Join-Path $dir20 'gen-state'
    & (Join-Path $RepoRoot 'Generate-Payloads.ps1') -ConfigPath $TestConfig -ScenarioCsv $reg.Path -OutRoot $genOut -StateDir $genState -RunId 'run-existing' -RunKind PERFORMANCE -Queue WM 6>$null
    $m = @(Get-RunManifest (Join-Path $genOut 'run-existing'))
    Assert-Equal 2 $m.Count 'one MODIFY per shipment'
    Assert-Equal 'MODIFY;MODIFY' (@($m | ForEach-Object { $_.MsgType }) -join ';')
    Assert-Equal '95000003;95000001' (@($m | ForEach-Object { $_.LegacyShipNum }) -join ';') 'the existing ids'
    Assert-True (-not (Test-Path (Join-Path $genState 'next_id.txt'))) 'no shipment id was burned for a MODIFY-only case on a fixed shipment'
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $genOut -RunId 'run-existing' 6>$null
    Assert-Equal 'PASS;PASS' (@(Import-Csv (Join-Path (Join-Path $genOut 'run-existing') 'verify-payloads.csv') | ForEach-Object { $_.Result }) -join ';')
}

It 'Write-EdiRunFiles writes the template, one message per shipment and a manifest in the usual shape (MsgType MODIFY, PayloadKind EDI, RunKind PERFORMANCE); Test-Payload proves the messages against the template and fails a touched one' {
    if (-not (Test-Path $ediCsv20)) { return }
    $edi = @(Import-EdiScenarios -Path $ediCsv20 -Config $raw20)[0]
    $outRoot = Join-Path $dir20 'edi-out'
    $rd = Join-Path $outRoot 'run-edi'
    $ships = @([pscustomobject]@{ ShipmentNumber = '31325861'; LoadId = '23707953'; StatusName = 'IN_TRANSIT'; Carrier = 'ENLH' }, [pscustomobject]@{ ShipmentNumber = '31324328'; LoadId = '23707822'; StatusName = 'IN_TRANSIT'; Carrier = 'BVBE' })
    $res = Write-EdiRunFiles -Config $raw20 -Edi $edi -Shipments $ships -RunDir $rd -RunId 'run-edi' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 2 $res.Count
    Assert-True (Test-Path (Join-Path $rd $res.Template)) 'the template travels with the run'
    $m = @(Get-RunManifest $rd)
    foreach ($row in $m) {
        Assert-Equal 'MODIFY' $row.MsgType 'one message to an existing shipment - the MODIFY phase'
        Assert-Equal 'MODIFY' (Get-RowValue $row 'Phase'); Assert-Equal 'EDI' (Get-RowValue $row 'PayloadKind'); Assert-Equal 'PERFORMANCE' (Get-RowValue $row 'RunKind')
        Assert-Equal $edi.Action (Get-RowValue $row 'EnvelopeAction'); Assert-Equal $edi.Status (Get-RowValue $row 'Status'); Assert-Equal '' (Get-RowValue $row 'Family')
        Assert-Equal ($edi.ChangeElements -join ';') (Get-RowValue $row 'AppliedFields')
        $text = [System.IO.File]::ReadAllText((Join-Path $rd $row.File))
        Assert-Match $text ('<Number>{0}</Number>' -f $row.LegacyShipNum)
        Assert-Match $text ('<ScacCd>{0}</ScacCd>' -f (Get-RowValue $row 'Carrier'))
    }
    Assert-Match $m[0].File '^001_EDI_214_A_E001_IN_TRANSIT_WM_31325861_EDI214\.xml$'
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-edi' 6>$null
    $proof = @(Import-Csv (Join-Path $rd 'verify-payloads.csv'))
    Assert-Equal 'PASS;PASS' (@($proof | ForEach-Object { $_.Result }) -join ';')
    # A byte moved outside the listed elements fails the proof.
    $f = Join-Path $rd $m[1].File
    [System.IO.File]::WriteAllText($f, ([System.IO.File]::ReadAllText($f)).Replace('<StopSeqNum>2</StopSeqNum>', '<StopSeqNum>3</StopSeqNum>'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-edi' 6>$null } 'failed verification'
    $detail = [string](@(Import-Csv (Join-Path $rd 'verify-payloads.csv'))[1].Detail)
    Assert-Match $detail 'outside the allowed element'
}

It 'a kind of several rows (2026-10-28: the two 990s, the two 214s) deals the shipments over its rows in turn - an equal share each, alternating, each message from ITS row''s template and elements, one template per row - and Test-Payload proves every message against its own template' {
    if (-not (Test-Path $ediCsv20)) { return }
    $kind = @(Get-EdiPerformanceKinds -Config $raw20 -HarnessRoot $RepoRoot | Where-Object { $_.Kind -eq 'EDI_990' })[0]
    Assert-Equal 2 @($kind.Rows).Count
    $outRoot = Join-Path $dir20 'edi-out-dealt'
    $rd = Join-Path $outRoot 'run-edi-990'
    $ships = @()
    foreach ($n in 1..5) { $ships += [pscustomobject]@{ ShipmentNumber = ('3132590{0}' -f $n); LoadId = ('2370790{0}' -f $n); StatusName = 'TENDERED'; Carrier = 'ENLH' } }
    $res = Write-EdiRunFiles -Config $raw20 -Rows $kind.Rows -Shipments $ships -RunDir $rd -RunId 'run-edi-990' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 5 $res.Count
    Assert-Equal '' $res.Template 'no single template for a dealt kind'
    Assert-Equal 'templates-edi\EDI_990_D.xml;templates-edi\EDI_990_A.xml' ($res.Templates -join ';')
    foreach ($t in $res.Templates) { Assert-True (Test-Path (Join-Path $rd $t)) "$t travels with the run" }
    Assert-Equal 3 ([int]$res.PerRow['EDI_990_D']) 'the first row takes the odd one'
    Assert-Equal 2 ([int]$res.PerRow['EDI_990_A'])
    $m = @(Get-RunManifest $rd)
    Assert-Equal 'EDI_990_D_E001;EDI_990_A_E002;EDI_990_D_E003;EDI_990_A_E004;EDI_990_D_E005' (@($m | ForEach-Object { $_.ScenarioId }) -join ';') 'dealt in turn, so the messages alternate'
    Assert-Equal '1;2;3;4;5' (@($m | ForEach-Object { $_.Seq }) -join ';')
    for ($i = 0; $i -lt $m.Count; $i++) {
        $row = $m[$i]
        $want = $kind.Rows[$i % 2]
        Assert-Equal ('templates-edi\{0}.xml' -f $want.ScenarioId) (Get-RowValue $row 'Template') 'each message names ITS row''s template'
        Assert-Equal ($want.ChangeElements -join ';') (Get-RowValue $row 'AppliedFields')
        Assert-Equal $ships[$i].ShipmentNumber $row.LegacyShipNum 'the pool order is kept - no shipment used twice'
        $text = [System.IO.File]::ReadAllText((Join-Path $rd $row.File))
        $code = 'A'; if ($want.ScenarioId -eq 'EDI_990_D') { $code = 'D' }
        Assert-Match $text ('<TenderActionCode>{0}</TenderActionCode>' -f $code) 'the row''s own payload went out'
        Assert-Match $text ('<Number>{0}</Number>' -f $row.LegacyShipNum)
        Assert-Match $text '<ScacCd>ENLH</ScacCd>'; Assert-Match $text '<AppSenderId>ENLH</AppSenderId>'
    }
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-edi-990' 6>$null
    Assert-Equal 'PASS;PASS;PASS;PASS;PASS' (@(Import-Csv (Join-Path $rd 'verify-payloads.csv') | ForEach-Object { $_.Result }) -join ';')
    # A D message swapped for the A template's text fails against ITS template.
    $f = Join-Path $rd $m[0].File
    [System.IO.File]::WriteAllText($f, ([System.IO.File]::ReadAllText($f)).Replace('<TenderActionCode>D</TenderActionCode>', '<TenderActionCode>A</TenderActionCode>'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-edi-990' 6>$null } 'failed verification'
    Assert-Match ([string](@(Import-Csv (Join-Path $rd 'verify-payloads.csv'))[0].Detail)) 'outside the allowed element'
    # -Append continues the sequence; a second write without it is refused.
    Assert-Throws { Write-EdiRunFiles -Config $raw20 -Rows $kind.Rows -Shipments $ships -RunDir $rd -RunId 'run-edi-990' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM' } 'already has a manifest'
    $more = Write-EdiRunFiles -Config $raw20 -Edi $kind.Rows[1] -Shipments @($ships[0]) -RunDir $rd -RunId 'run-edi-990' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM' -Append
    Assert-Equal 'EDI_990_A_E006' $more.Manifest[0].ScenarioId
    Assert-Equal 6 @(Get-RunManifest $rd).Count
    # The run builder deals the one pool over the kind's rows (no second pool, no shipment twice).
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'New-PerformanceRun.ps1'))
    Assert-Match $t '(?s)if \(\$isEdi\) \{.*?\$rows = @\(\$k\.Rows\).*?Get-DbShipmentPool .*?-Count \$want.*?Write-EdiRunFiles -Config \$cfg -Rows \$rows -Shipments \$pool' 'one pool, dealt by Write-EdiRunFiles'
}

It 'New-PerformanceRun.ps1 is the one build entry point: every kind, no $PSScriptRoot default, -Report writes nothing, an unknown kind and a missing count are refused' {
    $script = Join-Path $RepoRoot 'New-PerformanceRun.ps1'
    $t = [System.IO.File]::ReadAllText($script)
    Assert-True ($t -notmatch '\[string\]\s*\$\w+\s*=\s*\(Join-Path \$PSScriptRoot') 'no $PSScriptRoot default in the param block'
    Assert-Match $t 'Get-AnyPerformanceKind -Config \$cfg -Kind \$Kind' 'kinds from the core, EDI included'
    Assert-Match $t 'Get-HarnessCreatedShipments' 'MODIFY kinds look at what the harness ADDed'
    Assert-Match $t 'Get-ExistingShipmentsFromDb' 'and at the database'
    Assert-Match $t 'Get-DbShipmentPool' 'EDI kinds look at the database alone'
    Assert-Match $t 'New-ExistingShipmentRegistry' 'MODIFY-only rows'
    Assert-Match $t 'Write-EdiRunFiles'
    Assert-Match $t "-RunKind \(Get-HarnessRunKindPerformance\)" 'the generator is told the run kind'
    Assert-True ($t -notmatch 'Send-MqPayload|& \(Join-Path \$root ''Send-Payloads') 'it builds, it never sends (the sender is only named in its Next lines)'
    Assert-Throws { & $script -ConfigPath $TestConfig -Kind BANANA -Count 1 -OutRoot (Join-Path $dir20 'npr') 6>$null } 'unknown performance kind'
    Assert-Throws { & $script -ConfigPath $TestConfig -Kind ADD_SSM -OutRoot (Join-Path $dir20 'npr') 6>$null } '-Count must be at least 1'
    # -Report on an ADD kind: the eligible rows, nothing written.
    $rep = & $script -ConfigPath $TestConfig -Kind ADD_SSM -Report -OutRoot (Join-Path $dir20 'npr') 6>&1 | ForEach-Object { [string]$_ }
    Assert-Match ($rep -join "`n") 'row      : S01_NON_ALC @PLANNED'
    Assert-True (-not (Test-Path (Join-Path $dir20 'npr'))) 'nothing written'
    # An ADD kind builds a run through the generator with the ticked rows only.
    & $script -ConfigPath $TestConfig -Kind ADD_SSM -Count 3 -RunId run-npr-add -Queue WM -Only S02_PICKUP_DELIVERY -OutRoot (Join-Path $dir20 'npr') -StateDir (Join-Path $dir20 'npr-state') 6>$null
    $m = @(Get-RunManifest (Join-Path (Join-Path $dir20 'npr') 'run-npr-add'))
    Assert-Equal 3 @($m | Where-Object { $_.MsgType -eq 'ADD' }).Count
    Assert-Equal 'S02_PICKUP_DELIVERY_P001;S02_PICKUP_DELIVERY_P002;S02_PICKUP_DELIVERY_P003' (@($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.ScenarioId }) -join ';') 'only the ticked row is cycled'
    Assert-Equal 'PERFORMANCE' (Get-RowValue $m[0] 'RunKind')
}

It 'the UI: kinds from the core (EDI included), the ticked rows go to New-PerformanceRun as -Only, a MODIFY or EDI kind sends nothing in the ADD phase and opens the gate on the existing-shipments list; an ADD kind sends ADDs and never opens it' {
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u "lib/Performance\.Common\.ps1" 'the performance library is loaded'
    Assert-Match $u 'Get-AllPerformanceKinds -Config \$cfg -HarnessRoot \$RepoRoot' 'kinds from the core, EDI included'
    Assert-Match $u 'function Test-PerfKindIsFlow \{ param\(\$KindInfo\) return \(Test-PerformanceKindIsFlow \$KindInfo\) \}' 'the core says which kinds are one flow (EDI, TU)'
    Assert-Match $u 'if \(Test-PerfKindIsFlow \$KindInfo\) \{ return @\(\) \}' 'an EDI / TU kind has no rows to tick'
    Assert-Match $u '\$clbScenarios\.Enabled = \(\$kinfo -and -not \(Test-PerfKindIsFlow \$kinfo\)\)' 'ADD / MODIFY kinds: tick the rows; EDI / TU: read-only'
    Assert-Match $u '\$flowRows = @\(\$kinfo\.Flow\)' 'the page names the flow through the kind''s Flow, EDI and TU alike'
    Assert-Match $u 'if \(\$kinfo\.PSObject\.Properties\[''Rows''\] -and @\(\$kinfo\.Rows\)\.Count -gt 1\) \{ \$flowRows = @\(\$kinfo\.Rows\) \}' 'and every row of a kind of several (the 214s, the 990s, the Delete rows) - the core''s Rows'
    Assert-Match $u '\$where = "shipments the database holds at \$\(\$kinfo\.Status\)"' 'to what: shipments at the kind''s status by default'
    Assert-Match $u 'if \(\$kinfo\.PSObject\.Properties\[''Target''\] -and "\$\(\$kinfo\.Target\)" -ne ''''\) \{ \$where = \[string\]\$kinfo\.Target \}' 'or what the core''s kind says (the Budex kinds, 2026-11-03)'
    Assert-Match $u 'ScenarioId = \$_\.ScenarioId; Name = \(''\{0\} to \{1\}\{2\}'' -f \$_\.Action, \$where' 'one line per row'
    Assert-True ($u -notmatch 'Test-PerfKindIsEdi|\.Edi\.') 'nothing in the window is EDI-only any more'
    Assert-Match $u '-Only \$perfOnly -StatusOverride '''' -Queue \$queue -PerfKind \$perfKind\.Kind -PerfCount \$count' 'the ticked rows travel as -Only'
    Assert-Match $u '(?s)if \(\$Opts\.PerfKind -and \$Opts\.PerfMsgType -ne ''ADD''\) \{.*?existing-shipments\.csv.*?\$Sync\[''AddDone''\] = \$true' 'MODIFY / EDI kinds: nothing sent, the gate opens on the list'
    Assert-Match $u '(?s)if \(\$Opts\.PerfMsgType -eq ''ADD''\) \{.*?\$Sync\[''AddDone''\] = \$false' 'an ADD kind leaves the gate shut'
    Assert-True ($u -notmatch 'Set-RecordField|New-EnvelopeXml|Send-MqPayload|Reserve-ShipmentIds|New-ExistingShipmentRegistry|Write-EdiRunFiles|Write-TuRunFiles|New-TuPayload|Get-DbShipmentPool') 'the window builds nothing itself'
}
