# MESSAGE FAMILIES (owner, 2026-10-06: "i wanna add another set of regression
# testing - modifynonssm ... modify non ssm is different workflow"): the
# WRS and WMS families next to SSM - their own field map, baseline, id band,
# TMS key format and the no-push flow (the ADD lands at OPEN). Everything
# here runs against the SYNTHETIC fixtures under tests/fixtures (invented
# values in the real shapes); the shipped baselines are data and gitignored.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

$gen  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$prove = Join-Path $RepoRoot 'Test-Payload.ps1'
$send = Join-Path $RepoRoot 'Send-Payloads.ps1'
$wrsFixture = Join-Path $RepoRoot 'tests/fixtures/family-wrs-baseline.txt'
$wmsFixture = Join-Path $RepoRoot 'tests/fixtures/family-wms-baseline.xml'
$outRoot17 = Join-Path $TestTmp 'out-17'
$state17   = Join-Path $TestTmp 'state-17'
$dir17     = Join-Path $TestTmp 'families'
New-Item -ItemType Directory -Force -Path $dir17 | Out-Null

# The test config: the family baselines point at the fixtures; nothing else
# moves (New-TestConfig already blanks every live database and wait).
$script:TestConfig17 = New-TestConfig -Name 'testconfig-17.json' -Mutate {
    param($c)
    $c.families.WRS.baseline = $wrsFixture
    $c.families.WMS.baseline = $wmsFixture
    $c.statusApi.verify.timeoutSeconds = 1
    $c.statusApi.verify.pollIntervalSeconds = 0
    # The SOAP planning operation unnamed (2026-11-02): the refusals below
    # are about a status API that cannot plan a load, whatever config.json
    # carries once the name has been probed.
    $c.statusApi.operations.setLoadToPlanned.operationName = ''
}
$cfg17 = Import-HarnessConfig -Path $script:TestConfig17

function New-FamilyCsv {
    param([string]$Name, [string[]]$Rows)
    $p = Join-Path $dir17 $Name
    $header = 'scenario_id,enabled,name,description,queue,applicable_statuses,action_sequence,setup_actions,stop_add_actions,fields,add_fields,modify_fields,modify2_fields,modify3_fields,modify4_fields,modify5_fields,modify_ship_id,delay_seconds,allow_invalid_dates,expected_status,family'
    [System.IO.File]::WriteAllText($p, (($header + "`r`n") + (($Rows -join "`r`n") + "`r`n")), (New-Object System.Text.UTF8Encoding($false)))
    return $p
}
# The rows name OPEN so the generated run stays one case per family (the
# matrix is the loader's business, pinned below); $wrsRowAll leaves the
# statuses blank.
$wrsRow = 'W01_WEIGHT,Y,Weight,non-SSM weight,WM,OPEN,,,,PICKUP_DATE_1={{TODAY}};PICKUP_DATE_2={{TODAY+1}};DELIVERY_DATE_1={{TODAY}};DELIVERY_DATE_2={{TODAY+7}},,WEIGHT=20526;NON_ALC_FLAG=N,,,,,,,,,WRS'
$wrsRowAll = $wrsRow.Replace(',WM,OPEN,,,,', ',WM,,,,,')
$wmsRow = 'M01_PICKUP,Y,Pickup WMS,non-SSM pickup time,WM,OPEN,,,,REQUEST_DATE={{TODAY+1|ddMMyyyy}};SCHEDULED_DATE={{TODAY|ddMMyyyy}};SHIP_DATE={{TODAY|ddMMyyyy}},,SCHEDULED_DATE={{TODAY+30|ddMMyyyy}};SCHEDULED_TIME=1000,,,,,,,,,WMS'

It 'config names the WRS and WMS families; SSM is the default, built from the shipped keys' {
    $names = @(Get-HarnessFamilyNames -Config $cfg17)
    Assert-Equal 'SSM;WRS;WMS' ($names -join ';') 'SSM first, then config order'
    $ssm = Get-HarnessFamily -Config $cfg17 -Name '' -HarnessRoot $RepoRoot
    Assert-True $ssm.IsDefault
    Assert-Equal 'SSM' $ssm.SenderId
    Assert-Equal 'SHIP_NUM_A;SHIP_NUM_B' ($ssm.IdFields -join ';') 'the SSM id fields are the two slots'
    Assert-Equal 'PLANNED' $ssm.AddLandsAt
    Assert-True $ssm.StatusPush 'SSM cases are pushed'
    Assert-Equal 'next_id.txt' $ssm.IdStateFile
    $wrs = Get-HarnessFamily -Config $cfg17 -Name 'wrs' -HarnessRoot $RepoRoot
    Assert-Equal 'WRS' $wrs.Name 'case-insensitive lookup, config spelling back'
    Assert-Equal 'WRS' $wrs.SenderId
    Assert-Equal 'data' $wrs.RecordIs
    Assert-Equal 'SHIP_NUM' ($wrs.IdFields -join ';')
    Assert-Equal 8 $wrs.IdWidth
    Assert-Equal 'OPEN' $wrs.AddLandsAt
    Assert-True $wrs.StatusPush 'a WRS case is pushed up from OPEN (owner, 2026-10-08: "i want all status")'
    Assert-Equal 'W{SHIPMENT_ID}_1' $wrs.ShipmentKeyFormat
    Assert-Equal 'next_id_wrs.txt' $wrs.IdStateFile
    Assert-True ($wrs.FieldMapPath -like '*fieldmap-wrs.csv') 'absolute field map path'
    $wms = Get-HarnessFamily -Config $cfg17 -Name 'WMS' -HarnessRoot $RepoRoot
    Assert-Equal 'payload' $wms.RecordIs 'the WMS message is the record'
    Assert-Equal '' $wms.TemplatePath 'no envelope'
    Assert-Equal 'RMR_KEY' ($wms.IdFields -join ';')
    Assert-Equal 6 $wms.IdWidth
    Assert-Equal 'SMT_STATUS' $wms.ActionField.Field
    Assert-Equal 'NEW' $wms.ActionField.Add
    Assert-Equal 'MODIFIED' $wms.ActionField.Modify
    Assert-Equal 'R14{SHIPMENT_ID}' $wms.ShipmentKeyFormat 'the BLDV prefix - the owner''s replacement payload of 2026-10-08 (RMRKey 299417 sits as R14299417); R90 was GRAN''s'
    # The stated carrier (owner, 2026-10-08: "when pushing status for wms you need to give carrier code for wms as NFIL") - WMS only.
    Assert-Equal 'NFIL' $wms.CarrierCode 'config.families.WMS.statusApi.carrierCode'
    Assert-Equal '' $wrs.CarrierCode 'WRS reads its carrier from the load'
    Assert-Equal '' $ssm.CarrierCode 'so does SSM'
    Assert-Throws { Get-HarnessFamily -Config (Import-HarnessConfig -Path (New-TestConfig -Name 'testconfig-17-carrier.json' -Mutate { param($c) $c.families.WMS.statusApi.carrierCode = 'not a code!' })) -Name 'WMS' } 'carrierCode must be a 2-10 character carrier code'
}

