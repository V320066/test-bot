# The operational status API client (lib/StatusApi.Common.ps1).
#
# Every test here runs with a MOCKED HTTP layer and a mocked DB reader, so the
# transition sequencing, fault handling, retry policy and skip-on-unreachable
# logic are all provable with no network and no database. Nothing in this file
# opens a socket.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

$script:Cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
# The queue carrying the Azure profile AZURE_TMS today and the other WM-side
# queue (routing.queueProfiles, 2026-10-13: the two get interchanged on the
# queue manager, so nothing below pins WHICH one by name - see Get-AzureQueuePair).
$script:AzureQueue = (Get-AzureQueuePair).Azure
$script:OtherQueue = (Get-AzureQueuePair).Other
$script:Set = Get-StatusApiSettings -Config $script:Cfg
# Retries with no real waiting.
$script:NoSleep = { param($Seconds) }

function New-Responder {
    <#
        Builds an -HttpInvoker that replays a queue of canned responses and
        records the bodies it was called with. Pass @{ Code = 200; Body = '' }
        entries; the last one repeats once the queue runs dry.
    #>
    param([object[]]$Responses)
    $state = [pscustomobject]@{ Calls = @(); Index = 0; Responses = @($Responses) }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Calls += [pscustomobject]@{ Url = $Url; Body = $Body; TimeoutSec = $TimeoutSec }
        $i = $state.Index
        if ($i -ge $state.Responses.Count) { $i = $state.Responses.Count - 1 }
        $state.Index++
        $r = $state.Responses[$i]
        return [pscustomobject]@{
            StatusCode = [int]$r.Code
            Body       = [string]$r.Body
            Transport  = [string]$(if ($r.ContainsKey('Transport')) { $r.Transport } else { '' })
        }
    }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $invoker; State = $state }
}

$script:OkBody = '<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"><soap:Body><ns0:processTenderResponse/></soap:Body></soap:Envelope>'
$script:FaultBody = '<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/"><soapenv:Body><soapenv:Fault><faultcode>soapenv:Server.userException</faultcode><faultstring>java.lang.RuntimeException: load 23354896 is not in a tenderable state</faultstring></soapenv:Fault></soapenv:Body></soapenv:Envelope>'

# ---------------------------------------------------------------- transitions
It 'the transition map is exactly the documented one' {
    Assert-Equal 0 (@(Get-StatusTransitionPlan -TargetStatus 'PLANNED')).Count 'PLANNED makes no calls at all'
    Assert-Equal 'ProcessLoadReturnToOpen' ((Get-StatusTransitionPlan -TargetStatus 'OPEN') -join ';')
    Assert-Equal 'processTender' ((Get-StatusTransitionPlan -TargetStatus 'TENDERED') -join ';')
    # The one that is easy to get wrong: there is NO direct PLANNED ->
    # TENDER_ACCEPTED path, it is always two calls in this order.
    Assert-Equal 'processTender;processTenderAccept' ((Get-StatusTransitionPlan -TargetStatus 'TENDER_ACCEPTED') -join ';')
    Assert-Equal 'processTender' ((Get-StatusTransitionPlan -TargetStatus 'tendered') -join ';') 'case-insensitive'
    Assert-Throws { Get-StatusTransitionPlan -TargetStatus 'SHIPPED' } 'unknown target status'
    # From OPEN (a WRS / WMS load, 2026-10-08: "i want all status"): one rung lower, setLoadToPlanned first.
    Assert-Equal 0 (@(Get-StatusTransitionPlan -TargetStatus 'OPEN' -FromStatus 'OPEN')).Count 'OPEN from OPEN makes no calls'
    Assert-Equal 'setLoadToPlanned' ((Get-StatusTransitionPlan -TargetStatus 'PLANNED' -FromStatus 'OPEN') -join ';')
    Assert-Equal 'setLoadToPlanned;processTender' ((Get-StatusTransitionPlan -TargetStatus 'TENDERED' -FromStatus 'open') -join ';')
    Assert-Equal 'setLoadToPlanned;processTender;processTenderAccept' ((Get-StatusTransitionPlan -TargetStatus 'TENDER_ACCEPTED' -FromStatus 'OPEN') -join ';')
    Assert-Equal 'processTender' ((Get-StatusTransitionPlan -TargetStatus 'TENDERED' -FromStatus '') -join ';') 'blank from = PLANNED, the SSM map'
    Assert-Equal 'processTender' ((Get-StatusTransitionPlan -TargetStatus 'TENDERED' -FromStatus 'PLANNED') -join ';')
    Assert-Throws { Get-StatusTransitionPlan -TargetStatus 'TENDERED' -FromStatus 'TENDERED' } 'no transition map starts at'
}

# ---------------------------------------------------------------- envelopes
It 'each envelope reproduces the contract, substituting only the marked values' {
    $t = New-StatusApiEnvelope -Operation 'processTender' -SystemLoadId '23354896'
    Assert-Match $t '<ns0:processTender xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $t '<ns0:OperationName>processTender</ns0:OperationName>'
    Assert-Match $t '<ns0:SystemLoadID>23354896</ns0:SystemLoadID>'
    Assert-Match $t '<soap:Envelope xmlns:soap="http://www\.w3\.org/2003/05/soap-envelope">' 'SOAP 1.2 envelope namespace'
    Assert-Match $t '<soap:Header />' 'self-closing header with the space, as written'

    # A carrier is always a RESOLVED value now - there is no default - so the
    # fixture states one rather than relying on config.
    $a = New-StatusApiEnvelope -Operation 'processTenderAccept' -SystemLoadId '23354896' -CarrierCode 'ABCD' -TenderAcceptedBy 'Test'
    Assert-Match $a '<ns0:CarrierCode>ABCD</ns0:CarrierCode>'
    Assert-Match $a '<ns0:TenderAcceptedBy>Test</ns0:TenderAcceptedBy>'

    # The leading capital P on BOTH the element and the OperationName - it
    # differs from the other two operations and is easy to "tidy" away.
    $o = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23354896' -SystemPlanId '9999'
    Assert-Match $o '<ns0:ProcessLoadReturnToOpen xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $o '<ns0:OperationName>ProcessLoadReturnToOpen</ns0:OperationName>'
    Assert-True ($o.IndexOf('<ns0:processLoadReturnToOpen') -lt 0) 'no lower-case p variant'
    Assert-Match $o '<ns0:LoadPlan>'
    Assert-Match $o '<ns0:SystemPlanID>9999</ns0:SystemPlanID>' 'the plan id constant'
}

It 'SystemPlanID is the constant 9999 and never falls back to the load id' {
    # The earlier HTTP 500 on ProcessLoadReturnToOpen almost certainly came
    # from sending SystemPlanID = SystemLoadID. Falling back to the load id
    # would silently reproduce it, so the builder refuses instead.
    Assert-Equal '9999' ([string]$script:Set.SystemPlanId) 'config carries the constant'
    Assert-Throws {
        New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23354896'
    } 'needs SystemPlanID'
    Assert-Throws {
        New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23354896'
    } 'does NOT fall back to the load id'

    # Through the real call path the constant is picked up from settings.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $null = Invoke-ProcessLoadReturnToOpen -SystemLoadId '23354896' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-Match $r.State.Calls[0].Body '<ns0:SystemPlanID>9999</ns0:SystemPlanID>'
    Assert-True ($r.State.Calls[0].Body -notmatch '<ns0:SystemPlanID>23354896</ns0:SystemPlanID>') 'plan id is not the load id'
}

# ---------------------------------------------------------------- carrier
It 'there is no default carrier anywhere - not in config, not in code' {
    # We never assign carriers; the carrier is already on the load by the time
    # it is tendered. A hardcoded one risks accepting against the WRONG
    # carrier, which is worse than failing to accept at all.
    Assert-True ($null -eq $script:Set.PSObject.Properties['CarrierCode']) 'settings expose no CarrierCode default'
    $rawCfg = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'config.json'))
    Assert-True ($rawCfg -notmatch '"carrierCode"\s*:\s*"WENL"') 'WENL is gone from config'
    $lib = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'))
    Assert-True ($lib -notmatch "'WENL'") 'WENL is gone from the library'
}

It 'the carrier is read from the load, and an unresolvable one fails the transition' {
    $reader = { param($LoadId) return 'ABCD' }
    Assert-Equal 'ABCD' (Resolve-CarrierCode -SystemLoadId '23354896' -CarrierReader $reader)

    # An explicit value is a stated override, not a default, so it wins.
    Assert-Equal 'ZZZZ' (Resolve-CarrierCode -SystemLoadId '23354896' -CarrierCode 'ZZZZ' -CarrierReader $reader)

    # No reader and no override: name the missing grant, do not invent one.
    Assert-Throws { Resolve-CarrierCode -SystemLoadId '23354896' -ShipmentNumber '10000001' } 'no default carrier by design'
    Assert-Throws { Resolve-CarrierCode -SystemLoadId '23354896' -ShipmentNumber '10000001' } '10000001'

    # A load whose carrier column is null must fail, never fall back.
    $nullReader = { param($LoadId) return '' }
    Assert-Throws {
        Resolve-CarrierCode -SystemLoadId '23354896' -ShipmentNumber '10000001' -CarrierReader $nullReader
    } 'no carrier on load 23354896'
    Assert-Throws {
        Resolve-CarrierCode -SystemLoadId '23354896' -ShipmentNumber '10000001' -CarrierReader $nullReader
    } 'will not invent one'
}

It 'only processTenderAccept pays for a carrier lookup' {
    # A tender or a return-to-open must not fail just because the carrier is
    # unreadable - neither call carries one.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $t = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-True $t.Ok 'processTender needs no carrier'
    $o = Invoke-ProcessLoadReturnToOpen -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-True $o.Ok 'ProcessLoadReturnToOpen needs no carrier'
}

It 'the resolved carrier reaches the accept envelope' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $reader = { param($LoadId) return 'ABCD' }
    $null = Invoke-ProcessTenderAccept -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker -CarrierReader $reader
    Assert-Match $r.State.Calls[0].Body '<ns0:CarrierCode>ABCD</ns0:CarrierCode>'
}

# ---------------------------------------------------------------- faults
It 'a SOAP fault is detected on HTTP 200 too - a 200 is not proof of success' {
    Assert-Equal '' (Get-SoapFaultText -Body $script:OkBody) 'a clean response is not a fault'
    Assert-True ((Get-SoapFaultText -Body $script:FaultBody) -ne '') 'soapenv:Fault recognised'
    # Namespace-agnostic: a fault under a different prefix still counts.
    Assert-True ((Get-SoapFaultText -Body '<env:Fault><faultstring>x</faultstring></env:Fault>') -ne '') 'any prefix'
    Assert-True ((Get-SoapFaultText -Body '<Fault>bare</Fault>') -ne '') 'no prefix'

    $r = New-Responder @(@{ Code = 200; Body = $script:FaultBody })
    $res = Invoke-ProcessTender -SystemLoadId '23354896' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-True (-not $res.Ok) 'HTTP 200 carrying a fault is a failure'
    Assert-Equal 200 $res.StatusCode
}

It 'the full fault body reaches the caller verbatim, never summarised' {
    $r = New-Responder @(@{ Code = 500; Body = $script:FaultBody })
    $res = Invoke-ProcessTender -SystemLoadId '23354896' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-True (-not $res.Ok)
    Assert-Equal $script:FaultBody $res.Error 'the error IS the fault body, byte for byte'
    Assert-True ($res.Error.IndexOf('not in a tenderable state') -ge 0) 'the diagnostic survives'
}

# ---------------------------------------------------------------- retry
It 'a userException is never retried - understood and rejected is not transient' {
    $r = New-Responder @(@{ Code = 500; Body = $script:FaultBody })
    $res = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-Equal 1 $r.State.Calls.Count 'exactly one attempt for a userException'
    Assert-True $res.IsUserException
    Assert-Equal 1 $res.Attempt
}

It 'a 5xx without a userException retries with backoff, up to maxAttempts' {
    $plain500 = '<html>502 Bad Gateway</html>'
    $r = New-Responder @(@{ Code = 502; Body = $plain500 })
    $res = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-Equal $script:Set.MaxAttempts $r.State.Calls.Count 'retried to the configured limit'
    Assert-True (-not $res.Ok)
}

It 'a connection failure (no status code) is transient, and a later success wins' {
    $r = New-Responder @(
        @{ Code = 0; Body = ''; Transport = 'Unable to connect to the remote server' },
        @{ Code = 200; Body = $script:OkBody })
    $res = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-Equal 2 $r.State.Calls.Count 'retried once, then succeeded'
    Assert-True $res.Ok
    Assert-Equal 2 $res.Attempt
}

It 'a 4xx is not retried - the request itself is wrong' {
    $r = New-Responder @(@{ Code = 401; Body = 'Unauthorized' })
    $res = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $r.Invoker
    Assert-Equal 1 $r.State.Calls.Count
    Assert-True (-not $res.Ok)
}

# ---------------------------------------------------------------- logging
It 'every attempt is logged, and the Authorization header never is' {
    $logged = @()
    $logger = { param($Entry) $script:LoggedEntries += $Entry }
    $script:LoggedEntries = @()
    $r = New-Responder @(@{ Code = 500; Body = 'boom' }, @{ Code = 200; Body = $script:OkBody })
    $null = Invoke-ProcessTender -SystemLoadId '23354896' -Settings $script:Set -ShipmentNumber '10000001' `
                -HttpInvoker $r.Invoker -Logger $logger
    Assert-Equal 2 $script:LoggedEntries.Count 'one log entry per attempt, including the failed one'
    $e = $script:LoggedEntries[0]
    foreach ($f in @('Operation', 'ShipmentNumber', 'SystemLoadId', 'StatusCode', 'ElapsedMs', 'Error')) {
        Assert-True ($null -ne $e.PSObject.Properties[$f]) "log entry carries $f"
    }
    Assert-Equal '10000001' $e.ShipmentNumber
    Assert-Equal '23354896' $e.SystemLoadId
    # No log entry, and no request body, may carry the token.
    foreach ($entry in $script:LoggedEntries) {
        $dump = ($entry | Out-String)
        Assert-True ($dump -notmatch '(?i)authorization') 'no Authorization in a log entry'
        Assert-True ($dump -notmatch '(?i)\bBasic\s+[A-Za-z0-9+/=]{8,}') 'no Basic token in a log entry'
    }
    foreach ($c in $r.State.Calls) {
        Assert-True ($c.Body -notmatch '(?i)authorization') 'the request body carries no credential'
    }
}

# ---------------------------------------------------------------- load id
It 'a missing load id is reported as an ADD failure, not an API failure' {
    $none = { param($Ship) return @() }
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' -LoadIdReader $none } 'the ADD did not process'
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' -LoadIdReader $none } '10000001'
}

It 'more than one load id is ambiguous and refuses to guess' {
    $two = { param($Ship) return @('23354896', '23354897') }
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' -LoadIdReader $two } 'ambiguous'
}

It 'with no reader at all the failure names the missing load database, not a bad query' {
    # The lookup lives in the TMS load database (config.loadDatabase). With
    # no reader built from it, failing with a clear cause beats emitting a
    # query that dies with ORA-00942 mid-run.
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' } 'no load database reader is configured'
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' } 'Probe-LoadDb'
}

It 'one load id resolves cleanly' {
    $one = { param($Ship) return @('23354896') }
    Assert-Equal '23354896' (Get-SystemLoadId -ShipmentNumber '10000001' -LoadIdReader $one)
}

# ---------------------------------------------------------------- verify
It 'verification polls the database and never trusts the HTTP response alone' {
    # Third poll is the one that flips - proving it really polls rather than
    # sleeping once and hoping.
    $script:PollCount = 0
    $reader = { param($Ship) $script:PollCount++; if ($script:PollCount -ge 3) { return 'TENDERED' }; return 'PLANNED' }
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
            -StatusReader $reader -Sleeper $script:NoSleep -WaitingStatuses @('PLANNED')
    Assert-True $v.Ok
    Assert-Equal 'TENDERED' $v.Reached
    Assert-Equal 3 $v.Polls 'polled until the status actually changed'
}

It 'a poll decodes a raw CUR_OPTLSTAT_ID as readily as a name' {
    # The reader may hand back the raw column value; 310 is TENDERED.
    $reader = { param($Ship) return '310' }
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
            -StatusReader $reader -Sleeper $script:NoSleep -WaitingStatuses @('PLANNED')
    Assert-True $v.Ok 'raw 310 decodes to TENDERED'
}

It 'verification times out rather than passing on a status that never arrived' {
    $stuck = { param($Ship) return 'PLANNED' }
    $fast = Get-StatusApiSettings -Config $script:Cfg
    $fast.VerifyTimeoutSeconds = 0     # deadline already passed: exactly one poll
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $fast `
            -StatusReader $stuck -Sleeper $script:NoSleep -WaitingStatuses @('PLANNED')
    Assert-True (-not $v.Ok)
    Assert-Equal 'PLANNED' $v.Reached 'reports what it actually saw'
    Assert-Match $v.Error 'did not reach TENDERED'
}

