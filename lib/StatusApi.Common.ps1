# StatusApi.Common.ps1 - drive a shipment to an operational status.
#
# After an ADD creates a shipment it sits in PLANNED. A scenario's
# required_status says where it must be before its MODIFY is sent. This file
# is the whole client: the transition map, the three SOAP operations, fault
# handling, retry policy, DB verification and the Set-ShipmentStatus
# orchestrator. It is dot-sourced by the runner and by the UI, so neither
# re-implements any of it.
#
# ------------------------------------------------------------------ WARNINGS
#
# 1. The SystemLoadID lookup is NOT proven. The join path from the harness's
#    8-digit shipment number to LD_LEG_ID runs through SHPM_T / LD_LEG_T /
#    LD_LEG_DETL_T - and those tables DO NOT EXIST for the PCS_RO account
#    (checked against the live database 2026-08-06, see CONTEXT.md). So
#    Get-SystemLoadId cannot work through the current grant. It is written to
#    fail LOUDLY and to say why, and -SystemLoadId overrides it for a
#    shipment whose load id is known by hand. sql/explore-loadid.sql holds the
#    read-only queries that would settle the join path; run them in SQL
#    Developer under an account that can see the TMS tables.
#
# 2. PLANNED -> OPEN (ProcessLoadReturnToOpen) is UNVERIFIED. The only
#    observed run returned HTTP 500 with a soapenv:Fault
#    (Server.userException), with SystemPlanID set equal to SystemLoadID.
#    Whether SystemPlanID is a separate identifier is an open question.
#    processTenderAccept is confirmed working (200 OK against TS1).
#
# 3. Nothing here EVER logs the Authorization header, and no error text is
#    ever shortened - a SOAP fault body is the entire diagnostic.

# No Set-StrictMode here: like the other libs, scope policy belongs to the
# script that dot-sources this one.

# ------------------------------------------------------------------ transitions
# A shipment sits in PLANNED immediately after creation. TENDER_ACCEPTED is
# NEVER reachable in one call - there is no direct PLANNED -> TENDER_ACCEPTED
# path. PLANNED itself means "make no calls at all".
$script:StatusTransitionMap = @{
    'PLANNED'         = @()
    'OPEN'            = @('ProcessLoadReturnToOpen')
    'TENDERED'        = @('processTender')
    'TENDER_ACCEPTED' = @('processTender', 'processTenderAccept')
}

function Get-StatusTransitionPlan {
    # The ordered operations that take a freshly-created (PLANNED) shipment to
    # $TargetStatus. An empty list is a legitimate answer, not a failure.
    param([Parameter(Mandatory = $true)][string]$TargetStatus)
    $t = ([string]$TargetStatus).Trim().ToUpper()
    if (-not $script:StatusTransitionMap.ContainsKey($t)) {
        throw "unknown target status '$TargetStatus' - expected one of $((@($script:StatusTransitionMap.Keys) | Sort-Object) -join ', ')"
    }
    return @($script:StatusTransitionMap[$t])
}

