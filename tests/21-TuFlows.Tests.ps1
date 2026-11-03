# TU STATUS MESSAGES TO EXISTING SHIPMENTS (owner, 2026-10-21: "in scenarios
# template - in TU sheet some payloads and what to change and follow usual
# rules, this is for performance testing - picked, download and closed ...
# on already existing shipments but dont send add and scaled also dont send
# and also tender update - we did tender updates before").
#
# Pins the TU part of lib/Performance.Common.ps1: the change-field spec, the
# notes reader, the detection of where a record names the shipment / the
# carrier / its date stamps, the payload builder and its proof, the run
# files through Test-Payload, the shipped registry against the sheet, the
# selection switches, and the script / UI wiring. Nothing here talks to MQ
# or a database.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
. (Join-Path $RepoRoot 'lib/Performance.Common.ps1')

$dir21 = Join-Path $TestTmp 'perf-21'
$null = New-Item -ItemType Directory -Force -Path $dir21
$raw21 = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
$fm21 = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$tuCsv21 = Join-Path $RepoRoot 'scenarios-tu.csv'
$today21 = [datetime]::Today

function New-TuMessage21 {
    param([string]$Action, [string]$Record)
    return '<?xml version="1.0" encoding="UTF-8"?><LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>' + $Action + '</Action></PCSHeader><Data>' + $Record + '</Data></LegacyData>'
}
# An SSM-shaped record: '0', the number at 2-9, a second number, the number
# again at 18-25 (as fieldmap.csv's SHIP_NUM_A / SHIP_NUM_B), the lane, four
# stamps from 49, a flag block and a fifth stamp.
$ssmRec21 = '0' + '45471187' + '00137984' + '45471187' + ' COL COL      21200    ' + '20260408170000' + '20260408170000' + '20260409120000' + '20260409120100' + '  001046075 ENLHPTYNNNNN001' + '20260408091800' + '    N   END'
if ($ssmRec21.IndexOf('20260408091800') -ne 131) { throw 'test fixture: the fifth stamp must start at offset 132' }
# The TNRDUP shape: the number IS the first field, the carrier sits later.
$tuRec21 = '31027720 1  1    1        A-B                   200501010000002005010100000020050101000000200501010000001  1  1      MUWQ       N1  '

It 'ConvertFrom-TuChangeFields parses <kind>@<offset>:<length> tokens (1-based), refuses a bad token, a wrong width and an overlap; ConvertTo-TuChangeFieldSpec round-trips' {
    $f = @(ConvertFrom-TuChangeFields -Text 'shipmentNumber@2:8; shipmentNumber@18:8;carrier@118:4,date@49:14')
    Assert-Equal 4 $f.Count
    Assert-Equal 'shipmentNumber;shipmentNumber;carrier;date' (@($f | ForEach-Object { $_.Kind }) -join ';')
    Assert-Equal '2;18;118;49' (@($f | ForEach-Object { $_.Offset }) -join ';')
    Assert-Equal 'shipmentNumber@2:8;shipmentNumber@18:8;carrier@118:4;date@49:14' (ConvertTo-TuChangeFieldSpec -Fields $f)
    Assert-Equal 0 @(ConvertFrom-TuChangeFields -Text '').Count
    Assert-Throws { ConvertFrom-TuChangeFields -Text 'number@2:8' } 'is not <shipmentNumber\|carrier\|date\|brewery\|destination\|origin>@<offset>:<length>'
    Assert-Throws { ConvertFrom-TuChangeFields -Text 'shipmentNumber@2:5' } '6 to 8 wide'
    Assert-Equal 7 (@(ConvertFrom-TuChangeFields -Text 'shipmentNumber@637:7')[0]).Length 'the WMS RMRKey: six digits and a space'
    Assert-Equal 'brewery' (@(ConvertFrom-TuChangeFields -Text 'brewery@443:4')[0]).Kind 'a value kind'
    Assert-Throws { ConvertFrom-TuChangeFields -Text 'date@49:8' } '14-char'
    Assert-Throws { ConvertFrom-TuChangeFields -Text 'shipmentNumber@0:8' } 'offsets start at 1'
    Assert-Throws { ConvertFrom-TuChangeFields -Text 'shipmentNumber@2:8;carrier@5:4' } 'overlaps'
    Assert-True (Test-TuDateStamp -Value '20260408170000')
    Assert-True (-not (Test-TuDateStamp -Value '20261408170000')) 'month 14'
    Assert-True (-not (Test-TuDateStamp -Value '20260408250000')) 'hour 25'
    Assert-True (-not (Test-TuDateStamp -Value '2026040817000'))
}

It 'ConvertFrom-TuNotes reads the owner''s notes: "1 week later" = 7 days, "3 days later" = 3, a status name, a 4-letter carrier and an 8-digit number; an empty note moves nothing' {
    $n = ConvertFrom-TuNotes -Notes 'change shipment id and CARIIER ID that is MUWQ' -Config $raw21
    Assert-Equal 0 $n.DateDays; Assert-Equal '' $n.Status; Assert-Equal 'MUWQ' ($n.Carriers -join ';'); Assert-Equal 0 @($n.Numbers).Count
    $n = ConvertFrom-TuNotes -Notes 'the shipment id is two places after data - 45471186,the dates can be 1 week later' -Config $raw21
    Assert-Equal 7 $n.DateDays; Assert-Equal '45471186' ($n.Numbers -join ';'); Assert-Equal 0 @($n.Carriers).Count
    Assert-Equal 3 (ConvertFrom-TuNotes -Notes 'dates 3 days later' -Config $raw21).DateDays
    Assert-Equal 'TENDER_ACCEPTED' (ConvertFrom-TuNotes -Notes 'the shipment should be in tender accepted' -Config $raw21).Status
    Assert-Equal 'TENDERED' (ConvertFrom-TuNotes -Notes 'at Tendered' -Config $raw21).Status
    Assert-Equal '' (ConvertFrom-TuNotes -Notes 'the shiment should be in tender accpeted' -Config $raw21).Status 'a misspelt status is not guessed - the tool''s defaults apply'
    Assert-Equal 0 @((ConvertFrom-TuNotes -Notes 'must be OPEN' -Config $raw21).Carriers).Count 'a status name is never a carrier'
    $e = ConvertFrom-TuNotes -Notes '' -Config $raw21
    Assert-Equal 0 $e.DateDays; Assert-Equal '' $e.Status
}

It 'Find-TuChangeFields: the SSM shape names the shipment at 2 and 18 (SHIP_NUM_A = SHIP_NUM_B), the TNRDUP shape as its first field; a carrier the notes name at every occurrence; date stamps only when asked; a note naming another number or an absent carrier fails' {
    $f = Find-TuChangeFields -Record $ssmRec21 -FieldMap $fm21
    Assert-Equal '45471187' $f.ShipmentNumber
    Assert-Equal 'shipmentNumber@2:8;shipmentNumber@18:8' (ConvertTo-TuChangeFieldSpec -Fields $f.Fields) 'no dates unless the notes move them'
    $f = Find-TuChangeFields -Record $ssmRec21 -FieldMap $fm21 -Dates
    Assert-Equal 'shipmentNumber@2:8;shipmentNumber@18:8;date@49:14;date@63:14;date@77:14;date@91:14;date@132:14' (ConvertTo-TuChangeFieldSpec -Fields $f.Fields) 'every real 14-char stamp, left to right'
    $f = Find-TuChangeFields -Record $ssmRec21 -FieldMap $fm21 -Numbers @('45471187')
    Assert-Equal 2 @($f.Fields).Count 'the note''s number agrees'
    Assert-Throws { Find-TuChangeFields -Record $ssmRec21 -FieldMap $fm21 -Numbers @('45471186') } "name shipment 45471186 but the record's number is 45471187"
    $t = Find-TuChangeFields -Record $tuRec21 -FieldMap $fm21 -Carriers @('MUWQ')
    Assert-Equal '31027720' $t.ShipmentNumber 'the first field'
    Assert-Equal 'shipmentNumber@1:8;carrier@118:4' (ConvertTo-TuChangeFieldSpec -Fields $t.Fields)
    Assert-Throws { Find-TuChangeFields -Record $tuRec21 -FieldMap $fm21 -Carriers @('WENL') } 'name carrier WENL but the record does not carry it'
    Assert-Throws { Find-TuChangeFields -Record 'ABC 123' -FieldMap $fm21 } 'cannot find the shipment number'
    Assert-Throws { Find-TuChangeFields -Record '31027720 1  1 ABC' -FieldMap $fm21 -Dates } 'no 14-char date stamp'
    Assert-Equal 4 @((Find-TuChangeFields -Record $tuRec21 -FieldMap $fm21 -Dates).Fields | Where-Object { $_.Kind -eq 'date' }).Count 'the TNRDUP placeholders are stamps too - only taken when the notes ask'
}