It 'a tender rejection reads as a rejection, not as a generic timeout' {
    # 315 is a plausible outcome of processTender. Waiting it out to a timeout
    # would report "did not reach TENDERED", which hides what actually
    # happened and wastes the whole verify window doing it.
    $rejected = { param($Ship) return '315' }
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
            -StatusReader $rejected -Sleeper $script:NoSleep -WaitingStatuses @('PLANNED')
    Assert-True (-not $v.Ok)
    Assert-Equal 'TENDER_REJECTED' $v.Reached
    Assert-Equal 1 $v.Polls 'fails on the first poll rather than waiting out the timeout'
    Assert-Match $v.Error 'TENDER REJECTED'
    Assert-Match $v.Error 'not a timeout'
    Assert-Match $v.Error '315' 'the id is named too, so nobody has to look it up'
}

It 'a load in any other status is reported by name and the case fails' {
    # "Report it by name and fail the case - do not attempt to correct it."
    foreach ($pair in @(@('335', 'IN_TRANSIT'), @('355', 'CANCELLED'), @('360', 'DELETED'))) {
        $reader = [scriptblock]::Create("param(`$Ship) return '$($pair[0])'")
        $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -StatusReader $reader -Sleeper $script:NoSleep -WaitingStatuses @('PLANNED')
        Assert-True (-not $v.Ok) "$($pair[1]) must fail the case"
        Assert-Equal $pair[1] $v.Reached
        Assert-Match $v.Error ([regex]::Escape($pair[1]))
        Assert-Equal 1 $v.Polls 'no point polling on - nothing is going to move it back'
    }
}

It 'with no status reader the result is UNVERIFIED, never a silent pass' {
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set
    Assert-True (-not $v.Ok) 'unverifiable is not success'
    Assert-Equal 'UNVERIFIED' $v.Reached
    Assert-Match $v.Error 'not proof of success'
}

It 'the confirmed status map decodes every value, not just the settable ones' {
    # The harness has to be able to name whatever status a load turns up in.
    $expected = @{
        '300' = 'OPEN';            '305' = 'PLANNED';    '310' = 'TENDERED'
        '315' = 'TENDER_REJECTED'; '320' = 'TENDER_ACCEPTED'
        '325' = 'CONFIRMING';      '330' = 'PICKED_UP';  '335' = 'IN_TRANSIT'
        '340' = 'STOPPED';         '345' = 'COMPLETED';  '350' = 'CLOSED'
        '355' = 'CANCELLED';       '360' = 'DELETED'
    }
    foreach ($id in $expected.Keys) {
        Assert-Equal $expected[$id] (ConvertFrom-StatusId -Settings $script:Set -StatusId $id) "id $id"
        Assert-Equal $id (ConvertTo-StatusId -Settings $script:Set -StatusName $expected[$id]) "name $($expected[$id])"
    }
    Assert-Equal '' (ConvertFrom-StatusId -Settings $script:Set -StatusId '')
    # An id outside the map is still named as unmapped rather than guessed.
    Assert-Equal 'UNMAPPED(999)' (ConvertFrom-StatusId -Settings $script:Set -StatusId 999)
}

It 'only four statuses are settable; the rest are decode-only' {
    $settable = @(Get-SettableStatuses -Settings $script:Set)
    Assert-Equal 4 $settable.Count 'exactly four settable statuses'
    foreach ($want in @('OPEN', 'PLANNED', 'TENDERED', 'TENDER_ACCEPTED')) {
        Assert-True ($settable -contains $want) "$want must be settable"
    }
    foreach ($readOnly in @('TENDER_REJECTED', 'IN_TRANSIT', 'COMPLETED', 'DELETED')) {
        Assert-True ($settable -notcontains $readOnly) "$readOnly must not be settable"
    }
    # And the transition map must not offer a target the map calls read-only.
    foreach ($t in (Get-HarnessOperationalStatuses)) {
        Assert-True ($settable -contains $t) "transition map offers $t but the status map says it is not settable"
    }
}

It 'a status description names the id and code, so a failure needs no lookup' {
    Assert-Equal 'TENDER_REJECTED (315, LL TNDR REJ - Tender Rejected)' (Get-StatusDescription -Settings $script:Set -StatusName 'TENDER_REJECTED')
    Assert-Equal 'PLANNED (305, LL PLANNED - Planned)' (Get-StatusDescription -Settings $script:Set -StatusName 'planned')
}

# ---------------------------------------------------------------- orchestrator
function New-FakeSystem {
    <#
        A mock service plus a mock database that move together: the invoker
        advances the fake DB the way a real transition would, and the reader
        reports it. Both close over ONE state object rather than a script-scope
        variable - a closure captures locals, so two scriptblocks sharing state
        through $script: end up reading different copies.
    #>
    param([string]$Start = 'PLANNED', [string]$Carrier = 'ABCD')
    $state = [pscustomobject]@{ Status = $Start; Bodies = @(); Carrier = $Carrier }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        # Order matters: processTenderAccept also contains "processTender".
        if ($Body -match 'processTenderAccept') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match 'ProcessLoadReturnToOpen') { $state.Status = 'OPEN' }
        elseif ($Body -match 'processTender') { $state.Status = 'TENDERED' }
        # The SOAP planning step under whatever name the test configured
        # (config.statusApi.operations.setLoadToPlanned, 2026-11-02); an
        # OPEN load is PLANNED after it, with the carrier the fake carries.
        elseif ($Body -match 'LoadToPlanned') { $state.Status = 'PLANNED' }
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $reader = { param($Ship) return $state.Status }.GetNewClosure()
    # Stands in for the carrier column on the load's own row.
    $carrierReader = { param($LoadId) return $state.Carrier }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $invoker; Reader = $reader; CarrierReader = $carrierReader; State = $state }
}

It 'PLANNED makes no API call but is still verified at 305' {
    # "No call needed" is not "assume it worked": a shipment that is not at
    # 305 after its ADD is exactly what a run should catch.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $atPlanned = { param($Ship) return '305' }
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -StatusReader $atPlanned -Sleeper $script:NoSleep
    Assert-Equal 0 $r.State.Calls.Count 'a freshly-added shipment is already PLANNED - no call'
    Assert-True $res.Ok $res.Error
    Assert-Equal 'PLANNED' $res.StatusReached
}

It 'PLANNED resolves the load id when a reader is available - the proof the ADD created a load' {
    # 2026-09-03: the owner saw the load id blank on every PLANNED case. No
    # API call is made, but the id is still looked up and reported.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $atPlanned = { param($Ship) return '305' }
    $reader = { param($Ship) return @('23354896') }
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $script:Set `
                -HttpInvoker $r.Invoker -StatusReader $atPlanned -LoadIdReader $reader -Sleeper $script:NoSleep
    Assert-True $res.Ok
    Assert-Equal '23354896' $res.SystemLoadId 'load id resolved for PLANNED too'
    Assert-Equal 0 $r.State.Calls.Count 'still no API call'
    # And a load that never appears is an ADD failure, even at PLANNED.
    $fast = Get-StatusApiSettings -Config $script:Cfg
    $fast.VerifyTimeoutSeconds = 0
    $none = { param($Ship) return @() }
    $res2 = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $fast `
                -HttpInvoker $r.Invoker -StatusReader $atPlanned -LoadIdReader $none -Sleeper $script:NoSleep
    Assert-True (-not $res2.Ok)
    Assert-Match $res2.Error 'the ADD did not process'
}

It 'a shipment that is NOT at PLANNED after its ADD fails the case' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $elsewhere = { param($Ship) return '355' }      # Cancelled
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -StatusReader $elsewhere -Sleeper $script:NoSleep
    Assert-Equal 0 $r.State.Calls.Count 'still no call'
    Assert-True (-not $res.Ok) 'not at PLANNED is a failure, not a free pass'
    Assert-Equal 'CANCELLED' $res.StatusReached
}

It 'PLANNED with no readable status reports UNVERIFIED, never a free pass' {
    # The case that would otherwise be a silent lie: no call was made, so
    # there is nothing to succeed - but nothing to confirm either.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 'UNVERIFIED' $res.StatusReached
    Assert-Match $res.Error 'rather than assuming it landed'
}

It 'TENDER_ACCEPTED walks both calls in order, verifying after each' {
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 2 $f.State.Bodies.Count 'two calls, never one'
    Assert-Match $f.State.Bodies[0] '<ns0:OperationName>processTender</ns0:OperationName>' 'tender first'
    Assert-Match $f.State.Bodies[1] '<ns0:OperationName>processTenderAccept</ns0:OperationName>' 'accept second'
    Assert-Match $f.State.Bodies[1] '<ns0:CarrierCode>ABCD</ns0:CarrierCode>' "the load's own carrier, not a default"
    Assert-Equal 2 $res.Calls.Count 'both calls recorded on the result'
}

It 'a tender rejection between the two calls stops the accept from being sent' {
    # processTender succeeds at HTTP level but the load lands on 315. The
    # accept must never go out against a rejected tender.
    # The fake DB moves like the real one: PLANNED until the tender goes out,
    # then 315 (since 2026-10-05 a load ALREADY at 315 before any call is
    # refused by name up front - the second half of this test).
    $state = [pscustomobject]@{ Bodies = @(); Status = '305' }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        $state.Status = '315'
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $rejected = { param($Ship) return $state.Status }.GetNewClosure()
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $invoker -StatusReader $rejected `
                -CarrierReader { param($L) return 'ABCD' } -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 1 $state.Bodies.Count 'only the tender was sent'
    Assert-Equal 'TENDER_REJECTED' $res.StatusReached
    Assert-Match $res.Error 'TENDER REJECTED'
    # Already rejected before the walk: refused by name, nothing sent at all.
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $invoker -StatusReader $rejected `
                -CarrierReader { param($L) return 'ABCD' } -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 1 $state.Bodies.Count 'nothing more was sent'
    Assert-Equal 'TENDER_REJECTED' $res.StatusReached
    Assert-Match $res.Error 'already at TENDER_REJECTED before any call'
}

It 'an unresolvable carrier holds back the TENDER, so no load is stranded' {
    # The carrier is on the load from PLANNED onward and does not change
    # through tender or accept, so it can be read BEFORE tendering. That is
    # the whole point: tendering first and only then discovering there is no
    # carrier would leave the load stuck in TENDERED with no way to accept it.
    $state = [pscustomobject]@{ Bodies = @(); Status = 'PLANNED' }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        if ($Body -match 'processTenderAccept') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match 'processTender') { $state.Status = 'TENDERED' }
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $reader = { param($Ship) return $state.Status }.GetNewClosure()
    # No CarrierReader and no -CarrierCode: the accept could never be built.
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $invoker -StatusReader $reader -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok) 'no carrier means no accept'
    Assert-Equal 0 $state.Bodies.Count 'NOTHING was sent - not even the tender'
    Assert-Equal 'PLANNED' $state.Status 'the load is left exactly where it was'
    Assert-Match $res.Error 'no default carrier by design'
    Assert-Match $res.Error 'stranded in TENDERED'
}

It 'the carrier is read once up front, not again at accept time' {
    # It cannot change between the two calls, so a second lookup would be a
    # pointless round trip against a database this harness can barely reach.
    $lookups = [pscustomobject]@{ Count = 0 }
    $carrierReader = { param($LoadId) $lookups.Count++; return 'ABCD' }.GetNewClosure()
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $carrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 1 $lookups.Count 'exactly one carrier lookup for the whole walk'
    Assert-Match $f.State.Bodies[1] '<ns0:CarrierCode>ABCD</ns0:CarrierCode>'
}

It 'a tender-only walk never looks the carrier up at all' {
    $lookups = [pscustomobject]@{ Count = 0 }
    $carrierReader = { param($LoadId) $lookups.Count++; return 'ABCD' }.GetNewClosure()
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $carrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 0 $lookups.Count 'no carrier needed, so none read'
}

It 'a failed first call stops the walk - the second is never sent' {
    $r = New-Responder @(@{ Code = 500; Body = $script:FaultBody })
    $reader = { param($Ship) return 'PLANNED' }
    # A carrier is supplied so the walk gets past the up-front carrier check;
    # this test is about the TENDER failing, not about the carrier.
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -CarrierCode 'ABCD' -HttpInvoker $r.Invoker -StatusReader $reader -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 1 $r.State.Calls.Count 'processTenderAccept is never attempted after processTender fails'
    Assert-Equal $script:FaultBody $res.Error 'the fault body is the reported error'
}

