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

    THREE stages since 2026-10-30 for a REGRESSION run that sends setup
    messages (the two-stop DD rows) or holds a PDRY case (a manual step that
    can only be done while the load is PLANNED): -MsgTypes ADD sends the
    ADDs and the setup round and then STOPS before any status push, writing
    out/<RunId>/check-before-push.csv (ship id, load id, the status TMS
    holds, stops, legs per case) and the manual-step banner; the owner
    checks; `-MsgTypes ADD -Resume` is the PUSH stage - it finishes what is
    left of the settle wait since the last setup message, pushes every case
    (a setup case found at OPEN is re-planned first: setLoadToPlanned, then
    the tender / accept, the accept falling back to WENL only when the load
    has no carrier - config.statusApi.setupCases) and opens the gate; then
    the MODIFY phase as before. A single test, and a run with neither, keeps
    the two phases.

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

# THE RUN'S DATABASES (2026-09-30): a queue may carry its own database in
# config.database.byQueue / config.loadDatabase.byQueue (owner: "whenever i
# use PCS.WM.I2.PAYLOAD i want to use this db" - a MySQL store). The readers
# below are built ONCE for the run, so the config is resolved here for the
# run's queue; a run that mixes queues whose databases differ is refused
# with the remedy (generate one run per queue - the UI always does).
$runQueues = @(Get-ManifestQueues -Rows $manifestAll)
$queueDbNotes = @()
$script:statusApiMismatch = ''
$cfgUnresolved = $cfg   # before the run's queue is merged in - for "which OTHER queue could" questions (Get-QueuesWithStatusApiOperation)
if ($runQueues.Count -gt 0) {
    $resolved = @{}
    foreach ($q in $runQueues) {
        $r = Resolve-HarnessConfigForQueue -Config $cfg -Queue $q
        if ($r.PSObject.Properties['_resolvedForQueue']) { $resolved[$q] = $r }
    }
    if ($resolved.Count -gt 0) {
        if ($runQueues.Count -gt 1) {
            throw "this run sends to $($runQueues.Count) queues ($($runQueues -join ', ')) and at least one of them has its own database (config.*.byQueue: $($resolved.Keys -join ', ')). One run can use one database set - generate a run per queue (Generate-Payloads -Queue <label>)."
        }
        $queueDbNotes = @(Get-QueueDbNotes -Config $cfg -Queue $runQueues[0])
        # A queue whose LOADS live in another TMS but whose status pushes
        # still go to the shipped statusApi.baseUrl cannot be pushed: that
        # service answers 2xx for a load id it does not have and nothing
        # moves (run-20260930-170417: three WM pushes, HTTP 200, PLANNED
        # after 60 polls each). Said once here and on every failed push.
        if ((Test-QueueSectionOverride -Config $cfg -Queue $runQueues[0] -Section 'loadDatabase') -and -not (Test-QueueSectionOverride -Config $cfg -Queue $runQueues[0] -Section 'statusApi')) {
            $script:statusApiMismatch = "queue $($runQueues[0]) has its own TMS (config.loadDatabase.byQueue) but NO status API of its own (config.statusApi.byQueue): every status push goes to $($cfg.statusApi.baseUrl), which does not hold these loads and answers 2xx without moving them - only PLANNED (no call) can pass until that TMS's TransportationManager2 endpoint is added"
        }
        $cfg = $resolved[$runQueues[0]]
    }
}

Write-Host ''
Write-Host "Send-Payloads  $thisRunId  ($($manifest.Count) messages)$(if ($DryRun) { '  [DRY RUN]' })" -ForegroundColor White
foreach ($n in $queueDbNotes) { Write-Host "  $n" -ForegroundColor Cyan }
if ($script:statusApiMismatch) {
    Write-Host ''
    Write-Host "  !! STATUS PUSHES WILL NOT WORK ON THIS QUEUE: $script:statusApiMismatch" -ForegroundColor Yellow -BackgroundColor DarkRed
    Write-Host ''
}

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

# The rows -Only left in, BEFORE -MsgTypes narrows them to one phase - the
# all-setup cases below are found here so a MODIFY-only phase still knows
# about them.
$manifestSelected = $manifest

