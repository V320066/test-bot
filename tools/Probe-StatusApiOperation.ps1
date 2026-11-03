<#
    Probe-StatusApiOperation.ps1 - which operation NAME does TS1 accept for
    "return load to open"?

    TS1 rejected the brief's spelling on 2026-09-03:

        com.i2.cis.api.operation.OperationException:
        Operation name ProcessLoadReturnToOpen is not defined.

    The service checks the OperationName BEFORE it looks at the load, so a
    candidate name can be tested with a load id that does not exist:

        wrong name  -> "Operation name X is not defined"        (NOT DEFINED)
        right name  -> some other fault about load 0 / the plan (DEFINED)

    Either way no real load is touched. (2026-09-07: the WSDL CAN be fetched
    after all - GET <baseUrl>?wsdl with the API token's Basic header returns
    7.4 MB in well under a minute - and it is the authority on request
    shapes; that is how AutoAcceptControlEnumVal was found. This probe stays
    useful for checking an OperationName the service actually accepts.)

    Everything goes through the same envelope builder and transport the
    harness uses (New-StatusApiEnvelope / Invoke-StatusApiRequest), so a
    name that passes here is exactly what the harness will send. Put the
    winner into config.json statusApi.operations.<-For> (returnToOpen, or
    setLoadToPlanned - the OPEN -> PLANNED step the SOAP side needs for a
    WRS / WMS push or a re-planned setup case, 2026-11-02; blank in config
    until a name has passed HERE, never guessed).

    Examples
      .\tools\Probe-StatusApiOperation.ps1
      .\tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned
      .\tools\Probe-StatusApiOperation.ps1 -Candidates processLoadReturnToOpen,returnLoadToOpen
      .\tools\Probe-StatusApiOperation.ps1 -Candidates processLoadReturnToOpen -Element processLoadReturnToOpen
    (under powershell -File a list is ONE string: use -Command "& .\tools\Probe-StatusApiOperation.ps1 -Candidates a,b")