It 'a call that succeeds but does not move the database is a failure, not a pass' {
    # The whole point of verifying: HTTP 200 with the shipment still PLANNED.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $stuck = { param($Ship) return 'PLANNED' }
    $fast = Get-StatusApiSettings -Config $script:Cfg
    $fast.VerifyTimeoutSeconds = 0
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $fast `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -StatusReader $stuck -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok) '200 OK is not enough'
    Assert-Equal 'PLANNED' $res.StatusReached
    Assert-Match $res.Error 'did not reach TENDERED'
}

It 'an unresolvable load id fails the scenario without sending anything' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -HttpInvoker $r.Invoker -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 0 $r.State.Calls.Count 'no call is made without a load id'
    Assert-Match $res.Error 'cannot resolve SystemLoadID'
}

It 'OPEN drives the single ProcessLoadReturnToOpen call' {
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'OPEN' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 1 $f.State.Bodies.Count 'one call, not two'
    Assert-Match $f.State.Bodies[0] 'ProcessLoadReturnToOpen'
}

# ---------------------------------------------------------------- run gating
It 'a blocked scenario-side skips its MODIFY but never its ADD' {
    $blocked = @{ 'S03|PCS.LA.I2.PAYLOAD' = 'did not reach TENDERED' }
    $add = Get-StatusSkipDecision -MsgType 'ADD' -SideKey 'S03|PCS.LA.I2.PAYLOAD' -Blocked $blocked
    Assert-True (-not $add.Skip) 'the ADD creates the shipment - a block cannot pre-date it'

    $mod = Get-StatusSkipDecision -MsgType 'MODIFY' -SideKey 'S03|PCS.LA.I2.PAYLOAD' -Blocked $blocked
    Assert-True $mod.Skip 'a MODIFY against the wrong state is worse than no MODIFY'
    Assert-Equal 'did not reach TENDERED' $mod.Reason 'the reason is carried, not swallowed'

    $mod2 = Get-StatusSkipDecision -MsgType 'MODIFY2' -SideKey 'S03|PCS.LA.I2.PAYLOAD' -Blocked $blocked
    Assert-True $mod2.Skip 'the second MODIFY is skipped too'

    # The OTHER queue side of the same scenario is independent: LA failing
    # must not silence the WM half of the comparison.
    $other = Get-StatusSkipDecision -MsgType 'MODIFY' -SideKey 'S03|PCS.WM.I2.PAYLOAD' -Blocked $blocked
    Assert-True (-not $other.Skip) 'the other queue side is unaffected'

    $none = Get-StatusSkipDecision -MsgType 'MODIFY' -SideKey 'S03|PCS.LA.I2.PAYLOAD' -Blocked @{}
    Assert-True (-not $none.Skip) 'nothing blocked, nothing skipped'
}

# ---------------------------------------------------------------- config
It 'the settings loader validates the endpoint and refuses plain http' {
    Assert-Equal 'TS1' $script:Set.Environment
    Assert-Match $script:Set.BaseUrl '^https://'
    # TenderAcceptedBy is an audit string saying who accepted, not a business
    # key, so unlike the carrier it keeps a default.
    Assert-Equal 'Test' $script:Set.TenderAcceptedBy
    Assert-Equal '9999' ([string]$script:Set.SystemPlanId)

    $noSection = [pscustomobject]@{ mq = [pscustomobject]@{} }
    Assert-Throws { Get-StatusApiSettings -Config $noSection } "no 'statusApi' section"

    # A Basic auth token over plain http would cross the wire in clear text.
    $httpCfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $httpCfg.statusApi.baseUrl = 'http://example.invalid/svc'
    Assert-Throws { Get-StatusApiSettings -Config $httpCfg } 'must be https'
}

It 'status pushes are one at a time with a pause between cases, and the ADDs get the full two minutes (owner, 2026-09-14 evening)' {
    # Six at a time caused errors in TMS; back-to-back pushes did too.
    Assert-Equal 1 $script:Set.ParallelPushes 'parallelPushes 1 = sequential'
    Assert-True ($script:Set.PushGapSeconds -ge 5) "pushGapSeconds is $($script:Set.PushGapSeconds); the owner asked for a pause between pushes"
    Assert-Equal 120 ([int]$script:Cfg.timing.addSettleSeconds) 'wait 120 s even after a single ADD'
    Assert-Equal 120 ([int]$script:Cfg.timing.batchSettleSeconds) 'and 120 s after several'
    # The SETUP round (a DD row's second stop) follows the ADDs after a shorter,
    # separate wait (owner, 2026-09-24: "send modify after 30 secs, then push";
    # 60 s since 2026-09-30).
    Assert-Equal 60 ([int]$script:Cfg.timing.setupGapSeconds) 'the setup round goes out 60 s after the ADDs (30 from 2026-09-24; owner 2026-09-30: "increase after time to 60 secs")'
    $tSend = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $tSend 'setupGapSeconds' 'Send-Payloads reads the setup gap from config.timing'
    Assert-Match $tSend '\$setupGap = Get-SetupGapSeconds' 'the wait before the setup rounds is the setup gap, not the settle wait'
    # No setting = no pause, so a config without it behaves as before.
    $cfgNo = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $cfgNo.statusApi.PSObject.Properties.Remove('pushGapSeconds')
    Assert-Equal 0 (Get-StatusApiSettings -Config $cfgNo).PushGapSeconds 'absent = 0'
    # Send-Payloads honours the gap on the sequential path only, and never
    # before the first case.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'PushGapSeconds' 'the sequential push loop reads the gap'
    Assert-Match $t '\$gap -gt 0 -and \$pushedSoFar -gt 0' 'no pause before the first push'
    # The waits after a MODIFY are FOUR MINUTES (owner, 2026-09-24: "wait 4
    # mins after you send modify ... in regression testing wait for 4 mins"):
    # between MODIFY rounds, after the last MODIFY, and after the setup round
    # before the push. (2026-09-15 it was ten minutes after the last MODIFY.)
    # 150 since 2026-09-30 (owner: "reduce time from 240 secs to 150 secs
    # after each modify phase in regression testing"); 100 / 100 since
    # 2026-10-15 (owner: "in wm after each modify phase u can reduce time to 100 secs and in asb queue"); the setup settle
    # before the push keeps the four minutes.
    Assert-Equal 100 ([int]$script:Cfg.timing.afterLastModifySettleSeconds) '100 s after the last MODIFY before the status read (owner 2026-10-15: "in wm after each modify phase u can reduce time to 100 secs and in asb queue"; 260 from 2026-09-30 evening, 150 earlier that day, 240 from 2026-09-24)'
    Assert-Equal 100 ([int]$script:Cfg.timing.modifyRoundGapSeconds) '100 s between MODIFY rounds (150 from 2026-09-30, 240 before)'
    Assert-Equal 240 ([int]$script:Cfg.timing.setupSettleSeconds) 'four minutes after the setup round before the pushes - unchanged, it is what lets the second leg attach before the push'
    Assert-Match $tSend 'setupSettleSeconds' 'Send-Payloads reads the setup settle before the pushes'
    $tQuick = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Quick-Test.ps1'))
    Assert-Match $tQuick '\$CheckAfterSeconds = 60' 'the single test (Quick-Test) waits 60 s after its MODIFY (owner, 2026-09-29: "wait 60 secs in single tests after each stage"; 90 on 2026-09-24); the regression waits stay 240'
    Assert-Match $t 'afterLastModifySettleSeconds' 'Send-Payloads reads it from config.timing before the status-after-MODIFY read'
    # A run holding ONE test case (one scenario at one status - the UI's
    # Single test mode) waits 60 s after each stage instead (owner,
    # 2026-09-29: "after all adds 60 secs and 1 stage of modify again wait
    # 60 secs"); more than one case = the regression waits above.
    Assert-Equal 60 ([int]$script:Cfg.timing.singleTestSettleSeconds) 'single test: 60 s after each stage of the plain flow (never after a setup round - tests/15)'
    Assert-Match $t 'function Get-SingleTestSettleSeconds' 'Send-Payloads decides "single test" from the manifest (exactly one case)'
    Assert-Match $t '\$keys\.Count -ne 1' 'one case = single test; anything else keeps the regression waits'
    # the definition plus three call sites: ADD/setup settle, round gap, after-last-MODIFY settle
    Assert-True (([regex]::Matches($t, 'Get-SingleTestSettleSeconds')).Count -ge 4) 'the single-test wait is applied at every stage wait (ADD/setup settle, round gap, after-last-MODIFY settle)'
}

It 'the shipped config points at a TEST environment, never production' {
    Assert-Match $script:Set.BaseUrl 'ts1' 'the TS1 test endpoint'
    Assert-True ($script:Set.BaseUrl -notmatch '(?i)prod') 'no prod endpoint in the shipped config'
}

# ---------------------------------------------------------------- auto-accepting carriers (live run 2026-09-07)
# On some lanes the carrier accepts the tender the moment it is offered, so
# processTender lands the load on 320, not 310. Eight cases failed for it on
# the first full matrix run; four of them had TENDER_ACCEPTED as their target
# and had in fact arrived.
function New-AutoAcceptSystem {
    param([string]$Start = 'PLANNED')
    $state = [pscustomobject]@{ Status = $Start; Bodies = @() }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        if ($Body -match 'processTenderAccept') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match 'processTender') { $state.Status = 'TENDER_ACCEPTED' }   # the carrier accepts at once
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $reader = { param($Ship) return $state.Status }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $invoker; Reader = $reader; CarrierReader = { param($L) return 'ABCD' }; State = $state }
}

It 'a carrier that auto-accepts the tender counts as TENDER_ACCEPTED reached, and the accept is never sent' {
    $f = New-AutoAcceptSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 1 $f.State.Bodies.Count 'only the tender went out - the service had already accepted it'
    Assert-Match $f.State.Bodies[0] '<ns0:OperationName>processTender</ns0:OperationName>'
    Assert-Match $res.Note 'accepted the tender automatically' 'the note says what happened'
}

It 'a carrier that auto-accepts makes TENDERED unattainable - failed by name, with the cause and the remedy' {
    $f = New-AutoAcceptSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok) 'TENDERED was not held'
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Match $res.Error 'accepts tenders automatically' 'names the cause'
    Assert-Match $res.Error 'applicable_statuses' 'names the remedy'
    Assert-Equal 1 $f.State.Bodies.Count 'nothing else was sent'
}

It 'a load already at its target (a re-push after -Resume) is verified without a single call' {
    $f = New-FakeSystem -Start 'TENDER_ACCEPTED'
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 0 $f.State.Bodies.Count 'no call'
    Assert-Match $res.Note 'already at TENDER_ACCEPTED'
}

It 'a load already TENDERED is walked from the accept only' {
    $f = New-FakeSystem -Start 'TENDERED'
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader `
                -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 1 $f.State.Bodies.Count 'one call'
    Assert-Match $f.State.Bodies[0] '<ns0:OperationName>processTenderAccept</ns0:OperationName>' 'the accept, not a second tender'
    Assert-Match $res.Note 'processTender skipped'
}

It 'a load already PAST a TENDERED target before any call is refused by name, nothing sent' {
    $f = New-FakeSystem -Start 'TENDER_ACCEPTED'
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 0 $f.State.Bodies.Count 'nothing sent'
    Assert-Match $res.Error 'PAST the required TENDERED'
}

# ---------------------------------------------------------------- do-not-auto-accept (2026-09-07)
# processTender.AutoAcceptControlEnumVal is the tender dialog's "Auto-Accept"
# choice. The shipped config sends AUTOACCEPTCTRL_FALSE ("Do not Auto-Accept
# Tender") so TENDERED can be held on the lanes whose tariff auto-accepts.
It 'processTender carries AutoAcceptControlEnumVal AFTER LoadTenderData when asked, and omits it when blank' {
    $t = New-StatusApiEnvelope -Operation 'processTender' -SystemLoadId '23354896' -AutoAcceptControl 'AUTOACCEPTCTRL_FALSE'
    Assert-Match $t '</ns0:LoadTenderData>\s*<ns0:AutoAcceptControlEnumVal>AUTOACCEPTCTRL_FALSE</ns0:AutoAcceptControlEnumVal>\s*</ns0:processTender>' 'WSDL sequence order: after LoadTenderData, inside processTender'
    $none = New-StatusApiEnvelope -Operation 'processTender' -SystemLoadId '23354896'
    Assert-True ($none.IndexOf('AutoAccept') -lt 0) 'blank = element omitted (tariff default)'
    $acc = New-StatusApiEnvelope -Operation 'processTenderAccept' -SystemLoadId '23354896' -CarrierCode 'ABCD' -AutoAcceptControl 'AUTOACCEPTCTRL_FALSE'
    Assert-True ($acc.IndexOf('AutoAccept') -lt 0) 'the accept never carries it'
    Assert-Throws { New-StatusApiEnvelope -Operation 'processTender' -SystemLoadId '1' -AutoAcceptControl 'NO' } 'AutoAcceptControlEnumValType'
}

It 'the shipped config says Do not Auto-Accept, the settings loader reads it, and the tender call sends it' {
    Assert-Equal 'AUTOACCEPTCTRL_FALSE' $script:Set.TenderAutoAcceptControl 'config.statusApi.tender.autoAcceptControl'
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Match $f.State.Bodies[0] '<ns0:AutoAcceptControlEnumVal>AUTOACCEPTCTRL_FALSE</ns0:AutoAcceptControlEnumVal>' 'on the wire'
    # A config without the section still works - the element is simply omitted.
    $cfgNo = Import-HarnessConfig -Path $TestConfig
    $cfgNo.statusApi.PSObject.Properties.Remove('tender')
    $setNo = Get-StatusApiSettings -Config $cfgNo
    Assert-Equal '' $setNo.TenderAutoAcceptControl 'no section = blank'
}

# ---------------------------------------------------------------- the per-queue minimum after the ADDs (owner, 2026-09-30)
It 'an ADD to the queue carrying AZURE_TMS gets at least 95 s before any push (140 until 2026-11-05) - single test and matrix alike, never less, never lowering anything' {
    # Owner, 2026-09-30: "when in PCS.WM.I2.PAYLOAD after ADD we need to
    # have 160 secs wait even in single test, this is the minimum" - then,
    # later that day: "after add for wm queue can u increase wait time in
    # single and regression tests to 180 secs"; 2026-10-05: "for this queue after
    # add u will need to keep it to 300 secs", then "actually make it 400 secs", then, after raising the Azure
    # ingestion's capacity: "you can now decrease it to 200 secs", then "actually make it 140 secs".
    $min = $script:Cfg.timing.addSettleMinimumByQueue
    Assert-Equal 95 ([int]$min.'AZURE_TMS') 'config.json: 95 s on the Azure profile since 2026-11-05 (owner: "reduce time in single test from 140 secs to 95 secs and regression testing"; 140 from 2026-10-05, keyed AZURE_TMS since 2026-10-13; 160 then 180 on 2026-09-30; 300, 400, 200 earlier on 2026-10-05)'
    Assert-True (-not $min.PSObject.Properties[$script:AzureQueue] -and -not $min.PSObject.Properties[$script:OtherQueue]) 'no WM-side queue NAME is listed - the profile is, and routing.queueProfiles says which queue carries it; the other keeps the ordinary waits'
    Assert-True (-not $min.PSObject.Properties['PCS.LA.I2.PAYLOAD']) 'nor LA'
    # The function, lifted from Send-Payloads and run against the shipped config.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor', 'Get-AddSettleFloor', 'Get-ModifySettleFloor') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}")
        Assert-True $m.Success "$name exists"
        Invoke-Expression $m.Value
    }
    $cfg = $script:Cfg
    $f = Get-AddSettleFloor -Queues @($script:AzureQueue)
    Assert-Equal 95 ([int]$f.Seconds) 'the Azure queue: 95'
    Assert-Equal $script:AzureQueue $f.Queue 'and says which queue'
    Assert-Equal 95 ([int](Get-AddSettleFloor -Queues @($script:AzureQueue.ToLower())).Seconds) 'exact name, case-insensitive'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @($script:OtherQueue)).Seconds) 'ASB: no minimum (a different queue)'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @('PCS.LA.I2.PAYLOAD')).Seconds) 'LA: none'
    Assert-Equal 95 ([int](Get-AddSettleFloor -Queues @($script:OtherQueue, $script:AzureQueue)).Seconds) 'a mixed run takes the largest minimum'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @()).Seconds) 'no ADDs, no minimum'
    $cfg = [pscustomobject]@{ timing = [pscustomobject]@{ addSettleSeconds = 120 } }
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @($script:AzureQueue)).Seconds) 'no addSettleMinimumByQueue block: nothing raised'
    # Applied LAST at the ADD settle, after the single-test replacement, and only ever raising.
    Assert-Match $t 'if \(\$oneCase -ge 0\) \{ \$settle = \$oneCase; \$settleKey = ''timing\.singleTestSettleSeconds - this run is a single test case'' \}\s+\}\s+#[\s\S]{0,3000}\$floor = Get-AddSettleFloor -Queues @\(\$settleAdds \| ForEach-Object \{ \[string\]\$_\.Queue \}\)\s+if \(\$floor\.Seconds -gt \$settle\) \{' 'the minimum is applied after the single-test 60 s (and, since 2026-11-05, after the queue''s own addSettleByQueue value) and only when it is larger'
    Assert-True ($t.IndexOf('$floor = Get-AddSettleFloor') -lt $t.IndexOf('Waiting ${settle}s ($settleKey)$left for TMS to absorb them')) 'before the wait itself'
    # The test config switches it off, like every other wait.
    $r = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/Run-Tests.ps1'))
    Assert-Match $r 'addSettleMinimumByQueue = \[pscustomobject\]@\{\}' 'Run-Tests zeroes it'
}

# ---------------------------------------------------------------- the queue's OWN wait after the ADDs (owner, 2026-11-05: 140 -> 95, single test and regression alike)
It 'the Azure queue waits 95 s after the ADDs in a single test AND in a matrix: timing.addSettleByQueue replaces the single-test 60 and the 150 s regression floor, never a setup settle, never the setup gap' {
    # Owner, 2026-11-05: "reduce time in single test from 140 secs to 95 secs
    # and regression testing". The 140 was a MINIMUM (addSettleMinimumByQueue),
    # which in a matrix lost to the 150 s regression floor - so the owner's
    # number is now a per-queue VALUE applied after the floor, and the
    # minimum is 95 too so it cannot undo it.
    $byQ = $script:Cfg.timing.addSettleByQueue
    Assert-Equal 95 ([int]$byQ.'AZURE_TMS') 'config.json: 95 s on the Azure profile'
    Assert-Equal 95 ([int]$script:Cfg.timing.addSettleMinimumByQueue.'AZURE_TMS') 'the minimum is 95 as well - in step, so it never raises the value back'
    Assert-True (-not $byQ.PSObject.Properties[$script:AzureQueue] -and -not $byQ.PSObject.Properties[$script:OtherQueue] -and -not $byQ.PSObject.Properties['PCS.LA.I2.PAYLOAD']) 'keyed by profile; ASB / LA unlisted keep the ordinary waits'
    Assert-Equal 120 ([int]$script:Cfg.timing.batchSettleSeconds) 'the shipped settle stays 120 (ASB matrix: 150 with the floor)'
    Assert-Equal 150 ([int]$script:Cfg.timing.regressionMinimumSeconds) 'the regression floor stays 150 for the other queues and the setup gap'
    Assert-Equal 240 ([int]$script:Cfg.timing.setupSettleSeconds) 'the setup settle stays 240'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    $m = [regex]::Match($t, "(?ms)^function Get-QueueSettleFloor \{.*?^\}"); Assert-True $m.Success 'Get-QueueSettleFloor exists'; Invoke-Expression $m.Value
    $cfg = $script:Cfg
    $v = Get-QueueSettleFloor -Key 'addSettleByQueue' -Queues @($script:AzureQueue)
    Assert-Equal 95 ([int]$v.Seconds) 'the Azure queue: 95'
    Assert-Equal $script:AzureQueue $v.Queue 'and says which queue'
    Assert-Equal 0 ([int](Get-QueueSettleFloor -Key 'addSettleByQueue' -Queues @($script:OtherQueue)).Seconds) 'ASB: no value of its own'
    Assert-Equal 95 ([int](Get-QueueSettleFloor -Key 'addSettleByQueue' -Queues @($script:OtherQueue, $script:AzureQueue)).Seconds) 'a mixed run: the Azure value'
    # At the ADD settle ONLY: after the single-test rule and the regression floor (so it replaces both), guarded by "no setup sent"
    # (the 240 s setup settle stands), before the per-queue minimum and the performance wait, before the Start-Sleep.
    Assert-Match $t 'if \(\$oneCase -ge 0\) \{ \$settle = \$oneCase; \$settleKey = ''timing\.singleTestSettleSeconds - this run is a single test case'' \}\s+\}[\s\S]{0,2500}\$floorR = Get-RegressionFloorSeconds\s+if \(\$floorR -gt \$settle\)[^\n]*\n\s+(?:#[^\n]*\n\s+)+if \(\$settleSetups\.Count -eq 0\) \{\s+\$byQ = Get-QueueSettleFloor -Key ''addSettleByQueue'' -Queues @\(\$settleAdds \| ForEach-Object \{ \[string\]\$_\.Queue \}\)\s+if \(\$byQ\.Seconds -gt 0\) \{ \$settle = \$byQ\.Seconds; \$settleKey = "timing\.addSettleByQueue - \$\(\$byQ\.Seconds\)s after an ADD to \$\(\$byQ\.Queue\), single test and matrix alike" \}\s+\}\s+\$floor = Get-AddSettleFloor' 'single test, floor, queue value (no setup), minimum - in that order'
    Assert-True ($t.IndexOf("Get-QueueSettleFloor -Key 'addSettleByQueue'") -lt $t.IndexOf('$perf = Get-PerformanceSettleSeconds')) 'before the performance wait, which still replaces it'
    Assert-True ($t.IndexOf("Get-QueueSettleFloor -Key 'addSettleByQueue'") -lt $t.IndexOf('Waiting ${settle}s ($settleKey)$left for TMS to absorb them')) 'before the wait itself'
    Assert-Equal 1 (([regex]::Matches($t, "Get-QueueSettleFloor -Key 'addSettleByQueue'")).Count) 'one site: not the setup gap, not the MODIFY phase'
    $r = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/Run-Tests.ps1'))
    Assert-Match $r 'addSettleByQueue = \[pscustomobject\]@\{\}' 'Run-Tests zeroes it like every other wait'
}

