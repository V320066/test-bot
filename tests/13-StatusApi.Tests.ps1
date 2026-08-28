# The operational status API client (lib/StatusApi.Common.ps1).
#
# Every test here runs with a MOCKED HTTP layer and a mocked DB reader, so the
# transition sequencing, fault handling, retry policy and skip-on-unreachable
# logic are all provable with no network and no database. Nothing in this file
# opens a socket.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

$script:Cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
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
}

# ---------------------------------------------------------------- envelopes
It 'each envelope reproduces the contract, substituting only the marked values' {
    $t = New-StatusApiEnvelope -Operation 'processTender' -SystemLoadId '23354896'
    Assert-Match $t '<ns0:processTender xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $t '<ns0:OperationName>processTender</ns0:OperationName>'
    Assert-Match $t '<ns0:SystemLoadID>23354896</ns0:SystemLoadID>'
    Assert-Match $t '<soap:Envelope xmlns:soap="http://www\.w3\.org/2003/05/soap-envelope">' 'SOAP 1.2 envelope namespace'
    Assert-Match $t '<soap:Header />' 'self-closing header with the space, as written'

    $a = New-StatusApiEnvelope -Operation 'processTenderAccept' -SystemLoadId '23354896' -CarrierCode 'WENL' -TenderAcceptedBy 'Test'
    Assert-Match $a '<ns0:CarrierCode>WENL</ns0:CarrierCode>'
    Assert-Match $a '<ns0:TenderAcceptedBy>Test</ns0:TenderAcceptedBy>'

    # The leading capital P on BOTH the element and the OperationName - it
    # differs from the other two operations and is easy to "tidy" away.
    $o = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23354896'
    Assert-Match $o '<ns0:ProcessLoadReturnToOpen xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $o '<ns0:OperationName>ProcessLoadReturnToOpen</ns0:OperationName>'
    Assert-True ($o.IndexOf('<ns0:processLoadReturnToOpen') -lt 0) 'no lower-case p variant'
    Assert-Match $o '<ns0:LoadPlan>'
    Assert-Match $o '<ns0:SystemPlanID>23354896</ns0:SystemPlanID>' 'plan id defaults to the load id (the observed, unverified case)'

    $o2 = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '23354896' -SystemPlanId '99999999'
    Assert-Match $o2 '<ns0:SystemPlanID>99999999</ns0:SystemPlanID>' 'an explicit plan id wins'
}

It 'the carrier code is overridable per scenario' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $null = Invoke-ProcessTenderAccept -SystemLoadId '1' -Settings $script:Set -CarrierCode 'ZZZZ' -HttpInvoker $r.Invoker
    Assert-Match $r.State.Calls[0].Body '<ns0:CarrierCode>ZZZZ</ns0:CarrierCode>'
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

It 'with no reader at all the failure names the missing grant, not a bad query' {
    # The join runs through LD_LEG_T, which PCS_RO cannot see. Failing with a
    # clear cause beats emitting a query that dies with ORA-00942 mid-run.
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' } 'PCS_RO account cannot see'
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10000001' } 'explore-loadid.sql'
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
            -StatusReader $reader -Sleeper $script:NoSleep
    Assert-True $v.Ok
    Assert-Equal 'TENDERED' $v.Reached
    Assert-Equal 3 $v.Polls 'polled until the status actually changed'
}

