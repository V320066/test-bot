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
    [string]   $ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]   $OutRoot    = (Join-Path $PSScriptRoot 'out'),
    [string]   $RunId      = '',
    [string]   $RunDir     = '',
    [switch]   $DryRun,
    [switch]   $Resume,
    [string[]] $Only       = @()
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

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

# ---------------------------------------------------------------- classpath
$classpath = ''
if (-not $DryRun) {
    $classpath = Get-MqClasspath -Config $cfg -HarnessRoot $PSScriptRoot
}

# ---------------------------------------------------------------- send loop
Write-Host ''
$sent = 0; $skipped = 0; $failed = 0

foreach ($row in $manifest) {
    $key  = ('{0}|{1}|{2}|{3}' -f $row.ScenarioId, $row.MsgType, $row.Queue, $row.LegacyShipNum)
    $path = Join-Path $dir ([string]$row.File)
    $label = ('[{0,3}] {1,-8} {2}  ship {3} -> {4}' -f $row.Seq, $row.MsgType, $row.ScenarioId, $row.LegacyShipNum, $row.Queue)

    if ($alreadyOk.ContainsKey($key)) {
        Write-Host "$label  SKIP (already OK)" -ForegroundColor Cyan
        $skipped++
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
}

Write-Host ''
Write-Host ("Done: {0} sent, {1} skipped, {2} failed.  Run log: {3}" -f $sent, $skipped, $failed, $runlogPath) -ForegroundColor Cyan
if (-not $DryRun) {
    Write-Host "Next:  .\Verify-Ids.ps1 -Mode PostRun -RunId $thisRunId" -ForegroundColor White
}
Write-Host ''
if ($failed -gt 0) { throw "$failed message(s) failed - see $runlogPath" }