# ---------------------------------------------------------------- no regression stage wait under 150 s (owner, 2026-09-30)
It 'a regression run keeps every stage wait at 150 s or more; a single test keeps its own waits; the push gap is untouched' {
    # Owner, 2026-09-30: "even in the normal scenario in regression testing
    # keep all timings which are less than 150 secs as 150 secs".
    Assert-Equal 150 ([int]$script:Cfg.timing.regressionMinimumSeconds) 'config.json: the regression floor is 150 s'
    Assert-Equal 100 ([int]$script:Cfg.timing.modifyRegressionMinimumSeconds) 'config.json: the MODIFY-phase floor is 100 s (owner, 2026-10-15: "in wm after each modify phase u can reduce time to 100 secs and in asb queue")'
    Assert-Equal 5 ([int]$script:Cfg.statusApi.pushGapSeconds) 'the 5 s pause between pushes is not a stage wait and stays'
    Assert-Equal 60 ([int]$script:Cfg.timing.setupGapSeconds) 'the setup gap value itself stays 60 (a single test still uses it)'
    Assert-Equal 120 ([int]$script:Cfg.timing.batchSettleSeconds) 'the batch settle value stays 120 - the floor raises it at run time'
    # The helpers, lifted from Send-Payloads: two cases = regression (150), one case = single test (0).
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Test-SingleTestRun', 'Get-RegressionFloorSeconds') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}")
        Assert-True $m.Success "$name exists"
        Invoke-Expression $m.Value
    }
    $cfg = $script:Cfg
    $manifestAll = @([pscustomobject]@{ ScenarioId = 'S01'; Status = 'PLANNED'; Queue = 'Q' }, [pscustomobject]@{ ScenarioId = 'S01'; Status = 'OPEN'; Queue = 'Q' })
    Assert-True (-not (Test-SingleTestRun)) 'two cases: a regression run'
    Assert-Equal 150 (Get-RegressionFloorSeconds) 'regression: the floor is 150'
    Assert-Equal 100 (Get-RegressionFloorSeconds -Key 'modifyRegressionMinimumSeconds') 'regression, the MODIFY-phase key: 100 (2026-10-15)'
    Assert-Equal 150 (Get-RegressionFloorSeconds -Key 'noSuchKey') 'a key the config does not carry falls back to regressionMinimumSeconds'
    $manifestAll = @([pscustomobject]@{ ScenarioId = 'S01'; Status = 'PLANNED'; Queue = 'Q' }, [pscustomobject]@{ ScenarioId = 'S01'; Status = 'PLANNED'; Queue = 'Q' })
    Assert-True (Test-SingleTestRun) 'one case, two messages: a single test'
    Assert-Equal 0 (Get-RegressionFloorSeconds) 'single test: no floor - its own 60 s stand'
    Assert-Equal 0 (Get-RegressionFloorSeconds -Key 'modifyRegressionMinimumSeconds') 'single test: no MODIFY-phase floor either'
    $cfg = [pscustomobject]@{ timing = [pscustomobject]@{ addSettleSeconds = 120 } }
    $manifestAll = @([pscustomobject]@{ ScenarioId = 'S01'; Status = 'PLANNED'; Queue = 'Q' }, [pscustomobject]@{ ScenarioId = 'S02'; Status = 'PLANNED'; Queue = 'Q' })
    Assert-Equal 0 (Get-RegressionFloorSeconds) 'key absent: no floor'
    # Applied at every stage wait - the setup gap, the ADD settle (before the per-queue minimum), the round gap, the after-last settle - and only ever raising.
    Assert-Equal 4 (([regex]::Matches($t, '\$floorR = Get-RegressionFloorSeconds')).Count) 'four stage-wait sites'
    Assert-Equal 2 (([regex]::Matches($t, '\$floorR = Get-RegressionFloorSeconds -Key ''modifyRegressionMinimumSeconds''')).Count) 'the two MODIFY-phase sites use the MODIFY-phase key (2026-10-15); the two ADD-side sites the plain one'
    Assert-Match $t '\$setupGap = Get-SetupGapSeconds\s+\$setupGapKey = ''timing\.setupGapSeconds''\s+#[^\n]*\n\s+\$floorR = Get-RegressionFloorSeconds\s+if \(\$floorR -gt \$setupGap\) \{ \$setupGap = \$floorR' 'the setup gap (60 -> 150 in a regression run)'
    Assert-Match $t 'if \(\$floorR -gt \$settle\) \{ \$settle = \$floorR; \$settleKey = "timing\.regressionMinimumSeconds[^"]*" \}\s+(?:#[^\n]*\n\s+)+if \(\$settleSetups\.Count -eq 0\) \{\s+\$byQ = Get-QueueSettleFloor -Key ''addSettleByQueue''[^\n]*\n\s+if \(\$byQ\.Seconds -gt 0\) \{ \$settle = \$byQ\.Seconds;[^\n]*\n\s+\}\s+\$floor = Get-AddSettleFloor' 'the ADD settle: the floor, then the queue''s own value (2026-11-05, replaces it), then the per-queue minimum'
    Assert-Match $t 'if \(\$oneCase -ge 0\) \{ \$roundGap = \$oneCase \}\s+(?:#[^\n]*\n\s+)+\$floorR = Get-RegressionFloorSeconds -Key ''modifyRegressionMinimumSeconds''\s+if \(\$floorR -gt \$roundGap\) \{ \$roundGap = \$floorR \}' 'the MODIFY round gap (its own key since 2026-10-15)'
    # (since 2026-10-08 the family's own wait sits between the single-test rule and the floor - see the afterLastModifySettleByFamily test)
    Assert-Match $t 'this run is a single test case'' \}\s+(?:#[^\n]*\n\s*)+\$byF = Get-FamilySettleSeconds[^\n]*\n\s+if \(\$byF\.Seconds -gt 0\)[^\n]*\n\s+(?:#[^\n]*\n\s+)+\$floorR = Get-RegressionFloorSeconds -Key ''modifyRegressionMinimumSeconds''\s+if \(\$floorR -gt \$settle\) \{ \$settle = \$floorR; \$settleKey = "timing\.modifyRegressionMinimumSeconds[^"]*" \}[^\n]*\n[\s\S]{0,1400}if \(\$closedInModifyPhase -eq 0\)' 'the after-last-MODIFY settle (its own key since 2026-10-15 (the per-queue minimum and, since 2026-10-14, the performance wait follow it)'
    Assert-True ($t -notmatch 'pushedSoFar[\s\S]{0,300}Get-RegressionFloorSeconds') 'never the push gap'
    $r = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/Run-Tests.ps1'))
    Assert-Match $r 'regressionMinimumSeconds = 0' 'Run-Tests zeroes it'
}

# ---------------------------------------------------------------- at least 100 s after a MODIFY on the WM queue (owner, 2026-09-30: 240; 2026-10-05: 140; 2026-10-15: 100)
It 'a MODIFY to the queue carrying AZURE_TMS gets at least 100 s between rounds and before the status read - single test and matrix alike, only raising' {
    # Owner, 2026-09-30: "after modify keep at least 240 secs only for this queue";
    # 2026-10-05: "140 secs after each after modify phases"; 2026-10-15: "in wm after each modify phase u can reduce time to 100 secs and in asb queue"
    # - 100, the same as the MODIFY-phase floor and the shipped waits now, so a matrix waits 100 and a single test goes 60 -> 100.
    Assert-Equal 100 ([int]$script:Cfg.timing.modifySettleMinimumByQueue.'AZURE_TMS') 'config.json: 100 s after a MODIFY on the Azure profile (140 from 2026-10-05, 240 before; keyed AZURE_TMS since 2026-10-13)'
    Assert-True (-not $script:Cfg.timing.modifySettleMinimumByQueue.PSObject.Properties[$script:AzureQueue] -and -not $script:Cfg.timing.modifySettleMinimumByQueue.PSObject.Properties[$script:OtherQueue]) 'no queue name is listed - the profile is'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor', 'Get-ModifySettleFloor') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}")
        Assert-True $m.Success "$name exists"
        Invoke-Expression $m.Value
    }
    $cfg = $script:Cfg
    Assert-Equal 100 ([int](Get-ModifySettleFloor -Queues @($script:AzureQueue)).Seconds) 'WM: 100'
    Assert-Equal $script:AzureQueue (Get-ModifySettleFloor -Queues @($script:AzureQueue)).Queue
    Assert-Equal 0 ([int](Get-ModifySettleFloor -Queues @($script:OtherQueue)).Seconds) 'ASB: none'
    Assert-Equal 0 ([int](Get-ModifySettleFloor -Queues @()).Seconds) 'no MODIFYs, no minimum'
    $cfg = [pscustomobject]@{ timing = [pscustomobject]@{ addSettleSeconds = 120 } }
    Assert-Equal 0 ([int](Get-ModifySettleFloor -Queues @($script:AzureQueue)).Seconds) 'key absent: nothing raised'
    # Applied at both MODIFY-stage waits, after the regression floor, only when larger.
    Assert-Match $t 'if \(\$floorR -gt \$roundGap\) \{ \$roundGap = \$floorR \}\s+#[\s\S]{0,400}\$floorM = Get-ModifySettleFloor -Queues @\(\$mods \| ForEach-Object \{ \[string\]\$_\.Queue \}\)\s+if \(\$floorM\.Seconds -gt \$roundGap\) \{ \$roundGap = \$floorM\.Seconds \}' 'the round gap, from the queues of this phase''s MODIFYs'
    Assert-Match $t '\$floorM = Get-ModifySettleFloor -Queues @\(\$closedNow \| ForEach-Object \{ \[string\]\$_\.Queue \}\)\s+if \(\$floorM\.Seconds -gt \$settle\) \{\s+\$settle = \$floorM\.Seconds' 'the after-last settle, from the closed cases'' queues'
    Assert-True ($t.IndexOf('$floorM = Get-ModifySettleFloor -Queues @($closedNow') -lt $t.IndexOf('if ($closedInModifyPhase -eq 0) {')) 'before the all-setup zeroing and the wait'
    $r = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/Run-Tests.ps1'))
    Assert-Match $r 'modifySettleMinimumByQueue = \[pscustomobject\]@\{\}' 'Run-Tests zeroes it'
}

# ---------------------------------------------------------------- the JSON transport (the WM queue's APIM status API, 2026-10-05)
# The WM route's loads live in the Azure TMS, and that TMS is driven through
# an Azure APIM JSON endpoint, not TransportationManager2 SOAP. The shipped
# config names it under statusApi.byQueue.AZURE_TMS (the profile the queue
# carrying it takes through routing.queueProfiles, 2026-10-13) with
# protocol json and the owner's request templates; everything else - the
# transition map, carrier from the load, plan id 9999, the DB poll - is
# shared with the SOAP path. Nothing here opens a socket.
function Get-WmStatusSettings {
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    return (Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $script:AzureQueue))
}

It 'the shipped config drives the queue carrying AZURE_TMS through the APIM JSON endpoint, and the other WM-side queue / LA through TS1 SOAP' {
    $wm = Get-WmStatusSettings
    Assert-Equal 'json' $wm.Protocol
    Assert-Equal 'https://apim-tms-non-prod.azure-api.net/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1' $wm.BaseUrl 'the route, %2F kept exactly as written'
    Assert-Equal 'TMS_APIM_KEY' $wm.CredentialTarget 'its own secret, never the TS1 token'
    Assert-Equal 'Ocp-Apim-Subscription-Key' $wm.SubscriptionKeyHeader
    Assert-Equal 'APIM-NONPROD' $wm.Environment
    foreach ($n in 'returnToOpen', 'tender', 'tenderAccept') { Assert-True ([bool]$wm.JsonTemplates.PSObject.Properties[$n]) "template $n" }
    Assert-Equal 'soap' $script:Set.Protocol 'the shipped section is still the SOAP service'
    Assert-True ($null -eq $script:Set.JsonTemplates) 'and carries no templates'
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    Assert-Equal 'soap' (Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $script:OtherQueue)).Protocol 'ASB: SOAP'
    # .NET keeps an escaped slash in the path - the APIM route depends on it.
    Assert-Equal '/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1' ([uri]$wm.BaseUrl).PathAndQuery '%2F survives [uri]'
    Assert-Match ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'))) 'Invoke-WebRequest -Uri \(\[uri\]\$Url\)' 'and the transport posts the [uri] as is'
}

It 'each JSON body reproduces the owner''s template exactly - arrays stay arrays, objects stay objects, only the placeholders change' {
    $wm = Get-WmStatusSettings
    $open = New-StatusApiJsonBody -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23734518' -Settings $wm -SystemPlanId '9999'
    Assert-Equal '[{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"23734518","updateTypeCode":"LoadReturnToOpen","loadReturnToOpen":[{"transportLoadId":"23734518","planId":"9999"}]}]' $open 'OPEN: a one-element ARRAY, plan id 9999'
    $tender = New-StatusApiJsonBody -Operation 'processTender' -SystemLoadId '23734518' -Settings $wm
    # AUTOACCEPTCTRL_FALSE, not the brief's AUTOACCEPTCTRL_NULL: with NULL every NAFL / HJCS load was accepted the moment it was tendered (run-20261005-193738, 8 of 38 TENDERED cases); FALSE is what holds TENDERED, as on the SOAP side since 2026-09-07.
    Assert-Equal '{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"23734518","updateTypeCode":"Tender","tenderMaintain":{"autoAcceptControlCode":"AUTOACCEPTCTRL_FALSE","loadTenderData":{"transportLoadId":"23734518"}}}' $tender 'TENDERED: an OBJECT, auto-accept OFF'
    $accept = New-StatusApiJsonBody -Operation 'processTenderAccept' -SystemLoadId '23734518' -Settings $wm -CarrierCode 'WENL'
    Assert-Equal '{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"23734518","updateTypeCode":"TenderAccept","tenderMaintain":{"loadTenderData":{"transportLoadId":"23734518","carrierId":"WENL","tenderAcceptedBy":"EDI"}}}' $accept 'TENDER_ACCEPTED: the carrier read from the load, tenderAcceptedBy EDI'
    # The planned template is carried (the brief lists it) but never sent: PLANNED needs no call.
    $planned = ConvertTo-Json -InputObject (Copy-StatusApiJsonNode -Node $wm.JsonTemplates.setLoadToPlanned -Values @{ '{{loadId}}' = '7' }) -Depth 20 -Compress
    Assert-Equal '[{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"7","updateTypeCode":"SetLoadToPlanned","setLoadToPlanned":{"transportLoadId":["7"],"autoTenderLoad":false}}]' $planned 'a bool stays a bool, a one-element array stays an array'
    Assert-Equal 0 (@(Get-StatusTransitionPlan -TargetStatus 'PLANNED')).Count 'PLANNED still makes no call'
    # Placeholders are whole string VALUES: a load id that looks like JSON is data, and nothing is ever spliced into JSON text.
    $odd = New-StatusApiJsonBody -Operation 'processTender' -SystemLoadId '1"},"x":"' -Settings $wm
    Assert-Match $odd '"transportLoadId":"1\\"\},\\"x\\":\\""' 'a hostile id is escaped, not spliced'
    Assert-Throws { New-StatusApiJsonBody -Operation 'processTenderAccept' -SystemLoadId '1' -Settings $wm } 'unfilled placeholders: \{\{carrierId\}\}'
    Assert-Throws { New-StatusApiJsonBody -Operation 'processTender' -SystemLoadId '1' -Settings $script:Set } 'no JSON templates'
    Assert-Throws { Get-StatusApiJsonTemplateName -Operation 'processNothing' } 'no JSON template is mapped'
}