#>
[CmdletBinding()]
param(
    [string]   $ConfigPath = '',
    # Which config.statusApi.operations entry the name is for. Picks the
    # default candidate list and the closing hint; -Candidates overrides
    # the list either way.
    [ValidateSet('returnToOpen', 'setLoadToPlanned')]
    [string]   $For = 'returnToOpen',
    # OperationName values to try, in order. The first is the control: it is
    # the one already known to be rejected, so the probe proves it can tell
    # the two answers apart before trusting the rest. Blank = the list for -For.
    [string[]] $Candidates = @(),
    # Body element name. Blank = same as the candidate OperationName; the
    # brief had them identical for the other two operations.
    [string]   $Element = '',
    # A load id that does not exist, so a DEFINED name fails on the load.
    [string]   $DummyLoadId = '0',
    [string]   $Token = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so paths default HERE rather than in the param block.
$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $ConfigPath) { $ConfigPath = Join-Path $repoRoot 'config.json' }
. (Join-Path $repoRoot 'lib/Harness.Common.ps1')
. (Join-Path $repoRoot 'lib/StatusApi.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$settings = Get-StatusApiSettings -Config $cfg
if ($settings.Environment -notmatch '(?i)ts|test|qa|uat') {
    throw "config.statusApi.environment is '$($settings.Environment)' - this probe only runs against a test environment"
}
if ($settings.Protocol -eq 'json') {
    throw "the status API this config resolves to is the JSON (APIM) one - the OperationName probe is for the SOAP (TS1) service; run it on the unresolved config"
}
$tok = Get-StatusApiToken -Settings $settings -Token $Token

# The default candidates per entry. The first of each list is the CONTROL -
# a name known to be rejected - so the probe shows it can tell the two
# answers apart before anything else is believed.
$defaultCandidates = @{
    'returnToOpen' = @(
        'ProcessLoadReturnToOpen',
        'processLoadReturnToOpen',
        'processReturnToOpen',
        'processReturnLoadToOpen',
        'returnLoadToOpen',
        'processLoadReturn',
        'processLoadOpen',
        'processOpenLoad',
        'processUntender',
        'processTenderCancel',
        'processTenderWithdraw',
        'processLoadUnplan'
    )
    # The APIM JSON body calls the step SetLoadToPlanned (updateTypeCode) with
    # a setLoadToPlanned element; the SOAP names follow the process* /
    # processLoad* pattern of the three known operations.
    'setLoadToPlanned' = @(
        'ProcessLoadReturnToOpen',
        'setLoadToPlanned',
        'processSetLoadToPlanned',
        'processLoadSetToPlanned',
        'processLoadToPlanned',
        'processLoadPlanned',
        'processPlanLoad',
        'processLoadPlan',
        'setLoadPlanned',
        'processSetLoadPlanned',
        'planLoad',
        'processLoadStatusChange',
        'processSetLoadStatus'
    )
}
if (@($Candidates).Count -eq 0) { $Candidates = @($defaultCandidates[$For]) }

Write-Host ''
Write-Host "Probe-StatusApiOperation  $($settings.Environment)  $($settings.BaseUrl)  (for statusApi.operations.$For)" -ForegroundColor White
Write-Host "  dummy SystemLoadID $DummyLoadId, SystemPlanID $($settings.SystemPlanId) - no real load is referenced" -ForegroundColor DarkGray
Write-Host ''

$defined = @()
foreach ($name in $Candidates) {
    $el = $Element
    if (-not $el) { $el = $name }
    $body = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId $DummyLoadId `
                -SystemPlanId $settings.SystemPlanId -ReturnToOpenElement $el -ReturnToOpenOperationName $name
    $resp = Invoke-StatusApiRequest -Url $settings.BaseUrl -Body $body -Token $tok -TimeoutSec $settings.TimeoutSeconds
    $fault = Get-SoapFaultText -Body $resp.Body
    $reason = ''
    if ($fault -match '(?s)<(\w+:)?Text[^>]*>(.*?)</(\w+:)?Text>') { $reason = $Matches[2].Trim() }
    elseif ($fault -match '(?s)<(\w+:)?faultstring>(.*?)</(\w+:)?faultstring>') { $reason = $Matches[2].Trim() }
    elseif ($resp.Transport) { $reason = $resp.Transport }
    else { $reason = "HTTP $($resp.StatusCode), no fault" }

    $verdict = 'DEFINED?'
    $colour = 'Green'
    if ($reason -match '(?i)operation name .* is not defined') { $verdict = 'NOT DEFINED'; $colour = 'DarkGray' }
    elseif ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and -not $fault) { $verdict = 'ACCEPTED (2xx, no fault) - unexpected for load 0, look closely'; $colour = 'Yellow' }
    elseif ($resp.StatusCode -eq 0) { $verdict = 'TRANSPORT ERROR'; $colour = 'Red' }
    Write-Host ("  {0,-28} element {1,-28} HTTP {2,3}  {3}" -f $name, $el, $resp.StatusCode, $verdict) -ForegroundColor $colour
    Write-Host ("      {0}" -f $reason) -ForegroundColor DarkGray     # verbatim, never shortened
    if ($verdict -like 'ACCEPTED*' -and $resp.Body) {
        # A 2xx for a load that does not exist: show exactly what came back,
        # because it is the proof that this service's HTTP status means nothing.
        Write-Host ("      body: {0}" -f $resp.Body) -ForegroundColor DarkGray
    }
    if ($verdict -like 'DEFINED*' -or $verdict -like 'ACCEPTED*') { $defined += $name }
}

Write-Host ''
if ($defined.Count -eq 0) {
    Write-Host 'No candidate was accepted as an operation name. Ask whoever owns the TMS CIS API documentation' -ForegroundColor Yellow
    Write-Host "(or the Postman collection the original processTenderAccept call came from) for the $For" -ForegroundColor Yellow
    Write-Host 'operation, then re-run with -Candidates <name>. (Every row TRANSPORT ERROR = the service did not answer; try later.)' -ForegroundColor Yellow
} else {
    Write-Host "Defined on TS1: $($defined -join ', ')" -ForegroundColor Green
    Write-Host "Put the right one into config.json statusApi.operations.$For (element + operationName)," -ForegroundColor White
    if ($For -eq 'setLoadToPlanned') {
        Write-Host 'then drive one real load at OPEN to PLANNED with  .\Set-ShipmentStatus.ps1 -ShipmentNumber <id> -TargetStatus PLANNED -FromStatus OPEN' -ForegroundColor White
        Write-Host '(-WhatIfEnvelope first) to confirm the body shape - operations.setLoadToPlanned.envelope replaces the built-in LoadPlan body if the service wants another.' -ForegroundColor White
    } else {
        Write-Host 'then drive one real load to OPEN with Set-ShipmentStatus.ps1 to confirm the body shape (LoadPlan / SystemPlanID).' -ForegroundColor White
    }
}
Write-Host ''