# ------------------------------------------------------------------ config
function Get-StatusApiSettings {
    <#
        Reads and validates config.statusApi. The base URL is environment
        specific and belongs in config, never in a script body.
    #>
    param($Config)
    if (-not $Config) { throw 'Get-StatusApiSettings needs the harness config' }
    $p = $Config.PSObject.Properties['statusApi']
    if (-not $p -or -not $p.Value) { throw "config.json has no 'statusApi' section - the status API cannot run without a base URL" }
    $s = $p.Value

    function Get-Prop { param($Obj, [string]$Name, $Default)
        $pp = $Obj.PSObject.Properties[$Name]
        if ($pp -and $null -ne $pp.Value -and "$($pp.Value)" -ne '') { return $pp.Value }
        return $Default
    }
    $baseUrl = [string](Get-Prop $s 'baseUrl' '')
    if (-not $baseUrl) { throw 'config.statusApi.baseUrl is empty - set it to the environment endpoint' }
    if ($baseUrl -notmatch '^https://') {
        throw "config.statusApi.baseUrl must be https - got '$baseUrl'. A Basic auth token would otherwise cross the wire in clear text."
    }

    $retry  = Get-Prop $s 'retry'  $null
    $verify = Get-Prop $s 'verify' $null
    $defs   = Get-Prop $s 'defaults' $null
    return [pscustomobject]@{
        BaseUrl             = $baseUrl
        Environment         = [string](Get-Prop $s 'environment' 'UNKNOWN')
        CredentialTarget    = [string](Get-Prop $s 'credentialTarget' 'TMS_STATUS_API')
        TimeoutSeconds      = [int](Get-Prop $s 'timeoutSeconds' 60)
        MaxAttempts         = [int]$(if ($retry)  { Get-Prop $retry  'maxAttempts' 3 }         else { 3 })
        InitialDelaySeconds = [int]$(if ($retry)  { Get-Prop $retry  'initialDelaySeconds' 2 } else { 2 })
        BackoffMultiplier   = [double]$(if ($retry) { Get-Prop $retry 'backoffMultiplier' 2 }  else { 2 })
        VerifyTimeoutSeconds= [int]$(if ($verify) { Get-Prop $verify 'timeoutSeconds' 120 }   else { 120 })
        PollIntervalSeconds = [int]$(if ($verify) { Get-Prop $verify 'pollIntervalSeconds' 5 } else { 5 })
        CarrierCode         = [string]$(if ($defs) { Get-Prop $defs 'carrierCode' 'WENL' }     else { 'WENL' })
        TenderAcceptedBy    = [string]$(if ($defs) { Get-Prop $defs 'tenderAcceptedBy' 'Test' } else { 'Test' })
        StatusIdMap         = (Get-Prop $s 'statusIdMap' $null)
    }
}

function Get-StatusApiToken {
    <#
        The Basic auth token, resolved exactly the way CONTEXT.md records the
        DB password being handled:
          1. TMS_STATUS_API_TOKEN environment variable
          2. Windows Credential Manager, generic credential named by
             statusApi.credentialTarget
          3. Interactive prompt, held in memory for this process only
        Never written to disk, never logged, never committed. The value is the
        base64 blob that follows "Basic ", not a username:password pair.
    #>
    param($Settings, [string]$Token = '')
    if ($Token) { return $Token }
    $envTok = [Environment]::GetEnvironmentVariable('TMS_STATUS_API_TOKEN')
    if ($envTok) { return $envTok }
    $target = 'TMS_STATUS_API'
    if ($Settings -and $Settings.CredentialTarget) { $target = [string]$Settings.CredentialTarget }
    $cred = Get-CredManPassword -Target $target
    if ($cred) { return $cred }
    if ($null -eq $script:StatusApiToken) {
        $sec = Read-Host "Basic auth token for the status API (credential '$target')" -AsSecureString
        $b   = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($b)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
        if ($null -eq $plain) { $plain = '' }
        $script:StatusApiToken = $plain
    }
    return $script:StatusApiToken
}

function Test-StatusApiTokenAvailable {
    # Is a token resolvable WITHOUT prompting? The UI asks this at startup so
    # it can decide whether to show a credential prompt.
    param($Settings)
    if ([Environment]::GetEnvironmentVariable('TMS_STATUS_API_TOKEN')) { return $true }
    if ($script:StatusApiToken) { return $true }
    $target = 'TMS_STATUS_API'
    if ($Settings -and $Settings.CredentialTarget) { $target = [string]$Settings.CredentialTarget }
    return [bool](Get-CredManPassword -Target $target)
}

# ------------------------------------------------------------------ envelopes
# Reproduced byte for byte from the service contract, substituting only the
# marked values. Note the SOAP 1.2 envelope namespace travelling with
# Content-Type application/xml rather than application/soap+xml: that
# combination is what the server accepts. Do NOT "correct" it.
#
# ProcessLoadReturnToOpen has a leading capital P on both the element and the
# OperationName, unlike the other two. Keep it exactly as written.