It 'the JSON transport sends the subscription key header and application/json, never Basic auth, and the fake sees which protocol was chosen' {
    $wm = Get-WmStatusSettings
    $r = New-Responder @(@{ Code = 200; Body = '{"status":"accepted"}' })
    $script:JsonSeen = @()
    $inv = { param($Url, $Body, $TimeoutSec, $Protocol) $script:JsonSeen += ,@($Url, $Body, $Protocol); return (& $r.Invoker $Url $Body $TimeoutSec) }
    $res = Invoke-ProcessTender -SystemLoadId '23734518' -Settings $wm -HttpInvoker $inv -Token 'k'
    Assert-True $res.Ok
    Assert-Equal 1 $script:JsonSeen.Count
    Assert-Equal $wm.BaseUrl $script:JsonSeen[0][0] 'the APIM route'
    Assert-Equal 'json' $script:JsonSeen[0][2] 'protocol json reaches the transport'
    Assert-Match $script:JsonSeen[0][1] '^\{"documentActionCode"' 'a JSON body, not an envelope'
    Assert-True ($script:JsonSeen[0][1] -notmatch 'soap:Envelope') 'no SOAP'
    $script:JsonSeen = @()
    $null = Invoke-ProcessTender -SystemLoadId '1' -Settings $script:Set -HttpInvoker $inv -Token 'k'
    Assert-Equal 'soap' $script:JsonSeen[0][2] 'the shipped settings still choose soap'
    Assert-Match $script:JsonSeen[0][1] 'soap:Envelope'
    # The real transport: json = key header + application/json; soap = Basic + SOAPAction + application/xml.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'))
    Assert-Match $t "if \(\`$Protocol -eq 'json'\) \{\s+if \(-not \`$KeyHeader\)[^\n]*\n\s+\`$headers = @\{ \`$KeyHeader = \`$Token \}\s+\`$contentType = 'application/json'" 'json headers'
    Assert-Match $t "'Authorization' = `"Basic \`$Token`"\s+'SOAPAction'    = '`"`"'[^\n]*\n\s+\}\s+\`$contentType = 'application/xml'" 'soap headers unchanged'
}

It 'a JSON failure is the HTTP code plus the body verbatim: a 4xx is not retried, a 5xx and a transport failure are' {
    $fast = Get-WmStatusSettings
    $fast.InitialDelaySeconds = 0; $fast.BackoffMultiplier = 1
    $r = New-Responder @(@{ Code = 400; Body = '{"errors":[{"message":"Load 23734518 is not in a tenderable state"}]}' })
    $res = Invoke-ProcessTender -SystemLoadId '23734518' -Settings $fast -HttpInvoker $r.Invoker -Token 'k'
    Assert-True (-not $res.Ok)
    Assert-Equal 1 $res.Attempt 'a 400 is the request being understood and rejected - one attempt'
    Assert-Equal 'HTTP 400: {"errors":[{"message":"Load 23734518 is not in a tenderable state"}]}' $res.Error 'verbatim, never summarised'
    Assert-True (-not $res.IsUserException) 'no SOAP userException concept'
    $r = New-Responder @(@{ Code = 502; Body = 'Bad Gateway' }, @{ Code = 200; Body = '{}' })
    $res = Invoke-ProcessTender -SystemLoadId '23734518' -Settings $fast -HttpInvoker $r.Invoker -Token 'k'
    Assert-True $res.Ok 'a 5xx is retried and the retry succeeds'
    Assert-Equal 2 $res.Attempt
    $r = New-Responder @(@{ Code = 0; Body = ''; Transport = 'The operation has timed out' }, @{ Code = 200; Body = '' })
    $res = Invoke-ProcessTender -SystemLoadId '23734518' -Settings $fast -HttpInvoker $r.Invoker -Token 'k'
    Assert-True $res.Ok 'a timeout is retried'
    Assert-Equal 2 $res.Attempt
    # A 2xx is taken at the HTTP level only - as for SOAP, the CUR_OPTLSTAT_ID poll is the proof.
    Assert-Equal '' (Get-StatusApiJsonErrorText -StatusCode 200 -Body '{"status":"rejected"}' -Transport '')
    Assert-Equal 'HTTP 404 with an empty body' (Get-StatusApiJsonErrorText -StatusCode 404 -Body '' -Transport '')
    Assert-Equal 'The operation has timed out' (Get-StatusApiJsonErrorText -StatusCode 0 -Body '' -Transport 'The operation has timed out')
}

It 'the accept on the JSON path still refuses to run without a carrier from the load - nothing is sent' {
    $wm = Get-WmStatusSettings
    $r = New-Responder @(@{ Code = 200; Body = '{}' })
    $none = { param($LoadId) return '' }
    $res = Invoke-ProcessTenderAccept -SystemLoadId '23734518' -Settings $wm -HttpInvoker $r.Invoker -CarrierReader $none -Token 'k'
    Assert-True (-not $res.Ok)
    Assert-Equal 0 $r.State.Calls.Count 'no HTTP call'
    Assert-Match $res.Error 'carrier' 'the carrier rule, same as SOAP'
    # And the whole walk to TENDER_ACCEPTED through Set-ShipmentStatus on the JSON settings: tender, accept, each verified by the poll.
    # A fake APIM plus a fake WM database that move together, keyed on the
    # body's updateTypeCode (New-FakeSystem keys on the SOAP operation names).
    $state = [pscustomobject]@{ Status = 'PLANNED'; Bodies = @() }
    $apim = {
        param($Url, $Body, $TimeoutSec, $Protocol)
        $state.Bodies += $Body
        if ($Protocol -ne 'json') { throw "the WM settings must choose json, got '$Protocol'" }
        if ($Body -match '"updateTypeCode":"TenderAccept"') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match '"updateTypeCode":"LoadReturnToOpen"') { $state.Status = 'OPEN' }
        elseif ($Body -match '"updateTypeCode":"Tender"') { $state.Status = 'TENDERED' }
        return [pscustomobject]@{ StatusCode = 200; Body = '{"status":"accepted"}'; Transport = '' }
    }.GetNewClosure()
    $wmDb = { param($Ship) return $state.Status }.GetNewClosure()
    $res = Set-ShipmentStatus -ShipmentNumber '95004764' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm `
                -SystemLoadId '23734518' -HttpInvoker $apim -StatusReader $wmDb `
                -CarrierReader { param($LoadId) 'WENL' } -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok "walk ok: $($res.Error)"
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 2 @($res.Calls).Count 'processTender then processTenderAccept'
    Assert-Match ([string]$state.Bodies[0]) '"updateTypeCode":"Tender"'
    Assert-Match ([string]$state.Bodies[1]) '"carrierId":"WENL"' 'the accept carried the carrier read from the load'
    # OPEN the same way: one LoadReturnToOpen with plan id 9999.
    $state.Status = 'PLANNED'; $state.Bodies = @()
    $res = Set-ShipmentStatus -ShipmentNumber '95004764' -TargetStatus 'OPEN' -Settings $wm `
                -SystemLoadId '23734518' -HttpInvoker $apim -StatusReader $wmDb -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok "open ok: $($res.Error)"
    Assert-Equal 'OPEN' $res.StatusReached
    Assert-Equal 1 @($state.Bodies).Count
    Assert-Match ([string]$state.Bodies[0]) '^\[\{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"23734518","updateTypeCode":"LoadReturnToOpen","loadReturnToOpen":\[\{"transportLoadId":"23734518","planId":"9999"\}\]\}\]$'
}

It 'the secret for a byQueue status API is its own: TMS_APIM_KEY from the environment or Credential Manager, the TS1 token untouched' {
    $wm = Get-WmStatusSettings
    Assert-Equal 'TMS_APIM_KEY' (Get-StatusApiCredentialTarget -Settings $wm)
    Assert-Equal 'TMS_STATUS_API' (Get-StatusApiCredentialTarget -Settings $script:Set)
    $saved = @{}
    foreach ($n in 'TMS_APIM_KEY', 'TMS_APIM_KEY_TOKEN', 'TMS_STATUS_API_TOKEN') { $saved[$n] = [Environment]::GetEnvironmentVariable($n); [Environment]::SetEnvironmentVariable($n, $null) }
    try {
        Assert-Equal '' (Get-StatusApiEnvToken -Target 'TMS_APIM_KEY') 'nothing set'
        [Environment]::SetEnvironmentVariable('TMS_APIM_KEY', 'apim-secret')
        Assert-Equal 'apim-secret' (Get-StatusApiEnvToken -Target 'TMS_APIM_KEY') 'the bare variable tools/tms_load.py reads'
        Assert-Equal 'apim-secret' (Get-StatusApiToken -Settings $wm) 'resolved for the WM settings'
        Assert-True (Test-StatusApiTokenAvailable -Settings $wm)
        Assert-Equal '' (Get-StatusApiEnvToken -Target 'TMS_STATUS_API') 'the TS1 target never reads TMS_APIM_KEY'
        [Environment]::SetEnvironmentVariable('TMS_STATUS_API_TOKEN', 'ts1-token')
        Assert-Equal 'ts1-token' (Get-StatusApiEnvToken -Target 'TMS_STATUS_API') 'TMS_STATUS_API_TOKEN as ever'
        Assert-Equal 'apim-secret' (Get-StatusApiToken -Settings $wm) 'and the WM settings do not pick the TS1 token up'
        [Environment]::SetEnvironmentVariable('TMS_APIM_KEY', $null)
        [Environment]::SetEnvironmentVariable('TMS_APIM_KEY_TOKEN', 'via-suffix')
        Assert-Equal 'via-suffix' (Get-StatusApiEnvToken -Target 'TMS_APIM_KEY') '<target>_TOKEN works too'
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
    }
}

