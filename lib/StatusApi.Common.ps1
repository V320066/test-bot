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
# 1. The SystemLoadID lookup, the status poll and the carrier read all go to
#    the TMS LOAD database (config.loadDatabase - host 64.26.227.46, SID
#    ABIQATM, user SUPPORT), which is a different Oracle instance from the
#    PCS one in config.database. New-LoadDbReaders builds the three reader
#    scriptblocks from that config; with no loadDatabase configured every
#    reader is $null and the functions below fail LOUDLY / report UNVERIFIED
#    rather than guess. -SystemLoadId / -CarrierCode remain the manual
#    override. The readable object and the shipment column are discovered by
#    tools/Probe-LoadDb.ps1 and written into config; until they are,
#    SchemaKnown is false and New-LoadDbReaders says so.
#
# 2. All four settable statuses are VERIFIED LIVE (2026-09-03), each by the
#    CUR_OPTLSTAT_ID poll. The return-to-open operation is
#    processLoadReturnToOpen (lower-case p, from config.statusApi.operations);
#    the brief's ProcessLoadReturnToOpen is "not defined" on TS1, which is
#    what the earlier 500 was. A 2xx from this service proves nothing - the
#    probe got 200/no fault for load id 0 - so the poll stays the only proof.
#
# 3. Nothing here EVER logs the Authorization header, and no error text is
#    ever shortened - a SOAP fault body is the entire diagnostic.
#
# 4. TWO TRANSPORTS since 2026-10-05. The shipped statusApi section is the
#    TS1 TransportationManager2 SOAP service (protocol 'soap', the default).
#    A queue whose loads live in another TMS names that TMS's status API
#    under statusApi.byQueue; the WM queue's is an Azure APIM JSON endpoint
#    (protocol 'json') with one request template per operation in config
#    (statusApi.byQueue.<queue>.json.templates), the subscription key in an
#    Ocp-Apim-Subscription-Key header and NO Basic auth. The transition map,
#    the carrier-from-the-load rule, SystemPlanID and the CUR_OPTLSTAT_ID
#    poll are shared; only the body and the headers differ
#    (New-StatusApiJsonBody / Invoke-StatusApiRequest -Protocol). Whoever
#    knows the run's queue resolves the config first
#    (Resolve-HarnessConfigForQueue); Get-StatusApiSettings then sees a
#    plain section.

# No Set-StrictMode here: like the other libs, scope policy belongs to the
# script that dot-sources this one.

# ------------------------------------------------------------------ transitions
# An SSM shipment sits in PLANNED immediately after creation. TENDER_ACCEPTED
# is NEVER reachable in one call - there is no direct PLANNED ->
# TENDER_ACCEPTED path. PLANNED itself means "make no calls at all".
#
# A shipment of a family whose ADD lands at OPEN (WRS / WMS, probed
# 2026-10-06) starts one rung lower (owner, 2026-10-08: "for modify non ssm
# testing only open is getting tested for regression testing - i want all
# status"): OPEN needs no call, PLANNED takes one setLoadToPlanned, and a
# tender walk is setLoadToPlanned FIRST, then the same tender / accept as an
# SSM load. The map is keyed by where the load STARTS (config.families.
# <name>.addLandsAt), then by the target; the SSM map is the PLANNED entry,
# unchanged.
$script:StatusTransitionMapFrom = @{
    'PLANNED' = @{
        'PLANNED'         = @()
        'OPEN'            = @('ProcessLoadReturnToOpen')
        'TENDERED'        = @('processTender')
        'TENDER_ACCEPTED' = @('processTender', 'processTenderAccept')
    }
    'OPEN' = @{
        'OPEN'            = @()
        'PLANNED'         = @('setLoadToPlanned')
        'TENDERED'        = @('setLoadToPlanned', 'processTender')
        'TENDER_ACCEPTED' = @('setLoadToPlanned', 'processTender', 'processTenderAccept')
    }
}
# The SSM map, by its old name: nothing that reads it moved.
$script:StatusTransitionMap = $script:StatusTransitionMapFrom['PLANNED']