It 'New-TuPayload writes only the change fields - the number, the carrier padded to its field, the stamps shifted together so the earliest lands date_days after today with their times kept - and Test-TuPayload proves it, failing a moved byte, a wrong number, a wrong carrier, a stamp moved alone and a past date' {
    $tpl = New-TuMessage21 -Action 'PICKED' -Record $ssmRec21
    $fields = @(ConvertFrom-TuChangeFields -Text 'shipmentNumber@2:8;shipmentNumber@18:8;date@49:14;date@63:14;date@77:14;date@91:14;date@132:14')
    $b = New-TuPayload -Template $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21
    Assert-Equal $ssmRec21.Length $b.Record.Length
    Assert-Equal '95001234' $b.Record.Substring(1, 8); Assert-Equal '95001234' $b.Record.Substring(17, 8)
    $want = ConvertTo-HarnessDate -Date $today21.AddDays(7)
    Assert-Equal ($want + '170000') $b.Record.Substring(48, 14) 'the earliest stamp (2026-04-08) lands today + 7, its time kept'
    Assert-Equal ($want + '170000') $b.Record.Substring(62, 14)
    Assert-Equal ((ConvertTo-HarnessDate -Date $today21.AddDays(8)) + '120000') $b.Record.Substring(76, 14) 'the delivery stamp keeps its one-day distance'
    Assert-Equal ((ConvertTo-HarnessDate -Date $today21.AddDays(8)) + '120100') $b.Record.Substring(90, 14)
    Assert-Equal ($want + '091800') $b.Record.Substring(131, 14) 'the fifth stamp moves with the rest'
    Assert-Equal $ssmRec21.Substring(104, 27) $b.Record.Substring(104, 27) 'the bytes between are the template''s'
    Assert-Match $b.Text '^<\?xml version="1\.0" encoding="UTF-8"\?><LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>PICKED</Action></PCSHeader><Data>' 'the envelope is the template''s'
    Assert-Equal 7 @($b.Applied).Count
    Assert-Equal 0 @(Test-TuPayload -PayloadText $b.Text -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21).Count 'the proof passes'
    # The carrier field: padded to the width, never cut, never defaulted.
    $ttpl = New-TuMessage21 -Action 'TNRDUP' -Record $tuRec21
    $tf = @(ConvertFrom-TuChangeFields -Text 'shipmentNumber@1:8;carrier@118:4')
    $tb = New-TuPayload -Template $ttpl -Fields $tf -ShipmentNumber '95006376' -Carrier 'ABC'
    Assert-Equal '95006376' $tb.Record.Substring(0, 8); Assert-Equal 'ABC ' $tb.Record.Substring(117, 4)
    Assert-Equal $tuRec21.Substring(8) $tb.Record.Substring(8).Remove(109, 4).Insert(109, 'MUWQ') 'every other byte untouched'
    Assert-Equal 0 @(Test-TuPayload -PayloadText $tb.Text -TemplateText $ttpl -Fields $tf -ShipmentNumber '95006376' -Carrier 'ABC').Count
    Assert-Throws { New-TuPayload -Template $ttpl -Fields $tf -ShipmentNumber '95006376' -Carrier '' } 'carrier code, which is blank'
    Assert-Throws { New-TuPayload -Template $ttpl -Fields $tf -ShipmentNumber '95006376' -Carrier 'TOOWIDE' } 'is 4 wide but the carrier is'
    Assert-Throws { New-TuPayload -Template $ttpl -Fields $tf -ShipmentNumber '1234' -Carrier 'ABC' } '8-digit shipment number'
    # The proof fails every way a message can be wrong.
    $moved = $b.Text.Replace('COL COL', 'STL COL')
    Assert-Match (@(Test-TuPayload -PayloadText $moved -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21) -join ' | ') 'outside the change fields - first difference at record offset 27'
    Assert-Match (@(Test-TuPayload -PayloadText $b.Text -TemplateText $tpl -Fields $fields -ShipmentNumber '95009999' -Carrier 'WENL' -DateDays 7 -Today $today21) -join ' | ') 'shipmentNumber@2:8 is \[95001234\] but the shipment is \[95009999\]'
    Assert-Match (@(Test-TuPayload -PayloadText $tb.Text -TemplateText $ttpl -Fields $tf -ShipmentNumber '95006376' -Carrier 'NAFL') -join ' | ') "carrier@118:4 is \[ABC \] but the load's carrier is \[NAFL\]"
    $alone = $b.Text.Replace(($want + '091800'), ((ConvertTo-HarnessDate -Date $today21.AddDays(9)) + '091800'))
    Assert-Match (@(Test-TuPayload -PayloadText $alone -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21) -join ' | ') 'the stamps must move together'
    $past = New-TuPayload -Template $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 0 -Today $today21.AddDays(-10)
    Assert-Match (@(Test-TuPayload -PayloadText $past.Text -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 0 -Today $today21) -join ' | ') 'is in the past'
    $env = $b.Text.Replace('<Action>PICKED</Action>', '<Action>CLOSED</Action>')
    Assert-Match (@(Test-TuPayload -PayloadText $env -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21) -join ' | ') 'envelope before <Data> differs'
    Assert-Match (@(Test-TuPayload -PayloadText $b.Text -TemplateText $tpl -Fields $fields -ShipmentNumber '95001234' -Carrier 'WENL' -DateDays 7 -Today $today21.AddDays(30)) -join ' | ') 'is in the past' 'a run built a month ago is not sent as it stands'
}

It 'Import-TuScenarios validates every row - a disabled row loads only with -IncludeDisabled, date_days and date fields go together, the template''s number fields agree, a non-<Data> payload is refused' {
    $cols = 'scenario_id,enabled,name,status,action,change_fields,date_days,payload'
    $ssm = New-TuMessage21 -Action 'PICKED' -Record $ssmRec21
    $tnr = New-TuMessage21 -Action 'TNRDUP' -Record $tuRec21
    function Write-Reg21 { param([string]$Name, [string[]]$Rows) $p = Join-Path $dir21 $Name; [System.IO.File]::WriteAllText($p, (($cols + "`r`n") + (($Rows -join "`r`n") + "`r`n")), (New-Object System.Text.UTF8Encoding($false))); return $p }
    $good = Write-Reg21 'good.csv' @(
        ('PICKED,Y,Picked,TENDER_ACCEPTED,PICKED,shipmentNumber@2:8;shipmentNumber@18:8;date@49:14;date@63:14;date@77:14;date@91:14;date@132:14,7,' + (ConvertTo-HarnessCsvCell $ssm)),
        ('SCALED,N,Scaled,TENDER_ACCEPTED,PICKED,shipmentNumber@2:8;shipmentNumber@18:8,,' + (ConvertTo-HarnessCsvCell $ssm)),
        ('TENDERUPDATE,Y,Tenderupdate,TENDERED,TNRDUP,shipmentNumber@1:8;carrier@118:4,,' + (ConvertTo-HarnessCsvCell $tnr)))
    $rows = @(Import-TuScenarios -Path $good -Config $raw21)
    Assert-Equal 'PICKED;TENDERUPDATE' (@($rows | ForEach-Object { $_.ScenarioId }) -join ';') 'the disabled row is not a kind'
    Assert-Equal 3 @(Import-TuScenarios -Path $good -Config $raw21 -IncludeDisabled).Count
    Assert-Equal 320 $rows[0].StatusId; Assert-Equal 'TENDER_ACCEPTED' $rows[0].Status; Assert-Equal 7 $rows[0].DateDays; Assert-Equal '45471187' $rows[0].TemplateShipmentNumber
    Assert-Equal 310 $rows[1].StatusId; Assert-Equal 0 $rows[1].DateDays; Assert-True (Test-TuNeedsCarrier $rows[1]); Assert-True (-not (Test-TuNeedsCarrier $rows[0]))
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b1.csv' @('X,Y,x,TENDERED,PICKED,shipmentNumber@2:8,7,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } 'date_days is 7 but change_fields names no date field'
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b2.csv' @('X,Y,x,TENDERED,PICKED,shipmentNumber@2:8;date@49:14,,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } 'date_days is blank'
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b3.csv' @('X,Y,x,TENDERED,PICKED,shipmentNumber@2:8;shipmentNumber@10:8,,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } 'another shipment number field holds'
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b4.csv' @('X,Y,x,TENDERED,PICKED,carrier@27:3,,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } 'names no shipmentNumber field'
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b5.csv' @('X,Y,x,TENDERED,CLOSED,shipmentNumber@2:8,,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } "action column 'CLOSED' but the payload's <Action> is 'PICKED'"
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b6.csv' @('X,Y,x,TENDERED,PICKED,shipmentNumber@2:8,,<a><Action>PICKED</Action></a>')) -Config $raw21 } 'with a <Data> record'
    Assert-Throws { Import-TuScenarios -Path (Write-Reg21 'b7.csv' @('X,Y,x,SOMEWHERE,PICKED,shipmentNumber@2:8,,' + (ConvertTo-HarnessCsvCell $ssm))) -Config $raw21 } 'not an operational status'
    Assert-Throws { Import-TuScenarios -Path (Join-Path $dir21 'missing.csv') -Config $raw21 } 'TU registry not found'
    # Kinds from such a registry: TU_<id>, MODIFY-phase, one flow each.
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $c.registries.tu = $good
    $kinds = @(Get-TuPerformanceKinds -Config $c)
    Assert-Equal 'TU_PICKED;TU_TENDERUPDATE' (@($kinds | ForEach-Object { $_.Kind }) -join ';')
    Assert-Equal 'TU Picked;TU Tenderupdate' (@($kinds | ForEach-Object { $_.Label }) -join ';')
    foreach ($k in $kinds) { Assert-Equal 'MODIFY' $k.MsgType; Assert-Equal 'tu' $k.RegistryKey; Assert-True (Test-PerformanceKindIsFlow $k); Assert-True ($null -ne $k.Tu) }
    Assert-Equal 'TENDER_ACCEPTED' (Get-PerformanceKindStatus -Config $c -KindInfo $kinds[0]) 'the row''s status is the kind''s'
    Assert-Match $kinds[1].Description "the load's carrier"
    Assert-Match $kinds[0].Description 'the dates from 7 days ahead'
    Assert-Equal 'TU_TENDERUPDATE' (Get-AnyPerformanceKind -Config $c -Kind 'TU Tenderupdate').Kind 'the label resolves too'
    $c.registries.tu = (Join-Path $dir21 'missing.csv')
    Assert-Equal 0 @(Get-TuPerformanceKinds -Config $c).Count 'no registry, no TU kinds'
}