function New-StatusApiEnvelope {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen')]
        [string] $Operation,
        [Parameter(Mandatory = $true)][string] $SystemLoadId,
        [string] $SystemPlanId = '',
        [string] $CarrierCode = 'WENL',
        [string] $TenderAcceptedBy = 'Test'
    )
    $nl = "`r`n"
    switch ($Operation) {
        'processTender' {
            return (@(
                '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                '  <soap:Header />',
                '  <soap:Body>',
                '    <ns0:processTender xmlns:ns0="http://www.i2.com/cis">',
                '      <ns0:ApiHeader>',
                '        <ns0:OperationName>processTender</ns0:OperationName>',
                '      </ns0:ApiHeader>',
                '      <ns0:LoadTenderData>',
                ('        <ns0:SystemLoadID>{0}</ns0:SystemLoadID>' -f $SystemLoadId),
                '      </ns0:LoadTenderData>',
                '    </ns0:processTender>',
                '  </soap:Body>',
                '</soap:Envelope>') -join $nl)
        }
        'processTenderAccept' {
            return (@(
                '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                '  <soap:Header />',
                '  <soap:Body>',
                '    <ns0:processTenderAccept xmlns:ns0="http://www.i2.com/cis">',
                '      <ns0:ApiHeader>',
                '        <ns0:OperationName>processTenderAccept</ns0:OperationName>',
                '      </ns0:ApiHeader>',
                '      <ns0:LoadTenderData>',
                ('        <ns0:SystemLoadID>{0}</ns0:SystemLoadID>' -f $SystemLoadId),
                ('        <ns0:CarrierCode>{0}</ns0:CarrierCode>' -f $CarrierCode),
                ('        <ns0:TenderAcceptedBy>{0}</ns0:TenderAcceptedBy>' -f $TenderAcceptedBy),
                '      </ns0:LoadTenderData>',
                '    </ns0:processTenderAccept>',
                '  </soap:Body>',
                '</soap:Envelope>') -join $nl)
        }
        'ProcessLoadReturnToOpen' {
            # SystemPlanID defaults to SystemLoadID because that is what the
            # one observed run used - and that run returned a fault, so this
            # default is a REPRODUCTION of the unverified case, not a
            # recommendation. See sql/explore-loadid.sql question 2.
            $plan = $SystemPlanId
            if (-not $plan) { $plan = $SystemLoadId }
            return (@(
                '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                '  <soap:Header />',
                '  <soap:Body>',
                '    <ns0:ProcessLoadReturnToOpen xmlns:ns0="http://www.i2.com/cis">',
                '      <ns0:ApiHeader>',
                '        <ns0:OperationName>ProcessLoadReturnToOpen</ns0:OperationName>',
                '      </ns0:ApiHeader>',
                '      <ns0:LoadPlan>',
                ('        <ns0:SystemLoadID>{0}</ns0:SystemLoadID>' -f $SystemLoadId),
                ('        <ns0:SystemPlanID>{0}</ns0:SystemPlanID>' -f $plan),
                '      </ns0:LoadPlan>',
                '    </ns0:ProcessLoadReturnToOpen>',
                '  </soap:Body>',
                '</soap:Envelope>') -join $nl)
        }
    }
}

# ------------------------------------------------------------------ faults
function Get-SoapFaultText {
    <#
        Returns the fault text when $Body carries a SOAP fault, else ''.
        A 200 is NOT proof of success: SOAP services return faults with a 200
        status, so every response is checked regardless of HTTP code. Matching
        is a namespace-agnostic regex against raw text rather than an XML
        parse - a truncated or non-XML error body must still be recognised
        rather than throwing a parser error on top of the real problem.
    #>
    param([AllowEmptyString()][string]$Body)
    if ([string]::IsNullOrEmpty($Body)) { return '' }
    if ($Body -notmatch '(?i)<(\w+:)?Fault[\s>]') { return '' }
    return $Body
}

function Test-SoapUserException {
    # A userException means the request was UNDERSTOOD and rejected. Retrying
    # it just wastes time and muddies the log, so it is never transient.
    param([AllowEmptyString()][string]$Body)
    if ([string]::IsNullOrEmpty($Body)) { return $false }
    return [bool]($Body -match '(?i)userException')
}

