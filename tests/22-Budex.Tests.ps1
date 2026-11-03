# THE BUDEX KINDS (owner, 2026-11-03: "I have added payloads in scenario
# template in budex sheet i have added all payloads and have given what has
# to be changed for performance testing. combine accept and decilne togther
# for performance testing and TSPUpd, SET, ShipTSP, ArrivalTSPUpd these
# named as budex - other and make sure you have to combine together and
# keep them equally, sent so we have four new performance testing:
# 1. Accept/Decline 2. BudexOther 3. GetAvailable 4. GetLocDetail").
#
# Pins the Budex part of lib/Performance.Common.ps1: the change tokens and
# their sources, the registry loader and the grouping, the shipment values
# (status text, the load's dates), the payload builder and its proof, the
# run files through Test-Payload for both shapes (shipments / locations),
# the shipped registry against the sheet, the pool's extra columns, and the
# script / sender / verifier / UI wiring. Nothing here talks to MQ or a
# database.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
. (Join-Path $RepoRoot 'lib/Performance.Common.ps1')

$dir22 = Join-Path $TestTmp 'perf-22'
$null = New-Item -ItemType Directory -Force -Path $dir22
$raw22 = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
$budexCsv22 = Join-Path $RepoRoot 'scenarios-budex.csv'

$hdr22 = '<?xml version="1.0" encoding="UTF-8"?><BudXRequest xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><PCSHeader><Action>{0}</Action><SenderID>BUD</SenderID><DestinationID>ITM</DestinationID><CorrelationID/><ContextID>BUDReq</ContextID><CommDetailId>0</CommDetailId><CorrelationIdByteArray/></PCSHeader>'
$getAvail22 = ($hdr22 -f 'GetAvailable') + '<Request><Param Name="OrderNbr" Value=""/><Param Name="ShipmentNumber" Value="31351367"/><Param Name="SCAC" Value=" SFIK,"/><Param Name="Status" Value="In Transit"/><Param Name="DateType" Value="Pull Date"/><Param Name="StartDate" Value="20261021000000"/><Param Name="EndDate" Value="20261022235959"/><Param Name="UserId" Value="SE38TEST"/></Request><Update/></BudXRequest>'
$getLoc22 = ($hdr22 -f 'GetLocDetail') + '<Request><Param Name="LocationID" Value="GRAN"/></Request><Update/></BudXRequest>'
function New-CarrierUpdate22 { param([string]$Response, [string]$LoadId = '23760093', [string]$Scac = 'WENL', [string]$Extra = '')
    return ($hdr22 -f 'CarrierUpdate') + '<Request/><Update><UpdateValue><ID>' + $LoadId + '</ID><Type>Load</Type><Response>' + $Response + '</Response><Seq/><Tsp>20241113140000</Tsp><Scac>' + $Scac + '</Scac><UsrID>Test User</UsrID><DeclineReasonCD/>' + $Extra + '<Status/><Error_txt/><CarrLoadConfNum/></UpdateValue></Update></BudXRequest>'
}
$cols22 = 'scenario_id,enabled,name,kind,action,statuses,change_elements,payload'
function Write-Reg22 { param([string]$Name, [string[]]$Rows)
    $p = Join-Path $dir22 $Name
    [System.IO.File]::WriteAllText($p, ($cols22 + "`r`n" + (($Rows -join "`r`n") + "`r`n")), (New-Object System.Text.UTF8Encoding($false)))
    return $p
}
function New-Ship22 { param([string]$Num, [string]$Load, [string]$Status, [string]$Carrier, [string]$Start = '2026-11-02 08:00:00', [string]$End = '2026-11-09 08:00:00')
    $id = '310'; if ($Status -eq 'IN_TRANSIT') { $id = '335' } elseif ($Status -eq 'TENDER_ACCEPTED') { $id = '320' }
    return [pscustomobject]@{ ShipmentNumber = $Num; Key = "S${Num}_1_1"; LoadId = $Load; StatusId = $id; StatusName = $Status; Carrier = $Carrier; STRD_DTT = $Start; END_DTT = $End }
}

It 'the change tokens: Param:<Name> is a Param''s Value, a bare name an element''s text; sources come from config (paramSources / elementSources) and an unmapped or unknown one is refused by name; the shipment-bound test' {
    $c = @(ConvertFrom-BudexChangeTokens -Text 'Param:ShipmentNumber; Param:SCAC;ID,Scac;ID')
    Assert-Equal 'Param:ShipmentNumber;Param:SCAC;ID;Scac' (ConvertTo-BudexChangeSpec -Changes $c) 'a repeat is dropped, the spec round-trips'
    Assert-True $c[0].IsParam; Assert-Equal 'ShipmentNumber' $c[0].Name; Assert-True (-not $c[2].IsParam); Assert-Equal 'ID' $c[2].Name
    Assert-Equal 0 @(ConvertFrom-BudexChangeTokens -Text '').Count
    Assert-Throws { ConvertFrom-BudexChangeTokens -Text 'Param:' } "is not 'Param:<Name>' or an element name"
    Assert-Throws { ConvertFrom-BudexChangeTokens -Text '1bad' } 'is not'
    Assert-Equal '(<Param Name="SCAC" Value=")([^"]*)("\s*/>)' (Get-BudexChangePattern -Change $c[1])
    Assert-Equal '(<Scac>)([^<]*)(</Scac>)' (Get-BudexChangePattern -Change $c[3])
    Assert-Equal 'shipmentNumber' (Get-BudexChangeSource -Config $raw22 -Change $c[0])
    Assert-Equal 'carrier' (Get-BudexChangeSource -Config $raw22 -Change $c[1]) 'Param SCAC'
    Assert-Equal 'loadId' (Get-BudexChangeSource -Config $raw22 -Change $c[2]) 'element ID'
    Assert-Equal 'carrier' (Get-BudexChangeSource -Config $raw22 -Change $c[3]) 'element Scac - the same name as a Param, its own map'
    Assert-Equal 'location' (Get-BudexChangeSource -Config $raw22 -Change (@(ConvertFrom-BudexChangeTokens -Text 'Param:LocationID')[0]))
    Assert-Equal 'loadStatus;loadStartDate;loadEndDate' (@(ConvertFrom-BudexChangeTokens -Text 'Param:Status;Param:StartDate;Param:EndDate' | ForEach-Object { Get-BudexChangeSource -Config $raw22 -Change $_ }) -join ';')
    Assert-Throws { Get-BudexChangeSource -Config $raw22 -Change (@(ConvertFrom-BudexChangeTokens -Text 'Param:Nope')[0]) } 'paramSources does not say what Param:Nope takes'
    Assert-Throws { Get-BudexChangeSource -Config $raw22 -Change (@(ConvertFrom-BudexChangeTokens -Text 'Tsp')[0]) } 'elementSources does not say what Tsp takes'
    $bad = $raw22 | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $bad.performance.budex.elementSources | Add-Member -NotePropertyName 'Seq' -NotePropertyValue 'teleport' -Force
    Assert-Throws { Get-BudexChangeSource -Config $bad -Change (@(ConvertFrom-BudexChangeTokens -Text 'Seq')[0]) } "is 'teleport' - one of"
    Assert-True (Test-BudexChangesNeedShipment -Config $raw22 -Changes $c)
    Assert-True (-not (Test-BudexChangesNeedShipment -Config $raw22 -Changes @(ConvertFrom-BudexChangeTokens -Text 'Param:LocationID')))
    Assert-True (Test-BudexChangesNeedLocation -Config $raw22 -Changes @(ConvertFrom-BudexChangeTokens -Text 'Param:LocationID'))
    Assert-Equal 'shipmentNumber;carrier;loadId;loadStatus;loadStartDate;loadEndDate;location' ((Get-BudexSourceKinds) -join ';')
    # The config: the six locations, the three status texts, the two date columns.
    Assert-Equal 'GRAN;LA;STL;OHCO;FCL;BLDV' ((Get-BudexLocations -Config $raw22) -join ';') 'owner: GRAN, LA, STL, OHCO, FCL, BLDV'
    Assert-Equal 'Tendered' (Get-BudexStatusText -Config $raw22 -StatusName 'tendered'); Assert-Equal 'In Transit' (Get-BudexStatusText -Config $raw22 -StatusName 'IN_TRANSIT'); Assert-Equal 'Accepted' (Get-BudexStatusText -Config $raw22 -StatusName 'TENDER_ACCEPTED')
    Assert-Throws { Get-BudexStatusText -Config $raw22 -StatusName 'OPEN' } 'names no request text for OPEN'
    $d = Get-BudexLoadDates -Config $raw22
    Assert-Equal 'STRD_DTT' $d['loadStartDate'].Column; Assert-Equal '000000' $d['loadStartDate'].Time; Assert-Equal 'END_DTT' $d['loadEndDate'].Column; Assert-Equal '235959' $d['loadEndDate'].Time
    Assert-Equal 'STRD_DTT;END_DTT' ((Get-BudexLoadDateColumns -Config $raw22) -join ';')
    Assert-Equal 0 @(Get-BudexLocations -Config ([pscustomobject]@{})).Count 'no config, no locations'
    Assert-Equal 'STRD_DTT' (Get-BudexLoadDates -Config ([pscustomobject]@{}))['loadStartDate'].Column 'the defaults stand without config'
}