It 'the shipped TU registry: the owner''s eight rows - the tender update at TENDERED taking number and carrier, Scaled kept but disabled, Picked / Download / Closed at TENDER_ACCEPTED taking the number at 2 and 18 and the dates a week ahead, the three Delete rows at ANY status expecting the shipment gone (WRS + WMS as DELETE_NONSSM); six kinds; no drift from the sheet' {
    if (-not (Test-Path $tuCsv21)) { return }
    $rows = @(Import-TuScenarios -Path $tuCsv21 -Config $raw21 -IncludeDisabled -HarnessRoot $RepoRoot)
    Assert-Equal 'TENDERUPDATE;SCALED;PICKED;DOWNLOAD;CLOSED;DELETE_SSM;DELETE_WRS;DELETE_WMS' (@($rows | ForEach-Object { $_.ScenarioId }) -join ';')
    Assert-Equal 'Y;N;Y;Y;Y;Y;Y;Y' (@($rows | ForEach-Object { if ($_.Enabled) { 'Y' } else { 'N' } }) -join ';') 'scaled also dont send'
    Assert-Equal 'TNRDUP;SCALED;PICKED;DOWNLD;CLOSED;DELETE;DELETE;CANCELLED' (@($rows | ForEach-Object { $_.Action }) -join ';')
    Assert-Equal 'TENDERED;TENDER_ACCEPTED;TENDER_ACCEPTED;TENDER_ACCEPTED;TENDER_ACCEPTED;ANY;ANY;ANY' (@($rows | ForEach-Object { $_.Status }) -join ';')
    # The Delete rows (2026-10-27): family off the message, kind shared by WRS + WMS, expect absent, the fields from each family's map.
    Assert-Equal 'SSM;SSM;SSM;SSM;SSM;SSM;WRS;WMS' (@($rows | ForEach-Object { $_.Family }) -join ';')
    Assert-Equal 'TU_TENDERUPDATE;TU_SCALED;TU_PICKED;TU_DOWNLOAD;TU_CLOSED;DELETE_SSM;DELETE_NONSSM;DELETE_NONSSM' (@($rows | ForEach-Object { $_.Kind }) -join ';')
    Assert-Equal 'False;False;False;False;False;True;True;True' (@($rows | ForEach-Object { [string]$_.ExpectAbsent }) -join ';')
    Assert-Equal 'shipmentNumber@2:8;shipmentNumber@18:8' (ConvertTo-TuChangeFieldSpec -Fields $rows[5].ChangeFields) 'Delete SSM: the number at 2 and 18, nothing else'
    Assert-Equal 'shipmentNumber@1:8' (ConvertTo-TuChangeFieldSpec -Fields $rows[6].ChangeFields) 'Delete WRS: the number is the first field'
    Assert-Equal 'brewery@118:4;brewery@443:4;destination@462:5;shipmentNumber@637:7' (ConvertTo-TuChangeFieldSpec -Fields $rows[7].ChangeFields) 'Delete WMS: both BreweryCode attributes, Destination, the RMRKey; origin has no source and stays'
    Assert-Equal 6 $rows[7].IdWidth; Assert-Equal 'payload' $rows[7].RecordIs; Assert-Equal '185866' $rows[7].TemplateShipmentNumber
    Assert-Equal 8 $rows[6].IdWidth; Assert-Equal 'data' $rows[6].RecordIs; Assert-Equal '25575661' $rows[6].TemplateShipmentNumber
    Assert-Equal 'shipmentNumber@1:8;carrier@118:4' (ConvertTo-TuChangeFieldSpec -Fields $rows[0].ChangeFields) 'change shipment id and carrier id that is MUWQ'
    Assert-Equal 0 $rows[0].DateDays 'the tender update keeps its placeholder dates'
    foreach ($r in @($rows[1..4])) {
        Assert-Equal 7 $r.DateDays "$($r.ScenarioId): the dates can be 1 week later"
        Assert-Match (ConvertTo-TuChangeFieldSpec -Fields $r.ChangeFields) '^shipmentNumber@2:8;shipmentNumber@18:8;date@' "$($r.ScenarioId): the shipment id is two places after data"
        Assert-True (-not (Test-TuNeedsCarrier $r)) "$($r.ScenarioId): no carrier named, none written"
        foreach ($f in @($r.ChangeFields | Where-Object { $_.Kind -eq 'date' })) { Assert-True (Test-TuDateStamp -Value (Get-PayloadRecord -PayloadText $r.Payload).Substring($f.Offset - 1, 14)) "$($r.ScenarioId) $($f.Spec) is a stamp" }
    }
    Assert-Equal 'date@133:14' (@($rows[3].ChangeFields | Where-Object { $_.Kind -eq 'date' } | ForEach-Object { $_.Spec }) -join ';') 'the download record carries one stamp'
    $kinds = @(Get-AllPerformanceKinds -Config $raw21 -HarnessRoot $RepoRoot | Where-Object { $_.RegistryKey -eq 'tu' })
    Assert-Equal 'TU_TENDERUPDATE;TU_PICKED;TU_DOWNLOAD;TU_CLOSED;DELETE_SSM;DELETE_NONSSM' (@($kinds | ForEach-Object { $_.Kind }) -join ';')
    $del = @($kinds | Where-Object { $_.Kind -eq 'DELETE_NONSSM' })[0]
    Assert-Equal 'Delete Non-SSM' $del.Label; Assert-Equal 2 @($del.Rows).Count; Assert-Equal 'WMS;WRS' (@($del.Families | Sort-Object) -join ';')
    Assert-Equal 'database' $del.Source 'a kind at ANY status comes from the database, whatever shipmentSource says'
    Assert-True $del.ExpectAbsent; Assert-Equal 'ANY' $del.Status
    Assert-Match $del.Description 'DELETE \(WRS\) / CANCELLED \(WMS\) messages to ANY shipments the database holds at every operational status'
    Assert-Match $del.Description 'afterwards each shipment must be GONE'
    Assert-Equal 'Delete SSM' (@($kinds | Where-Object { $_.Kind -eq 'DELETE_SSM' })[0]).Label
    # Drift: the shipped file is what the tool derives from the sheet.
    $sheet = Join-Path $RepoRoot 'scenarios-template.xlsx'
    if (Test-Path $sheet) {
        $derived = Join-Path $dir21 'tu-derived.csv'
        & (Join-Path $RepoRoot 'tools/Import-TuSheet.ps1') -SheetPath $sheet -OutPath $derived -ConfigPath $TestConfig -Force 6>$null
        Assert-Equal ([System.IO.File]::ReadAllText($tuCsv21)) ([System.IO.File]::ReadAllText($derived)) 'scenarios-tu.csv drifted from the TU sheet - re-run tools\Import-TuSheet.ps1 -OutPath scenarios-tu.csv -Force'
    }
}

