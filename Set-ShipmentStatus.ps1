<#
    Set-ShipmentStatus.ps1

    Drives ONE shipment to an operational status through the TMS status API,
    verifying against the database after each call. A thin CLI over
    lib/StatusApi.Common.ps1 - the batch runner and the UI call the same
    functions, so there is one implementation of the transition map.

    Transition map (a shipment sits in PLANNED right after its ADD):
      PLANNED         no calls at all
      OPEN            ProcessLoadReturnToOpen            [UNVERIFIED]
      TENDERED        processTender
      TENDER_ACCEPTED processTender THEN processTenderAccept

    TENDER_ACCEPTED is never reachable in a single call.

    TWO THINGS TO KNOW BEFORE RELYING ON THIS

    1. The SystemLoadID lookup does not work through the PCS_RO grant: the
       join runs through LD_LEG_T / LD_LEG_DETL_T, which that account cannot
       see (verified 2026-08-06). Pass -SystemLoadId explicitly, or settle the
       join with sql/explore-loadid.sql first.
    2. PLANNED -> OPEN is UNVERIFIED - the only observed run returned HTTP 500
       with a Server.userException. processTenderAccept is confirmed working.

    The Basic auth token comes from TMS_STATUS_API_TOKEN, then Windows
    Credential Manager (statusApi.credentialTarget), then a prompt. It is
    never written to disk and never logged.

    Examples
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 10450003 -TargetStatus TENDERED -SystemLoadId 23354896
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 10450003 -TargetStatus TENDER_ACCEPTED -SystemLoadId 23354896 -WhatIfEnvelope
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string] $ShipmentNumber,
    [Parameter(Mandatory = $true)][ValidateSet('PLANNED', 'OPEN', 'TENDERED', 'TENDER_ACCEPTED')]
    [string] $TargetStatus,
    [string] $ConfigPath   = '',
    [string] $SystemLoadId = '',
    [string] $SystemPlanId = '',
    [string] $CarrierCode  = '',
    [string] $Token        = '',
    # Print the exact request bodies and send nothing. The offline path, and
    # the way to eyeball an envelope before it goes anywhere near TS1.
    [switch] $WhatIfEnvelope
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')
. (Join-Path $PSScriptRoot 'lib/StatusApi.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$settings = Get-StatusApiSettings -Config $cfg
$plan = @(Get-StatusTransitionPlan -TargetStatus $TargetStatus)

Write-Host ''
Write-Host "Set-ShipmentStatus  $ShipmentNumber -> $TargetStatus" -ForegroundColor White
Write-Host "  environment: $($settings.Environment)  $($settings.BaseUrl)" -ForegroundColor DarkGray
if ($plan.Count -eq 0) {
    Write-Host '  PLANNED needs no API calls - a shipment is already there after its ADD.' -ForegroundColor Green
    Write-Host ''
    return
}
Write-Host "  calls      : $($plan -join ' then ')" -ForegroundColor DarkGray
if ($TargetStatus -eq 'OPEN') {
    Write-Host '  WARNING: PLANNED -> OPEN is UNVERIFIED (one observed run returned HTTP 500, Server.userException).' -ForegroundColor Yellow
}

if ($WhatIfEnvelope) {
    $loadId = $SystemLoadId
    if (-not $loadId) { $loadId = '{SYSTEM_LOAD_ID}' }
    foreach ($op in $plan) {
        Write-Host ''
        Write-Host "--- $op ---" -ForegroundColor Cyan
        $carrier = $CarrierCode; if (-not $carrier) { $carrier = $settings.CarrierCode }
        Write-Host (New-StatusApiEnvelope -Operation $op -SystemLoadId $loadId -SystemPlanId $SystemPlanId `
                        -CarrierCode $carrier -TenderAcceptedBy $settings.TenderAcceptedBy)
    }
    Write-Host ''
    Write-Host 'Nothing sent (-WhatIfEnvelope).' -ForegroundColor Yellow
    Write-Host ''
    return
}

$res = Set-ShipmentStatus -ShipmentNumber $ShipmentNumber -TargetStatus $TargetStatus `
            -Settings $settings -SystemLoadId $SystemLoadId -SystemPlanId $SystemPlanId `
            -CarrierCode $CarrierCode -Token $Token -Config $cfg

Write-Host ''
foreach ($c in $res.Calls) {
    $colour = 'Green'; if (-not $c.Ok) { $colour = 'Red' }
    Write-Host ("  {0,-24} attempt {1}  HTTP {2}  {3}ms" -f $c.Operation, $c.Attempt, $c.StatusCode, $c.ElapsedMs) -ForegroundColor $colour
    # Full verbatim fault body - nothing in this pipeline shortens error text.
    if ($c.Error) { Write-Host $c.Error -ForegroundColor Red }
}

Write-Host ''
if ($res.Ok) {
    Write-Host "Reached $($res.StatusReached) in $($res.ElapsedMs)ms (load id $($res.SystemLoadId))." -ForegroundColor Green
    Write-Host ''
} else {
    Write-Host "FAILED to reach $TargetStatus." -ForegroundColor Red
    Write-Host $res.Error -ForegroundColor Red
    Write-Host ''
    throw "shipment $ShipmentNumber did not reach $TargetStatus"
}
