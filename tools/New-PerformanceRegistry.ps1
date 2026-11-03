<#
    New-PerformanceRegistry.ps1 - cut a PERFORMANCE registry: N test cases of
    one kind (ADD_SSM, ADD_NONSSM, MODIFY_SSM, MODIFY_NONSSM) from the
    registry the harness already has for that kind (owner, 2026-10-14).

    The rows cycle the eligible rows of the source registry - those that need
    exactly one ADD (an ADD kind) or exactly one ADD and one MODIFY (a MODIFY
    kind), no setup message, no manual step at the gate - each copy renamed
    <scenario_id>_P001 ... and pinned to the status its ADD lands at (SSM
    PLANNED, WRS / WMS OPEN), so the ADD phase verifies every shipment and its
    load id in the database and pushes nothing. The lib does the work
    (New-PerformanceRegistry); this is the headless entry point the UI's
    Performance mode calls too.

    Usage:
        .\tools\New-PerformanceRegistry.ps1 -Kind MODIFY_SSM -Count 50 -RunId run-20261014-150000
            -> out\run-20261014-150000\scenarios-performance.csv, then
        .\Generate-Payloads.ps1 -ScenarioCsv out\run-20261014-150000\scenarios-performance.csv -RunKind PERFORMANCE -RunId run-20261014-150000 -Queue WM
        .\Test-Payload.ps1 -RunId run-20261014-150000
        .\Verify-Ids.ps1 -Mode PreFlight -RunId run-20261014-150000
        .\Send-Payloads.ps1 -RunId run-20261014-150000 -MsgTypes ADD          # ADDs, 120 s, verify in the database, report
        .\Send-Payloads.ps1 -RunId run-20261014-150000 -MsgTypes MODIFY -Resume  # a MODIFY kind: the MODIFYs, 120 s, report

    -Report only prints the eligible / excluded rows and writes nothing.
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = '',
    [Parameter(Mandatory = $true)][string] $Kind,
    [int]    $Count = 0,
    # Where the registry goes. Blank = out\<RunId>\scenarios-performance.csv
    # when -RunId is given, else out\performance-<kind>-<utc stamp>.csv.
    [string] $OutPath = '',
    [string] $RunId   = '',
    [string] $OutRoot = '',
    # The registry to cut from. Blank = config.registries for the kind.
    [string] $SourceCsv = '',
    [switch] $Force,
    [switch] $Report
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is empty while parameters bind under powershell.exe -File, so
# every path defaults here, not in the param block.
$root = Split-Path $PSScriptRoot -Parent
if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config.json' }
if (-not $OutRoot)    { $OutRoot    = Join-Path $root 'out' }
. (Join-Path $root 'lib/Harness.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$k = Get-PerformanceKind -Kind $Kind
if (-not $SourceCsv) { $SourceCsv = Get-PerformanceRegistryPath -Config $cfg -Kind $k.Kind -HarnessRoot $root }
if (-not (Test-Path $SourceCsv)) { throw "registry not found: $SourceCsv" }

$fieldMap = Import-HarnessFieldMap -Path (Join-Path $root 'fieldmap.csv')
$familyMaps = @{ 'SSM' = $fieldMap }
foreach ($fn in @(Get-HarnessFamilyNames -Config $cfg | Where-Object { $_ -ne 'SSM' })) {
    $fam = Get-HarnessFamily -Config $cfg -Name $fn -HarnessRoot $root
    if ($fam.FieldMapPath -and (Test-Path $fam.FieldMapPath)) { $familyMaps[$fn] = Import-HarnessFieldMap -Path $fam.FieldMapPath }
}

Write-Host "New-PerformanceRegistry  $($k.Kind) ($($k.Label)) - $($k.Description)" -ForegroundColor White
Write-Host "  source   : $SourceCsv" -ForegroundColor Cyan

$rows = @(Import-HarnessScenarios -Path $SourceCsv -FieldMap $fieldMap -FieldMaps $familyMaps -Config $cfg)
$checked = @(Get-PerformanceEligibleScenarios -Scenarios $rows -Kind $k.Kind -Config $cfg -HarnessRoot $root)
$eligible = @($checked | Where-Object { $_.Eligible })
Write-Host "  eligible : $($eligible.Count) of $($rows.Count) row(s) - $(@($eligible | ForEach-Object { '{0} @{1}' -f $_.ScenarioId, $_.LandsAt }) -join ', ')" -ForegroundColor Cyan
foreach ($x in @($checked | Where-Object { -not $_.Eligible })) {
    Write-Host ("  skipped  : {0} - {1}" -f $x.ScenarioId, $x.Reason) -ForegroundColor DarkGray
}
if ($eligible.Count -eq 0) { throw "no row of $SourceCsv can be a $($k.Label) performance case" }

if ($Report) {
    Write-Host ''
    Write-Host '-Report: nothing written. Re-run with -Count <n> [-RunId <id>] to cut the registry.' -ForegroundColor Cyan
    return
}
if ($Count -lt 1) { throw '-Count must be at least 1 (the number of shipments to send), or pass -Report to list the eligible rows' }

if (-not $OutPath) {
    if ($RunId) { $OutPath = Join-Path (Join-Path $OutRoot $RunId) 'scenarios-performance.csv' }
    else { $OutPath = Join-Path $OutRoot ('performance-{0}-{1}.csv' -f $k.Kind.ToLower(), [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss')) }
}

$res = New-PerformanceRegistry -SourcePath $SourceCsv -Kind $k.Kind -Count $Count -OutPath $OutPath `
           -Config $cfg -FieldMap $fieldMap -FieldMaps $familyMaps -HarnessRoot $root -Force:$Force
Write-Host ("  written  : {0} row(s) -> {1}  (statuses {2}; {3} source row(s) cycled)" -f $res.Count, $res.Path, ($res.Statuses -join ', '), $res.Eligible.Count) -ForegroundColor Green
Write-Host ''
Write-Host 'Next:' -ForegroundColor White
$runArg = ''
if ($RunId) { $runArg = " -RunId $RunId" }
Write-Host "  .\Generate-Payloads.ps1 -ScenarioCsv `"$($res.Path)`" -RunKind PERFORMANCE$runArg -Queue <WM|ASB|LA>" -ForegroundColor White
Write-Host '  then Test-Payload, Verify-Ids -Mode PreFlight, Send-Payloads -MsgTypes ADD (120 s, verified in the database, report)' -ForegroundColor DarkGray
if ($k.MsgType -eq 'MODIFY') { Write-Host '  then Send-Payloads -MsgTypes MODIFY -Resume (the MODIFYs, 120 s, report) - the UI does this behind its gate' -ForegroundColor DarkGray }