function Get-StatusTransitionPlan {
    # The ordered operations that take a freshly-created shipment - at
    # $FromStatus, PLANNED unless the family's ADD lands elsewhere - to
    # $TargetStatus. An empty list is a legitimate answer, not a failure.
    param([Parameter(Mandatory = $true)][string]$TargetStatus, [string]$FromStatus = 'PLANNED')
    $f = ([string]$FromStatus).Trim().ToUpper()
    if ($f -eq '') { $f = 'PLANNED' }
    if (-not $script:StatusTransitionMapFrom.ContainsKey($f)) {
        throw "no transition map starts at '$FromStatus' - a family's ADD can land at $((@($script:StatusTransitionMapFrom.Keys) | Sort-Object) -join ' or ')"
    }
    $map = $script:StatusTransitionMapFrom[$f]
    $t = ([string]$TargetStatus).Trim().ToUpper()
    if (-not $map.ContainsKey($t)) {
        throw "unknown target status '$TargetStatus' - expected one of $((@($map.Keys) | Sort-Object) -join ', ')"
    }
    return @($map[$t])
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
    $ops    = Get-Prop $s 'operations' $null

    # The transport (warning 4 at the top): 'soap' (default, the TS1
    # TransportationManager2 service) or 'json' (an APIM endpoint with its
    # request templates under `json.templates`). A json section with no
    # templates is refused here, before any call, with the keys it needs.
    $protocol = ([string](Get-Prop $s 'protocol' 'soap')).Trim().ToLower()
    if (@('soap', 'json') -notcontains $protocol) { throw "config.statusApi.protocol '$protocol' is not supported - soap or json" }
    $jsonSec = Get-Prop $s 'json' $null
    $jsonTemplates = $null
    $keyHeader = 'Ocp-Apim-Subscription-Key'
    if ($protocol -eq 'json') {
        if ($jsonSec) {
            $jsonTemplates = Get-Prop $jsonSec 'templates' $null
            $keyHeader = [string](Get-Prop $jsonSec 'subscriptionKeyHeader' $keyHeader)
        }
        if (-not $jsonTemplates) { throw "config.statusApi.protocol is json but json.templates is missing - it needs returnToOpen, tender and tenderAccept request templates" }
        foreach ($need in 'returnToOpen', 'tender', 'tenderAccept') {
            if (-not $jsonTemplates.PSObject.Properties[$need]) { throw "config.statusApi.json.templates has no '$need' template (needed by the transition map)" }
        }
    }
    return [pscustomobject]@{
        Protocol            = $protocol
        JsonTemplates       = $jsonTemplates
        SubscriptionKeyHeader = $keyHeader
        BaseUrl             = $baseUrl
        Environment         = [string](Get-Prop $s 'environment' 'UNKNOWN')
        CredentialTarget    = [string](Get-Prop $s 'credentialTarget' 'TMS_STATUS_API')
        TimeoutSeconds      = [int](Get-Prop $s 'timeoutSeconds' 60)
        MaxAttempts         = [int]$(if ($retry)  { Get-Prop $retry  'maxAttempts' 3 }         else { 3 })
        InitialDelaySeconds = [int]$(if ($retry)  { Get-Prop $retry  'initialDelaySeconds' 2 } else { 2 })
        BackoffMultiplier   = [double]$(if ($retry) { Get-Prop $retry 'backoffMultiplier' 2 }  else { 2 })
        VerifyTimeoutSeconds= [int]$(if ($verify) { Get-Prop $verify 'timeoutSeconds' 120 }   else { 120 })
        PollIntervalSeconds = [int]$(if ($verify) { Get-Prop $verify 'pollIntervalSeconds' 5 } else { 5 })
        # How many test cases Send-Payloads pushes at once (statusApi.
        # parallelPushes, 2026-09-14). 1 = one after the other. Each worker
        # runspace has its own DbQuery server and HTTP calls; the sequential
        # cost was TMS's own latency per case, which parallel cases overlap.
        ParallelPushes      = [int](Get-Prop $s 'parallelPushes' 1)
        # Pause between one case's push and the next on the sequential path
        # (statusApi.pushGapSeconds, 2026-09-14 evening: the owner found
        # back-to-back pushes were causing errors in TMS). 0 = no pause.
        PushGapSeconds      = [int](Get-Prop $s 'pushGapSeconds' 0)
        # How long to watch the status AFTER a case's last MODIFY (observation
        # only - see Wait-StatusChangeAfterModify). 0 disables the watch.
        AfterModifyObserveSeconds = [int]$(if ($verify) { Get-Prop $verify 'afterModifyObserveSeconds' 120 } else { 120 })
        # The return-to-open operation's element and OperationName are
        # configurable because TS1 rejected the brief's 'ProcessLoadReturnToOpen'
        # as "not defined" (2026-09-03). tools/Probe-StatusApiOperation.ps1
        # finds the right one without touching a real load.
        ReturnToOpenElement       = [string]$(if ($ops -and $ops.PSObject.Properties['returnToOpen']) { Get-Prop $ops.returnToOpen 'element' 'ProcessLoadReturnToOpen' } else { 'ProcessLoadReturnToOpen' })
        ReturnToOpenOperationName = [string]$(if ($ops -and $ops.PSObject.Properties['returnToOpen']) { Get-Prop $ops.returnToOpen 'operationName' 'ProcessLoadReturnToOpen' } else { 'ProcessLoadReturnToOpen' })
        # The SOAP planning step (OPEN -> PLANNED), config.statusApi.operations
        # .setLoadToPlanned (owner, 2026-11-02: "modify non ssm for asb queue
        # is not working use the soap calls we use for modify"). The SOAP
        # service HAS no built-in name for it: a blank operationName means
        # the SOAP side cannot plan a load (every OPEN-landing walk is then
        # refused by name before anything is sent, as until today), and the
        # name is put here only once tools/Probe-StatusApiOperation.ps1
        # -For setLoadToPlanned has shown TS1 accepts it - never guessed
        # (2026-09-03: "Operation name ProcessLoadReturnToOpen is not
        # defined"). `envelope` (lines, {{element}} / {{operationName}} /
        # {{loadId}} / {{planId}}) overrides the built-in LoadPlan body.
        SetLoadToPlannedElement       = [string]$(if ($ops -and $ops.PSObject.Properties['setLoadToPlanned'] -and $ops.setLoadToPlanned) { Get-Prop $ops.setLoadToPlanned 'element' '' } else { '' })
        SetLoadToPlannedOperationName = [string]$(if ($ops -and $ops.PSObject.Properties['setLoadToPlanned'] -and $ops.setLoadToPlanned) { Get-Prop $ops.setLoadToPlanned 'operationName' '' } else { '' })
        SetLoadToPlannedEnvelope      = [string]$(if ($ops -and $ops.PSObject.Properties['setLoadToPlanned'] -and $ops.setLoadToPlanned -and $ops.setLoadToPlanned.PSObject.Properties['envelope'] -and $ops.setLoadToPlanned.envelope) { @($ops.setLoadToPlanned.envelope) -join "`r`n" } else { '' })
        # No CarrierCode here on purpose - see Resolve-CarrierCode.
        TenderAcceptedBy    = [string]$(if ($defs) { Get-Prop $defs 'tenderAcceptedBy' 'Test' } else { 'Test' })
        # statusApi.tender.autoAcceptControl - the "Auto-Accept" choice of the
        # TMS tender dialog, sent as processTender.AutoAcceptControlEnumVal.
        # Blank = element omitted = the tariff default (some lanes then accept
        # at once and TENDERED cannot be held - live run 2026-09-07).
        TenderAutoAcceptControl = [string]$(if ($s.PSObject.Properties['tender'] -and $s.tender) { Get-Prop $s.tender 'autoAcceptControl' '' } else { '' })
        # SystemPlanID is the constant 9999 for every load: not derived, not
        # looked up. Named here rather than inlined as a magic number.
        SystemPlanId        = [string](Get-Prop $s 'systemPlanId' '9999')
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
    $target = Get-StatusApiCredentialTarget -Settings $Settings
    $envTok = Get-StatusApiEnvToken -Target $target
    if ($envTok) { return $envTok }
    $cred = Get-CredManPassword -Target $target
    if ($cred) { return $cred }
    # The prompt cache is PER TARGET (2026-10-05): a process that drives the
    # TS1 SOAP service and the WM APIM endpoint must never hand one's secret
    # to the other.
    # Test-Path, not "$null -eq": the runner sets StrictMode, under which
    # reading a never-set variable throws (run-20261005, the first WM run
    # that reached this line because no APIM key was stored).
    if (-not (Test-Path 'variable:script:StatusApiTokens')) { $script:StatusApiTokens = @{} }
    if (-not $script:StatusApiTokens.ContainsKey($target)) {
        $what = 'Basic auth token'
        if ($Settings -and $Settings.PSObject.Properties['Protocol'] -and [string]$Settings.Protocol -eq 'json') { $what = 'subscription key' }
        $sec = Read-Host "$what for the status API (credential '$target')" -AsSecureString
        $b   = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($b)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
        if ($null -eq $plain) { $plain = '' }
        $script:StatusApiTokens[$target] = $plain
    }
    return $script:StatusApiTokens[$target]
}

function Get-StatusApiCredentialTarget {
    # The Credential Manager name of a settings object's secret: TMS_STATUS_API
    # for the shipped SOAP service unless the section (or its byQueue entry)
    # names another - the WM APIM entry names TMS_APIM_KEY.
    param($Settings)
    $target = 'TMS_STATUS_API'
    if ($Settings -and $Settings.PSObject.Properties['CredentialTarget'] -and $Settings.CredentialTarget) { $target = [string]$Settings.CredentialTarget }
    return $target
}

function Get-StatusApiEnvToken {
    <#
        The environment-variable form of a status API secret. The shipped
        target keeps its historical name, TMS_STATUS_API_TOKEN; any other
        target is read as <target>_TOKEN and then as the bare <target> -
        so the WM APIM key is TMS_APIM_KEY, the same variable tools/tms_load.py
        reads. Returns '' when none is set.
    #>
    param([string]$Target)
    if (-not $Target) { $Target = 'TMS_STATUS_API' }
    $names = @("${Target}_TOKEN")
    if ($Target -ne 'TMS_STATUS_API') { $names += $Target }
    foreach ($n in $names) {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($v) { return [string]$v }
    }
    return ''
}

function Test-StatusApiTokenAvailable {
    # Is a token resolvable WITHOUT prompting? The UI asks this at startup so
    # it can decide whether to show a credential prompt.
    param($Settings)
    $target = Get-StatusApiCredentialTarget -Settings $Settings
    if (Get-StatusApiEnvToken -Target $target) { return $true }
    if ((Test-Path 'variable:script:StatusApiTokens') -and $script:StatusApiTokens.ContainsKey($target) -and $script:StatusApiTokens[$target]) { return $true }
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
        [Parameter(Mandatory = $true)][ValidateSet('processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen', 'setLoadToPlanned')]
        [string] $Operation,
        [Parameter(Mandatory = $true)][string] $SystemLoadId,
        [string] $SystemPlanId = '',
        [string] $CarrierCode = '',
        [string] $TenderAcceptedBy = 'Test',
        # The return-to-open names, from config.statusApi.operations.returnToOpen.
        # 'ProcessLoadReturnToOpen' (the brief's spelling) is what TS1 rejected
        # as "Operation name ... is not defined" on 2026-09-03, so the real
        # name has to come from outside this file.
        [string] $ReturnToOpenElement = 'ProcessLoadReturnToOpen',
        [string] $ReturnToOpenOperationName = 'ProcessLoadReturnToOpen',
        # The SOAP planning step (OPEN -> PLANNED, the first rung of a WRS /
        # WMS walk and of a re-planned setup case), from config.statusApi.
        # operations.setLoadToPlanned (2026-11-02, the ASB queue: "use the
        # soap calls we use for modify"). There is NO default name: the
        # SOAP service never told us one, and a guessed OperationName is
        # exactly what TS1 refused on 2026-09-03. Blank = refused here, by
        # name, with the probe to run. -SetLoadToPlannedEnvelope (lines with
        # {{element}} / {{operationName}} / {{loadId}} / {{planId}}) replaces
        # the built-in LoadPlan body once the WSDL / a live call shows the
        # real shape; blank = the LoadPlan body return-to-open uses.
        [string] $SetLoadToPlannedElement = '',
        [string] $SetLoadToPlannedOperationName = '',
        [string] $SetLoadToPlannedEnvelope = '',
        # processTender only. The TMS tender dialog's "Auto-Accept" choice:
        # AUTOACCEPTCTRL_FALSE = "Do not Auto-Accept Tender",
        # AUTOACCEPTCTRL_TRUE = "Auto-Accept Tender",
        # AUTOACCEPTCTRL_USEDEFAULT = "Default as per Tariff Service". Blank
        # omits the element (the service then applies the tariff default,
        # which is what let some lanes go straight to 320 on 2026-09-07).
        # From the WSDL: processTender.AutoAcceptControlEnumVal, which follows
        # LoadTenderData in the sequence; the older AutoAcceptFlag is obsolete.
        [string] $AutoAcceptControl = ''
    )
    $nl = "`r`n"
    $autoAcceptValues = @('AUTOACCEPTCTRL_FALSE', 'AUTOACCEPTCTRL_TRUE', 'AUTOACCEPTCTRL_USEDEFAULT', 'AUTOACCEPTCTRL_NULL')
    if ($AutoAcceptControl -and ($autoAcceptValues -notcontains $AutoAcceptControl)) {
        throw "AutoAcceptControl '$AutoAcceptControl' is not one of $($autoAcceptValues -join ', ') (WSDL AutoAcceptControlEnumValType)"
    }
    # No carrier default, ever. See Resolve-CarrierCode for why: accepting
    # against the wrong carrier is worse than failing to accept at all.
    if ($Operation -eq 'processTenderAccept' -and -not $CarrierCode) {
        throw ('processTenderAccept needs a CarrierCode resolved from the load - there is no default. ' +
               'Resolve-CarrierCode is what should have produced it.')
    }
    # SystemPlanID is the constant 9999. It must be passed in from config
    # rather than defaulting to the load id, which is exactly what the
    # earlier HTTP 500 did.
    if ($Operation -eq 'ProcessLoadReturnToOpen' -and -not $SystemPlanId) {
        throw ('ProcessLoadReturnToOpen needs SystemPlanID (the constant 9999, from ' +
               'config.statusApi.systemPlanId). It deliberately does NOT fall back to the load id - ' +
               'that is what the earlier Server.userException 500 almost certainly was.')
    }
    switch ($Operation) {
        'processTender' {
            $lines = @(
                '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                '  <soap:Header />',
                '  <soap:Body>',
                '    <ns0:processTender xmlns:ns0="http://www.i2.com/cis">',
                '      <ns0:ApiHeader>',
                '        <ns0:OperationName>processTender</ns0:OperationName>',
                '      </ns0:ApiHeader>',
                '      <ns0:LoadTenderData>',
                ('        <ns0:SystemLoadID>{0}</ns0:SystemLoadID>' -f $SystemLoadId),
                '      </ns0:LoadTenderData>')
            # Sequence order per the WSDL: LoadTenderData, then the auto-accept
            # control. Placing it before LoadTenderData would be a schema error.
            if ($AutoAcceptControl) {
                $lines += ('      <ns0:AutoAcceptControlEnumVal>{0}</ns0:AutoAcceptControlEnumVal>' -f $AutoAcceptControl)
            }
            $lines += @(
                '    </ns0:processTender>',
                '  </soap:Body>',
                '</soap:Envelope>')
            return ($lines -join $nl)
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
            $plan = $SystemPlanId
            $el = $ReturnToOpenElement
            if (-not $el) { $el = 'ProcessLoadReturnToOpen' }
            $opName = $ReturnToOpenOperationName
            if (-not $opName) { $opName = $el }
            return (@(
                '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                '  <soap:Header />',
                '  <soap:Body>',
                ('    <ns0:{0} xmlns:ns0="http://www.i2.com/cis">' -f $el),
                '      <ns0:ApiHeader>',
                ('        <ns0:OperationName>{0}</ns0:OperationName>' -f $opName),
                '      </ns0:ApiHeader>',
                '      <ns0:LoadPlan>',
                ('        <ns0:SystemLoadID>{0}</ns0:SystemLoadID>' -f $SystemLoadId),
                ('        <ns0:SystemPlanID>{0}</ns0:SystemPlanID>' -f $plan),
                '      </ns0:LoadPlan>',
                ('    </ns0:{0}>' -f $el),
                '  </soap:Body>',
                '</soap:Envelope>') -join $nl)
        }
        'setLoadToPlanned' {
            # Refused, never guessed: the name is TS1's to confirm (the
            # probe), and until it is in config this operation does not
            # exist on the SOAP side.
            $opName = "$SetLoadToPlannedOperationName".Trim()
            if (-not $opName) { throw (Get-SetLoadToPlannedSoapGapText) }
            $el = "$SetLoadToPlannedElement".Trim()
            if (-not $el) { $el = $opName }
            if (-not $SystemPlanId) {
                throw ('setLoadToPlanned needs SystemPlanID (the constant 9999, from config.statusApi.systemPlanId). ' +
                       'It deliberately does NOT fall back to the load id.')
            }
            $tpl = "$SetLoadToPlannedEnvelope"
            if ($tpl.Trim() -eq '') {
                # The built-in body: LoadPlan (SystemLoadID + SystemPlanID),
                # the shape return-to-open - the other plan-level operation -
                # takes. config.statusApi.operations.setLoadToPlanned.envelope
                # replaces it line for line when the service wants another.
                $tpl = @(
                    '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">',
                    '  <soap:Header />',
                    '  <soap:Body>',
                    '    <ns0:{{element}} xmlns:ns0="http://www.i2.com/cis">',
                    '      <ns0:ApiHeader>',
                    '        <ns0:OperationName>{{operationName}}</ns0:OperationName>',
                    '      </ns0:ApiHeader>',
                    '      <ns0:LoadPlan>',
                    '        <ns0:SystemLoadID>{{loadId}}</ns0:SystemLoadID>',
                    '        <ns0:SystemPlanID>{{planId}}</ns0:SystemPlanID>',
                    '      </ns0:LoadPlan>',
                    '    </ns0:{{element}}>',
                    '  </soap:Body>',
                    '</soap:Envelope>') -join $nl
            }
            # Whole-token substitution of XML-escaped values; a template that
            # does not name the load is a request for nothing and is refused.
            if ($tpl -notmatch '\{\{loadId\}\}') { throw 'config.statusApi.operations.setLoadToPlanned.envelope has no {{loadId}} placeholder - the load the call plans must be named' }
            $values = @{
                '{{element}}'       = $el
                '{{operationName}}' = $opName
                '{{loadId}}'        = $SystemLoadId
                '{{planId}}'        = $SystemPlanId
            }
            foreach ($k in $values.Keys) { $tpl = $tpl.Replace($k, [System.Security.SecurityElement]::Escape([string]$values[$k])) }
            if ($tpl -match '\{\{[A-Za-z]+\}\}') { throw "config.statusApi.operations.setLoadToPlanned.envelope has an unknown placeholder $($Matches[0]) - only {{element}}, {{operationName}}, {{loadId}} and {{planId}} are filled" }
            return $tpl
        }
    }
}

function Get-SetLoadToPlannedSoapGapText {
    # The one sentence every refusal of the SOAP planning step carries: what
    # is missing, and the command that finds it without touching a load.
    return ('operation setLoadToPlanned has no SOAP operation name configured - config.statusApi.operations.setLoadToPlanned.operationName ' +
            'is blank, so this SOAP status API cannot plan a load (OPEN -> PLANNED). Find the name TS1 accepts with ' +
            'tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned (a dummy load id, nothing is touched), put it in config, and run again; ' +
            'the JSON (APIM) status API drives the same step through json.templates.setLoadToPlanned. Nothing sent.')
}

# ------------------------------------------------------------------ faults
# ------------------------------------------------------------------ json bodies
# The JSON transport's request per operation comes from config
# (statusApi.byQueue.<queue>.json.templates), copied from the owner's brief
# for the WM APIM endpoint. Placeholders are WHOLE string values and are
# replaced by walking the parsed structure - never by editing JSON text, so
# a value can never break out of its string and the brief's shapes (arrays
# for returnToOpen / setLoadToPlanned, objects for tender / tenderAccept)
# survive untouched. Anything left unfilled is an error, not a request.
$script:StatusApiJsonTemplateByOperation = @{
    'processTender'           = 'tender'
    'processTenderAccept'     = 'tenderAccept'
    'ProcessLoadReturnToOpen' = 'returnToOpen'
    # OPEN -> PLANNED, the first step of every push on a family whose ADD
    # lands at OPEN (2026-10-08). On the SOAP side it exists only once
    # config.statusApi.operations.setLoadToPlanned names the operation
    # (2026-11-02); Invoke-StatusApiOperation refuses it there by name
    # rather than guessing one.
    'setLoadToPlanned'        = 'setLoadToPlanned'
}

function Get-StatusApiJsonTemplateName {
    param([Parameter(Mandatory = $true)][string]$Operation)
    if (-not $script:StatusApiJsonTemplateByOperation.ContainsKey($Operation)) {
        throw "no JSON template is mapped for operation '$Operation'"
    }
    return [string]$script:StatusApiJsonTemplateByOperation[$Operation]
}

# The operations the SOAP client has a BUILT-IN envelope for. setLoadToPlanned
# is not one of them: OPEN -> PLANNED on the SOAP side exists only once
# config.statusApi.operations.setLoadToPlanned names the operation
# (Get-StatusApiSoapOperations adds it then; 2026-11-02, the ASB queue), and
# Invoke-StatusApiOperation refuses it by name on a SOAP API without that
# name. Shared by that refusal and by the checks below.
$script:StatusApiSoapOperations = @('processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen')