It 'Write-TuRunFiles writes the template, one message per shipment and a manifest in the usual shape (MsgType MODIFY, PayloadKind TU, DateDays, Carrier, RunKind PERFORMANCE); Test-Payload proves the messages against the template and fails a touched one' {
    $cols = 'scenario_id,enabled,name,status,action,change_fields,date_days,payload'
    $p = Join-Path $dir21 'run-reg.csv'
    [System.IO.File]::WriteAllText($p, ($cols + "`r`n" + 'PICKED,Y,Picked,TENDER_ACCEPTED,PICKED,shipmentNumber@2:8;shipmentNumber@18:8;date@49:14;date@63:14;date@77:14;date@91:14;date@132:14,7,' + (ConvertTo-HarnessCsvCell (New-TuMessage21 -Action 'PICKED' -Record $ssmRec21)) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $tu = @(Import-TuScenarios -Path $p -Config $raw21)[0]
    $outRoot = Join-Path $dir21 'tu-out'
    $rd = Join-Path $outRoot 'run-tu'
    $ships = @([pscustomobject]@{ ShipmentNumber = '95006376'; LoadId = '23759818'; StatusName = 'TENDER_ACCEPTED'; Carrier = 'WENL' }, [pscustomobject]@{ ShipmentNumber = '95006375'; LoadId = '23759817'; StatusName = 'TENDER_ACCEPTED'; Carrier = '' })
    $res = Write-TuRunFiles -Config $raw21 -Tu $tu -Shipments $ships -RunDir $rd -RunId 'run-tu' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    Assert-Equal 2 $res.Count
    Assert-Equal 'templates-tu\PICKED.xml' $res.Template
    Assert-True (Test-Path (Join-Path $rd $res.Template)) 'the template travels with the run'
    $m = @(Get-RunManifest $rd)
    foreach ($row in $m) {
        Assert-Equal 'MODIFY' $row.MsgType 'one message to an existing shipment - the MODIFY phase'
        Assert-Equal 'MODIFY' (Get-RowValue $row 'Phase'); Assert-Equal 'TU' (Get-RowValue $row 'PayloadKind'); Assert-Equal 'PERFORMANCE' (Get-RowValue $row 'RunKind')
        Assert-Equal 'PICKED' (Get-RowValue $row 'EnvelopeAction'); Assert-Equal 'TENDER_ACCEPTED' (Get-RowValue $row 'Status'); Assert-Equal '' (Get-RowValue $row 'Family')
        Assert-Equal '7' (Get-RowValue $row 'DateDays')
        Assert-Equal (ConvertTo-TuChangeFieldSpec -Fields $tu.ChangeFields) (Get-RowValue $row 'AppliedFields')
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText((Join-Path $rd $row.File)))
        Assert-Equal $row.LegacyShipNum $rec.Substring(1, 8); Assert-Equal $row.LegacyShipNum $rec.Substring(17, 8)
        Assert-Equal ((ConvertTo-HarnessDate -Date $today21.AddDays(7)) + '170000') $rec.Substring(48, 14)
    }
    Assert-Match $m[0].File '^001_PICKED_T001_TENDER_ACCEPTED_WM_95006376_PICKED\.xml$'
    Assert-Equal 'WENL' (Get-RowValue $m[0] 'Carrier'); Assert-Equal '' (Get-RowValue $m[1] 'Carrier') 'a row without a carrier field takes a carrier-less load'
    Assert-Equal '23759818' (Get-RowValue $m[0] 'SystemLoadId')
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-tu' 6>$null
    $proof = @(Import-Csv (Join-Path $rd 'verify-payloads.csv'))
    Assert-Equal 'PASS;PASS' (@($proof | ForEach-Object { $_.Result }) -join ';')
    Assert-Equal '7;7' (@($proof | ForEach-Object { $_.DiffCount }) -join ';') 'the change fields are the diff'
    # A byte moved outside the change fields fails the proof.
    $f = Join-Path $rd $m[1].File
    [System.IO.File]::WriteAllText($f, ([System.IO.File]::ReadAllText($f)).Replace('COL COL', 'STL COL'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-tu' 6>$null } 'failed verification'
    Assert-Match ([string](@(Import-Csv (Join-Path $rd 'verify-payloads.csv'))[1].Detail)) 'outside the change fields'
    # A row that writes the carrier refuses a carrier-less load at build.
    $tnr = Join-Path $dir21 'run-reg-tnr.csv'
    [System.IO.File]::WriteAllText($tnr, ($cols + "`r`n" + 'TENDERUPDATE,Y,Tenderupdate,TENDERED,TNRDUP,shipmentNumber@1:8;carrier@118:4,,' + (ConvertTo-HarnessCsvCell (New-TuMessage21 -Action 'TNRDUP' -Record $tuRec21)) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $tu2 = @(Import-TuScenarios -Path $tnr -Config $raw21)[0]
    Assert-Throws { Write-TuRunFiles -Config $raw21 -Tu $tu2 -Shipments @($ships[1]) -RunDir (Join-Path $outRoot 'run-tnr') -RunId 'run-tnr' -Queue 'Q' -QueueLabel 'WM' } 'carrier code, which is blank'
}

It 'Select-ExistingShipments: -AnyCreator keeps a shipment whose creating scenario is gone (a TU message repeats nothing of it); -RequireCarrier skips and counts a carrier-less load' {
    $created = @(
        [pscustomobject]@{ ShipmentNumber = '95000001'; Family = 'SSM'; FamilyColumn = ''; ScenarioId = 'S99_GONE'; Name = 'n'; RunId = 'run-a'; Fields = $null },
        [pscustomobject]@{ ShipmentNumber = '95000002'; Family = 'SSM'; FamilyColumn = ''; ScenarioId = 'S01_NON_ALC'; Name = 'n'; RunId = 'run-a'; Fields = 'X=1' })
    $db = @{
        '95000001' = [pscustomobject]@{ ShipmentNumber = '95000001'; LoadId = '1'; StatusId = '310'; StatusName = 'TENDERED'; Carrier = 'WENL' }
        '95000002' = [pscustomobject]@{ ShipmentNumber = '95000002'; LoadId = '2'; StatusId = '310'; StatusName = 'TENDERED'; Carrier = '' }
    }
    $plain = Select-ExistingShipments -Created $created -DbRows $db -Status TENDERED -Count 5
    Assert-Equal '95000002' (@($plain.Taken | ForEach-Object { $_.ShipmentNumber }) -join ';') 'as before: the creator must be on file, the carrier is not asked'
    Assert-Equal 1 $plain.Why['creating scenario not on file']; Assert-Equal 0 $plain.Why['no carrier on the load']
    $any = Select-ExistingShipments -Created $created -DbRows $db -Status TENDERED -Count 5 -AnyCreator
    Assert-Equal '95000001;95000002' (@($any.Taken | ForEach-Object { $_.ShipmentNumber }) -join ';')
    $car = Select-ExistingShipments -Created $created -DbRows $db -Status TENDERED -Count 5 -AnyCreator -RequireCarrier
    Assert-Equal '95000001' (@($car.Taken | ForEach-Object { $_.ShipmentNumber }) -join ';')
    Assert-Equal 1 $car.Why['no carrier on the load']
    Assert-Equal 'WENL' $car.Taken[0].Carrier
}

It 'shipmentSource (owner, 2026-10-27: "for closed its checking only the harness sent add, check db and find any tender accepted shipments"): harness by default, database per kind or section-wide, EDI always database, nonsense refused; the shipped config puts TU_CLOSED on the database and the kind says so' {
    $tuKind = [pscustomobject]@{ Kind = 'TU_PICKED'; Tu = $true }
    $none = [pscustomobject]@{ performance = [pscustomobject]@{ kinds = [pscustomobject]@{} } }
    Assert-Equal 'harness' (Get-PerformanceShipmentSource -Config $none -KindInfo $tuKind) 'the default: harness-made shipments'
    Assert-Equal 'harness' (Get-PerformanceShipmentSource -Config ([pscustomobject]@{}) -KindInfo $tuKind) 'no performance section at all'
    $wide = [pscustomobject]@{ performance = [pscustomobject]@{ shipmentSource = 'Database'; kinds = [pscustomobject]@{ TU_PICKED = [pscustomobject]@{ shipmentSource = 'harness' } } } }
    Assert-Equal 'harness' (Get-PerformanceShipmentSource -Config $wide -KindInfo $tuKind) 'the kind''s own entry wins over the section'
    Assert-Equal 'database' (Get-PerformanceShipmentSource -Config $wide -KindInfo ([pscustomobject]@{ Kind = 'TU_CLOSED'; Tu = $true })) 'the section value, any case'
    Assert-Equal 'database' (Get-PerformanceShipmentSource -Config $none -KindInfo ([pscustomobject]@{ Kind = 'EDI_990'; Edi = $true })) 'an EDI kind is always the pool'
    $bad = [pscustomobject]@{ performance = [pscustomobject]@{ kinds = [pscustomobject]@{ TU_PICKED = [pscustomobject]@{ shipmentSource = 'anywhere' } } } }
    Assert-Throws { Get-PerformanceShipmentSource -Config $bad -KindInfo $tuKind } "must be 'harness' or 'database'"
    # The shipped config: TU_CLOSED from the database, the other TU kinds harness-made; the kind carries it and says so.
    $kinds = @(Get-TuPerformanceKinds -Config $raw21 -HarnessRoot $RepoRoot)
    $closed = @($kinds | Where-Object { $_.Kind -eq 'TU_CLOSED' })[0]
    Assert-Equal 'database' $closed.Source 'TU_CLOSED: any TENDER_ACCEPTED shipment the database holds'
    Assert-Match $closed.Description 'ANY shipments the database holds at TENDER_ACCEPTED'
    $picked = @($kinds | Where-Object { $_.Kind -eq 'TU_PICKED' })[0]
    Assert-Equal 'harness' $picked.Source 'the other rows as before'
    Assert-Match $picked.Description 'harness-made shipments that exist in the database at TENDER_ACCEPTED'
    Assert-Equal 'harness' (Get-PerformanceShipmentSource -Config $raw21 -KindInfo ([pscustomobject]@{ Kind = 'MODIFY_SSM' })) 'a MODIFY kind stays on harness-made shipments'
}

It 'Get-DbShipmentPool -RequireCarrier $false (a TU row that writes no carrier) takes a carrier-less load and drops the carrier filter from the SQL; the default keeps both, as the EDI kinds need' {
    # The fake answers the pool query with rows (key, load, status, carrier); the invoker shape is tests/20''s.
    $calls = New-Object System.Collections.ArrayList
    $script:pool21Rows = @(@('S31325861_1_1', '23707953', '320', ''), @('S31325860_1_1', '23707952', '320', 'ENLH'), @('0219234373', '1', '320', 'BVBM'))
    $script:pool21Calls = $calls
    $inv = {
        param($url, $user, $sql, $binds)
        [void]$script:pool21Calls.Add([pscustomobject]@{ Sql = $sql; Binds = @($binds) })
        $lines = @("COLS`tSHPM_NUM`tLD_LEG_ID`tCUR_OPTLSTAT_ID`tCARR_CD")
        foreach ($p in $script:pool21Rows) { $lines += ("ROW`t{0}`t{1}`t{2}`t{3}" -f $p[0], $p[1], $p[2], $p[3]) }
        $lines += "END`t$($script:pool21Rows.Count)"
        return $lines
    }
    $ld = [pscustomobject]@{ Type = 'oracle'; JdbcUrl = 'jdbc:oracle:thin:@h:1:S'; User = 'u'; JdbcJar = ''; JavaExe = ''; CredentialTarget = 'X'; ShipmentKeyFormat = 'S{0}_1_1' }
    $any = @(Get-DbShipmentPool -Settings $ld -StatusId 320 -Count 2 -Config $raw21 -Invoker $inv -RequireCarrier $false)
    Assert-Equal '31325861;31325860' (@($any | ForEach-Object { $_.ShipmentNumber }) -join ';') 'the carrier-less load is taken, the numeric key still skipped'
    Assert-Equal '' $any[0].Carrier; Assert-Equal 'TENDER_ACCEPTED' $any[0].StatusName
    Assert-True ($calls[0].Sql -notmatch 'CARR_CD IS NOT NULL') 'no carrier filter in the database either'
    Assert-Match $calls[0].Sql "LIKE 'S________\\_1\\_1' ESCAPE" 'the key shape still filtered there'
    Assert-Equal '320' ($calls[0].Binds -join ';')
    $with = @(Get-DbShipmentPool -Settings $ld -StatusId 320 -Count 1 -Config $raw21 -Invoker $inv)
    Assert-Equal '31325860' $with[0].ShipmentNumber 'the default skips the carrier-less load'
    Assert-Match $calls[1].Sql 'AND C\.CARR_CD IS NOT NULL AND' 'and filters it in the database'
    Assert-Throws { Get-DbShipmentPool -Settings $ld -StatusId 320 -Count 2 -Config $raw21 -Invoker $inv } 'only 1 shipment\(s\) at status 320 with a carrier'
    Assert-Throws { Get-DbShipmentPool -Settings $ld -StatusId 320 -Count 3 -Config $raw21 -Invoker $inv -RequireCarrier $false } 'only 2 shipment\(s\) at status 320 and a key shaped'
    Assert-Equal 2 @(Get-DbShipmentPool -Settings $ld -StatusId 320 -Count 3 -Config $raw21 -Invoker $inv -RequireCarrier $false -AllowFewer).Count '-AllowFewer hands back what there is'
    # A configured poolSql names where the carrier filter goes.
    $cfgSql = $raw21 | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $cfgSql.performance.edi | Add-Member -NotePropertyName poolSql -NotePropertyValue ([pscustomobject]@{ oracle = 'SELECT X FROM T WHERE S = ? {CARRIER} AND ROWNUM <= {LIMIT}' }) -Force
    Assert-Equal 'SELECT X FROM T WHERE S = ? AND C.CARR_CD IS NOT NULL AND ROWNUM <= {LIMIT}' (Get-DbShipmentPoolSql -Config $cfgSql -Settings $ld)
    Assert-Equal 'SELECT X FROM T WHERE S = ?  AND ROWNUM <= {LIMIT}' (Get-DbShipmentPoolSql -Config $cfgSql -Settings $ld -RequireCarrier $false)
}

It 'Get-ShipmentKeyShape turns a family''s key format into the pool''s SQL LIKE and the id regex: SSM S<8>_1_1, WRS W<8>_1, WMS R14<6>' {
    $s = Get-ShipmentKeyShape -KeyFormat 'S{SHIPMENT_ID}_1_1' -IdWidth 8
    Assert-Equal 'S________\_1\_1' $s.Like; Assert-Equal '^S(\d{8})_1_1$' $s.Pattern
    $w = Get-ShipmentKeyShape -KeyFormat 'W{SHIPMENT_ID}_1' -IdWidth 8
    Assert-Equal 'W________\_1' $w.Like; Assert-Equal '^W(\d{8})_1$' $w.Pattern
    Assert-Equal '28000284' ([regex]::Match('W28000284_1', $w.Pattern).Groups[1].Value)
    $r = Get-ShipmentKeyShape -KeyFormat 'R14{SHIPMENT_ID}' -IdWidth 6
    Assert-Equal 'R14______' $r.Like; Assert-Equal '^R14(\d{6})$' $r.Pattern
    Assert-True (-not [regex]::IsMatch('R906398291', $r.Pattern)) 'another brewery, a longer key: not this family'
    Assert-Throws { Get-ShipmentKeyShape -KeyFormat 'R14' } 'no \{SHIPMENT_ID\}'
    Assert-Equal (Get-ShipmentKeyShape -KeyFormat 'S{SHIPMENT_ID}_1_1').Like (Get-PerformanceShipmentKeyPattern -Config $raw21 | ForEach-Object { 'S________\_1\_1' }) 'the shipped EDI pattern is the SSM shape'
}

It 'Get-DbShipmentPoolSpread takes one shipment from each status in turn (owner: "take from any operational status try to keep eqal within all"), skips a status that runs dry, filters the family''s key shape in the database and refuses fewer than N with the count per status' {
    $script:spread21 = @{ '300' = @(); '305' = @(@('W28000001_1', '1', '305', 'WENL'), @('W28000002_1', '2', '305', ''), @('W28000003_1', '3', '305', 'NAFL'), @('0219234373', '9', '305', 'X')); '320' = @(, @('W28000010_1', '10', '320', 'HJCS')) }
    $script:spreadCalls21 = New-Object System.Collections.ArrayList
    $inv = {
        param($url, $user, $sql, $binds)
        [void]$script:spreadCalls21.Add([pscustomobject]@{ Sql = $sql; Binds = @($binds) })
        $rows = @($script:spread21[[string]$binds[0]])
        $lines = @("COLS`tSHPM_NUM`tLD_LEG_ID`tCUR_OPTLSTAT_ID`tCARR_CD`tFRM_SHPG_LOC_CD`tTO_SHPG_LOC_CD")
        foreach ($p in $rows) { $lines += ("ROW`t{0}`t{1}`t{2}`t{3}`t71429`tSTL" -f $p[0], $p[1], $p[2], $p[3]) }
        $lines += "END`t$($rows.Count)"
        return $lines
    }
    $ld = [pscustomobject]@{ Type = 'sqlserver'; JdbcUrl = 'jdbc:sqlserver://h:1;databaseName=d'; User = 'u'; JdbcJar = ''; JavaExe = ''; CredentialTarget = 'X'; ShipmentKeyFormat = 'W{SHIPMENT_ID}_1' }
    $shape = Get-ShipmentKeyShape -KeyFormat 'W{SHIPMENT_ID}_1' -IdWidth 8
    $got = Get-DbShipmentPoolSpread -Settings $ld -StatusIds @(300, 305, 320) -Count 4 -KeyPattern $shape.Pattern -KeyLike $shape.Like -Config $raw21 -Invoker $inv
    Assert-Equal '28000001;28000010;28000002;28000003' (@($got.Taken | ForEach-Object { $_.ShipmentNumber }) -join ';') 'round robin: PLANNED, TENDER_ACCEPTED, then PLANNED fills what OPEN (empty) and TENDER_ACCEPTED (dry) cannot'
    Assert-Equal 3 $got.ByStatus['PLANNED']; Assert-Equal 1 $got.ByStatus['TENDER_ACCEPTED']
    Assert-Equal '' $got.Taken[2].Carrier 'no carrier asked, none required'
    Assert-Equal 'STL' $got.Taken[0].Destination 'the load values travel with the row'; Assert-Equal '71429' $got.Taken[0].Brewery; Assert-Equal '' $got.Taken[0].Origin
    Assert-Equal 3 $script:spreadCalls21.Count 'one pool query per status'
    Assert-Equal '300;305;320' (@($script:spreadCalls21 | ForEach-Object { $_.Binds[0] }) -join ';')
    Assert-Match $script:spreadCalls21[0].Sql "LIKE 'W________\\_1' ESCAPE" 'the family''s key shape, in the database'
    Assert-Match $script:spreadCalls21[0].Sql 'A\.FRM_SHPG_LOC_CD, A\.TO_SHPG_LOC_CD FROM SHPM_T'
    Assert-True ($script:spreadCalls21[0].Sql -notmatch 'CARR_CD IS NOT NULL')
    Assert-Throws { Get-DbShipmentPoolSpread -Settings $ld -StatusIds @(300, 305, 320) -Count 5 -KeyPattern $shape.Pattern -KeyLike $shape.Like -Config $raw21 -Invoker $inv } 'only 4 shipment\(s\) with a key shaped .* at OPEN / PLANNED / TENDER_ACCEPTED .*found 3 PLANNED, 1 TENDER_ACCEPTED'
    Assert-Equal 2 @((Get-DbShipmentPoolSpread -Settings $ld -StatusIds @(305, 320) -Count 2 -KeyPattern $shape.Pattern -KeyLike $shape.Like -RequireCarrier $true -Config $raw21 -Invoker $inv).Taken | Where-Object { $_.Carrier -ne '' }).Count 'with a carrier asked, carrier-less loads are skipped'
    Assert-Equal 'OPEN;PLANNED;TENDERED;TENDER_ACCEPTED' (@(Get-TuAnyStatusIds -Config $raw21 | ForEach-Object { (Get-HarnessStatusIdMap -Config $raw21)[[string]$_] }) -join ';') 'the shipped anyStatuses: the four the harness drives'
}

It 'the Delete rows end to end (2026-10-27): a WRS DELETE and a WMS CANCELLED row load with their family, ANY status, expect absent and one shared kind; the kind is Delete Non-SSM from the database; the run files carry Family, each shipment''s own status, ExpectedStatus ABSENT and the load values written; Test-Payload proves the WMS message whole and fails a touched byte; a kind whose rows disagree is refused' {
    $cols = 'scenario_id,enabled,name,status,action,change_fields,date_days,payload,family,kind,expect'
    $wrsRec = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/fixtures/family-wrs-baseline.txt'))
    $wrsMsg = '<?xml version="1.0" encoding="UTF-8"?><LegacyData><PCSHeader><SenderID>WRS</SenderID><DestinationID>ITM</DestinationID><Action>DELETE</Action></PCSHeader><Data>' + $wrsRec + '</Data></LegacyData>'
    $wmsMsg = ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/fixtures/family-wms-baseline.xml'))).Replace('SMTStatus="NEW       "', 'SMTStatus="CANCELLED "')
    Assert-Equal 'WRS' (Get-TuFamilyForPayload -Config $raw21 -PayloadText $wrsMsg -HarnessRoot $RepoRoot).Name 'the family off the message: SenderID'
    Assert-Equal 'WMS' (Get-TuFamilyForPayload -Config $raw21 -PayloadText $wmsMsg -HarnessRoot $RepoRoot).Name 'no <Data>: the WMS XML'
    Assert-Equal 'SSM' (Get-TuFamilyForPayload -Config $raw21 -PayloadText (New-TuMessage21 -Action 'DELETE' -Record $ssmRec21) -HarnessRoot $RepoRoot).Name
    $notes = ConvertFrom-TuNotes -Notes 'We change shipment id which here is RMR KeY and origin and destination and keep all operational status equal RMRKey="185874 ", Origin="21200", BreweryCode="CODC"' -Config $raw21
    Assert-Equal 'ANY' $notes.Status '"keep all operational status equal" = every status'; Assert-Equal 'brewery;destination;origin' (@($notes.Values | Sort-Object) -join ';')
    Assert-Equal 'ANY' (ConvertFrom-TuNotes -Notes 'We change shipment id and take from any operational status try to keep eqal within all' -Config $raw21).Status
    $wmsFam = Get-HarnessFamily -Config $raw21 -Name 'WMS' -HarnessRoot $RepoRoot
    $wmsMap = Import-HarnessFieldMap -Path $wmsFam.FieldMapPath
    $found = Find-FamilyTuChangeFields -Family $wmsFam -Record $wmsMsg -FieldMap $wmsMap -Values $notes.Values -Config $raw21
    Assert-Equal 'brewery@118:4;brewery@443:4;destination@462:5;shipmentNumber@637:7' (ConvertTo-TuChangeFieldSpec -Fields $found.Fields) 'from the field map: both BreweryCode attributes, Destination, RMRKey'
    Assert-Equal '100001' $found.ShipmentNumber; Assert-Match ($found.Skipped -join ';') '^origin \(no SHPM_T column'
    $p = Join-Path $dir21 'del-reg.csv'
    [System.IO.File]::WriteAllText($p, ($cols + "`r`n" +
        'DELETE_WRS,Y,Delete WRS,ANY,DELETE,shipmentNumber@1:8,,' + (ConvertTo-HarnessCsvCell $wrsMsg) + ',WRS,DELETE_NONSSM,absent' + "`r`n" +
        'DELETE_WMS,Y,Delete WMS,ANY,CANCELLED,brewery@118:4;brewery@443:4;destination@462:5;shipmentNumber@637:7,,' + (ConvertTo-HarnessCsvCell $wmsMsg) + ',WMS,DELETE_NONSSM,absent' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $rows = @(Import-TuScenarios -Path $p -Config $raw21 -HarnessRoot $RepoRoot)
    Assert-Equal 'WRS;WMS' (@($rows | ForEach-Object { $_.Family }) -join ';'); Assert-Equal '8;6' (@($rows | ForEach-Object { $_.IdWidth }) -join ';'); Assert-Equal 'data;payload' (@($rows | ForEach-Object { $_.RecordIs }) -join ';')
    Assert-Equal 'ANY;ANY' (@($rows | ForEach-Object { $_.Status }) -join ';'); Assert-Equal '0;0' (@($rows | ForEach-Object { $_.StatusId }) -join ';')
    Assert-Equal 'DELETE_NONSSM;DELETE_NONSSM' (@($rows | ForEach-Object { $_.Kind }) -join ';'); Assert-True ($rows[0].ExpectAbsent -and $rows[1].ExpectAbsent)
    Assert-Equal '20000001;100001' (@($rows | ForEach-Object { $_.TemplateShipmentNumber }) -join ';')
    Assert-Throws { Import-TuScenarios -Path (Join-Path $dir21 'del-bad1.csv') -Config $raw21 -HarnessRoot $RepoRoot } 'TU registry not found'
    [System.IO.File]::WriteAllText((Join-Path $dir21 'del-bad2.csv'), ($cols + "`r`n" + 'X,Y,x,ANY,DELETE,shipmentNumber@1:8,,' + (ConvertTo-HarnessCsvCell $wrsMsg) + ',WRS,DELETE_NONSSM,maybe' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { Import-TuScenarios -Path (Join-Path $dir21 'del-bad2.csv') -Config $raw21 -HarnessRoot $RepoRoot } "expect is 'maybe'"
    [System.IO.File]::WriteAllText((Join-Path $dir21 'del-bad3.csv'), ($cols + "`r`n" + 'X,Y,x,ANY,DELETE,shipmentNumber@1:8,,' + (ConvertTo-HarnessCsvCell $wrsMsg) + ',WMS,,' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { Import-TuScenarios -Path (Join-Path $dir21 'del-bad3.csv') -Config $raw21 -HarnessRoot $RepoRoot } 'not a WMS message'
    # The kind: one, from the database, both families.
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $c.registries.tu = $p
    $kinds = @(Get-TuPerformanceKinds -Config $c -HarnessRoot $RepoRoot)
    Assert-Equal 1 $kinds.Count; Assert-Equal 'DELETE_NONSSM' $kinds[0].Kind; Assert-Equal 'Delete Non-SSM' $kinds[0].Label; Assert-Equal 'database' $kinds[0].Source
    Assert-Equal 2 @($kinds[0].Rows).Count; Assert-Equal 'DELETE_WRS' $kinds[0].Tu.ScenarioId
    Assert-Equal 'DELETE_NONSSM' (Get-AnyPerformanceKind -Config $c -Kind 'Delete Non-SSM' -HarnessRoot $RepoRoot).Kind 'the label resolves'
    [System.IO.File]::WriteAllText((Join-Path $dir21 'del-mixed.csv'), ($cols + "`r`n" +
        'A,Y,a,ANY,DELETE,shipmentNumber@1:8,,' + (ConvertTo-HarnessCsvCell $wrsMsg) + ',WRS,K,absent' + "`r`n" +
        'B,Y,b,PLANNED,DELETE,shipmentNumber@1:8,,' + (ConvertTo-HarnessCsvCell $wrsMsg) + ',WRS,K,absent' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $c.registries.tu = (Join-Path $dir21 'del-mixed.csv')
    Assert-Throws { Get-TuPerformanceKinds -Config $c -HarnessRoot $RepoRoot } 'one kind, one status'
    # The run files: the WRS row, then the WMS row appended; each shipment's own status; the load values written and recorded.
    $outRoot = Join-Path $dir21 'del-out'
    $rd = Join-Path $outRoot 'run-del'
    $wrsShips = @([pscustomobject]@{ ShipmentNumber = '28000284'; Key = 'W28000284_1'; LoadId = '23727779'; StatusId = '305'; StatusName = 'PLANNED'; Carrier = 'WENL'; Brewery = '71429'; Destination = 'STL'; Origin = '' })
    $wmsShips = @([pscustomobject]@{ ShipmentNumber = '299417'; Key = 'R14299417'; LoadId = '23711111'; StatusId = '300'; StatusName = 'OPEN'; Carrier = ''; Brewery = 'BLDV'; Destination = '23110'; Origin = '' })
    $r1 = Write-TuRunFiles -Config $raw21 -Tu $rows[0] -Shipments $wrsShips -RunDir $rd -RunId 'run-del' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM'
    $r2 = Write-TuRunFiles -Config $raw21 -Tu $rows[1] -Shipments $wmsShips -RunDir $rd -RunId 'run-del' -Queue 'PCS.WM.I2.PAYLOAD' -QueueLabel 'WM' -Append
    Assert-Throws { Write-TuRunFiles -Config $raw21 -Tu $rows[1] -Shipments $wmsShips -RunDir $rd -RunId 'run-del' -Queue 'Q' -QueueLabel 'WM' } 'already has a manifest'
    Assert-Equal 1 $r1.Count; Assert-Equal 1 $r2.Count
    $m = @(Get-RunManifest $rd)
    Assert-Equal 2 $m.Count; Assert-Equal '1;2' (@($m | ForEach-Object { $_.Seq }) -join ';') 'the sequence continues'
    Assert-Equal 'WRS;WMS' (@($m | ForEach-Object { Get-RowValue $_ 'Family' }) -join ';'); Assert-Equal 'ABSENT;ABSENT' (@($m | ForEach-Object { Get-RowValue $_ 'ExpectedStatus' }) -join ';')
    Assert-Equal 'PLANNED;OPEN' (@($m | ForEach-Object { Get-RowValue $_ 'Status' }) -join ';') 'ANY: each shipment''s own status is the case''s'
    Assert-Equal 'DELETE_WRS_T001@PLANNED;DELETE_WMS_T002@OPEN' (@($m | ForEach-Object { Get-RowValue $_ 'TestCaseId' }) -join ';')
    Assert-Equal 'DELETE;CANCELLED' (@($m | ForEach-Object { Get-RowValue $_ 'EnvelopeAction' }) -join ';'); Assert-Equal 'TU;TU' (@($m | ForEach-Object { Get-RowValue $_ 'PayloadKind' }) -join ';')
    Assert-Equal '' (Get-RowValue $m[0] 'AppliedValues'); Assert-Equal 'brewery=BLDV;brewery=BLDV;destination=23110' (Get-RowValue $m[1] 'AppliedValues')
    Assert-Match $m[1].File '^002_DELETE_WMS_T002_OPEN_WM_299417_CANCELLED\.xml$'
    Assert-Match $m[0].Description 'the shipment must be gone afterwards'
    $wrsOut = [System.IO.File]::ReadAllText((Join-Path $rd $m[0].File))
    Assert-Equal '28000284' (Get-PayloadRecord -PayloadText $wrsOut).Substring(0, 8); Assert-Match $wrsOut '<SenderID>WRS</SenderID>.*<Action>DELETE</Action>'
    $wmsOut = [System.IO.File]::ReadAllText((Join-Path $rd $m[1].File))
    Assert-True ($wmsOut.IndexOf('<Data>') -lt 0) 'the WMS message is written whole'
    Assert-Match $wmsOut 'RMRKey="299417 "'; Assert-Match $wmsOut '<RMRLoadDetails BreweryCode="BLDV"'; Assert-Match $wmsOut '<ControlData BreweryCode="BLDV"'; Assert-Match $wmsOut 'Destination="23110"'; Assert-Match $wmsOut 'Origin="21200"'
    Assert-Match $wmsOut 'SMTStatus="CANCELLED "'
    Assert-Equal $wmsMsg.Length $wmsOut.Length 'byte for byte the template''s length'
    & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-del' 6>$null
    $proof = @(Import-Csv (Join-Path $rd 'verify-payloads.csv'))
    Assert-Equal 'PASS;PASS' (@($proof | ForEach-Object { $_.Result }) -join ';')
    Assert-Equal '1;4' (@($proof | ForEach-Object { $_.DiffCount }) -join ';')
    [System.IO.File]::WriteAllText((Join-Path $rd $m[1].File), $wmsOut.Replace('DestinationState="MO"', 'DestinationState="IL"'), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-del' 6>$null } 'failed verification'
    Assert-Match ([string](@(Import-Csv (Join-Path $rd 'verify-payloads.csv'))[1].Detail)) 'outside the change fields'
    # A value the load lacks is refused at build, never defaulted; a wrong-width number too.
    Assert-Throws { Write-TuRunFiles -Config $raw21 -Tu $rows[1] -Shipments @([pscustomobject]@{ ShipmentNumber = '299418'; LoadId = '1'; StatusName = 'OPEN'; Carrier = ''; Brewery = ''; Destination = '23110' }) -RunDir (Join-Path $outRoot 'run-nob') -RunId 'run-nob' -Queue 'Q' -QueueLabel 'WM' } "takes the load's brewery, which is blank"
    Assert-Throws { Write-TuRunFiles -Config $raw21 -Tu $rows[1] -Shipments @([pscustomobject]@{ ShipmentNumber = '29941800'; LoadId = '1'; StatusName = 'OPEN'; Carrier = ''; Brewery = 'BLDV'; Destination = '23110' }) -RunDir (Join-Path $outRoot 'run-wid') -RunId 'run-wid' -Queue 'Q' -QueueLabel 'WM' } 'takes a 6-digit shipment number'
}

It 'the wiring: New-PerformanceRun builds a TU kind from harness-made shipments (any creator, a carrier when the row writes one) and never sends; Test-Payload has the TU branch; Send-Payloads gives an EDI / TU row no change groups; the import tool keeps the owner''s decisions as named defaults' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'New-PerformanceRun.ps1'))
    # A TU kind on the database (TU_CLOSED, the DELETE kinds) takes the EDI kinds' pool - any maker, a carrier only when the row writes one, each row in ITS family's key shape, spread over the statuses at ANY - and never the harness-made list; a MODIFY kind on it is refused by name.
    Assert-Match $t '\} elseif \(\$isTu -and \(Get-PerformanceKindSource -Config \$cfg -KindInfo \$k\) -eq ''database''\) \{'
    Assert-Match $t 'if \(\$KindInfo\.PSObject\.Properties\[''Source''\] -and "\$\(\$KindInfo\.Source\)" -ne ''''\) \{ return \[string\]\$KindInfo\.Source \}' 'the kind''s own Source (ANY / absent = database) wins'
    Assert-Match $t '\$shape = Get-ShipmentKeyShape -KeyFormat \(\[string\]\$ld\.ShipmentKeyFormat\) -IdWidth \(\[int\]\$tu\.IdWidth\)' 'the family''s key shape'
    Assert-Match $t 'Get-DbShipmentPoolSpread -Settings \$ld -StatusIds \$ids -Count \$share -KeyPattern \$shape\.Pattern -KeyLike \$shape\.Like -RequireCarrier \$needCarrier' 'ANY: spread over the statuses'
    Assert-Match $t 'Get-DbShipmentPool -Settings \$ld -StatusId \$tu\.StatusId -Count \$share -KeyPattern \$shape\.Pattern -KeyLike \$shape\.Like -Config \$fcfg -HarnessRoot \$root -Password \$DbPassword -RequireCarrier \$needCarrier'
    Assert-Match $t '\$needCarrier = Test-TuNeedsCarrier \$tu'
    Assert-Match $t 'Write-TuRunFiles -Config \$cfg -Tu \$tu -Shipments \$pool -RunDir \$runDir -RunId \$RunId -Queue \$queueName -QueueLabel \$queueLabel -Append:\(-not \$first\)' 'a kind of several rows appends'
    Assert-Match $t 'if \(\$tu\.Family -ne ''SSM''\) \{ \$fcfg = Resolve-HarnessConfigForFamily -Config \$qcfg -Family \$tu\.Family \}' 'the family''s database settings'
    # Send-Payloads: a row whose shipment must be GONE (ExpectedStatus ABSENT) passes on NOT FOUND as DELETED and fails by status otherwise; Test-Payload hands the family and the load values to the proof.
    $sp0 = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $sp0 "\`$expectAbsent = \(\(Get-RowValue \`$row 'ExpectedStatus'\)\.Trim\(\)\.ToUpper\(\) -eq 'ABSENT'\)"
    Assert-Match $sp0 "if \(\`$after\.Name -eq 'NOT FOUND'\) \{ \`$after = \[pscustomobject\]@\{ Name = 'DELETED'; Error = '' \}; \`$changed = \`$false \}"
    Assert-Match $sp0 'expected the shipment to be GONE after'
    $tp0 = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Test-Payload.ps1'))
    Assert-Match $tp0 '-RecordIs \$tuRecordIs -IdWidth \$tuIdWidth -LoadValues \$tuValues'
    # Verify-Ids PostRun: a modify-only id with ExpectedStatus ABSENT must be GONE from TMS (the authority); the PCS log row is downgraded as ever.
    $vi0 = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Verify-Ids.ps1'))
    Assert-Match $vi0 "\} elseif \(\`$expStatusById\.ContainsKey\(\`$id\) -and \`$expStatusById\[\`$id\] -eq 'ABSENT'\) \{"
    Assert-Match $vi0 'was to be DELETED but is still a shipment in TMS'
    Assert-True ('95000001 was to be DELETED but is still a shipment in TMS (x)' -notmatch 'expected (present|absent) but is') 'the TMS failure survives the PCS downgrade filter'
    Assert-Match $t "shipmentSource 'database' is for TU kinds only"
    Assert-True ($t.IndexOf("-eq 'database') {") -lt $t.IndexOf('MODIFY and TU kinds: existing HARNESS-MADE shipments')) 'the database branch comes before the harness-made one'
    Assert-Match $t '\$isTu = \$k\.PSObject\.Properties\[''Tu''\] -and \$k\.Tu'
    Assert-Match $t 'if \(Test-TuNeedsCarrier \$k\.Tu\) \{ \$selArgs\[''RequireCarrier''\] = \$true \}' 'a load without a carrier is skipped, never defaulted'
    Assert-Match $t '\$selArgs\[''AnyCreator''\] = \$true'
    Assert-Match $t 'Select-ExistingShipments -Created \$created -DbRows \$db -Status \$status -Count \$Count @selArgs'
    Assert-Match $t 'Write-TuRunFiles -Config \$cfg -Tu \$tu -Shipments \$sel\.Taken -RunDir \$runDir -RunId \$RunId -Queue \$queueName -QueueLabel \$queueLabel'
    Assert-Match $t 'Run a regression \(Full regression / Single test\) whose cases are pushed to \$status' 'the remedy names how a harness-made shipment reaches TENDERED / TENDER_ACCEPTED'
    Assert-True ($t -notmatch 'Send-MqPayload|& \(Join-Path \$root ''Send-Payloads') 'it builds, it never sends'
    Assert-True ($t.IndexOf('if ($isTu) {') -lt $t.IndexOf('# The MODIFY scenario(s) to apply')) 'a TU kind never looks for a MODIFY scenario'
    $tp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Test-Payload.ps1'))
    Assert-Match $tp "elseif \(\`$payloadKind -eq 'TU'\) \{" 'the TU branch'
    Assert-Match $tp 'Test-TuPayload -PayloadText \$text -TemplateText \(\[System\.IO\.File\]::ReadAllText\(\$tpl\)\) -Fields \$tuFields\s+`\s+-ShipmentNumber \(\[string\]\$row\.LegacyShipNum\) -Carrier \(Get-RowValue \$row ''Carrier''\) -DateDays \$dateDays'
    $sp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $sp "if \(\(Get-RowValue \`$Row 'PayloadKind'\)\.Trim\(\) -ne ''\) \{ \`$script:caseChangeGroups\[\`$key\] = @\(\); return @\(\) \}" 'a status message changes no load field'
    $it = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tools/Import-TuSheet.ps1'))
    Assert-True ($it -notmatch '\[string\]\s*\$\w+\s*=\s*\(Join-Path \$PSScriptRoot') 'no $PSScriptRoot default in the param block'
    Assert-Match $it "\[string\[\]\] \`$DisabledOn = @\('\*scaled\*'\)" 'scaled also dont send'
    Assert-Match $it "\[hashtable\] \`$StatusOn = @\{ '\*tender\*up\*' = 'TENDERED' \}" 'the tender update goes to a tendered load'
    Assert-Match $it "\[string\] \`$DefaultStatus = 'TENDER_ACCEPTED'" 'the carrier-side events to an accepted one'
    Assert-Match $it 'Find-TuChangeFields -Record \$record -FieldMap \$fieldMap -Carriers \$parsed\.Carriers -Numbers \$parsed\.Numbers -Dates:\(\$parsed\.DateDays -gt 0\)' 'positions are detected, never typed'
    Assert-Match $it 'Import-TuScenarios -Path \$tmp -Config \$cfg -IncludeDisabled' 'proved through the loader before writing'
    $lib = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Performance.Common.ps1'))
    Assert-True ($lib -notmatch 'GetNewClosure') 'no closures in lib code'
    $hc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Harness.Common.ps1'))
    Assert-Match $hc '\[System\.IO\.FileShare\]::ReadWrite\)' 'the workbook reads while Excel has it open'
}