function Get-AllSetupClosers {
    <#
        The closing row of every ALL-SETUP test case in $Rows: a case with at
        least one SETUP message and no MODIFY-phase message - the DD
        load-sequence row since 2026-09-24 (setup_actions=MODIFY;MODIFY2:
        every MODIFY goes out before the push). Its last setup row (highest
        Seq) stands in for "the last MODIFY" when the status after MODIFY is
        read. Empty for an ordinary run. Manifest order.
    #>
    param([object[]]$Rows)
    $byCase = @{}
    $hasModify = @{}
    foreach ($m in @($Rows)) {
        $ck = ('{0}|{1}|{2}' -f $m.ScenarioId, (Get-RowValue $m 'Status'), $m.Queue)
        $ph = Get-ManifestPhase $m
        if ($ph -eq 'MODIFY') { $hasModify[$ck] = $true; continue }
        if ($ph -ne 'SETUP') { continue }
        if (-not $byCase.ContainsKey($ck) -or [int]$m.Seq -gt [int]$byCase[$ck].Seq) { $byCase[$ck] = $m }
    }
    $out = @()
    foreach ($m in @($Rows)) {
        $ck = ('{0}|{1}|{2}' -f $m.ScenarioId, (Get-RowValue $m 'Status'), $m.Queue)
        if ($hasModify.ContainsKey($ck) -or -not $byCase.ContainsKey($ck)) { continue }
        if ([object]::ReferenceEquals($byCase[$ck], $m)) { $out += $m }
    }
    return @($out)
}
$allSetupClosers = @(Get-AllSetupClosers -Rows $manifestSelected)
# Does this process run the MODIFY phase, and with it the status-after-MODIFY
# read? Yes with no -MsgTypes or with any MODIFY kind in it; no for the
# ADD-only phase - its read belongs to the phase after the UI's gate.
$runsModifyPhase = $true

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
    $runsModifyPhase = (@($wantTypes.Keys | Where-Object { $_ -ne 'ADD' })).Count -gt 0
    $manifest = @($manifest | Where-Object {
        $ph = Get-ManifestPhase $_
        if ($ph -eq 'SETUP') { $wantAdd } else { $wantTypes.ContainsKey([string]$_.MsgType) }
    })
    Write-Host "  types : $(@($wantTypes.Keys | Sort-Object) -join ', ') - $($manifest.Count) message(s)" -ForegroundColor Cyan
    # Nothing to send is not an error since 2026-09-24: a run of only the
    # load-sequence rows (every MODIFY is setup) has an empty MODIFY phase.
    if ($manifest.Count -eq 0) {
        if ($runsModifyPhase -and $allSetupClosers.Count -gt 0) {
            # A MODIFY phase over all-setup cases only (a run of the DD
            # load-sequence row): nothing to send, but their status after
            # MODIFY is still read below (2026-09-30).
            Write-Host "  nothing to send for -MsgTypes $(@($wantTypes.Keys | Sort-Object) -join ',') in this run - every MODIFY of these $($allSetupClosers.Count) case(s) went out as setup with the ADDs; their status after MODIFY is read now" -ForegroundColor Yellow
        } else {
            Write-Host "  nothing to send for -MsgTypes $(@($wantTypes.Keys | Sort-Object) -join ',') in this run (every MODIFY of these cases went out as setup with the ADDs, or the phase was already sent) - nothing done" -ForegroundColor Yellow
            return
        }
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
# The all-setup closers count too: a MODIFY phase with nothing to send still
# reads their status after MODIFY (2026-09-30).
$wantsStatus = @(@($manifest) + @($allSetupClosers) | Where-Object { (Get-RowValue $_ 'Status') -ne '' }).Count -gt 0

# A PERFORMANCE run (owner, 2026-10-14; manifest column RunKind, stamped by
# Generate-Payloads -RunKind): N cases of one kind at their landing status,
# so the status phase verifies each shipment and its load id in the
# database and calls nothing, and ONE wait - timing.performanceSettleSeconds
# (120) - stands after the ADDs and after the MODIFYs in place of every
# other wait rule (single test, regression floor, per-queue, per-family).
$performanceRun = Test-PerformanceManifest -Manifest $manifestAll
if ($performanceRun) {
    Write-Host "  kind   : PERFORMANCE run - $(Get-PerformanceSettleSeconds -Config $cfg -Manifest $manifestAll)s after the ADDs and after the MODIFYs (timing.performanceSettleSeconds); every case at its landing status, verified in the database, no status call" -ForegroundColor Cyan
}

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
$factsReader = $null; $legsReader = $null; $legDetailsReader = $null
$readers = $null

# MESSAGE FAMILIES (2026-10-06): a manifest row's Family column (blank =
# SSM) says how the TMS keys its shipment (S<id>_1_1 / W<id>_1 / R14<id>)
# where its ADD lands (PLANNED for SSM, OPEN for WRS / WMS - the rung the
# push walks up from, Set-ShipmentStatus -FromStatus, 2026-10-08) and
# whether the case is PUSHED at all (statusPush false = only VERIFIED where
# the ADD landed, Set-ShipmentStatus -VerifyOnly). Each non-SSM family gets
# its own reader set over the same database with its own key format, built
# up front with the SSM set.
$script:familyInfo = @{}
function Get-RowFamilyInfo { param($Row)
    $n = Get-RowFamily $Row
    if (-not $script:familyInfo.ContainsKey($n)) { $script:familyInfo[$n] = Get-HarnessFamily -Config $cfg -Name $n -HarnessRoot $PSScriptRoot }
    return $script:familyInfo[$n]
}
$readersByFamily = @{}
function Get-FamilyReaders { param($Row)
    # The reader set for a row's family: the run's SSM set, or the family's
    # own (same database, that family's shipmentKeyFormat); $null reader-less.
    $n = Get-RowFamily $Row
    if ($n -eq 'SSM') { return $readers }
    if ($readersByFamily.ContainsKey($n)) { return $readersByFamily[$n] }
    return $null
}
function Test-RowPushed { param($Row)
    # Is this case driven by a status call at all? SSM: yes (PLANNED aside);
    # a statusPush=false family: never - verified where its ADD landed.
    return [bool](Get-RowFamilyInfo $Row).StatusPush
}
function Get-RowLandsAt { param($Row)
    # Where this case's ADD leaves the load (the family's addLandsAt: SSM
    # PLANNED, WRS / WMS OPEN) - the status that needs no call, and the rung
    # the push walks up from (Set-ShipmentStatus -FromStatus, 2026-10-08).
    return [string](Get-RowFamilyInfo $Row).AddLandsAt
}
function Get-RowCarrierCode { param($Row)
    # A carrier the family STATES for its pushes (config.families.<name>.
    # statusApi.carrierCode - WMS NFIL, owner 2026-10-08); '' for SSM / WRS,
    # whose carrier is read from the load. Handed to Set-ShipmentStatus
    # -CarrierCode on both push paths; only the accept carries it.
    return [string](Get-RowFamilyInfo $Row).CarrierCode
}
function Test-RowNeedsCall { param($Row)
    # A pushed family's case at any status but its landing one.
    if (-not (Test-RowPushed $Row)) { return $false }
    $s = ([string](Get-RowValue $Row 'Status')).Trim().ToUpper()
    return ($s -ne '' -and $s -ne (Get-RowLandsAt $Row))
}
# SETUP CASES (owner, 2026-10-30: "DD setups are gonna lead to it being in
# open so change to planned first and then tender or tender accept and keep
# carrier code as wenl"). A case with a SETUP message (the second stop of a
# two-stop DD row, sent before the push) is dropped to OPEN by the Azure TMS
# when the stop attaches - run-20261030-164849: all 33 such cases, every
# load at OPEN with 3 stops / 2 legs, same payloads and timing as the
# 2026-10-23 run that held PLANNED. So such a case FOUND at OPEN before its
# push is walked up from OPEN (setLoadToPlanned, then the tender / accept -
# the WRS / WMS ladder) instead of being refused as off the ladder, and the
# accept falls back to config.statusApi.setupCases.fallbackCarrierCode
# (WENL) only when the re-planned load has no carrier of its own. Nothing
# changes for a case without a setup message: a single-stop load at OPEN is
# still refused by name - that is a real TMS fault worth seeing. Known from
# the WHOLE manifest, so the push stage after the pre-push stop (a fresh
# process, -Resume) sees the same cases.
$setupCaseKeys = @{}
foreach ($m in $manifestAll) {
    if ((Get-ManifestPhase $m) -eq 'SETUP') { $setupCaseKeys[('{0}|{1}|{2}' -f $m.ScenarioId, (Get-RowValue $m 'Status'), $m.Queue)] = $true }
}
function Test-RowSetupCase { param($Row)
    return $setupCaseKeys.ContainsKey(('{0}|{1}|{2}' -f $Row.ScenarioId, (Get-RowValue $Row 'Status'), $Row.Queue))
}
$setupCaseRules = Get-StatusApiSetupCaseRules -Config $cfg
function Get-RowPushPlan { param($Row, [string]$AfterAddName)
    # Where this case's walk starts and what carrier the accept may fall
    # back to, given the status the load was just read at. The family's
    # landing status and no fallback for every ordinary case; for an SSM
    # setup case: the fallback carrier, and OPEN as the start when the load
    # is THERE and the queue's status API can plan it (the JSON template, or
    # the SOAP operation config.statusApi.operations.setLoadToPlanned names
    # since 2026-11-02 - on a SOAP queue without it the load stays refused
    # by name).
    $plan = @{ From = (Get-RowLandsAt $Row); Fallback = ''; Replanned = $false }
    if (-not (Test-RowSetupCase $Row) -or (Get-RowFamily $Row) -ne 'SSM' -or -not (Test-RowPushed $Row)) { return $plan }
    $plan.Fallback = [string]$setupCaseRules.FallbackCarrierCode
    if ($setupCaseRules.ReplanFromOpen -and ([string]$AfterAddName).Trim().ToUpper() -eq 'OPEN' -and $statusSettings -and
        (Test-StatusApiOperationAvailable -Settings $statusSettings -Operation 'setLoadToPlanned')) {
        $plan.From = 'OPEN'; $plan.Replanned = $true
    }
    return $plan
}
$script:replanNote = 'found at OPEN after its setup message - re-planned from there (setLoadToPlanned first; owner, 2026-10-30)'
function Add-ReplanNote { param($Result)
    # Said on the result so the regression Notes carry it next to the push outcome.
    if ($null -eq $Result -or -not $Result.PSObject.Properties['Note']) { return }
    if ($Result.Note) { $Result.Note = "$script:replanNote; $($Result.Note)" } else { $Result.Note = $script:replanNote }
}
$manifestFamilies = @($manifestAll | ForEach-Object { Get-RowFamily $_ } | Sort-Object -Unique)
if ($wantsStatus -and -not $SkipStatusPush -and -not $DryRun) {
    $statusSettings = Get-StatusApiSettings -Config $cfg
    Write-Host "  status : pushing to required_status via $($statusSettings.Environment) [$($statusSettings.Protocol)] ($($statusSettings.BaseUrl))" -ForegroundColor Cyan
    $otherFams = @($manifestFamilies | Where-Object { $_ -ne 'SSM' } | ForEach-Object { Get-HarnessFamily -Config $cfg -Name $_ -HarnessRoot $PSScriptRoot })
    foreach ($nf in $otherFams) {
        if ($nf.StatusPush) { Write-Host "  family : $($nf.Name) - the ADD lands at $($nf.AddLandsAt); pushed from there ($(@(Get-StatusTransitionPlan -TargetStatus 'TENDER_ACCEPTED' -FromStatus $nf.AddLandsAt) -join ', ') for TENDER_ACCEPTED), then the MODIFY" -ForegroundColor Cyan }
        else { Write-Host "  family : $($nf.Name) - the ADD lands at $($nf.AddLandsAt), nothing is pushed; verified there, then the MODIFY" -ForegroundColor Cyan }
    }
    # The status API secret, resolved BEFORE the first message for the same
    # reason the database password is: a prompt must never land in the
    # middle of a run (and in the UI's runspace there is no console to
    # prompt on - run-20261005 died at the first OPEN push, 180 s and 12
    # ADDs in, because no APIM key was stored). Not resolvable here = the
    # run stops now, with nothing sent and the exact command to fix it.
    # A case of a never-pushed family, or one at the status its ADD lands on
    # (PLANNED for SSM, OPEN for WRS / WMS), needs no call and no secret.
    $needsCall = @($manifest | Where-Object { Test-RowNeedsCall $_ }).Count
    if ($needsCall -gt 0 -and -not $StatusToken -and -not (Test-StatusApiTokenAvailable -Settings $statusSettings)) {
        $tgt = Get-StatusApiCredentialTarget -Settings $statusSettings
        $what = 'Basic auth token'; if ($statusSettings.Protocol -eq 'json') { $what = 'subscription key' }
        throw ("the status API $what '$tgt' is not set, and $needsCall case(s) in this run need a status call. Nothing was sent. " +
               "Store it once with:  cmdkey /generic:$tgt /user:api /pass   (or set `$env:${tgt}_TOKEN for this session) and run again.")
    }
    # The OPERATIONS the pushes need must exist on THIS queue's status API,
    # checked before the first ADD for the same reason as the secret: a
    # case whose walk needs a call the API cannot make can never pass, and
    # finding that out after the ADDs costs the ids and the settle wait
    # (2026-10-13, run-20261013-144723: four WRS cases on the SOAP-side
    # queue, 3 of 4 failed by name at "setLoadToPlanned has no SOAP
    # envelope" - the Azure JSON API was on the OTHER queue; the owner had
    # picked WM in the Queue box). The remedy names the queue(s) whose
    # status API has the operation. Only the ADD rows are looked at: the
    # pushes happen in the ADD phase, and a MODIFY phase must still send
    # the MODIFYs of the cases that did pass. Generate-Payloads asks the
    # same question (Get-StatusApiOperationGap) before it allocates an id;
    # this is the second line, for a manifest made elsewhere or a queue
    # manager that flipped the routes after the run was generated.
    $gapCases = @($manifest | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object {
        [pscustomobject]@{ TestCaseId = [string](Get-RowValue $_ 'TestCaseId'); Status = [string](Get-RowValue $_ 'Status'); Queue = [string]$_.Queue; Family = (Get-RowFamily $_) } })
    $gap = Get-StatusApiOperationGap -Config $cfgUnresolved -Cases $gapCases -HarnessRoot $PSScriptRoot -Consequence 'Nothing was sent.'
    if ($gap) { throw "this run's $gap" }
    # The TMS load database readers - load id, status poll, carrier. Built
    # ONCE here, before the first message, so a password prompt cannot land
    # in the middle of a run. A configured-but-incomplete section is reported
    # and the run continues reader-less: every push then reports UNVERIFIED
    # and its MODIFY is skipped, which is the honest outcome.
    try { $readers = New-LoadDbReaders -Config $cfg -HarnessRoot $PSScriptRoot -Password $LoadDbPassword }
    catch { Write-Host "  loaddb : NOT USABLE - $($_.Exception.Message)" -ForegroundColor Yellow }
    if ($readers) {
        $loadIdReader = $readers.LoadIdReader; $statusReader = $readers.StatusReader; $carrierReader = $readers.CarrierReader
        $factsReader = $readers.FactsReader; $legsReader = $readers.LegsReader; $legDetailsReader = $readers.LegDetailsReader
        Write-Host "  loaddb : $($readers.Description)" -ForegroundColor Cyan
        # One reader set per non-SSM family in the run: the same database,
        # the family's own key; the password the SSM set resolved, so no
        # second prompt. Built here, before the first message.
        foreach ($fn in @($manifestFamilies | Where-Object { $_ -ne 'SSM' })) {
            try {
                $fcfg = Resolve-HarnessConfigForFamily -Config $cfg -Family $fn
                $readersByFamily[$fn] = New-LoadDbReaders -Config $fcfg -HarnessRoot $PSScriptRoot -Password (Get-LoadDbReaderSecret -Id $readers.Id)
                Write-Host "  loaddb : family $fn - $($readersByFamily[$fn].Description)" -ForegroundColor Cyan
            } catch { Write-Host "  loaddb : family $fn NOT USABLE - $($_.Exception.Message)" -ForegroundColor Yellow }
        }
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
# Set when this process stopped BEFORE the status push for the owner's check
# (Invoke-PrePushStop, 2026-10-30): nothing after the setup round runs, and
# the summary names the push stage as the next command.
$script:stoppedBeforePush = $false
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

function Get-AddSettleFloor {
    # The LEAST the wait after the ADDs may be, by queue (owner, 2026-09-30:
    # "when in PCS.WM.I2.PAYLOAD after ADD we need to have 160 secs wait even
    # in single test, this is the minimum"): timing.addSettleMinimumByQueue
    # maps a queue NAME (exact, case-insensitive; keys starting with _ are
    # notes) to seconds. Returns the largest minimum among $Queues and the
    # queue that set it; Seconds 0 when none applies. It only ever RAISES
    # the wait - single test (60) and matrix (120) alike. Since 2026-11-05
    # the Azure route's VALUE is timing.addSettleByQueue (95, applied at the
    # ADD settle before this minimum, replacing the regression floor too);
    # this minimum is 95 as well and still governs the wait before the
    # setup round.
    param([string[]]$Queues = @())
    return (Get-QueueSettleFloor -Key 'addSettleMinimumByQueue' -Queues $Queues)
}

function Get-ModifySettleFloor {
    # The LEAST a MODIFY-stage wait may be, by queue (owner, 2026-09-30: "after
    # modify keep at least 240 secs only for this queue" - the WM queue):
    # timing.modifySettleMinimumByQueue, applied to the gap between MODIFY
    # rounds and to the settle after the last round, single test and
    # regression alike, only ever raising.
    param([string[]]$Queues = @())
    return (Get-QueueSettleFloor -Key 'modifySettleMinimumByQueue' -Queues $Queues)
}

function Get-QueueSettleFloor {
    # timing.<Key> maps a queue NAME (exact, case-insensitive; keys starting
    # with _ are notes) to seconds. Returns the largest minimum among $Queues
    # and the queue that set it; Seconds 0 when none applies.
    # The entry may be keyed by the queue's PROFILE (routing.queueProfiles,
    # 2026-10-13: the WM / ASB names get interchanged on the queue manager,
    # so the Azure waits are keyed AZURE_TMS and follow whichever queue
    # carries that profile) or by the queue name - Find-QueueRuleEntry.
    param([Parameter(Mandatory = $true)][string]$Key, [string[]]$Queues = @())
    $best = @{ Seconds = 0; Queue = '' }
    $tp = $cfg.PSObject.Properties['timing']
    if (-not ($tp -and $tp.Value -and $tp.Value.PSObject.Properties[$Key])) { return $best }
    $map = $tp.Value.$Key
    if ($null -eq $map) { return $best }
    foreach ($q in @($Queues | Where-Object { $_ } | Sort-Object -Unique)) {
        $p = Find-QueueRuleEntry -Config $cfg -Map $map -Queue ([string]$q)
        if (-not $p) { continue }
        $secs = 0
        try { $secs = [int]$p.Value } catch { $secs = 0 }
        if ($secs -gt $best.Seconds) { $best = @{ Seconds = $secs; Queue = [string]$q } }
    }
    return $best
}

function Get-FamilySettleSeconds {
    # timing.<Key> maps a message FAMILY name (config.families; SSM for the
    # default; keys starting with _ are notes) to seconds. Returns the
    # largest value among $Families and the family that set it; Seconds 0
    # when none applies. Owner, 2026-10-08: "after modify sent in non
    # modify ssm wait for 250 secs then generate report" -
    # timing.afterLastModifySettleByFamily.
    param([Parameter(Mandatory = $true)][string]$Key, [string[]]$Families = @())
    $best = @{ Seconds = 0; Family = '' }
    $tp = $cfg.PSObject.Properties['timing']
    if (-not ($tp -and $tp.Value -and $tp.Value.PSObject.Properties[$Key])) { return $best }
    $map = $tp.Value.$Key
    if ($null -eq $map) { return $best }
    foreach ($f in @($Families | Where-Object { $_ } | Sort-Object -Unique)) {
        foreach ($p in $map.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ([string]$p.Name -ine [string]$f) { continue }
            $secs = 0
            try { $secs = [int]$p.Value } catch { $secs = 0 }
            if ($secs -gt $best.Seconds) { $best = @{ Seconds = $secs; Family = [string]$p.Name } }
        }
    }
    return $best
}

function Test-SingleTestRun {
    # ONE test case in the whole manifest (one scenario at one status - the
    # UI's Single test mode). Everything else is a regression run.
    $keys = @{}
    foreach ($row in $manifestAll) { $keys[('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)] = $true }
    return ($keys.Count -eq 1)
}

function Get-RegressionFloorSeconds {
    # REGRESSION RUNS keep no stage wait under timing.regressionMinimumSeconds
    # (owner, 2026-09-30: "even in the normal scenario in regression testing
    # keep all timings which are less than 150 secs as 150 secs"). Applied
    # to the STAGE waits - the settle after the ADDs, the setup gap, the
    # setup settle, the MODIFY round gap and the after-last-MODIFY settle -
    # and never to the 5 s pause between one push and the next. A single
    # test is not a regression run and keeps its own waits: 0 there, and 0
    # when the key is absent.
    # Since 2026-10-15 the MODIFY-phase waits have their OWN floor (owner:
    # "in wm after each modify phase u can reduce time to 100 secs and in
    # asb queue"): -Key 'modifyRegressionMinimumSeconds' (100) at the round
    # gap and the after-last settle, so 100 holds in a matrix run on either
    # queue while regressionMinimumSeconds (150) keeps the ADD-side waits.
    # A -Key the config does not carry falls back to regressionMinimumSeconds.
    param([string]$Key = 'regressionMinimumSeconds')
    $tp = $cfg.PSObject.Properties['timing']
    if (-not ($tp -and $tp.Value)) { return 0 }
    if (-not $tp.Value.PSObject.Properties[$Key]) { $Key = 'regressionMinimumSeconds' }
    if (-not $tp.Value.PSObject.Properties[$Key]) { return 0 }
    if (Test-SingleTestRun) { return 0 }
    $v = 0
    try { $v = [int]$tp.Value.$Key } catch { $v = 0 }
    if ($v -lt 0) { $v = 0 }
    return $v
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
    # read itself failed (the reason goes into Notes, verbatim). -Row picks
    # the family's reader set (its key format); absent = the SSM set.
    param([string]$Ship, $Row)
    $sr = $statusReader
    if ($Row) { $fr = Get-FamilyReaders $Row; if ($fr) { $sr = $fr.StatusReader } else { $sr = $null } }
    return (Read-ShipmentStatusName -ShipmentNumber $Ship -Settings $statusSettings -StatusReader $sr)
}

# The "Changes" cells (owner, 2026-09-30: "add rows in the result doc of
# what changed ... do the ones that change only"): which changeFacts groups a
# case touches is read off its OWN payload files - a group is in when any of
# its record fields differs between two consecutive messages of the case
# (ADD -> MODIFY -> MODIFY2 ...). Computed once per case, from the whole
# manifest (not the -MsgTypes slice), so the after-ADD and after-MODIFY cells
# name the same groups and read side by side. The field map is loaded on
# first use; a case whose files cannot be read gets no groups, never an error.
$script:caseChangeGroups = @{}
$script:changeFieldMap = $null
function Get-CaseChangeLabels {
    param($Row)
    $key = ('{0}|{1}|{2}' -f $Row.ScenarioId, (Get-RowValue $Row 'Status'), $Row.Queue)
    if ($script:caseChangeGroups.ContainsKey($key)) { return @($script:caseChangeGroups[$key]) }
    $labels = @()
    # An EDI or TU message (manifest PayloadKind, 2026-10-14 / 2026-10-21)
    # reports a status event, it changes no load field: its record is not
    # a registry change over the baseline, so the Changes cells stay blank
    # rather than listing every group a PICKED record happens to differ in.
    if ((Get-RowValue $Row 'PayloadKind').Trim() -ne '') { $script:caseChangeGroups[$key] = @(); return @() }
    try {
        $groups = @()
        if ($readers -and $readers.Settings -and $readers.Settings.PSObject.Properties['ChangeFacts']) { $groups = @($readers.Settings.ChangeFacts) }
        if ($groups.Count -gt 0) {
            # The row's family's map, baseline and record extraction
            # (2026-10-06): a group whose fields the family's map does not
            # name simply never matches - the WRS record shares the origin /
            # destination / date / alc names, the WMS message none.
            $fam = Get-RowFamilyInfo $Row
            $changeMap = $null; $baseline = ''
            if ($fam.IsDefault) {
                if (-not $script:changeFieldMap) { $script:changeFieldMap = Import-HarnessFieldMap -Path (Join-Path $PSScriptRoot 'fieldmap.csv') }
                $changeMap = $script:changeFieldMap
                $basePath = Join-Path $PSScriptRoot 'templates\record-baseline.txt'
                if (Test-Path $basePath) { $baseline = [System.IO.File]::ReadAllText($basePath) }
            } else {
                $fa = Get-HarnessFamilyAssets -Family $fam -Config $cfg
                $changeMap = $fa.FieldMap
                $baseline = [string]$fa.Baselines.Modify
            }
            $recs = @()
            foreach ($m in @($manifestAll | Where-Object { ('{0}|{1}|{2}' -f $_.ScenarioId, (Get-RowValue $_ 'Status'), $_.Queue) -eq $key } | Sort-Object { [int]$_.Seq })) {
                $p = Join-Path $dir ([string]$m.File)
                if (Test-Path $p) { $recs += [string](Get-FamilyPayloadRecord -Family $fam -PayloadText ([System.IO.File]::ReadAllText($p))) }
            }
            # A one-message case (the MODIFY-only row) is compared with the
            # baseline record, so it too says what it sets.
            if ($recs.Count -ne 1) { $baseline = '' }
            $labels = @(Get-CaseChangeGroups -Records $recs -FieldMap $changeMap -ChangeFacts $groups -Baseline $baseline)
        }
    } catch { $labels = @() }
    $script:caseChangeGroups[$key] = $labels
    return @($labels)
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
    # once, recorded, never judged; blank without the facts queries. Through
    # the row's family's readers (its key format).
    $fr = Get-FamilyReaders $Row
    $frFacts = $null; $frLegs = $null; $frLegDetails = $null
    if ($fr) { $frFacts = $fr.FactsReader; $frLegs = $fr.LegsReader; $frLegDetails = $fr.LegDetailsReader }
    $facts = Read-LoadFacts -ShipmentNumber $ship -SystemLoadId ([string]$sres.SystemLoadId) `
                 -FactsReader $frFacts -LegsReader $frLegs -LegDetailsReader $frLegDetails
    # And what this case CHANGES, as TMS holds it now - only its own groups.
    $changeFacts = @(); if ($readers -and $readers.Settings.PSObject.Properties['ChangeFacts']) { $changeFacts = @($readers.Settings.ChangeFacts) }
    $changes = Format-ChangeFacts -Facts $facts -Groups (Get-CaseChangeLabels $Row) -ChangeFacts $changeFacts
    Add-CsvRow -Path $statusResultsPath -Columns $HarnessStatusResultColumns -Row @{
        TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$Row.ScenarioId
        TestCaseId = $tcId; Status = $required
        QueueLabel = (Get-RowValue $Row 'QueueLabel'); LegacyShipNum = $ship
        SystemLoadId = [string]$sres.SystemLoadId; RequiredStatus = $required
        StatusReached = [string]$sres.StatusReached; Ok = [string]$sres.Ok
        ElapsedMs = [string]$sres.ElapsedMs
        Error = [string]$sres.Error    # verbatim fault body, never shortened
        CarrierCode = $facts.Carrier; ServiceCode = $facts.Service; Stops = $facts.Stops; Legs = $facts.Legs
        Changes = $changes }

    $reached = [string]$sres.StatusReached
    if (-not $reached) { $reached = 'FAILED' }
    # Remembered for the after-MODIFY facts read in this same process.
    if ("$($sres.SystemLoadId)".Trim() -ne '' -and -not $loadIdMap.ContainsKey($ship)) { $loadIdMap[$ship] = "$($sres.SystemLoadId)".Trim() }
    $notes = @()
    if ($AfterAdd.Error) { $notes += "after ADD: $($AfterAdd.Error)" }
    if ($facts.Error) { $notes += "facts: $($facts.Error)" }
    $factsText = Format-LoadFacts $facts
    if ($factsText) { Write-Host ("  {0,-34} TMS: {1}" -f '', $factsText) -ForegroundColor DarkGray }
    if ($changes) { Write-Host ("  {0,-34} TMS changes: {1}" -f '', $changes) -ForegroundColor DarkGray }
    # A push can succeed with something worth knowing (the carrier
    # auto-accepted, a step was skipped on a re-push): it goes into the
    # regression Notes and on screen, never into Error.
    $pushNote = ''
    if ($sres.PSObject.Properties['Note'] -and $sres.Note) { $pushNote = [string]$sres.Note; $notes += "push: $pushNote" }
    $verb = 'pushed to'
    if (-not (Test-RowPushed $Row)) { $verb = 'verified at' }
    if ($sres.Ok) {
        $noteSuffix = ''
        if ($pushNote) { $noteSuffix = " - $pushNote" }
        Write-Host ("  {0,-34} {5} {1}: reached {2} (load {3}){4}" -f $tcId, $required, $reached, $sres.SystemLoadId, $noteSuffix, $verb) -ForegroundColor Green
    } else {
        # Not fatal to the run: this case is failed and its MODIFY
        # will be skipped, while the other cases carry on.
        $why = [string]$sres.Error
        if ($script:statusApiMismatch -and $why -notlike 'not pushed:*') { $why += " | pushed to a TMS that does not hold this load - see the STATUS PUSHES WILL NOT WORK line under the header (config.statusApi.byQueue)" }
        $statusBlocked[$sideKey] = $why
        $notes += "push: $why"
        Write-Host ("  {0,-34} {3} {1}: FAILED - {2}" -f $tcId, $required, $sres.Error, $verb) -ForegroundColor Red
        $script:pushFailed++
    }
    return @{
        TestCase = $tcId; TestName = (Get-RowValue $Row 'Name'); ShipmentId = $ship
        LoadId = [string]$sres.SystemLoadId; StatusAfterAdd = $AfterAdd.Name
        StatusChange = $required; StatusAfterChange = $reached
        CarrierAfterAdd = $facts.Carrier; ServiceAfterAdd = $facts.Service; LegsAfterAdd = $facts.Legs
        ChangesAfterAdd = $changes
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
    $fr = Get-FamilyReaders $Row
    if (-not $fr -or -not $fr.LoadIdReader) { return '' }
    try {
        $ids = @(& $fr.LoadIdReader $ship | Where-Object { "$_" -ne '' })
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
param($Sync, $RepoRoot, $ConfigPath, $Token, $LoadDbPassword, $LoadIdMap, $WorkerIndex, $Queue)
$ErrorActionPreference = 'Stop'
. (Join-Path $RepoRoot 'lib/Harness.Common.ps1')
. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
$cfg = Import-HarnessConfig -Path $ConfigPath
# The run's queue decides the TMS and the status API (byQueue), exactly as
# the main thread resolved them (2026-10-05: the WM queue's JSON endpoint).
if ($Queue) { $cfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $Queue }
$settings = Get-StatusApiSettings -Config $cfg
# One reader set per message family (2026-10-06): the family's key format
# over the same database. Built on first use; closed together.
$readerSets = @{}
function Get-WorkerReaders { param([string]$Family)
    $n = $Family; if (-not $n) { $n = 'SSM' }
    if (-not $readerSets.ContainsKey($n)) {
        $fcfg = $cfg
        if ($n -ne 'SSM') { $fcfg = Resolve-HarnessConfigForFamily -Config $cfg -Family $n }
        try { $readerSets[$n] = New-LoadDbReaders -Config $fcfg -HarnessRoot $RepoRoot -Password $LoadDbPassword } catch { $readerSets[$n] = $null }
    }
    return $readerSets[$n]
}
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
            $readers = Get-WorkerReaders ([string]$item.Family)
            $loadIdReader = $null; $statusReader = $null; $carrierReader = $null
            if ($readers) { $loadIdReader = $readers.LoadIdReader; $statusReader = $readers.StatusReader; $carrierReader = $readers.CarrierReader }
            $after = Read-ShipmentStatusName -ShipmentNumber ([string]$item.Ship) -Settings $settings -StatusReader $statusReader
            $out.AfterAddName = [string]$after.Name; $out.AfterAddError = [string]$after.Error
            $known = ''
            if ($LoadIdMap -and $LoadIdMap.ContainsKey([string]$item.Ship)) { $known = [string]$LoadIdMap[[string]$item.Ship] }
            $from = [string]$item.FromStatus; if (-not $from) { $from = 'PLANNED' }
            # A setup case found at OPEN starts its walk there (2026-10-30) - the
            # same rule as the sequential path's Get-RowPushPlan, decided here
            # from this worker's own status read.
            $replanned = $false
            if ([bool]$item.ReplanFromOpen -and ([string]$after.Name).Trim().ToUpper() -eq 'OPEN') { $from = 'OPEN'; $replanned = $true }
            $out.Result = Set-ShipmentStatus -ShipmentNumber ([string]$item.Ship) -TargetStatus ([string]$item.Required) `
                            -Settings $settings -SystemLoadId $known -Token $Token -Config $cfg `
                            -LoadIdReader $loadIdReader -StatusReader $statusReader -CarrierReader $carrierReader `
                            -VerifyOnly:([bool]$item.VerifyOnly) -FromStatus $from -CarrierCode ([string]$item.CarrierCode) `
                            -FallbackCarrierCode ([string]$item.FallbackCarrierCode)
            if ($replanned -and $out.Result -and $out.Result.PSObject.Properties['Note']) {
                $n = [string]$item.ReplanNote
                if ($out.Result.Note) { $out.Result.Note = "$n; $($out.Result.Note)" } else { $out.Result.Note = $n }
            }
        } catch {
            $out.Error = "$($_.Exception.Message)"
        }
        $Sync['Results'].Enqueue($out)
    }
} finally {
    foreach ($rs in @($readerSets.Values)) { if ($rs) { Close-LoadDbReaders -Readers $rs } }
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
    # Whether this queue's status API can re-plan an OPEN load at all - decided
    # once here; each worker applies it to the status it reads (2026-10-30).
    $canReplan = [bool]($setupCaseRules.ReplanFromOpen -and $statusSettings -and (Test-StatusApiOperationAvailable -Settings $statusSettings -Operation 'setLoadToPlanned'))
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $setupCase = [bool]((Test-RowSetupCase $Rows[$i]) -and (Get-RowFamily $Rows[$i]) -eq 'SSM' -and (Test-RowPushed $Rows[$i]))
        $fallback = ''; if ($setupCase) { $fallback = [string]$setupCaseRules.FallbackCarrierCode }
        $work.Enqueue(@{ Index = $i; Ship = [string]$Rows[$i].LegacyShipNum; Required = (Get-RowValue $Rows[$i] 'Status')
                         Family = (Get-RowFamily $Rows[$i]); VerifyOnly = (-not (Test-RowPushed $Rows[$i]))
                         FromStatus = (Get-RowLandsAt $Rows[$i]); CarrierCode = (Get-RowCarrierCode $Rows[$i])
                         ReplanFromOpen = ($setupCase -and $canReplan); FallbackCarrierCode = $fallback; ReplanNote = $script:replanNote })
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
            $workerQueue = ''
            if ($runQueues.Count -gt 0) { $workerQueue = [string]$runQueues[0] }
            [void]$ps.AddScript($statusWorkerScript).AddArgument($sync).AddArgument($PSScriptRoot).AddArgument($ConfigPath).AddArgument($token).AddArgument($pw).AddArgument($loadIdMap).AddArgument($w).AddArgument($workerQueue)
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
function Get-GateCases {
    # The ADD rows as the case records Get-ManualSteps matches on, with the
    # load ids status-results.csv knows (blank before the push).
    param([object[]]$Rows)
    $loadIds = @{}
    if (Test-Path $statusResultsPath) {
        foreach ($sr in @(Import-Csv -Path $statusResultsPath)) {
            $id = (Get-RowValue $sr 'SystemLoadId').Trim()
            if ($id) { $loadIds[[string]$sr.LegacyShipNum] = $id }
        }
    }
    # The lib builds them (Service = the ADD record's service token, so a
    # reefer PDRY load gets its own step - owner, 2026-10-30); the UI calls
    # the same function, so both stops name the same steps.
    return @(Get-ManualStepCases -Rows $Rows -RunDir $dir -Config $cfg -LoadIds $loadIds)
}

function Invoke-PrePushStop {
    <#
        THE STOP BEFORE THE STATUS PUSH (owner, 2026-10-30: "in regression
        testing for modify after sending setup messages stop the process and
        ask me to check then we can go ahead and change operational status
        and then send modify ... pdry changes can only be done in planned
        status and hence we need to wait after setup messages").

        Called with the cases owed a push, right after the setup round and
        BEFORE the settle wait. Returns $true - and this process ends the ADD
        phase here, nothing pushed - when this process sent an ADD or a setup
        message and Test-PrePushCheckWanted says the run stops: a regression
        run with setup messages or a pre-push manual step (the PDRY rows).
        What the owner gets: check-before-push.csv in the run folder (one
        row per case: ship id, load id, the status TMS holds NOW, stops,
        legs, whether its setup message went out, its manual step), the same
        list on screen, the manual-step banner, and the next command - the
        push stage, `-MsgTypes ADD -Resume`, which finishes the settle wait
        from the last setup message and pushes. $false = carry on as before
        (a single test, nothing to check, or the push stage itself, which
        sent nothing in its own process).
    #>
    param([object[]]$ToPush)
    $sentHere = $addsSentNow.Count + $setupsSentNow.Count
    if ($sentHere -eq 0 -or $DryRun -or -not $statusSettings) { return $false }
    $cases = @(Get-GateCases -Rows $ToPush)
    $manual = @(Get-ManualSteps -Config $cfg -Cases $cases -Stage 'beforeStatusPush')
    $hasSetup = ($setupCaseKeys.Count -gt 0)
    if (-not (Test-PrePushCheckWanted -Config $cfg -IsSingleTest (Test-SingleTestRun) -HasSetupMessages $hasSetup -HasManualSteps ($manual.Count -gt 0))) { return $false }

    $what = @(); if ($hasSetup) { $what += 'setup messages went out' }; if ($manual.Count -gt 0) { $what += "$($manual.Count) manual step(s) before the push" }
    Write-Host ''
    Write-Host "--- STOP BEFORE THE STATUS PUSH: $($what -join '; ') - reading what TMS holds for $($cases.Count) case(s) ---" -ForegroundColor White
    $ppPath = Get-PrePushCheckPath -RunDir $dir
    if (Test-Path $ppPath) { Remove-Item -Path $ppPath -Force }
    $stepByCase = @{}
    foreach ($st in $manual) { foreach ($c in @($st.Cases)) { $k = [string]$c.TestCaseId; if ($stepByCase.ContainsKey($k)) { $stepByCase[$k] += '; ' + $st.Step } else { $stepByCase[$k] = [string]$st.Step } } }
    $setupSentShips = @{}
    foreach ($s in $setupsSentNow) { $setupSentShips[[string]$s.LegacyShipNum] = $true }
    foreach ($s in $setups) { $k = ('{0}|{1}|{2}|{3}' -f $s.ScenarioId, $s.MsgType, $s.Queue, $s.LegacyShipNum); if ($alreadyOk.ContainsKey($k)) { $setupSentShips[[string]$s.LegacyShipNum] = $true } }
    $written = @()
    foreach ($c in $cases) {
        $row = $null
        foreach ($r in @($ToPush)) { if ([string]$r.LegacyShipNum -eq [string]$c.LegacyShipNum) { $row = $r; break } }
        $now = Read-StatusName -Ship ([string]$c.LegacyShipNum) -Row $row
        $fr = Get-FamilyReaders $row
        $frFacts = $null; $frLegs = $null; $frLoadId = $null
        if ($fr) { $frFacts = $fr.FactsReader; $frLegs = $fr.LegsReader; $frLoadId = $fr.LoadIdReader }
        $lid = [string]$c.SystemLoadId
        if (-not $lid -and $frLoadId) { try { $ids = @(& $frLoadId ([string]$c.LegacyShipNum) | Where-Object { "$_" -ne '' }); if ($ids.Count -eq 1) { $lid = [string]$ids[0] } } catch { } }
        $facts = $null
        try { $facts = Read-LoadFacts -ShipmentNumber ([string]$c.LegacyShipNum) -SystemLoadId $lid -FactsReader $frFacts -LegsReader $frLegs } catch { $facts = [pscustomobject]@{ Stops = ''; Legs = ''; Error = "$($_.Exception.Message)" } }
        $note = @(); if ($now.Error) { $note += "status: $($now.Error)" }; if ($facts -and $facts.PSObject.Properties['Error'] -and $facts.Error) { $note += "facts: $($facts.Error)" }
        $man = ''; if ($stepByCase.ContainsKey([string]$c.TestCaseId)) { $man = $stepByCase[[string]$c.TestCaseId] }
        $rec = @{ TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$c.ScenarioId; TestCaseId = [string]$c.TestCaseId
                  Status = [string]$c.Status; QueueLabel = [string]$c.QueueLabel; LegacyShipNum = [string]$c.LegacyShipNum; SystemLoadId = $lid
                  StatusNow = [string]$now.Name; Stops = [string]$facts.Stops; Legs = [string]$facts.Legs
                  SetupSent = [string]$setupSentShips.ContainsKey([string]$c.LegacyShipNum); ManualStep = $man; Note = ($note -join ' | ') }
        Add-CsvRow -Path $ppPath -Columns $HarnessPrePushCheckColumns -Row $rec
        $written += [pscustomobject]$rec
    }
    foreach ($line in @(Format-PrePushCheckLines -Rows $written)) { Write-Host $line -ForegroundColor Cyan }
    if ($manual.Count -gt 0) {
        # The load ids read above go on the banner.
        $byShip = @{}; foreach ($w in $written) { $byShip[[string]$w.LegacyShipNum] = [string]$w.SystemLoadId }
        foreach ($st in $manual) { foreach ($c in @($st.Cases)) { if ($byShip.ContainsKey([string]$c.LegacyShipNum)) { $c.SystemLoadId = $byShip[[string]$c.LegacyShipNum] } } }
        Write-Host ''
        foreach ($line in @(Format-ManualStepBanner -Steps $manual)) { Write-Host $line -ForegroundColor Yellow -BackgroundColor DarkRed }
    }
    Write-Host ''
    Write-Host "Check list: $ppPath" -ForegroundColor Cyan
    Write-Host 'STOPPED BEFORE THE STATUS PUSH - nothing pushed, no MODIFY sent. Check the shipments in TMS (the two stops after the setup messages; the manual step above if any), then say go ahead:' -ForegroundColor Yellow
    Write-Host "Next:  .\Send-Payloads.ps1 -RunId $thisRunId -MsgTypes ADD -Resume     # the push stage: finishes the settle wait from the last setup message, pushes every case, opens the gate" -ForegroundColor White
    $script:stoppedBeforePush = $true
    return $true
}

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
        $setupGapKey = 'timing.setupGapSeconds'
        # Regression runs: no stage wait under 150 s (owner, 2026-09-30).
        $floorR = Get-RegressionFloorSeconds
        if ($floorR -gt $setupGap) { $setupGap = $floorR; $setupGapKey = "timing.regressionMinimumSeconds - no regression stage wait under ${floorR}s" }
        if ($addsSentNow.Count -gt 0 -and $setupGap -gt 0) {
            # The per-queue minimum after an ADD (WM: 180 s) applies to the
            # setup messages too, not only to the status push: on
            # run-20261005-193738 the last ADD block's second stops went out
            # 150-215 s after their ADDs and five of those twelve loads were
            # found at OPEN before any push, while every block that had had
            # 4-5 minutes held PLANNED. Applied last, so it only ever raises.
            $floorA = Get-AddSettleFloor -Queues @($addsSentNow | ForEach-Object { [string]$_.Queue })
            if ($floorA.Seconds -gt $setupGap) { $setupGap = $floorA.Seconds; $setupGapKey = "timing.addSettleMinimumByQueue - at least $($floorA.Seconds)s after an ADD to $($floorA.Queue) before its setup message" }
            Write-Host ''
            Write-Host "--- $($addsSentNow.Count) ADD(s) sent. Waiting ${setupGap}s ($setupGapKey) for TMS to plan them before the setup messages ---" -ForegroundColor White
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
              Write-Host "--- waiting ${setupGap}s ($setupGapKey) for TMS to absorb the previous setup round before sending $($setupRound.Kind) ---" -ForegroundColor White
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

    # The stop before the push (owner, 2026-10-30): a regression run with
    # setup messages or a pre-push manual step ends its ADD phase HERE, with
    # the check list written; the push stage is -MsgTypes ADD -Resume.
    if ($toPush.Count -gt 0 -and -not (Invoke-PrePushStop -ToPush $toPush)) {
        # One settle wait before any status is touched: after the setup
        # round when there was one (the ADDs already had theirs), else after
        # the ADDs.
        #
        # WHAT THE WAIT COUNTS FROM (2026-10-30): the messages THIS process
        # sent - the full wait, as always. In the push stage after the
        # pre-push stop (and in a -Resume after a cancel mid-push) nothing
        # was sent in this process: the basis is then the run's own ADDs /
        # setup messages as runlog.csv records them, and only what is LEFT
        # of the wait since the last of them is waited (owner: "stop at
        # once, finish the wait after go-ahead" - the checking time counts).
        $settleAdds = @($addsSentNow); $settleSetups = @($setupsSentNow)
        $lastSentUtc = [datetime]::MinValue    # MinValue = "just now": the whole wait
        $settleBasis = 'sent in this process'
        if ($settleAdds.Count -eq 0 -and $settleSetups.Count -eq 0 -and (Test-Path $runlogPath)) {
            $rl = @(Import-Csv -Path $runlogPath)
            $okKeys = @{}
            foreach ($r in $rl) { if ([string]$r.Status -eq 'OK') { $okKeys[('{0}|{1}|{2}|{3}' -f $r.ScenarioId, $r.MsgType, $r.Queue, $r.LegacyShipNum)] = $true } }
            $settleAdds = @($adds | Where-Object { $okKeys.ContainsKey(('{0}|{1}|{2}|{3}' -f $_.ScenarioId, $_.MsgType, $_.Queue, $_.LegacyShipNum)) })
            $settleSetups = @($setups | Where-Object { $okKeys.ContainsKey(('{0}|{1}|{2}|{3}' -f $_.ScenarioId, $_.MsgType, $_.Queue, $_.LegacyShipNum)) })
            $basisRows = $settleAdds; if ($settleSetups.Count -gt 0) { $basisRows = $settleSetups }
            $basisKeys = @{}
            foreach ($b in $basisRows) { $basisKeys[('{0}|{1}|{2}|{3}' -f $b.ScenarioId, $b.MsgType, $b.Queue, $b.LegacyShipNum)] = $true }
            $lastSentUtc = Get-LastSentUtcFromRunlog -RunlogRows $rl -Keys $basisKeys
            $settleBasis = 'from runlog.csv - the push stage after the stop, counted from the last message sent'
        }
        $settleFor = $settleAdds.Count; $settleWhat = 'ADD(s)'
        if ($settleSetups.Count -gt 0) { $settleFor = $settleSetups.Count; $settleWhat = 'setup message(s)' }
        if ($settleFor -gt 0) {
            $settle = Get-SettleSeconds -SentCount $settleFor
            $settleKey = 'timing.addSettleSeconds / batchSettleSeconds'
            if ($settleSetups.Count -gt 0) {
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
            if ($settleSetups.Count -eq 0) {
                $oneCase = Get-SingleTestSettleSeconds
                if ($oneCase -ge 0) { $settle = $oneCase; $settleKey = 'timing.singleTestSettleSeconds - this run is a single test case' }
            }
            # A MINIMUM by queue, applied LAST so nothing above can undercut
            # it (owner, 2026-09-30: "when in PCS.WM.I2.PAYLOAD after ADD we
            # need to have 160 secs wait even in single test, this is the
            # minimum"): timing.addSettleMinimumByQueue. Raises the wait when
            # an ADD of this run went to such a queue - the single test's 60
            # and the matrix's 120 both become 160 on the WM queue; the setup
            # settle (240) is already above it and stays.
            # Regression runs: no stage wait under 150 s (owner, 2026-09-30:
            # "even in the normal scenario in regression testing keep all
            # timings which are less than 150 secs as 150 secs") - so the
            # matrix's 120 after the ADDs becomes 150; a single test keeps
            # its 60. Then the per-queue minimum below, which may raise it
            # further (WM: 160).
            $floorR = Get-RegressionFloorSeconds
            if ($floorR -gt $settle) { $settle = $floorR; $settleKey = "timing.regressionMinimumSeconds - no regression stage wait under ${floorR}s" }
            # A queue's OWN wait after the ADDs (owner, 2026-11-05: "reduce
            # time in single test from 140 secs to 95 secs and regression
            # testing"): timing.addSettleByQueue, profile / queue name ->
            # seconds, REPLACES everything above - the shipped settle, the
            # single-test 60 and the regression floor - for a run whose ADDs
            # went to that queue, single test and matrix alike (Azure route:
            # 95). Never after a setup round: the four minutes stand. The
            # per-queue minimum below is applied after it and only raises.
            if ($settleSetups.Count -eq 0) {
                $byQ = Get-QueueSettleFloor -Key 'addSettleByQueue' -Queues @($settleAdds | ForEach-Object { [string]$_.Queue })
                if ($byQ.Seconds -gt 0) { $settle = $byQ.Seconds; $settleKey = "timing.addSettleByQueue - $($byQ.Seconds)s after an ADD to $($byQ.Queue), single test and matrix alike" }
            }
            $floor = Get-AddSettleFloor -Queues @($settleAdds | ForEach-Object { [string]$_.Queue })
            if ($floor.Seconds -gt $settle) {
                $settle = $floor.Seconds
                $settleKey = "timing.addSettleMinimumByQueue - at least $($floor.Seconds)s after an ADD to $($floor.Queue)"
            }
            # A PERFORMANCE run (owner, 2026-10-28: "after sending payloads in
            # performance testing only wait 40 secs"; 2026-10-14: "after add
            # and modify are sent wait for 120 secs"): timing.performanceSettleSeconds
            # REPLACES every rule above - the owner's number for this run
            # shape. Never after a setup round (no performance case sends one).
            if ($settleSetups.Count -eq 0) {
                $perf = Get-PerformanceSettleSeconds -Config $cfg -Manifest $manifestAll
                if ($perf -ge 0) { $settle = $perf; $settleKey = 'timing.performanceSettleSeconds - performance run (owner, 2026-10-14)' }
            }
            $wait = Get-RemainingSettleSeconds -SettleSeconds $settle -LastSentUtc $lastSentUtc
            if ($wait -gt 0) {
                Write-Host ''
                $left = ''; if ($wait -ne $settle) { $left = " - ${wait}s still owed" }
                Write-Host "--- $settleFor $settleWhat sent ($settleBasis). Waiting ${settle}s ($settleKey)$left for TMS to absorb them before touching any status ---" -ForegroundColor White
                Start-Sleep -Seconds $wait
            } elseif ($settle -gt 0) {
                Write-Host ''
                Write-Host "--- $settleFor $settleWhat sent ($settleBasis). The ${settle}s wait ($settleKey) has already passed - pushing now ---" -ForegroundColor White
            }
        }
        # The owner's go-ahead: the check list's presence meant "the push is
        # owed"; the pushes start now, so it goes (the UI's first gate closes).
        $ppPath = Get-PrePushCheckPath -RunDir $dir
        if (Test-Path $ppPath) { Remove-Item -Path $ppPath -Force; Write-Host '  go-ahead: the pre-push check list is cleared - pushing every case to its status' -ForegroundColor Cyan }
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
            # The pause protects TMS from one push landing on the heels of
            # another, so it is owed only after a case that actually CALLED
            # the status API. A PLANNED case (no call) and a case refused
            # before any call (NOT PUSHED, off the ladder) leave nothing to
            # space out - 29 PLANNED cases x 5 s was 2.5 min of nothing on
            # run-20261005-193738 (owner, 2026-10-05).
            $pushedSoFar = 0
            $lastCaseCalled = $false
            foreach ($row in $pushList) {
                if (Test-Cancelled) { break }
                if ($gap -gt 0 -and $pushedSoFar -gt 0 -and $lastCaseCalled) { Start-Sleep -Seconds $gap }
                $pushedSoFar++
                $required = (Get-RowValue $row 'Status')
                $ship = [string]$row.LegacyShipNum
                $tcId = (Get-RowValue $row 'TestCaseId')
                if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }

                # 1. Where did the ADD leave it? (Normally PLANNED. Recorded as read.)
                $afterAdd = Read-StatusName -Ship $ship -Row $row
                Write-Host ("  {0,-34} ship {1}  after ADD: {2}" -f $tcId, $ship, $afterAdd.Name) -ForegroundColor DarkGray

                # 2. Push to the case's status and verify in the load database.
                #    The walk starts where the family's ADD lands (SSM
                #    PLANNED; WRS / WMS OPEN, climbing through setLoadToPlanned
                #    first - 2026-10-08). A never-pushed family (statusPush
                #    false) is only VERIFIED at that status - no call.
                $known = ''
                if ($loadIdMap.ContainsKey($ship)) { $known = $loadIdMap[$ship] }
                $pushed = Test-RowPushed $row
                $fr = Get-FamilyReaders $row
                $rLoadId = $null; $rStatus = $null; $rCarrier = $null
                if ($fr) { $rLoadId = $fr.LoadIdReader; $rStatus = $fr.StatusReader; $rCarrier = $fr.CarrierReader }
                if ($script:statusApiMismatch -and (Test-RowNeedsCall $row)) {
                    # FAIL FAST (2026-09-30, runs 170417 / 171821): a status
                    # that needs a call would go to a TMS that does not hold
                    # this load - 2xx, nothing moves, 120 s of polling for
                    # nothing. Record the load id and the reason and move on;
                    # PLANNED needs no call and is still verified below.
                    $lid = $known
                    if (-not $lid -and $rLoadId) { try { $ids = @(& $rLoadId $ship | Where-Object { "$_" -ne '' }); if ($ids.Count -eq 1) { $lid = [string]$ids[0] } } catch { } }
                    $sres = [pscustomobject]@{ SystemLoadId = $lid; StatusReached = 'NOT PUSHED'; Ok = $false; ElapsedMs = 0
                                               Error = "not pushed: $script:statusApiMismatch" }
                } else {
                    # A setup case found at OPEN starts its walk there (Get-RowPushPlan, 2026-10-30).
                    $pp = Get-RowPushPlan -Row $row -AfterAddName $afterAdd.Name
                    if ($pp.Replanned) { Write-Host ("  {0,-34} ship {1}  {2}" -f '', $ship, $script:replanNote) -ForegroundColor Yellow }
                    $sres = Set-ShipmentStatus -ShipmentNumber $ship -TargetStatus $required `
                                -Settings $statusSettings -SystemLoadId $known -Token $StatusToken -Config $cfg `
                                -LoadIdReader $rLoadId -StatusReader $rStatus -CarrierReader $rCarrier `
                                -VerifyOnly:(-not $pushed) -FromStatus ([string]$pp.From) -CarrierCode (Get-RowCarrierCode $row) `
                                -FallbackCarrierCode ([string]$pp.Fallback)
                    if ($pp.Replanned) { Add-ReplanNote -Result $sres }
                }
                $lastCaseCalled = [bool]($sres -and $sres.PSObject.Properties['Calls'] -and @($sres.Calls).Count -gt 0)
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

# MANUAL STEPS AT THE GATE (owner, 2026-09-30): when a case in this run
# matches config.manualSteps.afterStatusPush (the PDRY rows: set the carrier
# to SCDS and the service id to P-DRY in TMS once the status is in), say so
# HERE - the end of the ADD phase is where the UI stops - as a banner that
# cannot be missed, with every matching case's ship id and load id (from
# status-results.csv, this process's pushes included). Single test and
# regression matrix alike. Nothing is printed when no case matches.
#
# Since 2026-10-30 the stage is NAMED: this is the afterStatusPush gate. The
# PDRY step itself moved to beforeStatusPush - the stop after the setup
# messages, while the loads are still PLANNED (Invoke-PrePushStop) - so this
# list is empty in the shipped config; whatever is put under afterStatusPush
# still shows here. Nothing when this process stopped before the push.
if (-not $cancelled -and -not $DryRun -and -not $script:stoppedBeforePush -and $adds.Count -gt 0) {
    $gateCases = @(Get-GateCases -Rows $adds)
    $manual = @(Get-ManualSteps -Config $cfg -Cases $gateCases -Stage 'afterStatusPush')
    if ($manual.Count -gt 0) {
        Write-Host ''
        foreach ($line in @(Format-ManualStepBanner -Steps $manual)) { Write-Host $line -ForegroundColor Yellow -BackgroundColor DarkRed }
        Write-Host ''
    }
}

# ================================================================ MODIFY phase
$closedNow = @()
if (-not $cancelled -and -not $script:stoppedBeforePush -and $mods.Count -gt 0) {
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
    # Regression runs: no MODIFY-stage wait under
    # timing.modifyRegressionMinimumSeconds (100 since 2026-10-15, owner: "in
    # wm after each modify phase u can reduce time to 100 secs and in asb
    # queue"); the 150 s regressionMinimumSeconds keeps the ADD side only.
    $floorR = Get-RegressionFloorSeconds -Key 'modifyRegressionMinimumSeconds'
    if ($floorR -gt $roundGap) { $roundGap = $floorR }
    # A MINIMUM by queue after a MODIFY (owner, 2026-09-30: "after modify
    # keep at least 240 secs only for this queue" - WM): the gap between the
    # rounds, when a MODIFY of this phase goes to such a queue. Raises only.
    $floorM = Get-ModifySettleFloor -Queues @($mods | ForEach-Object { [string]$_.Queue })
    if ($floorM.Seconds -gt $roundGap) { $roundGap = $floorM.Seconds }
    # A PERFORMANCE run: timing.performanceSettleSeconds replaces the lot (owner, 2026-10-14).
    $perfGap = Get-PerformanceSettleSeconds -Config $cfg -Manifest $manifestAll
    if ($perfGap -ge 0) { $roundGap = $perfGap }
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

# ALL-SETUP cases (the DD load-sequence row: every MODIFY goes out as setup
# before the push) close in the ADD phase, so nothing above puts them in
# $closedNow - and until 2026-09-30 their status after MODIFY was never
# read: S39_DD_LOAD_STOP_SEQUENCE had blank after-MODIFY columns in every
# regression CSV (owner: "the last modify sent are related to dd_load
# sequence whose operational status is not getting observed"). Not a timing
# matter - no read was scheduled. Now every all-setup case whose push
# verified is read with the others at the end of the MODIFY phase: status,
# load facts, Changes. LastMsgType names its closing setup message
# (MODIFY2). A case whose push failed or never happened stays out, exactly
# like a gated MODIFY. When nothing was sent in the MODIFY phase (a run of
# that row alone) there is no settle wait: its messages went out before the
# push, four minutes and the pushes ago.
$closedInModifyPhase = $closedNow.Count
if (-not $cancelled -and -not $script:stoppedBeforePush -and $runsModifyPhase -and $statusSettings -and $allSetupClosers.Count -gt 0) {
    $pushOutcome = @{}       # last status-results row per case, INCLUDING this process's pushes
    if (Test-Path $statusResultsPath) {
        foreach ($sr in @(Import-Csv -Path $statusResultsPath)) {
            $pushOutcome[('{0}|{1}|{2}' -f (Get-RowValue $sr 'ScenarioId'), (Get-RowValue $sr 'Status'), (Get-RowValue $sr 'QueueLabel'))] = $sr
        }
    }
    $joined = 0; $leftOut = 0
    foreach ($row in $allSetupClosers) {
        $sideKey = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), $row.Queue)
        $k = ('{0}|{1}|{2}' -f $row.ScenarioId, (Get-RowValue $row 'Status'), (Get-RowValue $row 'QueueLabel'))
        $pushedOk = $pushOutcome.ContainsKey($k) -and (Get-RowValue $pushOutcome[$k] 'Ok') -eq 'True'
        if ($statusBlocked.ContainsKey($sideKey) -or -not $pushedOk) { $leftOut++; continue }
        $closedNow += $row; $joined++
    }
    if ($joined -gt 0 -or $leftOut -gt 0) {
        Write-Host ''
        Write-Host "--- all-setup case(s) (every MODIFY sent before the push): $joined join the status-after-MODIFY read$(if ($leftOut -gt 0) { ", $leftOut left out (push failed or not made)" }) ---" -ForegroundColor White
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
    # A queue's OWN value for this wait (owner, 2026-10-05: "after modify i
    # need to only wait 150 secs ... this is for pcs.wm.i2.payload queue
    # only"): timing.afterLastModifySettleByQueue, queue name -> seconds,
    # REPLACES the shipped value for a run whose closed cases went to that
    # queue (ASB / LA unlisted keep 260). The single-test rule and the
    # floors below still apply after it, so it can be lowered or raised by
    # them exactly as the shipped value would be.
    $byQ = Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @($closedNow | ForEach-Object { [string]$_.Queue })
    if ($byQ.Seconds -gt 0) { $settle = $byQ.Seconds; $settleKey = "timing.afterLastModifySettleByQueue - $($byQ.Seconds)s after the last MODIFY to $($byQ.Queue)" }
    # A single test case: 60 s after the MODIFY stage (owner, 2026-09-29).
    $oneCase = Get-SingleTestSettleSeconds
    if ($oneCase -ge 0) { $settle = $oneCase; $settleKey = 'timing.singleTestSettleSeconds - this run is a single test case' }
    # A message FAMILY's own wait (owner, 2026-10-08: "after modify sent in
    # non modify ssm wait for 250 secs then generate report"):
    # timing.afterLastModifySettleByFamily, family -> seconds, REPLACES
    # whatever the rules above chose for a run whose closed cases belong to
    # that family (WRS / WMS: 250), single test and matrix alike - the
    # report follows the status read this wait precedes. The floors below
    # still only raise it. SSM is not listed and keeps the waits above.
    $byF = Get-FamilySettleSeconds -Key 'afterLastModifySettleByFamily' -Families @($closedNow | ForEach-Object { Get-RowFamily $_ })
    if ($byF.Seconds -gt 0) { $settle = $byF.Seconds; $settleKey = "timing.afterLastModifySettleByFamily - $($byF.Seconds)s after the last MODIFY of a $($byF.Family) case, before the status read and the report" }
    # Regression runs: no MODIFY-stage wait under
    # timing.modifyRegressionMinimumSeconds (100 since 2026-10-15; the 150 s
    # regressionMinimumSeconds keeps the ADD side only).
    $floorR = Get-RegressionFloorSeconds -Key 'modifyRegressionMinimumSeconds'
    if ($floorR -gt $settle) { $settle = $floorR; $settleKey = "timing.modifyRegressionMinimumSeconds - no MODIFY-stage regression wait under ${floorR}s" }
    # The same per-queue MODIFY minimum before the status read (WM: 100 since 2026-10-15).
    $floorM = Get-ModifySettleFloor -Queues @($closedNow | ForEach-Object { [string]$_.Queue })
    if ($floorM.Seconds -gt $settle) {
        $settle = $floorM.Seconds
        $settleKey = "timing.modifySettleMinimumByQueue - at least $($floorM.Seconds)s after a MODIFY to $($floorM.Queue)"
    }
    # A PERFORMANCE run (owner, 2026-10-28: "after sending payloads in
    # performance testing only wait 40 secs be it any performance testing at
    # the end"; 120 from 2026-10-14): timing.performanceSettleSeconds replaces every
    # rule above before the status-after-MODIFY read and the report.
    $perfSettle = Get-PerformanceSettleSeconds -Config $cfg -Manifest $manifestAll
    if ($perfSettle -ge 0) { $settle = $perfSettle; $settleKey = 'timing.performanceSettleSeconds - performance run (owner, 2026-10-14)' }
    if ($closedInModifyPhase -eq 0) {
        # Only all-setup cases: their last message went out before the push.
        $settle = 0
        Write-Host ''
        Write-Host "--- nothing was sent in the MODIFY phase; the all-setup cases' messages went out before their pushes - reading their status now ---" -ForegroundColor White
    }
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
        # A message to NO shipment (a Budex GetLocDetail request, 2026-11-03:
        # the manifest row has a blank LegacyShipNum) has nothing to read
        # afterwards: recorded as such, never queried, never a failure.
        $after = $null
        if ($ship -eq '') { $after = [pscustomobject]@{ Name = 'N/A (no shipment)'; Error = '' } }
        else { $after = Read-StatusName -Ship $ship -Row $row }
        $sw.Stop()
        $changed = ($required -ne '' -and $after.Name -ne $required.ToUpper())
        # A case whose message DELETES the shipment (manifest ExpectedStatus
        # ABSENT - the TU Delete rows, 2026-10-27: "this payload will cause
        # it to get deleted and shipment wont exist"): NOT FOUND is the pass
        # and is reported as DELETED; a shipment still there is the failure,
        # by its status. Verify-Ids PostRun enforces the same expectation.
        $expectAbsent = ((Get-RowValue $row 'ExpectedStatus').Trim().ToUpper() -eq 'ABSENT')
        if ($expectAbsent -and -not $after.Error) {
            if ($after.Name -eq 'NOT FOUND') { $after = [pscustomobject]@{ Name = 'DELETED'; Error = '' }; $changed = $false }
            else { $after = [pscustomobject]@{ Name = $after.Name; Error = "expected the shipment to be GONE after $($row.MsgType) but it is still in TMS at $($after.Name)" }; $changed = $true }
        }
        # What TMS made of the load after the MODIFYs - the same four facts
        # as after the push, so the two can be read side by side: the
        # service it was re-rated to, and whether a second leg exists.
        # Through the row's family's readers (its key format). A deleted
        # shipment has no facts to read.
        $fr = Get-FamilyReaders $row
        $frFacts = $null; $frLegs = $null; $frLegDetails = $null
        if ($fr) { $frFacts = $fr.FactsReader; $frLegs = $fr.LegsReader; $frLegDetails = $fr.LegDetailsReader }
        $facts = $null
        if ($after.Name -eq 'DELETED' -or $ship -eq '') { $facts = [pscustomobject]@{ Carrier = ''; Service = ''; Stops = ''; Legs = ''; LegRows = @(); LegDetails = @(); Error = '' } }
        else {
            $facts = Read-LoadFacts -ShipmentNumber $ship -SystemLoadId (Get-KnownLoadId $row) `
                         -FactsReader $frFacts -LegsReader $frLegs -LegDetailsReader $frLegDetails
        }
        # The same "what changed" groups as after the push, read now.
        $changeFacts = @(); if ($readers -and $readers.Settings.PSObject.Properties['ChangeFacts']) { $changeFacts = @($readers.Settings.ChangeFacts) }
        $changes = Format-ChangeFacts -Facts $facts -Groups (Get-CaseChangeLabels $row) -ChangeFacts $changeFacts
        Add-CsvRow -Path $afterModifyPath -Columns $HarnessAfterModifyColumns -Row @{
            TimestampUtc = Get-UtcTimestamp; RunId = $thisRunId; ScenarioId = [string]$row.ScenarioId
            TestCaseId = $tcId; Status = $required; QueueLabel = (Get-RowValue $row 'QueueLabel')
            LegacyShipNum = $ship; LastMsgType = [string]$row.MsgType; RequiredStatus = $required
            StatusAfterModify = $after.Name; Changed = [string]$changed; Ok = [string](-not $after.Error)
            ObservedMs = [string]$sw.ElapsedMilliseconds; Polls = '1'; Error = $after.Error
            CarrierCode = $facts.Carrier; ServiceCode = $facts.Service; Stops = $facts.Stops; Legs = $facts.Legs
            Changes = $changes }
        $colour = 'Green'
        if ($after.Error) { $colour = 'Yellow' } elseif ($changed) { $colour = 'Yellow' }
        $factsText = Format-LoadFacts $facts
        if ($factsText) { $factsText = "  [$factsText]" }
        Write-Host ("  {0,-34} ship {1}  after {2}: {3}{4}{5}" -f $tcId, $ship, $row.MsgType, $after.Name, $(if ($changed -and -not $after.Error) { "  (was $required)" } else { '' }), $factsText) -ForegroundColor $colour
        if ($changes) { Write-Host ("  {0,-34} TMS changes: {1}" -f '', $changes) -ForegroundColor DarkGray }
        $notes = @()
        if ($after.Error) { $notes += "after MODIFY: $($after.Error)" }
        if ($facts.Error) { $notes += "facts: $($facts.Error)" }
        $regressionRows += @{ TestCase = $tcId; TestName = (Get-RowValue $row 'Name'); ShipmentId = $ship
                              StatusChange = $required; StatusAfterModify = $after.Name
                              CarrierAfterModify = $facts.Carrier; ServiceAfterModify = $facts.Service; LegsAfterModify = $facts.Legs
                              ChangesAfterModify = $changes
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
if ($script:stoppedBeforePush) {
    Write-Host "STOPPED BEFORE THE STATUS PUSH (owner's check). Next:  .\Send-Payloads.ps1 -RunId $thisRunId -MsgTypes ADD -Resume     # the push stage, when you say go ahead" -ForegroundColor Yellow
} elseif (-not $DryRun) {
    Write-Host "Next:  .\Verify-Ids.ps1 -Mode PostRun -RunId $thisRunId" -ForegroundColor White
}
Write-Host ''
# A cancelled run is not a failed one: report it as stopped, so an operator is
# not hunting for a defect that never happened.
if ($cancelled) { Write-Host "Run CANCELLED after $($script:sent) message(s). Resume with -Resume." -ForegroundColor Yellow; return }
if ($script:failed -gt 0) { throw "$($script:failed) message(s) failed - see $runlogPath" }
} finally {
    if ($readers) { Close-LoadDbReaders -Readers $readers }
    foreach ($rs in @($readersByFamily.Values)) { if ($rs) { Close-LoadDbReaders -Readers $rs } }
}