It 'an unknown family is refused, by name, with the known ones listed' {
    Assert-Throws { Get-HarnessFamily -Config $cfg17 -Name 'XYZ' } 'unknown message family ''XYZ''.*SSM, WRS, WMS'
}

It 'Resolve-HarnessConfigForFamily swaps the TMS key: W<id>_1 for WRS, R14<id> for WMS, S<id>_1_1 untouched for SSM' {
    # The real config's loadDatabase section (no connection is made).
    $real = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $ssmSet = Get-LoadDbSettings -Config (Resolve-HarnessConfigForFamily -Config $real -Family 'SSM')
    Assert-Equal 'S20000001_1_1' (ConvertTo-LoadDbShipmentKey -Settings $ssmSet -ShipmentNumber '20000001')
    $wrsCfg = Resolve-HarnessConfigForFamily -Config $real -Family 'WRS'
    Assert-Equal 'WRS' $wrsCfg._resolvedForFamily
    $wrsSet = Get-LoadDbSettings -Config $wrsCfg
    Assert-Equal 'W28000001_1' (ConvertTo-LoadDbShipmentKey -Settings $wrsSet -ShipmentNumber '28000001')
    Assert-Equal 'W{SHIPMENT_ID}_%' $wrsSet.LegsKeyFormat
    Assert-Equal '^\d+$' $wrsSet.LegsRowPattern 'and the WRS leg shape W<id>_<n> (2026-10-08: without it Legs read 0)'
    Assert-Equal '^\d+_\d+$' $ssmSet.LegsRowPattern 'SSM keeps _<n>_<m>'
    $wmsSet = Get-LoadDbSettings -Config (Resolve-HarnessConfigForFamily -Config $real -Family 'WMS')
    Assert-Equal 'R14800001' (ConvertTo-LoadDbShipmentKey -Settings $wmsSet -ShipmentNumber '800001')
    Assert-Equal '^(_\d+)?$' $wmsSet.LegsRowPattern 'a WMS row is its key'
    # The queue resolution still comes first: the family only touches the key.
    $both = Resolve-HarnessConfigForFamily -Config (Resolve-HarnessConfigForQueue -Config $real -Queue (Get-AzureQueuePair).Azure) -Family 'WRS'
    Assert-Equal 'sqlserver' $both.loadDatabase.type 'the Azure queue''s database (whichever WM-side queue carries AZURE_TMS today)'
    Assert-Equal 'W{SHIPMENT_ID}_1' $both.loadDatabase.shipmentKeyFormat 'with the WRS key'
    Assert-True ([object]::ReferenceEquals($real, (Resolve-HarnessConfigForFamily -Config $real -Family ''))) 'SSM returns the original object'
}

It 'TODAY tokens take a pattern suffix ({{TODAY+1|ddMMyyyy}}) and refuse a bad one' {
    $want = (Get-Date).Date.AddDays(1).ToString('ddMMyyyy', [System.Globalization.CultureInfo]::InvariantCulture)
    Assert-Equal $want (Resolve-HarnessTokens -Text '{{TODAY+1|ddMMyyyy}}' -TokenMap @{})
    $plain = (Get-Date).Date.ToString((Get-HarnessDateFormat), [System.Globalization.CultureInfo]::InvariantCulture)
    Assert-Equal $plain (Resolve-HarnessTokens -Text '{{TODAY}}' -TokenMap @{}) 'no suffix = the record''s pattern, as before'
    Assert-Throws { Resolve-HarnessTokens -Text '{{TODAY|abcdefgh}}' -TokenMap @{} } 'must be an 8-character pattern'
    Assert-Equal '02092026' (ConvertTo-HarnessDate -Date ([datetime]'2026-09-02') -Format 'ddMMyyyy') 'day-month-year, as the WMS message has it'
    Assert-Equal ([datetime]'2026-09-02') (ConvertFrom-HarnessDate -Value '02092026' -Format 'ddMMyyyy')
}