It 'Send-Payloads resolves the queue for its parallel status workers too, and names the protocol in the header' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'param\(\$Sync, \$RepoRoot, \$ConfigPath, \$Token, \$LoadDbPassword, \$LoadIdMap, \$WorkerIndex, \$Queue\)' 'the worker takes the queue'
    Assert-Match $t 'if \(\$Queue\) \{ \$cfg = Resolve-HarnessConfigForQueue -Config \$cfg -Queue \$Queue \}\s+\$settings = Get-StatusApiSettings -Config \$cfg' 'and resolves before building its settings and readers'
    Assert-Match $t '\.AddArgument\(\$w\)\.AddArgument\(\$workerQueue\)' 'the main thread passes it'
    Assert-Match $t '\[\$\(\$statusSettings\.Protocol\)\]' 'the header line names the protocol'
    $s = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Set-ShipmentStatus.ps1'))
    Assert-Match $s '\[string\] \$Queue = ''''' 'the standalone script takes -Queue'
    Assert-Match $s 'if \(\$settings\.Protocol -eq ''json''\) \{\s+Write-Host \(New-StatusApiJsonBody' 'and previews JSON bodies under -WhatIfEnvelope'
}

It 'a json section without its templates is refused before any call, naming what it needs' {
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $bad = $cfg.PSObject.Copy()
    $bad.statusApi = $cfg.statusApi.PSObject.Copy()
    $bad.statusApi | Add-Member -NotePropertyName 'protocol' -NotePropertyValue 'json' -Force
    Assert-Throws { Get-StatusApiSettings -Config $bad } 'json\.templates is missing'
    $bad.statusApi | Add-Member -NotePropertyName 'json' -NotePropertyValue ([pscustomobject]@{ templates = [pscustomobject]@{ tender = @{} } }) -Force
    Assert-Throws { Get-StatusApiSettings -Config $bad } "no 'returnToOpen' template"
    $bad.statusApi.protocol = 'grpc'
    Assert-Throws { Get-StatusApiSettings -Config $bad } 'not supported - soap or json'
}

It 'a missing status API secret stops a run BEFORE its first ADD, and the token cache survives StrictMode (run-20261005: died 180 s and 12 ADDs in)' {
    # The runner sets StrictMode Latest; a never-set $script: variable then
    # throws on read. Test-StatusApiTokenAvailable must not touch the cache
    # that way, and Get-StatusApiToken must create it before reading it.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'))
    Assert-Match $t "if \(-not \(Test-Path 'variable:script:StatusApiTokens'\)\) \{ \`$script:StatusApiTokens = @\{\} \}" 'the cache is created with Test-Path, not "$null -eq"'
    Assert-Match $t "if \(\(Test-Path 'variable:script:StatusApiTokens'\) -and \`$script:StatusApiTokens\.ContainsKey" 'and probed the same way'
    Assert-True ($t -notmatch '\$null -eq \$script:StatusApiTokens?\b') 'no bare read of the cache anywhere'
    $wm = Get-WmStatusSettings
    $saved = @{}
    foreach ($n in 'TMS_APIM_KEY', 'TMS_APIM_KEY_TOKEN') { $saved[$n] = [Environment]::GetEnvironmentVariable($n); [Environment]::SetEnvironmentVariable($n, $null) }
    try {
        $r = powershell -NoProfile -NonInteractive -Command "Set-StrictMode -Version Latest; `$ErrorActionPreference='Stop'; . '$RepoRoot/lib/Harness.Common.ps1'; . '$RepoRoot/lib/StatusApi.Common.ps1'; `$s = [pscustomobject]@{ CredentialTarget = 'TMS_APIM_KEY_NOT_A_REAL_TARGET'; Protocol = 'json' }; if (Test-StatusApiTokenAvailable -Settings `$s) { 'AVAILABLE' } else { 'NOT-AVAILABLE' }" 2>&1
        Assert-Equal 'NOT-AVAILABLE' (($r | Out-String).Trim()) 'under StrictMode, in a fresh process, no throw'
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
    }
    # Send-Payloads: the secret is resolved before the first message, like the database password.
    $sp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    # (since 2026-10-06 the family lines sit between the header and the check; since 2026-10-08 a case counts when it is off its family's landing status and the family is pushed - Test-RowNeedsCall)
    Assert-Match $sp "\`$statusSettings = Get-StatusApiSettings -Config \`$cfg\s+Write-Host[^\n]*\n(?:\s*\`$otherFams[^\n]*\n\s*foreach[^\n]*\n(?:[^\n]*\n){0,3}?\s*\}\n)?(?:\s*#[^\n]*\n)*\s*\`$needsCall = @\(\`$manifest \| Where-Object \{ Test-RowNeedsCall \`$_ \}\)\.Count\s+if \(\`$needsCall -gt 0 -and -not \`$StatusToken -and -not \(Test-StatusApiTokenAvailable -Settings \`$statusSettings\)\) \{" 'checked right after the settings, before any send'
    Assert-True ($sp.IndexOf('$needsCall = @($manifest') -lt $sp.IndexOf('$readers = New-LoadDbReaders')) 'before the readers, and therefore before the first message'
    Assert-Match $sp 'is not set, and \$needsCall case\(s\) in this run need a status call\. Nothing was sent\.' 'the message says nothing went out'
    Assert-Match $sp 'cmdkey /generic:\$tgt /user:api /pass' 'and names the fix'
    # The UI says up front whether a byQueue status API''s own secret resolves.
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    # Per QUEUE an entry applies to (an entry is keyed by a profile since 2026-10-13 - tests/18).
    Assert-Match $ui "foreach \(\`$qn in @\(Get-QueuesForRuleKey -Config \`$cfg -Key \`$qe\.Name\)\) \{\s+if \(-not \(Test-QueueSectionOverride -Config \`$cfg -Queue \`$qn -Section 'statusApi'\)\) \{ continue \}" 'per byQueue entry, per queue it applies to'
    Assert-Match $ui 'secret NOT resolvable; a run on this queue will stop before its first ADD' 'with the consequence spelled out'
}

It 'a load found OFF the walk''s ladder before any call is failed BY NAME with nothing sent (run-20261005-193738: five DD loads at OPEN were tendered anyway)' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $atOpen = { param($Ship) return '300' }
    foreach ($target in 'TENDERED', 'TENDER_ACCEPTED') {
        $res = Set-ShipmentStatus -ShipmentNumber '95004920' -TargetStatus $target -Settings $script:Set `
                    -SystemLoadId '23734678' -HttpInvoker $r.Invoker -StatusReader $atOpen `
                    -CarrierReader { param($LoadId) 'WENL' } -Sleeper $script:NoSleep
        Assert-True (-not $res.Ok) "$target from OPEN is a failure"
        Assert-Equal 'OPEN' $res.StatusReached 'the status it was found at, by name'
        Assert-Match $res.Error 'already at OPEN before any call' 'said up front'
        Assert-Match $res.Error 'Nothing sent' 'and nothing went out'
        Assert-Match $res.Error 'PLANNED -> TENDERED -> TENDER_ACCEPTED ladder' 'the ladder it is off'
    }
    Assert-Equal 0 $r.State.Calls.Count 'no HTTP call at all'
    # The other direction: a TENDERED load asked to return to OPEN is off that ladder too.
    $atTendered = { param($Ship) return '310' }
    $res = Set-ShipmentStatus -ShipmentNumber '95004920' -TargetStatus 'OPEN' -Settings $script:Set `
                -SystemLoadId '23734678' -HttpInvoker $r.Invoker -StatusReader $atTendered -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok); Assert-Equal 'TENDERED' $res.StatusReached; Assert-Equal 0 $r.State.Calls.Count
    # An unreadable status ('' - no row yet) still goes through the walk and lets its own verification speak.
    $blank = { param($Ship) return '' }
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '95004920' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23734678' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True $res.Ok 'from PLANNED the walk is unchanged'
    $res = Set-ShipmentStatus -ShipmentNumber '95004920' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23734678' -HttpInvoker $r.Invoker -StatusReader $blank -Sleeper $script:NoSleep
    Assert-Equal 1 $r.State.Calls.Count 'a blank read is not "off the ladder" - the call is made and the poll decides'
}

It 'the per-queue ADD minimum (WM 95 s; 140 until 2026-11-05) applies to the wait before the setup round, after the regression floor, only raising' {
    # run-20261005-193738: the last ADD block's second stops went out 150-215 s
    # after their ADDs and five of those twelve loads were at OPEN before any
    # push; the blocks that had had 4-5 minutes all held PLANNED.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'if \(\$floorR -gt \$setupGap\) \{ \$setupGap = \$floorR;[^\n]*\n\s+if \(\$addsSentNow\.Count -gt 0 -and \$setupGap -gt 0\) \{\s+(?:#[^\n]*\n\s+)+\$floorA = Get-AddSettleFloor -Queues @\(\$addsSentNow \| ForEach-Object \{ \[string\]\$_\.Queue \}\)\s+if \(\$floorA\.Seconds -gt \$setupGap\) \{ \$setupGap = \$floorA\.Seconds; \$setupGapKey = "timing\.addSettleMinimumByQueue - at least \$\(\$floorA\.Seconds\)s after an ADD to \$\(\$floorA\.Queue\) before its setup message" \}' 'after the regression floor, before the wait, from the ADDs'' queues'
    Assert-True ($t.IndexOf('$floorA = Get-AddSettleFloor') -lt $t.IndexOf('Waiting ${setupGap}s ($setupGapKey) for TMS to plan them before the setup messages')) 'before the Start-Sleep'
    foreach ($name in 'Get-QueueSettleFloor', 'Get-AddSettleFloor') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}"); Assert-True $m.Success "$name exists"; Invoke-Expression $m.Value
    }
    $cfg = $script:Cfg
    Assert-Equal 95 ([int](Get-AddSettleFloor -Queues @($script:AzureQueue)).Seconds) 'WM: 95 - under the 150 s regression setup gap, so a matrix keeps 150 and only a single test (60) is raised; addSettleByQueue is NOT applied here'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @($script:OtherQueue)).Seconds) 'ASB: the setup gap stands'
}

# A real APIM answer from 2026-10-05 23:06 UTC: HTTP 200, and TMS refused the tender inside the body.
$script:ApimRejectedBody = '{"creationDateTime":"2026-10-05T23:06:36.5730601Z","documentStatusCode":"ORIGINAL","documentActionCode":"ADD","lastUpdateDateTime":"2026-10-05T23:06:36.5730601Z","applicationReceiptAcknowledgementId":"b8e2006d-e67b-4ef9-8dbb-f860a0bd5df0","applicationResponseMessageHeaderLevel":{"applicationResponseStatusCode":"ERROR","originalEntityId":{"entityId":"b1e4ed3c-763c-4868-866d-27021b6a6dad-dpingestion-20261005230636515-QbZMB"},"applicationResponseErrorOrWarning":[{"errorOrWarningCodeDescription":[{"value":"Invalid status transition: Cannot tender or update tender for load 23734580: The load is either suspended or not a built load","languageCode":"en"}],"originOfErrorOrWarning":{"primaryId":"23734580"}}],"extensions":{"entity":"transportLoadUpdate","realm":"b1e4ed3c-763c-4868-866d-27021b6a6dad","messageId":"b1e4ed3c-763c-4868-866d-27021b6a6dad-dpingestion-20261005230636515-QbZMB"},"detailedResponseStatusCode":"ERROR","originSystemOfAcknowledgement":"exec-tm"},"applicationResponseDocumentLevel":[{"applicationResponseStatusCode":"ERROR","originalDocumentCreationDateTime":"2026-10-05T23:06:36.515275323Z","originalDocumentActionCode":"CHANGE_BY_REFRESH","originalEntityId":{"entityId":"23734580"},"detailedResponseStatusCode":"ERROR"}]}'

It 'APIM answers 200 even when TMS refuses: a body with applicationResponseStatusCode ERROR is a rejection - failed at once, message verbatim, never retried, no 120 s poll' {
    $msg = 'Invalid status transition: Cannot tender or update tender for load 23734580: The load is either suspended or not a built load'
    Assert-Equal $msg (Get-StatusApiJsonBodyError -Body $script:ApimRejectedBody) 'the reason, verbatim'
    Assert-Equal "rejected (HTTP 200, applicationResponseStatusCode ERROR): $msg" (Get-StatusApiJsonErrorText -StatusCode 200 -Body $script:ApimRejectedBody -Transport '')
    Assert-Equal '' (Get-StatusApiJsonBodyError -Body '{"applicationResponseMessageHeaderLevel":{"applicationResponseStatusCode":"SUCCESS"}}') 'SUCCESS is not a rejection'
    Assert-Equal '' (Get-StatusApiJsonBodyError -Body '{"status":"accepted"}') 'no such status = not a rejection (the poll decides)'
    Assert-Equal '' (Get-StatusApiJsonBodyError -Body 'not json at all') 'nor is noise'
    Assert-Match (Get-StatusApiJsonBodyError -Body '{"applicationResponseMessageHeaderLevel":{"applicationResponseStatusCode":"ERROR"}}') '"ERROR"' 'ERROR with no message: the whole body'
    Assert-Match (Get-StatusApiJsonBodyError -Body '{"x": "applicationResponseStatusCode":"ERROR"') 'applicationResponseStatusCode' 'unparseable but says ERROR: the whole body'
    Assert-Equal 'a | b' (Get-StatusApiJsonBodyError -Body '{"applicationResponseDocumentLevel":[{"detailedResponseStatusCode":"ERROR","applicationResponseErrorOrWarning":[{"errorOrWarningCodeDescription":[{"value":"a"},{"value":"b"}]}]}]}') 'every message, document level too'
    $fast = Get-WmStatusSettings
    $fast.InitialDelaySeconds = 0; $fast.BackoffMultiplier = 1
    $r = New-Responder @(@{ Code = 200; Body = $script:ApimRejectedBody })
    $res = Invoke-ProcessTender -SystemLoadId '23734580' -Settings $fast -HttpInvoker $r.Invoker -Token 'k'
    Assert-True (-not $res.Ok) 'a 200 with ERROR in it is a failure'
    Assert-Equal 1 $res.Attempt 'never retried'
    Assert-True $res.IsUserException 'a rejection, like a SOAP userException'
    Assert-Match $res.Error 'not a built load' 'the reason is the error'
    Assert-Equal $script:ApimRejectedBody $res.Body 'and the whole body is kept'
    # Through the walk: fails on the call, no poll (a Sleeper that counts proves it).
    $script:RejPolls = 0
    $counting = { param($Seconds) $script:RejPolls++ }
    $res = Set-ShipmentStatus -ShipmentNumber '95004821' -TargetStatus 'TENDERED' -Settings $fast `
                -SystemLoadId '23734580' -HttpInvoker $r.Invoker -StatusReader { param($Ship) '305' } -Sleeper $counting -Token 'k'
    Assert-True (-not $res.Ok)
    Assert-Match $res.Error 'not a built load'
    Assert-Equal 0 $script:RejPolls 'no 120 s wait for a status that was refused up front'
}

It 'the pause between pushes is 2 s on the queue carrying AZURE_TMS (its own byQueue value), 5 s on the other WM-side queue, and is taken only after a case that actually called the API' {
    # Owner, 2026-10-05, after a 17-minute status phase (run-20261005-193738)
    # where the 5 s pause was 65% of the time: "do 1 and 2".
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    Assert-Equal 2 ([int](Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $script:AzureQueue)).PushGapSeconds) 'the Azure queue: 2 s (statusApi.byQueue.AZURE_TMS.pushGapSeconds)'
    Assert-Equal 5 ([int](Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $script:OtherQueue)).PushGapSeconds) 'ASB: the shipped 5 s (2026-09-14) stands'
    Assert-Equal 5 ([int]$script:Set.PushGapSeconds) 'unresolved: 5'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t '\$lastCaseCalled = \$false\s+foreach \(\$row in \$pushList\) \{\s+if \(Test-Cancelled\) \{ break \}\s+if \(\$gap -gt 0 -and \$pushedSoFar -gt 0 -and \$lastCaseCalled\) \{ Start-Sleep -Seconds \$gap \}' 'the pause is owed only after a case that called'
    Assert-Match $t '\$lastCaseCalled = \[bool\]\(\$sres -and \$sres\.PSObject\.Properties\[''Calls''\] -and @\(\$sres\.Calls\)\.Count -gt 0\)\s+\$regressionRows \+= \(Write-CaseOutcome' 'decided from the case''s own Calls, after every outcome (pushed, PLANNED, NOT PUSHED, refused)'
    # The result objects the flag reads: a PLANNED case and a refused case carry no calls; a pushed case does.
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $planned = Set-ShipmentStatus -ShipmentNumber '1' -TargetStatus 'PLANNED' -Settings $script:Set -SystemLoadId '1' -HttpInvoker $r.Invoker -StatusReader { param($S) '305' } -Sleeper $script:NoSleep
    Assert-Equal 0 @($planned.Calls).Count 'PLANNED: no call, so no pause after it'
    $refused = Set-ShipmentStatus -ShipmentNumber '1' -TargetStatus 'TENDERED' -Settings $script:Set -SystemLoadId '1' -HttpInvoker $r.Invoker -StatusReader { param($S) '300' } -Sleeper $script:NoSleep
    Assert-Equal 0 @($refused.Calls).Count 'refused off the ladder: no call, no pause'
    $f = New-FakeSystem
    $pushed = Set-ShipmentStatus -ShipmentNumber '1' -TargetStatus 'TENDERED' -Settings $script:Set -SystemLoadId '1' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-Equal 1 @($pushed.Calls).Count 'a push: one call, the pause follows'
}

It 'the queue carrying AZURE_TMS has its own wait after the last MODIFY round: 100 s (150 until 2026-10-15) replaces the shipped value, applied before the single-test rule and the floors; the other WM-side queue keeps the shipped 100' {
    # Owner, 2026-10-05 evening: "after modify i need to only wait 150 secs ... this is for pcs.wm.i2.payload queue only".
    Assert-Equal 100 ([int]$script:Cfg.timing.afterLastModifySettleByQueue.'AZURE_TMS') 'config.json: the Azure profile 100 (150 until 2026-10-15)'
    Assert-True (-not $script:Cfg.timing.afterLastModifySettleByQueue.PSObject.Properties[$script:AzureQueue] -and -not $script:Cfg.timing.afterLastModifySettleByQueue.PSObject.Properties[$script:OtherQueue]) 'no queue name is listed'
    Assert-Equal 100 ([int]$script:Cfg.timing.afterLastModifySettleSeconds) 'the shipped value stands for the other queues - 100 too since 2026-10-15 ("and in asb queue"; 260 before)'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor') { $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}"); Assert-True $m.Success "$name exists"; Invoke-Expression $m.Value }
    $cfg = $script:Cfg
    Assert-Equal 100 ([int](Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @($script:AzureQueue)).Seconds) 'WM: 100'
    Assert-Equal 0 ([int](Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @($script:OtherQueue)).Seconds) 'ASB: none -> the shipped 100 stands'
    # Order at the call site: shipped value, then the queue's own value, then the single-test rule, then the floors.
    Assert-Match $t "\`$settleKey = 'timing\.afterLastModifySettleSeconds'\s+(?:#[^\n]*\n\s+)+\`$byQ = Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @\(\`$closedNow \| ForEach-Object \{ \[string\]\`$_\.Queue \}\)\s+if \(\`$byQ\.Seconds -gt 0\) \{ \`$settle = \`$byQ\.Seconds;[^\n]*\n\s+#[^\n]*\n\s+\`$oneCase = Get-SingleTestSettleSeconds" 'replaces the shipped value, before the single-test rule'
    Assert-True ($t.IndexOf("Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue'") -lt $t.IndexOf('$floorM = Get-ModifySettleFloor -Queues @($closedNow')) 'and before the floors, which may still raise it'
}

# ---------------------------------------------------------------- walks from OPEN (2026-10-08)
function New-FakeApim {
    # A fake APIM plus a fake WM database that move together, keyed on the
    # body's updateTypeCode, with a carrier that appears only once the load
    # is PLANNED (the owner's OPEN loads carry none - probed 2026-10-06).
    param([string]$Start = 'OPEN', [string]$CarrierWhenPlanned = 'WENL')
    $state = [pscustomobject]@{ Status = $Start; Bodies = @(); CarrierWhenPlanned = $CarrierWhenPlanned; CarrierReads = 0 }
    $apim = {
        param($Url, $Body, $TimeoutSec, $Protocol)
        $state.Bodies += $Body
        if ($Protocol -ne 'json') { throw "the WM settings must choose json, got '$Protocol'" }
        if ($Body -match '"updateTypeCode":"TenderAccept"') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match '"updateTypeCode":"LoadReturnToOpen"') { $state.Status = 'OPEN' }
        elseif ($Body -match '"updateTypeCode":"SetLoadToPlanned"') { $state.Status = 'PLANNED' }
        elseif ($Body -match '"updateTypeCode":"Tender"') { $state.Status = 'TENDERED' }
        return [pscustomobject]@{ StatusCode = 200; Body = '{"status":"accepted"}'; Transport = '' }
    }.GetNewClosure()
    $db = { param($Ship) return $state.Status }.GetNewClosure()
    $carrier = {
        param($LoadId)
        $state.CarrierReads++
        if ($state.Status -eq 'OPEN') { return '' }
        return $state.CarrierWhenPlanned
    }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $apim; Reader = $db; CarrierReader = $carrier; State = $state }
}

It 'a load whose ADD landed at OPEN is pushed up from there: setLoadToPlanned, then tender, then accept, each verified - the carrier read after the planning step (owner, 2026-10-08: "i want all status")' {
    $wm = Get-WmStatusSettings
    foreach ($target in 'PLANNED', 'TENDERED', 'TENDER_ACCEPTED', 'OPEN') {
        $f = New-FakeApim
        $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus $target -Settings $wm -FromStatus 'OPEN' `
                    -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader `
                    -Sleeper $script:NoSleep -Token 'k'
        Assert-True $res.Ok "$target from OPEN: $($res.Error)"
        Assert-Equal $target $res.StatusReached
        $types = @($f.State.Bodies | ForEach-Object { if ($_ -match '"updateTypeCode":"([A-Za-z]+)"') { $Matches[1] } })
        switch ($target) {
            'OPEN'            { Assert-Equal '' ($types -join ';') 'OPEN is where the ADD left it - no call' }
            'PLANNED'         { Assert-Equal 'SetLoadToPlanned' ($types -join ';') 'one planning call' }
            'TENDERED'        { Assert-Equal 'SetLoadToPlanned;Tender' ($types -join ';') 'planned first, then tendered' }
            'TENDER_ACCEPTED' { Assert-Equal 'SetLoadToPlanned;Tender;TenderAccept' ($types -join ';') 'all three, in order' }
        }
        Assert-Equal $types.Count @($res.Calls).Count 'every call on the result'
        if ($target -eq 'TENDER_ACCEPTED') {
            Assert-Match ([string]$f.State.Bodies[2]) '"carrierId":"WENL"' 'the accept carried the carrier the planning step put on the load'
            Assert-Equal 1 $f.State.CarrierReads 'read once, after the planning step, before the tender'
        } else {
            Assert-Equal 0 $f.State.CarrierReads 'no accept, no carrier lookup'
        }
    }
    # The planning body is the owner's template with the load id in, as an array.
    $f = New-FakeApim
    $null = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'PLANNED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-Equal '[{"documentActionCode":"CHANGE_BY_REFRESH","transportLoadUpdateId":"23737571","updateTypeCode":"SetLoadToPlanned","setLoadToPlanned":{"transportLoadId":["23737571"],"autoTenderLoad":false}}]' ([string]$f.State.Bodies[0])
}

It 'a walk from OPEN holds the tender back when the load has no carrier once PLANNED - the load is left PLANNED, nothing more sent' {
    $wm = Get-WmStatusSettings
    $f = New-FakeApim -CarrierWhenPlanned ''
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader `
                -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res.Ok)
    Assert-Equal 1 @($f.State.Bodies).Count 'the planning call went out, the tender never did'
    Assert-Match ([string]$f.State.Bodies[0]) 'SetLoadToPlanned'
    Assert-Equal 'PLANNED' $res.StatusReached 'where it was left, by name'
    Assert-Match $res.Error 'carrier' 'the carrier rule'
    Assert-Match $res.Error 'set to PLANNED and nothing more was sent' 'what happened, honestly'
    Assert-Match $res.Error 'tender was held back' 'and why'
    # TENDERED (no accept in the plan) never looks the carrier up - as on the SSM path.
    $f2 = New-FakeApim -CarrierWhenPlanned ''
    $res2 = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f2.Invoker -StatusReader $f2.Reader -CarrierReader $f2.CarrierReader `
                -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res2.Ok $res2.Error
    Assert-Equal 0 $f2.State.CarrierReads
}

It 'a walk from OPEN meets the load where it is: already PLANNED skips the planning step, already at the target sends nothing, past it or off the ladder is refused by name' {
    $wm = Get-WmStatusSettings
    # Found PLANNED (a re-push after -Resume, or TMS planned it itself): the tender goes straight out.
    $f = New-FakeApim -Start 'PLANNED'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok $res.Error
    Assert-Equal 1 @($f.State.Bodies).Count
    Assert-Match ([string]$f.State.Bodies[0]) '"updateTypeCode":"Tender"'
    Assert-Match $res.Note 'setLoadToPlanned skipped - the load was already at PLANNED'
    # Already at the target: nothing sent.
    $f = New-FakeApim -Start 'TENDERED'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok; Assert-Equal 0 @($f.State.Bodies).Count; Assert-Match $res.Note 'already at TENDERED before any call'
    # Past it: TENDERED wanted, TENDER_ACCEPTED found - failed by name, nothing sent.
    $f = New-FakeApim -Start 'TENDER_ACCEPTED'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res.Ok); Assert-Equal 0 @($f.State.Bodies).Count; Assert-Match $res.Error 'PAST the required TENDERED'
    # Off the ladder: PLANNED wanted (OPEN -> PLANNED), TENDERED found.
    $f = New-FakeApim -Start 'TENDERED'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'PLANNED' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res.Ok); Assert-Equal 0 @($f.State.Bodies).Count
    Assert-Match $res.Error 'already at TENDERED before any call - not on the OPEN -> PLANNED ladder'
    # And OPEN found when OPEN is wanted: verified, no call (the ADD-landed case).
    $f = New-FakeApim -Start 'OPEN'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'OPEN' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok; Assert-Equal 'OPEN' $res.StatusReached; Assert-Equal 0 @($f.State.Bodies).Count
    # A load NOT at OPEN when OPEN is wanted fails by name, still without a call.
    $f = New-FakeApim -Start 'PLANNED'
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'OPEN' -Settings $wm -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res.Ok); Assert-Equal 0 @($f.State.Bodies).Count; Assert-Match $res.Error 'reached PLANNED.*instead of OPEN'
}

It 'the SSM walk from PLANNED is untouched by the from-status: the same ladders, the same calls, the carrier still read up front' {
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set -FromStatus 'PLANNED' `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 2 $f.State.Bodies.Count 'tender, accept - never a planning call on an SSM load'
    Assert-True (($f.State.Bodies -join '') -notmatch 'setLoadToPlanned') 'no planning call on the SOAP side'
    $f = New-FakeSystem -Start 'OPEN'
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok); Assert-Match $res.Error 'PLANNED -> TENDERED -> TENDER_ACCEPTED ladder' 'an SSM load found at OPEN is still off its ladder (run-20261005-193738)'
    Assert-Equal 0 $f.State.Bodies.Count
}

It 'setLoadToPlanned on the SOAP side exists only once config names the operation: with it blank a walk from OPEN fails by name with nothing sent, never a guessed operation' {
    # The shipped SOAP section carries a BLANK operations.setLoadToPlanned
    # .operationName until tools/Probe-StatusApiOperation.ps1 -For
    # setLoadToPlanned has shown TS1 accepts one (2026-11-02).
    Assert-Equal '' ([string]$script:Set.SetLoadToPlannedOperationName) 'shipped blank - the name is TS1''s to confirm'
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDERED' -Settings $script:Set -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $r.Invoker -StatusReader { param($S) '300' } -Sleeper $script:NoSleep -Token 'x'
    Assert-True (-not $res.Ok)
    Assert-Equal 0 $r.State.Calls.Count 'no HTTP call'
    Assert-Match $res.Error 'operation setLoadToPlanned has no SOAP operation name configured' 'named'
    Assert-Match $res.Error 'config\.statusApi\.operations\.setLoadToPlanned\.operationName' 'and where it goes'
    Assert-Match $res.Error 'Probe-StatusApiOperation\.ps1 -For setLoadToPlanned' 'and what finds it'
    Assert-Match $res.Error 'Nothing sent'
    Assert-Equal 'setLoadToPlanned' $res.Calls[0].Operation 'the refused step is on the result'
    Assert-Throws { New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '1' -SystemPlanId '9999' } 'no SOAP operation name configured' 'and the envelope builder itself refuses it'
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings $script:Set -Operation 'setLoadToPlanned')) 'so Generate / Send refuse such a run before anything is sent'
}

function New-SoapPlanningSettings {
    # The shipped SOAP settings with a planning operation name, as config
    # .statusApi.operations.setLoadToPlanned will carry once probed.
    param([string]$Name = 'processSetLoadToPlanned', [string]$Element = '', [string]$Envelope = '')
    $s = $script:Set.PSObject.Copy()
    $s.SetLoadToPlannedOperationName = $Name
    $s.SetLoadToPlannedElement = $Element
    $s.SetLoadToPlannedEnvelope = $Envelope
    return $s
}

It 'a SOAP status API with operations.setLoadToPlanned configured walks a load up from OPEN through the SOAP calls - the same ladder, the same carrier rules as the JSON (WM) path (owner, 2026-11-02: "use the soap calls we use for modify ... same rules as wm queues in terms of carrier id")' {
    $soap = New-SoapPlanningSettings
    Assert-True (Test-StatusApiOperationAvailable -Settings $soap -Operation 'setLoadToPlanned') 'configured = available'
    Assert-Equal 'processTender,processTenderAccept,ProcessLoadReturnToOpen,setLoadToPlanned' ((Get-StatusApiSoapOperations -Settings $soap) -join ',')
    Assert-Equal 'processTender,processTenderAccept,ProcessLoadReturnToOpen' ((Get-StatusApiSoapOperations -Settings $script:Set) -join ',') 'blank = the three built-in envelopes'
    # The envelope: the configured name on the element and the OperationName, the LoadPlan body with the constant plan id.
    $env1 = New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '23737571' -SystemPlanId '9999' -SetLoadToPlannedOperationName 'processSetLoadToPlanned'
    Assert-Match $env1 '<ns0:processSetLoadToPlanned xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $env1 '<ns0:OperationName>processSetLoadToPlanned</ns0:OperationName>'
    Assert-Match $env1 '<ns0:LoadPlan>\s*<ns0:SystemLoadID>23737571</ns0:SystemLoadID>\s*<ns0:SystemPlanID>9999</ns0:SystemPlanID>\s*</ns0:LoadPlan>'
    Assert-Match $env1 '</ns0:processSetLoadToPlanned>\s*</soap:Body>'
    Assert-Throws { New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '1' -SystemPlanId '' -SetLoadToPlannedOperationName 'x' } 'SystemPlanID' 'the plan id never falls back to the load id'
    # An element of its own, and a configured envelope replacing the built-in body (whole-token, XML-escaped).
    $env2 = New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '7' -SystemPlanId '9999' -SetLoadToPlannedOperationName 'setLoadToPlanned' -SetLoadToPlannedElement 'processLoadPlan'
    Assert-Match $env2 '<ns0:processLoadPlan xmlns:ns0=' ; Assert-Match $env2 '<ns0:OperationName>setLoadToPlanned</ns0:OperationName>'
    $env3 = New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '7<' -SystemPlanId '9999' -SetLoadToPlannedOperationName 'x' -SetLoadToPlannedEnvelope "<ns0:{{element}}><ns0:OperationName>{{operationName}}</ns0:OperationName><ns0:Load>{{loadId}}</ns0:Load><ns0:Plan>{{planId}}</ns0:Plan></ns0:{{element}}>"
    Assert-Equal '<ns0:x><ns0:OperationName>x</ns0:OperationName><ns0:Load>7&lt;</ns0:Load><ns0:Plan>9999</ns0:Plan></ns0:x>' $env3
    Assert-Throws { New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '7' -SystemPlanId '9999' -SetLoadToPlannedOperationName 'x' -SetLoadToPlannedEnvelope '<a>{{planId}}</a>' } 'no \{\{loadId\}\} placeholder' 'a template that names no load is refused'
    Assert-Throws { New-StatusApiEnvelope -Operation 'setLoadToPlanned' -SystemLoadId '7' -SystemPlanId '9999' -SetLoadToPlannedOperationName 'x' -SetLoadToPlannedEnvelope '<a>{{loadId}}{{carrier}}</a>' } 'unknown placeholder \{\{carrier\}\}'
    # The walk: PLANNED = one planning call; TENDERED = plan then tender; TENDER_ACCEPTED = plan, tender, accept - the carrier read AFTER the planning step, from the load, never defaulted.
    foreach ($target in 'PLANNED', 'TENDERED', 'TENDER_ACCEPTED') {
        $f = New-FakeSystem -Start 'OPEN' -Carrier 'WENL'
        $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus $target -Settings $soap -FromStatus 'OPEN' `
                    -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'x'
        Assert-True $res.Ok "$target : $($res.Error)"
        Assert-Equal $target $res.StatusReached
        $ops = @($f.State.Bodies | ForEach-Object { if ($_ -match '<ns0:OperationName>([^<]+)</ns0:OperationName>') { $Matches[1] } })
        switch ($target) {
            'PLANNED'         { Assert-Equal 'processSetLoadToPlanned' ($ops -join ';') 'one planning call, SOAP' }
            'TENDERED'        { Assert-Equal 'processSetLoadToPlanned;processTender' ($ops -join ';') }
            'TENDER_ACCEPTED' { Assert-Equal 'processSetLoadToPlanned;processTender;processTenderAccept' ($ops -join ';'); Assert-Match $f.State.Bodies[2] '<ns0:CarrierCode>WENL</ns0:CarrierCode>' 'the load''s own carrier on the accept' }
        }
        Assert-True (($f.State.Bodies -join '') -notmatch '"updateTypeCode"') 'SOAP envelopes, never a JSON body'
    }
    # No carrier once PLANNED = the tender held back, the case failed at PLANNED by name (the WM rule, one rung later).
    $f = New-FakeSystem -Start 'OPEN' -Carrier ''
    $res = Set-ShipmentStatus -ShipmentNumber '28000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $soap -FromStatus 'OPEN' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'x'
    Assert-True (-not $res.Ok); Assert-Equal 1 $f.State.Bodies.Count 'planned, then nothing'
    Assert-Match $res.Error 'The load was set to PLANNED and nothing more was sent'
    # A STATED carrier (the WMS family's NFIL) is used as given on the SOAP accept too, and the fallback only when the load has none.
    $f = New-FakeSystem -Start 'OPEN' -Carrier 'HJCS'
    $res = Set-ShipmentStatus -ShipmentNumber '800001' -TargetStatus 'TENDER_ACCEPTED' -Settings $soap -FromStatus 'OPEN' -CarrierCode 'NFIL' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'x'
    Assert-True $res.Ok $res.Error; Assert-Match $f.State.Bodies[2] '<ns0:CarrierCode>NFIL</ns0:CarrierCode>'; Assert-Match $res.Note 'carrier NFIL stated by the caller'
    $f = New-FakeSystem -Start 'OPEN' -Carrier ''
    $res = Set-ShipmentStatus -ShipmentNumber '95000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $soap -FromStatus 'OPEN' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23737571' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'x'
    Assert-True $res.Ok $res.Error; Assert-Match $f.State.Bodies[2] '<ns0:CarrierCode>WENL</ns0:CarrierCode>'; Assert-Match $res.Note 'FALLBACK'
    # The settings reader: element, operationName and envelope come from config.statusApi.operations.setLoadToPlanned.
    $c = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $c.statusApi.operations.setLoadToPlanned.operationName = 'processSetLoadToPlanned'
    $c.statusApi.operations.setLoadToPlanned.element = 'processLoadPlan'
    $c.statusApi.operations.setLoadToPlanned.envelope = @('<a>', '{{loadId}}', '</a>')
    $s = Get-StatusApiSettings -Config $c
    Assert-Equal 'processSetLoadToPlanned' $s.SetLoadToPlannedOperationName; Assert-Equal 'processLoadPlan' $s.SetLoadToPlannedElement
    Assert-Equal "<a>`r`n{{loadId}}`r`n</a>" $s.SetLoadToPlannedEnvelope 'the lines joined'
    Assert-True (Test-StatusApiOperationAvailable -Settings $s -Operation 'setLoadToPlanned')
    # And the headless CLI can start a walk at OPEN (-FromStatus) and preview the SOAP planning envelope.
    $cli = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Set-ShipmentStatus.ps1'))
    Assert-Match $cli "\[ValidateSet\('PLANNED', 'OPEN'\)\]\s+\[string\] \`$FromStatus = 'PLANNED'"
    Assert-Match $cli 'Get-StatusTransitionPlan -TargetStatus \$TargetStatus -FromStatus \$FromStatus'
    Assert-Match $cli '-Config \$cfg -FromStatus \$FromStatus'
    Assert-Match $cli '-SetLoadToPlannedEnvelope \$settings\.SetLoadToPlannedEnvelope\)'
}

It 'Send-Payloads walks every case up from where its family lands: -FromStatus on both push paths, and only a case off its landing status needs a call or a secret' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'function Get-RowLandsAt \{ param\(\$Row\)[\s\S]{0,400}return \[string\]\(Get-RowFamilyInfo \$Row\)\.AddLandsAt' 'the landing status comes from the family'
    Assert-Match $t 'function Test-RowNeedsCall \{ param\(\$Row\)[\s\S]{0,400}\$s -ne \(Get-RowLandsAt \$Row\)' 'a call is needed at any status but the landing one'
    Assert-Match $t '\$needsCall = @\(\$manifest \| Where-Object \{ Test-RowNeedsCall \$_ \}\)\.Count' 'the secret check uses it'
    Assert-Match $t 'if \(\$script:statusApiMismatch -and \(Test-RowNeedsCall \$row\)\)' 'so does the fail-fast'
    # Since 2026-10-30 the start goes through Get-RowPushPlan: the family's landing status for every ordinary case (a setup case found at OPEN starts there - tested below).
    Assert-Match $t '\$pp = Get-RowPushPlan -Row \$row -AfterAddName \$afterAdd\.Name[\s\S]{0,600}-VerifyOnly:\(-not \$pushed\) -FromStatus \(\[string\]\$pp\.From\)' 'the sequential push starts where the plan says'
    Assert-Match $t 'function Get-RowPushPlan \{ param\(\$Row, \[string\]\$AfterAddName\)[\s\S]{0,900}\$plan = @\{ From = \(Get-RowLandsAt \$Row\); Fallback = ''''; Replanned = \$false \}' 'which is where the ADD landed, by default'
    Assert-Match $t 'FromStatus = \(Get-RowLandsAt \$Rows\[\$i\]\)' 'the parallel worker is told the same'
    Assert-Match $t '-VerifyOnly:\(\[bool\]\$item\.VerifyOnly\) -FromStatus \$from' 'and passes it on'
}

