<#
    Send-Payloads.ps1

    Replays a run's manifest to MQ, BATCHED: every ADD back to back, one
    settle wait, every case pushed to its operational status and verified in
    the TMS load database; then every MODIFY back to back, one settle wait,
    one status read per case. Writes the owner's regression CSV
    (reporting.regressionCsvDir/<date-time>.csv) after the ADD phase and
    updates it after the MODIFY phase. Resumable, immediate-append run log.
    The two phases are -MsgTypes ADD and -MsgTypes MODIFY,MODIFY2 -Resume,
    which is how the UI runs them with the owner's check in between.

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
    # CSV of LegacyShipNum,SystemLoadId - a manual override for the load-id
    # lookup. Normally the lookup runs against the TMS load database
    # (config.json loadDatabase) and this is not needed; an id given here
    # wins over the lookup for that shipment.
    [string]   $SystemLoadIdCsv = '',
    [string]   $StatusToken     = '',
    # Password for the TMS load database, for a one-off. Normally resolved
    # from TMS_LOAD_DB_PASSWORD, then Credential Manager (TMS_LOAD_DB), then a
    # prompt - which happens once, up front, before the first message.
    [string]   $LoadDbPassword  = '',

    # Send only these message types. This is what makes the two-phase flow
    # possible - send every ADD, review the shipment ids, then come back and
    # send the MODIFYs - and it works exactly the same headless as it does
    # behind the UI's verification gate.
    [string[]] $MsgTypes = @(),
    # Guardrail 13: a real send of ADDs requires a PASSING Verify-Ids PreFlight
    # for this run (verify-preflight-results.csv, every ADD id Ok) - an id that
    # already exists would turn the ADD into a silent MODIFY. This switch is
    # the deliberate override for a re-send someone has already reasoned about;
    # the UI never uses it.
    [switch]   $SkipIdCheck,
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
$manifestAll = $manifest   # before -Only / -MsgTypes narrow it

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