function Get-StatusApiSoapOperations {
    # The operations THIS SOAP status API (a Get-StatusApiSettings object)
    # can send: the three built-in envelopes, plus setLoadToPlanned when
    # config names its operation. Decided from config alone.
    param($Settings)
    $ops = @($script:StatusApiSoapOperations)
    if ($Settings -and $Settings.PSObject.Properties['SetLoadToPlannedOperationName'] -and
        "$($Settings.SetLoadToPlannedOperationName)".Trim() -ne '') { $ops += 'setLoadToPlanned' }
    return @($ops)
}

function Test-StatusApiOperationAvailable {
    # Can THIS status API (a Get-StatusApiSettings object) drive $Operation?
    # json: a template of that name is configured; soap: one of the three
    # envelopes, or the configured planning operation. Decided from config
    # alone - nothing is sent.
    param([Parameter(Mandatory = $true)]$Settings, [Parameter(Mandatory = $true)][string]$Operation)
    if ([string]$Settings.Protocol -eq 'json') {
        if (-not $script:StatusApiJsonTemplateByOperation.ContainsKey($Operation)) { return $false }
        $name = [string]$script:StatusApiJsonTemplateByOperation[$Operation]
        $tpls = $null
        if ($Settings.PSObject.Properties['JsonTemplates']) { $tpls = $Settings.JsonTemplates }
        if ($null -eq $tpls) { return $false }
        $tp = $tpls.PSObject.Properties[$name]
        return [bool]($tp -and $null -ne $tp.Value)
    }
    foreach ($op in (Get-StatusApiSoapOperations -Settings $Settings)) { if ($op -eq $Operation) { return $true } }
    return $false
}

function Get-QueuesWithStatusApiOperation {
    # The queue names (config routing.queueLabels) whose status API - the
    # shipped section, or the byQueue / profile entry that queue resolves to
    # (Resolve-HarnessConfigForQueue) - can drive $Operation. What a run that
    # needs an operation its own queue lacks is told to use instead
    # (2026-10-13: the WRS walk starts with setLoadToPlanned, JSON only; a
    # run on the SOAP-side queue failed 3 of 4 cases by name,
    # run-20261013-144723). Pass the UNRESOLVED config.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string]$Operation)
    $out = @()
    $rp = $Config.PSObject.Properties['routing']
    if (-not ($rp -and $rp.Value -and $rp.Value.PSObject.Properties['queueLabels'])) { return $out }
    foreach ($q in $rp.Value.queueLabels.PSObject.Properties) {
        if ($q.Name -like '_*') { continue }
        $qs = $null
        try { $qs = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $Config -Queue ([string]$q.Name)) } catch { $qs = $null }
        if ($qs -and (Test-StatusApiOperationAvailable -Settings $qs -Operation $Operation)) { $out += [string]$q.Name }
    }
    return @($out)
}

function Get-StatusApiOperationGap {
    <#
        Can every case's status walk be driven by the status API of the
        queue it goes to? Decided from config alone, before anything is
        allocated or sent. $Cases: objects with TestCaseId, Status, Queue
        and Family ('' = SSM). A case of a never-pushed family, or one at
        its family's landing status (PLANNED for SSM, OPEN for WRS / WMS),
        needs no call. Returns '' when every walk is possible, else ONE
        message: per queue, the API it has, the operation(s) it lacks with
        the cases that need them, and the queue(s) whose status API has
        the operation (by label, name and profile) with the -Queue to use
        and the swap command - or that no queue has it. $Consequence is
        what the caller did NOT do ("Nothing was sent.").

        2026-10-13, run-20261013-144723 then run-20261013-152009: four WRS
        cases generated for the SOAP-side queue while the Azure JSON API
        (the only one with setLoadToPlanned, the first step up from OPEN)
        was on the other queue. Generate-Payloads asks this before it
        allocates an id; Send-Payloads asks it again before its first ADD.
        Pass the UNRESOLVED config.
    #>
    param(
        [Parameter(Mandatory = $true)]$Config,
        [object[]]$Cases = @(),
        [string]$HarnessRoot = '',
        [string]$Consequence = ''
    )
    $families = @{}
    $byQueue = [ordered]@{}
    foreach ($c in @($Cases)) {
        if ($null -eq $c) { continue }
        $fn = ''
        if ($c.PSObject.Properties['Family']) { $fn = ([string]$c.Family).Trim() }
        if (-not $fn) { $fn = 'SSM' }
        if (-not $families.ContainsKey($fn)) { $families[$fn] = Get-HarnessFamily -Config $Config -Name $fn -HarnessRoot $HarnessRoot }
        $fam = $families[$fn]
        if (-not $fam.StatusPush) { continue }
        $st = ([string]$c.Status).Trim().ToUpper()
        if ($st -eq '' -or $st -eq ([string]$fam.AddLandsAt).Trim().ToUpper()) { continue }
        $q = [string]$c.Queue
        if (-not $byQueue.Contains($q)) { $byQueue[$q] = @() }
        $byQueue[$q] += [pscustomobject]@{ TestCaseId = [string]$c.TestCaseId; Status = $st; From = [string]$fam.AddLandsAt }
    }
    $lines = @()
    foreach ($q in @($byQueue.Keys)) {
        $settings = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $Config -Queue $q)
        $missing = [ordered]@{}
        foreach ($c in $byQueue[$q]) {
            foreach ($op in @(Get-StatusTransitionPlan -TargetStatus $c.Status -FromStatus $c.From)) {
                if (Test-StatusApiOperationAvailable -Settings $settings -Operation $op) { continue }
                if (-not $missing.Contains($op)) { $missing[$op] = @() }
                $missing[$op] += $c.TestCaseId
            }
        }
        if ($missing.Count -eq 0) { continue }
        $qLabel = Get-QueueLabel -Config $Config -QueueName $q
        $opLines = @()
        foreach ($op in @($missing.Keys)) {
            $cases = @($missing[$op] | Sort-Object -Unique)
            $shown = @($cases | Select-Object -First 6) -join ', '
            if ($cases.Count -gt 6) { $shown += ", ... ($($cases.Count) cases)" }
            $able = @(Get-QueuesWithStatusApiOperation -Config $Config -Operation $op | Where-Object { $_ -ne $q })
            $where = 'no queue in config routing.queueLabels has a status API that drives it'
            if ($able.Count -gt 0) {
                $named = @($able | ForEach-Object {
                    $tag = ''; $prof = Get-QueueProfile -Config $Config -Queue $_; if ($prof) { $tag = " [$prof]" }
                    '{0} = {1}{2}' -f (Get-QueueLabel -Config $Config -QueueName $_), $_, $tag })
                $where = "it is driven by the status API of: $($named -join ', ') - generate the run with -Queue $(Get-QueueLabel -Config $Config -QueueName $able[0]) (the UI's Queue box)"
                $prof0 = Get-QueueProfile -Config $Config -Queue $able[0]
                if ($prof0 -and $qLabel -ne $q) { $where += ", or, if the queue manager has moved that route to $qLabel, move the profile first: tools\Swap-WmAsbQueues.ps1 -Queue $qLabel" }
            }
            # The SOAP side plans a load only through a configured operation
            # name (2026-11-02): say so, and what finds the name, so a run
            # meant for THIS queue is not sent elsewhere by reflex.
            if ($op -eq 'setLoadToPlanned' -and ([string]$settings.Protocol) -ne 'json') {
                $where += ("; to drive it on $qLabel itself, config.statusApi.operations.setLoadToPlanned.operationName must name the SOAP operation " +
                           "(blank today - tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned finds the name TS1 accepts without touching a load)")
            }
            $opLines += "$op (needed by $shown): $where"
        }
        $n = @($missing.Values | ForEach-Object { $_ } | Sort-Object -Unique).Count
        $tail = ''
        if ($Consequence) { $tail = ' ' + $Consequence.Trim() }
        $lines += ("queue $q ($qLabel) has the $(([string]$settings.Protocol).ToUpper()) status API ($($settings.Environment)), " +
                   "which cannot make $($missing.Count) of the calls the pushes need, so $n case(s) could never reach their status.$tail " +
                   ($opLines -join ' | '))
    }
    if ($lines.Count -eq 0) { return '' }
    return ($lines -join "`n")
}

function Copy-StatusApiJsonNode {
    # Deep copy with substitution. Hashtables and PSCustomObjects become
    # ordered hashtables (key order kept, as ConvertTo-Json writes them);
    # arrays stay arrays; a string equal to a placeholder becomes its value.
    param($Node, [hashtable]$Values)
    if ($null -eq $Node) { return $null }
    if ($Node -is [string]) {
        if ($Values.ContainsKey($Node)) { return [string]$Values[$Node] }
        return $Node
    }
    if ($Node -is [System.Collections.IDictionary]) {
        $o = [ordered]@{}
        foreach ($k in $Node.Keys) { $o[[string]$k] = Copy-StatusApiJsonNode -Node $Node[$k] -Values $Values }
        return $o
    }
    if ($Node -is [System.Array] -or ($Node -is [System.Collections.IList] -and -not ($Node -is [string]))) {
        $arr = New-Object System.Collections.ArrayList
        foreach ($item in $Node) { $null = $arr.Add((Copy-StatusApiJsonNode -Node $item -Values $Values)) }
        return ,$arr.ToArray()
    }
    if ($Node.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $o = [ordered]@{}
        foreach ($p in $Node.PSObject.Properties) { $o[[string]$p.Name] = Copy-StatusApiJsonNode -Node $p.Value -Values $Values }
        return $o
    }
    return $Node     # bool, number, null: as is
}

function Find-StatusApiJsonPlaceholders {
    param($Node)
    $found = @()
    if ($null -eq $Node) { return @() }
    if ($Node -is [string]) {
        if ($Node -match '^\{\{[A-Za-z0-9_]+\}\}$') { $found += $Node }
    } elseif ($Node -is [System.Collections.IDictionary]) {
        foreach ($k in $Node.Keys) { $found += @(Find-StatusApiJsonPlaceholders -Node $Node[$k]) }
    } elseif ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) { $found += @(Find-StatusApiJsonPlaceholders -Node $item) }
    } elseif ($Node.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $Node.PSObject.Properties) { $found += @(Find-StatusApiJsonPlaceholders -Node $p.Value) }
    }
    return @($found | Select-Object -Unique)
}

function New-StatusApiJsonBody {
    <#
        The request body for $Operation from the settings' JSON templates:
        {{loadId}} -> SystemLoadId, {{planId}} -> SystemPlanId, {{carrierId}}
        -> CarrierCode (only ever the value read from the load). The accept
        template has no carrier default for the same reason the SOAP one has
        none: a blank carrier is refused here, before the call. Returns the
        compact JSON text, an array staying an array (ConvertTo-Json
        -InputObject; piping would unwrap a one-element array).
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Operation,
        [Parameter(Mandatory = $true)][string] $SystemLoadId,
        [Parameter(Mandatory = $true)] $Settings,
        [string] $SystemPlanId = '',
        [string] $CarrierCode = ''
    )
    if (-not $Settings.PSObject.Properties['JsonTemplates'] -or -not $Settings.JsonTemplates) {
        throw 'the status API settings carry no JSON templates (config.statusApi.json.templates) - is protocol json?'
    }
    $name = Get-StatusApiJsonTemplateName -Operation $Operation
    $tp = $Settings.JsonTemplates.PSObject.Properties[$name]
    if (-not $tp -or $null -eq $tp.Value) { throw "config.statusApi.json.templates has no '$name' template (operation $Operation)" }
    if (-not $SystemLoadId.Trim()) { throw "operation $Operation needs a SystemLoadId" }
    $values = @{ '{{loadId}}' = $SystemLoadId.Trim() }
    if ($SystemPlanId.Trim()) { $values['{{planId}}'] = $SystemPlanId.Trim() }
    if ($CarrierCode.Trim())  { $values['{{carrierId}}'] = $CarrierCode.Trim() }
    $body = Copy-StatusApiJsonNode -Node $tp.Value -Values $values
    $left = @(Find-StatusApiJsonPlaceholders -Node $body)
    if ($left.Count -gt 0) {
        throw "operation $Operation ($name template) still has unfilled placeholders: $($left -join ', ') - nothing sent"
    }
    return (ConvertTo-Json -InputObject $body -Depth 20 -Compress)
}