It 'a non-SSM run waits 250 s after the last MODIFY before the status read and the report - the family''s own wait, single test and matrix alike (owner, 2026-10-08)' {
    # "after modify sent in non modify ssm wait for 250 secs then generate report"
    Assert-Equal 250 ([int]$script:Cfg.timing.afterLastModifySettleByFamily.WRS) 'config.json: WRS 250'
    Assert-Equal 250 ([int]$script:Cfg.timing.afterLastModifySettleByFamily.WMS) 'config.json: WMS 250'
    Assert-True (-not $script:Cfg.timing.afterLastModifySettleByFamily.PSObject.Properties['SSM']) 'SSM not listed - keeps the queue / shipped waits'
    $cfg = $script:Cfg
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    $fn = [regex]::Match($t, '(?s)function Get-FamilySettleSeconds \{.*?\n\}\n').Value
    Assert-True ($fn.Length -gt 0) 'the family resolver exists'
    . ([scriptblock]::Create($fn))
    Assert-Equal 250 ([int](Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @('WRS')).Seconds) 'WRS: 250'
    Assert-Equal 'WMS' ([string](Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @('wms')).Family) 'case-insensitive, config spelling back'
    Assert-Equal 250 ([int](Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @('SSM', 'WRS')).Seconds) 'a mixed run takes the listed value'
    Assert-Equal 0 ([int](Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @('SSM')).Seconds) 'SSM alone: none'
    Assert-Equal 0 ([int](Get-FamilySettleSeconds -Key 'nothingHere' -Families @('WRS')).Seconds) 'an absent key is 0'
    # Order at the call site: shipped value, the queue's own value, the single-test rule, THEN the family's own value (so it stands in a single test), then the floors (which only raise).
    Assert-Match $t "\`$oneCase = Get-SingleTestSettleSeconds\s+if \(\`$oneCase -ge 0\) \{ \`$settle = \`$oneCase;[^\n]*\n(?:\s*#[^\n]*\n)+\s*\`$byF = Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @\(\`$closedNow \| ForEach-Object \{ Get-RowFamily \`$_ \}\)\s+if \(\`$byF\.Seconds -gt 0\) \{ \`$settle = \`$byF\.Seconds;" 'after the single-test rule, replacing it'
    Assert-True ($t.IndexOf("Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily'") -gt $t.IndexOf("Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue'")) 'after the queue''s own value - the family is the more specific rule'
    Assert-True ($t.IndexOf("Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily'") -lt $t.LastIndexOf('$floorR = Get-RegressionFloorSeconds')) 'before the floors'
    Assert-Match $t 'before the status read and the report"' 'the wait precedes the status read, which the report follows'
    # The floors cannot lower it: 250 is above the 150 regression floor and the WM 140 MODIFY minimum.
    Assert-True (250 -gt [int]$cfg.timing.regressionMinimumSeconds -and 250 -gt [int]$cfg.timing.modifyRegressionMinimumSeconds -and 250 -gt [int]$cfg.timing.modifySettleMinimumByQueue.'AZURE_TMS') 'nothing raises it past 250'
}