It 'Import-BudexScenarios validates every row - a BudXRequest with its Action, every change the payload carries with a source, statuses for a shipment-bound row and none for a location row - and Group-BudexRowsByKind refuses a kind whose rows disagree or repeat a payload' {
    $good = Write-Reg22 'good.csv' @(
        ('GETAVAILABLE,Y,GetAvailable,,GetAvailable,TENDERED;IN_TRANSIT;TENDER_ACCEPTED,Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate,' + (ConvertTo-HarnessCsvCell $getAvail22)),
        ('GETLOCDETAILS,Y,GetLocDetails,BUDEX_GETLOCDETAIL,,,Param:LocationID,' + (ConvertTo-HarnessCsvCell $getLoc22)),
        ('ACCEPT,Y,Accept,BUDEX_ACCEPT_DECLINE,CarrierUpdate,Tendered;In Transit;Tender Accepted,ID;Scac,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'Accept'))),
        ('DECLINE,N,Decline,BUDEX_ACCEPT_DECLINE,CarrierUpdate,TENDERED;IN_TRANSIT;TENDER_ACCEPTED,ID;Scac,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'Decline'))))
    $rows = @(Import-BudexScenarios -Path $good -Config $raw22)
    Assert-Equal 'GETAVAILABLE;GETLOCDETAILS;ACCEPT' (@($rows | ForEach-Object { $_.ScenarioId }) -join ';') 'a disabled row is not loaded'
    Assert-Equal 4 @(Import-BudexScenarios -Path $good -Config $raw22 -IncludeDisabled).Count
    Assert-Equal 'BUDEX_GETAVAILABLE' $rows[0].Kind 'blank kind = BUDEX_<id>'; Assert-Equal 'GetAvailable' $rows[0].Action 'a blank action column takes the payload''s'
    Assert-Equal 'TENDERED;IN_TRANSIT;TENDER_ACCEPTED' ($rows[0].Statuses -join ';'); Assert-Equal '310;335;320' ($rows[0].StatusIds -join ';')
    Assert-Equal 'TENDERED;IN_TRANSIT;TENDER_ACCEPTED' ($rows[2].Statuses -join ';') 'the brief''s spellings resolve through the status map'
    Assert-True $rows[0].NeedsShipment; Assert-True (-not $rows[1].NeedsShipment); Assert-True $rows[1].NeedsLocation; Assert-Equal 0 @($rows[1].Statuses).Count
    Assert-Equal 'Param:LocationID' (ConvertTo-BudexChangeSpec -Changes $rows[1].Changes)
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b1.csv' @('X,Y,x,,GetAvailable,,Param:ShipmentNumber,' + (ConvertTo-HarnessCsvCell $getAvail22))) -Config $raw22 } 'statuses is blank - the row takes a shipment'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b2.csv' @('X,Y,x,,GetLocDetail,TENDERED,Param:LocationID,' + (ConvertTo-HarnessCsvCell $getLoc22))) -Config $raw22 } 'takes no shipment value - it has no status'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b3.csv' @('X,Y,x,,GetLocDetail,,Param:TripID,' + (ConvertTo-HarnessCsvCell $getLoc22))) -Config $raw22 } 'the payload has no <Param Name="TripID"'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b4.csv' @('X,Y,x,,CarrierUpdate,TENDERED,ID;Nope,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'SET')))) -Config $raw22 } 'the payload has no <Nope>'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b5.csv' @('X,Y,x,,CarrierUpdate,TENDERED,ID;Tsp,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'SET')))) -Config $raw22 } 'elementSources does not say what Tsp takes'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b6.csv' @('X,Y,x,,GetLocDetail,,Param:LocationID,' + (ConvertTo-HarnessCsvCell ($getLoc22.Replace('GetLocDetail', 'Other'))))) -Config $raw22 } "action column 'GetLocDetail' but the payload's <Action> is 'Other'"
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b7.csv' @('X,Y,x,,,,Param:LocationID,<a><Action>X</Action><Param Name="LocationID" Value=""/></a>')) -Config $raw22 } 'not a <BudXRequest> message'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b8.csv' @('X,Y,x,,,TENDERED,Param:ShipmentNumber,' + (ConvertTo-HarnessCsvCell ($getAvail22 + '<x>')))) -Config $raw22 } 'not well-formed XML'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b9.csv' @('X,Y,x,,,TENDERED,,' + (ConvertTo-HarnessCsvCell $getAvail22))) -Config $raw22 } 'change_elements is empty'
    Assert-Throws { Import-BudexScenarios -Path (Write-Reg22 'b10.csv' @('X,Y,x,,,SOMEWHERE,Param:ShipmentNumber,' + (ConvertTo-HarnessCsvCell $getAvail22))) -Config $raw22 } 'not an operational status'
    Assert-Throws { Import-BudexScenarios -Path (Join-Path $dir22 'missing.csv') -Config $raw22 } 'Budex registry not found'
    # Grouping.
    $all = @(Import-BudexScenarios -Path $good -Config $raw22 -IncludeDisabled)
    $g = Group-BudexRowsByKind -Rows $all
    Assert-Equal 'BUDEX_GETAVAILABLE;BUDEX_GETLOCDETAIL;BUDEX_ACCEPT_DECLINE' (@($g.Keys) -join ';'); Assert-Equal 2 @($g['BUDEX_ACCEPT_DECLINE']).Count
    $dup = $all[3].PSObject.Copy(); $dup.Payload = $all[2].Payload
    Assert-Throws { Group-BudexRowsByKind -Rows @($all[2], $dup) } 'SAME payload byte for byte'
    $other = $all[3].PSObject.Copy(); $other.Statuses = @('TENDERED')
    Assert-Throws { Group-BudexRowsByKind -Rows @($all[2], $other) } 'different statuses'
    $mixed = $all[1].PSObject.Copy(); $mixed.Kind = 'BUDEX_ACCEPT_DECLINE'
    Assert-Throws { Group-BudexRowsByKind -Rows @($all[2], $mixed) } 'some of its rows .* take a shipment and some do not'
    # The kinds from such a registry.
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $c.registries.budex = $good
    $kinds = @(Get-BudexPerformanceKinds -Config $c)
    Assert-Equal 'BUDEX_GETAVAILABLE;BUDEX_GETLOCDETAIL;BUDEX_ACCEPT_DECLINE' (@($kinds | ForEach-Object { $_.Kind }) -join ';')
    Assert-Equal 'Budex GetAvailable;Budex GetLocDetails;Budex Accept/Decline' (@($kinds | ForEach-Object { $_.Label }) -join ';')
    foreach ($k in $kinds) { Assert-Equal 'MODIFY' $k.MsgType; Assert-Equal 'budex' $k.RegistryKey; Assert-True (Test-PerformanceKindIsFlow $k); Assert-True ($null -ne $k.Budex) }
    Assert-Equal 'TENDERED / IN_TRANSIT / TENDER_ACCEPTED' $kinds[0].Status; Assert-Equal '' $kinds[1].Status 'a location kind has no status'
    Assert-Equal 'database' $kinds[0].Source; Assert-Equal 'locations' $kinds[1].Source
    Assert-Match $kinds[0].Target 'spread equally'; Assert-Match $kinds[1].Target 'the 6 locations \(GRAN, LA, STL, OHCO, FCL, BLDV\) in turn, each used equally - no shipment, no database'
    Assert-Match $kinds[0].Description 'Param:SCAC = carrier'; Assert-Match $kinds[2].Description 'ID = loadId, Scac = carrier'
    Assert-Equal 1 @($kinds[2].Rows).Count 'the disabled Decline row is out of the kind'
    Assert-Equal 'BUDEX_ACCEPT_DECLINE' (Get-AnyPerformanceKind -Config $c -Kind 'Budex Accept/Decline').Kind 'the label resolves'
    $c.registries.budex = (Join-Path $dir22 'missing.csv')
    Assert-Equal 0 @(Get-BudexPerformanceKinds -Config $c).Count 'no registry, no Budex kinds'
    Assert-Equal 'Budex Other' (ConvertTo-BudexKindLabel -Kind 'BUDEX_OTHER')
}

