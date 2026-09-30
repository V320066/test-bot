<#
    Test-Payload.ps1

    PROVES each generated payload differs from the baseline only at intended
    offsets, rather than trusting the generator code. Run it between
    Generate-Payloads and Send-Payloads - Send-Payloads refuses to run
    without the proof this script writes. NEVER weaken it.

    Per payload it asserts:
      - raw bytes: no UTF-8 BOM, no trailing newline
      - the envelope carries the right Action for its MsgType
        ('ADD   ' six chars space-padded / 'MODIFY') and the configured
        SenderID / DestinationID
      - the record (extracted by REGEX from raw text, never an XML parser)
        has exactly the baseline's length
      - every byte that differs from the baseline falls inside a field named
        in the manifest's AppliedFields column
      - the shipment number fields carry the manifest's LegacyShipNum

    Writes out/<RunId>/verify-payloads.csv with a SHA-256 per payload;
    Send-Payloads re-hashes every file against it before sending, so a
    payload cannot change between proof and send.

    Examples
      .\Test-Payload.ps1                      # latest run under out/
      .\Test-Payload.ps1 -RunId run-20260730-101500
#>
[CmdletBinding()]
param(
    [string] $ConfigPath   = '',
    [string] $FieldMapPath = '',
    [string] $TemplatesDir = '',
    [string] $OutRoot      = '',
    [string] $RunId        = '',
    [string] $RunDir       = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $FieldMapPath) { $FieldMapPath = Join-Path $PSScriptRoot 'fieldmap.csv' }