It 'a family''s STATED carrier (WMS NFIL, owner 2026-10-08) reaches the accept as given - never read from the load, said in the Note; SSM and WRS still read theirs' {
    $wm = Get-WmStatusSettings
    # A WMS load from OPEN to TENDER_ACCEPTED: the carrier reader is never called, the accept carries NFIL.
    $f = New-FakeApim -CarrierWhenPlanned ''
    $res = Set-ShipmentStatus -ShipmentNumber '800001' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -CarrierCode 'NFIL' `
                -SystemLoadId '23764999' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok "walk ok: $($res.Error)"
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 0 $f.State.CarrierReads 'the load''s carrier column is never read when the carrier is stated'
    Assert-Match ([string]$f.State.Bodies[2]) '"carrierId":"NFIL"' 'the accept carries the stated carrier'
    Assert-Match $res.Note 'carrier NFIL stated by the caller' 'and the result says where it came from'
    # The stated value is trimmed, and the same walk WITHOUT it still reads the load (and fails here, the load having none).
    $f2 = New-FakeApim -CarrierWhenPlanned ''
    $res2 = Set-ShipmentStatus -ShipmentNumber '800001' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -CarrierCode ' ' `
                -SystemLoadId '23764999' -HttpInvoker $f2.Invoker -StatusReader $f2.Reader -CarrierReader $f2.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res2.Ok) 'a blank stated carrier is no carrier'
    Assert-Equal 1 $f2.State.CarrierReads
    Assert-Match $res2.Error 'no carrier on load'
    # TENDERED with a stated carrier: no accept, so the carrier is neither read nor noted.
    $f3 = New-FakeApim -CarrierWhenPlanned ''
    $res3 = Set-ShipmentStatus -ShipmentNumber '800001' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' -CarrierCode 'NFIL' `
                -SystemLoadId '23764999' -HttpInvoker $f3.Invoker -StatusReader $f3.Reader -CarrierReader $f3.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res3.Ok $res3.Error
    Assert-True (($f3.State.Bodies -join '') -notmatch 'NFIL') 'the tender template names no carrier - it goes out as for every family'
    Assert-True ($res3.Note -notmatch 'stated') 'nothing to say'
    # The SSM walk from PLANNED with a stated carrier: used up front, the reader untouched.
    $fs = New-FakeSystem -Carrier ''
    $rs = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set -CarrierCode 'NFIL' `
                -SystemLoadId '23354896' -HttpInvoker $fs.Invoker -StatusReader $fs.Reader -CarrierReader $fs.CarrierReader -Sleeper $script:NoSleep
    Assert-True $rs.Ok $rs.Error
    Assert-Match $fs.State.Bodies[1] '<ns0:CarrierCode>NFIL</ns0:CarrierCode>'
    # Send-Payloads hands the family's value to both push paths.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'function Get-RowCarrierCode \{ param\(\$Row\)[\s\S]{0,500}return \[string\]\(Get-RowFamilyInfo \$Row\)\.CarrierCode' 'from the family'
    Assert-Match $t '-FromStatus \(\[string\]\$pp\.From\) -CarrierCode \(Get-RowCarrierCode \$row\)' 'the sequential push'
    Assert-Match $t 'CarrierCode = \(Get-RowCarrierCode \$Rows\[\$i\]\)' 'the parallel work item'
    Assert-Match $t '-FromStatus \$from -CarrierCode \(\[string\]\$item\.CarrierCode\)' 'and the worker'
    # The shipped config: WMS states NFIL, nobody else states anything.
    $cfg = $script:Cfg
    Assert-Equal 'NFIL' ([string]$cfg.families.WMS.statusApi.carrierCode)
    Assert-True (-not $cfg.families.WRS.PSObject.Properties['statusApi']) 'WRS: none'
    Assert-True (-not $cfg.statusApi.PSObject.Properties['defaults'].Value.PSObject.Properties['carrierCode']) 'and still no carrier default on the section'
}

# ---------------------------------------------------------------- setup cases re-planned from OPEN, the fallback carrier (owner, 2026-10-30)
It 'a FALLBACK carrier (-FallbackCarrierCode) is used ONLY when the load has no carrier of its own: the load''s carrier wins, the fallback is said in the Note, and without one a carrier-less load still holds the tender back' {
    # Owner, 2026-10-30, the two-stop DD rows TMS drops to OPEN: "change to
    # planned first and then tender or tender accept and keep carrier code
    # as wenl" - and, asked how: only when TMS left no carrier.
    $wm = Get-WmStatusSettings
    # Re-planned from OPEN, no carrier once PLANNED: the accept carries the fallback and says so.
    $f = New-FakeApim -CarrierWhenPlanned ''
    $res = Set-ShipmentStatus -ShipmentNumber '95009925' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23760139' -HttpInvoker $f.Invoker -StatusReader $f.Reader -CarrierReader $f.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res.Ok "walk ok: $($res.Error)"
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 3 @($f.State.Bodies).Count 'planned, tendered, accepted'
    Assert-Equal 1 $f.State.CarrierReads 'the load''s own carrier was looked for first'
    Assert-Match ([string]$f.State.Bodies[2]) '"carrierId":"WENL"' 'the accept carries the fallback'
    Assert-Match $res.Note 'carrier WENL is the FALLBACK the caller gave - the load had no carrier of its own at PLANNED' 'and the result says so, by name'
    # The load HAS a carrier (NAFL on a reefer lane): it wins, the fallback is never mentioned.
    $f2 = New-FakeApim -CarrierWhenPlanned 'NAFL'
    $res2 = Set-ShipmentStatus -ShipmentNumber '95009931' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23760145' -HttpInvoker $f2.Invoker -StatusReader $f2.Reader -CarrierReader $f2.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res2.Ok $res2.Error
    Assert-Match ([string]$f2.State.Bodies[2]) '"carrierId":"NAFL"' 'the load''s carrier, not the fallback'
    Assert-True ($res2.Note -notmatch 'FALLBACK') 'nothing to say about the fallback'
    # No fallback given: the rule of 2026-09-03 stands - a carrier-less load is never tendered.
    $f3 = New-FakeApim -CarrierWhenPlanned ''
    $res3 = Set-ShipmentStatus -ShipmentNumber '95009925' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -FallbackCarrierCode '  ' `
                -SystemLoadId '23760139' -HttpInvoker $f3.Invoker -StatusReader $f3.Reader -CarrierReader $f3.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res3.Ok) 'a blank fallback is no fallback'
    Assert-Equal 1 @($f3.State.Bodies).Count 'planned, then held back'
    Assert-Match $res3.Error 'no carrier on load'
    # TENDERED: no accept, so no carrier is read and no fallback needed.
    $f4 = New-FakeApim -CarrierWhenPlanned ''
    $res4 = Set-ShipmentStatus -ShipmentNumber '95009925' -TargetStatus 'TENDERED' -Settings $wm -FromStatus 'OPEN' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23760139' -HttpInvoker $f4.Invoker -StatusReader $f4.Reader -CarrierReader $f4.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res4.Ok $res4.Error
    Assert-Equal 0 $f4.State.CarrierReads
    Assert-True ($res4.Note -notmatch 'FALLBACK')
    # A STATED carrier (-CarrierCode) still beats both: never read, never the fallback.
    $f5 = New-FakeApim -CarrierWhenPlanned ''
    $res5 = Set-ShipmentStatus -ShipmentNumber '800001' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -CarrierCode 'NFIL' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23764999' -HttpInvoker $f5.Invoker -StatusReader $f5.Reader -CarrierReader $f5.CarrierReader -Sleeper $script:NoSleep -Token 'k'
    Assert-True $res5.Ok $res5.Error
    Assert-Match ([string]$f5.State.Bodies[2]) '"carrierId":"NFIL"'
    Assert-Equal 0 $f5.State.CarrierReads
    # The SSM walk from PLANNED (the up-front read): a setup case TMS left PLANNED but carrier-less gets the fallback there too, said in the Note.
    $fs = New-FakeSystem -Carrier ''
    $rs = Set-ShipmentStatus -ShipmentNumber '95009936' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23760151' -HttpInvoker $fs.Invoker -StatusReader $fs.Reader -CarrierReader $fs.CarrierReader -Sleeper $script:NoSleep
    Assert-True $rs.Ok $rs.Error
    Assert-Match $fs.State.Bodies[1] '<ns0:CarrierCode>WENL</ns0:CarrierCode>'
    Assert-Match $rs.Note 'carrier WENL is the FALLBACK the caller gave'
    # No carrier reader at all: the fallback does NOT paper over a missing database - that failure stays.
    $f6 = New-FakeApim -CarrierWhenPlanned ''
    $res6 = Set-ShipmentStatus -ShipmentNumber '95009925' -TargetStatus 'TENDER_ACCEPTED' -Settings $wm -FromStatus 'OPEN' -FallbackCarrierCode 'WENL' `
                -SystemLoadId '23760139' -HttpInvoker $f6.Invoker -StatusReader $f6.Reader -Sleeper $script:NoSleep -Token 'k'
    Assert-True (-not $res6.Ok) 'no reader = no proof the load lacks a carrier - not a case for the fallback'
    Assert-Match $res6.Error 'no load database'
}

It 'Send-Payloads re-plans a SETUP case found at OPEN (Get-RowPushPlan): the walk starts at OPEN only for an SSM case with a setup message, on a status API that has setLoadToPlanned, and both push paths hand the fallback carrier on; every other case is untouched' {
    # run-20261030-164849: all 33 two-stop DD cases at PLANNED / TENDERED /
    # TENDER_ACCEPTED were found at OPEN after their setup message, same
    # payloads and timing as the 2026-10-23 run that held PLANNED. Owner:
    # "DD setups are gonna lead to it being in open so change to planned
    # first and then tender or tender accept".
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'function Test-RowSetupCase \{ param\(\$Row\)\s+return \$setupCaseKeys\.ContainsKey' 'a setup case is one with a SETUP row in the manifest'
    Assert-Match $t '\$setupCaseKeys = @\{\}\s+foreach \(\$m in \$manifestAll\) \{\s+if \(\(Get-ManifestPhase \$m\) -eq ''SETUP''\)' 'known from the WHOLE manifest, so the push stage (a fresh process) sees the same cases'
    Assert-Match $t 'function Get-RowPushPlan \{ param\(\$Row, \[string\]\$AfterAddName\)[\s\S]{0,1200}if \(-not \(Test-RowSetupCase \$Row\) -or \(Get-RowFamily \$Row\) -ne ''SSM'' -or -not \(Test-RowPushed \$Row\)\) \{ return \$plan \}' 'an ordinary case, a non-SSM family, a never-pushed family: the plan is the landing status and no fallback'
    Assert-Match $t '\$plan\.Fallback = \[string\]\$setupCaseRules\.FallbackCarrierCode\s+if \(\$setupCaseRules\.ReplanFromOpen -and \(\[string\]\$AfterAddName\)\.Trim\(\)\.ToUpper\(\) -eq ''OPEN'' -and \$statusSettings -and\s+\(Test-StatusApiOperationAvailable -Settings \$statusSettings -Operation ''setLoadToPlanned''\)\) \{\s+\$plan\.From = ''OPEN''; \$plan\.Replanned = \$true' 'OPEN as the start only when the load IS there and this API can plan it (no SOAP envelope = still refused by name)'
    Assert-Match $t '\$setupCaseRules = Get-StatusApiSetupCaseRules -Config \$cfg' 'the rules come from config (statusApi.setupCases), resolved for the run''s queue'
    # Both push paths.
    Assert-Match $t '-FromStatus \(\[string\]\$pp\.From\) -CarrierCode \(Get-RowCarrierCode \$row\) `\s+-FallbackCarrierCode \(\[string\]\$pp\.Fallback\)' 'the sequential push'
    Assert-Match $t 'if \(\$pp\.Replanned\) \{ Add-ReplanNote -Result \$sres \}' 'and the re-plan goes into the Notes'
    Assert-Match $t 'ReplanFromOpen = \(\$setupCase -and \$canReplan\); FallbackCarrierCode = \$fallback; ReplanNote = \$script:replanNote' 'the parallel work item carries the same decision'
    Assert-Match $t 'if \(\[bool\]\$item\.ReplanFromOpen -and \(\[string\]\$after\.Name\)\.Trim\(\)\.ToUpper\(\) -eq ''OPEN''\) \{ \$from = ''OPEN''; \$replanned = \$true \}' 'the worker decides from its own status read'
    Assert-Match $t '-VerifyOnly:\(\[bool\]\$item\.VerifyOnly\) -FromStatus \$from -CarrierCode \(\[string\]\$item\.CarrierCode\) `\s+-FallbackCarrierCode \(\[string\]\$item\.FallbackCarrierCode\)' 'and hands the fallback on'
    # The shipped config.
    $cfg = $script:Cfg
    $rules = Get-StatusApiSetupCaseRules -Config $cfg
    Assert-True $rules.ReplanFromOpen 'config.json: setup cases are re-planned from OPEN'
    Assert-Equal 'WENL' $rules.FallbackCarrierCode 'with WENL as the fallback carrier (owner, 2026-10-30)'
    $none = Get-StatusApiSetupCaseRules -Config ([pscustomobject]@{ statusApi = [pscustomobject]@{ baseUrl = 'x' } })
    Assert-True (-not $none.ReplanFromOpen) 'absent = off'
    Assert-Equal '' $none.FallbackCarrierCode 'and no fallback'
    # Resolved for the Azure-fed queue the rules survive the byQueue merge.
    $pair = Get-AzureQueuePair
    $resolved = Resolve-HarnessConfigForQueue -Config $cfg -Queue $pair.Azure
    $r2 = Get-StatusApiSetupCaseRules -Config $resolved
    Assert-True $r2.ReplanFromOpen 'the Azure route''s resolved section still carries the rules'
    Assert-Equal 'WENL' $r2.FallbackCarrierCode
    Assert-True (Test-StatusApiOperationAvailable -Settings (Get-StatusApiSettings -Config $resolved) -Operation 'setLoadToPlanned') 'and its status API can plan a load, so the re-plan is live there'
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings (Get-StatusApiSettings -Config $cfg) -Operation 'setLoadToPlanned')) 'the shipped SOAP section cannot - a setup case at OPEN there stays refused by name'
}

It 'Send-Payloads STOPS before the status push for the owner''s check (Invoke-PrePushStop): after the setup round, before the settle, writing check-before-push.csv; the push stage finishes only what is LEFT of the wait and clears the list as it starts pushing' {
    # Owner, 2026-10-30: "after sending setup messages stop the process and
    # ask me to check then we can go ahead and change operational status
    # and then send modify ... pdry changes can only be done in planned
    # status and hence we need to wait after setup messages"; "stop at
    # once, finish the wait after go-ahead".
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'if \(\$toPush\.Count -gt 0 -and -not \(Invoke-PrePushStop -ToPush \$toPush\)\) \{' 'the stop is asked right before the settle wait and the pushes'
    Assert-Match $t 'function Invoke-PrePushStop \{[\s\S]{0,2500}\$sentHere = \$addsSentNow\.Count \+ \$setupsSentNow\.Count\s+if \(\$sentHere -eq 0 -or \$DryRun -or -not \$statusSettings\) \{ return \$false \}' 'only a process that SENT something stops - the push stage (-Resume, nothing sent) never does; nor a dry run'
    Assert-Match $t 'Get-ManualSteps -Config \$cfg -Cases \$cases -Stage ''beforeStatusPush''[\s\S]{0,400}Test-PrePushCheckWanted -Config \$cfg -IsSingleTest \(Test-SingleTestRun\) -HasSetupMessages \$hasSetup -HasManualSteps \(\$manual\.Count -gt 0\)' 'the decision is the lib''s: regression run with setup messages or a pre-push manual step'
    Assert-Match $t 'Add-CsvRow -Path \$ppPath -Columns \$HarnessPrePushCheckColumns -Row \$rec' 'the check list, one row per case'
    Assert-Match $t 'Format-PrePushCheckLines -Rows \$written' 'printed the same way the UI prints it'
    Assert-Match $t 'Format-ManualStepBanner -Steps \$manual' 'with the manual-step banner (the PDRY carrier / service, while PLANNED)'
    Assert-Match $t '-MsgTypes ADD -Resume     # the push stage' 'and the next command named'
    Assert-Match $t '\$script:stoppedBeforePush = \$true\s+return \$true' 'then this process is done with the ADD phase'
    # Nothing after the stop runs: no after-push banner, no MODIFY phase, no after-MODIFY read.
    Assert-Match $t 'if \(-not \$cancelled -and -not \$script:stoppedBeforePush -and \$mods\.Count -gt 0\) \{' 'the MODIFY phase'
    Assert-Match $t 'if \(-not \$cancelled -and -not \$script:stoppedBeforePush -and \$runsModifyPhase -and \$statusSettings -and \$allSetupClosers\.Count -gt 0\) \{' 'the all-setup closers'' read'
    Assert-Match $t 'if \(\$script:stoppedBeforePush\) \{\s+Write-Host "STOPPED BEFORE THE STATUS PUSH' 'and the summary says so instead of pointing at PostRun'
    # The push stage: the wait counts from the run''s last message, and the list goes as the pushes begin.
    Assert-Match $t 'if \(\$settleAdds\.Count -eq 0 -and \$settleSetups\.Count -eq 0 -and \(Test-Path \$runlogPath\)\) \{[\s\S]{0,1600}\$lastSentUtc = Get-LastSentUtcFromRunlog -RunlogRows \$rl -Keys \$basisKeys' 'nothing sent in this process = the basis is the run log'
    Assert-Match $t '\$wait = Get-RemainingSettleSeconds -SettleSeconds \$settle -LastSentUtc \$lastSentUtc\s+if \(\$wait -gt 0\) \{' 'and only the remainder is waited'
    Assert-Match $t 'Start-Sleep -Seconds \$wait' 'the sleep is the remainder, never the whole settle again'
    Assert-Match $t '\$ppPath = Get-PrePushCheckPath -RunDir \$dir\s+if \(Test-Path \$ppPath\) \{ Remove-Item -Path \$ppPath -Force' 'the list is cleared when the pushes start (the UI''s first gate closes)'
    Assert-True ($t.IndexOf('if (Test-Path $ppPath) { Remove-Item -Path $ppPath -Force') -lt $t.IndexOf('Write-Host "--- status phase:')) 'before the first push'
}
