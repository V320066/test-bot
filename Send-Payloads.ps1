<#
    Send-Payloads.ps1

    Replays a run's manifest to MQ, in manifest order, with the configured
    ADD->MODIFY and scenario gaps. Resumable, with an immediate-append run log.

    Gates before anything is sent (unless -DryRun):
      - verify-payloads.csv must exist with PASS for every manifest file
        (guardrail 7 - Test-Payload.ps1 must run between generate and send)
      - every payload is re-hashed against the proof's SHA-256, so a file
        that changed after verification is never sent
      - the queue manager must not look like Production (*PR*)

    Behaviour:
      - a failed ADD stops the ENTIRE run (guardrail 6) - its MODIFY would
        have nothing to target and the downstream error would be misleading
      - a failed MODIFY is logged and the run continues; the script exits
        non-zero at the end
      - -DryRun walks the whole manifest without connecting to anything
      - -Resume skips messages already logged OK for this RunId
      - -Only S01,S02 restricts to those scenario ids

    Run log: out/<RunId>/runlog.csv - columns TimestampUtc, RunId, ScenarioId,
    MsgType, Queue, LegacyShipNum, Status, MqMessageId, Error. UTC timestamps
    and the LegacyShipNum column name deliberately match the Datadog CSV
    exports so correlation is a join.

    Examples
      .\Send-Payloads.ps1 -RunId run-20260730-101500 -DryRun
      .\Send-Payloads.ps1 -RunId run-20260730-101500
      .\Send-Payloads.ps1 -RunId run-20260730-101500 -Resume
      .\Send-Payloads.ps1 -RunId run-20260730-101500 -Only S03_ORIGIN_CHANGE
