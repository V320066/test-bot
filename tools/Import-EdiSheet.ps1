<#
    Import-EdiSheet.ps1 - the EDI registry from the owner's workbook (owner,
    2026-10-14: "edi which i have added in scenarios-template sheet under edi
    sheet with which operational status with in transit meaning 335 and what
    has to be changed").

    The EDI sheet has one row per flow: Flowname, Payload (the whole XML
    message), operational status ("Intransit - 335", "Tendered") and
    "changes required in payload according to shipment in DB" - the elements,
    pasted from the payload, whose values come from the shipment the harness
    picks (<Shipment><Number>, <OrderNum>, <ScacCd>, <EquipmentOwnerCd>,
    <AppSenderId>). This tool writes scenarios-edi.csv:

        scenario_id,enabled,name,status,action,change_elements,payload,kind

    scenario_id is the flow name's slug (EDI 214 A -> EDI_214_A), status the
    confirmed status NAME (335 -> IN_TRANSIT), action the payload's own
    <Action>, change_elements the element NAMES the sheet lists (; list, in
    sheet order), payload the message byte for byte minus trailing
    whitespace, kind the PERFORMANCE KIND the row belongs to (since
    2026-10-28; owner: "combine edi 214 both edi a and edi aa and for edi
    990 combine edi 990 a and edi 990 d" and send them equally): by default
    the payload's Action - EDI214 -> EDI_214, EDI990 -> EDI_990 - so every
    row of one flow is one kind and a run of it deals its N shipments over
    the rows in turn; -KindOn (name pattern -> kind) overrides it by name.
    Two rows of a kind with the same payload byte for byte, or at different
    statuses, are refused (Group-EdiRowsByKind) - "payloads are different
    check that". Every row is validated by the same loader the harness uses
    (Import-EdiScenarios) before anything is written. Like scenarios.csv the
    file is GENERATED: change the sheet, re-run, never hand-edit.

        .\tools\Import-EdiSheet.ps1                                    # report only
        .\tools\Import-EdiSheet.ps1 -OutPath scenarios-edi.csv -Force
#>
[CmdletBinding()]
param(
    [string] $SheetPath = '',
    [string] $SheetName = 'EDI',
    [string] $OutPath   = '',
    [string] $ConfigPath = '',
    # The performance kind a row belongs to, by flow NAME (wildcards); a row
    # no pattern names takes its payload's Action: EDI214 -> EDI_214. Empty
    # by default - the Action is the owner's grouping ("combine edi 214 both
    # edi a and edi aa and for edi 990 combine edi 990 a and edi 990 d").
    [hashtable] $KindOn = @{},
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

function ConvertTo-EdiSlug {
    param([string] $Name)
    $s = ($Name -replace '[^\x20-\x7E]', '?').ToUpper()
    $s = [regex]::Replace($s, '[^A-Z0-9]+', '_').Trim('_')
    if ($s -eq '') { throw "flow name '$Name' leaves nothing usable for a scenario id" }
    return $s
}

# Read-XlsxSheet hands back an array of row arrays; assigning (not @()-wrapping)
# keeps the rows separate.
$rows = Read-XlsxSheet -Path $SheetPath -Name $SheetName
if ($null -eq $rows) { $rows = @() }
if (@($rows).Count -lt 2) { throw "sheet '$SheetName' has no data rows" }
# Header: find the columns by name rather than position.
$header = @($rows[0] | ForEach-Object { ([string]$_).Trim().ToLower() })
function Find-Col { param([string[]] $Needles)
    for ($i = 0; $i -lt $header.Count; $i++) { foreach ($n in $Needles) { if ($header[$i] -like $n) { return $i } } }
    return -1
}
$cName = Find-Col @('flowname', 'flow name', 'flow*', 'name')
$cPayload = Find-Col @('payload')
$cStatus = Find-Col @('operational status', '*status*')
$cChanges = Find-Col @('changes required*', '*changes*')
foreach ($pair in @(@('Flowname', $cName), @('Payload', $cPayload), @('operational status', $cStatus), @('changes required in payload according to shipment in DB', $cChanges))) {
    if ($pair[1] -lt 0) { throw "sheet '$SheetName' has no '$($pair[0])' column (header: $($header -join ' | '))" }
}

function Get-EdiKindName {
    # -KindOn by name first, else the Action: EDI214 -> EDI_214, EDI990 ->
    # EDI_990 (an Action without the EDI prefix is prefixed as it stands).
    param([string] $Name, [string] $Sid, [string] $Action)
    foreach ($k in @($KindOn.Keys | Sort-Object)) { if ($Name -like $k -or $Sid -like $k) { return ([string]$KindOn[$k]).Trim().ToUpper() } }
    $a = $Action.Trim().ToUpper()
    if ($a -match '^EDI[_ -]?(.+)$') { $a = $Matches[1] }
    $a = [regex]::Replace($a, '[^A-Z0-9]+', '_').Trim('_')
    if ($a -eq '') { throw "Action '$Action' leaves nothing usable for a kind name" }
    return 'EDI_' + $a
}

$columns = @('scenario_id', 'enabled', 'name', 'status', 'action', 'change_elements', 'payload', 'kind')
$lines = @(($columns -join ','))
$report = @(); $count = 0; $seen = @{}
for ($r = 1; $r -lt $rows.Count; $r++) {
    $row = @($rows[$r])
    $name = (Get-Cell $row $cName).Trim()
    $payload = ([string](Get-Cell $row $cPayload)).TrimEnd("`r", "`n", ' ', "`t").TrimStart("`r", "`n", ' ', "`t")
    if ($name -eq '' -and $payload -eq '') { continue }
    if ($name -eq '') { throw "row $($r + 1): a payload with no flow name" }
    if ($payload -eq '') { throw "row $($r + 1) '$name': no payload" }
    $sid = ConvertTo-EdiSlug $name
    if ($seen.ContainsKey($sid)) { throw "row $($r + 1): flow '$name' slugs to '$sid', already used" }
    $seen[$sid] = $true
    $statusText = (Get-Cell $row $cStatus).Trim()
    $st = Resolve-HarnessStatus -Config $cfg -Text $statusText
    $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
    if (-not $am.Success) { throw "row $($r + 1) '$name': the payload has no <Action>" }
    $action = $am.Groups[1].Value.Trim()
    $els = @()
    foreach ($m in [regex]::Matches((Get-Cell $row $cChanges), '<([A-Za-z_][A-Za-z0-9_.-]*)>')) {
        $e = $m.Groups[1].Value
        if ($els -contains $e) { continue }
        # Only elements the payload carries WITH a value are changeable; a
        # wrapper pasted along (<Shipment>) is skipped, not an error.
        if ([regex]::Matches($payload, "<$e>[^<]+</$e>").Count -eq 0) { continue }
        $els += $e
    }
    if ($els.Count -eq 0) { throw "row $($r + 1) '$name': the changes column names no element the payload carries with a value" }
    $kindName = Get-EdiKindName -Name $name -Sid $sid -Action $action
    $cells = @($sid, 'Y', $name, $st.Name, $action, ($els -join ';'), $payload, $kindName)
    $lines += (@($cells | ForEach-Object { ConvertTo-HarnessCsvCell ([string]$_) }) -join ',')
    $report += ('{0,-16} {1,-12} {2,-8} {3,-12} kind {4,-10} {5}' -f $sid, $name, $action, $st.Name, $kindName, (@($els | ForEach-Object { "<$_>" }) -join ' '))
    $count++
}
if ($count -eq 0) { throw "sheet '$SheetName' has no flows" }

Write-Host ("{0} sheet '{1}': {2} flow(s)" -f $SheetPath, $SheetName, $count) -ForegroundColor White
foreach ($l in $report) { Write-Host "  $l" -ForegroundColor Gray }

# Prove the result loads through the harness loader before writing, and
# that its kinds hold together: one status per kind, no two rows of a kind
# with the same payload (owner: "payloads are different check that").
$tmp = [System.IO.Path]::GetTempFileName()
try {
    [System.IO.File]::WriteAllText($tmp, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $back = @(Import-EdiScenarios -Path $tmp -Config $cfg)
    if ($back.Count -ne $count) { throw "wrote $count flow(s) but $($back.Count) load back" }
    $groups = Group-EdiRowsByKind -Rows $back
    foreach ($kname in @($groups.Keys)) {
        $g = @($groups[$kname])
        Write-Host ("  kind {0}: {1} payload(s) - {2}{3}" -f $kname, $g.Count, (@($g | ForEach-Object { $_.ScenarioId }) -join ' + '), $(if ($g.Count -gt 1) { ', dealt equally in a performance run' } else { '' })) -ForegroundColor Cyan
    }
} finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }

if ($OutPath -eq '') {
    Write-Host ''
    Write-Host 'No -OutPath given: nothing written. Re-run with -OutPath scenarios-edi.csv [-Force] to write the registry.' -ForegroundColor Cyan
    return
}
if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }
[System.IO.File]::WriteAllText($OutPath, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Written: $OutPath ($count flow(s))" -ForegroundColor Green
