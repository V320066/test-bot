<#
    Set-ShipmentStatus.ps1

    Drives ONE shipment to an operational status through the TMS status API,
    verifying against the database after each call. A thin CLI over
    lib/StatusApi.Common.ps1 - the batch runner and the UI call the same
    functions, so there is one implementation of the transition map.

    Transition map (a shipment sits in PLANNED right after its ADD):
      PLANNED         no calls at all
      OPEN            processLoadReturnToOpen
      TENDERED        processTender
      TENDER_ACCEPTED processTender THEN processTenderAccept

    TENDER_ACCEPTED is never reachable in a single call.

    WHERE THE LOOKUPS GO

    The load id, the status poll and the carrier are read from the TMS LOAD
    database (config.json loadDatabase - SUPPORT@ABIQATM), through the
    read-only java/DbQuery.java. With that section configured nothing needs
    passing by hand; -SystemLoadId / -CarrierCode remain as explicit
    overrides. Without it the status is reported UNVERIFIED, never assumed.
    The load-database password comes from TMS_LOAD_DB_PASSWORD, then Windows
    Credential Manager (loadDatabase.credentialTarget, TMS_LOAD_DB), then a
    prompt; -LoadDbPassword bypasses all three for a one-off.

    All four settable statuses are verified live (2026-09-03). The brief's
    operation name ProcessLoadReturnToOpen is "not defined" on TS1; the
    accepted name is processLoadReturnToOpen and comes from
    config.statusApi.operations, and a real load has reached 300 with it.

    The Basic auth token comes from TMS_STATUS_API_TOKEN, then Windows
    Credential Manager (statusApi.credentialTarget), then a prompt. It is
    never written to disk and never logged.

    A queue with its own TMS and status API (config.*.byQueue) is resolved
    with -Queue, exactly as Send-Payloads resolves a run: for the queue
    carrying the AZURE_TMS profile (routing.queueProfiles - the WM / ASB
    routes get interchanged, tools\Swap-WmAsbQueues.ps1 -Show says which)
    that is the Azure SQL TMS and the APIM JSON endpoint
    (subscription key from TMS_APIM_KEY / Credential Manager TMS_APIM_KEY),
    and -WhatIfEnvelope then prints the JSON bodies instead of envelopes.

    Examples
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 10450003 -TargetStatus TENDERED
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 10450003 -TargetStatus TENDERED -SystemLoadId 23354896
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 10450003 -TargetStatus TENDER_ACCEPTED -SystemLoadId 23354896 -WhatIfEnvelope
      .\Set-ShipmentStatus.ps1 -ShipmentNumber 95004764 -TargetStatus OPEN -Queue PCS.WM.I2.PAYLOAD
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
    [string] $LoadDbPassword = '',
    # The queue the shipment was sent to. A queue with its own TMS and status
    # API (config.*.byQueue - the AZURE_TMS profile, on whichever WM-side
    # queue routing.queueProfiles names, 2026-10-13) is resolved here
    # exactly as Send-Payloads resolves it for a run; blank = the shipped
    # sections (the Oracle TMS and the TS1 SOAP service).
    [string] $Queue = '',
    # Where the load STARTS (2026-11-02). PLANNED, the default, is where an
    # SSM ADD lands; OPEN is where a WRS / WMS ADD lands (and where TMS
    # drops a two-stop setup load), and from there the walk is
    # setLoadToPlanned first - the APIM JSON template on the Azure queue,
    # config.statusApi.operations.setLoadToPlanned on the SOAP side.
    [ValidateSet('PLANNED', 'OPEN')]
    [string] $FromStatus = 'PLANNED',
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
$queueNotes = @()
if ($Queue) {
    $queueNotes = @(Get-QueueDbNotes -Config $cfg -Queue $Queue)
    $cfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $Queue
}
$settings = Get-StatusApiSettings -Config $cfg
$plan = @(Get-StatusTransitionPlan -TargetStatus $TargetStatus -FromStatus $FromStatus)

Write-Host ''
Write-Host "Set-ShipmentStatus  $ShipmentNumber -> $TargetStatus (from $FromStatus)" -ForegroundColor White
Write-Host "  environment: $($settings.Environment) [$($settings.Protocol)]  $($settings.BaseUrl)" -ForegroundColor DarkGray
foreach ($n in $queueNotes) { Write-Host "  $n" -ForegroundColor DarkGray }

# The load database readers. Not configured is a legitimate state (everything
# reports UNVERIFIED); configured-but-incomplete is reported and the run goes
# on reader-less so the manual -SystemLoadId / -CarrierCode path still works.
$readers = $null
if (-not $WhatIfEnvelope) {
    try { $readers = New-LoadDbReaders -Config $cfg -HarnessRoot $PSScriptRoot -Password $LoadDbPassword }
    catch { Write-Host "  load db    : NOT USABLE - $($_.Exception.Message)" -ForegroundColor Yellow }
}
if ($readers) { Write-Host "  load db    : $($readers.Description)" -ForegroundColor DarkGray }
elseif (-not $WhatIfEnvelope) { Write-Host '  load db    : none configured - status will be reported UNVERIFIED' -ForegroundColor Yellow }