It 'verification times out rather than passing on a status that never arrived' {
    $stuck = { param($Ship) return 'PLANNED' }
    $fast = Get-StatusApiSettings -Config $script:Cfg
    $fast.VerifyTimeoutSeconds = 0     # deadline already passed: exactly one poll
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $fast `
            -StatusReader $stuck -Sleeper $script:NoSleep
    Assert-True (-not $v.Ok)
    Assert-Equal 'PLANNED' $v.Reached 'reports what it actually saw'
    Assert-Match $v.Error 'did not reach TENDERED'
}

It 'with no status reader the result is UNVERIFIED, never a silent pass' {
    $v = Wait-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDERED' -Settings $script:Set
    Assert-True (-not $v.Ok) 'unverifiable is not success'
    Assert-Equal 'UNVERIFIED' $v.Reached
    Assert-Match $v.Error 'not proof of success'
}

It 'a status id maps to a name only when config says so - never guessed' {
    Assert-Equal 'UNMAPPED(335)' (ConvertFrom-StatusId -Settings $script:Set -StatusId 335) 'the shipped map is empty on purpose'
    Assert-Equal '' (ConvertFrom-StatusId -Settings $script:Set -StatusId '')
    $withMap = Get-StatusApiSettings -Config $script:Cfg
    $withMap.StatusIdMap = [pscustomobject]@{ TENDERED = 335; PLANNED = 100 }
    Assert-Equal 'TENDERED' (ConvertFrom-StatusId -Settings $withMap -StatusId 335)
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
    param([string]$Start = 'PLANNED')
    $state = [pscustomobject]@{ Status = $Start; Bodies = @() }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        # Order matters: processTenderAccept also contains "processTender".
        if ($Body -match 'processTenderAccept') { $state.Status = 'TENDER_ACCEPTED' }
        elseif ($Body -match 'ProcessLoadReturnToOpen') { $state.Status = 'OPEN' }
        elseif ($Body -match 'processTender') { $state.Status = 'TENDERED' }
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $reader = { param($Ship) return $state.Status }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $invoker; Reader = $reader; State = $state }
}

It 'PLANNED makes no API calls at all and still counts as reached' {
    $r = New-Responder @(@{ Code = 200; Body = $script:OkBody })
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'PLANNED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -Sleeper $script:NoSleep
    Assert-Equal 0 $r.State.Calls.Count 'a freshly-added shipment is already PLANNED'
    Assert-True $res.Ok
    Assert-Equal 'PLANNED' $res.StatusReached
}

It 'TENDER_ACCEPTED walks both calls in order, verifying after each' {
    $f = New-FakeSystem
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $f.Invoker -StatusReader $f.Reader -Sleeper $script:NoSleep
    Assert-True $res.Ok $res.Error
    Assert-Equal 'TENDER_ACCEPTED' $res.StatusReached
    Assert-Equal 2 $f.State.Bodies.Count 'two calls, never one'
    Assert-Match $f.State.Bodies[0] '<ns0:OperationName>processTender</ns0:OperationName>' 'tender first'
    Assert-Match $f.State.Bodies[1] '<ns0:OperationName>processTenderAccept</ns0:OperationName>' 'accept second'
    Assert-Equal 2 $res.Calls.Count 'both calls recorded on the result'
}

It 'a failed first call stops the walk - the second is never sent' {
    $r = New-Responder @(@{ Code = 500; Body = $script:FaultBody })
    $reader = { param($Ship) return 'PLANNED' }
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $r.Invoker -StatusReader $reader -Sleeper $script:NoSleep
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
    Assert-Equal 'WENL' $script:Set.CarrierCode
    Assert-Equal 'Test' $script:Set.TenderAcceptedBy

    $noSection = [pscustomobject]@{ mq = [pscustomobject]@{} }
    Assert-Throws { Get-StatusApiSettings -Config $noSection } "no 'statusApi' section"

    # A Basic auth token over plain http would cross the wire in clear text.
    $httpCfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $httpCfg.statusApi.baseUrl = 'http://example.invalid/svc'
    Assert-Throws { Get-StatusApiSettings -Config $httpCfg } 'must be https'
}

It 'the shipped config points at a TEST environment, never production' {
    Assert-Match $script:Set.BaseUrl 'ts1' 'the TS1 test endpoint'
    Assert-True ($script:Set.BaseUrl -notmatch '(?i)prod') 'no prod endpoint in the shipped config'
}