# ------------------------------------------------------------------ transport
function Invoke-StatusApiRequest {
    <#
        ONE HTTP POST. No retry here - Invoke-StatusApiOperation owns that.

        PS 5.1 specifics that all matter:
          - TLS 1.2 is forced before the first call; 5.1's defaults fail the
            handshake against this endpoint.
          - The body goes as UTF-8 BYTES, not a PowerShell string, so the
            encoding on the wire is deterministic.
          - Content-Type is passed as -ContentType, not in the headers
            hashtable; 5.1 rejects it there.
          - SOAPAction must be present and an EMPTY string.
          - Invoke-WebRequest throws on non-2xx and discards the response
            body, but SOAP faults arrive as HTTP 500 WITH the diagnostic in
            the body. Every call reads
            $_.Exception.Response.GetResponseStream() so the fault text
            survives; without this you get "500 Internal Server Error" and
            nothing else, which is useless.

        -HttpInvoker injects a fake transport for the tests, so the whole
        client is exercisable with no network.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Url,
        [Parameter(Mandatory = $true)][string] $Body,
        [Parameter(Mandatory = $true)][string] $Token,
        [int] $TimeoutSec = 60,
        [scriptblock] $HttpInvoker
    )
    if ($HttpInvoker) {
        # The fake never sees the token: tests must not depend on it, and a
        # captured transcript must never contain it.
        return (& $HttpInvoker $Url $Body $TimeoutSec)
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $headers = @{
        'Authorization' = "Basic $Token"
        'SOAPAction'    = '""'          # present, but empty
    }
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method Post -Body $bytes `
                    -ContentType 'application/xml' -Headers $headers `
                    -TimeoutSec $TimeoutSec -UseBasicParsing
        return [pscustomobject]@{
            StatusCode = [int]$resp.StatusCode
            Body       = [string]$resp.Content
            Transport  = ''
        }
    } catch {
        # Recover the response body the exception threw away.
        $code = 0
        $body = ''
        $transport = "$($_.Exception.Message)"
        $resp = $null
        try { $resp = $_.Exception.Response } catch { $resp = $null }
        if ($resp) {
            try { $code = [int]$resp.StatusCode } catch { $code = 0 }
            try {
                $stream = $resp.GetResponseStream()
                if ($stream) {
                    $sr = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                    try { $body = $sr.ReadToEnd() } finally { $sr.Dispose() }
                }
            } catch {
                # Leave $body empty; $transport still carries the reason.
            }
        }
        return [pscustomobject]@{
            StatusCode = $code
            Body       = $body
            Transport  = $transport
        }
    }
}

function Invoke-StatusApiOperation {
    <#
        One operation, with retry. Returns a result object; it does not throw
        on a service failure - the caller decides what a failure means for the
        scenario.

        Retry policy: ONLY genuine transients - a connection failure, a
        timeout, or a 5xx that is NOT a SOAP userException. A userException is
        never retried.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Operation,
        [Parameter(Mandatory = $true)][string] $SystemLoadId,
        [Parameter(Mandatory = $true)] $Settings,
        [string] $Token = '',
        [string] $ShipmentNumber = '',
        [string] $SystemPlanId = '',
        [string] $CarrierCode = '',
        [string] $TenderAcceptedBy = '',
        [scriptblock] $HttpInvoker,
        [scriptblock] $Logger,
        $Config
    )
    $carrier = $CarrierCode;      if (-not $carrier) { $carrier = $Settings.CarrierCode }
    $by      = $TenderAcceptedBy; if (-not $by)      { $by      = $Settings.TenderAcceptedBy }
    $body = New-StatusApiEnvelope -Operation $Operation -SystemLoadId $SystemLoadId `
                -SystemPlanId $SystemPlanId -CarrierCode $carrier -TenderAcceptedBy $by

    # Resolve the token once, and only when a real call is about to happen.
    $tok = $Token
    if (-not $HttpInvoker -and -not $tok) { $tok = Get-StatusApiToken -Settings $Settings }
    if (-not $tok) { $tok = 'MOCK' }

    $attempt = 0
    $delay = [double]$Settings.InitialDelaySeconds
    $last = $null
    while ($true) {
        $attempt++
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $resp = Invoke-StatusApiRequest -Url $Settings.BaseUrl -Body $body -Token $tok `
                    -TimeoutSec $Settings.TimeoutSeconds -HttpInvoker $HttpInvoker
        $sw.Stop()

        $fault = Get-SoapFaultText -Body $resp.Body
        $isUserEx = Test-SoapUserException -Body $resp.Body
        # A 200 with a fault in it is still a failure.
        $ok = ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and -not $fault)

        $errText = ''
        if (-not $ok) {
            if ($fault) { $errText = $fault }          # verbatim, never trimmed
            elseif ($resp.Transport) { $errText = $resp.Transport }
            else { $errText = "HTTP $($resp.StatusCode) with no fault body" }
        }

        $last = [pscustomobject]@{
            Operation     = $Operation
            ShipmentNumber= $ShipmentNumber
            SystemLoadId  = $SystemLoadId
            Attempt       = $attempt
            StatusCode    = $resp.StatusCode
            Ok            = $ok
            IsUserException = $isUserEx
            ElapsedMs     = [int]$sw.ElapsedMilliseconds
            Error         = $errText
            Body          = $resp.Body
        }

        # Log every attempt. The Authorization header is never included here
        # or anywhere else, and the fault body is never summarised.
        if ($Logger) { & $Logger $last }
        elseif ($Config) {
            $line = "statusapi op=$Operation ship=$ShipmentNumber loadId=$SystemLoadId attempt=$attempt http=$($resp.StatusCode) ok=$ok elapsedMs=$($sw.ElapsedMilliseconds)"
            if ($errText) { $line += " error=$errText" }
            Write-HarnessLog -Config $Config -Message $line
        }

        if ($ok) { return $last }

        # Transient? Connection failures and timeouts have no status code; a
        # 5xx is transient ONLY when it is not a userException.
        $transient = $false
        if ($resp.StatusCode -eq 0) { $transient = $true }
        elseif ($resp.StatusCode -ge 500 -and -not $isUserEx) { $transient = $true }

        if (-not $transient -or $attempt -ge $Settings.MaxAttempts) { return $last }
        Start-Sleep -Seconds ([int][Math]::Max(1, $delay))
        $delay = $delay * $Settings.BackoffMultiplier
    }
}

