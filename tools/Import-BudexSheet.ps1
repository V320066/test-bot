<#
    Import-BudexSheet.ps1 - the Budex registry from the owner's workbook
    (owner, 2026-11-03: "I have added payloads in scenario template in budex
    sheet i have added all payloads and have given what has to be changed for
    performance testing. combine accept and decilne togther for performance
    testing and TSPUpd, SET, ShipTSP, ArrivalTSPUpd these named as budex -
    other and make sure you have to combine together and keep them equally,
    sent so we have four new performance testing: 1. Accept/Decline
    2. BudexOther 3. GetAvailable 4. GetLocDetail").

    The Budex sheet has no header: the name (A) and the whole BudXRequest
    message (B), one row per message; a named row WITHOUT a message is a
    section heading ("Accept/Decline", "Other communication") and the rows
    under it share the kind the heading names. What has to be changed is
    the owner's brief (briefs/2026-11-03-budex-performance.md), carried here
    as named defaults BY ACTION (-ChangesByAction):
        GetAvailable    Param ShipmentNumber (the shipment number), SCAC (the
                        carrier), Status (the load status as the request
                        spells it), StartDate / EndDate (the load's own
                        start / end dates)
        GetLocDetail    Param LocationID (GRAN / LA / STL / OHCO / FCL /
                        BLDV in turn, used equally)
        CarrierUpdate   <ID> (the load id) and <Scac> (the carrier) - the
                        Accept / Decline / ArrivalTSPUpd / SET / TSPUpd /
                        ShipTSP rows
    and the statuses the shipments come from ("Tendered, In Transit,
    Accepted" - -Statuses) for every row that takes a shipment's value.
    This tool writes scenarios-budex.csv:

        scenario_id,enabled,name,kind,action,statuses,change_elements,payload

    scenario_id is the name's slug (ArrivalTSPUpd -> ARRIVALTSPUPD), kind
    the performance kind the row belongs to (the heading's, through -KindOn:
    "Accept/Decline" -> BUDEX_ACCEPT_DECLINE, "Other communication" ->
    BUDEX_OTHER; a row under no heading is its own kind, BUDEX_<Action>),
    action the payload's own <Action>, statuses the ; list (blank for a row
    that takes no shipment), change_elements the ; list of 'Param:<Name>' /
    '<Element>' parts, payload the message byte for byte minus surrounding
    whitespace. Every row is validated by the same loader the harness uses
    (Import-BudexScenarios) and grouped (Group-BudexRowsByKind - two rows of
    a kind with the same payload byte for byte are refused) before anything
    is written. Like scenarios.csv the file is GENERATED: change the sheet,
    re-run, never hand-edit.

        .\tools\Import-BudexSheet.ps1                                    # report only
        .\tools\Import-BudexSheet.ps1 -OutPath scenarios-budex.csv -Force
#>
[CmdletBinding()]
param(
    [string] $SheetPath = '',
    [string] $SheetName = 'Budex',
    [string] $OutPath   = '',
    [string] $ConfigPath = '',
    # The kind a section heading (or a row name) maps to, by wildcard.
    [hashtable] $KindOn = @{ '*accept*decline*' = 'BUDEX_ACCEPT_DECLINE'; '*other*' = 'BUDEX_OTHER' },
    # The parts of the message that take a value, by the payload's Action -
    # the owner's brief of 2026-11-03.
    [hashtable] $ChangesByAction = @{
        'GetAvailable'  = 'Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate'
        'GetLocDetail'  = 'Param:LocationID'
        'CarrierUpdate' = 'ID;Scac'
    },
    # The same, by row name (wildcards) - wins over the Action's list.
    [hashtable] $ChangesOn = @{},
    # The operational statuses a shipment-bound row draws from, spread
    # equally (the brief: "Tendered, In Transit, Accepted").
    [string[]] $Statuses = @('TENDERED', 'IN_TRANSIT', 'TENDER_ACCEPTED'),
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'lib/Harness.Common.ps1')
. (Join-Path $root 'lib/Performance.Common.ps1')
if ($SheetPath -eq '') { $SheetPath = Join-Path $root 'scenarios-template.xlsx' }
if ($ConfigPath -eq '') { $ConfigPath = Join-Path $root 'config.json' }
if (-not (Test-Path $SheetPath)) { throw "sheet not found: $SheetPath" }
$cfg = Import-HarnessConfig -Path $ConfigPath

function ConvertTo-BudexSlug {
    param([string] $Name)
    $s = ($Name -replace '[^\x20-\x7E]', '?').ToUpper()
    $s = [regex]::Replace($s, '[^A-Z0-9]+', '_').Trim('_')
    if ($s -eq '') { throw "name '$Name' leaves nothing usable for an id" }
    return $s
}
function Find-KindOn { param([string] $Name)
    foreach ($k in @($KindOn.Keys | Sort-Object)) { if ($Name -like $k -or (ConvertTo-BudexSlug $Name) -like $k) { return ([string]$KindOn[$k]).Trim().ToUpper() } }
    return ''
}

# Read-XlsxSheet hands back an array of row arrays; assigning (not @()-wrapping)
# keeps the rows separate.
$rows = Read-XlsxSheet -Path $SheetPath -Name $SheetName
if ($null -eq $rows) { $rows = @() }
if (@($rows).Count -lt 1) { throw "sheet '$SheetName' has no rows" }

$columns = @('scenario_id', 'enabled', 'name', 'kind', 'action', 'statuses', 'change_elements', 'payload')
$lines = @(($columns -join ','))
$report = @(); $count = 0; $seen = @{}
$groupKind = ''; $groupName = ''
for ($r = 0; $r -lt $rows.Count; $r++) {
    $row = @($rows[$r])
    $cells = @($row | ForEach-Object { ([string]$_).Trim() })
    $name = ''; if ($cells.Count -gt 0) { $name = $cells[0] }
    # The message is the first cell that is XML.
    $payloadIx = -1
    for ($c = 1; $c -lt $cells.Count; $c++) { if ($cells[$c].StartsWith('<')) { $payloadIx = $c; break } }
    if ($payloadIx -lt 0) {
        if ($name -eq '') { continue }
        # A named row with no message: a section heading. The rows under it
        # share the kind it names until the next heading.
        $groupName = $name
        $groupKind = Find-KindOn -Name $name
        if ($groupKind -eq '') { $groupKind = 'BUDEX_' + (ConvertTo-BudexSlug $name) }
        $report += ('{0,-16} heading -> kind {1}' -f $name, $groupKind)
        continue
    }
    if ($name -eq '') { throw "row $($r + 1): a payload with no name" }
    $payload = $cells[$payloadIx]
    $sid = ConvertTo-BudexSlug $name
    if ($seen.ContainsKey($sid)) { throw "row $($r + 1): name '$name' slugs to '$sid', already used" }
    $seen[$sid] = $true
    if ($payload.IndexOf('<BudXRequest') -lt 0) { throw "row $($r + 1) '$name': not a <BudXRequest> message" }
    $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
    if (-not $am.Success) { throw "row $($r + 1) '$name': the payload has no <Action>" }
    $action = $am.Groups[1].Value.Trim()
    # The kind: the row's own name first (-KindOn), else the heading above it, else its Action.
    $kindName = Find-KindOn -Name $name
    if ($kindName -eq '' -and $groupKind -ne '') { $kindName = $groupKind }
    if ($kindName -eq '') { $kindName = 'BUDEX_' + (ConvertTo-BudexSlug $action) }
    # What changes: by name, else by Action - the brief's lists.
    $changeText = ''
    foreach ($k in @($ChangesOn.Keys | Sort-Object)) { if ($name -like $k -or $sid -like $k) { $changeText = [string]$ChangesOn[$k]; break } }
    if ($changeText -eq '') {
        foreach ($k in @($ChangesByAction.Keys)) { if ($k -ieq $action) { $changeText = [string]$ChangesByAction[$k]; break } }
    }
    if ($changeText.Trim() -eq '') { throw "row $($r + 1) '$name': nothing says what changes in a $action message - add it to -ChangesByAction or -ChangesOn" }
    $changes = @(ConvertFrom-BudexChangeTokens -Text $changeText -At "row $($r + 1) '$name'")
    foreach ($c in $changes) {
        if ([regex]::Matches($payload, (Get-BudexChangePattern -Change $c)).Count -eq 0) { throw "row $($r + 1) '$name': the payload carries no $($c.Token)" }
        $null = Get-BudexChangeSource -Config $cfg -Change $c
    }
    $statusText = ''
    if (Test-BudexChangesNeedShipment -Config $cfg -Changes $changes) {
        $statusText = (@($Statuses | ForEach-Object { (Resolve-HarnessStatus -Config $cfg -Text $_).Name }) -join ';')
    }
    $cells2 = @($sid, 'Y', $name, $kindName, $action, $statusText, (ConvertTo-BudexChangeSpec -Changes $changes), $payload)
    $lines += (@($cells2 | ForEach-Object { ConvertTo-HarnessCsvCell ([string]$_) }) -join ',')
    $where = 'no shipment (the locations list)'; if ($statusText -ne '') { $where = 'shipments at ' + ($statusText.Replace(';', ' / ')) }
    $report += ('{0,-16} {1,-14} kind {2,-22} {3}; {4}' -f $sid, $action, $kindName, (ConvertTo-BudexChangeSpec -Changes $changes), $where)
    $count++
}
if ($count -eq 0) { throw "sheet '$SheetName' has no messages" }

Write-Host ("{0} sheet '{1}': {2} message(s)" -f $SheetPath, $SheetName, $count) -ForegroundColor White
foreach ($l in $report) { Write-Host "  $l" -ForegroundColor Gray }

# Prove the result loads through the harness loader before writing, and
# that its kinds hold together (one pool per kind, no two rows of a kind
# with the same payload).
$tmp = [System.IO.Path]::GetTempFileName()
try {
    [System.IO.File]::WriteAllText($tmp, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $back = @(Import-BudexScenarios -Path $tmp -Config $cfg -IncludeDisabled)
    if ($back.Count -ne $count) { throw "wrote $count message(s) but $($back.Count) load back" }
    $groups = Group-BudexRowsByKind -Rows $back
    foreach ($kname in @($groups.Keys)) {
        $g = @($groups[$kname])
        Write-Host ("  kind {0}: {1} payload(s) - {2}{3}" -f $kname, $g.Count, (@($g | ForEach-Object { $_.ScenarioId }) -join ' + '), $(if ($g.Count -gt 1) { ', dealt equally in a performance run' } else { '' })) -ForegroundColor Cyan
    }
} finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }

if ($OutPath -eq '') {
    Write-Host ''
    Write-Host 'No -OutPath given: nothing written. Re-run with -OutPath scenarios-budex.csv [-Force] to write the registry.' -ForegroundColor Cyan
    return
}
if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }
[System.IO.File]::WriteAllText($OutPath, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Written: $OutPath ($count message(s))" -ForegroundColor Green
