<#
    Import-TuSheet.ps1 - the TU registry from the owner's workbook (owner,
    2026-10-21: "in scenarios template - in TU sheet some payloads and what
    to change and follow usual rules, this is for performance testing -
    picked, download and closed ... on already existing shipments but dont
    send add and scaled also dont send and also tender update - we did
    tender updates before").

    The TU sheet has one row per message and no header: the name (A), the
    whole SSM LegacyData message (B), a '.' and the owner's notes (D) -
    "change shipment id and CARRIER ID that is MUWQ", "the dates can be 1
    week later", "the shipment id is two places after data - 45471186".
    This tool writes scenarios-tu.csv:

        scenario_id,enabled,name,status,action,change_fields,date_days,payload,family,kind,expect

    The last three since 2026-10-27 (the Delete SSM / Delete WRS / Delete
    WMS rows): family = the message's family read off the message itself
    (blank = SSM; WRS by its SenderID; WMS by having no <Data>), kind = the
    performance kind the row belongs to when several rows share one
    (-KindOn: Delete WRS + Delete WMS = DELETE_NONSSM), expect = absent
    when the shipment must be GONE afterwards (-ExpectAbsentOn). A row at
    status ANY (the notes' "any operational status", or -AnyStatusOn)
    draws its shipments from every status, spread equally. A non-SSM
    row's change fields come from ITS family's field map (the id fields;
    the load values the notes name - brewery, destination - where
    config.performance.tu.valueFields puts them; a value TMS holds no
    column for, origin, is reported and left as the template has it).

    scenario_id is the name's slug (Tenderupdate -> TENDERUPDATE), enabled
    N for the rows that must not be sent (-DisabledOn, default *scaled*),
    status the operational status the shipments must be at (the notes'
    when they name one, else -StatusOn by name, else -DefaultStatus),
    action the payload's own <Action>, change_fields WHERE the record
    names the shipment, the carrier and its date stamps (<kind>@<offset>:
    <length>, 1-based like fieldmap.csv - detected by Find-TuChangeFields
    from the record and the notes, never typed), date_days the notes' "1
    week later" as 7 (blank when the notes do not move the dates), payload
    the message byte for byte minus surrounding whitespace. Every row is
    validated by the same loader the harness uses (Import-TuScenarios)
    before anything is written. Like scenarios.csv the file is GENERATED:
    change the sheet, re-run, never hand-edit.

        .\tools\Import-TuSheet.ps1                                   # report only
        .\tools\Import-TuSheet.ps1 -OutPath scenarios-tu.csv -Force
#>
[CmdletBinding()]
param(
    [string] $SheetPath = '',
    [string] $SheetName = 'TU',
    [string] $OutPath   = '',
    [string] $ConfigPath = '',
    [string] $FieldMapPath = '',
    # Rows (by name or slug) kept in the registry but never offered as a
    # kind: the owner's "scaled also dont send".
    [string[]] $DisabledOn = @('*scaled*'),
    # The status a row's shipments must be at when its notes name none:
    # by name (wildcards), else -DefaultStatus. The tender update goes to a
    # TENDERED load (the 2026-10-09 run sent TNRDUP at TENDERED and at
    # TENDER_ACCEPTED; a tender update belongs to an outstanding tender);
    # the carrier-side events (picked, download, closed) to a load whose
    # tender was accepted - the furthest status the harness drives to.
    [hashtable] $StatusOn = @{ '*tender*up*' = 'TENDERED' },
    [string] $DefaultStatus = 'TENDER_ACCEPTED',
    # 2026-10-27, the three Delete rows. -KindOn: the performance kind a row
    # belongs to, by name (several rows may share one - owner: "put delete
    # wrs and delete wms in same bracket or test as delete Non ssm"); a row
    # not named here is its own kind, TU_<scenario_id>. -ExpectAbsentOn:
    # rows whose shipments must be GONE from the database afterwards ("this
    # payload will cause it to get deleted and shipment wont exist").
    # -AnyStatusOn: rows whose shipments come from EVERY operational status,
    # spread equally, when the notes do not already say so ("take from any
    # operational status try to keep eqal within all" - ConvertFrom-TuNotes
    # reads that phrase). The row's FAMILY is read off the message itself
    # (SenderID WRS; no <Data> = the WMS XML), never off the name.
    [hashtable] $KindOn = @{ '*delete*ssm*' = 'DELETE_SSM'; '*delete*wrs*' = 'DELETE_NONSSM'; '*delete*wms*' = 'DELETE_NONSSM' },
    [string[]] $ExpectAbsentOn = @('*delete*'),
    [string[]] $AnyStatusOn = @('*delete*'),
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'lib/Harness.Common.ps1')
. (Join-Path $root 'lib/Performance.Common.ps1')
if ($SheetPath -eq '') { $SheetPath = Join-Path $root 'scenarios-template.xlsx' }
if ($ConfigPath -eq '') { $ConfigPath = Join-Path $root 'config.json' }
if ($FieldMapPath -eq '') { $FieldMapPath = Join-Path $root 'fieldmap.csv' }
if (-not (Test-Path $SheetPath)) { throw "sheet not found: $SheetPath" }
$cfg = Import-HarnessConfig -Path $ConfigPath
$fieldMap = Import-HarnessFieldMap -Path $FieldMapPath

function ConvertTo-TuSlug {
    param([string] $Name)
    $s = ($Name -replace '[^\x20-\x7E]', '?').ToUpper()
    $s = [regex]::Replace($s, '[^A-Z0-9]+', '_').Trim('_')
    if ($s -eq '') { throw "row name '$Name' leaves nothing usable for a scenario id" }
    return $s
}

# Read-XlsxSheet hands back an array of row arrays; assigning (not @()-wrapping)
# keeps the rows separate.
$rows = Read-XlsxSheet -Path $SheetPath -Name $SheetName
if ($null -eq $rows) { $rows = @() }
if (@($rows).Count -lt 1) { throw "sheet '$SheetName' has no rows" }

$columns = @('scenario_id', 'enabled', 'name', 'status', 'action', 'change_fields', 'date_days', 'payload', 'family', 'kind', 'expect')
$lines = @(($columns -join ','))
$report = @(); $count = 0; $seen = @{}
$familyMaps = @{}
function Test-NameOn { param([string] $Name, [string] $Slug, [string[]] $Patterns)
    foreach ($p in @($Patterns)) { if ($Name -like $p -or $Slug -like $p) { return $true } }
    return $false
}
for ($r = 0; $r -lt $rows.Count; $r++) {
    $row = @($rows[$r])
    $cells = @($row | ForEach-Object { ([string]$_).Trim() })
    $name = ''; if ($cells.Count -gt 0) { $name = $cells[0] }
    # The message is the first cell that is XML; the notes are every other
    # non-empty cell after it (the sheet's '.' column is skipped).
    $payloadIx = -1
    for ($c = 1; $c -lt $cells.Count; $c++) { if ($cells[$c].StartsWith('<')) { $payloadIx = $c; break } }
    if ($payloadIx -lt 0) {
        if ($name -eq '') { continue }
        if ($r -eq 0) { continue }    # a header row, if the sheet ever gets one
        throw "row $($r + 1) '$name': no payload (no cell starting with '<')"
    }
    if ($name -eq '') { throw "row $($r + 1): a payload with no name" }
    $payload = $cells[$payloadIx]
    $notes = @()
    for ($c = $payloadIx + 1; $c -lt $cells.Count; $c++) { if ($cells[$c] -ne '' -and $cells[$c] -ne '.') { $notes += $cells[$c] } }
    $noteText = ($notes -join ' ')
    $sid = ConvertTo-TuSlug $name
    if ($seen.ContainsKey($sid)) { throw "row $($r + 1): name '$name' slugs to '$sid', already used" }
    $seen[$sid] = $true
    # The family, from the message itself: SSM (a LegacyData message from
    # SSM), WRS (SenderID WRS), WMS (no <Data> - the RMRLoadDetails XML).
    $fam = Get-TuFamilyForPayload -Config $cfg -PayloadText $payload -HarnessRoot $root
    $famName = ''; if (-not $fam.IsDefault) { $famName = [string]$fam.Name }
    $parsed = ConvertFrom-TuNotes -Notes $noteText -Config $cfg
    $record = ''; $action = ''; $found = $null; $skipped = @()
    if ($fam.IsDefault) {
        $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
        if (-not $am.Success) { throw "row $($r + 1) '$name': the payload has no <Action>" }
        $action = $am.Groups[1].Value.Trim()
        try { $record = Get-PayloadRecord -PayloadText $payload } catch { throw "row $($r + 1) '$name': $($_.Exception.Message)" }
        try { $found = Find-TuChangeFields -Record $record -FieldMap $fieldMap -Carriers $parsed.Carriers -Numbers $parsed.Numbers -Dates:($parsed.DateDays -gt 0) }
        catch { throw "row $($r + 1) '$name': $($_.Exception.Message)" }
    } else {
        # A non-SSM family: its own field map says where the id and the
        # load values sit; its action is the <Action> (WRS) or the
        # actionField attribute (WMS SMTStatus).
        if (-not $familyMaps.ContainsKey($fam.Name)) { $familyMaps[$fam.Name] = Import-HarnessFieldMap -Path ([string]$fam.FieldMapPath) }
        $fmap = $familyMaps[$fam.Name]
        $record = Get-FamilyPayloadRecord -Family $fam -PayloadText $payload
        if ($fam.RecordIs -eq 'payload') {
            if (-not $fam.ActionField) { throw "row $($r + 1) '$name': family $($fam.Name) names no actionField" }
            $action = (Get-RecordField -Record $record -FieldMap $fmap -Name ([string]$fam.ActionField.Field)).Trim()
        } else {
            $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
            if (-not $am.Success) { throw "row $($r + 1) '$name': the payload has no <Action>" }
            $action = $am.Groups[1].Value.Trim()
        }
        try { $found = Find-FamilyTuChangeFields -Family $fam -Record $record -FieldMap $fmap -Values $parsed.Values -Dates:($parsed.DateDays -gt 0) -Config $cfg }
        catch { throw "row $($r + 1) '$name': $($_.Exception.Message)" }
        $skipped = @($found.Skipped)
    }
    $statusText = $parsed.Status
    if ($statusText -eq '' -and (Test-NameOn -Name $name -Slug $sid -Patterns $AnyStatusOn)) { $statusText = 'ANY' }
    if ($statusText -eq '') {
        foreach ($k in @($StatusOn.Keys | Sort-Object)) { if ($name -like $k -or $sid -like $k) { $statusText = [string]$StatusOn[$k]; break } }
    }
    if ($statusText -eq '') { $statusText = $DefaultStatus }
    $statusName = 'ANY'
    if ($statusText -ne 'ANY') { $statusName = (Resolve-HarnessStatus -Config $cfg -Text $statusText).Name }
    $enabled = 'Y'
    foreach ($d in @($DisabledOn)) { if ($name -like $d -or $sid -like $d) { $enabled = 'N'; break } }
    $kindName = ''
    foreach ($k in @($KindOn.Keys | Sort-Object)) { if ($name -like $k -or $sid -like $k) { $kindName = [string]$KindOn[$k]; break } }
    $expect = ''
    if (Test-NameOn -Name $name -Slug $sid -Patterns $ExpectAbsentOn) { $expect = 'absent' }
    $dateDays = ''; if ($parsed.DateDays -gt 0) { $dateDays = [string]$parsed.DateDays }
    $spec = ConvertTo-TuChangeFieldSpec -Fields $found.Fields
    $cells2 = @($sid, $enabled, $name, $statusName, $action, $spec, $dateDays, $payload, $famName, $kindName, $expect)
    $lines += (@($cells2 | ForEach-Object { ConvertTo-HarnessCsvCell ([string]$_) }) -join ',')
    $famText = 'SSM'; if ($famName) { $famText = $famName }
    $report += ('{0,-14} {1} {2,-9} {3,-16} {4,-4} ship {5} {6}{7}{8}{9}' -f $sid, $enabled, $action, $statusName, $famText, $found.ShipmentNumber, $spec, $(if ($dateDays) { " dates +$dateDays days" } else { '' }), $(if ($kindName) { " kind $kindName" } else { '' }), $(if ($expect) { " expect $expect" } else { '' }))
    foreach ($s in $skipped) { $report += ('{0,-14}   not written: {1}' -f '', $s) }
    $count++
}
if ($count -eq 0) { throw "sheet '$SheetName' has no messages" }

Write-Host ("{0} sheet '{1}': {2} message(s)" -f $SheetPath, $SheetName, $count) -ForegroundColor White
foreach ($l in $report) { Write-Host "  $l" -ForegroundColor Gray }

# Prove the result loads through the harness loader before writing.
$tmp = [System.IO.Path]::GetTempFileName()
try {
    [System.IO.File]::WriteAllText($tmp, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $back = @(Import-TuScenarios -Path $tmp -Config $cfg -IncludeDisabled -HarnessRoot $root)
    if ($back.Count -ne $count) { throw "wrote $count message(s) but $($back.Count) load back" }
} finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }

if ($OutPath -eq '') {
    Write-Host ''
    Write-Host 'No -OutPath given: nothing written. Re-run with -OutPath scenarios-tu.csv [-Force] to write the registry.' -ForegroundColor Cyan
    return
}
if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }
[System.IO.File]::WriteAllText($OutPath, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Written: $OutPath ($count message(s))" -ForegroundColor Green