function Get-StatusApiJsonBodyError {
    <#
        The APIM service answers HTTP 200 whether or not TMS accepted the
        update (seen 2026-10-05 evening: a tender for a load TMS would not
        tender came back 200 with
        applicationResponseMessageHeaderLevel.applicationResponseStatusCode
        = "ERROR" and the reason under applicationResponseErrorOrWarning[].
        errorOrWarningCodeDescription[].value). So, exactly like a SOAP fault
        inside a 200, the body is read: returns the rejection text - every
        message, verbatim, joined with ' | ' - when the body says ERROR, else
        ''. A body that is not JSON, or has no such status, is not a
        rejection (the poll still decides). Nothing is ever summarised.
    #>
    param([AllowEmptyString()][string]$Body)
    if ([string]::IsNullOrWhiteSpace($Body)) { return '' }
    $doc = $null
    try { $doc = $Body | ConvertFrom-Json } catch { $doc = $null }
    if ($null -eq $doc) {
        # Not parseable: fall back to the status token itself, verbatim body as the text.
        if ($Body -match '"applicationResponseStatusCode"\s*:\s*"ERROR"') { return $Body }
        return ''
    }
    $isError = $false
    $msgs = @()
    foreach ($level in @($doc.PSObject.Properties['applicationResponseMessageHeaderLevel'], $doc.PSObject.Properties['applicationResponseDocumentLevel'])) {
        if (-not $level -or $null -eq $level.Value) { continue }
        foreach ($node in @($level.Value)) {
            if ($null -eq $node) { continue }
            foreach ($k in 'applicationResponseStatusCode', 'detailedResponseStatusCode') {
                $sp = $node.PSObject.Properties[$k]
                if ($sp -and ([string]$sp.Value).Trim().ToUpper() -eq 'ERROR') { $isError = $true }
            }
            $ew = $node.PSObject.Properties['applicationResponseErrorOrWarning']
            if ($ew -and $ew.Value) {
                foreach ($e in @($ew.Value)) {
                    $dp = $e.PSObject.Properties['errorOrWarningCodeDescription']
                    if ($dp -and $dp.Value) {
                        foreach ($d in @($dp.Value)) {
                            $vp = $d.PSObject.Properties['value']
                            if ($vp -and "$($vp.Value)".Trim()) { $msgs += [string]$vp.Value }
                        }
                    }
                }
            }
        }
    }
    if (-not $isError) { return '' }
    if ($msgs.Count -gt 0) { return (($msgs | Select-Object -Unique) -join ' | ') }
    return $Body     # ERROR with no message: the whole body is the diagnostic
}

function Get-StatusApiJsonErrorText {
    <#
        What a JSON response says when it is NOT a success: a non-2xx code
        is a failure and its body, verbatim, is the diagnostic; a 2xx whose
        BODY says ERROR (Get-StatusApiJsonBodyError) is a rejection and its
        messages are the diagnostic; a clean 2xx is taken at the HTTP level
        only - the CUR_OPTLSTAT_ID poll remains the proof, exactly as for SOAP.
    #>
    param([int]$StatusCode, [AllowEmptyString()][string]$Body, [AllowEmptyString()][string]$Transport)
    if ($StatusCode -ge 200 -and $StatusCode -lt 300) {
        $rej = Get-StatusApiJsonBodyError -Body $Body
        if ($rej) { return "rejected (HTTP $StatusCode, applicationResponseStatusCode ERROR): $rej" }
        return ''
    }
    if (-not [string]::IsNullOrEmpty($Body)) { return "HTTP $StatusCode`: $Body" }
    if ($Transport) { return $Transport }
    return "HTTP $StatusCode with an empty body"
}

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
        [scriptblock] $HttpInvoker,
        # 'soap' (Basic auth + SOAPAction, application/xml) or 'json' (the
        # secret as a subscription-key header, application/json, no Basic
        # auth). The fake transport receives the protocol as a 4th argument
        # so a test can assert which wire shape was chosen.
        [string] $Protocol = 'soap',
        [string] $KeyHeader = 'Ocp-Apim-Subscription-Key'
    )
    if ($HttpInvoker) {
        # The fake never sees the token: tests must not depend on it, and a
        # captured transcript must never contain it.
        return (& $HttpInvoker $Url $Body $TimeoutSec $Protocol)
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    if ($Protocol -eq 'json') {
        if (-not $KeyHeader) { $KeyHeader = 'Ocp-Apim-Subscription-Key' }
        $headers = @{ $KeyHeader = $Token }
        $contentType = 'application/json'
    } else {
        $headers = @{
            'Authorization' = "Basic $Token"
            'SOAPAction'    = '""'          # present, but empty
        }
        $contentType = 'application/xml'
    }
    try {
        # -Uri as a [uri]: .NET 4.x keeps an escaped slash (%2F) in the path
        # exactly as written, which the APIM route depends on (tests/13).
        $resp = Invoke-WebRequest -Uri ([uri]$Url) -Method Post -Body $bytes `
                    -ContentType $contentType -Headers $headers `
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
        [scriptblock] $CarrierReader,
        [scriptblock] $Logger,
        $Config
    )
    $by = $TenderAcceptedBy; if (-not $by) { $by = $Settings.TenderAcceptedBy }

    # The carrier is read from the load, never defaulted. Only the accept
    # needs it, so nothing else pays for a lookup it will not use.
    #
    # A carrier that cannot be resolved is a FAILED RESULT, not an exception:
    # this function's contract is that a service-level failure comes back as
    # an object so the caller can fail one scenario and carry on. Letting it
    # throw would abort the whole run over one unreadable load.
    $carrier = ''
    if ($Operation -eq 'processTenderAccept') {
        try {
            $carrier = Resolve-CarrierCode -SystemLoadId $SystemLoadId -ShipmentNumber $ShipmentNumber `
                            -CarrierCode $CarrierCode -CarrierReader $CarrierReader
        } catch {
            $failed = [pscustomobject]@{
                Operation       = $Operation
                ShipmentNumber  = $ShipmentNumber
                SystemLoadId    = $SystemLoadId
                Attempt         = 0
                StatusCode      = 0
                Ok              = $false
                IsUserException = $false
                ElapsedMs       = 0
                Error           = "$($_.Exception.Message)"
                Body            = ''
            }
            if ($Logger) { & $Logger $failed }
            elseif ($Config) {
                Write-HarnessLog -Config $Config -Message ("statusapi op=$Operation ship=$ShipmentNumber loadId=$SystemLoadId carrier-unresolved error=$($failed.Error)")
            }
            return $failed
        }
    }
    # SystemPlanID: the constant from config, not the load id.
    $plan = $SystemPlanId
    if (-not $plan) { $plan = [string]$Settings.SystemPlanId }

    $rtoEl = ''; $rtoOp = ''
    if ($Settings.PSObject.Properties['ReturnToOpenElement']) { $rtoEl = [string]$Settings.ReturnToOpenElement }
    if ($Settings.PSObject.Properties['ReturnToOpenOperationName']) { $rtoOp = [string]$Settings.ReturnToOpenOperationName }
    $sltpEl = ''; $sltpOp = ''; $sltpTpl = ''
    if ($Settings.PSObject.Properties['SetLoadToPlannedElement']) { $sltpEl = [string]$Settings.SetLoadToPlannedElement }
    if ($Settings.PSObject.Properties['SetLoadToPlannedOperationName']) { $sltpOp = [string]$Settings.SetLoadToPlannedOperationName }
    if ($Settings.PSObject.Properties['SetLoadToPlannedEnvelope']) { $sltpTpl = [string]$Settings.SetLoadToPlannedEnvelope }
    $autoAccept = ''
    if ($Settings.PSObject.Properties['TenderAutoAcceptControl']) { $autoAccept = [string]$Settings.TenderAutoAcceptControl }
    $protocol = 'soap'
    if ($Settings.PSObject.Properties['Protocol'] -and $Settings.Protocol) { $protocol = [string]$Settings.Protocol }
    $keyHeader = ''
    if ($Settings.PSObject.Properties['SubscriptionKeyHeader']) { $keyHeader = [string]$Settings.SubscriptionKeyHeader }
    if ($protocol -eq 'json') {
        # The JSON template's own placeholders decide what it needs; an
        # unfilled one is a failed RESULT (same contract as the carrier above).
        try {
            $body = New-StatusApiJsonBody -Operation $Operation -SystemLoadId $SystemLoadId `
                        -Settings $Settings -SystemPlanId $plan -CarrierCode $carrier
        } catch {
            $failed = [pscustomobject]@{
                Operation       = $Operation
                ShipmentNumber  = $ShipmentNumber
                SystemLoadId    = $SystemLoadId
                Attempt         = 0
                StatusCode      = 0
                Ok              = $false
                IsUserException = $false
                ElapsedMs       = 0
                Error           = "$($_.Exception.Message)"
                Body            = ''
            }
            if ($Logger) { & $Logger $failed }
            elseif ($Config) {
                Write-HarnessLog -Config $Config -Message ("statusapi op=$Operation ship=$ShipmentNumber loadId=$SystemLoadId json-body error=$($failed.Error)")
            }
            return $failed
        }
    } else {
        # An operation the SOAP client has no envelope for is a failed RESULT
        # naming the gap, never a guessed operation name - TS1 answered
        # "Operation name ... is not defined" to the last guess (2026-09-03).
        # setLoadToPlanned (OPEN -> PLANNED) is such an operation until
        # config.statusApi.operations.setLoadToPlanned names it (2026-11-02);
        # the message says which and what finds the name.
        if ((Get-StatusApiSoapOperations -Settings $Settings) -notcontains $Operation) {
            $why = ("operation $Operation has no SOAP envelope - only the JSON (APIM) status API " +
                    "(config.statusApi.byQueue.<queue>.protocol json, json.templates.$Operation) drives it. Nothing sent.")
            if ($Operation -eq 'setLoadToPlanned') { $why = Get-SetLoadToPlannedSoapGapText }
            $failed = [pscustomobject]@{
                Operation       = $Operation
                ShipmentNumber  = $ShipmentNumber
                SystemLoadId    = $SystemLoadId
                Attempt         = 0
                StatusCode      = 0
                Ok              = $false
                IsUserException = $false
                ElapsedMs       = 0
                Error           = $why
                Body            = ''
            }
            if ($Logger) { & $Logger $failed }
            elseif ($Config) {
                Write-HarnessLog -Config $Config -Message ("statusapi op=$Operation ship=$ShipmentNumber loadId=$SystemLoadId no-soap-envelope error=$($failed.Error)")
            }
            return $failed
        }
        $body = New-StatusApiEnvelope -Operation $Operation -SystemLoadId $SystemLoadId `
                    -SystemPlanId $plan -CarrierCode $carrier -TenderAcceptedBy $by `
                    -ReturnToOpenElement $rtoEl -ReturnToOpenOperationName $rtoOp `
                    -SetLoadToPlannedElement $sltpEl -SetLoadToPlannedOperationName $sltpOp -SetLoadToPlannedEnvelope $sltpTpl `
                    -AutoAcceptControl $autoAccept
    }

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
                    -TimeoutSec $Settings.TimeoutSeconds -HttpInvoker $HttpInvoker `
                    -Protocol $protocol -KeyHeader $keyHeader
        $sw.Stop()

        if ($protocol -eq 'json') {
            # No fault envelope and no userException concept: a non-2xx is
            # the failure and its body, verbatim, the diagnostic. A 4xx is
            # the request being understood and rejected, so it is not
            # retried (the transient test below only retries 0 / 5xx).
            # A 200 whose body says ERROR is a rejection (the request was
            # understood and refused - the SOAP userException of this API),
            # so it is a failure and never retried.
            $errText = Get-StatusApiJsonErrorText -StatusCode $resp.StatusCode -Body $resp.Body -Transport $resp.Transport
            $fault = ''
            $isUserEx = [bool]($errText -like 'rejected (HTTP *')
            $ok = ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and -not $errText)
        } else {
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
          [scriptblock]$HttpInvoker, [scriptblock]$CarrierReader, [scriptblock]$Logger, $Config)
    return (Invoke-StatusApiOperation -Operation 'processTenderAccept' -SystemLoadId $SystemLoadId `
                -Settings $Settings -ShipmentNumber $ShipmentNumber -CarrierCode $CarrierCode `
                -TenderAcceptedBy $TenderAcceptedBy -Token $Token `
                -HttpInvoker $HttpInvoker -CarrierReader $CarrierReader -Logger $Logger -Config $Config)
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

        The lookup lives in the TMS LOAD database, not the PCS one: PCS_RO on
        ORAT cannot see any load data (settled 2026-08-28). -LoadIdReader is
        the scriptblock New-LoadDbReaders builds from config.loadDatabase; it
        takes the shipment number and returns the load id(s), nothing for not
        found, or throws. With no reader this fails immediately and says so
        rather than emitting a query that would die mid-run.

        A missing load id means THE ADD DID NOT PROCESS. That is reported as
        such, never as an API failure. The ADD is asynchronous (MQ -> PCS ->
        Logic App -> TMS), so when -Settings is given the lookup POLLS for the
        load to appear, up to the verify timeout, before concluding that.
        Without -Settings it is a single read.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $ShipmentNumber,
        [scriptblock] $LoadIdReader,
        $Config,
        $Settings,
        [scriptblock] $Sleeper
    )
    if (-not $LoadIdReader) {
        throw ("cannot resolve SystemLoadID for shipment ${ShipmentNumber}: no load database reader is configured. " +
               "The load id lives in the TMS database (config.json loadDatabase), not in PCS. Fill in " +
               "loadDatabase.loadObject / shipmentColumn (tools\Probe-LoadDb.ps1 finds them) so New-LoadDbReaders " +
               "can build the lookup, or supply -SystemLoadId for this shipment.")
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $deadlineMs = 0
    $intervalS = 5
    if ($Settings) {
        $deadlineMs = [double]$Settings.VerifyTimeoutSeconds * 1000
        $intervalS = [int]$Settings.PollIntervalSeconds
    }
    $polls = 0
    while ($true) {
        $polls++
        $ids = @(& $LoadIdReader $ShipmentNumber | Where-Object { "$_" -ne '' })
        if ($ids.Count -gt 0) { break }
        if ($sw.Elapsed.TotalMilliseconds -ge $deadlineMs) {
            $waited = ''
            if ($deadlineMs -gt 0) { $waited = " after $polls poll(s) over $([int]($sw.Elapsed.TotalSeconds))s" }
            throw ("no load id found for shipment ${ShipmentNumber}${waited} - the ADD did not process (or has not " +
                   "reached TMS yet). This is an ADD failure, not a status API failure.")
        }
        if ($Sleeper) { & $Sleeper $intervalS } else { Start-Sleep -Seconds $intervalS }
    }
    if ($ids.Count -gt 1) {
        throw ("shipment ${ShipmentNumber} resolved to $($ids.Count) load ids ($($ids -join ', ')) - " +
               "ambiguous, refusing to guess which load to drive.")
    }
    return [string]$ids[0]
}