# One wrapper per operation, as the brief asks, so a caller can drive a single
# transition without going through the orchestrator.
function Invoke-ProcessTender {
    param([string]$SystemLoadId, $Settings, [string]$ShipmentNumber = '', [string]$Token = '',
          [scriptblock]$HttpInvoker, [scriptblock]$Logger, $Config)
    return (Invoke-StatusApiOperation -Operation 'processTender' -SystemLoadId $SystemLoadId `
                -Settings $Settings -ShipmentNumber $ShipmentNumber -Token $Token `
                -HttpInvoker $HttpInvoker -Logger $Logger -Config $Config)
}

function Invoke-ProcessTenderAccept {
    param([string]$SystemLoadId, $Settings, [string]$ShipmentNumber = '', [string]$CarrierCode = '',
          [string]$TenderAcceptedBy = '', [string]$Token = '',
          [scriptblock]$HttpInvoker, [scriptblock]$Logger, $Config)
    return (Invoke-StatusApiOperation -Operation 'processTenderAccept' -SystemLoadId $SystemLoadId `
                -Settings $Settings -ShipmentNumber $ShipmentNumber -CarrierCode $CarrierCode `
                -TenderAcceptedBy $TenderAcceptedBy -Token $Token `
                -HttpInvoker $HttpInvoker -Logger $Logger -Config $Config)
}

function Invoke-ProcessLoadReturnToOpen {
    param([string]$SystemLoadId, $Settings, [string]$ShipmentNumber = '', [string]$SystemPlanId = '',
          [string]$Token = '', [scriptblock]$HttpInvoker, [scriptblock]$Logger, $Config)
    return (Invoke-StatusApiOperation -Operation 'ProcessLoadReturnToOpen' -SystemLoadId $SystemLoadId `
                -Settings $Settings -ShipmentNumber $ShipmentNumber -SystemPlanId $SystemPlanId `
                -Token $Token -HttpInvoker $HttpInvoker -Logger $Logger -Config $Config)
}

# ------------------------------------------------------------------ load id
function Get-SystemLoadId {
    <#
        The APIs key on SystemLoadID, not on the 8-digit shipment number the
        harness generates, so every transition needs a DB lookup first.

        THIS CANNOT WORK THROUGH THE CURRENT GRANT. The join path runs through
        SHPM_T / LD_LEG_T / LD_LEG_DETL_T, and none of those are visible to
        PCS_RO (verified against the live database 2026-08-06 - see
        CONTEXT.md). Rather than guess a query that would fail with ORA-00942
        mid-run, this fails immediately and says so.

        -LoadIdReader injects the lookup once someone has an account that can
        see the TMS tables: a scriptblock taking the shipment number and
        returning the load id, '' for not found, or throwing.

        A missing load id means THE ADD DID NOT PROCESS. That is reported as
        such, never as an API failure.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $ShipmentNumber,
        [scriptblock] $LoadIdReader,
        $Config
    )
    if (-not $LoadIdReader) {
        throw ("cannot resolve SystemLoadID for shipment ${ShipmentNumber}: the join path needs LD_LEG_T / " +
               "LD_LEG_DETL_T, which the PCS_RO account cannot see (verified 2026-08-06, see CONTEXT.md). " +
               "Run sql/explore-loadid.sql under an account with TMS visibility to settle the join, then pass " +
               "-LoadIdReader, or supply -SystemLoadId for this shipment.")
    }
    $ids = @(& $LoadIdReader $ShipmentNumber | Where-Object { "$_" -ne '' })
    if ($ids.Count -eq 0) {
        throw ("no load id found for shipment ${ShipmentNumber} - the ADD did not process. " +
               "This is an ADD failure, not a status API failure.")
    }
    if ($ids.Count -gt 1) {
        throw ("shipment ${ShipmentNumber} resolved to $($ids.Count) load ids ($($ids -join ', ')) - " +
               "ambiguous, refusing to guess which load to drive.")
    }
    return [string]$ids[0]
}

# ------------------------------------------------------------------ verify
function Wait-ShipmentStatus {
    <#
        Verify by POLLING THE DATABASE, never by trusting the HTTP response
        and never with a bare Start-Sleep. -StatusReader is a scriptblock
        taking the shipment number and returning its current operational
        status name (or '' when it cannot tell yet).

        Returns an object with Reached / Ok / Elapsed. With no reader
        available the result is Ok=$false and Reached='UNVERIFIED' - honestly
        unverified rather than falsely passed.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $ShipmentNumber,
        [Parameter(Mandatory = $true)][string] $TargetStatus,
        [Parameter(Mandatory = $true)] $Settings,
        [scriptblock] $StatusReader,
        [scriptblock] $Sleeper
    )
    $target = $TargetStatus.Trim().ToUpper()
    if (-not $StatusReader) {
        return [pscustomobject]@{
            Reached = 'UNVERIFIED'; Ok = $false; ElapsedMs = 0; Polls = 0
            Error = ("cannot verify status for shipment ${ShipmentNumber}: reading CUR_OPTLSTAT_ID needs the " +
                     "TMS load tables, which PCS_RO cannot see. The HTTP response alone is not proof of success.")
        }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $deadlineMs = [double]$Settings.VerifyTimeoutSeconds * 1000
    $polls = 0
    $seen = ''
    while ($true) {
        $polls++
        $seen = [string](& $StatusReader $ShipmentNumber)
        if ($seen.Trim().ToUpper() -eq $target) {
            $sw.Stop()
            return [pscustomobject]@{ Reached = $target; Ok = $true; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls; Error = '' }
        }
        if ($sw.Elapsed.TotalMilliseconds -ge $deadlineMs) {
            $sw.Stop()
            return [pscustomobject]@{
                Reached = $seen; Ok = $false; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls
                Error = ("shipment ${ShipmentNumber} did not reach $target within $($Settings.VerifyTimeoutSeconds)s " +
                         "(last seen '$seen' after $polls poll(s))")
            }
        }
        if ($Sleeper) { & $Sleeper $Settings.PollIntervalSeconds }
        else { Start-Sleep -Seconds $Settings.PollIntervalSeconds }
    }
}

function ConvertFrom-StatusId {
    # CUR_OPTLSTAT_ID -> operational status name, via config
    # statusApi.statusIdMap. The mapping is NOT derivable from anything
    # PCS_RO can see (335 has been observed as a load status value, with no
    # lookup table in reach), so an unmapped id is reported as such rather
    # than guessed at.
    param($Settings, $StatusId)
    $id = "$StatusId".Trim()
    if ($id -eq '') { return '' }
    $map = $Settings.StatusIdMap
    if ($map) {
        foreach ($p in $map.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ("$($p.Value)".Trim() -eq $id) { return $p.Name.ToUpper() }
        }
    }
    return "UNMAPPED($id)"
}

# ------------------------------------------------------------------ run gating
function Get-StatusSkipDecision {
    <#
        Should this manifest message be skipped because its scenario-side
        never reached the status it required?

        The rule, kept here rather than inline in the runner so it is
        testable on its own: a MODIFY (or MODIFY2) is skipped when its
        scenario-side is blocked - sending it would hit a shipment in the
        wrong state, and a MODIFY against the wrong state is worse than no
        MODIFY at all, because it looks like a real test result. An ADD is
        never skipped: the ADD is what creates the shipment the status push
        then acts on, so a block cannot logically pre-date it.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $MsgType,
        [Parameter(Mandatory = $true)][string] $SideKey,
        [hashtable] $Blocked
    )
    if (-not $Blocked -or $Blocked.Count -eq 0) { return [pscustomobject]@{ Skip = $false; Reason = '' } }
    if ($MsgType -eq 'ADD') { return [pscustomobject]@{ Skip = $false; Reason = '' } }
    if (-not $Blocked.ContainsKey($SideKey)) { return [pscustomobject]@{ Skip = $false; Reason = '' } }
    return [pscustomobject]@{ Skip = $true; Reason = [string]$Blocked[$SideKey] }
}

# ------------------------------------------------------------------ orchestrator
function Set-ShipmentStatus {
    <#
        Resolve the load id, walk the transition map for $TargetStatus, and
        verify after EACH step. Returns a result object; it does not throw on
        a service failure, because the caller records the scenario as failed
        and skips its MODIFY rather than aborting the whole run.

        PLANNED makes no calls at all - a freshly-added shipment is already
        there.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $ShipmentNumber,
        [Parameter(Mandatory = $true)][string] $TargetStatus,
        [Parameter(Mandatory = $true)] $Settings,
        [string] $SystemLoadId = '',
        [string] $SystemPlanId = '',
        [string] $CarrierCode = '',
        [string] $Token = '',
        [scriptblock] $LoadIdReader,
        [scriptblock] $StatusReader,
        [scriptblock] $HttpInvoker,
        [scriptblock] $Logger,
        [scriptblock] $Sleeper,
        $Config
    )
    $target = $TargetStatus.Trim().ToUpper()
    $result = [pscustomobject]@{
        ShipmentNumber = $ShipmentNumber
        RequiredStatus = $target
        StatusReached  = ''
        SystemLoadId   = $SystemLoadId
        Ok             = $false
        ElapsedMs      = 0
        Calls          = @()
        Error          = ''
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $plan = $null
    try { $plan = @(Get-StatusTransitionPlan -TargetStatus $target) }
    catch { $sw.Stop(); $result.Error = "$($_.Exception.Message)"; $result.ElapsedMs = [int]$sw.ElapsedMilliseconds; return $result }

    # PLANNED: no calls. A shipment is already PLANNED after its ADD, so this
    # is a success with nothing done, not a no-op failure.
    if ($plan.Count -eq 0) {
        $sw.Stop()
        $result.StatusReached = $target
        $result.Ok = $true
        $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
        return $result
    }

    if (-not $result.SystemLoadId) {
        try { $result.SystemLoadId = Get-SystemLoadId -ShipmentNumber $ShipmentNumber -LoadIdReader $LoadIdReader -Config $Config }
        catch {
            $sw.Stop()
            $result.Error = "$($_.Exception.Message)"
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
    }

    # The status each operation is expected to land on, so every step can be
    # verified rather than only the last.
    $stepStatus = @{
        'processTender'           = 'TENDERED'
        'processTenderAccept'     = 'TENDER_ACCEPTED'
        'ProcessLoadReturnToOpen' = 'OPEN'
    }

    $calls = @()
    foreach ($op in $plan) {
        $call = Invoke-StatusApiOperation -Operation $op -SystemLoadId $result.SystemLoadId `
                    -Settings $Settings -ShipmentNumber $ShipmentNumber -SystemPlanId $SystemPlanId `
                    -CarrierCode $CarrierCode -Token $Token -HttpInvoker $HttpInvoker `
                    -Logger $Logger -Config $Config
        $calls += $call
        if (-not $call.Ok) {
            $sw.Stop()
            $result.Calls = $calls
            $result.Error = $call.Error         # verbatim fault body
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }

        # Verify this step in the DB before moving on. An unverifiable step
        # stops the walk: sending the next call against a load whose state we
        # cannot confirm is how shipments end up in the wrong place.
        $want = $stepStatus[$op]
        $v = Wait-ShipmentStatus -ShipmentNumber $ShipmentNumber -TargetStatus $want `
                -Settings $Settings -StatusReader $StatusReader -Sleeper $Sleeper
        $result.StatusReached = $v.Reached
        if (-not $v.Ok) {
            $sw.Stop()
            $result.Calls = $calls
            $result.Error = $v.Error
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
    }

    $sw.Stop()
    $result.Calls = $calls
    $result.StatusReached = $target
    $result.Ok = $true
    $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
    return $result
}