if ($plan.Count -eq 0 -and -not $readers) {
    Write-Host '  PLANNED needs no API calls - a shipment is already there after its ADD - and with no load' -ForegroundColor Yellow
    Write-Host '  database to read it from, there is nothing to verify either. Nothing done.' -ForegroundColor Yellow
    Write-Host ''
    return
}
if ($plan.Count -gt 0) { Write-Host "  calls      : $($plan -join ' then ')" -ForegroundColor DarkGray }
else { Write-Host '  calls      : none - PLANNED is verified by reading CUR_OPTLSTAT_ID, not by calling anything' -ForegroundColor DarkGray }
if ($TargetStatus -eq 'OPEN') {
    Write-Host "  operation  : $($settings.ReturnToOpenOperationName)  plan id $($settings.SystemPlanId)  (verified live 2026-09-03; the DB poll is the proof, never the HTTP code)" -ForegroundColor DarkGray
}
if ($plan -contains 'setLoadToPlanned' -and $settings.Protocol -ne 'json') {
    if ("$($settings.SetLoadToPlannedOperationName)".Trim() -eq '') { Write-Host "  operation  : setLoadToPlanned - NOT CONFIGURED on this SOAP status API (config.statusApi.operations.setLoadToPlanned.operationName); the walk will be refused by name" -ForegroundColor Yellow }
    else { Write-Host "  operation  : $($settings.SetLoadToPlannedOperationName)  plan id $($settings.SystemPlanId)  (config.statusApi.operations.setLoadToPlanned; the DB poll is the proof)" -ForegroundColor DarkGray }
}
if ($TargetStatus -eq 'TENDER_ACCEPTED' -and -not $CarrierCode -and -not ($readers -and $readers.CarrierReader)) {
    Write-Host '  NOTE: processTenderAccept reads the carrier from the load. With no carrier reader configured,' -ForegroundColor Yellow
    Write-Host '        pass -CarrierCode explicitly or this will fail rather than guess one.' -ForegroundColor Yellow
}

if ($WhatIfEnvelope) {
    $loadId = $SystemLoadId
    if (-not $loadId) { $loadId = '{SYSTEM_LOAD_ID}' }
    $planId = $SystemPlanId
    if (-not $planId) { $planId = [string]$settings.SystemPlanId }
    foreach ($op in $plan) {
        Write-Host ''
        Write-Host "--- $op ---" -ForegroundColor Cyan
        # The carrier is read from the load at call time and has no default,
        # so a preview with nothing to read shows a placeholder rather than
        # inventing a value that might then get sent for real.
        $carrier = $CarrierCode
        if (-not $carrier) { $carrier = '{CARRIER_FROM_LOAD}' }
        # Same names the real send uses, so the preview IS what would go out.
        if ($settings.Protocol -eq 'json') {
            Write-Host (New-StatusApiJsonBody -Operation $op -SystemLoadId $loadId -Settings $settings `
                            -SystemPlanId $planId -CarrierCode $carrier)
        } else {
            Write-Host (New-StatusApiEnvelope -Operation $op -SystemLoadId $loadId -SystemPlanId $planId `
                            -CarrierCode $carrier -TenderAcceptedBy $settings.TenderAcceptedBy `
                            -ReturnToOpenElement $settings.ReturnToOpenElement `
                            -ReturnToOpenOperationName $settings.ReturnToOpenOperationName `
                            -SetLoadToPlannedElement $settings.SetLoadToPlannedElement `
                            -SetLoadToPlannedOperationName $settings.SetLoadToPlannedOperationName `
                            -SetLoadToPlannedEnvelope $settings.SetLoadToPlannedEnvelope)
        }
    }
    Write-Host ''
    Write-Host 'Nothing sent (-WhatIfEnvelope).' -ForegroundColor Yellow
    Write-Host ''
    return
}

$loadIdReader = $null; $statusReader = $null; $carrierReader = $null
if ($readers) {
    $loadIdReader  = $readers.LoadIdReader
    $statusReader  = $readers.StatusReader
    $carrierReader = $readers.CarrierReader
}
try {
    $res = Set-ShipmentStatus -ShipmentNumber $ShipmentNumber -TargetStatus $TargetStatus `
                -Settings $settings -SystemLoadId $SystemLoadId -SystemPlanId $SystemPlanId `
                -CarrierCode $CarrierCode -Token $Token -Config $cfg -FromStatus $FromStatus `
                -LoadIdReader $loadIdReader -StatusReader $statusReader -CarrierReader $carrierReader
} finally {
    # The readers' DbQuery server (one JVM for the whole call) goes with us.
    if ($readers) { Close-LoadDbReaders -Readers $readers }
}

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
