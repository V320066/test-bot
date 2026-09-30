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
    $state = [pscustomobject]@{ Bodies = @() }
    $invoker = {
        param($Url, $Body, $TimeoutSec)
        $state.Bodies += $Body
        return [pscustomobject]@{ StatusCode = 200; Body = $script:OkBody; Transport = '' }
    }.GetNewClosure()
    $rejected = { param($Ship) return '315' }
    $res = Set-ShipmentStatus -ShipmentNumber '10000001' -TargetStatus 'TENDER_ACCEPTED' -Settings $script:Set `
                -SystemLoadId '23354896' -HttpInvoker $invoker -StatusReader $rejected `
                -CarrierReader { param($L) return 'ABCD' } -Sleeper $script:NoSleep
    Assert-True (-not $res.Ok)
    Assert-Equal 1 $state.Bodies.Count 'only the tender was sent'
    Assert-Equal 'TENDER_REJECTED' $res.StatusReached
    Assert-Match $res.Error 'TENDER REJECTED'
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
    # after each modify phase in regression testing"); the setup settle
    # before the push keeps the four minutes.
    Assert-Equal 260 ([int]$script:Cfg.timing.afterLastModifySettleSeconds) '260 s after the last MODIFY before the status read (owner 2026-09-30: "increase time after the whole regression testing is done"; 150 earlier that day, 240 from 2026-09-24)'
    Assert-Equal 150 ([int]$script:Cfg.timing.modifyRoundGapSeconds) '150 s between MODIFY rounds (240 before 2026-09-30)'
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