# ------------------------------------------------------------------ carrier
function Resolve-CarrierCode {
    <#
        The carrier for processTenderAccept, read from the LOAD'S OWN database
        row at call time.

        We never assign carriers - the carrier is already on the load by the
        time it is tendered - so there is deliberately NO default and no
        fallback. The old WENL default came from a single observed Postman
        call and should never have been one: sending a hardcoded carrier risks
        either failing the accept or, far worse, succeeding against the WRONG
        carrier. If it cannot be resolved, the transition fails.

        -CarrierReader is the injection point: a scriptblock taking the load
        id and returning the carrier code. It is also the seam the tests use.
        -CarrierCode is an explicit operator override for the interim, in the
        same spirit as -SystemLoadId; it is a stated value, not a default.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $SystemLoadId,
        [string] $ShipmentNumber = '',
        [string] $CarrierCode = '',
        [scriptblock] $CarrierReader
    )
    if ($CarrierCode) { return $CarrierCode.Trim() }
    if (-not $CarrierReader) {
        throw ("cannot resolve the carrier for shipment ${ShipmentNumber} (load id ${SystemLoadId}): no load database " +
               "carrier reader is configured (config.json loadDatabase.carrierColumn). There is no default " +
               "carrier by design - sending a hardcoded one could accept against the wrong carrier. Supply " +
               "-CarrierCode explicitly, or identify the carrier column with tools\Probe-LoadDb.ps1.")
    }
    $c = ''
    try { $c = [string](& $CarrierReader $SystemLoadId) } catch {
        throw ("carrier lookup failed for shipment ${ShipmentNumber} (load id ${SystemLoadId}): $($_.Exception.Message)")
    }
    $c = $c.Trim()
    if (-not $c) {
        throw ("no carrier on load ${SystemLoadId} (shipment ${ShipmentNumber}) - the carrier column is null or empty. " +
               "A load with no carrier cannot be tender-accepted, and this harness will not invent one.")
    }
    return $c
}

# ------------------------------------------------------------------ load db readers
function New-LoadDbReaders {
    <#
        The three reader scriptblocks Set-ShipmentStatus needs, built from
        config.loadDatabase and closed over one resolved password:

          LoadIdReader  (shipment number) -> load id(s)      loadIdSql
          StatusReader  (shipment number) -> CUR_OPTLSTAT_ID statusSql
          CarrierReader (load id)         -> carrier code    carrierSql

        Returns $null when no load database is configured at all - the
        caller then runs reader-less and everything reports UNVERIFIED, as
        before. Throws when it IS configured but the object / shipment column
        are still blank, because a half-configured database is a mistake to
        surface, not a state to silently degrade from.

        The shipment number is turned into the stored key through
        shipmentKeyFormat (S<8 digits>_1_1 per the owner) before it is bound.
        Every query runs through Invoke-DbQuery with exactly one bind; nothing
        is interpolated into SQL text at call time.

        -QueryInvoker is the test seam (see Invoke-DbQuery); with it no
        password is resolved and no JVM starts.
    #>
    param(
        [Parameter(Mandatory = $true)] $Config,
        [string] $HarnessRoot = '',
        [string] $Password = '',
        [scriptblock] $QueryInvoker
    )
    $s = Get-LoadDbSettings -Config $Config
    if (-not $s) { return $null }
    if (-not $s.SchemaKnown) {
        throw ("config.json loadDatabase points at $($s.User)@$($s.JdbcUrl) but neither loadObject / shipmentColumn " +
               "nor queries.loadIdSql / queries.statusSql are filled in, so no lookup can be built. Run " +
               "tools\Probe-LoadDb.ps1 to confirm the join, then fill them in.")
    }
    # Resolve the password ONCE, up front - so a prompt happens before the
    # first ADD goes out rather than in the middle of a run.
    $pw = $Password
    if (-not $QueryInvoker) { $pw = Get-LoadDbPassword -Settings $s -Password $Password }

    # NO CLOSURES HERE. A .GetNewClosure() scriptblock is bound to a dynamic
    # module whose scope chain is module -> global, so a library function
    # dot-sourced into a SCRIPT's scope (which is what `& .\Send-Payloads.ps1`
    # and the UI's runspace do) is invisible from inside it: the first live
    # run failed with "ConvertTo-LoadDbShipmentKey is not recognized". It
    # passed the tests only because `powershell -File` puts the libraries in
    # the global scope. So the reader state is parked in a registry in this
    # library's own scope and each reader is an UNBOUND scriptblock that just
    # calls Invoke-LoadDbReader by name - resolved in the caller's scope
    # chain, where the library lives, in every launch mode.
    $id = [guid]::NewGuid().ToString('N')
    $script:HarnessLoadDbReaderSets[$id] = @{
        Settings = $s; Password = $pw; Config = $Config; HarnessRoot = $HarnessRoot; QueryInvoker = $QueryInvoker
        # The DbQuery server for this reader set (2026-09-14): started on
        # the first read, one JVM for the whole run, closed by
        # Close-LoadDbReaders. ServerFailed = fall back to one JVM per read.
        Server = $null; ServerFailed = $false
    }
    $loadIdReader = [scriptblock]::Create("param([string]`$ShipmentNumber) Invoke-LoadDbReader -Id '$id' -Kind LoadId -Arg `$ShipmentNumber")
    $statusReader = [scriptblock]::Create("param([string]`$ShipmentNumber) Invoke-LoadDbReader -Id '$id' -Kind Status -Arg `$ShipmentNumber")
    $carrierReader = $null
    if ($s.CarrierSql) {
        $carrierReader = [scriptblock]::Create("param([string]`$SystemLoadId) Invoke-LoadDbReader -Id '$id' -Kind Carrier -Arg `$SystemLoadId")
    }
    # What TMS made of the load (2026-09-22): FactsReader (load id) -> the
    # carrier, service and stop count row; LegsReader (shipment number) ->
    # the SHPM_T rows of the shipment, one per destination. Both absent when
    # config has no query for them; Read-LoadFacts then reports blanks.
    $factsReader = $null
    if ($s.LoadFactsSql) {
        $factsReader = [scriptblock]::Create("param([string]`$SystemLoadId) Invoke-LoadDbReader -Id '$id' -Kind Facts -Arg `$SystemLoadId")
    }
    $legsReader = $null
    if ($s.LegsSql) {
        $legsReader = [scriptblock]::Create("param([string]`$ShipmentNumber) Invoke-LoadDbReader -Id '$id' -Kind Legs -Arg `$ShipmentNumber")
    }
    # The per-leg details (2026-09-30): LegDetailsReader (shipment number)
    # -> the SHPM_T rows of the shipment WITH the changeFacts columns, so
    # "what changed" (origin, destination, windows, commodity, weight, alc)
    # can be read per leg. Absent without legDetailsSql.
    $legDetailsReader = $null
    if ($s.LegDetailsSql) {
        $legDetailsReader = [scriptblock]::Create("param([string]`$ShipmentNumber) Invoke-LoadDbReader -Id '$id' -Kind LegDetails -Arg `$ShipmentNumber")
    }

    $what = $s.LoadObject
    if (-not $what) { $what = 'explicit queries' }
    return [pscustomobject]@{
        Settings      = $s
        LoadIdReader  = $loadIdReader
        StatusReader  = $statusReader
        CarrierReader = $carrierReader
        FactsReader   = $factsReader
        LegsReader    = $legsReader
        LegDetailsReader = $legDetailsReader
        Description   = "$($s.User)@$($s.JdbcUrl) via $what, key $($s.ShipmentKeyFormat)"
        Id            = $id
    }
}