It 'the field map loader reads kind=date:<pattern>, and the two family maps cover their records exactly' {
    $wrs = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wrs.csv')
    Assert-Equal 'yyyyMMdd' $wrs['PICKUP_DATE_1'].DateFormat
    Assert-Equal '' $wrs['WEIGHT'].DateFormat
    Assert-Equal 1 $wrs['SHIP_NUM'].Offset 'the WRS id is the first field'
    Assert-Equal 8 $wrs['SHIP_NUM'].Length
    $wms = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wms.csv')
    Assert-Equal 'ddMMyyyy' $wms['SHIP_DATE'].DateFormat 'the WMS dates are day-month-year'
    Assert-Equal 7 $wms['RMR_KEY'].Length 'six digits and a space'
    # Every mapped field reads a plausible value off the synthetic fixtures.
    $wrsRec = [System.IO.File]::ReadAllText($wrsFixture)
    Assert-Equal 194 $wrsRec.Length
    Assert-Equal '20000001' (Get-RecordField $wrsRec $wrs 'SHIP_NUM')
    Assert-Equal 'Y' (Get-RecordField $wrsRec $wrs 'NON_ALC_FLAG')
    Assert-Equal 'STL ' (Get-RecordField $wrsRec $wrs 'DESTINATION_2') 'the brewery code is the trade return''s DESTINATION (TO_SHPG_LOC_CD, probed 2026-10-08)'
    Assert-Equal '30500' (Get-RecordField $wrsRec $wrs 'ORIGIN') 'and the 5-digit customer location its ORIGIN (FRM_SHPG_LOC_CD)'
    Assert-True (-not $wrs.ContainsKey('ORIGIN_1') -and -not $wrs.ContainsKey('DESTINATION')) 'the SSM names are gone from the WRS map - they said the opposite of what TMS does'
    $wmsRec = [System.IO.File]::ReadAllText($wmsFixture)
    Assert-Equal 860 $wmsRec.Length
    Assert-Equal '100001 ' (Get-RecordField $wmsRec $wms 'RMR_KEY')
    Assert-Equal 'NEW       ' (Get-RecordField $wmsRec $wms 'SMT_STATUS')
    Assert-Equal '0800' (Get-RecordField $wmsRec $wms 'SHIP_TIME')
    $bad = Join-Path $dir17 'bad-kind.csv'
    Set-Content -Path $bad -Value @('field,offset,length,justify,pad,kind', 'A,1,8,L,,date:yyyyMMxx') -Encoding ASCII
    Assert-Throws { Import-HarnessFieldMap -Path $bad } 'kind ''date:yyyyMMxx'' must be'
    $bad2 = Join-Path $dir17 'bad-kind2.csv'
    Set-Content -Path $bad2 -Value @('field,offset,length,justify,pad,kind', 'A,1,6,L,,date:yyyyMMdd') -Encoding ASCII
    Assert-Throws { Import-HarnessFieldMap -Path $bad2 } 'a date field must be 8 wide'
}

