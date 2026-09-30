<#
    Send-Payloads.ps1

    Replays a run's manifest to MQ, BATCHED: every ADD back to back, one
    settle wait, every case pushed to its operational status and verified in
    the TMS load database; then the MODIFYs in rounds (every MODIFY, a gap,
    every MODIFY2, a gap, ...), one settle wait, one status read per case. Writes the owner's regression CSV
    (reporting.regressionCsvDir/<date-time>.csv) after the ADD phase and
    updates it after the MODIFY phase. Resumable, immediate-append run log.
    The two phases are -MsgTypes ADD and -MsgTypes MODIFY,MODIFY2,...,MODIFY5
    -Resume, which is how the UI runs them with the owner's check in between.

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

function Get-ManifestPhase {
    # ADD, SETUP or MODIFY. Manifests written before 2026-09-14 have no Phase
    # column: their ADDs are ADD and everything else is MODIFY, as before.
    param($row)
    $p = (Get-RowValue $row 'Phase').Trim().ToUpper()
    if ($p) { return $p }
    if ([string]$row.MsgType -eq 'ADD') { return 'ADD' }
    return 'MODIFY'
}

# ---------------------------------------------------------------- -Only filter
if ($Only.Count -gt 0) {
    $wanted = @{}
    # "S01,S02" arrives as ONE string under `powershell.exe -File` - split it, as -MsgTypes is.
    foreach ($o in @($Only | ForEach-Object { [string]$_ -split ',' })) { if ($o.Trim()) { $wanted[$o.Trim()] = $true } }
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
    # Under `powershell.exe -File` (the runbook's launch shape) "MODIFY,MODIFY2"
    # arrives as ONE string, not an array - split it rather than reject it.
    $MsgTypes = @($MsgTypes | ForEach-Object { [string]$_ -split ',' })
    foreach ($t in $MsgTypes) {
        $tt = $t.Trim().ToUpper()
        if (-not $tt) { continue }
        if ($validTypes -notcontains $tt) { throw "-MsgTypes must name $($validTypes -join '/') - got '$t'" }
        $wantTypes[$tt] = $true
    }
    # A SETUP message (a MODIFY kind that finishes creating the shipment -
    # manifest Phase, 2026-09-14) belongs to the ADD phase: it rides with
    # -MsgTypes ADD and is left out of a MODIFY-only phase, whatever its kind.
    $wantAdd = $wantTypes.ContainsKey('ADD')
    $manifest = @($manifest | Where-Object {
        $ph = Get-ManifestPhase $_
        if ($ph -eq 'SETUP') { $wantAdd } else { $wantTypes.ContainsKey([string]$_.MsgType) }
    })
    Write-Host "  types : $(@($wantTypes.Keys | Sort-Object) -join ', ') - $($manifest.Count) message(s)" -ForegroundColor Cyan
    # Nothing to send is not an error since 2026-09-24: a run of only the
    # load-sequence rows (every MODIFY is setup) has an empty MODIFY phase.
    if ($manifest.Count -eq 0) {
        Write-Host "  nothing to send for -MsgTypes $(@($wantTypes.Keys | Sort-Object) -join ',') in this run (every MODIFY of these cases went out as setup with the ADDs, or the phase was already sent) - nothing done" -ForegroundColor Yellow
        return
    }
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
$factsReader = $null; $legsReader = $null
$readers = $null
if ($wantsStatus -and -not $SkipStatusPush -and -not $DryRun) {
    $statusSettings = Get-StatusApiSettings -Config $cfg
    Write-Host "  status : pushing to required_status via $($statusSettings.Environment) ($($statusSettings.BaseUrl))" -ForegroundColor Cyan
    # The TMS load database readers - load id, status poll, carrier. Built
    # ONCE here, before the first message, so a password prompt cannot land
    # in the middle of a run. A configured-but-incomplete section is reported
    # and the run continues reader-less: every push then reports UNVERIFIED
    # and its MODIFY is skipped, which is the honest outcome.
    try { $readers = New-LoadDbReaders -Config $cfg -HarnessRoot $PSScriptRoot -Password $LoadDbPassword }
    catch { Write-Host "  loaddb : NOT USABLE - $($_.Exception.Message)" -ForegroundColor Yellow }
    if ($readers) {
        $loadIdReader = $readers.LoadIdReader; $statusReader = $readers.StatusReader; $carrierReader = $readers.CarrierReader
        $factsReader = $readers.FactsReader; $legsReader = $readers.LegsReader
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
#                 Then ONE settle wait - timing.addSettleSeconds after a
#                 SETUP round (a DD row's second stop) timing.setupGapSeconds (30)
#                 after the ADDs (owner, 2026-09-24), then the settle wait:
#                 single ADD, timing.batchSettleSeconds after several; both
#                 120 since 2026-09-14 evening - for PCS -> Logic App -> TMS
#                 to absorb them. Then, per test case, one at a time with
#                 statusApi.pushGapSeconds between cases (parallelPushes 1:
#                 6 at a time caused errors): read the status the load landed
#                 in (status after ADD), push it to the case's status, verify
#                 in the load database, and write the regression CSV.
#   MODIFY phase  IN ROUNDS (owner, 2026-09-15): every case's MODIFY back to
#                 back, timing.modifyRoundGapSeconds, every MODIFY2, the gap,
#                 every MODIFY3 ... (skipping cases whose push failed). TMS
#                 can take up to ten minutes over a MODIFY, so a case never
#                 gets its next message straight after the last. Then ONE
#                 settle wait and one status read per case, recorded in the
#                 same regression CSV (status after MODIFY) and in
#                 status-after-modify.csv for the report.
#
# The two phases are -MsgTypes ADD and -MsgTypes MODIFY,MODIFY2,..,MODIFY5
# -Resume - the UI runs them with the owner's check in between. With no -MsgTypes both run
# in one process, one after the other. The manifest's DelayAfterSeconds is no
# longer honoured: per-message waits are what made the old flow slow.
Write-Host ''
$script:sent = 0; $script:skipped = 0; $script:failed = 0
# Status pushes that failed are counted APART from failed messages. Every ADD
# went out; the affected MODIFYs are skipped (and counted as failed) in the
# MODIFY phase. The ADD phase must finish normally so the UI can write the
# interim report and open its gate for the other cases - live run
# 2026-09-07: 4 auto-accept lanes threw the whole ADD phase and left 83 good
# cases stuck behind a gate that never opened.
$script:pushFailed = 0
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
    $script:lastSendError = $err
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
    # One wait for the whole batch: addSettleSeconds after a single message,
    # batchSettleSeconds after several (owner, 2026-09-03). Both 120 s since
    # 2026-09-14 evening (owner: wait the full two minutes after the ADDs).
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

function Get-SingleTestSettleSeconds {
    # A SINGLE TEST is a run that holds exactly ONE test case - one scenario
    # at one status, the UI's "Single test" mode or a headless run built the
    # same way. Owner, 2026-09-29: "wait 60 secs in single tests after each
    # stage - after all adds 60 secs, and 1 stage of modify again wait 60
    # secs". timing.singleTestSettleSeconds (60) then replaces the stage
    # waits of the plain flow: the settle after the ADDs before the push
    # (ONLY when no setup message was sent - after a setup round the
    # setupSettleSeconds four minutes stand, see the ADD phase), the gap
    # between MODIFY rounds and the settle after the last MODIFY before the
    # status read. A run with more than one case - the regression matrix, or
    # one scenario at all four statuses - keeps the regression waits
    # (120 / 240). Returns -1 when it does not apply.
    $tp = $cfg.PSObject.Properties['timing']
    if (-not ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['singleTestSettleSeconds'])) { return -1 }
    $keys = @{}
    foreach ($row in $manifestAll) { $keys[('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)] = $true }
    if ($keys.Count -ne 1) { return -1 }
    return [int]$tp.Value.singleTestSettleSeconds
}

function Get-SetupGapSeconds {
    # The wait between the ADDs and the SETUP round (owner, 2026-09-24: "send
    # adds, then send modify after 30 secs, then push"): timing.setupGapSeconds,
    # 30 s. Absent = the ordinary settle wait (120 s, the 2026-09-22 shape).
    # The wait AFTER the setup round, before any status is touched, is still
    # the settle wait.
    $gap = Get-SettleSeconds -SentCount 2
    $tp = $cfg.PSObject.Properties['timing']
    if ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['setupGapSeconds']) { $gap = [int]$tp.Value.setupGapSeconds }
    return $gap
}

function Read-StatusName {
    # One read of the load's status by shipment number, decoded by name.
    # NOT FOUND when the shipment is not on the TMS side; UNVERIFIED when the
    # read itself failed (the reason goes into Notes, verbatim).
    param([string]$Ship)
    return (Read-ShipmentStatusName -ShipmentNumber $Ship -Settings $statusSettings -StatusReader $statusReader)
}

function Write-CaseOutcome {
    <#
        One pushed case's outcome, recorded the same way whichever path
        pushed it (sequential or a parallel worker): a status-results.csv
        row, the console line, the MODIFY gate for a failed push, and the
        regression CSV row it returns.
    #>
    param($Row, $AfterAdd, $Result)
    $required = (Get-RowValue $Row 'Status')
    $ship = [string]$Row.LegacyShipNum
    $sideKey = ('{0}|{1}|{2}' -f $Row.ScenarioId, $required, $Row.Queue)
    $tcId = (Get-RowValue $Row 'TestCaseId')
    if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$Row.ScenarioId) -Status $required }
    $sres = $Result
    # What TMS made of the load now that it is at its status: carrier,
    # service (the 'service id' the owner reads in TMS), stops, legs. Read
    # once, recorded, never judged; blank without the facts queries.
    $facts = Read-LoadFacts -ShipmentNumber $ship -SystemLoadId ([string]$sres.SystemLoadId) `
                 -FactsReader $factsReader -LegsReader $legsReader
    Add-CsvRow -Path $statusResultsPath -Columns $HarnessStatusResultColumns -Row @{
        TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$Row.ScenarioId
        TestCaseId = $tcId; Status = $required
        QueueLabel = (Get-RowValue $Row 'QueueLabel'); LegacyShipNum = $ship
        SystemLoadId = [string]$sres.SystemLoadId; RequiredStatus = $required
        StatusReached = [string]$sres.StatusReached; Ok = [string]$sres.Ok
        ElapsedMs = [string]$sres.ElapsedMs
        Error = [string]$sres.Error    # verbatim fault body, never shortened
        CarrierCode = $facts.Carrier; ServiceCode = $facts.Service; Stops = $facts.Stops; Legs = $facts.Legs }

    $reached = [string]$sres.StatusReached
    if (-not $reached) { $reached = 'FAILED' }
    # Remembered for the after-MODIFY facts read in this same process.
    if ("$($sres.SystemLoadId)".Trim() -ne '' -and -not $loadIdMap.ContainsKey($ship)) { $loadIdMap[$ship] = "$($sres.SystemLoadId)".Trim() }
    $notes = @()
    if ($AfterAdd.Error) { $notes += "after ADD: $($AfterAdd.Error)" }
    if ($facts.Error) { $notes += "facts: $($facts.Error)" }
    $factsText = Format-LoadFacts $facts
    if ($factsText) { Write-Host ("  {0,-34} TMS: {1}" -f '', $factsText) -ForegroundColor DarkGray }
    # A push can succeed with something worth knowing (the carrier
    # auto-accepted, a step was skipped on a re-push): it goes into the
    # regression Notes and on screen, never into Error.
    $pushNote = ''
    if ($sres.PSObject.Properties['Note'] -and $sres.Note) { $pushNote = [string]$sres.Note; $notes += "push: $pushNote" }
    if ($sres.Ok) {
        $noteSuffix = ''
        if ($pushNote) { $noteSuffix = " - $pushNote" }
        Write-Host ("  {0,-34} pushed to {1}: reached {2} (load {3}){4}" -f $tcId, $required, $reached, $sres.SystemLoadId, $noteSuffix) -ForegroundColor Green
    } else {
        # Not fatal to the run: this case is failed and its MODIFY
        # will be skipped, while the other cases carry on.
        $statusBlocked[$sideKey] = [string]$sres.Error
        $notes += "push: $($sres.Error)"
        Write-Host ("  {0,-34} pushed to {1}: FAILED - {2}" -f $tcId, $required, $sres.Error) -ForegroundColor Red
        $script:pushFailed++
    }
    return @{
        TestCase = $tcId; TestName = (Get-RowValue $Row 'Name'); ShipmentId = $ship
        LoadId = [string]$sres.SystemLoadId; StatusAfterAdd = $AfterAdd.Name
        StatusChange = $required; StatusAfterChange = $reached
        CarrierAfterAdd = $facts.Carrier; ServiceAfterAdd = $facts.Service; LegsAfterAdd = $facts.Legs
        Notes = ($notes -join ' | ') }
}

function Get-KnownLoadId {
    # The load id a case's push resolved (status-results.csv, this process or
    # an earlier phase), else one read through the load-id reader; '' when
    # neither knows. For the after-MODIFY facts read - never for a push.
    param($Row)
    $k = ('{0}|{1}|{2}' -f $Row.ScenarioId, (Get-RowValue $Row 'Status'), (Get-RowValue $Row 'QueueLabel'))
    if ($lastOutcome.ContainsKey($k)) {
        $id = (Get-RowValue $lastOutcome[$k] 'SystemLoadId').Trim()
        if ($id) { return $id }
    }
    $ship = [string]$Row.LegacyShipNum
    if ($loadIdMap.ContainsKey($ship)) { return [string]$loadIdMap[$ship] }
    if (-not $loadIdReader) { return '' }
    try {
        $ids = @(& $loadIdReader $ship | Where-Object { "$_" -ne '' })
        if ($ids.Count -eq 1) { return [string]$ids[0] }
    } catch { }
    return ''
}

# The worker a parallel status phase runs in each of its runspaces: pull a
# case off the shared queue, read its status after the ADD, push it with the
# SAME Set-ShipmentStatus the sequential path uses, hand the result back.
# Each worker dot-sources the libraries and builds its own readers (its own
# DbQuery server) from the password the main thread already resolved, so
# nothing prompts inside a runspace. A single-quoted here-string: nothing
# in it is expanded here, it is parsed in the worker.
$statusWorkerScript = @'
param($Sync, $RepoRoot, $ConfigPath, $Token, $LoadDbPassword, $LoadIdMap, $WorkerIndex)
$ErrorActionPreference = 'Stop'
. (Join-Path $RepoRoot 'lib/Harness.Common.ps1')
. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
$cfg = Import-HarnessConfig -Path $ConfigPath
$settings = Get-StatusApiSettings -Config $cfg
$readers = $null
$loadIdReader = $null; $statusReader = $null; $carrierReader = $null
try { $readers = New-LoadDbReaders -Config $cfg -HarnessRoot $RepoRoot -Password $LoadDbPassword } catch { $readers = $null }
if ($readers) { $loadIdReader = $readers.LoadIdReader; $statusReader = $readers.StatusReader; $carrierReader = $readers.CarrierReader }
try {
    while ($true) {
        if ($Sync['Cancel']['Cancelled']) { break }
        $item = $null
        $q = $Sync['Work']
        [System.Threading.Monitor]::Enter($q.SyncRoot)
        try { if ($q.Count -gt 0) { $item = $q.Dequeue() } } finally { [System.Threading.Monitor]::Exit($q.SyncRoot) }
        if ($null -eq $item) { break }
        $out = @{ Index = [int]$item.Index; AfterAddName = ''; AfterAddError = ''; Result = $null; Error = ''; Worker = $WorkerIndex }
        try {
            $after = Read-ShipmentStatusName -ShipmentNumber ([string]$item.Ship) -Settings $settings -StatusReader $statusReader
            $out.AfterAddName = [string]$after.Name; $out.AfterAddError = [string]$after.Error
            $known = ''
            if ($LoadIdMap -and $LoadIdMap.ContainsKey([string]$item.Ship)) { $known = [string]$LoadIdMap[[string]$item.Ship] }
            $out.Result = Set-ShipmentStatus -ShipmentNumber ([string]$item.Ship) -TargetStatus ([string]$item.Required) `
                            -Settings $settings -SystemLoadId $known -Token $Token -Config $cfg `
                            -LoadIdReader $loadIdReader -StatusReader $statusReader -CarrierReader $carrierReader
        } catch {
            $out.Error = "$($_.Exception.Message)"
        }
        $Sync['Results'].Enqueue($out)
    }
} finally {
    if ($readers) { Close-LoadDbReaders -Readers $readers }
}
'@

function Invoke-ParallelStatusPush {
    <#
        Push $Rows (ADD manifest rows) to their statuses $Workers at a time.
        A runspace pool runs $statusWorkerScript in each worker; the main
        thread drains results as they land and records each one through
        Write-CaseOutcome, exactly as the sequential path does. Returns the
        regression rows in manifest order. Cancellation (the UI's flag) stops
        workers at their next case boundary; a case in flight completes.
    #>
    param([object[]]$Rows, [int]$Workers)
    $cancel = $CancelFlag
    if (-not $cancel) { $cancel = [hashtable]::Synchronized(@{ Cancelled = $false }) }
    $work = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $work.Enqueue(@{ Index = $i; Ship = [string]$Rows[$i].LegacyShipNum; Required = (Get-RowValue $Rows[$i] 'Status') })
    }
    $results = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
    $sync = [hashtable]::Synchronized(@{ Work = $work; Results = $results; Cancel = $cancel })
    # Secrets resolved ONCE here (a prompt cannot happen inside a runspace)
    # and handed to the workers in memory; never logged.
    $token = Get-StatusApiToken -Settings $statusSettings -Token $StatusToken
    $pw = ''
    if ($readers) { $pw = Get-LoadDbReaderSecret -Id $readers.Id }

    $pool = [runspacefactory]::CreateRunspacePool(1, $Workers)
    $pool.Open()
    $shells = @()
    $outcomes = @{}
    try {
        for ($w = 0; $w -lt $Workers; $w++) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($statusWorkerScript).AddArgument($sync).AddArgument($PSScriptRoot).AddArgument($ConfigPath).AddArgument($token).AddArgument($pw).AddArgument($loadIdMap).AddArgument($w)
            $shells += @{ Shell = $ps; Handle = $ps.BeginInvoke() }
        }
        $done = 0
        while ($done -lt $Rows.Count) {
            if ($CancelFlag -and $CancelFlag['Cancelled'] -and -not $script:cancelled) { [void](Test-Cancelled) }
            $drained = $false
            while ($results.Count -gt 0) {
                $r = $results.Dequeue()
                $row = $Rows[[int]$r.Index]
                $afterAdd = [pscustomobject]@{ Name = [string]$r.AfterAddName; Error = [string]$r.AfterAddError }
                $sres = $r.Result
                if ($null -eq $sres) {
                    $sres = [pscustomobject]@{
                        ShipmentNumber = [string]$row.LegacyShipNum; RequiredStatus = (Get-RowValue $row 'Status')
                        StatusReached = ''; SystemLoadId = ''; Ok = $false; ElapsedMs = 0; Calls = @()
                        Error = "status push worker failed: $($r.Error)"; Note = '' }
                }
                $tcId = (Get-RowValue $row 'TestCaseId')
                Write-Host ("  {0,-34} ship {1}  after ADD: {2}" -f $tcId, $row.LegacyShipNum, $afterAdd.Name) -ForegroundColor DarkGray
                $outcomes[[int]$r.Index] = Write-CaseOutcome -Row $row -AfterAdd $afterAdd -Result $sres
                $done++
                $drained = $true
            }
            if ($done -ge $Rows.Count) { break }
            $running = @($shells | Where-Object { -not $_.Handle.IsCompleted }).Count
            if ($running -eq 0 -and $results.Count -eq 0) { break }    # cancelled, or every worker died
            if (-not $drained) { Start-Sleep -Milliseconds 250 }
        }
    } finally {
        foreach ($s in $shells) {
            try { [void]$s.Shell.EndInvoke($s.Handle) }
            catch { Write-Host "  status worker error: $($_.Exception.Message)" -ForegroundColor Red }
            $s.Shell.Dispose()
        }
        $pool.Close(); $pool.Dispose()
    }
    $rows = @()
    for ($i = 0; $i -lt $Rows.Count; $i++) { if ($outcomes.ContainsKey($i)) { $rows += $outcomes[$i] } }
    $missing = $Rows.Count - $rows.Count
    if ($missing -gt 0) { Write-Host "  $missing case(s) were not pushed (cancelled or worker failure) - re-run with -Resume to push them" -ForegroundColor Yellow }
    return $rows
}

# The ADD phase is every message that CREATES the shipment: the ADD and any
# SETUP message (a second destination, say) that the row says belongs with
# it. The MODIFY phase is the test itself. Phase comes from the manifest.
$addPhase = @($manifest | Where-Object { (Get-ManifestPhase $_) -ne 'MODIFY' })
$adds = @($addPhase | Where-Object { [string]$_.MsgType -eq 'ADD' })
$setups = @($addPhase | Where-Object { (Get-ManifestPhase $_) -eq 'SETUP' })
$mods = @($manifest | Where-Object { (Get-ManifestPhase $_) -eq 'MODIFY' })
$regressionCsv = ''
$script:lastSendError = ''

# Everything from here on runs inside one try so the readers' DbQuery server
# (one JVM for the run, 2026-09-14) is closed however the run ends.
try {
# ================================================================ ADD phase
$addsSentNow = @()
$setupsSentNow = @()
$setupFailed = @{}       # sideKey -> why the setup message did not go out
if ($addPhase.Count -gt 0) {
    $setupNote = ''
    if ($setups.Count -gt 0) { $setupNote = ", then $($setups.Count) setup message(s) after the settle wait" }
    Write-Host "--- ADD phase: $($adds.Count) ADD(s), sent back to back$setupNote ---" -ForegroundColor White
    foreach ($row in $adds) {
        if (Test-Cancelled) { break }
        $r = Send-ManifestMessage $row
        if ($r -eq 'SENT') { $addsSentNow += $row }
    }
    # SETUP messages (a second destination) go out in their own round AFTER
    # the ADDs, never right behind their ADD (2026-09-22). Sent back to
    # back with the ADD on 2026-09-15 they dropped every load to OPEN; sent
    # as a plain MODIFY to a load that had settled at PLANNED
    # (run-20260922-130256, every DD case at PLANNED) the second leg
    # attached and the load stayed PLANNED. So: ADDs, wait, setups, wait,
    # then the pushes. IN ROUNDS BY KIND since 2026-09-24 (owner, the
    # load-sequence rows: "send all add, then modify, wait again, then the
    # 2nd modify"): every setup MODIFY, the setup gap, every setup MODIFY2,
    # ... - the same timing.setupGapSeconds between the ADDs and round 1
    # and between rounds.
    if (-not $cancelled -and $setups.Count -gt 0) {
        $setupGap = Get-SetupGapSeconds
        if ($addsSentNow.Count -gt 0 -and $setupGap -gt 0) {
            Write-Host ''
            Write-Host "--- $($addsSentNow.Count) ADD(s) sent. Waiting ${setupGap}s (timing.setupGapSeconds) for TMS to plan them before the setup messages ---" -ForegroundColor White
            Start-Sleep -Seconds $setupGap
        }
        $setupRounds = @()
        foreach ($kind in (Get-HarnessModifyMsgTypes)) {
            $inRound = @($setups | Where-Object { [string]$_.MsgType -eq $kind })
            if ($inRound.Count -gt 0) { $setupRounds += ,@{ Kind = $kind; Rows = $inRound } }
        }
        $setupRoundNote = ($setupRounds | ForEach-Object { '{0} x {1}' -f $_.Rows.Count, $_.Kind }) -join ', '
        Write-Host "--- setup phase: $($setups.Count) setup message(s) that complete the shipments, in $($setupRounds.Count) round(s) ($setupRoundNote), ${setupGap}s between rounds ---" -ForegroundColor White
        $setupRoundsSent = 0
        foreach ($setupRound in $setupRounds) {
          if (Test-Cancelled) { break }
          if ($setupRoundsSent -gt 0 -and $setupGap -gt 0) {
              Write-Host "--- waiting ${setupGap}s (timing.setupGapSeconds) for TMS to absorb the previous setup round before sending $($setupRound.Kind) ---" -ForegroundColor White
              Start-Sleep -Seconds $setupGap
          }
          Write-Host "--- setup round: $($setupRound.Kind) - $($setupRound.Rows.Count) message(s) ---" -ForegroundColor White
          $setupRoundsSent++
          foreach ($row in $setupRound.Rows) {
            if (Test-Cancelled) { break }
            $r = Send-ManifestMessage $row
            if ($r -eq 'SENT') { $setupsSentNow += $row }
            # A setup message that fails leaves the shipment half-created: the
            # case is failed here (its push is skipped and recorded, its MODIFYs
            # withheld), the other cases carry on. An ADD failure still stops the
            # run (guardrail 6) inside Send-ManifestMessage.
            if ($r -eq 'FAIL') {
                $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
                if (-not $setupFailed.ContainsKey($sideKey)) {
                    $setupFailed[$sideKey] = "setup message $($row.MsgType) failed to send: $($script:lastSendError)"
                }
            }
          }
        }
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
        # One settle wait before any status is touched: after the setup
        # round when there was one (the ADDs already had theirs), else after
        # the ADDs.
        $settleFor = $addsSentNow.Count; $settleWhat = 'ADD(s)'
        if ($setupsSentNow.Count -gt 0) { $settleFor = $setupsSentNow.Count; $settleWhat = 'setup message(s)' }
        if ($settleFor -gt 0) {
            $settle = Get-SettleSeconds -SentCount $settleFor
            $settleKey = 'timing.addSettleSeconds / batchSettleSeconds'
            if ($setupsSentNow.Count -gt 0) {
                # A setup message is a MODIFY on the wire, and the owner wants
                # four minutes after any MODIFY before the next thing happens
                # (2026-09-24): timing.setupSettleSeconds, absent = the settle.
                $tp = $cfg.PSObject.Properties['timing']
                if ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['setupSettleSeconds']) { $settle = [int]$tp.Value.setupSettleSeconds; $settleKey = 'timing.setupSettleSeconds' }
            }
            # A single test case: 60 s after the ADDs (owner, 2026-09-29) -
            # but NEVER after a setup round. A setup message is a MODIFY on
            # the wire and TMS needs the four minutes to attach the second
            # stop before the push: with 60 s here (2026-09-30 00:15 - 03:39,
            # five DD single tests) every push found ONE leg, and a stop
            # sent to a load already tendered never attaches. The 60 s is for
            # the plain ADD -> push flow (S27 and the same-destination rows).
            if ($setupsSentNow.Count -eq 0) {
                $oneCase = Get-SingleTestSettleSeconds
                if ($oneCase -ge 0) { $settle = $oneCase; $settleKey = 'timing.singleTestSettleSeconds - this run is a single test case' }
            }
            if ($settle -gt 0) {
                Write-Host ''
                Write-Host "--- $settleFor $settleWhat sent. Waiting ${settle}s ($settleKey) for TMS to absorb them before touching any status ---" -ForegroundColor White
                Start-Sleep -Seconds $settle
            }
        }
        Write-Host ''
        $regressionCsv = Get-RegressionCsvPath -Config $cfg -HarnessRoot $PSScriptRoot -RunDir $dir -CreateIfMissing
        $regressionRows = @()

        # 0. A case whose setup message never went out is not pushed: the
        #    shipment is not the one the test describes. Recorded in
        #    status-results.csv (Ok=False) so the MODIFY phase - even in a
        #    fresh process - skips its MODIFYs.
        $pushList = @()
        foreach ($row in $toPush) {
            $required = (Get-RowValue $row 'Status')
            $ship = [string]$row.LegacyShipNum
            $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, $required, $row.Queue)
            if (-not $setupFailed.ContainsKey($sideKey)) { $pushList += $row; continue }
            $tcId = (Get-RowValue $row 'TestCaseId')
            if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }
            $why = [string]$setupFailed[$sideKey]
            Add-CsvRow -Path $statusResultsPath -Columns $HarnessStatusResultColumns -Row @{
                TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
                TestCaseId = $tcId; Status = $required
                QueueLabel = (Get-RowValue $row 'QueueLabel'); LegacyShipNum = $ship
                SystemLoadId = ''; RequiredStatus = $required
                StatusReached = 'SETUP FAILED'; Ok = 'False'; ElapsedMs = '0'; Error = $why }
            $statusBlocked[$sideKey] = $why
            $script:pushFailed++
            Write-Host ("  {0,-34} ship {1}  NOT PUSHED - {2}" -f $tcId, $ship, $why) -ForegroundColor Red
            $regressionRows += @{
                TestCase = $tcId; TestName = (Get-RowValue $row 'Name'); ShipmentId = $ship
                LoadId = ''; StatusAfterAdd = ''; StatusChange = $required; StatusAfterChange = 'SETUP FAILED'
                Notes = "setup: $why" }
        }

        # How many cases at once: statusApi.parallelPushes (2026-09-14). The
        # sequential cost was TMS's own latency per case - each push waits for
        # CUR_OPTLSTAT_ID to move - so N cases at a time overlap those waits.
        $workers = 1
        if ($statusSettings.PSObject.Properties['ParallelPushes']) { $workers = [int]$statusSettings.ParallelPushes }
        if ($workers -lt 1) { $workers = 1 }
        if ($workers -gt $pushList.Count) { $workers = $pushList.Count }
        $parallelNote = ''
        if ($workers -gt 1) { $parallelNote = " - $workers at a time (statusApi.parallelPushes)" }
        Write-Host "--- status phase: $($pushList.Count) case(s)$parallelNote ---" -ForegroundColor White

        if ($workers -le 1) {
            # A pause between cases (statusApi.pushGapSeconds, 2026-09-14
            # evening): the owner found back-to-back pushes caused errors.
            $gap = 0
            if ($statusSettings.PSObject.Properties['PushGapSeconds']) { $gap = [int]$statusSettings.PushGapSeconds }
            $pushedSoFar = 0
            foreach ($row in $pushList) {
                if (Test-Cancelled) { break }
                if ($gap -gt 0 -and $pushedSoFar -gt 0) { Start-Sleep -Seconds $gap }
                $pushedSoFar++
                $required = (Get-RowValue $row 'Status')
                $ship = [string]$row.LegacyShipNum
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
                $regressionRows += (Write-CaseOutcome -Row $row -AfterAdd $afterAdd -Result $sres)
            }
        } else {
            $regressionRows += @(Invoke-ParallelStatusPush -Rows $pushList -Workers $workers)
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
    # IN ROUNDS (owner, 2026-09-15: "send all 1st modify, then all 2nd
    # modify, and so on" - TMS can take up to ten minutes over a MODIFY, so a
    # case's MODIFY2 must not follow its MODIFY straight away). Round 1 is
    # every case's MODIFY, round 2 every MODIFY2, ... up to MODIFY5; inside a
    # round the manifest order holds. Between rounds that have something to
    # send: timing.modifyRoundGapSeconds. A case's messages therefore go out
    # one round apart, each round being the whole matrix's worth of puts
    # plus the gap.
    $roundGap = 120
    $tp = $cfg.PSObject.Properties['timing']
    if ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['modifyRoundGapSeconds']) { $roundGap = [int]$tp.Value.modifyRoundGapSeconds }
    # A single test case: 60 s after each MODIFY stage (owner, 2026-09-29).
    $oneCase = Get-SingleTestSettleSeconds
    if ($oneCase -ge 0) { $roundGap = $oneCase }
    $rounds = @()
    foreach ($kind in (Get-HarnessModifyMsgTypes)) {
        $inRound = @($mods | Where-Object { [string]$_.MsgType -eq $kind })
        if ($inRound.Count -gt 0) { $rounds += ,@{ Kind = $kind; Rows = $inRound } }
    }
    Write-Host ''
    $roundNote = ($rounds | ForEach-Object { '{0} x {1}' -f $_.Rows.Count, $_.Kind }) -join ', '
    Write-Host "--- MODIFY phase: $($mods.Count) message(s) in $($rounds.Count) round(s) ($roundNote), ${roundGap}s between rounds ---" -ForegroundColor White
    $roundsSent = 0
    foreach ($round in $rounds) {
        if (Test-Cancelled) { break }
        if ($roundsSent -gt 0 -and $roundGap -gt 0) {
            Write-Host "--- waiting ${roundGap}s for TMS to work through the previous round before sending $($round.Kind) ---" -ForegroundColor White
            Start-Sleep -Seconds $roundGap
        }
        Write-Host "--- round: $($round.Kind) - $($round.Rows.Count) message(s) ---" -ForegroundColor White
        $roundsSent++
        foreach ($row in $round.Rows) {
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
}

if (-not $cancelled -and $statusSettings -and $closedNow.Count -gt 0 -and $statusSettings.AfterModifyObserveSeconds -gt 0) {
    # The wait after the LAST MODIFY has its own value (owner, 2026-09-15:
    # "after the last modify is sent you might have to wait for some more
    # time"): timing.afterLastModifySettleSeconds, longer than the ADD
    # settle because TMS can take up to ten minutes over a MODIFY. Falls
    # back to the batch settle when the key is absent.
    $settle = Get-SettleSeconds -SentCount $closedNow.Count
    $tp = $cfg.PSObject.Properties['timing']
    if ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['afterLastModifySettleSeconds']) { $settle = [int]$tp.Value.afterLastModifySettleSeconds }
    $settleKey = 'timing.afterLastModifySettleSeconds'
    # A single test case: 60 s after the MODIFY stage (owner, 2026-09-29).
    $oneCase = Get-SingleTestSettleSeconds
    if ($oneCase -ge 0) { $settle = $oneCase; $settleKey = 'timing.singleTestSettleSeconds - this run is a single test case' }
    if ($settle -gt 0) {
        Write-Host ''
        Write-Host "--- $($closedNow.Count) case(s) closed. Waiting ${settle}s ($settleKey) for TMS to process the last MODIFYs before reading the status ---" -ForegroundColor White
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
        # What TMS made of the load after the MODIFYs - the same four facts
        # as after the push, so the two can be read side by side: the
        # service it was re-rated to, and whether a second leg exists.
        $facts = Read-LoadFacts -ShipmentNumber $ship -SystemLoadId (Get-KnownLoadId $row) `
                     -FactsReader $factsReader -LegsReader $legsReader
        Add-CsvRow -Path $afterModifyPath -Columns $HarnessAfterModifyColumns -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            TestCaseId = $tcId; Status = $required; QueueLabel = (Get-RowValue $row 'QueueLabel')
            LegacyShipNum = $ship; LastMsgType = [string]$row.MsgType; RequiredStatus = $required
            StatusAfterModify = $after.Name; Changed = [string]$changed; Ok = [string](-not $after.Error)
            ObservedMs = [string]$sw.ElapsedMilliseconds; Polls = '1'; Error = $after.Error
            CarrierCode = $facts.Carrier; ServiceCode = $facts.Service; Stops = $facts.Stops; Legs = $facts.Legs }
        $colour = 'Green'
        if ($after.Error) { $colour = 'Yellow' } elseif ($changed) { $colour = 'Yellow' }
        $factsText = Format-LoadFacts $facts
        if ($factsText) { $factsText = "  [$factsText]" }
        Write-Host ("  {0,-34} ship {1}  after {2}: {3}{4}{5}" -f $tcId, $ship, $row.MsgType, $after.Name, $(if ($changed -and -not $after.Error) { "  (was $required)" } else { '' }), $factsText) -ForegroundColor $colour
        $notes = @()
        if ($after.Error) { $notes += "after MODIFY: $($after.Error)" }
        if ($facts.Error) { $notes += "facts: $($facts.Error)" }
        $regressionRows += @{ TestCase = $tcId; TestName = (Get-RowValue $row 'Name'); ShipmentId = $ship
                              StatusChange = $required; StatusAfterModify = $after.Name
                              CarrierAfterModify = $facts.Carrier; ServiceAfterModify = $facts.Service; LegsAfterModify = $facts.Legs
                              Notes = ($notes -join ' | ') }
    }
    if ($regressionRows.Count -gt 0) {
        [void](Update-RegressionCsv -Path $regressionCsv -Rows $regressionRows)
        Write-Host ''
        Write-Host "Regression CSV updated: $regressionCsv" -ForegroundColor Cyan
    }
}

Write-Host ''
Write-Host ("Done: {0} sent, {1} skipped, {2} failed.  Run log: {3}" -f $script:sent, $script:skipped, $script:failed, $runlogPath) -ForegroundColor Cyan
if ($script:pushFailed -gt 0) {
    Write-Host ("Status pushes: {0} failed - recorded in status-results.csv; those MODIFYs will be SKIPPED (and counted as failed) in the MODIFY phase. Every other case can proceed." -f $script:pushFailed) -ForegroundColor Yellow
}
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
} finally {
    if ($readers) { Close-LoadDbReaders -Readers $readers }
}