It 'the shipped Budex registry: the owner''s eight payloads in four kinds - GetAvailable, GetLocDetail, Accept/Decline (2), Other (4) - the carrier updates taking the load id and carrier, GetAvailable the number / carrier / status / dates, GetLocDetail a location; no drift from the sheet' {
    if (-not (Test-Path $budexCsv22)) { return }
    $rows = @(Import-BudexScenarios -Path $budexCsv22 -Config $raw22 -IncludeDisabled)
    Assert-Equal 'GETAVAILABLE;GETLOCDETAILS;ACCEPT;DECLINE;ARRIVALTSPUPD;SET;TSPUPD;SHIPTSP' (@($rows | ForEach-Object { $_.ScenarioId }) -join ';')
    Assert-Equal 'BUDEX_GETAVAILABLE;BUDEX_GETLOCDETAIL;BUDEX_ACCEPT_DECLINE;BUDEX_ACCEPT_DECLINE;BUDEX_OTHER;BUDEX_OTHER;BUDEX_OTHER;BUDEX_OTHER' (@($rows | ForEach-Object { $_.Kind }) -join ';') 'the sheet''s headings group the rows'
    Assert-Equal 'GetAvailable;GetLocDetail;CarrierUpdate;CarrierUpdate;CarrierUpdate;CarrierUpdate;CarrierUpdate;CarrierUpdate' (@($rows | ForEach-Object { $_.Action }) -join ';')
    Assert-Equal 'Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate' (ConvertTo-BudexChangeSpec -Changes $rows[0].Changes)
    Assert-Equal 'Param:LocationID' (ConvertTo-BudexChangeSpec -Changes $rows[1].Changes)
    foreach ($r in @($rows[2..7])) {
        Assert-Equal 'ID;Scac' (ConvertTo-BudexChangeSpec -Changes $r.Changes) "$($r.ScenarioId): the load id and the carrier"
        Assert-Equal 'TENDERED;IN_TRANSIT;TENDER_ACCEPTED' ($r.Statuses -join ';') "$($r.ScenarioId): Tendered, In Transit, Accepted"
        Assert-Match $r.Payload ('<Response>' + $r.Name + '</Response>') "$($r.ScenarioId): the Response names the update"
        Assert-True $r.Enabled
    }
    Assert-True (-not $rows[1].NeedsShipment) 'GetLocDetail takes no shipment'
    $kinds = @(Get-AllPerformanceKinds -Config $raw22 -HarnessRoot $RepoRoot | Where-Object { $_.RegistryKey -eq 'budex' })
    Assert-Equal 'BUDEX_GETAVAILABLE;BUDEX_GETLOCDETAIL;BUDEX_ACCEPT_DECLINE;BUDEX_OTHER' (@($kinds | ForEach-Object { $_.Kind }) -join ';') 'the owner''s four'
    Assert-Equal 'Budex GetAvailable;Budex GetLocDetails;Budex Accept/Decline;Budex Other' (@($kinds | ForEach-Object { $_.Label }) -join ';')
    Assert-Equal '1;1;2;4' (@($kinds | ForEach-Object { @($_.Rows).Count }) -join ';')
    Assert-Equal 'BUDEX_OTHER' (Get-AnyPerformanceKind -Config $raw22 -Kind 'budex other' -HarnessRoot $RepoRoot).Kind
    # Drift: the shipped file is what the tool derives from the sheet.
    $sheet = Join-Path $RepoRoot 'scenarios-template.xlsx'
    if (Test-Path $sheet) {
        $derived = Join-Path $dir22 'budex-derived.csv'
        & (Join-Path $RepoRoot 'tools/Import-BudexSheet.ps1') -SheetPath $sheet -OutPath $derived -ConfigPath $TestConfig -Force 6>$null
        Assert-Equal ([System.IO.File]::ReadAllText($budexCsv22)) ([System.IO.File]::ReadAllText($derived)) 'scenarios-budex.csv drifted from the Budex sheet - re-run tools\Import-BudexSheet.ps1 -OutPath scenarios-budex.csv -Force'
    }
}