if (-not $TemplatesDir) { $TemplatesDir = Join-Path $PSScriptRoot 'templates' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$cfg       = Import-HarnessConfig -Path $ConfigPath
$fieldMap  = Import-HarnessFieldMap -Path $FieldMapPath
$baselines = Read-BaselineRecords -TemplatesDir $TemplatesDir -Config $cfg
$dir       = Resolve-RunDir -OutRoot $OutRoot -RunId $RunId -RunDir $RunDir

$manifestPath = Join-Path $dir 'manifest.csv'
if (-not (Test-Path $manifestPath)) { throw "no manifest.csv in $dir - run Generate-Payloads.ps1 first" }
$manifest = @(Import-Csv -Path $manifestPath)
if ($manifest.Count -eq 0) { throw "manifest is empty: $manifestPath" }

Write-Host ''
Write-Host "Test-Payload  $dir  ($($manifest.Count) payloads)" -ForegroundColor White
Write-Host ''

$results = @()
$failCount = 0

foreach ($row in $manifest) {
    $file = [string]$row.File
    $path = Join-Path $dir $file
    $problems = @()
    $diffCount = -1
    $recLen = -1
    $sha = ''

    if (-not (Test-Path $path)) {
        $problems += 'payload file missing'
    } else {
        $sha = (Get-FileHash -Path $path -Algorithm SHA256).Hash

        # Raw byte discipline first - a BOM or trailing newline corrupts the payload.
        $problems += @(Test-PayloadFileBytes -Path $path)

        $text = [System.IO.File]::ReadAllText($path)

        # Envelope checks. The manifest's EnvelopeAction says which Action the
        # message must carry: ADD for an ADD, and ADD for a stop-add MODIFY
        # kind (stop_add_actions, 2026-09-14); MODIFY otherwise. A manifest
        # without the column (older runs) falls back to the message kind.
        $expectedAction = [string]$cfg.envelope.actionModify
        $envAction = (Get-RowValue $row 'EnvelopeAction').Trim().ToUpper()
        if ($envAction -eq '') { if ($row.MsgType -eq 'ADD') { $envAction = 'ADD' } else { $envAction = 'MODIFY' } }
        if ($envAction -eq 'ADD') { $expectedAction = [string]$cfg.envelope.actionAdd }
        $action = ''
        try { $action = Get-PayloadAction -PayloadText $text } catch { $problems += $_.Exception.Message }
        if ($action -cne $expectedAction) {
            $problems += "Action is [$action] but $($row.MsgType) requires [$expectedAction] (ADD must keep its three trailing spaces)"
        }
        if ($text.IndexOf("<SenderID>$($cfg.envelope.senderId)</SenderID>") -lt 0) { $problems += 'SenderID missing or wrong' }
        if ($text.IndexOf("<DestinationID>$($cfg.envelope.destinationId)</DestinationID>") -lt 0) { $problems += 'DestinationID missing or wrong' }

        # The record itself.
        $record = $null
        try { $record = Get-PayloadRecord -PayloadText $text } catch { $problems += $_.Exception.Message }
        if ($null -ne $record) {
            $recLen = $record.Length
            $baseline = $baselines.Modify
            if ($row.MsgType -eq 'ADD') { $baseline = $baselines.Add }

            $allowed = @(([string]$row.AppliedFields).Split(';') | Where-Object { $_ })
            $cmp = Compare-RecordToBaseline -Record $record -Baseline $baseline -FieldMap $fieldMap -AllowedFields $allowed
            if (-not $cmp.LengthOk) { $problems += $cmp.Violations }
            else {
                $diffCount = $cmp.DiffCount
                $problems += @($cmp.Violations)

                # The shipment number must be what the manifest says, in both slots.
                foreach ($fn in @('SHIP_NUM_A', 'SHIP_NUM_B')) {
                    $v = Get-RecordField -Record $record -FieldMap $fieldMap -Name $fn
                    if ($v -cne [string]$row.LegacyShipNum) {
                        $problems += "$fn is [$v] but manifest says [$($row.LegacyShipNum)]"
                    }
                }
            }
        }
    }

    $ok = ($problems.Count -eq 0)
    if (-not $ok) { $failCount++ }
    $results += [pscustomobject]@{
        File          = $file
        ScenarioId    = [string]$row.ScenarioId
        MsgType       = [string]$row.MsgType
        LegacyShipNum = [string]$row.LegacyShipNum
        RecordLength  = $recLen
        DiffCount     = $diffCount
        Sha256        = $sha
        Result        = $(if ($ok) { 'PASS' } else { 'FAIL' })
        Detail        = ($problems -join ' | ')
    }
    if ($ok) {
        Write-Host ("  PASS  {0}  ({1} byte(s) differ from baseline, all intended)" -f $file, $diffCount) -ForegroundColor Green
    } else {
        Write-Host ("  FAIL  {0}" -f $file) -ForegroundColor Red
        foreach ($pr in $problems) { Write-Host "        $pr" -ForegroundColor Red }
    }
}

# Orphan payloads (files in the run dir the manifest does not know) would never
# be sent, but their presence usually means a manifest/run mismatch - say so.
$known = @{}
foreach ($row in $manifest) { $known[[string]$row.File] = $true }
foreach ($f in @(Get-ChildItem -Path $dir -Filter '*.xml' -File)) {
    if (-not $known.ContainsKey($f.Name)) {
        Write-Host "  note: $($f.Name) is in the run dir but not in the manifest (will not be sent)" -ForegroundColor Yellow
    }
}

$proofPath = Join-Path $dir 'verify-payloads.csv'
$results | Export-Csv -Path $proofPath -NoTypeInformation -Encoding ASCII

Write-Host ''
if ($failCount -gt 0) {
    Write-Host "$failCount of $($results.Count) payloads FAILED - proof written to $proofPath" -ForegroundColor Red
    throw "Test-Payload: $failCount payload(s) failed verification. Do not send this run."
}
Write-Host "All $($results.Count) payloads verified - proof written to $proofPath" -ForegroundColor Green
Write-Host "Next:  .\Send-Payloads.ps1 -RunId $(Split-Path $dir -Leaf)" -ForegroundColor White
Write-Host ''
