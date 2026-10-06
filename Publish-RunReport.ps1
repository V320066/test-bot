<#
    Publish-RunReport.ps1

    Builds a real .xlsx report for a run - never CSV. No Excel, no modules:
    the workbook is written as raw OpenXML through lib/Xlsx.Common.ps1
    (System.IO.Compression), so it works identically on the AVD and the Mac.

    Crash-safe by design: collection first appends every case to a JSON-lines
    journal (out/<RunId>/report-journal.jsonl), one line per message, flushed
    immediately - a failure at case 90 keeps the first 89 on disk. The
    workbook is then built FROM THE JOURNAL, so

        .\Publish-RunReport.ps1 -RunId <id> -FromJournal

    rebuilds the workbook from an existing journal without re-reading any run
    artifacts (and is the recovery path after a partial collection). A corrupt
    trailing journal line (torn write) is skipped with a warning, never fatal.

    Sheets: Run (summary), Messages (manifest x proof x runlog), Comparison
    (LA vs WM per scenario/message), Verification (verify-*-results).
    Everything is read from run artifacts that already exist on disk;
    generation stays offline (guardrail 11) and no payload bodies are read.

    Output: <reporting.dir>/report-<RunId>-<utcstamp>.xlsx (config.json
    reporting.dir, default 'reports', resolved against the harness root;
    -ReportDir overrides). One workbook per invocation, timestamped, never
    overwritten.

    Examples
      .\Publish-RunReport.ps1 -RunId run-20260828-101500
      .\Publish-RunReport.ps1 -RunId run-20260828-101500 -FromJournal
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = '',
    [string] $OutRoot    = '',
    [string] $RunId      = '',
    [string] $RunDir     = '',
    [string] $ReportDir  = '',
    [switch] $FromJournal
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')
. (Join-Path $PSScriptRoot 'lib/Xlsx.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$dir = Resolve-RunDir -OutRoot $OutRoot -RunId $RunId -RunDir $RunDir
$thisRunId = Split-Path -Leaf $dir
$journalPath = Join-Path $dir 'report-journal.jsonl'
$utf8 = New-Object System.Text.UTF8Encoding($false)

Write-Host ''
Write-Host "Publish-RunReport  $thisRunId$(if ($FromJournal) { '  [from journal]' })" -ForegroundColor White

# ---------------------------------------------------------------- collect
if (-not $FromJournal) {
    $manifestPath = Join-Path $dir 'manifest.csv'
    if (-not (Test-Path $manifestPath)) { throw "no manifest.csv in $dir - run Generate-Payloads.ps1 first (or use -FromJournal against an existing journal)" }
    $manifest = @(Import-Csv -Path $manifestPath | Sort-Object { [int]$_.Seq })
    if ($manifest.Count -eq 0) { throw "manifest is empty: $manifestPath" }

    # Optional artifacts - the report degrades gracefully without them.
    $proof = @{}
    $proofPath = Join-Path $dir 'verify-payloads.csv'
    if (Test-Path $proofPath) {
        foreach ($row in @(Import-Csv -Path $proofPath)) { $proof[[string]$row.File] = $row }
    }
    $sendLog = @{}   # ScenarioId|MsgType|Queue|LegacyShipNum -> LAST runlog row (resume-aware)
    $runlogPath = Join-Path $dir 'runlog.csv'
    if (Test-Path $runlogPath) {
        foreach ($row in @(Import-Csv -Path $runlogPath)) {
            $sendLog[('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)] = $row
        }
    }

    # Fresh journal per collection; every append is flushed to disk before the
    # next case starts, so a mid-collection failure loses at most the case in
    # flight. The workbook build below reads ONLY this file.
    if (Test-Path $journalPath) { Remove-Item -Path $journalPath -Force }
    # Environment goes into the journal, not read from config at build time:
    # the workbook is built ONLY from the journal, so -FromJournal months later
    # must still report which queue manager the run actually went to.
    $meta = [pscustomobject]@{
        Type         = 'meta'
        RunId        = $thisRunId
        CollectedUtc = (Get-UtcTimestamp)
        Messages     = $manifest.Count
        HasProof     = (Test-Path $proofPath)
        HasRunlog    = (Test-Path $runlogPath)
        QueueManager = [string]$cfg.mq.queueManager
        MqHost       = ('{0}({1})' -f $cfg.mq.host, $cfg.mq.port)
        Channel      = [string]$cfg.mq.channel
        DefaultQueue = [string]$cfg.mq.queue
        Queues       = (@($cfg.routing.bothQueues) -join ', ')
        DbTarget     = ('{0}@{1}:{2}/{3}' -f $cfg.database.user, $cfg.database.host, $cfg.database.port, $cfg.database.serviceName)
    }
    [System.IO.File]::AppendAllText($journalPath, (ConvertTo-Json -InputObject $meta -Compress -Depth 5) + "`n", $utf8)

    $caseNum = 0
    foreach ($row in $manifest) {
        $caseNum++
        $file = [string]$row.File
        $p = $null
        if ($proof.ContainsKey($file)) { $p = $proof[$file] }
        $sk = ('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)
        $s = $null
        if ($sendLog.ContainsKey($sk)) { $s = $sendLog[$sk] }
        $case = [pscustomobject]@{
            Type           = 'case'
            Seq            = [int]$row.Seq
            ScenarioId     = [string]$row.ScenarioId
            Name           = (Get-RowValue $row 'Name')
            Description    = (Get-RowValue $row 'Description')
            MsgType        = [string]$row.MsgType
            Queue          = [string]$row.Queue
            QueueLabel     = [string]$row.QueueLabel
            LegacyShipNum  = [string]$row.LegacyShipNum
            File           = $file
            AppliedFields  = (Get-RowValue $row 'AppliedFields')
            ExpectedStatus = (Get-RowValue $row 'ExpectedStatus')
            Status         = (Get-RowValue $row 'Status')
            TestCaseId     = (Get-RowValue $row 'TestCaseId')
            ActionSequence = (Get-RowValue $row 'ActionSequence')
            ProofResult    = $(if ($p) { [string]$p.Result } else { '' })
            ProofDetail    = $(if ($p) { (Get-RowValue $p 'Detail') } else { '' })
            Sha256         = $(if ($p) { [string]$p.Sha256 } else { '' })
            SendStatus     = $(if ($s) { [string]$s.Status } else { '' })
            MqMessageId    = $(if ($s) { (Get-RowValue $s 'MqMessageId') } else { '' })
            SentUtc        = $(if ($s) { [string]$s.TimestampUtc } else { '' })
            SendError      = $(if ($s) { (Get-RowValue $s 'Error') } else { '' })
        }
        [System.IO.File]::AppendAllText($journalPath, (ConvertTo-Json -InputObject $case -Compress -Depth 5) + "`n", $utf8)
    }

    # Operational status pushes (Phase 3). Absent on a run that asked for no
    # status transitions, which is every run whose scenarios leave
    # required_status blank - the sheet just reports "not requested".
    $statusPath = Join-Path $dir 'status-results.csv'
    if (Test-Path $statusPath) {
        foreach ($row in @(Import-Csv -Path $statusPath)) {
            $st = [pscustomobject]@{
                Type           = 'status'
                ScenarioId     = [string]$row.ScenarioId
                TestCaseId     = (Get-RowValue $row 'TestCaseId')
                Status         = (Get-RowValue $row 'Status')
                QueueLabel     = (Get-RowValue $row 'QueueLabel')
                LegacyShipNum  = [string]$row.LegacyShipNum
                SystemLoadId   = (Get-RowValue $row 'SystemLoadId')
                RequiredStatus = (Get-RowValue $row 'RequiredStatus')
                StatusReached  = (Get-RowValue $row 'StatusReached')
                Ok             = (Get-RowValue $row 'Ok')
                ElapsedMs      = (Get-RowValue $row 'ElapsedMs')
                # Verbatim, never truncated - a SOAP fault body is the whole
                # diagnostic and shortening it here would defeat the point.
                Error          = (Get-RowValue $row 'Error')
                # What TMS made of the load at its status (2026-09-22):
                # carrier, service, stops, legs. Blank on older runs.
                CarrierCode    = (Get-RowValue $row 'CarrierCode')
                ServiceCode    = (Get-RowValue $row 'ServiceCode')
                Stops          = (Get-RowValue $row 'Stops')
                Legs           = (Get-RowValue $row 'Legs')
                # What the case changes, as TMS held it after the push (2026-09-30).
                Changes        = (Get-RowValue $row 'Changes')
            }
            [System.IO.File]::AppendAllText($journalPath, (ConvertTo-Json -InputObject $st -Compress -Depth 5) + "`n", $utf8)
        }
    }

    # Status observed AFTER each case's last MODIFY (observation, not a
    # verdict). Absent when no case pushed a status or the watch is disabled.
    $afterPath = Join-Path $dir 'status-after-modify.csv'
    if (Test-Path $afterPath) {
        foreach ($row in @(Import-Csv -Path $afterPath)) {
            $am = [pscustomobject]@{
                Type              = 'afterModify'
                ScenarioId        = [string]$row.ScenarioId
                TestCaseId        = (Get-RowValue $row 'TestCaseId')
                Status            = (Get-RowValue $row 'Status')
                QueueLabel        = (Get-RowValue $row 'QueueLabel')
                LegacyShipNum     = [string]$row.LegacyShipNum
                LastMsgType       = (Get-RowValue $row 'LastMsgType')
                RequiredStatus    = (Get-RowValue $row 'RequiredStatus')
                StatusAfterModify = (Get-RowValue $row 'StatusAfterModify')
                Changed           = (Get-RowValue $row 'Changed')
                Ok                = (Get-RowValue $row 'Ok')
                ObservedMs        = (Get-RowValue $row 'ObservedMs')
                Error             = (Get-RowValue $row 'Error')
                CarrierCode       = (Get-RowValue $row 'CarrierCode')
                ServiceCode       = (Get-RowValue $row 'ServiceCode')
                Stops             = (Get-RowValue $row 'Stops')
                Legs              = (Get-RowValue $row 'Legs')
                Changes           = (Get-RowValue $row 'Changes')
            }
            [System.IO.File]::AppendAllText($journalPath, (ConvertTo-Json -InputObject $am -Compress -Depth 5) + "`n", $utf8)
        }
    }

    foreach ($mode in @('preflight', 'postrun')) {
        $vp = Join-Path $dir ("verify-{0}-results.csv" -f $mode)
        if (-not (Test-Path $vp)) { continue }
        foreach ($row in @(Import-Csv -Path $vp)) {
            $v = [pscustomobject]@{
                Type     = 'verify'
                Mode     = $mode
                Id       = [string]$row.Id
                Role     = [string]$row.Role
                State    = [string]$row.State
                Expected = [string]$row.Expected
                Ok       = [string]$row.Ok
            }
            [System.IO.File]::AppendAllText($journalPath, (ConvertTo-Json -InputObject $v -Compress -Depth 5) + "`n", $utf8)
        }
    }
    Write-Host "  journal  : $caseNum case(s) -> $journalPath" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- read journal
if (-not (Test-Path $journalPath)) { throw "no report journal at $journalPath - run without -FromJournal first" }
$metaObj = $null
$cases = @()
$verifies = @()
$statuses = @()
$afterMods = @()
$skipped = 0
foreach ($line in [System.IO.File]::ReadAllLines($journalPath)) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $obj = $null
    try { $obj = ConvertFrom-Json -InputObject $line } catch { $skipped++; continue }
    $t = (Get-RowValue $obj 'Type')
    if ($t -eq 'meta') { $metaObj = $obj }
    elseif ($t -eq 'case') { $cases += $obj }
    elseif ($t -eq 'verify') { $verifies += $obj }
    elseif ($t -eq 'status') { $statuses += $obj }
    elseif ($t -eq 'afterModify') { $afterMods += $obj }
    else { $skipped++ }
}
if ($skipped -gt 0) { Write-Host "  warning: $skipped unreadable journal line(s) skipped (torn write?)" -ForegroundColor Yellow }
if ($cases.Count -eq 0) { throw "journal $journalPath holds no cases - nothing to report" }
$cases = @($cases | Sort-Object { [int]$_.Seq })

# ---------------------------------------------------------------- sheets
$sentOk = @($cases | Where-Object { $_.SendStatus -eq 'OK' }).Count
$sendFailed = @($cases | Where-Object { $_.SendStatus -and $_.SendStatus -ne 'OK' }).Count
$proofFailed = @($cases | Where-Object { $_.ProofResult -and $_.ProofResult -ne 'PASS' }).Count
$scenarioCount = @($cases | ForEach-Object { $_.ScenarioId } | Sort-Object -Unique).Count
$verifyFailed = @($verifies | Where-Object { $_.Ok -ne 'True' }).Count

$statusFailed = @($statuses | Where-Object { $_.Ok -ne 'True' }).Count

# One "test case" is a scenario at ONE operational status on one queue side -
# the unit the owner reviews. A full regression is the matrix of scenarios x
# statuses, so the status is part of the key: the same scenario at TENDERED
# and at OPEN are two different cases with two different shipments.
# Its messages (ADD, MODIFY, MODIFY2) are its steps.
$caseGroups = @()
$groupSeen = @{}
foreach ($c in $cases) {
    $cStatus = [string](Get-RowValue $c 'Status')
    $k = $c.ScenarioId + '|' + $cStatus + '|' + $c.QueueLabel
    if ($groupSeen.ContainsKey($k)) { continue }
    $groupSeen[$k] = $true
    $caseGroups += , @($cases | Where-Object {
        $_.ScenarioId -eq $c.ScenarioId -and
        ([string](Get-RowValue $_ 'Status')) -eq $cStatus -and
        $_.QueueLabel -eq $c.QueueLabel })
}

function Get-MsgOf { param($Group, [string]$Type)
    $m = @($Group | Where-Object { $_.MsgType -eq $Type })
    if ($m.Count -gt 0) { return $m[0] }
    return $null
}
function Get-StepCell { param($Msg)
    # A step's outcome, coloured. Blank means the scenario never asked for it.
    if ($null -eq $Msg) { return (New-XlsxCell -Value '-' -Style 'default') }
    $proof = [string](Get-RowValue $Msg 'ProofResult')
    $send  = [string](Get-RowValue $Msg 'SendStatus')
    if ($proof -and $proof -ne 'PASS') { return (New-XlsxCell -Value ('PROOF ' + $proof) -Style 'fail') }
    if ($send -eq '')     { return (New-XlsxCell -Value 'NOT SENT' -Style 'warn') }
    if ($send -eq 'OK')   { return (New-XlsxCell -Value 'OK' -Style 'pass') }
    return (New-XlsxCell -Value $send -Style 'fail')
}

# Verify rows are keyed by the id as the harness allocated it (8 digits); the
# DB lookup prefixes it. Match on the trailing 8 digits so either form joins.
function Get-VerifyFor { param([string]$ShipNum)
    if (-not $ShipNum) { return @() }
    return @($verifies | Where-Object { ([string]$_.Id).TrimStart('0').TrimStart() -eq $ShipNum.TrimStart('0') -or [string]$_.Id -eq $ShipNum })
}
function Get-StatusFor { param([string]$ScenarioId, [string]$QueueLabel, [string]$Status)
    # Matched on the status too: the same scenario is pushed to several
    # statuses in one run, and picking the first row would report the wrong
    # case's outcome.
    $m = @($statuses | Where-Object {
        $_.ScenarioId -eq $ScenarioId -and
        (-not $QueueLabel -or $_.QueueLabel -eq $QueueLabel) -and
        (-not $Status -or ([string](Get-RowValue $_ 'Status')) -eq $Status) })
    if ($m.Count -gt 0) { return $m[0] }
    return $null
}
function Get-AfterModifyFor { param([string]$ScenarioId, [string]$QueueLabel, [string]$Status)
    $m = @($afterMods | Where-Object {
        $_.ScenarioId -eq $ScenarioId -and
        (-not $QueueLabel -or $_.QueueLabel -eq $QueueLabel) -and
        (-not $Status -or ([string](Get-RowValue $_ 'Status')) -eq $Status) })
    if ($m.Count -gt 0) { return $m[$m.Count - 1] }     # the latest observation
    return $null
}

# A test case passes when every message it sent is OK and nothing it was
# checked against failed. Cases with nothing sent yet are "not run", not passes.
$casePass = 0; $caseFail = 0; $caseNotRun = 0
$changedAfterModify = 0
$statusTally = @{}
$resultRows = @()
foreach ($g in $caseGroups) {
    $first = $g[0]
    $add    = Get-MsgOf $g 'ADD'
    $mod    = Get-MsgOf $g 'MODIFY'
    # One step cell per MODIFY kind the core knows (MODIFY2 .. MODIFY5); a
    # case that never asked for one shows '-'.
    $extraModCells = @()
    foreach ($mt in @(Get-HarnessModifyMsgTypes | Where-Object { $_ -ne 'MODIFY' })) { $extraModCells += (Get-StepCell (Get-MsgOf $g $mt)) }
    $addShip = ''; if ($add) { $addShip = [string]$add.LegacyShipNum }
    $modShip = ''; if ($mod) { $modShip = [string]$mod.LegacyShipNum }
    if ($modShip -eq $addShip) { $modShip = '' }
    # A MODIFY-only case (S26, the never-added shape) has no ADD: its one
    # shipment id belongs in 'Shipment Id', not off in the MODIFY column
    # where the owner's export missed it (errors.csv, 2026-09-22).
    if (-not $add -and $modShip) { $addShip = $modShip; $modShip = '' }

    $sent = @($g | Where-Object { $_.SendStatus })
    $bad  = @($g | Where-Object { ($_.SendStatus -and $_.SendStatus -ne 'OK') -or ($_.ProofResult -and $_.ProofResult -ne 'PASS') })

    $caseStatus = [string](Get-RowValue $first 'Status')
    $caseId = [string](Get-RowValue $first 'TestCaseId')
    if (-not $caseId) { $caseId = Get-TestCaseId -ScenarioId ([string]$first.ScenarioId) -Status $caseStatus }
    $st = Get-StatusFor ([string]$first.ScenarioId) ([string]$first.QueueLabel) $caseStatus
    $required = $caseStatus
    $reachedCell = New-XlsxCell -Value 'not requested' -Style 'default'
    $statusBad = $false
    if ($st) {
        if ($st.Ok -eq 'True') { $reachedCell = New-XlsxCell -Value ([string]$st.StatusReached) -Style 'pass' }
        else { $reachedCell = New-XlsxCell -Value ([string]$st.StatusReached) -Style 'fail'; $statusBad = $true }
    } elseif ($required) {
        $reachedCell = New-XlsxCell -Value 'NOT REACHED' -Style 'warn'
    }

    # What the status did AFTER the case's last MODIFY. An observation, so it
    # never changes the verdict: green when it held, amber when it moved (the
    # owner decides whether that is expected), amber too when it could not be
    # read. Blank when the case pushed no status or the watch was disabled.
    $am = Get-AfterModifyFor ([string]$first.ScenarioId) ([string]$first.QueueLabel) $caseStatus
    $afterCell = New-XlsxCell -Value '-' -Style 'default'
    if ($am) {
        $secs = 0
        if ((Get-RowValue $am 'ObservedMs') -match '^\d+$') { $secs = [int]([int](Get-RowValue $am 'ObservedMs') / 1000) }
        if ((Get-RowValue $am 'Ok') -ne 'True') {
            $afterCell = New-XlsxCell -Value ('UNVERIFIED - ' + [string](Get-RowValue $am 'Error')) -Style 'warn'
        } elseif ((Get-RowValue $am 'Changed') -eq 'True') {
            $afterCell = New-XlsxCell -Value ('{0} (changed after {1}s)' -f (Get-RowValue $am 'StatusAfterModify'), $secs) -Style 'warn'
            $changedAfterModify++
        } else {
            $afterCell = New-XlsxCell -Value ('{0} (held {1}s)' -f (Get-RowValue $am 'StatusAfterModify'), $secs) -Style 'pass'
        }
    } elseif ($required -and $st -and $st.Ok -eq 'True') {
        $afterCell = New-XlsxCell -Value 'not observed' -Style 'default'
    }

    # What TMS made of the load - after the push and after the MODIFYs
    # (2026-09-22): "carrier service" and the leg count (one SHPM_T row per
    # destination). Plain facts, no colour, blank on runs that did not read
    # them. Legs after MODIFY below legs after ADD is exactly the owner's
    # "second leg was not created" - readable per case now.
    function Get-CarrierServiceText { param($Obj)
        if (-not $Obj) { return '' }
        return (@(@((Get-RowValue $Obj 'CarrierCode'), (Get-RowValue $Obj 'ServiceCode')) | Where-Object { "$_" -ne '' }) -join ' ')
    }
    $tmsAfterAdd = Get-CarrierServiceText $st
    $legsAfterAdd = ''; if ($st) { $legsAfterAdd = [string](Get-RowValue $st 'Legs') }
    $tmsAfterMod = Get-CarrierServiceText $am
    $legsAfterMod = ''; if ($am) { $legsAfterMod = [string](Get-RowValue $am 'Legs') }
    # What the case CHANGES, as TMS held it after the push and after the
    # MODIFYs (owner, 2026-09-30) - only this scenario's own groups, e.g.
    # "alc=Y" then "alc=N", or "dest=L1:30500 L2:21200". Plain text.
    $changesAfterAdd = ''; if ($st) { $changesAfterAdd = [string](Get-RowValue $st 'Changes') }
    $changesAfterMod = ''; if ($am) { $changesAfterMod = [string](Get-RowValue $am 'Changes') }

    # Build the list by appending, never by adding two calls together: a
    # function that emits nothing returns $null, $null + $null is $null, and
    # @($null) is a ONE-element array holding $null - which then blows up on
    # $_.Ok under StrictMode. Dedupe too: when ADD and MODIFY share an id
    # (every scenario except the never-added one) both lookups return the same
    # verify rows, and counting them twice would report "OK (2)" for one check.
    $vrSeen = @{}
    $vr = @()
    foreach ($ship in @($addShip, $(if ($mod) { [string]$mod.LegacyShipNum } else { '' }))) {
        foreach ($row in @(Get-VerifyFor $ship)) {
            if ($null -eq $row) { continue }
            $vk = '{0}|{1}' -f $row.Mode, $row.Id
            if ($vrSeen.ContainsKey($vk)) { continue }
            $vrSeen[$vk] = $true
            $vr += $row
        }
    }
    $verifyCell = New-XlsxCell -Value '-' -Style 'default'
    $verifyBad = $false
    if ($vr.Count -gt 0) {
        $vbad = @($vr | Where-Object { $_.Ok -ne 'True' })
        if ($vbad.Count -gt 0) { $verifyCell = New-XlsxCell -Value ('FAIL (' + $vbad.Count + '/' + $vr.Count + ')') -Style 'fail'; $verifyBad = $true }
        else { $verifyCell = New-XlsxCell -Value ('OK (' + $vr.Count + ')') -Style 'pass' }
    }

    $times = @($g | ForEach-Object { [string]$_.SentUtc } | Where-Object { $_ } | Sort-Object)
    $errs  = @($g | ForEach-Object { [string](Get-RowValue $_ 'SendError') } | Where-Object { $_ })
    if ($st -and $st.Ok -ne 'True' -and (Get-RowValue $st 'Error')) { $errs += [string]$st.Error }

    $verdict = ''
    if ($sent.Count -eq 0) { $caseNotRun++; $verdict = 'NOT RUN'; $outcome = New-XlsxCell -Value 'NOT RUN' -Style 'warn' }
    elseif ($bad.Count -eq 0 -and -not $statusBad -and -not $verifyBad) { $casePass++; $verdict = 'PASS'; $outcome = New-XlsxCell -Value 'PASS' -Style 'pass' }
    else { $caseFail++; $verdict = 'FAIL'; $outcome = New-XlsxCell -Value 'FAIL' -Style 'fail' }

    # Per-status tallies for the Summary breakdown.
    $sk = $caseStatus
    if (-not $sk) { $sk = '(none)' }
    if (-not $statusTally.ContainsKey($sk)) { $statusTally[$sk] = @{ Pass = 0; Fail = 0; NotRun = 0 } }
    if ($verdict -eq 'PASS') { $statusTally[$sk].Pass++ }
    elseif ($verdict -eq 'FAIL') { $statusTally[$sk].Fail++ }
    else { $statusTally[$sk].NotRun++ }

    # Built in a variable first: `, @(a) + @(b)` would nest, because the
    # comma operator binds tighter than +.
    # The TMS load id (LD_LEG_ID / SystemLoadID) the status push resolved
    # for this case - next to the shipment id, because that pair is what the
    # owner looks a case up by in TMS (2026-09-14).
    $loadId = ''
    if ($st) { $loadId = [string](Get-RowValue $st 'SystemLoadId') }
    $resultRow = @(
        $caseId,
        [string]$first.ScenarioId,
        $caseStatus,
        [string](Get-RowValue $first 'Name'),
        [string]$first.QueueLabel,
        $outcome,
        $addShip,
        $loadId,
        $modShip,
        (@($g | ForEach-Object { [string]$_.MsgType }) -join ';'),
        $reachedCell,
        $afterCell,
        $tmsAfterAdd,
        $legsAfterAdd,
        $changesAfterAdd,
        $tmsAfterMod,
        $legsAfterMod,
        $changesAfterMod,
        (Get-StepCell $add),
        (Get-StepCell $mod)
    )
    $resultRow += $extraModCells
    $resultRow += @(
        $verifyCell,
        $(if ($times.Count -gt 0) { $times[0] } else { '' }),
        $(if ($times.Count -gt 0) { $times[$times.Count - 1] } else { '' }),
        # Verbatim and untruncated - the Errors sheet repeats it in full too.
        ($errs -join '  |  ')
    )
    $resultRows += , $resultRow
}
$resultHeader = @('Test Case', 'Scenario', 'Status', 'Test Name', 'Queue', 'Result',
                  'Shipment Id', 'Load Id', 'Modify Shipment Id', 'Actions Sent', 'Status Reached', 'Status After MODIFY',
                  'Carrier / Service after ADD', 'Legs after ADD', 'Changes after ADD',
                  'Carrier / Service after MODIFY', 'Legs after MODIFY', 'Changes after MODIFY',
                  'ADD Result', 'MODIFY Result') +
                @(Get-HarnessModifyMsgTypes | Where-Object { $_ -ne 'MODIFY' } | ForEach-Object { "$_ Result" }) +
                @('DB Verification', 'First Sent (UTC)', 'Last Sent (UTC)', 'Error')

# ---- Errors: failed cases only, FULL VERBATIM text, nothing shortened ------
$errHeader = @('Test Case', 'Test Name', 'Queue', 'Source', 'MsgType', 'Shipment Id', 'Detail')
$errRows = @()
function Get-CaseLabel { param($Row)
    $id = [string](Get-RowValue $Row 'TestCaseId')
    if ($id) { return $id }
    return (Get-TestCaseId -ScenarioId ([string]$Row.ScenarioId) -Status ([string](Get-RowValue $Row 'Status')))
}
foreach ($c in $cases) {
    $proof = [string](Get-RowValue $c 'ProofResult')
    if ($proof -and $proof -ne 'PASS') {
        $errRows += , @((Get-CaseLabel $c), [string](Get-RowValue $c 'Name'), [string]$c.QueueLabel,
                        (New-XlsxCell -Value 'Payload proof' -Style 'fail'), [string]$c.MsgType, [string]$c.LegacyShipNum,
                        [string](Get-RowValue $c 'ProofDetail'))
    }
    $send = [string](Get-RowValue $c 'SendStatus')
    if ($send -and $send -ne 'OK') {
        $errRows += , @((Get-CaseLabel $c), [string](Get-RowValue $c 'Name'), [string]$c.QueueLabel,
                        (New-XlsxCell -Value 'MQ send' -Style 'fail'), [string]$c.MsgType, [string]$c.LegacyShipNum,
                        [string](Get-RowValue $c 'SendError'))
    }
}
foreach ($st in $statuses) {
    if ($st.Ok -eq 'True') { continue }
    $errRows += , @((Get-CaseLabel $st), '', [string](Get-RowValue $st 'QueueLabel'),
                    (New-XlsxCell -Value 'Status API' -Style 'fail'), [string](Get-RowValue $st 'RequiredStatus'),
                    [string]$st.LegacyShipNum, [string](Get-RowValue $st 'Error'))
}
foreach ($v in $verifies) {
    if ($v.Ok -eq 'True') { continue }
    $errRows += , @('', '', '', (New-XlsxCell -Value 'DB verify' -Style 'fail'), [string]$v.Mode, [string]$v.Id,
                    ('state {0}, expected {1}' -f $v.State, $v.Expected))
}

$overall = New-XlsxCell -Value 'PASS' -Style 'pass'
if ($caseFail -gt 0) { $overall = New-XlsxCell -Value 'FAIL' -Style 'fail' }
elseif ($casePass -eq 0) { $overall = New-XlsxCell -Value 'NOT RUN' -Style 'warn' }

function Get-Meta { param([string]$Name)
    if ($metaObj) { return [string](Get-RowValue $metaObj $Name) }
    return ''
}
$runRows = @(
    , @('RunId', $thisRunId)
    , @('Result', $overall)
    , @('ReportGeneratedUtc', (Get-UtcTimestamp))
    , @('JournalCollectedUtc', (Get-Meta 'CollectedUtc'))
    , @('', '')
    , @('Queue manager', (Get-Meta 'QueueManager'))
    , @('MQ host(port)', (Get-Meta 'MqHost'))
    , @('Channel', (Get-Meta 'Channel'))
    , @('Default queue', (Get-Meta 'DefaultQueue'))
    , @('Queues in play', (Get-Meta 'Queues'))
    , @('Database', (Get-Meta 'DbTarget'))
    , @('', '')
    , @('Scenarios', $scenarioCount)
    , @('Test cases', $caseGroups.Count)
    , @('Test cases passed', (New-XlsxCell -Value $casePass -Style $(if ($casePass -gt 0) { 'pass' } else { 'default' })))
    , @('Test cases failed', (New-XlsxCell -Value $caseFail -Style $(if ($caseFail -gt 0) { 'fail' } else { 'default' })))
    , @('Test cases not run', (New-XlsxCell -Value $caseNotRun -Style $(if ($caseNotRun -gt 0) { 'warn' } else { 'default' })))
    , @('Status changed after MODIFY', (New-XlsxCell -Value $changedAfterModify -Style $(if ($changedAfterModify -gt 0) { 'warn' } else { 'default' })))
)

# Per-status breakdown. A run is a matrix of scenarios x statuses, so a single
# pass/fail total hides the thing you most want to see: which STATUS is
# failing. Ordered by the transition map, not alphabetically.
$runRows += , @('', '')
$runRows += , @('Per status', 'passed / failed / not run')
$statusOrder = @(Get-HarnessOperationalStatuses)
foreach ($k in @($statusTally.Keys)) { if ($statusOrder -notcontains $k) { $statusOrder += $k } }
foreach ($k in $statusOrder) {
    if (-not $statusTally.ContainsKey($k)) { continue }
    $t = $statusTally[$k]
    $style = 'pass'
    if ($t.Fail -gt 0) { $style = 'fail' } elseif ($t.Pass -eq 0) { $style = 'warn' }
    $runRows += , @($k, (New-XlsxCell -Value ('{0} / {1} / {2}' -f $t.Pass, $t.Fail, $t.NotRun) -Style $style))
}

$runRows += @(
    , @('', '')
    , @('Messages', $cases.Count)
    , @('PayloadProofFailures', (New-XlsxCell -Value $proofFailed -Style $(if ($proofFailed -gt 0) { 'fail' } else { 'default' })))
    , @('SentOk', $sentOk)
    , @('SendFailures', (New-XlsxCell -Value $sendFailed -Style $(if ($sendFailed -gt 0) { 'fail' } else { 'default' })))
    , @('StatusPushes', $statuses.Count)
    , @('StatusFailures', (New-XlsxCell -Value $statusFailed -Style $(if ($statusFailed -gt 0) { 'fail' } else { 'default' })))
    , @('VerifyRows', $verifies.Count)
    , @('VerifyFailures', (New-XlsxCell -Value $verifyFailed -Style $(if ($verifyFailed -gt 0) { 'fail' } else { 'default' })))
)

$msgHeader = @('Seq', 'ScenarioId', 'Name', 'MsgType', 'QueueLabel', 'Queue', 'LegacyShipNum', 'File',
               'ProofResult', 'SendStatus', 'MqMessageId', 'SentUtc', 'SendError', 'ExpectedStatus', 'AppliedFields', 'Sha256')
$msgRows = @()
foreach ($c in $cases) {
    $proofCell = [string]$c.ProofResult
    if ($proofCell -eq 'PASS') { $proofCell = New-XlsxCell -Value 'PASS' -Style 'pass' }
    elseif ($proofCell) { $proofCell = New-XlsxCell -Value $proofCell -Style 'fail' }
    $sendCell = [string]$c.SendStatus
    if ($sendCell -eq 'OK') { $sendCell = New-XlsxCell -Value 'OK' -Style 'pass' }
    elseif ($sendCell) { $sendCell = New-XlsxCell -Value $sendCell -Style 'fail' }
    $msgRows += , @([int]$c.Seq, $c.ScenarioId, (Get-RowValue $c 'Name'), $c.MsgType, $c.QueueLabel, $c.Queue,
                    $c.LegacyShipNum, $c.File, $proofCell, $sendCell, $c.MqMessageId, $c.SentUtc,
                    (Get-RowValue $c 'SendError'), (Get-RowValue $c 'ExpectedStatus'), $c.AppliedFields, $c.Sha256)
}

# LA vs WM side by side - the comparison is the project's actual deliverable.
$cmpHeader = @('ScenarioId', 'Name', 'MsgType', 'LA_ShipNum', 'LA_SendStatus', 'WM_ShipNum', 'WM_SendStatus')
$cmpRows = @()
$cmpSeen = @{}
foreach ($c in $cases) {
    $k = $c.ScenarioId + '|' + $c.MsgType
    if ($cmpSeen.ContainsKey($k)) { continue }
    $cmpSeen[$k] = $true
    $la = @($cases | Where-Object { $_.ScenarioId -eq $c.ScenarioId -and $_.MsgType -eq $c.MsgType -and $_.QueueLabel -eq 'LA' })
    $wm = @($cases | Where-Object { $_.ScenarioId -eq $c.ScenarioId -and $_.MsgType -eq $c.MsgType -and $_.QueueLabel -eq 'WM' })
    $laShip = ''; $laStat = ''; $wmShip = ''; $wmStat = ''
    if ($la.Count -gt 0) { $laShip = $la[0].LegacyShipNum; $laStat = $la[0].SendStatus }
    if ($wm.Count -gt 0) { $wmShip = $wm[0].LegacyShipNum; $wmStat = $wm[0].SendStatus }
    $cmpRows += , @($c.ScenarioId, (Get-RowValue $c 'Name'), $c.MsgType, $laShip, $laStat, $wmShip, $wmStat)
}

$verHeader = @('Mode', 'Id', 'Role', 'State', 'Expected', 'Ok')
$verRows = @()
foreach ($v in $verifies) { $verRows += , @($v.Mode, $v.Id, $v.Role, $v.State, $v.Expected, $v.Ok) }

# ---------------------------------------------------------------- write
$repDir = $ReportDir
if (-not $repDir) {
    $repDir = 'reports'
    $rp = $cfg.PSObject.Properties['reporting']
    if ($rp -and $rp.Value -and $rp.Value.PSObject.Properties['dir'] -and $rp.Value.dir) { $repDir = [string]$rp.Value.dir }
    $repDir = Resolve-HarnessPath -HarnessRoot $PSScriptRoot -Path $repDir
}
if (-not (Test-Path $repDir)) { New-Item -ItemType Directory -Force -Path $repDir | Out-Null }
$stamp = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss')
$xlsxPath = Join-Path $repDir ("report-{0}-{1}.xlsx" -f $thisRunId, $stamp)

$sheets = @(
    @{ Name = 'Summary';      Header = @('Item', 'Value'); Rows = $runRows }
    @{ Name = 'Results';      Header = $resultHeader;      Rows = $resultRows; AutoFilter = $true }
    @{ Name = 'Errors';       Header = $errHeader;         Rows = $errRows;    AutoFilter = $true }
    @{ Name = 'Messages';     Header = $msgHeader;         Rows = $msgRows;    AutoFilter = $true }
)
# The Comparison sheet only means anything when BOTH the LA and WM sides are
# in the run. The registry currently targets WM only, so including it would
# produce a page of blank LA columns that reads as missing data rather than as
# "not applicable". It comes back on its own the moment a BOTH run happens.
# Since 2026-09-13 there is a third side (ASB), so "more than one side" is no
# longer the same thing as "LA and WM": a WM + ASB run gets no sheet either.
$sidesInRun = @($cases | ForEach-Object { [string]$_.QueueLabel } | Where-Object { $_ } | Sort-Object -Unique)
$hasComparison = (($sidesInRun -contains 'LA') -and ($sidesInRun -contains 'WM'))
if ($hasComparison) {
    $sheets += @{ Name = 'Comparison'; Header = $cmpHeader; Rows = $cmpRows; AutoFilter = $true }
}
$sheets += @{ Name = 'Verification'; Header = $verHeader; Rows = $verRows; AutoFilter = $true }
$null = New-XlsxWorkbook -Path $xlsxPath -Sheets $sheets

Write-Host "  workbook : $xlsxPath" -ForegroundColor Cyan
$cmpNote = "Comparison ($($cmpRows.Count)), "
if (-not $hasComparison) { $cmpNote = '' }
Write-Host ("  sheets   : Summary, Results ({0}), Errors ({1}), Messages ({2}), {3}Verification ({4})" -f `
    $resultRows.Count, $errRows.Count, $msgRows.Count, $cmpNote, $verRows.Count) -ForegroundColor DarkGray
if (-not $hasComparison) {
    Write-Host ("  note     : queue side(s) $($sidesInRun -join ', ') - no LA-vs-WM Comparison sheet (needs both LA and WM in the run)") -ForegroundColor DarkGray
}
$passColour = 'Green'; if ($caseFail -gt 0) { $passColour = 'Red' }
Write-Host ("  cases    : {0} passed, {1} failed, {2} not run" -f $casePass, $caseFail, $caseNotRun) -ForegroundColor $passColour
Write-Host ''