It 'Get-BudexShipmentValues reads a pool row into the request''s values (status text, the load''s dates as yyyyMMdd + the configured time) and says why a value is blank; New-BudexPayload writes only the listed changes, escaped, and refuses a blank value by name; Test-BudexPayload proves it and fails any other byte' {
    $s = New-Ship22 -Num '95010815' -Load '23761015' -Status 'TENDERED' -Carrier 'UP' -Start '2026-11-02 08:00:00' -End '2026-11-09 08:00:00.0000000'
    $sv = Get-BudexShipmentValues -Config $raw22 -Shipment $s
    Assert-Equal '95010815' $sv.Values['shipmentNumber']; Assert-Equal 'UP' $sv.Values['carrier']; Assert-Equal '23761015' $sv.Values['loadId']
    Assert-Equal 'Tendered' $sv.Values['loadStatus'] 'the request''s spelling'
    Assert-Equal '20261102000000' $sv.Values['loadStartDate'] 'STRD_DTT date, whole day from 000000'
    Assert-Equal '20261109235959' $sv.Values['loadEndDate'] 'END_DTT date to 235959 (fractions tolerated)'
    Assert-Equal '' $sv.Values['location']; Assert-Match $sv.Why['location'] 'offers no location'
    $bare = [pscustomobject]@{ ShipmentNumber = '95010816'; LoadId = ''; StatusName = 'OPEN'; Carrier = '' }
    $bv = Get-BudexShipmentValues -Config $raw22 -Shipment $bare
    Assert-Equal '' $bv.Values['carrier']; Assert-Match $bv.Why['carrier'] 'no carrier'; Assert-Match $bv.Why['loadId'] 'no load'
    Assert-Match $bv.Why['loadStatus'] 'names no request text for OPEN'; Assert-Match $bv.Why['loadStartDate'] 'carries no STRD_DTT column'
    Assert-Match (Get-BudexShipmentValues -Config $raw22 -Shipment (New-Ship22 -Num '1' -Load '2' -Status 'TENDERED' -Carrier 'X' -Start '' -End 'yesterday')).Why['loadEndDate'] 'not a date-time'
    Assert-Equal ([datetime]'2026-11-02 08:00:00') (ConvertFrom-BudexDbDate -Value '2026-11-02 08:00:00')
    Assert-Equal ([datetime]'2026-11-02') (ConvertFrom-BudexDbDate -Value '20261102')
    # The builder, on the GetAvailable template: five Params, nothing else; SCAC becomes the bare carrier.
    $changes = @(ConvertFrom-BudexChangeTokens -Text 'Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate')
    $b = New-BudexPayload -Template $getAvail22 -Changes $changes -Values $sv.Values -Why $sv.Why -Config $raw22
    Assert-Match $b.Text '<Param Name="ShipmentNumber" Value="95010815"/>'
    Assert-Match $b.Text '<Param Name="SCAC" Value="UP"/>' 'the bare carrier code (the template had " SFIK,")'
    Assert-Match $b.Text '<Param Name="Status" Value="Tendered"/>'
    Assert-Match $b.Text '<Param Name="StartDate" Value="20261102000000"/><Param Name="EndDate" Value="20261109235959"/>'
    Assert-Match $b.Text '<Param Name="DateType" Value="Pull Date"/>' 'an unlisted Param keeps the template value'
    Assert-Match $b.Text '<Param Name="OrderNbr" Value=""/>'
    Assert-Equal 5 @($b.Applied).Count; Assert-Equal 'UP' $b.Written['Param:SCAC']
    Assert-Equal 0 @(Test-BudexPayload -PayloadText $b.Text -TemplateText $getAvail22 -Changes $changes -Expected ([hashtable]$b.Written)).Count 'the proof passes'
    # A carrier update: ID and Scac; the rest (Tsp, UsrID, Response) untouched.
    $cu = New-CarrierUpdate22 -Response 'Accept'
    $cc = @(ConvertFrom-BudexChangeTokens -Text 'ID;Scac')
    $cb = New-BudexPayload -Template $cu -Changes $cc -Values @{ loadId = '23761015'; carrier = 'NAFL' } -Config $raw22
    Assert-Match $cb.Text '<ID>23761015</ID><Type>Load</Type><Response>Accept</Response><Seq/><Tsp>20241113140000</Tsp><Scac>NAFL</Scac>'
    Assert-Equal 0 @(Test-BudexPayload -PayloadText $cb.Text -TemplateText $cu -Changes $cc -Expected @{ 'ID' = '23761015'; 'Scac' = 'NAFL' }).Count
    # Escaping: a value with XML specials is escaped on the way in and proved escaped.
    $eb = New-BudexPayload -Template $getLoc22 -Changes @(ConvertFrom-BudexChangeTokens -Text 'Param:LocationID') -Values @{ location = 'A&B"' } -Config $raw22
    Assert-Match $eb.Text '<Param Name="LocationID" Value="A&amp;B&quot;"/>'
    Assert-Equal 0 @(Test-BudexPayload -PayloadText $eb.Text -TemplateText $getLoc22 -Changes @(ConvertFrom-BudexChangeTokens -Text 'Param:LocationID') -Expected @{ 'Param:LocationID' = 'A&B"' }).Count
    # Refusals: a blank value by name with the reason; a change the template lacks.
    Assert-Throws { New-BudexPayload -Template $cu -Changes $cc -Values @{ loadId = '1'; carrier = '' } -Why @{ carrier = 'the load has no carrier' } -Config $raw22 } 'Scac takes the carrier, which is blank - the load has no carrier'
    Assert-Throws { New-BudexPayload -Template $getLoc22 -Changes $cc -Values @{ loadId = '1'; carrier = 'X' } -Config $raw22 } 'the template has no ID to write'
    Assert-Throws { New-BudexPayload -Template $getAvail22 -Changes $changes -Values $bv.Values -Why $bv.Why -Config $raw22 } 'Param:SCAC takes the carrier, which is blank - the load has no carrier'
    # The proof fails every way a message can be wrong.
    $moved = $b.Text.Replace('<Param Name="DateType" Value="Pull Date"/>', '<Param Name="DateType" Value="Ship Date"/>')
    Assert-Match (@(Test-BudexPayload -PayloadText $moved -TemplateText $getAvail22 -Changes $changes -Expected ([hashtable]$b.Written)) -join ' | ') 'outside the allowed change'
    $wrong = [hashtable]$b.Written; $wrong = @{} + $wrong; $wrong['Param:SCAC'] = 'WENL'
    Assert-Match (@(Test-BudexPayload -PayloadText $b.Text -TemplateText $getAvail22 -Changes $changes -Expected $wrong) -join ' | ') 'Param:SCAC is \[UP\] but the run says \[WENL\]'
    Assert-Match (@(Test-BudexPayload -PayloadText ($b.Text + '<x>') -TemplateText $getAvail22 -Changes $changes -Expected ([hashtable]$b.Written)) -join ' | ') 'not well-formed XML'
    Assert-Match (@(Test-BudexPayload -PayloadText $b.Text -TemplateText $getAvail22 -Changes $changes -Expected @{}) -join ' | ') 'no expected value to prove'
    # The expected values from a manifest row: identity columns for the number / carrier / load id, AppliedValues for the rest.
    $row = [pscustomobject]@{ LegacyShipNum = '95010815'; Carrier = 'UP'; SystemLoadId = '23761015'; AppliedValues = 'Param:Status=Tendered;Param:StartDate=20261102000000;Param:EndDate=20261109235959' }
    $ev = Get-BudexExpectedValues -Config $raw22 -Changes $changes -Row $row
    Assert-Equal 0 @($ev.Problems).Count; Assert-Equal '95010815' $ev.Expected['Param:ShipmentNumber']; Assert-Equal 'UP' $ev.Expected['Param:SCAC']; Assert-Equal 'Tendered' $ev.Expected['Param:Status']; Assert-Equal '20261109235959' $ev.Expected['Param:EndDate']
    $ev2 = Get-BudexExpectedValues -Config $raw22 -Changes $changes -Row ([pscustomobject]@{ LegacyShipNum = '95010815'; Carrier = ''; SystemLoadId = ''; AppliedValues = 'Param:Status=Tendered' })
    Assert-Match ($ev2.Problems -join ' | ') 'Param:SCAC takes the carrier but the manifest row names none'
    Assert-Match ($ev2.Problems -join ' | ') 'Param:StartDate takes the loadStartDate but the manifest''s AppliedValues does not record it'
}