It 'the scenario loader: the family column, the status matrix for a pushed family and one status for a never-pushed one, fields checked against that family''s map' {
    $maps = @{ 'SSM' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv'))
               'WRS' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wrs.csv'))
               'WMS' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wms.csv')) }
    $csv = New-FamilyCsv 'ok.csv' @($wrsRow, $wmsRow)
    $rows = @(Import-HarnessScenarios -Path $csv -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17)
    Assert-Equal 2 $rows.Count
    Assert-Equal 'WRS' $rows[0].Family
    Assert-Equal 'OPEN' ($rows[0].ApplicableStatuses -join ';') 'a named status is kept'
    Assert-Equal 'WMS' $rows[1].Family
    Assert-Equal 'OPEN' ($rows[1].ApplicableStatuses -join ';')
    # Blank statuses on a pushed family = all four, as for SSM (owner, 2026-10-08: "i want all status").
    $all = @(Import-HarnessScenarios -Path (New-FamilyCsv 'all.csv' @($wrsRowAll, $wmsRow.Replace(',WM,OPEN,,,,', ',WM,,,,,'))) -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17)
    Assert-Equal 'PLANNED;OPEN;TENDERED;TENDER_ACCEPTED' ($all[0].ApplicableStatuses -join ';') 'a WRS row runs the matrix'
    Assert-Equal 4 $all[1].ApplicableStatuses.Count 'so does a WMS row'
    $some = @(Import-HarnessScenarios -Path (New-FamilyCsv 'some.csv' @($wrsRow.Replace(',WM,OPEN,,,,', ',WM,TENDERED;TENDER_ACCEPTED,,,,'))) -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17)
    Assert-Equal 'TENDERED;TENDER_ACCEPTED' ($some[0].ApplicableStatuses -join ';') 'a named subset is kept'
    # A shipped-registry row (no family column at all) is SSM at all four.
    $ssmRows = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv') -FieldMap $maps['SSM'] -Config $cfg17)
    Assert-Equal 'SSM' $ssmRows[0].Family
    Assert-Equal 4 $ssmRows[0].ApplicableStatuses.Count
    # A family that is NEVER pushed (statusPush false - neither shipped family
    # now, but the shape stays) has one status: blank = addLandsAt, any other
    # refused. Pinned on a config that turns WRS back off.
    $noPushCfg = Import-HarnessConfig -Path (New-TestConfig -Name 'testconfig-17-nopush.json' -Mutate {
        param($c)
        $c.families.WRS.baseline = $wrsFixture
        $c.families.WMS.baseline = $wmsFixture
        $c.families.WRS.statusPush = $false
    })
    $np = @(Import-HarnessScenarios -Path (New-FamilyCsv 'nopush.csv' @($wrsRowAll)) -FieldMap $maps['SSM'] -FieldMaps $maps -Config $noPushCfg)
    Assert-Equal 'OPEN' ($np[0].ApplicableStatuses -join ';') 'blank statuses on a never-pushed family = where its ADD lands, never the four'
    # Refusals: another status on a no-push family; an unknown family; an SSM field name on a WRS row.
    $bad1 = New-FamilyCsv 'bad1.csv' @($wrsRow.Replace(',WM,OPEN,,,,', ',WM,TENDERED,,,,'))
    Assert-Throws { Import-HarnessScenarios -Path $bad1 -FieldMap $maps['SSM'] -FieldMaps $maps -Config $noPushCfg } 'lands at OPEN after its ADD and is never pushed'
    $bad2 = New-FamilyCsv 'bad2.csv' @($wrsRow.Replace(',WRS', ',XYZ'))
    Assert-Throws { Import-HarnessScenarios -Path $bad2 -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17 } 'family ''XYZ'' is not SSM or a config.families entry'
    $bad3 = New-FamilyCsv 'bad3.csv' @($wrsRow.Replace('WEIGHT=20526', 'PDCN1_SLOT=x'))
    Assert-Throws { Import-HarnessScenarios -Path $bad3 -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17 } 'PDCN1_SLOT.*not in the WRS field map'
    $bad4 = New-FamilyCsv 'bad4.csv' @($wrsRow.Replace('WEIGHT=20526', 'WEIGHT=123456'))
    Assert-Throws { Import-HarnessScenarios -Path $bad4 -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17 } 'only 5 wide'
    # modify_ship_id follows the family's width.
    $bad5 = New-FamilyCsv 'bad5.csv' @($wmsRow.Replace(',,,,,,,,,WMS', ',,,,,12345678,,,,WMS'))
    Assert-Throws { Import-HarnessScenarios -Path $bad5 -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17 } 'NEW, or 6 digits'
}

It 'Reserve-ShipmentIds draws a family''s ids from its own band and watermark file, never the SSM pool' {
    $st = Join-Path $TestTmp 'state-17-ids'
    New-Item -ItemType Directory -Force -Path $st | Out-Null
    Set-Content -Path (Join-Path $st 'id-pool.txt') -Value '10000001' -Encoding ASCII
    $wrs = Get-HarnessFamily -Config $cfg17 -Name 'WRS'
    $ids = @(Reserve-ShipmentIds -Config $cfg17 -StateDir $st -Count 2 -Family $wrs)
    Assert-Equal '28000001;28000002' ($ids -join ';')
    Assert-Equal '28000003' ((Get-Content (Join-Path $st 'next_id_wrs.txt') -Raw).Trim()) 'burned first'
    Assert-Equal '10000001' ((Get-Content (Join-Path $st 'id-pool.txt') -Raw).Trim()) 'the SSM pool is untouched'
    Assert-True (-not (Test-Path (Join-Path $st 'next_id.txt'))) 'the SSM watermark is untouched'
    $wms = Get-HarnessFamily -Config $cfg17 -Name 'WMS'
    Assert-Equal '800001' (@(Reserve-ShipmentIds -Config $cfg17 -StateDir $st -Count 1 -Family $wms) -join ';') 'six digits'
    Assert-Equal '800002' (@(Reserve-ShipmentIds -Config $cfg17 -StateDir $st -Count 1 -Family $wms) -join ';')
    # The band's max is enforced.
    Set-Content -Path (Join-Path $st 'next_id_wms.txt') -Value '899999' -Encoding ASCII
    Assert-Throws { Reserve-ShipmentIds -Config $cfg17 -StateDir $st -Count 2 -Family $wms } 'exceed its idAllocation.max'
}

It 'the generator builds WRS and WMS payloads: WRS in a WRS envelope with the id at the head of <Data>, WMS as the whole message with RMRKey and SMTStatus stamped' {
    $csv = New-FamilyCsv 'gen.csv' @($wrsRow, $wmsRow)
    & $gen -ConfigPath $script:TestConfig17 -ScenarioCsv $csv -OutRoot $outRoot17 -StateDir $state17 -RunId 'run-17' -Queue WM 6>$null
    $run = Join-Path $outRoot17 'run-17'
    $m = Get-RunManifest $run
    Assert-Equal 4 $m.Count 'two cases, ADD + MODIFY each - one status (OPEN) per family case'
    Assert-Equal 'WRS;WRS;WMS;WMS' (@($m | ForEach-Object { $_.Family }) -join ';') 'the manifest names the family'
    Assert-Equal 'OPEN;OPEN;OPEN;OPEN' (@($m | ForEach-Object { $_.Status }) -join ';')
    Assert-Equal 'W01_WEIGHT@OPEN' $m[0].TestCaseId
    Assert-Equal '28000001' $m[0].LegacyShipNum 'the WRS band'
    Assert-Equal '800001' $m[2].LegacyShipNum 'the WMS band'
    Assert-Equal '28000002' ((Get-Content (Join-Path $state17 'next_id_wrs.txt') -Raw).Trim())
    Assert-Equal '800002' ((Get-Content (Join-Path $state17 'next_id_wms.txt') -Raw).Trim())
    Assert-True (-not (Test-Path (Join-Path $state17 'next_id.txt'))) 'no SSM id was burned'
    # The WRS ADD: envelope SenderID WRS, Action ADD, the 194-char record, the id first.
    $add = [System.IO.File]::ReadAllText((Join-Path $run $m[0].File))
    Assert-Match $add '^<\?xml version="1\.0" encoding="UTF-8"\?><LegacyData><PCSHeader><SenderID>WRS</SenderID><DestinationID>ITM</DestinationID><Action>ADD   </Action></PCSHeader><Data>28000001 1  '
    $rec = Get-PayloadRecord -PayloadText $add
    Assert-Equal 194 $rec.Length
    $today = (Get-Date).Date.ToString('yyyyMMdd')
    Assert-Equal $today $rec.Substring(48, 8) 'pickup earliest = today'
    Assert-Equal ((Get-Date).Date.AddDays(7).ToString('yyyyMMdd')) $rec.Substring(90, 8) 'delivery latest = today+7'
    Assert-Equal 'Y' $rec.Substring(125, 1) 'the ADD keeps the fixture''s alc flag'
    $mod = [System.IO.File]::ReadAllText((Join-Path $run $m[1].File))
    Assert-Match $mod '<Action>MODIFY</Action></PCSHeader><Data>28000001 1  '
    $mrec = Get-PayloadRecord -PayloadText $mod
    Assert-Equal '20526' $mrec.Substring(112, 5) 'the MODIFY sets the weight'
    Assert-Equal 'N' $mrec.Substring(125, 1) 'and the alc flag'
    Assert-Match $m[1].AppliedFields '(^|;)WEIGHT(;|$)'
    Assert-True ($m[0].AppliedFields -notmatch 'SHIP_NUM_A') 'no SSM field defaults on a WRS message'
    Assert-Match $m[0].AppliedFields '^SHIP_NUM;' 'the family''s id field is stamped first'
    # The WMS pair: no envelope at all, the fixture's shape, key and status stamped.
    $wadd = [System.IO.File]::ReadAllText((Join-Path $run $m[2].File))
    Assert-Equal 860 $wadd.Length
    Assert-True ($wadd.IndexOf('<PCSHeader>') -lt 0 -and $wadd.IndexOf('<Data>') -lt 0) 'the WMS message is the payload'
    Assert-Match $wadd 'RMRKey="800001 " '
    Assert-Match $wadd 'SMTStatus="NEW       " '
    $ddmm = (Get-Date).Date.ToString('ddMMyyyy')
    Assert-Match $wadd ('ScheduledDate="' + $ddmm + '" ScheduledTime="0800" ShipDate="' + $ddmm + '"')
    Assert-Match $wadd ('RequestDate="' + (Get-Date).Date.AddDays(1).ToString('ddMMyyyy') + '"')
    $wmod = [System.IO.File]::ReadAllText((Join-Path $run $m[3].File))
    Assert-Match $wmod 'SMTStatus="MODIFIED  " '
    Assert-Match $wmod ('ScheduledDate="' + (Get-Date).Date.AddDays(30).ToString('ddMMyyyy') + '" ScheduledTime="1000"')
    Assert-Match $m[3].AppliedFields '(^|;)SMT_STATUS(;|$)' 'the action field is stamped per message kind'
    Assert-Equal 'ADD' $m[2].EnvelopeAction
    Assert-Equal 'MODIFY' $m[3].EnvelopeAction
    Assert-Equal 0 @(Test-PayloadFileBytes -Path (Join-Path $run $m[3].File)).Count 'no BOM, no trailing newline'
}

It 'Test-Payload proves a family run against each family''s baseline, and fails a wrong SMTStatus or an unexplained byte' {
    $run = Join-Path $outRoot17 'run-17'
    & $prove -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' 6>$null
    $proof = @(Import-Csv (Join-Path $run 'verify-payloads.csv'))
    Assert-Equal 4 $proof.Count
    Assert-Equal 'PASS;PASS;PASS;PASS' (@($proof | ForEach-Object { $_.Result }) -join ';')
    Assert-Equal '194' $proof[0].RecordLength 'the WRS record'
    Assert-Equal '860' $proof[2].RecordLength 'the WMS message'
    # A WMS MODIFY whose SMTStatus still says NEW fails by name.
    $m = Get-RunManifest $run
    $p = Join-Path $run $m[3].File
    $orig = [System.IO.File]::ReadAllText($p)
    try {
        Write-PayloadFile -Path $p -Content $orig.Replace('SMTStatus="MODIFIED  "', 'SMTStatus="NEW       "')
        Assert-Throws { & $prove -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' 6>$null } 'failed verification'
        $bad = @(Import-Csv (Join-Path $run 'verify-payloads.csv') | Where-Object { $_.File -eq $m[3].File })[0]
        Assert-Match $bad.Detail 'SMT_STATUS is \[NEW       \] but MODIFY requires \[MODIFIED\]'
        # A byte outside every field (the brewery code) is unexplained.
        Write-PayloadFile -Path $p -Content $orig.Replace('<RMRLoadDetails BreweryCode="GRAN"', '<RMRLoadDetails BreweryCode="GRAX"')
        Assert-Throws { & $prove -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' 6>$null } 'failed verification'
        $bad = @(Import-Csv (Join-Path $run 'verify-payloads.csv') | Where-Object { $_.File -eq $m[3].File })[0]
        Assert-Match $bad.Detail 'outside any intended field'
        # A WRS MODIFY carrying the wrong id fails on the family's id field.
        $pw = Join-Path $run $m[1].File
        $origW = [System.IO.File]::ReadAllText($pw)
        Write-PayloadFile -Path $pw -Content $origW.Replace('<Data>28000001 1  ', '<Data>28000009 1  ')
        Assert-Throws { & $prove -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' 6>$null } 'failed verification'
        $badW = @(Import-Csv (Join-Path $run 'verify-payloads.csv') | Where-Object { $_.File -eq $m[1].File })[0]
        Assert-Match $badW.Detail 'SHIP_NUM is \[28000009\] but manifest says \[28000001\]'
        Write-PayloadFile -Path $pw -Content $origW
    } finally {
        Write-PayloadFile -Path $p -Content $orig
    }
    & $prove -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' 6>$null
    Assert-Equal 'PASS;PASS;PASS;PASS' (@(Import-Csv (Join-Path $run 'verify-payloads.csv') | ForEach-Object { $_.Result }) -join ';') 'restored'
}

It 'Set-ShipmentStatus -VerifyOnly makes no call: OPEN found is a pass with a note, anything else fails by name' {
    $settings = Get-StatusApiSettings -Config $cfg17
    $calls = 0
    $http = { param($a) $calls++; throw 'no call may be made' }
    $r = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'OPEN' -Settings $settings -Config $cfg17 -VerifyOnly `
            -LoadIdReader { param($s) '23737571' } -StatusReader { param($s) '300' } -HttpInvoker $http -Sleeper { param($s) }
    Assert-True $r.Ok "verified at OPEN: $($r.Error)"
    Assert-Equal 'OPEN' $r.StatusReached
    Assert-Equal '23737571' $r.SystemLoadId 'the load id is still resolved (the proof the ADD created a load)'
    Assert-Equal 0 @($r.Calls).Count 'nothing called'
    Assert-Match $r.Note 'verify only'
    $r2 = Set-ShipmentStatus -ShipmentNumber '28000002' -TargetStatus 'OPEN' -Settings $settings -Config $cfg17 -VerifyOnly `
            -LoadIdReader { param($s) '23737572' } -StatusReader { param($s) '305' } -HttpInvoker $http -Sleeper { param($s) }
    Assert-True (-not $r2.Ok) 'PLANNED is not OPEN'
    Assert-Equal 'PLANNED' $r2.StatusReached
    Assert-Match $r2.Error 'reached PLANNED.*instead of OPEN'
    Assert-Equal 0 @($r2.Calls).Count 'and still nothing called - the ADD lands the status, not a push'
    # Without the switch the same target walks to the return-to-open call (the SSM path), proving the switch is what held it back.
    Assert-Throws {
        Set-ShipmentStatus -ShipmentNumber '28000003' -TargetStatus 'OPEN' -Settings $settings -Config $cfg17 `
            -LoadIdReader { param($s) '23737573' } -StatusReader { param($s) '305' } -HttpInvoker { param($a) throw 'HTTP attempted' } -Sleeper { param($s) } -Token 'x'
    } 'HTTP attempted' 'the SSM walk calls the return-to-open operation'
}

It 'Send-Payloads -DryRun walks a family run, both families, with the Family column in play' {
    $out = & $send -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17' -DryRun 6>&1 | Out-String
    Assert-Match $out 'ADD\s+W01_WEIGHT\s+ship 28000001 -> PCS\.WM\.I2\.PAYLOAD\s+would send 374 bytes'
    Assert-Match $out 'ADD\s+M01_PICKUP\s+ship 800001 -> PCS\.WM\.I2\.PAYLOAD\s+would send 860 bytes'
    Assert-Match $out 'MODIFY\s+M01_PICKUP\s+ship 800001'
    Assert-Match $out 'Done: 4 sent, 0 skipped, 0 failed'
}

It 'Send-Payloads pushes a family up from where its ADD landed (OPEN) and gates the MODIFY on the push (fake readers)' {
    # The status block needs a load database: a fake one that answers OPEN
    # for the WRS case and PLANNED for the WMS case, through the test seam.
    $cfgPath = New-TestConfig -Name 'testconfig-17-status.json' -Mutate {
        param($c)
        $c.families.WRS.baseline = $wrsFixture
        $c.families.WMS.baseline = $wmsFixture
        $c.statusApi.verify.timeoutSeconds = 1
        $c.statusApi.verify.pollIntervalSeconds = 0
    }
    $c17 = Import-HarnessConfig -Path $cfgPath
    # Verify-only decisions, as the sender takes them: per row, by family.
    $run = Join-Path $outRoot17 'run-17'
    $m = Get-RunManifest $run
    foreach ($row in $m) {
        $fam = Get-HarnessFamily -Config $c17 -Name (Get-RowFamily $row) -HarnessRoot $RepoRoot
        Assert-True $fam.StatusPush "$($row.File): pushed up from where its ADD lands (2026-10-08)"
        Assert-Equal 'OPEN' $fam.AddLandsAt
        Assert-Equal 'setLoadToPlanned;processTender;processTenderAccept' ((Get-StatusTransitionPlan -TargetStatus 'TENDER_ACCEPTED' -FromStatus $fam.AddLandsAt) -join ';') "$($row.File): the walk from OPEN"
    }
    # And an old manifest row without the column is SSM.
    Assert-Equal 'SSM' (Get-RowFamily ([pscustomobject]@{ ScenarioId = 'S01'; MsgType = 'ADD' }))
    # The sender's own pieces: a verify-only result through Write-CaseOutcome's
    # inputs is exercised by the VerifyOnly test above; here the gate rule.
    $blocked = @{ 'W01_WEIGHT|OPEN|PCS.WM.I2.PAYLOAD' = 'shipment 28000001 reached PLANNED instead of OPEN' }
    $d = Get-StatusSkipDecision -MsgType 'MODIFY' -SideKey 'W01_WEIGHT|OPEN|PCS.WM.I2.PAYLOAD' -Blocked $blocked
    Assert-True $d.Skip 'a case not found at OPEN after its ADD has its MODIFY withheld, like a failed push'
}

It 'Send-Payloads refuses BEFORE its first ADD a run whose pushes need a call this queue''s status API cannot make (setLoadToPlanned on the SOAP side), naming the queue that can' {
    # run-20261013-144723: four WRS cases went to the SOAP-side queue (the
    # Queue box stood on WM while the Azure JSON API was on ASB); the ADDs
    # went out, 150 s passed, and 3 of 4 pushes failed by name at
    # "setLoadToPlanned has no SOAP envelope". Decidable from config before
    # anything is sent - like the missing secret.
    # Three configs: SOAP everywhere (the test default - no byQueue); the
    # Azure JSON API on ASB through the shipped profile; the same on WM.
    # All three with the SOAP planning operation UNNAMED (config.statusApi
    # .operations.setLoadToPlanned, 2026-11-02) - the state these refusals
    # exist for; with it named every queue can plan and nothing is refused.
    $real = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $cfgJsonAsb = New-TestConfig -Name 'testconfig-17-json-asb.json' -Mutate {
        param($c)
        $c.statusApi.operations.setLoadToPlanned.operationName = ''
        $c.families.WRS.baseline = $wrsFixture
        $c.families.WMS.baseline = $wmsFixture
        $c.routing | Add-Member -NotePropertyName 'queueProfiles' -NotePropertyValue ([pscustomobject]@{ 'PCS.WM.I2.PAYLOAD_ASB' = 'AZURE_TMS' }) -Force
        $c.statusApi.byQueue = [pscustomobject]@{ 'AZURE_TMS' = $real.statusApi.byQueue.AZURE_TMS }
    }
    $cfgJsonWm = New-TestConfig -Name 'testconfig-17-json-wm.json' -Mutate {
        param($c)
        $c.statusApi.operations.setLoadToPlanned.operationName = ''
        $c.families.WRS.baseline = $wrsFixture
        $c.families.WMS.baseline = $wmsFixture
        $c.routing | Add-Member -NotePropertyName 'queueProfiles' -NotePropertyValue ([pscustomobject]@{ 'PCS.WM.I2.PAYLOAD' = 'AZURE_TMS' }) -Force
        $c.statusApi.byQueue = [pscustomobject]@{ 'AZURE_TMS' = $real.statusApi.byQueue.AZURE_TMS }
    }
    $csv = New-FamilyCsv 'refuse.csv' @($wrsRowAll)
    $run = Join-Path $outRoot17 'run-17-refuse'
    $wmWatermark = Join-Path $state17 'next_id_wrs.txt'
    $before = (Get-Content $wmWatermark -Raw).Trim()
    # 1. GENERATE refuses first - no id allocated, no run directory - when the case's queue cannot drive its walk.
    $errG = ''
    try { & $gen -ConfigPath $cfgJsonAsb -ScenarioCsv $csv -OutRoot $outRoot17 -StateDir $state17 -RunId 'run-17-refuse' -Queue WM -Statuses TENDERED 6>$null } catch { $errG = "$_" }
    Assert-Match $errG "^this run's queue PCS\.WM\.I2\.PAYLOAD \(WM\) has the SOAP status API \(TS1\), which cannot make 1 of the calls the pushes need, so 1 case\(s\) could never reach their status\. No payload was written and no shipment id was allocated\." 'Generate: refused by name, before anything'
    Assert-Match $errG 'setLoadToPlanned \(needed by W01_WEIGHT@TENDERED\): it is driven by the status API of: ASB = PCS\.WM\.I2\.PAYLOAD_ASB \[AZURE_TMS\] - generate the run with -Queue ASB \(the UI''s Queue box\)' 'the queue that can, by label, name and profile'
    Assert-Match $errG 'or, if the queue manager has moved that route to WM, move the profile first: tools\\Swap-WmAsbQueues\.ps1 -Queue WM' 'and the swap, for the day the queue manager flips'
    Assert-Equal $before ((Get-Content $wmWatermark -Raw).Trim()) 'the WRS watermark did not move'
    Assert-True (-not (Test-Path (Join-Path $run 'manifest.csv'))) 'no manifest (the run folder itself is made before the plan)'
    Assert-Equal 0 @(Get-ChildItem -Path $run -Filter '*.xml' -ErrorAction SilentlyContinue).Count 'no payload'
    $errG2 = ''
    try { & $gen -ConfigPath $script:TestConfig17 -ScenarioCsv $csv -OutRoot $outRoot17 -StateDir $state17 -RunId 'run-17-refuse' -Queue WM -Statuses TENDERED 6>$null } catch { $errG2 = "$_" }
    Assert-Match $errG2 'setLoadToPlanned \(needed by W01_WEIGHT@TENDERED\): no queue in config routing\.queueLabels has a status API that drives it' 'SOAP everywhere: no queue can plan the load'
    Assert-Equal $before ((Get-Content $wmWatermark -Raw).Trim()) 'still no id burned'
    # OPEN needs no call: generated as before, on any queue.
    & $gen -ConfigPath $script:TestConfig17 -ScenarioCsv $csv -OutRoot $outRoot17 -StateDir $state17 -RunId 'run-17-open' -Queue WM -Statuses OPEN 6>$null
    Assert-Equal 'W01_WEIGHT@OPEN' (Get-RunManifest (Join-Path $outRoot17 'run-17-open'))[0].TestCaseId
    # 2. SEND refuses too - a manifest generated while WM carried the profile, sent after the queue manager flipped it to ASB.
    & $gen -ConfigPath $cfgJsonWm -ScenarioCsv $csv -OutRoot $outRoot17 -StateDir $state17 -RunId 'run-17-refuse' -Queue WM -Statuses TENDERED 6>$null
    & $prove -ConfigPath $cfgJsonWm -OutRoot $outRoot17 -RunId 'run-17-refuse' 6>$null
    Assert-Equal 'W01_WEIGHT@TENDERED' (Get-RunManifest $run)[0].TestCaseId
    $err = ''
    try { & $send -SkipIdCheck -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17-refuse' -MsgTypes ADD -StatusToken 'x' 6>$null } catch { $err = "$_" }
    Assert-Match $err "this run's queue PCS\.WM\.I2\.PAYLOAD \(WM\) has the SOAP status API \(TS1\), which cannot make 1 of the calls the pushes need, so 1 case\(s\) could never reach their status\. Nothing was sent\." 'Send: refused by name'
    Assert-Match $err 'setLoadToPlanned \(needed by W01_WEIGHT@TENDERED\): no queue in config routing\.queueLabels has a status API that drives it'
    Assert-True (-not (Test-Path (Join-Path $run 'runlog.csv')) -or @(Import-Csv (Join-Path $run 'runlog.csv')).Count -eq 0) 'nothing was put'
    $err2 = ''
    try { & $send -SkipIdCheck -ConfigPath $cfgJsonAsb -OutRoot $outRoot17 -RunId 'run-17-refuse' -MsgTypes ADD -StatusToken 'x' 6>$null } catch { $err2 = "$_" }
    Assert-Match $err2 'it is driven by the status API of: ASB = PCS\.WM\.I2\.PAYLOAD_ASB \[AZURE_TMS\] - generate the run with -Queue ASB' 'Send names the queue that can'
    Assert-True (-not (Test-Path (Join-Path $run 'runlog.csv')) -or @(Import-Csv (Join-Path $run 'runlog.csv')).Count -eq 0) 'still nothing put'
    # A -DryRun walks it regardless (it sends nothing and pushes nothing).
    $out = & $send -SkipIdCheck -ConfigPath $script:TestConfig17 -OutRoot $outRoot17 -RunId 'run-17-refuse' -DryRun 6>&1 | Out-String
    Assert-Match $out 'Done: 2 sent, 0 skipped, 0 failed'
    # Both scripts ask the ONE lib question; the sender after the secret check and before the readers, from its ADD rows.
    $sp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-True ($sp.IndexOf('$gap = Get-StatusApiOperationGap') -gt $sp.IndexOf('$needsCall = @($manifest') -and $sp.IndexOf('$gap = Get-StatusApiOperationGap') -lt $sp.IndexOf('$readers = New-LoadDbReaders')) 'between the secret check and the readers'
    Assert-Match $sp "\`$gapCases = @\(\`$manifest \| Where-Object \{ \`$_\.MsgType -eq 'ADD' \}" 'ADD rows only'
    Assert-Match $sp "Get-StatusApiOperationGap -Config \`$cfgUnresolved -Cases \`$gapCases -HarnessRoot \`$PSScriptRoot -Consequence 'Nothing was sent\.'" 'of the UNRESOLVED config'
    $gp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Generate-Payloads.ps1'))
    Assert-True ($gp.IndexOf('$gap = Get-StatusApiOperationGap') -gt $gp.IndexOf('$plan += [pscustomobject]@{') -and $gp.IndexOf('$gap = Get-StatusApiOperationGap') -lt $gp.IndexOf('Reserve-ShipmentIds -Config $cfg')) 'the generator asks after the plan and BEFORE Reserve-ShipmentIds'
    Assert-Match $gp "-Consequence 'No payload was written and no shipment id was allocated\.'"
}

It 'the UI has the Modify Non-SSM mode: its own registry from config, the same scripts, the same gate' {
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u '\$rbNonSsm = New-Object System\.Windows\.Forms\.RadioButton' 'the third mode button'
    Assert-Match $u '\$rbNonSsm\.Text = ''Modify Non-SSM''' 'named for the owner''s workflow'
    Assert-Match $u 'registries\.modifyNonSsm' 'the registry path comes from config'
    Assert-Match $u 'Import-HarnessScenarios -Path \$NonSsmScenarioCsv -FieldMap \$fieldMap -FieldMaps \$familyMaps -Config \$cfg' 'loaded by the same loader, each row against its family map'
    Assert-Match $u '\$rbNonSsm\.Enabled = \(\$scenariosNonSsm\.Count -gt 0\)' 'off when the registry is missing'
    Assert-Match $u 'if \(\$nonSsm\) \{ \$wantList = \$scenariosNonSsm \}' 'the test cases page follows the mode'
    Assert-True ($u -notmatch 'Verify OPEN') 'the non-SSM run is a status push too since 2026-10-08, not an OPEN check'
    Assert-Match $u 'modify non-SSM: ADD lands at OPEN, pushed from there to every applicable status, gate, then MODIFY' 'the hint says what the flow does'
    Assert-Match $u 'if \(\$rbNonSsm\.Checked\) \{ \$registry = \$NonSsmScenarioCsv \}' 'the run generates from that registry'
    Assert-Match $u '-RegistryCsv \$registry' 'through the same Start-Work'
    Assert-True ($u.IndexOf('Send-Payloads.ps1') -ge 0 -and $u.IndexOf('Generate-Payloads.ps1') -ge 0) 'still the harness scripts'
    Assert-True ($u -notmatch 'Set-RecordField|New-EnvelopeXml|Send-MqPayload|Reserve-ShipmentIds') 'no business logic crept in'
}

It 'the shipped non-SSM registry loads: five rows, four WRS and one WMS, each at all four statuses, dates relative to the ADD' {
    $maps = @{ 'SSM' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv'))
               'WRS' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wrs.csv'))
               'WMS' = (Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap-wms.csv')) }
    $rows = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios-nonssm.csv') -FieldMap $maps['SSM'] -FieldMaps $maps -Config $cfg17)
    Assert-Equal 5 $rows.Count
    Assert-Equal 'WRS;WRS;WRS;WRS;WMS' (@($rows | ForEach-Object { $_.Family }) -join ';')
    foreach ($r in $rows) {
        Assert-Equal 'PLANNED;OPEN;TENDERED;TENDER_ACCEPTED' ($r.ApplicableStatuses -join ';') "$($r.ScenarioId) runs the matrix (owner, 2026-10-08: 'i want all status')"
        Assert-Equal '' (Get-RowValue $r.Row0 'applicable_statuses') "$($r.ScenarioId): blank in the CSV, all four by the loader"
        Assert-Equal 'ADD;MODIFY' ($r.ActionSequence -join ';') "$($r.ScenarioId): one ADD, one MODIFY"
        Assert-Equal '' ($r.SetupActions -join ';') "$($r.ScenarioId): never a setup message"
        Assert-Match $r.Description '^modify non-SSM - '
        $spec = Get-RowValue $r.Row0 'fields'
        Assert-True ($spec -notmatch 'SHIP_NUM|RMR_KEY') "$($r.ScenarioId): ids are stamped, not copied"
    }
    Assert-Equal 'S01_NON_ALC' $rows[0].ScenarioId
    Assert-Match (Get-RowValue $rows[0].Row0 'fields') '^PICKUP_DATE_1=\{\{TODAY\}\};PICKUP_DATE_2=\{\{TODAY\+1\}\};DELIVERY_DATE_1=\{\{TODAY\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\}' 'the sheet''s day structure, relative to the ADD''s earliest date'
    Assert-Match (Get-RowValue $rows[0].Row0 'modify_fields') '(^|;)NON_ALC_FLAG=N(;|$)'
    Assert-Match (Get-RowValue $rows[3].Row0 'modify_fields') '^PICKUP_DATE_1=\{\{TODAY\+30\}\};PICKUP_DATE_2=\{\{TODAY\+31\}\}' 'the pickup change moves a month, as the sheet has it'
    Assert-Equal 'S05_PICKUP_CHANGE_WMS' $rows[4].ScenarioId
    Assert-Match (Get-RowValue $rows[4].Row0 'fields') 'SCHEDULED_DATE=\{\{TODAY\|ddMMyyyy\}\}' 'WMS dates in the message''s own pattern'
    # The owner's replacement WMS payload (2026-10-08: "wms payload was wrong i have added new"): a BLDV message whose MODIFY moves the scheduled and ship TIME 0800 -> 0900 on the same day.
    Assert-Match (Get-RowValue $rows[4].Row0 'modify_fields') '^SCHEDULED_TIME=0900;SHIP_TIME=0900$'
    Assert-True ((Get-RowValue $rows[4].Row0 'fields') -notmatch 'BREWERY_CODE|DESTINATION|ORIGIN') 'the ADD is the baseline apart from the dates - the baseline IS the new payload, not the GRAN one'
    Assert-True ((Get-RowValue $rows[4].Row0 'modify_fields') -notmatch 'SMT_STATUS') 'the action field is the generator''s, not the sheet diff''s'
}