function Read-LoadFacts {
    <#
        What TMS made of a shipment's load, read once and recorded, never
        judged (2026-09-22, from the owner's errors.csv): the carrier and the
        SERVICE the load is rated to (SRVC_CD - what TMS shows as the
        'service id': T-DRY, T-REEFER, P-DRY, T-SSM ...), NUM_STOP, and the
        shipment's LEGS - the SHPM_T rows S<8 digits>_1_1, _2_1 ..., one per
        destination, which is how 'the second leg was not created' is read
        from the database.

        Every value is a string; blank means "not read" (no reader, no load
        id, no row). A reader that throws is recorded in Error and the other
        facts still come back - a facts read must never fail a case or abort
        a run. Shared by Send-Payloads' two phases.
    #>
    param(
        [string] $ShipmentNumber = '',
        [string] $SystemLoadId = '',
        [scriptblock] $FactsReader,
        [scriptblock] $LegsReader,
        # 2026-09-30: the per-leg detail rows (origin, destination, windows,
        # commodity, weight, alc flag ...) for the "Changes" cells.
        [scriptblock] $LegDetailsReader
    )
    $out = [pscustomobject]@{ Carrier = ''; Service = ''; Stops = ''; Legs = ''; LegRows = @(); LegDetails = @(); Error = '' }
    $errors = @()
    if ($FactsReader -and $SystemLoadId.Trim() -ne '') {
        try {
            $row = & $FactsReader $SystemLoadId.Trim()
            if ($row) {
                $out.Carrier = [string](Get-RowValue $row 'Carrier')
                $out.Service = [string](Get-RowValue $row 'Service')
                $out.Stops   = [string](Get-RowValue $row 'Stops')
            }
        } catch { $errors += "load facts read failed for load ${SystemLoadId}: $($_.Exception.Message)" }
    }
    if ($LegsReader -and $ShipmentNumber.Trim() -ne '') {
        try {
            $rows = @(& $LegsReader $ShipmentNumber.Trim())
            $out.LegRows = $rows
            $out.Legs = [string]$rows.Count
        } catch { $errors += "legs read failed for shipment ${ShipmentNumber}: $($_.Exception.Message)" }
    }
    if ($LegDetailsReader -and $ShipmentNumber.Trim() -ne '') {
        try {
            $out.LegDetails = @(& $LegDetailsReader $ShipmentNumber.Trim())
        } catch { $errors += "leg details read failed for shipment ${ShipmentNumber}: $($_.Exception.Message)" }
    }
    $out.Error = ($errors -join ' | ')
    return $out
}

function Get-CaseChangeGroups {
    <#
        Which changeFacts groups a test case CHANGES: a group is in when any
        of its record fields differs between two consecutive messages of the
        case (ADD -> MODIFY -> MODIFY2 ...). A one-message case (the
        MODIFY-only row) is compared with -Baseline when one is given, else
        it changes nothing. Order = config order. This is what keeps the
        Changes cells to "the ones that change only" (owner, 2026-09-30).
    #>
    param(
        [string[]] $Records = @(),
        [Parameter(Mandatory = $true)] $FieldMap,
        $ChangeFacts = @(),
        [string] $Baseline = ''
    )
    $recs = @($Records | Where-Object { $_ })
    if ($recs.Count -eq 1 -and $Baseline) { $recs = @($Baseline) + $recs }
    if ($recs.Count -lt 2) { return @() }
    $labels = @()
    foreach ($g in @($ChangeFacts)) {
        if ($null -eq $g) { continue }
        $hit = $false
        foreach ($f in @($g.Fields)) {
            if ($hit) { break }
            if (-not $FieldMap.ContainsKey($f)) { continue }
            for ($i = 1; $i -lt $recs.Count; $i++) {
                $a = Get-RecordField -Record $recs[$i - 1] -FieldMap $FieldMap -Name $f
                $b = Get-RecordField -Record $recs[$i] -FieldMap $FieldMap -Name $f
                if ($a -cne $b) { $hit = $true; break }
            }
        }
        if ($hit) { $labels += [string]$g.Label }
    }
    return $labels
}

function Format-ChangeFacts {
    <#
        One cell: "alc=Y, origin=STL, dest=L1:30500 L2:21200, pickup=..."
        - the groups in -Groups only, each from the leg detail rows (per leg
        when there is more than one, prefixed L<n> from the SHPM_NUM _n_)
        and / or the load facts (Service, Carrier, Stops). A column the row
        does not carry, or a NULL, reads '-'. Blank when nothing applies -
        a run without legDetailsSql prints exactly as before.
    #>
    param($Facts, [string[]] $Groups = @(), $ChangeFacts = @())
    if (-not $Facts) { return '' }
    $wanted = @($Groups | Where-Object { $_ })
    if ($wanted.Count -eq 0) { return '' }
    $legs = @(); if ($Facts.PSObject.Properties['LegDetails']) { $legs = @($Facts.LegDetails) }
    $parts = @()
    foreach ($g in @($ChangeFacts)) {
        if ($null -eq $g -or $wanted -notcontains [string]$g.Label) { continue }
        $vals = @()
        if (@($g.LegColumns).Count -gt 0 -and $legs.Count -gt 0) {
            $legTexts = @()
            foreach ($leg in $legs) {
                $cols = @()
                foreach ($c in @($g.LegColumns)) {
                    $v = [string](Get-RowValue $leg $c)
                    if ($v -eq '') { $v = '-' }
                    $cols += $v
                }
                $t = ($cols -join '..')
                if ($legs.Count -gt 1) {
                    $num = [string](Get-RowValue $leg (@($leg.PSObject.Properties)[0].Name))
                    $n = ''
                    if ($num -match '_(\d+)_\d+$') { $n = $Matches[1] }
                    if ($n) { $t = "L${n}:" + $t }
                }
                $legTexts += $t
            }
            $vals += ($legTexts -join ' ')
        } elseif (@($g.LegColumns).Count -gt 0) {
            $vals += '-'
        }
        foreach ($lf in @($g.LoadFacts)) {
            $v = ''
            if ($Facts.PSObject.Properties[$lf]) { $v = [string]$Facts.$lf }
            if ($v -eq '') { $v = '-' }
            $vals += ('{0} {1}' -f $lf.ToLower(), $v)
        }
        if ($vals.Count -gt 0) { $parts += ('{0}={1}' -f $g.Label, ($vals -join ' ')) }
    }
    return ($parts -join ', ')
}

function Format-LoadFacts {
    # One console / note fragment: "WENL T-DRY, 2 legs" - blank when nothing
    # was read, so a run without the facts queries prints exactly as before.
    param($Facts)
    if (-not $Facts) { return '' }
    $parts = @()
    $cs = @(@($Facts.Carrier, $Facts.Service) | Where-Object { "$_" -ne '' }) -join ' '
    if ($cs) { $parts += $cs }
    if ("$($Facts.Legs)" -ne '') { $parts += ('{0} leg(s)' -f $Facts.Legs) }
    if ("$($Facts.Stops)" -ne '') { $parts += ('{0} stop(s)' -f $Facts.Stops) }
    return ($parts -join ', ')
}

# Reader state, keyed by the id baked into each reader scriptblock. Lives in
# the library's scope so it is reachable wherever the library is.
if (-not (Test-Path 'variable:script:HarnessLoadDbReaderSets')) { $script:HarnessLoadDbReaderSets = @{} }

function Get-LoadDbReaderServer {
    # The reader set's DbQuery server, started on first use. $null when the
    # set runs through a test invoker or the server could not start (then
    # every read is a one-shot JVM, as before 2026-09-14).
    param([Parameter(Mandatory = $true)] $Set)
    if ($Set.QueryInvoker) { return $null }
    if ($Set.Server) {
        if (Test-DbQueryServerAlive $Set.Server) { return $Set.Server }
        $Set.Server = $null
    }
    if ($Set.ServerFailed) { return $null }
    try {
        $Set.Server = Start-DbQueryServer -Settings $Set.Settings -Config $Set.Config -HarnessRoot $Set.HarnessRoot -Password $Set.Password
    } catch {
        $Set.ServerFailed = $true
        $Set.Server = $null
        Write-Host "  loaddb : DbQuery server could not start - falling back to one JVM per read ($($_.Exception.Message))" -ForegroundColor Yellow
        if ($Set.Config) { Write-HarnessLog -Config $Set.Config -Message ("LOADDB SERVER FAIL detail=" + (Get-LogTruncated -Config $Set.Config -Text $_.Exception.Message)) }
    }
    return $Set.Server
}

function Invoke-LoadDbReaderQuery {
    # One statement for a reader set: through its server when there is one,
    # retried ONCE on a fresh server if the JVM went away mid-run, one-shot
    # otherwise. Never hides a statement error - only a dead process is retried.
    param([Parameter(Mandatory = $true)] $Set, [Parameter(Mandatory = $true)][string] $Sql, [string[]] $Binds = @())
    $s = $Set.Settings
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $server = Get-LoadDbReaderServer -Set $Set
        try {
            return (Invoke-DbQuery -Settings $s -Sql $Sql -Binds $Binds -Password $Set.Password `
                        -Config $Set.Config -HarnessRoot $Set.HarnessRoot -Invoker $Set.QueryInvoker -Server $server)
        } catch {
            if ($server -and $attempt -eq 1 -and -not (Test-DbQueryServerAlive $server)) {
                if ($Set.Config) { Write-HarnessLog -Config $Set.Config -Message 'LOADDB SERVER died mid-run - restarting once' }
                $Set.Server = $null
                continue
            }
            throw
        }
    }
}

function Close-LoadDbReaders {
    # Stop the reader set's DbQuery server (if one ran). Safe to call twice;
    # a set with no server is a no-op. Every script that builds readers
    # calls this in its finally block.
    param($Readers, [string] $Id = '')
    $key = $Id
    if (-not $key -and $Readers -and $Readers.PSObject.Properties['Id']) { $key = [string]$Readers.Id }
    if (-not $key) { return }
    $st = $script:HarnessLoadDbReaderSets[$key]
    if (-not $st) { return }
    if ($st.Server) {
        try { Stop-DbQueryServer -Server $st.Server -Config $st.Config } catch { }
        $st.Server = $null
    }
}

function Get-LoadDbReaderSecret {
    # The password a reader set resolved (env var, Credential Manager or a
    # prompt) - so a parallel worker runspace can build its own readers
    # without prompting again. In-memory only; never logged.
    param([Parameter(Mandatory = $true)][string] $Id)
    $st = $script:HarnessLoadDbReaderSets[$Id]
    if (-not $st) { throw "load database reader '$Id' is not registered in this session" }
    return [string]$st.Password
}

function Read-ShipmentStatusName {
    # One read of a shipment's operational status, decoded by name: the load
    # database's CUR_OPTLSTAT_ID through the map. NOT FOUND when the shipment
    # is not on the TMS side, UNVERIFIED (with the error verbatim) when the
    # read itself failed. Shared by Send-Payloads and its parallel workers.
    param([Parameter(Mandatory = $true)][string] $ShipmentNumber, $Settings, [scriptblock] $StatusReader)
    if (-not $StatusReader) { return [pscustomobject]@{ Name = 'UNVERIFIED'; Error = 'no load database status reader configured' } }
    $raw = ''
    try { $raw = [string](& $StatusReader $ShipmentNumber) }
    catch { return [pscustomobject]@{ Name = 'UNVERIFIED'; Error = "status read failed: $($_.Exception.Message)" } }
    if ($raw.Trim() -eq '') { return [pscustomobject]@{ Name = 'NOT FOUND'; Error = '' } }
    if ($raw -match '^\s*\d+\s*$') { return [pscustomobject]@{ Name = (ConvertFrom-StatusId -Settings $Settings -StatusId $raw); Error = '' } }
    return [pscustomobject]@{ Name = $raw.Trim().ToUpper(); Error = '' }
}

function Invoke-LoadDbReader {
    <#
        The body of every load-database reader. -Kind LoadId and Status take
        the 8-digit shipment number and bind the templated key; Carrier takes
        the load id. One bind, one query, first column back.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Id,
        [Parameter(Mandatory = $true)][ValidateSet('LoadId', 'Status', 'Carrier', 'Facts', 'Legs', 'LegDetails')][string] $Kind,
        [Parameter(Mandatory = $true)][string] $Arg
    )
    $st = $script:HarnessLoadDbReaderSets[$Id]
    if (-not $st) { throw "load database reader '$Id' is not registered in this session - New-LoadDbReaders must run in the same process" }
    $s = $st.Settings

    function Get-FirstValue { param($Row)
        $p = @($Row.PSObject.Properties)
        if ($p.Count -eq 0) { return '' }
        $v = $p[0].Value
        if ($null -eq $v) { return '' }
        return ([string]$v).Trim()
    }

    switch ($Kind) {
        'LoadId' {
            $key = ConvertTo-LoadDbShipmentKey -Settings $s -ShipmentNumber $Arg
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.LoadIdSql -Binds @($key)
            return @($res.Rows | ForEach-Object { Get-FirstValue $_ } | Where-Object { $_ -ne '' })
        }
        'Status' {
            $key = ConvertTo-LoadDbShipmentKey -Settings $s -ShipmentNumber $Arg
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.StatusSql -Binds @($key)
            if ($res.RowCount -eq 0) { return '' }
            if ($res.RowCount -gt 1) {
                throw ("shipment ${Arg} (key '$key') matches $($res.RowCount) rows - ambiguous, refusing to pick one " +
                       "to read the status from")
            }
            return (Get-FirstValue $res.Rows[0])
        }
        'Carrier' {
            if (-not $s.CarrierSql) { throw 'no carrier query is configured (config.json loadDatabase.carrierColumn / queries.carrierSql)' }
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.CarrierSql -Binds @($Arg)
            if ($res.RowCount -eq 0) { return '' }
            if ($res.RowCount -gt 1) {
                throw ("load ${Arg} matches $($res.RowCount) rows - ambiguous, refusing to pick a carrier")
            }
            return (Get-FirstValue $res.Rows[0])
        }
        'Facts' {
            # Carrier, service, stop count of ONE load - the first three
            # columns of loadFactsSql in that order, whatever they are named.
            if (-not $s.LoadFactsSql) { throw 'no load facts query is configured (config.json loadDatabase.queries.loadFactsSql)' }
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.LoadFactsSql -Binds @($Arg)
            if ($res.RowCount -eq 0) { return $null }
            if ($res.RowCount -gt 1) { throw ("load ${Arg} matches $($res.RowCount) rows - ambiguous, refusing to read its facts") }
            $p = @($res.Rows[0].PSObject.Properties)
            function Get-ColText { param($Props, [int]$I)
                if ($I -ge $Props.Count) { return '' }
                $v = $Props[$I].Value
                if ($null -eq $v) { return '' }
                return ([string]$v).Trim()
            }
            return [pscustomobject]@{ Carrier = (Get-ColText $p 0); Service = (Get-ColText $p 1); Stops = (Get-ColText $p 2) }
        }
        'Legs' {
            # The shipment's SHPM_T rows: legsKeyFormat with the digits inside
            # it is bound to a LIKE, and only rows shaped S<digits>_<n>_<m>
            # (the digits being this shipment's) are counted, so a LIKE that
            # happens to catch a longer number cannot inflate the count.
            if (-not $s.LegsSql) { throw 'no legs query is configured (config.json loadDatabase.queries.legsSql)' }
            $digits = $Arg.Trim()
            $key = ([string]$s.LegsKeyFormat).Replace('{SHIPMENT_ID}', $digits)
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.LegsSql -Binds @($key)
            $prefix = $key
            $cut = $prefix.IndexOf('%')
            if ($cut -ge 0) { $prefix = $prefix.Substring(0, $cut) }
            $legs = @()
            foreach ($row in $res.Rows) {
                $v = (Get-FirstValue $row)
                if ($v -eq '') { continue }
                if (Test-LoadDbLegRow -Settings $s -ShipmentNum $v -Prefix $prefix) { $legs += $v }
            }
            return @($legs | Sort-Object)
        }
        'LegDetails' {
            # The same rows as Legs, whole - every column legDetailsSql
            # names, the first one being SHPM_NUM - filtered the same way and
            # sorted by leg number, so "L1 / L2" in a Changes cell is stable.
            if (-not $s.LegDetailsSql) { throw 'no leg details query is configured (config.json loadDatabase.queries.legDetailsSql)' }
            $digits = $Arg.Trim()
            $key = ([string]$s.LegsKeyFormat).Replace('{SHIPMENT_ID}', $digits)
            $res = Invoke-LoadDbReaderQuery -Set $st -Sql $s.LegDetailsSql -Binds @($key)
            $prefix = $key
            $cut = $prefix.IndexOf('%')
            if ($cut -ge 0) { $prefix = $prefix.Substring(0, $cut) }
            $rows = @()
            foreach ($row in $res.Rows) {
                $v = (Get-FirstValue $row)
                if ($v -eq '') { continue }
                if (Test-LoadDbLegRow -Settings $s -ShipmentNum $v -Prefix $prefix) { $rows += $row }
            }
            return @($rows | Sort-Object { Get-FirstValue $_ })
        }
    }
}

function Test-LoadDbLegRow {
    <#
        Does a SHPM_NUM the legs LIKE brought back count as one of THIS
        shipment's legs? It must start with the key's prefix (the part
        before the %) and what follows must match the settings'
        LegsRowPattern: ^\d+_\d+$ for the SSM shape S<id>_<n>_<m> (the
        default, and all the readers ever accepted until 2026-10-08), ^\d+$
        for WRS (W<id>_<n>), ^$ for a WMS row that IS the key (R14<id>) -
        config.loadDatabase.legsRowPattern, per family under
        config.families.<name>.loadDatabase. The guard exists so a LIKE
        that also catches a longer number (S950025101_1_1 for 95002510)
        cannot inflate the count.
    #>
    param([Parameter(Mandatory = $true)]$Settings, [Parameter(Mandatory = $true)][string]$ShipmentNum, [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Prefix)
    if (-not $ShipmentNum.StartsWith($Prefix)) { return $false }
    $pattern = '^\d+_\d+$'
    if ($Settings.PSObject.Properties['LegsRowPattern'] -and "$($Settings.LegsRowPattern)" -ne '') { $pattern = [string]$Settings.LegsRowPattern }
    return [bool]($ShipmentNum.Substring($Prefix.Length) -match $pattern)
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
        [scriptblock] $Sleeper,
        # Statuses that mean "not there yet, keep polling" - normally just the
        # status the load is transitioning OUT of. Anything else that is not
        # the target is a hard failure, reported by name.
        [string[]] $WaitingStatuses = @()
    )
    $target = $TargetStatus.Trim().ToUpper()
    if (-not $StatusReader) {
        return [pscustomobject]@{
            Reached = 'UNVERIFIED'; Ok = $false; ElapsedMs = 0; Polls = 0
            Error = ("cannot verify status for shipment ${ShipmentNumber}: no load database status reader is " +
                     "configured (config.json loadDatabase), so CUR_OPTLSTAT_ID cannot be read. " +
                     "The HTTP response alone is not proof of success.")
        }
    }
    $waiting = @()
    foreach ($w in $WaitingStatuses) { $waiting += $w.Trim().ToUpper() }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $deadlineMs = [double]$Settings.VerifyTimeoutSeconds * 1000
    $polls = 0
    $seen = ''
    while ($true) {
        $polls++
        # A reader that THROWS (ORA- error, JVM failure, ambiguous rows) is a
        # failed verification with the error verbatim - not an exception out
        # of the runner, which would abort every other scenario in the run.
        $raw = ''
        try { $raw = [string](& $StatusReader $ShipmentNumber) }
        catch {
            $sw.Stop()
            return [pscustomobject]@{
                Reached = 'UNVERIFIED'; Ok = $false; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls
                Error = ("status read failed for shipment ${ShipmentNumber} (poll $polls): $($_.Exception.Message)")
            }
        }
        # The reader may hand back a raw CUR_OPTLSTAT_ID or an already-decoded
        # name; a bare number is decoded through the confirmed map.
        if ($raw -match '^\s*\d+\s*$') { $seen = ConvertFrom-StatusId -Settings $Settings -StatusId $raw }
        else { $seen = $raw.Trim().ToUpper() }

        if ($seen -eq $target) {
            $sw.Stop()
            return [pscustomobject]@{ Reached = $target; Ok = $true; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls; Error = '' }
        }

        # Landed somewhere it was not going. Report it BY NAME and stop - do
        # not keep polling until a timeout that says nothing, and never try to
        # correct it. Tender rejection is the case that matters most: it is a
        # plausible outcome of processTender and has to read as a rejection,
        # not as "timed out".
        if ($seen -and ($waiting -notcontains $seen)) {
            $sw.Stop()
            $desc = Get-StatusDescription -Settings $Settings -StatusName $seen
            $msg = "shipment ${ShipmentNumber} reached $desc instead of $target"
            if ($seen -eq 'TENDER_REJECTED') {
                $msg = "shipment ${ShipmentNumber} was TENDER REJECTED - the load is at $desc, not $target. " +
                       "This is a rejection by the service, not a timeout."
            }
            return [pscustomobject]@{
                Reached = $seen; Ok = $false; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls; Error = $msg
            }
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

function Wait-StatusChangeAfterModify {
    <#
        OBSERVE, do not judge: after a case's last MODIFY has gone out, watch
        CUR_OPTLSTAT_ID for up to $Settings.AfterModifyObserveSeconds and
        report where the load ended up. Stops early the moment the status is
        no longer $RequiredStatus (the interesting event), otherwise reports
        it held for the whole window.

        This exists because the first live runs (2026-09-03) showed the
        status REGRESSING after the MODIFY - TENDERED went back to PLANNED,
        TENDER_ACCEPTED back to TENDERED. Whether that is expected TMS
        behaviour is the owner's call; the harness's job is to record it per
        case, verbatim, next to the status it had pushed to.

        Returns { Observed; Changed; Ok; ElapsedMs; Polls; Error }. Ok is
        "the read worked", not "the status held" - Changed carries that.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $ShipmentNumber,
        [Parameter(Mandatory = $true)][string] $RequiredStatus,
        [Parameter(Mandatory = $true)] $Settings,
        [scriptblock] $StatusReader,
        [scriptblock] $Sleeper
    )
    $required = $RequiredStatus.Trim().ToUpper()
    if (-not $StatusReader) {
        return [pscustomobject]@{ Observed = 'UNVERIFIED'; Changed = $false; Ok = $false; ElapsedMs = 0; Polls = 0
                                  Error = "no load database status reader - the status after the MODIFY cannot be read" }
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $windowMs = [double]$Settings.AfterModifyObserveSeconds * 1000
    $polls = 0
    $seen = ''
    while ($true) {
        $polls++
        try { $raw = [string](& $StatusReader $ShipmentNumber) }
        catch {
            $sw.Stop()
            return [pscustomobject]@{ Observed = 'UNVERIFIED'; Changed = $false; Ok = $false; ElapsedMs = [int]$sw.ElapsedMilliseconds
                                      Polls = $polls; Error = "status read failed after the MODIFY (poll $polls): $($_.Exception.Message)" }
        }
        if ($raw -match '^\s*\d+\s*$') { $seen = ConvertFrom-StatusId -Settings $Settings -StatusId $raw }
        elseif ($raw.Trim() -eq '') { $seen = 'NOT FOUND' }
        else { $seen = $raw.Trim().ToUpper() }

        if ($seen -ne $required) {
            $sw.Stop()
            return [pscustomobject]@{ Observed = $seen; Changed = $true; Ok = $true; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls; Error = '' }
        }
        if ($sw.Elapsed.TotalMilliseconds -ge $windowMs) {
            $sw.Stop()
            return [pscustomobject]@{ Observed = $seen; Changed = $false; Ok = $true; ElapsedMs = [int]$sw.ElapsedMilliseconds; Polls = $polls; Error = '' }
        }
        if ($Sleeper) { & $Sleeper $Settings.PollIntervalSeconds } else { Start-Sleep -Seconds $Settings.PollIntervalSeconds }
    }
}

function Get-StatusIdEntry {
    # One statusIdMap row by CUR_OPTLSTAT_ID, or $null.
    param($Settings, $StatusId)
    $id = "$StatusId".Trim()
    if ($id -eq '') { return $null }
    $map = $Settings.StatusIdMap
    if (-not $map) { return $null }
    $p = $map.PSObject.Properties[$id]
    if (-not $p -or -not $p.Value) { return $null }
    return $p.Value
}

function ConvertFrom-StatusId {
    # CUR_OPTLSTAT_ID -> operational status NAME. The map is confirmed
    # (2026-08-28) and covers all thirteen values, not just the four this
    # harness can set: a poll has to be able to name whatever it finds. An id
    # outside the map is still reported as UNMAPPED rather than guessed at.
    param($Settings, $StatusId)
    $id = "$StatusId".Trim()
    if ($id -eq '') { return '' }
    $e = Get-StatusIdEntry -Settings $Settings -StatusId $id
    if ($e) { return ([string]$e.name).ToUpper() }
    return "UNMAPPED($id)"
}

function ConvertTo-StatusId {
    # Operational status name -> CUR_OPTLSTAT_ID, for building a poll's
    # comparison without hard-coding numbers anywhere.
    param($Settings, [string]$StatusName)
    $n = ([string]$StatusName).Trim().ToUpper()
    if ($n -eq '') { return '' }
    $map = $Settings.StatusIdMap
    if ($map) {
        foreach ($p in $map.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ($p.Value -and ([string]$p.Value.name).ToUpper() -eq $n) { return $p.Name }
        }
    }
    return ''
}

function Get-SettableStatuses {
    # The statuses this harness can actually drive a load to, read from the
    # map's own 'settable' flag rather than restated in code.
    param($Settings)
    $out = @()
    $map = $Settings.StatusIdMap
    if ($map) {
        foreach ($p in $map.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ($p.Value -and $p.Value.settable) { $out += ([string]$p.Value.name).ToUpper() }
        }
    }
    if ($out.Count -eq 0) { return (Get-HarnessOperationalStatuses) }
    return @($out | Sort-Object)
}

function Get-StatusDescription {
    # "TENDER_REJECTED (315, LL TNDR REJ - Tender Rejected)" - what a failure
    # message should say, so an operator does not have to look the code up.
    param($Settings, [string]$StatusName)
    $id = ConvertTo-StatusId -Settings $Settings -StatusName $StatusName
    if (-not $id) { return $StatusName }
    $e = Get-StatusIdEntry -Settings $Settings -StatusId $id
    if (-not $e) { return $StatusName }
    return ('{0} ({1}, {2} - {3})' -f ([string]$e.name).ToUpper(), $id, $e.code, $e.description)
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
        [scriptblock] $CarrierReader,
        [scriptblock] $HttpInvoker,
        [scriptblock] $Logger,
        [scriptblock] $Sleeper,
        $Config,
        # VERIFY ONLY (2026-10-06): no call at all, whatever the target - the
        # load must ALREADY be at $TargetStatus after its ADD. The non-SSM
        # families (WRS / WMS) land at OPEN by themselves and are never
        # pushed; this walks the PLANNED path (resolve the load id, read the
        # status, fail by name if it is anywhere else) for that status.
        [switch] $VerifyOnly,
        # Where the load STARTS - the family's addLandsAt (2026-10-08). SSM
        # lands at PLANNED (the default, nothing moved); WRS / WMS land at
        # OPEN and climb OPEN -> PLANNED (setLoadToPlanned) -> TENDERED ->
        # TENDER_ACCEPTED. The target equal to the start needs no call.
        [string] $FromStatus = 'PLANNED',
        # A carrier to accept with ONLY when the load has none once it is
        # PLANNED (owner, 2026-10-30, the two-stop DD rows re-planned from
        # OPEN: "keep carrier code as wenl" - only when TMS left no carrier).
        # Unlike -CarrierCode it is not stated: the load's own CARR_CD is
        # read first and wins whenever it is there; the fallback is used only
        # for a load the planning step left carrier-less, and the Note says
        # so. Blank (the default) keeps the rule that a carrier-less load is
        # never tendered.
        [string] $FallbackCarrierCode = ''
    )
    $target = $TargetStatus.Trim().ToUpper()
    $from = ([string]$FromStatus).Trim().ToUpper()
    if ($from -eq '') { $from = 'PLANNED' }
    $result = [pscustomobject]@{
        ShipmentNumber = $ShipmentNumber
        RequiredStatus = $target
        StatusReached  = ''
        SystemLoadId   = $SystemLoadId
        Ok             = $false
        ElapsedMs      = 0
        Calls          = @()
        Error          = ''
        Note           = ''      # what happened that was NOT a failure (auto-accept, step skipped)
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $plan = $null
    try { $plan = @(Get-StatusTransitionPlan -TargetStatus $target -FromStatus $from) }
    catch { $sw.Stop(); $result.Error = "$($_.Exception.Message)"; $result.ElapsedMs = [int]$sw.ElapsedMilliseconds; return $result }
    if ($VerifyOnly) {
        $plan = @()
        if ($StatusReader) { $result.Note = "verify only - the ADD lands this family at $target, nothing is called" }
    }

    # PLANNED: no API call at all - a shipment lands there after its ADD. It
    # is still VERIFIED though: "no call needed" is not the same as "assume it
    # worked", and a shipment that is not at 305 after its ADD is exactly the
    # kind of thing this run exists to catch. The load id is resolved here
    # too (2026-09-03: the owner saw it blank for every PLANNED case) - it is
    # the proof the ADD created a load, and the regression CSV needs it.
    if ($plan.Count -eq 0) {
        if ($StatusReader) {
            if (-not $result.SystemLoadId -and $LoadIdReader) {
                try { $result.SystemLoadId = Get-SystemLoadId -ShipmentNumber $ShipmentNumber -LoadIdReader $LoadIdReader `
                                                -Config $Config -Settings $Settings -Sleeper $Sleeper }
                catch {
                    $sw.Stop()
                    $result.Error = "$($_.Exception.Message)"
                    $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
                    return $result
                }
            }
            $v = Wait-ShipmentStatus -ShipmentNumber $ShipmentNumber -TargetStatus $target `
                    -Settings $Settings -StatusReader $StatusReader -Sleeper $Sleeper
            $sw.Stop()
            $result.StatusReached = $v.Reached
            $result.Ok = $v.Ok
            $result.Error = $v.Error
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
        # With nothing able to read the status, say so rather than claiming a
        # pass off the back of a call that was never made.
        $sw.Stop()
        $result.StatusReached = 'UNVERIFIED'
        $result.Ok = $false
        $result.Error = ("shipment ${ShipmentNumber} should already be $target after its ADD, but the status " +
                         "cannot be read (no load database status reader - config.json loadDatabase). Reporting " +
                         "UNVERIFIED rather than assuming it landed.")
        $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
        return $result
    }

    if (-not $result.SystemLoadId) {
        try { $result.SystemLoadId = Get-SystemLoadId -ShipmentNumber $ShipmentNumber -LoadIdReader $LoadIdReader `
                                        -Config $Config -Settings $Settings -Sleeper $Sleeper }
        catch {
            $sw.Stop()
            $result.Error = "$($_.Exception.Message)"
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
    }

    # The status each operation is expected to land on, and the one it is
    # coming FROM. The "from" is what a poll treats as "not there yet";
    # anything else that is not the target is a hard failure named on the
    # spot rather than a silent wait to timeout.
    $stepStatus = @{
        'setLoadToPlanned'        = 'PLANNED'
        'processTender'           = 'TENDERED'
        'processTenderAccept'     = 'TENDER_ACCEPTED'
        'ProcessLoadReturnToOpen' = 'OPEN'
    }

    # Resolve the carrier UP FRONT, before the first call, whenever this walk
    # ends in an accept.
    #
    # The carrier is already on the load from PLANNED onward and does not
    # change through tender or accept - the value read now is the value the
    # accept would use. Reading it early costs nothing and buys the thing that
    # matters: if the load has no carrier we find out BEFORE tendering, rather
    # than tendering successfully and then failing the accept, which would
    # strand the load in TENDERED with no way back.
    #
    # A walk that STARTS at OPEN (a WRS / WMS load, 2026-10-08) has no
    # carrier to read yet - the owner's own OPEN loads carry none - so there
    # the read happens right after the setLoadToPlanned step has been
    # verified and BEFORE the tender: the same rule (no carrier, no tender),
    # one rung later. $resolveWalkCarrier is that read: a plain scriptblock
    # run with & (a child scope that reads this one), answering Carrier or
    # Error - no closure, no shared state.
    $resolvedCarrier = $CarrierCode
    $carrierNeeded = [bool]($plan -contains 'processTenderAccept')
    $carrierDone = -not $carrierNeeded
    # A STATED carrier (-CarrierCode: the operator's, or a family's
    # config.families.<name>.statusApi.carrierCode - WMS NFIL, owner
    # 2026-10-08) is used as given and never read from the load; the
    # result says so, so the report shows where the carrier came from.
    if ($carrierNeeded -and "$CarrierCode".Trim() -ne '') {
        $resolvedCarrier = "$CarrierCode".Trim()
        $carrierDone = $true
        $result.Note = "carrier $resolvedCarrier stated by the caller (not read from the load)"
    }
    $fallbackCarrier = "$FallbackCarrierCode".Trim()
    $resolveWalkCarrier = {
        try {
            $c = Resolve-CarrierCode -SystemLoadId $result.SystemLoadId `
                     -ShipmentNumber $ShipmentNumber -CarrierCode $CarrierCode `
                     -CarrierReader $CarrierReader
            return [pscustomobject]@{ Carrier = [string]$c; Error = ''; Fallback = $false }
        } catch {
            # The load has no carrier (or the lookup failed). With a fallback
            # given, THAT is the carrier - said in the Note, never silently.
            if ($fallbackCarrier -and $CarrierReader) {
                return [pscustomobject]@{ Carrier = $fallbackCarrier; Error = ''; Fallback = $true }
            }
            return [pscustomobject]@{ Carrier = ''; Error = "$($_.Exception.Message)"; Fallback = $false }
        }
    }
    $noteFallback = {
        param($cr)
        if ($cr.Fallback) {
            $n = "carrier $($cr.Carrier) is the FALLBACK the caller gave - the load had no carrier of its own at $($ladder[$reachedIdx]) (owner, 2026-10-30)"
            if ($result.Note) { $result.Note = "$($result.Note); $n" } else { $result.Note = $n }
        }
    }
    if ($carrierNeeded -and -not $carrierDone -and $plan[0] -ne 'setLoadToPlanned') {
        $cr = & $resolveWalkCarrier
        if ($cr.Error) {
            $sw.Stop()
            $result.Error = ("$($cr.Error)  Nothing was sent - the tender was held back rather than " +
                             "leaving the load stranded in TENDERED with no carrier to accept with.")
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
        $resolvedCarrier = $cr.Carrier
        $carrierDone = $true
        $upFrontFallback = $cr
    } else { $upFrontFallback = $null }

    # The ladder a load climbs: PLANNED -> TENDERED -> TENDER_ACCEPTED for a
    # tender walk (PLANNED -> OPEN for return-to-open; OPEN -> PLANNED ->
    # TENDERED -> TENDER_ACCEPTED for a load whose ADD landed at OPEN). It is
    # the FULL chain, not just the steps this target needs, because a load
    # can be further up it than a step expects. Live run 2026-09-07: on some
    # lanes the carrier accepts the tender the moment it is offered, so
    # processTender lands the load on TENDER_ACCEPTED, not TENDERED. That is
    # the service doing the next step for us, not a failure - so: a step
    # whose status has already been passed is skipped, a load already at the
    # target is done, and a load carried PAST the target (TENDERED wanted,
    # 320 found) is failed BY NAME, because that target is not attainable on
    # that load. The same ladder makes a re-push after -Resume idempotent: a
    # load already at its target gets no call at all.
    $ladder = @($from)
    foreach ($op in $plan) { $ladder += $stepStatus[$op] }
    if (($plan -contains 'processTender') -and ($ladder -notcontains 'TENDER_ACCEPTED')) { $ladder += 'TENDER_ACCEPTED' }
    $targetIdx = [array]::IndexOf($ladder, $target)

    # Where is the load right now?
    $reachedIdx = 0
    if ($upFrontFallback) { & $noteFallback $upFrontFallback }
    if ($StatusReader) {
        $seenNow = ''
        try {
            $raw = [string](& $StatusReader $ShipmentNumber)
            if ($raw -match '^\s*\d+\s*$') { $seenNow = ConvertFrom-StatusId -Settings $Settings -StatusId $raw }
            else { $seenNow = $raw.Trim().ToUpper() }
        } catch { $seenNow = '' }     # the walk's own verification reports a broken reader
        $idx = [array]::IndexOf($ladder, $seenNow)
        if ($idx -gt 0) { $reachedIdx = $idx }
        # A load that is OFF this walk's ladder (OPEN when a tender is wanted;
        # TENDERED when a return-to-open is; any read-only status) is failed
        # BY NAME here, before any call. run-20261005-193738: five DD loads
        # that TMS had dropped to OPEN after their second stop were tendered
        # anyway and reported "reached OPEN instead of TENDERED" - true, but
        # the wrong story. The status is reported, never corrected (the
        # statusIdMap rule); re-planning an OPEN load is a decision for the
        # owner, not something a push does on its own.
        if ($idx -lt 0 -and $seenNow) {
            $sw.Stop()
            $result.StatusReached = $seenNow
            $result.Error = ("shipment $ShipmentNumber was already at $seenNow before any call - not on the " +
                             "$($ladder -join ' -> ') ladder, so $target cannot be reached from there by " +
                             "$($plan -join ' then '). Nothing sent. TMS moved the load there after its ADD " +
                             "(or its setup message); see 'after ADD' and the load facts for this case.")
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
    }

    $calls = @()
    $overshot = $false
    if ($reachedIdx -eq $targetIdx) {
        $result.Note = "already at $target before any call - nothing sent"
    } elseif ($reachedIdx -gt $targetIdx) {
        $overshot = $true
    } else {
        for ($si = 0; $si -lt $plan.Count; $si++) {
            $op = $plan[$si]
            $want = $stepStatus[$op]
            $wantIdx = [array]::IndexOf($ladder, $want)
            if ($wantIdx -le $reachedIdx) {
                $result.Note = "$op skipped - the load was already at $($ladder[$reachedIdx])"
                continue
            }

            # A walk from OPEN reads the carrier here - the load is PLANNED
            # now (set by the step before, or found there) and the tender is
            # next. No carrier: the tender is held back, exactly as the
            # up-front read holds it back on an SSM load.
            if ($carrierNeeded -and -not $carrierDone -and $op -ne 'setLoadToPlanned') {
                $cr = & $resolveWalkCarrier
                if ($cr.Error) {
                    $sw.Stop()
                    $result.Calls = $calls
                    $sofar = 'Nothing was sent'
                    if ($calls.Count -gt 0) { $sofar = "The load was set to $($ladder[$reachedIdx]) and nothing more was sent" }
                    $result.StatusReached = $ladder[$reachedIdx]
                    $result.Error = ("$($cr.Error)  $sofar - the tender was held back rather than " +
                                     "leaving the load stranded in TENDERED with no carrier to accept with.")
                    $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
                    return $result
                }
                $resolvedCarrier = $cr.Carrier
                $carrierDone = $true
                & $noteFallback $cr
            }

            # $resolvedCarrier was read before the first tender, so the accept
            # reuses that value rather than hitting the database a second time.
            $call = Invoke-StatusApiOperation -Operation $op -SystemLoadId $result.SystemLoadId `
                        -Settings $Settings -ShipmentNumber $ShipmentNumber -SystemPlanId $SystemPlanId `
                        -CarrierCode $resolvedCarrier -Token $Token -HttpInvoker $HttpInvoker `
                        -CarrierReader $CarrierReader -Logger $Logger -Config $Config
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
            $v = Wait-ShipmentStatus -ShipmentNumber $ShipmentNumber -TargetStatus $want `
                    -Settings $Settings -StatusReader $StatusReader -Sleeper $Sleeper `
                    -WaitingStatuses @($ladder[$reachedIdx])
            $result.StatusReached = $v.Reached
            if ($v.Ok) {
                $reachedIdx = $wantIdx
                if ($reachedIdx -eq $targetIdx) { break }
                continue
            }

            # Not where this step expected - but further UP the ladder?
            $seenIdx = [array]::IndexOf($ladder, [string]$v.Reached)
            if ($seenIdx -gt $wantIdx) {
                $reachedIdx = $seenIdx
                $desc = Get-StatusDescription -Settings $Settings -StatusName ([string]$v.Reached)
                $result.Note = "$op took the load straight to $desc - the carrier accepted the tender automatically"
                if ($reachedIdx -eq $targetIdx) { break }
                if ($reachedIdx -gt $targetIdx) { $overshot = $true; break }
                continue
            }
            $sw.Stop()
            $result.Calls = $calls
            $result.Error = $v.Error
            $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
            return $result
        }
    }

    $sw.Stop()
    $result.Calls = $calls
    $result.ElapsedMs = [int]$sw.ElapsedMilliseconds
    if ($overshot) {
        $seen = $ladder[$reachedIdx]
        $desc = Get-StatusDescription -Settings $Settings -StatusName $seen
        $result.StatusReached = $seen
        $result.Error = ("shipment ${ShipmentNumber} is at $desc, PAST the required $target - the carrier on this " +
                         "load accepts tenders automatically, so $target cannot be held here. Run this scenario at " +
                         "$seen instead, or narrow its applicable_statuses.")
        return $result
    }
    if ($reachedIdx -eq $targetIdx) {
        $result.StatusReached = $target
        $result.Ok = $true
        return $result
    }
    $result.StatusReached = $ladder[$reachedIdx]
    $result.Error = "shipment ${ShipmentNumber} ended at $($ladder[$reachedIdx]) rather than $target"
    return $result
}