It 'Write-BudexRunFiles: a shipment kind deals the pool over its rows in turn (equal shares, alternating, each proved against ITS template), a location kind cycles N over the locations equally with no shipment; the manifest has the usual shape (MsgType MODIFY, PayloadKind BUDEX, RunKind PERFORMANCE); Test-Payload proves both and fails a touched byte' {
    $reg = Write-Reg22 'run-reg.csv' @(
        ('ACCEPT,Y,Accept,BUDEX_ACCEPT_DECLINE,CarrierUpdate,TENDERED;IN_TRANSIT;TENDER_ACCEPTED,ID;Scac,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'Accept'))),
        ('DECLINE,Y,Decline,BUDEX_ACCEPT_DECLINE,CarrierUpdate,TENDERED;IN_TRANSIT;TENDER_ACCEPTED,ID;Scac,' + (ConvertTo-HarnessCsvCell (New-CarrierUpdate22 -Response 'Decline' -LoadId '23703328' -Scac 'HJCS'))),
        ('GETAVAILABLE,Y,GetAvailable,,GetAvailable,TENDERED;IN_TRANSIT;TENDER_ACCEPTED,Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate,' + (ConvertTo-HarnessCsvCell $getAvail22)),
        ('GETLOCDETAILS,Y,GetLocDetails,BUDEX_GETLOCDETAIL,GetLocDetail,,Param:LocationID,' + (ConvertTo-HarnessCsvCell $getLoc22)))
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $c.registries.budex = $reg
    $kinds = @(Get-BudexPerformanceKinds -Config $c)
    $ad = @($kinds | Where-Object { $_.Kind -eq 'BUDEX_ACCEPT_DECLINE' })[0]
    $outRoot = Join-Path $dir22 'budex-out'
    $rd = Join-Path $outRoot 'run-ad'
    $ships = @(
        (New-Ship22 -Num '95010815' -Load '23761015' -Status 'TENDERED' -Carrier 'UP'),
        (New-Ship22 -Num '95010811' -Load '23761012' -Status 'IN_TRANSIT' -Carrier 'WENL'),
        (New-Ship22 -Num '95010824' -Load '23761598' -Status 'TENDER_ACCEPTED' -Carrier 'UP'),
        (New-Ship22 -Num '95010813' -Load '23761014' -Status 'TENDERED' -Carrier 'NAFL'),
        (New-Ship22 -Num '41010822' -Load '23724660' -Status 'IN_TRANSIT' -Carrier 'WENL'))
    $res = Write-BudexRunFiles -Config $raw22 -Rows $ad.Rows -Shipments $ships -RunDir $rd -RunId 'run-ad' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 5 $res.Count; Assert-Equal '' $res.Template 'no single template for a dealt kind'
    Assert-Equal 'templates-budex\ACCEPT.xml;templates-budex\DECLINE.xml' ($res.Templates -join ';')
    foreach ($t in $res.Templates) { Assert-True (Test-Path (Join-Path $rd $t)) "$t travels with the run" }
    Assert-Equal 3 ([int]$res.PerRow['ACCEPT']) 'the first row takes the odd one'; Assert-Equal 2 ([int]$res.PerRow['DECLINE'])
    $m = @(Get-RunManifest $rd)
    Assert-Equal 'ACCEPT_B001;DECLINE_B002;ACCEPT_B003;DECLINE_B004;ACCEPT_B005' (@($m | ForEach-Object { $_.ScenarioId }) -join ';') 'dealt in turn, alternating'
    Assert-Equal 'TENDERED;IN_TRANSIT;TENDER_ACCEPTED;TENDERED;IN_TRANSIT' (@($m | ForEach-Object { Get-RowValue $_ 'Status' }) -join ';') 'each shipment''s own status is the case''s'
    Assert-Equal 'ACCEPT_B001@TENDERED' (Get-RowValue $m[0] 'TestCaseId')
    Assert-Match $m[0].File '^001_ACCEPT_B001_TENDERED_WM_95010815_CarrierUpdate\.xml$'
    for ($i = 0; $i -lt $m.Count; $i++) {
        $row = $m[$i]; $want = $ad.Rows[$i % 2]
        Assert-Equal 'MODIFY' $row.MsgType; Assert-Equal 'MODIFY' (Get-RowValue $row 'Phase'); Assert-Equal 'BUDEX' (Get-RowValue $row 'PayloadKind'); Assert-Equal 'PERFORMANCE' (Get-RowValue $row 'RunKind')
        Assert-Equal 'CarrierUpdate' (Get-RowValue $row 'EnvelopeAction'); Assert-Equal '' (Get-RowValue $row 'Family'); Assert-Equal '' (Get-RowValue $row 'ExpectedStatus')
        Assert-Equal ('templates-budex\{0}.xml' -f $want.ScenarioId) (Get-RowValue $row 'Template') 'each message names ITS row''s template'
        Assert-Equal 'ID;Scac' (Get-RowValue $row 'AppliedFields'); Assert-Equal '' (Get-RowValue $row 'AppliedValues') 'identity values travel in their own columns'
        Assert-Equal $ships[$i].ShipmentNumber $row.LegacyShipNum; Assert-Equal $ships[$i].LoadId (Get-RowValue $row 'SystemLoadId'); Assert-Equal $ships[$i].Carrier (Get-RowValue $row 'Carrier')
        $text = [System.IO.File]::ReadAllText((Join-Path $rd $row.File))
        Assert-Match $text ('<ID>{0}</ID>' -f $ships[$i].LoadId); Assert-Match $text ('<Scac>{0}</Scac>' -f $ships[$i].Carrier)
        $resp = 'Accept'; if ($want.ScenarioId -eq 'DECLINE') { $resp = 'Decline' }
        Assert-Match $text ('<Response>{0}</Response>' -f $resp) 'the row''s own payload went out'
    }
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-ad' 6>$null
    $proof = @(Import-Csv (Join-Path $rd 'verify-payloads.csv'))
    Assert-Equal 'PASS;PASS;PASS;PASS;PASS' (@($proof | ForEach-Object { $_.Result }) -join ';'); Assert-Equal '2;2;2;2;2' (@($proof | ForEach-Object { $_.DiffCount }) -join ';')
    # A Decline swapped for the Accept text fails against ITS template; a changed Tsp fails.
    $f = Join-Path $rd $m[1].File
    [System.IO.File]::WriteAllText($f, ([System.IO.File]::ReadAllText($f)).Replace('<Response>Decline</Response>', '<Response>Accept</Response>'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-ad' 6>$null } 'failed verification'
    Assert-Match ([string](@(Import-Csv (Join-Path $rd 'verify-payloads.csv'))[1].Detail)) 'outside the allowed change'
    Assert-Throws { Write-BudexRunFiles -Config $raw22 -Rows $ad.Rows -Shipments $ships -RunDir $rd -RunId 'run-ad' -Queue 'Q' -QueueLabel 'WM' } 'already has a manifest'
    Assert-Throws { Write-BudexRunFiles -Config $raw22 -Rows $ad.Rows -Shipments @((New-Ship22 -Num '1' -Load '2' -Status 'TENDERED' -Carrier '')) -RunDir (Join-Path $outRoot 'run-noc') -RunId 'run-noc' -Queue 'Q' -QueueLabel 'WM' } 'Scac takes the carrier, which is blank'
    # GetAvailable: the status text and the dates in AppliedValues, proved by Test-Payload.
    $ga = @($kinds | Where-Object { $_.Kind -eq 'BUDEX_GETAVAILABLE' })[0]
    $rg = Join-Path $outRoot 'run-ga'
    $r2 = Write-BudexRunFiles -Config $raw22 -Rows $ga.Rows -Shipments @($ships[0], $ships[1]) -RunDir $rg -RunId 'run-ga' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 'templates-budex\GETAVAILABLE.xml' $r2.Template
    $mg = @(Get-RunManifest $rg)
    Assert-Equal 'Param:Status=Tendered;Param:StartDate=20261102000000;Param:EndDate=20261109235959' (Get-RowValue $mg[0] 'AppliedValues')
    Assert-Equal 'Param:Status=In Transit;Param:StartDate=20261102000000;Param:EndDate=20261109235959' (Get-RowValue $mg[1] 'AppliedValues')
    $gt = [System.IO.File]::ReadAllText((Join-Path $rg $mg[1].File))
    Assert-Match $gt '<Param Name="ShipmentNumber" Value="95010811"/>'; Assert-Match $gt '<Param Name="SCAC" Value="WENL"/>'; Assert-Match $gt '<Param Name="Status" Value="In Transit"/>'
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-ga' 6>$null
    Assert-Equal 'PASS;PASS' (@(Import-Csv (Join-Path $rg 'verify-payloads.csv') | ForEach-Object { $_.Result }) -join ';')
    # A shipment without a date column is refused by name (the pool must read it).
    Assert-Throws { Write-BudexRunFiles -Config $raw22 -Rows $ga.Rows -Shipments @([pscustomobject]@{ ShipmentNumber = '95010815'; LoadId = '1'; StatusName = 'TENDERED'; Carrier = 'UP' }) -RunDir (Join-Path $outRoot 'run-nod') -RunId 'run-nod' -Queue 'Q' -QueueLabel 'WM' } 'Param:StartDate takes the loadStartDate, which is blank - the shipment row carries no STRD_DTT column'
    # GetLocDetail: N over the locations, no shipment, no status; proved; a touched byte fails.
    $gl = @($kinds | Where-Object { $_.Kind -eq 'BUDEX_GETLOCDETAIL' })[0]
    $rl = Join-Path $outRoot 'run-gl'
    $r3 = Write-BudexRunFiles -Config $raw22 -Rows $gl.Rows -Locations @(Get-BudexLocations -Config $raw22) -Count 8 -RunDir $rl -RunId 'run-gl' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 8 $r3.Count; Assert-Equal 2 ([int]$r3.PerLocation['GRAN']); Assert-Equal 2 ([int]$r3.PerLocation['LA']); Assert-Equal 1 ([int]$r3.PerLocation['BLDV'])
    $ml = @(Get-RunManifest $rl)
    Assert-Equal 'GRAN;LA;STL;OHCO;FCL;BLDV;GRAN;LA' (@($ml | ForEach-Object { Get-RowValue $_ 'Location' }) -join ';') 'in turn, each used equally'
    Assert-Equal '' $ml[0].LegacyShipNum 'no shipment'; Assert-Equal '' (Get-RowValue $ml[0] 'Status'); Assert-Equal 'GETLOCDETAILS_B001' (Get-RowValue $ml[0] 'TestCaseId')
    Assert-Equal 'Param:LocationID=OHCO' (Get-RowValue $ml[3] 'AppliedValues')
    Assert-Match $ml[0].File '^001_GETLOCDETAILS_B001_NONE_WM_GRAN_GetLocDetail\.xml$'
    Assert-Match ([System.IO.File]::ReadAllText((Join-Path $rl $ml[5].File))) '<Param Name="LocationID" Value="BLDV"/>'
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-gl' 6>$null
    Assert-Equal 8 @(Import-Csv (Join-Path $rl 'verify-payloads.csv') | Where-Object { $_.Result -eq 'PASS' }).Count
    $fl = Join-Path $rl $ml[2].File
    [System.IO.File]::WriteAllText($fl, ([System.IO.File]::ReadAllText($fl)).Replace('<ContextID>BUDReq</ContextID>', '<ContextID>Other</ContextID>'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-gl' 6>$null } 'failed verification'
    Assert-Throws { Write-BudexRunFiles -Config $raw22 -Rows $gl.Rows -Locations @() -Count 3 -RunDir (Join-Path $outRoot 'run-nol') -RunId 'run-nol' -Queue 'Q' -QueueLabel 'WM' } 'no locations'
    # The sender walks a location run without a status read (dry run), and Verify-Ids finds nothing to look for.
    $dry = & (Join-Path $RepoRoot 'Send-Payloads.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-gl' -MsgTypes MODIFY -DryRun 6>&1 | ForEach-Object { [string]$_ }
    Assert-Match ($dry -join "`n") 'would send'
    Assert-Match ($dry -join "`n") 'Done: 8 sent, 0 skipped, 0 failed'
}

It 'Get-DbShipmentPool -ExtraColumns reads more LD_LEG_T columns off the load row (the Budex dates), appended to the shipped SQL and placed by {EXTRA} in a configured one; a bad name is refused; without it the SQL is as before' {
    $script:pool22Calls = New-Object System.Collections.ArrayList
    $inv = {
        param($url, $user, $sql, $binds)
        [void]$script:pool22Calls.Add([pscustomobject]@{ Sql = $sql; Binds = @($binds) })
        return @("COLS`tSHPM_NUM`tLD_LEG_ID`tCUR_OPTLSTAT_ID`tCARR_CD`tSTRD_DTT`tEND_DTT", "ROW`tS95010815_1_1`t23761015`t310`tUP`t2026-11-02 08:00:00`t2026-11-09 08:00:00", "END`t1")
    }
    $ld = [pscustomobject]@{ Type = 'sqlserver'; JdbcUrl = 'jdbc:sqlserver://h:1;databaseName=d'; User = 'u'; JdbcJar = ''; JavaExe = ''; CredentialTarget = 'X'; ShipmentKeyFormat = 'S{SHIPMENT_ID}_1_1' }
    $got = @(Get-DbShipmentPool -Settings $ld -StatusId 310 -Count 1 -Config $raw22 -Invoker $inv -ExtraColumns @('STRD_DTT', 'END_DTT'))
    Assert-Equal '2026-11-02 08:00:00' $got[0].STRD_DTT; Assert-Equal '2026-11-09 08:00:00' $got[0].END_DTT
    Assert-Match $script:pool22Calls[0].Sql 'A\.TO_SHPG_LOC_CD, C\.STRD_DTT, C\.END_DTT FROM SHPM_T' 'appended to the select list'
    Assert-Match (Get-DbShipmentPoolSql -Config $raw22 -Settings $ld) 'A\.TO_SHPG_LOC_CD FROM SHPM_T' 'without extras the SQL is as before'
    Assert-Throws { Get-DbShipmentPoolSql -Config $raw22 -Settings $ld -ExtraColumns @('STRD_DTT; DROP') } 'is not a column name'
    $cfgSql = $raw22 | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $cfgSql.performance.edi | Add-Member -NotePropertyName poolSql -NotePropertyValue ([pscustomobject]@{ sqlserver = 'SELECT X{EXTRA} FROM T WHERE S = ? {CARRIER}' }) -Force
    Assert-Equal 'SELECT X, C.END_DTT FROM T WHERE S = ? AND C.CARR_CD IS NOT NULL' (Get-DbShipmentPoolSql -Config $cfgSql -Settings $ld -ExtraColumns @('END_DTT'))
    $spread = Get-DbShipmentPoolSpread -Settings $ld -StatusIds @(310) -Count 1 -Config $raw22 -Invoker $inv -RequireCarrier $true -ExtraColumns @('STRD_DTT')
    Assert-Equal '2026-11-02 08:00:00' $spread.Taken[0].STRD_DTT 'the spread passes them through'
    $sv = Get-BudexShipmentValues -Config $raw22 -Shipment $got[0]
    Assert-Equal '20261102000000' $sv.Values['loadStartDate']; Assert-Equal '20261109235959' $sv.Values['loadEndDate']
}

It 'the wiring: New-PerformanceRun builds a Budex kind from one spread pool with the date columns (or from the locations, no database) and never sends; Test-Payload has the BUDEX branch; Send-Payloads reads no status for a message to no shipment; Verify-Ids skips such rows; the UI shows the kind''s Target; the import tool keeps the owner''s decisions as named defaults' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'New-PerformanceRun.ps1'))
    Assert-Match $t '\$isBudex = \$k\.PSObject\.Properties\[''Budex''\] -and \$k\.Budex'
    Assert-Match $t 'if \(\$isBudex -and -not \$k\.NeedsShipment\) \{' 'a location kind takes its own branch'
    Assert-True ($t.IndexOf('if ($isBudex -and -not $k.NeedsShipment) {') -lt $t.IndexOf('# The load database of the queue')) 'before the database is opened - no database'
    Assert-Match $t 'Write-BudexRunFiles -Config \$cfg -Rows \$rows -Locations \$locs -Count \$Count -RunDir \$runDir -RunId \$RunId -Queue \$queueName -QueueLabel \$queueLabel'
    Assert-Match $t '\} elseif \(\$isBudex\) \{'
    Assert-Match $t '\$dateCols = @\(Get-BudexLoadDateColumns -Config \$cfg\)'
    Assert-Match $t 'Get-DbShipmentPoolSpread -Settings \$ldSsm -StatusIds \$ids -Count \$want -KeyPattern \$pattern -RequireCarrier \$true -ExtraColumns \$dateCols' 'one pool, spread over the statuses, with a carrier and the dates'
    Assert-Match $t 'Write-BudexRunFiles -Config \$cfg -Rows \$rows -Shipments \$pool -RunDir \$runDir -RunId \$RunId -Queue \$queueName -QueueLabel \$queueLabel' 'dealt by Write-BudexRunFiles'
    Assert-True ($t -notmatch 'Send-MqPayload|& \(Join-Path \$root ''Send-Payloads') 'it builds, it never sends'
    $tp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Test-Payload.ps1'))
    Assert-Match $tp "elseif \(\`$payloadKind -eq 'BUDEX'\) \{" 'the BUDEX branch'
    Assert-Match $tp 'Get-BudexExpectedValues -Config \$cfg -Changes \$bxChanges -Row \$row'
    Assert-Match $tp 'Test-BudexPayload -PayloadText \$text -TemplateText \(\[System\.IO\.File\]::ReadAllText\(\$tpl\)\) -Changes \$bxChanges -Expected \$bxExpected'
    $sp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $sp "if \(\`$ship -eq ''\) \{ \`$after = \[pscustomobject\]@\{ Name = 'N/A \(no shipment\)'; Error = '' \} \}" 'a message to no shipment: nothing read, never a failure'
    Assert-Match $sp "if \(\`$after\.Name -eq 'DELETED' -or \`$ship -eq ''\) \{ \`$facts =" 'and no facts read'
    $vi = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Verify-Ids.ps1'))
    Assert-Match $vi "if \(\`$id -eq ''\) \{ \`$noShipment\+\+; continue \}" 'no id to look for'
    Assert-Match $vi 'no shipment ids in this run - nothing to verify'
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u 'if \(\$kinfo\.PSObject\.Properties\[''Target''\] -and "\$\(\$kinfo\.Target\)" -ne ''''\) \{ \$where = \[string\]\$kinfo\.Target \}' 'the list page says what the kind goes to'
    Assert-Match $u 'if \(\$pk\.PSObject\.Properties\[''Target''\] -and "\$\(\$pk\.Target\)" -ne ''''\) \{ \$to = \[string\]\$pk\.Target \}' 'the startup log too'
    Assert-Match $u 'Send-Line \("  location \{0\}  \{1\} \(\{2\}\)" -f \$e\.Location, \$e\.Action, \$e\.Flow\)' 'a location row lists its location'
    Assert-True ($u -notmatch 'Write-BudexRunFiles|New-BudexPayload|Get-BudexLocations|Import-BudexScenarios') 'the window builds nothing itself'
    $it = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tools/Import-BudexSheet.ps1'))
    Assert-True ($it -notmatch '\[string\]\s*\$\w+\s*=\s*\(Join-Path \$PSScriptRoot') 'no $PSScriptRoot default in the param block'
    Assert-Match $it "\[hashtable\] \`$KindOn = @\{ '\*accept\*decline\*' = 'BUDEX_ACCEPT_DECLINE'; '\*other\*' = 'BUDEX_OTHER' \}" 'the owner''s two combined kinds'
    Assert-Match $it "'GetAvailable'  = 'Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate'" 'the brief, by Action'
    Assert-Match $it "'CarrierUpdate' = 'ID;Scac'"
    Assert-Match $it "\[string\[\]\] \`$Statuses = @\('TENDERED', 'IN_TRANSIT', 'TENDER_ACCEPTED'\)" 'Tendered, In Transit, Accepted'
    Assert-Match $it 'Group-BudexRowsByKind -Rows \$back' 'proved through the loader and the grouping before writing'
    $lib = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Performance.Common.ps1'))
    Assert-True ($lib -notmatch 'GetNewClosure') 'no closures in lib code'
    $cfgText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'config.json'))
    Assert-Match $cfgText '"budex": "scenarios-budex.csv"' 'the registry is named in config'
}

It 'the Budex queue (owner, 2026-11-03: "only for these 4 thats PCS.WM.SCI.PAYLOAD"): labelled SCI, on the AZURE_TMS profile beside the WM / ASB carrier (the swap tool leaves it alone), carried by every Budex kind; New-PerformanceRun takes it when -Queue is blank and refuses another by name; the UI moves the Queue box to it' {
    Assert-Equal 'SCI' (Get-QueueLabel -Config $raw22 -QueueName 'PCS.WM.SCI.PAYLOAD') 'routing.queueLabels'
    Assert-Equal 'PCS.WM.SCI.PAYLOAD' (@(Get-QueueTargets -Config $raw22 -QueueColumn 'SCI') -join ';') 'the label resolves'
    Assert-Equal 'AZURE_TMS' (Get-QueueProfile -Config $raw22 -Queue 'PCS.WM.SCI.PAYLOAD') 'it feeds the Azure SQL TMS (owner, 2026-11-03)'
    $pair = Get-AzureQueuePair
    Assert-True ((Get-QueuesForRuleKey -Config $raw22 -Key 'AZURE_TMS') -contains 'PCS.WM.SCI.PAYLOAD') 'a second carrier of the profile, outside the WM / ASB pair'
    Assert-Equal 'PCS.WM.SCI.PAYLOAD' (Get-BudexQueue -Config $raw22)
    Assert-Equal '' (Get-BudexQueue -Config ([pscustomobject]@{})) 'unset = wherever the caller says'
    $r = Resolve-HarnessConfigForQueue -Config $raw22 -Queue 'PCS.WM.SCI.PAYLOAD'
    Assert-Equal 'AZURE_TMS' $r._resolvedProfile 'the database and the status API come through the profile'
    Assert-Equal 'sqlserver' $r.loadDatabase.type
    if (Test-Path $budexCsv22) {
        foreach ($k in @(Get-BudexPerformanceKinds -Config $raw22 -HarnessRoot $RepoRoot)) {
            Assert-Equal 'PCS.WM.SCI.PAYLOAD' $k.Queue "$($k.Kind) carries the queue"; Assert-Equal 'SCI' $k.QueueLabel
            Assert-Match $k.Description 'on SCI = PCS\.WM\.SCI\.PAYLOAD only'
        }
        # Headless: blank -Queue takes it; another queue is refused by name before anything is built.
        $script = Join-Path $RepoRoot 'New-PerformanceRun.ps1'
        $outRoot = Join-Path $dir22 'npr-q'
        & $script -ConfigPath $TestConfig -Kind BUDEX_GETLOCDETAIL -Count 2 -RunId run-q -OutRoot $outRoot -StateDir (Join-Path $dir22 'npr-q-state') 6>$null
        $m = @(Get-RunManifest (Join-Path $outRoot 'run-q'))
        Assert-Equal 'PCS.WM.SCI.PAYLOAD;PCS.WM.SCI.PAYLOAD' (@($m | ForEach-Object { $_.Queue }) -join ';'); Assert-Equal 'SCI' (Get-RowValue $m[0] 'QueueLabel')
        Assert-Throws { & $script -ConfigPath $TestConfig -Kind BUDEX_GETLOCDETAIL -Count 2 -Queue WM -RunId run-q2 -OutRoot $outRoot -StateDir (Join-Path $dir22 'npr-q-state') 6>$null } 'goes to SCI = PCS\.WM\.SCI\.PAYLOAD only'
        Assert-True (-not (Test-Path (Join-Path $outRoot 'run-q2'))) 'nothing built'
        & $script -ConfigPath $TestConfig -Kind BUDEX_GETLOCDETAIL -Count 1 -Queue SCI -RunId run-q3 -OutRoot $outRoot -StateDir (Join-Path $dir22 'npr-q-state') 6>$null
        Assert-Equal 1 @(Get-RunManifest (Join-Path $outRoot 'run-q3')).Count '-Queue SCI is the same queue'
    }
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'New-PerformanceRun.ps1'))
    Assert-Match $t 'if \(\$queueCol -eq '''' -and \$kindQueue -ne ''''\) \{ \$queueCol = \$kindQueue \}'
    Assert-Match $t 'if \(\$kindQueue -ne '''' -and \$queueName -ne \$kindQueue\) \{'
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u 'if \(\$script:ConfigOk -and \$cboQueue\.Enabled -and \$kinfo\.PSObject\.Properties\[''Queue''\] -and "\$\(\$kinfo\.Queue\)" -ne '''' -and \(Get-SelectedQueue\) -ne \[string\]\$kinfo\.Queue\) \{' 'the box moves to the kind''s queue'
    $sw = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tools/Swap-WmAsbQueues.ps1'))
    Assert-Match $sw 'Where-Object \{ \$pair -contains \$_ \}' 'the swap tool only looks at the WM / ASB pair, so the SCI line is left alone'
}