#>
[CmdletBinding()]
param(
    [string]   $ConfigPath = '',
    [string]   $OutRoot    = '',
    [string]   $RunId      = '',
    [string]   $RunDir     = '',
    [switch]   $DryRun,
    [switch]   $Resume,
    [string[]] $Only       = @(),

    # Operational status push between ADD and MODIFY (Phase 3). Scenarios with
    # a blank required_status are unaffected either way.
    [switch]   $SkipStatusPush,
    # CSV of LegacyShipNum,SystemLoadId. The load-id lookup needs TMS tables
    # PCS_RO cannot see, so this is how a known load id gets in by hand until
    # the join path is settled - see sql/explore-loadid.sql.
    [string]   $SystemLoadIdCsv = '',
    [string]   $StatusToken     = '',

    # Send only these message types. This is what makes the two-phase flow
    # possible - send every ADD, review the shipment ids, then come back and
    # send the MODIFYs - and it works exactly the same headless as it does
    # behind the UI's verification gate.
    [string[]] $MsgTypes = @(),
    # A hashtable with a 'Cancelled' key, checked BETWEEN messages. Set it and
    # the run stops cleanly at the next boundary - never mid-put. The UI
    # passes a [hashtable]::Synchronized one from its runspace; a headless
    # caller can pass an ordinary hashtable it flips from a trap handler.
    [hashtable] $CancelFlag
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')
. (Join-Path $PSScriptRoot 'lib/StatusApi.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$dir = Resolve-RunDir -OutRoot $OutRoot -RunId $RunId -RunDir $RunDir
$thisRunId = Split-Path $dir -Leaf

$manifestPath = Join-Path $dir 'manifest.csv'
if (-not (Test-Path $manifestPath)) { throw "no manifest.csv in $dir - run Generate-Payloads.ps1 first" }
$manifest = @(Import-Csv -Path $manifestPath | Sort-Object { [int]$_.Seq })

Write-Host ''
Write-Host "Send-Payloads  $thisRunId  ($($manifest.Count) messages)$(if ($DryRun) { '  [DRY RUN]' })" -ForegroundColor White

# ---------------------------------------------------------------- gates
Assert-NotProdQueueManager -Config $cfg

$proofPath = Join-Path $dir 'verify-payloads.csv'
$proof = @{}
if (Test-Path $proofPath) {
    foreach ($row in @(Import-Csv -Path $proofPath)) { $proof[[string]$row.File] = $row }
}
if (-not $DryRun) {
    # Guardrail 7: Test-Payload.ps1 must have run, and passed, for every file.
    if ($proof.Count -eq 0) {
        throw "no verify-payloads.csv in $dir - run .\Test-Payload.ps1 -RunId $thisRunId before sending. This gate is deliberate; do not bypass it."
    }
    foreach ($row in $manifest) {
        $f = [string]$row.File
        if (-not $proof.ContainsKey($f)) { throw "payload $f has no entry in verify-payloads.csv - re-run Test-Payload.ps1" }
        if ($proof[$f].Result -ne 'PASS') { throw "payload $f FAILED verification - fix the run before sending" }
    }
} elseif ($proof.Count -eq 0) {
    Write-Host '  warning: run has not been verified yet (Test-Payload.ps1) - required before a real send' -ForegroundColor Yellow
}

# ---------------------------------------------------------------- resume set
$runlogPath = Join-Path $dir 'runlog.csv'
$alreadyOk = @{}
if ($Resume -and (Test-Path $runlogPath)) {
    foreach ($row in @(Import-Csv -Path $runlogPath)) {
        if ([string]$row.Status -eq 'OK') {
            $alreadyOk[('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)] = $true
        }
    }
    Write-Host "  resume: $($alreadyOk.Count) message(s) already OK in runlog" -ForegroundColor Cyan
}

# ---------------------------------------------------------------- -Only filter
if ($Only.Count -gt 0) {
    $wanted = @{}
    foreach ($o in $Only) { $wanted[$o.Trim()] = $true }
    $inManifest = @{}
    foreach ($row in $manifest) { $inManifest[[string]$row.ScenarioId] = $true }
    foreach ($o in $wanted.Keys) {
        if (-not $inManifest.ContainsKey($o)) { Write-Host "  warning: -Only scenario '$o' is not in this manifest" -ForegroundColor Yellow }
    }
    $manifest = @($manifest | Where-Object { $wanted.ContainsKey([string]$_.ScenarioId) })
    Write-Host "  only  : $($manifest.Count) message(s) selected" -ForegroundColor Cyan
    if ($manifest.Count -eq 0) { throw '-Only matched nothing in the manifest' }
}

# ---------------------------------------------------------------- -MsgTypes
if ($MsgTypes.Count -gt 0) {
    $validTypes = Get-HarnessMsgTypes
    $wantTypes = @{}
    foreach ($t in $MsgTypes) {
        $tt = $t.Trim().ToUpper()
        if (-not $tt) { continue }
        if ($validTypes -notcontains $tt) { throw "-MsgTypes must name $($validTypes -join '/') - got '$t'" }
        $wantTypes[$tt] = $true
    }
    $manifest = @($manifest | Where-Object { $wantTypes.ContainsKey([string]$_.MsgType) })
    Write-Host "  types : $(@($wantTypes.Keys | Sort-Object) -join ', ') - $($manifest.Count) message(s)" -ForegroundColor Cyan
    if ($manifest.Count -eq 0) { throw "-MsgTypes matched nothing in the manifest" }
}

# ---------------------------------------------------------------- classpath
$classpath = ''
if (-not $DryRun) {
    $classpath = Get-MqClasspath -Config $cfg -HarnessRoot $PSScriptRoot
}

# ---------------------------------------------------------------- status push
# A scenario's required_status says where the shipment must be before its
# MODIFY is sent. Blank means no push at all, which is every scenario in the
# shipped registry - so this whole block is inert unless someone opts in.
$wantsStatus = @($manifest | Where-Object { (Get-RowValue $_ 'Status') -ne '' }).Count -gt 0
$statusSettings = $null
$statusResultsPath = Join-Path $dir 'status-results.csv'
$loadIdMap = @{}
if ($wantsStatus -and -not $SkipStatusPush -and -not $DryRun) {
    $statusSettings = Get-StatusApiSettings -Config $cfg
    Write-Host "  status : pushing to required_status via $($statusSettings.Environment) ($($statusSettings.BaseUrl))" -ForegroundColor Cyan
    if ($SystemLoadIdCsv) {
        if (-not (Test-Path $SystemLoadIdCsv)) { throw "-SystemLoadIdCsv not found: $SystemLoadIdCsv" }
        foreach ($r in @(Import-Csv -Path $SystemLoadIdCsv)) {
            $k = (Get-RowValue $r 'LegacyShipNum').Trim()
            if ($k) { $loadIdMap[$k] = (Get-RowValue $r 'SystemLoadId').Trim() }
        }
        Write-Host "  loadids: $($loadIdMap.Count) supplied from $SystemLoadIdCsv" -ForegroundColor DarkGray
    }
} elseif ($wantsStatus -and $SkipStatusPush) {
    Write-Host '  status : -SkipStatusPush set - required_status is NOT being enforced this run' -ForegroundColor Yellow
}

# Scenario-sides whose status push failed. Their MODIFY is skipped rather than
# sent against a shipment in the wrong state.
$statusBlocked = @{}

# ---------------------------------------------------------------- send loop
Write-Host ''
$sent = 0; $skipped = 0; $failed = 0

$cancelled = $false

foreach ($row in $manifest) {
    # Cancellation is checked BETWEEN messages, never mid-put: a half-sent
    # message would leave a shipment in a state nothing recorded.
    if ($CancelFlag -and $CancelFlag['Cancelled']) {
        $cancelled = $true
        Write-Host ''
        Write-Host 'Cancelled - stopping cleanly at a message boundary. Re-run with -Resume to continue.' -ForegroundColor Yellow
        break
    }

    $key  = ('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)
    $path = Join-Path $dir ([string]$row.File)
    $label = ('[{0,3}] {1,-8} {2}  ship {3} -> {4}' -f $row.Seq, $row.MsgType, $row.ScenarioId, $row.LegacyShipNum, $row.Queue)

    if ($alreadyOk.ContainsKey($key)) {
        Write-Host "$label  SKIP (already OK)" -ForegroundColor Cyan
        $skipped++
        continue
    }

    # The shipment never reached the status this scenario requires, so its
    # MODIFY would land against a shipment in the wrong state. Record the
    # skip explicitly - silence here would read as a passing test.
    # A test case is one scenario at one status on one queue side. The same
    # scenario at a different status is a DIFFERENT case, so one failing must
    # not skip the others - the status has to be in this key.
    $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
    $gate = Get-StatusSkipDecision -MsgType ([string]$row.MsgType) -SideKey $sideKey -Blocked $statusBlocked
    if ($gate.Skip) {
        $why = $gate.Reason
        Add-RunLogEntry -Path $runlogPath -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            MsgType = [string]$row.MsgType; Queue = [string]$row.Queue; LegacyShipNum = [string]$row.LegacyShipNum
            Status = 'SKIPPED'; MqMessageId = ''; Error = "required status not reached, MODIFY not sent: $why" }
        Write-Host "$label  SKIPPED - required status not reached" -ForegroundColor Yellow
        $failed++
        continue
    }

    if (-not (Test-Path $path)) {
        # Missing file: fatal for an ADD (guardrail 6), logged failure otherwise.
        $err = "payload file missing: $($row.File)"
        if (-not $DryRun) {
            Add-RunLogEntry -Path $runlogPath -Row @{
                TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
                MsgType = [string]$row.MsgType; Queue = [string]$row.Queue; LegacyShipNum = [string]$row.LegacyShipNum
                Status = 'FAIL'; MqMessageId = ''; Error = $err }
        }
        Write-Host "$label  FAIL - $err" -ForegroundColor Red
        $failed++
        if ($row.MsgType -eq 'ADD') { throw "ADD failed ($err) - stopping the run; its MODIFY would have nothing to target." }
        continue
    }

    # Anti-corruption gate: the bytes about to be sent must be the bytes that
    # were verified.
    if ($proof.ContainsKey([string]$row.File)) {
        $nowHash = (Get-FileHash -Path $path -Algorithm SHA256).Hash
        if ($nowHash -ne [string]$proof[[string]$row.File].Sha256) {
            throw "payload $($row.File) has CHANGED since Test-Payload verified it (hash mismatch). Re-run Test-Payload.ps1. Nothing sent from this point."
        }
    }

    if ($DryRun) {
        Write-Host "$label  would send $(([System.IO.File]::ReadAllBytes($path)).Length) bytes, then wait $($row.DelayAfterSeconds)s" -ForegroundColor Gray
        $sent++
        continue
    }

    $msgId = ''
    $err = ''
    try {
        $msgId = Send-MqPayload -Config $cfg -Classpath $classpath -QueueName ([string]$row.Queue) -PayloadPath $path
    } catch {
        $err = $_.Exception.Message
    }

    $status = 'OK'
    if ($err) { $status = 'FAIL' }
    Add-RunLogEntry -Path $runlogPath -Row @{
        TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
        MsgType = [string]$row.MsgType; Queue = [string]$row.Queue; LegacyShipNum = [string]$row.LegacyShipNum
        Status = $status; MqMessageId = $msgId; Error = $err }

    if ($err) {
        Write-Host "$label  FAIL - $err" -ForegroundColor Red
        $failed++
        if ($row.MsgType -eq 'ADD') {
            throw "ADD for scenario $($row.ScenarioId) failed - stopping the run (guardrail: a MODIFY without its ADD is misleading noise). Fix and re-run with -Resume."
        }
        continue
    }

    Write-Host "$label  OK  msgid $msgId" -ForegroundColor Green
    $sent++

    $delay = 0
    $dp = $row.PSObject.Properties['DelayAfterSeconds']
    if ($dp -and "$($dp.Value)" -match '^\d+$') { $delay = [int]$dp.Value }
    if ($delay -gt 0) {
        Write-Host "      waiting ${delay}s..." -ForegroundColor DarkGray
        Start-Sleep -Seconds $delay
    }

    # ---- push to the required operational status, after the ADD ----------
    # The gap above has already elapsed, so the shipment has had the
    # configured time to appear before we go looking for its load id.
    $required = (Get-RowValue $row 'Status')
    if ($statusSettings -and $row.MsgType -eq 'ADD' -and $required -ne '') {
        $ship = [string]$row.LegacyShipNum
        $tcId = (Get-RowValue $row 'TestCaseId')
        if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }
        Write-Host "      status: driving $ship to $required ($tcId)..." -ForegroundColor DarkGray
        $known = ''
        if ($loadIdMap.ContainsKey($ship)) { $known = $loadIdMap[$ship] }
        $sres = Set-ShipmentStatus -ShipmentNumber $ship -TargetStatus $required `
                    -Settings $statusSettings -SystemLoadId $known -Token $StatusToken -Config $cfg
        Add-CsvRow -Path $statusResultsPath -Columns $HarnessStatusResultColumns -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            TestCaseId = $tcId; Status = $required
            QueueLabel = (Get-RowValue $row 'QueueLabel'); LegacyShipNum = $ship
            SystemLoadId = [string]$sres.SystemLoadId; RequiredStatus = $required
            StatusReached = [string]$sres.StatusReached; Ok = [string]$sres.Ok
            ElapsedMs = [string]$sres.ElapsedMs
            Error = [string]$sres.Error }   # verbatim fault body, never shortened

        if ($sres.Ok) {
            Write-Host "      status: reached $($sres.StatusReached)" -ForegroundColor Green
        } else {
            # Not fatal to the run: this scenario-side is failed and its
            # MODIFY skipped, while other scenarios carry on.
            $statusBlocked[$sideKey] = [string]$sres.Error
            Write-Host "      status: FAILED - $($sres.Error)" -ForegroundColor Red
            $failed++
        }
    }
}

Write-Host ''
Write-Host ("Done: {0} sent, {1} skipped, {2} failed.  Run log: {3}" -f $sent, $skipped, $failed, $runlogPath) -ForegroundColor Cyan
if ($statusBlocked.Count -gt 0) {
    Write-Host ("Status: {0} scenario-side(s) never reached their required status; their MODIFYs were SKIPPED:" -f $statusBlocked.Count) -ForegroundColor Yellow
    foreach ($k in $statusBlocked.Keys) { Write-Host "  $k - $($statusBlocked[$k])" -ForegroundColor Yellow }
}
if (-not $DryRun) {
    Write-Host "Next:  .\Verify-Ids.ps1 -Mode PostRun -RunId $thisRunId" -ForegroundColor White
}
Write-Host ''
# A cancelled run is not a failed one: report it as stopped, so an operator is
# not hunting for a defect that never happened.
if ($cancelled) { Write-Host "Run CANCELLED after $sent message(s). Resume with -Resume." -ForegroundColor Yellow; return }
if ($failed -gt 0) { throw "$failed message(s) failed - see $runlogPath" }