# ---------------------------------------------------------------- id pre-flight gate
# Guardrail 13. Only when ADDs are about to go out for real: every ADD id in
# this run must have a PASSING PreFlight row (absent in PCS, and absent in TMS
# when the load database is configured). Checked HERE, not left to the
# runbook, because the UI's ADD phase and a headless run must be equally safe.
$addRowsAll = @($manifestAll | Where-Object { [string]$_.MsgType -eq 'ADD' })
if (-not $DryRun -and -not $SkipIdCheck -and $addRowsAll.Count -gt 0 -and
    ($MsgTypes.Count -eq 0 -or @($MsgTypes | Where-Object { $_.Trim().ToUpper() -eq 'ADD' }).Count -gt 0)) {
    $pfPath = Join-Path $dir 'verify-preflight-results.csv'
    if (-not (Test-Path $pfPath)) {
        throw ("no verify-preflight-results.csv in $dir - run  .\Verify-Ids.ps1 -Mode PreFlight -RunId $thisRunId  before sending ADDs. " +
               "Guardrail 13: an id that already exists in PCS or TMS would make the ADD a silent MODIFY. -SkipIdCheck overrides this deliberately.")
    }
    $pf = @(Import-Csv -Path $pfPath)
    $bad = @($pf | Where-Object { (Get-RowValue $_ 'Ok') -ne 'True' })
    if ($bad.Count -gt 0) {
        throw ("Verify-Ids PreFlight recorded $($bad.Count) failure(s) for this run ($(@($bad | ForEach-Object { "$($_.Id) $($_.Role) $($_.State)" }) -join '; ')) - " +
               "not sending. Regenerate with fresh ids, or -SkipIdCheck if this is a deliberate re-send.")
    }
    $checked = @{}
    foreach ($r in $pf) { if ((Get-RowValue $r 'Role') -eq 'ADD') { $checked[[string]$r.Id] = $true } }
    $unchecked = @($addRowsAll | ForEach-Object { [string]$_.LegacyShipNum } | Sort-Object -Unique | Where-Object { -not $checked.ContainsKey($_) })
    if ($unchecked.Count -gt 0) {
        throw ("PreFlight results do not cover ADD id(s) $($unchecked -join ', ') - re-run  .\Verify-Ids.ps1 -Mode PreFlight -RunId $thisRunId")
    }
    $tmsRows = @($pf | Where-Object { (Get-RowValue $_ 'Role') -eq 'TMS' }).Count
    Write-Host "  ids    : PreFlight passed for $($checked.Count) ADD id(s) in PCS$(if ($tmsRows -gt 0) { ' and TMS' } else { ' (TMS side was not checked)' })" -ForegroundColor Cyan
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
# An ADD triggers the push; a case's LAST message triggers the after-MODIFY
# observation. Both need the readers, so any message with a Status counts.
$wantsStatus = @($manifest | Where-Object { (Get-RowValue $_ 'Status') -ne '' }).Count -gt 0

# Which message closes each test case - the one after which the status is
# observed. From ActionSequence when the manifest carries it, else the
# highest-Seq message of the case. Computed over the UNFILTERED manifest so a
# -MsgTypes MODIFY phase still knows MODIFY2 is the closer when there is one.
$caseLastType = @{}
foreach ($m in $manifestAll) {
    $ck = ('{0}|{1}|{2}' -f $m.ScenarioId, (Get-RowValue $m 'Status'), $m.Queue)
    $seq = (Get-RowValue $m 'ActionSequence')
    if ($seq) {
        $parts = @($seq -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($parts.Count -gt 0) { $caseLastType[$ck] = $parts[$parts.Count - 1] }
    } elseif (-not $caseLastType.ContainsKey($ck) -or [int]$m.Seq -gt [int]$caseLastType[$ck + '#seq']) {
        $caseLastType[$ck] = [string]$m.MsgType
        $caseLastType[$ck + '#seq'] = [int]$m.Seq
    }
}
$afterModifyPath = Join-Path $dir 'status-after-modify.csv'
$statusSettings = $null
$statusResultsPath = Join-Path $dir 'status-results.csv'
$loadIdMap = @{}
$loadIdReader = $null; $statusReader = $null; $carrierReader = $null
if ($wantsStatus -and -not $SkipStatusPush -and -not $DryRun) {
    $statusSettings = Get-StatusApiSettings -Config $cfg
    Write-Host "  status : pushing to required_status via $($statusSettings.Environment) ($($statusSettings.BaseUrl))" -ForegroundColor Cyan
    # The TMS load database readers - load id, status poll, carrier. Built
    # ONCE here, before the first message, so a password prompt cannot land
    # in the middle of a run. A configured-but-incomplete section is reported
    # and the run continues reader-less: every push then reports UNVERIFIED
    # and its MODIFY is skipped, which is the honest outcome.
    $readers = $null
    try { $readers = New-LoadDbReaders -Config $cfg -HarnessRoot $PSScriptRoot -Password $LoadDbPassword }
    catch { Write-Host "  loaddb : NOT USABLE - $($_.Exception.Message)" -ForegroundColor Yellow }
    if ($readers) {
        $loadIdReader = $readers.LoadIdReader; $statusReader = $readers.StatusReader; $carrierReader = $readers.CarrierReader
        Write-Host "  loaddb : $($readers.Description)" -ForegroundColor Cyan
    } else {
        Write-Host '  loaddb : none - every status push will report UNVERIFIED and its MODIFY will be skipped' -ForegroundColor Yellow
    }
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
#
# Seeded from status-results.csv, not just from pushes made in THIS process:
# the two-phase flow (the UI's gate, or -MsgTypes ADD then -MsgTypes MODIFY
# -Resume) runs the MODIFY phase in a fresh process, and without this the
# MODIFYs of every shipment that failed its push in the ADD phase would go out
# anyway - looking exactly like a real test result. The last recorded outcome
# per test case wins.
$statusBlocked = @{}
$lastOutcome = @{}      # last status-results row per ScenarioId|Status|QueueLabel
if (Test-Path $statusResultsPath) {
    foreach ($sr in @(Import-Csv -Path $statusResultsPath)) {
        $k = ('{0}|{1}|{2}' -f (Get-RowValue $sr 'ScenarioId'), (Get-RowValue $sr 'Status'), (Get-RowValue $sr 'QueueLabel'))
        $lastOutcome[$k] = $sr
    }
    foreach ($row in $manifest) {
        $k = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), (Get-RowValue $row 'QueueLabel'))
        if (-not $lastOutcome.ContainsKey($k)) { continue }
        $sr = $lastOutcome[$k]
        if ((Get-RowValue $sr 'Ok') -eq 'True') { continue }
        $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
        if (-not $statusBlocked.ContainsKey($sideKey)) {
            $statusBlocked[$sideKey] = ('recorded in status-results.csv: reached ''{0}'' - {1}' -f (Get-RowValue $sr 'StatusReached'), (Get-RowValue $sr 'Error'))
        }
    }
    if ($statusBlocked.Count -gt 0) {
        Write-Host "  status : $($statusBlocked.Count) test case(s) failed their status push earlier in this run - their MODIFYs will be SKIPPED" -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------- send loop
#
# THE FLOW (owner spec 2026-09-03 - "needs to be fast"):
#
#   ADD phase     every ADD in the manifest goes out back to back, no waits.
#                 Then ONE settle wait - timing.addSettleSeconds (60) after a
#                 single ADD, timing.batchSettleSeconds (120) after several -
#                 for PCS -> Logic App -> TMS to absorb them. Then, per test
#                 case: read the status the load landed in (status after ADD),
#                 push it to the case's status, verify in the load database,
#                 and write the regression CSV.
#   MODIFY phase  every MODIFY / MODIFY2 goes out back to back (skipping cases
#                 whose push failed), ONE settle wait, then one status read per
#                 case, recorded in the same regression CSV (status after
#                 MODIFY) and in status-after-modify.csv for the report.
#
# The two phases are -MsgTypes ADD and -MsgTypes MODIFY,MODIFY2 -Resume - the
# UI runs them with the owner's check in between. With no -MsgTypes both run
# in one process, one after the other. The manifest's DelayAfterSeconds is no
# longer honoured: per-message waits are what made the old flow slow.
Write-Host ''
$script:sent = 0; $script:skipped = 0; $script:failed = 0
$cancelled = $false

function Test-Cancelled {
    # Cancellation is checked BETWEEN messages, never mid-put: a half-sent
    # message would leave a shipment in a state nothing recorded.
    if ($CancelFlag -and $CancelFlag['Cancelled']) {
        $script:cancelled = $true
        Write-Host ''
        Write-Host 'Cancelled - stopping cleanly at a message boundary. Re-run with -Resume to continue.' -ForegroundColor Yellow
        return $true
    }
    return $false
}

function Send-ManifestMessage {
    <#
        One manifest row through every gate and onto the queue. Returns
        SENT, SKIP (already OK), GATED (push failed, MODIFY withheld), DRY,
        or FAIL. Throws on a failed ADD (guardrail 6).
    #>
    param($row)
    $key  = ('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)
    $path = Join-Path $dir ([string]$row.File)
    $label = ('[{0,3}] {1,-8} {2}  ship {3} -> {4}' -f $row.Seq, $row.MsgType, $row.ScenarioId, $row.LegacyShipNum, $row.Queue)

    if ($alreadyOk.ContainsKey($key)) {
        Write-Host "$label  SKIP (already OK)" -ForegroundColor Cyan
        $script:skipped++
        return 'SKIP'
    }

    # The shipment never reached the status this scenario requires, so its
    # MODIFY would land against a shipment in the wrong state. Record the
    # skip explicitly - silence here would read as a passing test. A test
    # case is one scenario at one status on one queue side, so the status is
    # part of the key: the same scenario at another status is another case.
    $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
    $gate = Get-StatusSkipDecision -MsgType ([string]$row.MsgType) -SideKey $sideKey -Blocked $statusBlocked
    if ($gate.Skip) {
        Add-RunLogEntry -Path $runlogPath -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            MsgType = [string]$row.MsgType; Queue = [string]$row.Queue; LegacyShipNum = [string]$row.LegacyShipNum
            Status = 'SKIPPED'; MqMessageId = ''; Error = "required status not reached, MODIFY not sent: $($gate.Reason)" }
        Write-Host "$label  SKIPPED - required status not reached" -ForegroundColor Yellow
        $script:failed++
        return 'GATED'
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
        $script:failed++
        if ($row.MsgType -eq 'ADD') { throw "ADD failed ($err) - stopping the run; its MODIFY would have nothing to target." }
        return 'FAIL'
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
        Write-Host "$label  would send $(([System.IO.File]::ReadAllBytes($path)).Length) bytes" -ForegroundColor Gray
        $script:sent++
        return 'DRY'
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
        $script:failed++
        if ($row.MsgType -eq 'ADD') {
            throw "ADD for scenario $($row.ScenarioId) failed - stopping the run (guardrail: a MODIFY without its ADD is misleading noise). Fix and re-run with -Resume."
        }
        return 'FAIL'
    }
    Write-Host "$label  OK  msgid $msgId" -ForegroundColor Green
    $script:sent++
    return 'SENT'
}

function Get-SettleSeconds {
    # One wait for the whole batch: 60 s after a single message, 120 s after
    # several (owner, 2026-09-03). Both from config.timing.
    param([int]$SentCount)
    $single = 60; $batch = 120
    $tp = $cfg.PSObject.Properties['timing']
    if ($tp -and $tp.Value) {
        if ($tp.Value.PSObject.Properties['addSettleSeconds'])   { $single = [int]$tp.Value.addSettleSeconds }
        if ($tp.Value.PSObject.Properties['batchSettleSeconds']) { $batch  = [int]$tp.Value.batchSettleSeconds }
    }
    if ($SentCount -gt 1) { return $batch }
    return $single
}

function Read-StatusName {
    # One read of the load's status by shipment number, decoded by name.
    # NOT FOUND when the shipment is not on the TMS side; UNVERIFIED when the
    # read itself failed (the reason goes into Notes, verbatim).
    param([string]$Ship)
    if (-not $statusReader) { return [pscustomobject]@{ Name = 'UNVERIFIED'; Error = 'no load database status reader configured' } }
    try {
        $raw = [string](& $statusReader $Ship)
    } catch {
        return [pscustomobject]@{ Name = 'UNVERIFIED'; Error = "status read failed: $($_.Exception.Message)" }
    }
    if ($raw.Trim() -eq '') { return [pscustomobject]@{ Name = 'NOT FOUND'; Error = '' } }
    if ($raw -match '^\s*\d+\s*$') { return [pscustomobject]@{ Name = (ConvertFrom-StatusId -Settings $statusSettings -StatusId $raw); Error = '' } }
    return [pscustomobject]@{ Name = $raw.Trim().ToUpper(); Error = '' }
}

$adds = @($manifest | Where-Object { [string]$_.MsgType -eq 'ADD' })
$mods = @($manifest | Where-Object { [string]$_.MsgType -ne 'ADD' })
$regressionCsv = ''

# ================================================================ ADD phase
$addsSentNow = @()
if ($adds.Count -gt 0) {
    Write-Host "--- ADD phase: $($adds.Count) message(s), sent back to back ---" -ForegroundColor White
    foreach ($row in $adds) {
        if (Test-Cancelled) { break }
        $r = Send-ManifestMessage $row
        if ($r -eq 'SENT') { $addsSentNow += $row }
    }
}

if (-not $cancelled -and $statusSettings -and $adds.Count -gt 0) {
    # Cases still owed a push: an ADD with a Status whose last recorded push
    # did not succeed. A -Resume never re-pushes a case already at its status.
    $toPush = @()
    foreach ($row in $adds) {
        $required = (Get-RowValue $row 'Status')
        if ($required -eq '') { continue }
        $k = ('{0}|{1}|{2}' -f $row.ScenarioId, $required, (Get-RowValue $row 'QueueLabel'))
        if ($lastOutcome.ContainsKey($k) -and (Get-RowValue $lastOutcome[$k] 'Ok') -eq 'True') { continue }
        $toPush += $row
    }

    if ($toPush.Count -gt 0) {
        if ($addsSentNow.Count -gt 0) {
            $settle = Get-SettleSeconds -SentCount $addsSentNow.Count
            if ($settle -gt 0) {
                Write-Host ''
                Write-Host "--- $($addsSentNow.Count) ADD(s) sent. Waiting ${settle}s for TMS to absorb them before touching any status ---" -ForegroundColor White
                Start-Sleep -Seconds $settle
            }
        }
        Write-Host ''
        Write-Host "--- status phase: $($toPush.Count) case(s) ---" -ForegroundColor White
        $regressionCsv = Get-RegressionCsvPath -Config $cfg -HarnessRoot $PSScriptRoot -RunDir $dir -CreateIfMissing
        $regressionRows = @()

        foreach ($row in $toPush) {
            if (Test-Cancelled) { break }
            $required = (Get-RowValue $row 'Status')
            $ship = [string]$row.LegacyShipNum
            $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, $required, $row.Queue)
            $tcId = (Get-RowValue $row 'TestCaseId')
            if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }

            # 1. Where did the ADD leave it? (Normally PLANNED. Recorded as read.)
            $afterAdd = Read-StatusName -Ship $ship
            Write-Host ("  {0,-34} ship {1}  after ADD: {2}" -f $tcId, $ship, $afterAdd.Name) -ForegroundColor DarkGray

            # 2. Push to the case's status and verify in the load database.
            $known = ''
            if ($loadIdMap.ContainsKey($ship)) { $known = $loadIdMap[$ship] }
            $sres = Set-ShipmentStatus -ShipmentNumber $ship -TargetStatus $required `
                        -Settings $statusSettings -SystemLoadId $known -Token $StatusToken -Config $cfg `
                        -LoadIdReader $loadIdReader -StatusReader $statusReader -CarrierReader $carrierReader
            Add-CsvRow -Path $statusResultsPath -Columns $HarnessStatusResultColumns -Row @{
                TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
                TestCaseId = $tcId; Status = $required
                QueueLabel = (Get-RowValue $row 'QueueLabel'); LegacyShipNum = $ship
                SystemLoadId = [string]$sres.SystemLoadId; RequiredStatus = $required
                StatusReached = [string]$sres.StatusReached; Ok = [string]$sres.Ok
                ElapsedMs = [string]$sres.ElapsedMs
                Error = [string]$sres.Error }   # verbatim fault body, never shortened

            $reached = [string]$sres.StatusReached
            if (-not $reached) { $reached = 'FAILED' }
            $notes = @()
            if ($afterAdd.Error) { $notes += "after ADD: $($afterAdd.Error)" }
            if ($sres.Ok) {
                Write-Host ("  {0,-34} pushed to {1}: reached {2} (load {3})" -f $tcId, $required, $reached, $sres.SystemLoadId) -ForegroundColor Green
            } else {
                # Not fatal to the run: this case is failed and its MODIFY
                # will be skipped, while the other cases carry on.
                $statusBlocked[$sideKey] = [string]$sres.Error
                $notes += "push: $($sres.Error)"
                Write-Host ("  {0,-34} pushed to {1}: FAILED - {2}" -f $tcId, $required, $sres.Error) -ForegroundColor Red
                $script:failed++
            }
            $regressionRows += @{
                TestCase = $tcId; TestName = (Get-RowValue $row 'Name'); ShipmentId = $ship
                LoadId = [string]$sres.SystemLoadId; StatusAfterAdd = $afterAdd.Name
                StatusChange = $required; StatusAfterChange = $reached
                Notes = ($notes -join ' | ') }
        }
        if ($regressionRows.Count -gt 0) {
            [void](Update-RegressionCsv -Path $regressionCsv -Rows $regressionRows)
            Write-Host ''
            Write-Host "Regression CSV written: $regressionCsv" -ForegroundColor Cyan
            Write-Host '  (check it now: test name, shipment id, load id, status after ADD, status reached. PassFail is yours to fill.)' -ForegroundColor DarkGray
        }
    }
}

# ================================================================ MODIFY phase
$closedNow = @()
if (-not $cancelled -and $mods.Count -gt 0) {
    Write-Host ''
    Write-Host "--- MODIFY phase: $($mods.Count) message(s), sent back to back ---" -ForegroundColor White
    foreach ($row in $mods) {
        if (Test-Cancelled) { break }
        $r = Send-ManifestMessage $row
        $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
        $lastType = ''
        if ($caseLastType.ContainsKey($sideKey)) { $lastType = [string]$caseLastType[$sideKey] }
        # The case is "closed" once its LAST message has gone out; that is
        # when the status after the MODIFY is worth reading.
        if ($r -eq 'SENT' -and $row.MsgType -eq $lastType) { $closedNow += $row }
    }
}

if (-not $cancelled -and $statusSettings -and $closedNow.Count -gt 0 -and $statusSettings.AfterModifyObserveSeconds -gt 0) {
    $settle = Get-SettleSeconds -SentCount $closedNow.Count
    if ($settle -gt 0) {
        Write-Host ''
        Write-Host "--- $($closedNow.Count) case(s) closed. Waiting ${settle}s for TMS to process the MODIFYs before reading the status ---" -ForegroundColor White
        Start-Sleep -Seconds $settle
    }
    Write-Host ''
    Write-Host '--- status after MODIFY ---' -ForegroundColor White
    if (-not $regressionCsv) { $regressionCsv = Get-RegressionCsvPath -Config $cfg -HarnessRoot $PSScriptRoot -RunDir $dir -CreateIfMissing }
    $regressionRows = @()
    foreach ($row in $closedNow) {
        if (Test-Cancelled) { break }
        $required = (Get-RowValue $row 'Status')
        $ship = [string]$row.LegacyShipNum
        $tcId = (Get-RowValue $row 'TestCaseId')
        if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $after = Read-StatusName -Ship $ship
        $sw.Stop()
        $changed = ($required -ne '' -and $after.Name -ne $required.ToUpper())
        Add-CsvRow -Path $afterModifyPath -Columns $HarnessAfterModifyColumns -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            TestCaseId = $tcId; Status = $required; QueueLabel = (Get-RowValue $row 'QueueLabel')
            LegacyShipNum = $ship; LastMsgType = [string]$row.MsgType; RequiredStatus = $required
            StatusAfterModify = $after.Name; Changed = [string]$changed; Ok = [string](-not $after.Error)
            ObservedMs = [string]$sw.ElapsedMilliseconds; Polls = '1'; Error = $after.Error }
        $colour = 'Green'
        if ($after.Error) { $colour = 'Yellow' } elseif ($changed) { $colour = 'Yellow' }
        Write-Host ("  {0,-34} ship {1}  after {2}: {3}{4}" -f $tcId, $ship, $row.MsgType, $after.Name, $(if ($changed -and -not $after.Error) { "  (was $required)" } else { '' })) -ForegroundColor $colour
        $notes = ''
        if ($after.Error) { $notes = "after MODIFY: $($after.Error)" }
        $regressionRows += @{ TestCase = $tcId; TestName = (Get-RowValue $row 'Name'); ShipmentId = $ship
                              StatusChange = $required; StatusAfterModify = $after.Name; Notes = $notes }
    }
    if ($regressionRows.Count -gt 0) {
        [void](Update-RegressionCsv -Path $regressionCsv -Rows $regressionRows)
        Write-Host ''
        Write-Host "Regression CSV updated: $regressionCsv" -ForegroundColor Cyan
    }
}

Write-Host ''
Write-Host ("Done: {0} sent, {1} skipped, {2} failed.  Run log: {3}" -f $script:sent, $script:skipped, $script:failed, $runlogPath) -ForegroundColor Cyan
if ($statusBlocked.Count -gt 0) {
    Write-Host ("Status: {0} test case(s) never reached their required status; their MODIFYs are SKIPPED:" -f $statusBlocked.Count) -ForegroundColor Yellow
    foreach ($k in $statusBlocked.Keys) { Write-Host "  $k - $($statusBlocked[$k])" -ForegroundColor Yellow }
}
if (-not $DryRun) {
    Write-Host "Next:  .\Verify-Ids.ps1 -Mode PostRun -RunId $thisRunId" -ForegroundColor White
}
Write-Host ''
# A cancelled run is not a failed one: report it as stopped, so an operator is
# not hunting for a defect that never happened.
if ($cancelled) { Write-Host "Run CANCELLED after $($script:sent) message(s). Resume with -Resume." -ForegroundColor Yellow; return }
if ($script:failed -gt 0) { throw "$($script:failed) message(s) failed - see $runlogPath" }
