<#
    Validate-RawPayloads.ps1

    Task-3 validation pass over payloads/raw/: every single-message payload
    (and, separately, the multi-message exports they were split from) is read
    as RAW BYTES and reported on:

      - Action and <Data> record length (XML-unescaped, i.e. real record chars)
      - record lengths that differ from the majority FOR THAT ACTION
      - tab characters anywhere in the file
      - line-ending style, and files that differ from the majority
      - encoding (ASCII / UTF-8 / non-UTF-8) and BOMs, vs the majority

    READ-ONLY: this script never writes into payloads/raw/. The CSV report
    lands next to raw/ (payloads/raw-validation.csv - gitignored with the rest,
    it contains real shipment numbers). Nothing is fixed here - anomalies are
    for the owner to rule on.

    PowerShell 5.1 compatible. All reads are [IO.File]::ReadAllBytes - no
    text-mode newline handling can ever touch a payload.
#>
[CmdletBinding()]
param(
    [string] $RawDir = '',
    [string] $ReportCsv = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is not available in param defaults under 5.1 -File invocation.
$harnessRoot = Split-Path $PSScriptRoot -Parent
if (-not $RawDir)    { $RawDir    = Join-Path $harnessRoot 'payloads/raw' }
if (-not $ReportCsv) { $ReportCsv = Join-Path $harnessRoot 'payloads/raw-validation.csv' }

if (-not (Test-Path $RawDir)) { throw "raw payload directory not found: $RawDir" }

function Get-FileFacts {
    # All byte-level: BOM, tabs, line-ending census, encoding class, and the
    # envelope facts (Action, unescaped <Data> record length).
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)

    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)

    $tabs = 0; $crlf = 0; $lf = 0; $cr = 0; $highBytes = 0
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $b = $bytes[$i]
        if ($b -eq 0x09) { $tabs++ }
        elseif ($b -eq 0x0D) {
            if (($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 0x0A) { $crlf++; $i++ } else { $cr++ }
        }
        elseif ($b -eq 0x0A) { $lf++ }
        elseif ($b -ge 0x80) { $highBytes++ }
    }

    $eol = 'NONE'
    $kinds = 0
    if ($crlf -gt 0) { $kinds++ }
    if ($lf -gt 0)   { $kinds++ }
    if ($cr -gt 0)   { $kinds++ }
    if ($kinds -gt 1)     { $eol = 'MIXED' }
    elseif ($crlf -gt 0)  { $eol = 'CRLF' }
    elseif ($lf -gt 0)    { $eol = 'LF' }
    elseif ($cr -gt 0)    { $eol = 'CR' }

    # Encoding class: strict UTF-8 decode of the raw bytes. ASCII when no
    # high bytes; invalid UTF-8 is flagged, never silently replaced.
    $enc = 'ASCII'
    if ($hasBom) { $enc = 'UTF-8 BOM' }
    elseif ($highBytes -gt 0) {
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        try { $null = $strict.GetString($bytes); $enc = 'UTF-8' } catch { $enc = 'NOT-UTF8' }
    }

    # Envelope facts from a lenient-enough decode (BOM-skipping is fine here -
    # the report already carries the BOM flag; nothing is written back).
    $text = ([System.Text.Encoding]::UTF8).GetString($bytes)
    $action = ''
    $m = [regex]::Match($text, '(?s)<Action>(.*?)</Action>')
    if ($m.Success) { $action = $m.Groups[1].Value }
    $recLen = -1
    $m = [regex]::Match($text, '(?s)<Data>(.*?)</Data>')
    if ($m.Success) {
        # Unescape the same minimal set the harness uses, so the length is the
        # REAL record length, comparable to the 3341-char baseline.
        $recLen = $m.Groups[1].Value.Replace('&lt;','<').Replace('&gt;','>').Replace('&amp;','&').Length
    }

    return [pscustomobject]@{
        File      = (Split-Path $Path -Leaf)
        Action    = $action.Trim()
        RecordLen = $recLen
        Tabs      = $tabs
        Eol       = $eol
        Encoding  = $enc
        Bom       = $hasBom
        Bytes     = $bytes.Length
    }
}

function Get-Majority {
    # Most common value in a list (ties broken by count then name - stable).
    param([object[]]$Values)
    $groups = @($Values | Group-Object | Sort-Object Count, Name -Descending)
    if ($groups.Count -eq 0) { return $null }
    return $groups[0].Name
}

$payloads = @(Get-ChildItem -Path $RawDir -File -Filter '*.xml' | Sort-Object Name | ForEach-Object { Get-FileFacts -Path $_.FullName })
if ($payloads.Count -eq 0) { throw "no .xml payloads in $RawDir - split the exports first (tools/Split-Samples.ps1)" }

$exportsDir = Join-Path $RawDir 'exports'
$exports = @()
if (Test-Path $exportsDir) {
    $exports = @(Get-ChildItem -Path $exportsDir -File | Sort-Object Name | ForEach-Object { Get-FileFacts -Path $_.FullName })
}

# ---------------------------------------------------------------- majorities
$majLenByAction = @{}
foreach ($a in @($payloads | ForEach-Object { $_.Action } | Sort-Object -Unique)) {
    $majLenByAction[$a] = [int](Get-Majority -Values @($payloads | Where-Object { $_.Action -eq $a } | ForEach-Object { $_.RecordLen }))
}
$majEolPayloads = Get-Majority -Values @($payloads | ForEach-Object { $_.Eol })
$majEolExports  = ''
if ($exports.Count -gt 0) { $majEolExports = Get-Majority -Values @($exports | ForEach-Object { $_.Eol }) }
$majEnc = Get-Majority -Values @(@($payloads) + @($exports) | ForEach-Object { $_.Encoding })

# ---------------------------------------------------------------- anomalies
$anomalies = @()
foreach ($p in $payloads) {
    if ($p.RecordLen -ne $majLenByAction[$p.Action]) { $anomalies += "$($p.File): record length $($p.RecordLen) differs from the $($p.Action) majority ($($majLenByAction[$p.Action]))" }
    if ($p.Tabs -gt 0)                               { $anomalies += "$($p.File): contains $($p.Tabs) tab character(s)" }
    if ($p.Eol -ne $majEolPayloads)                  { $anomalies += "$($p.File): line endings $($p.Eol) differ from the payload majority ($majEolPayloads)" }
    if ($p.Encoding -ne $majEnc)                     { $anomalies += "$($p.File): encoding $($p.Encoding) differs from the majority ($majEnc)" }
    if ($p.Bom)                                      { $anomalies += "$($p.File): carries a BOM" }
}
foreach ($p in $exports) {
    if ($p.Tabs -gt 0)                { $anomalies += "exports/$($p.File): contains $($p.Tabs) tab character(s)" }
    if ($p.Eol -ne $majEolExports)    { $anomalies += "exports/$($p.File): line endings $($p.Eol) differ from the export majority ($majEolExports)" }
    if ($p.Encoding -ne $majEnc)      { $anomalies += "exports/$($p.File): encoding $($p.Encoding) differs from the majority ($majEnc)" }
    if ($p.Bom)                       { $anomalies += "exports/$($p.File): carries a BOM" }
}

# ---------------------------------------------------------------- output
Write-Host ''
Write-Host "Validate-RawPayloads  $($payloads.Count) payload(s), $($exports.Count) export(s)" -ForegroundColor White
$payloads | Format-Table File, Action, RecordLen, Tabs, Eol, Encoding, Bom -AutoSize | Out-Host
if ($exports.Count -gt 0) {
    Write-Host 'Source exports (audit trail, multi-message):' -ForegroundColor Cyan
    $exports | Format-Table File, Tabs, Eol, Encoding, Bom, Bytes -AutoSize | Out-Host
}

Write-Host 'Majorities:' -ForegroundColor Cyan
foreach ($a in $majLenByAction.Keys | Sort-Object) { Write-Host ("  record length {0,-7}: {1}" -f $a, $majLenByAction[$a]) }
Write-Host "  payload line endings : $majEolPayloads"
if ($exports.Count -gt 0) { Write-Host "  export line endings  : $majEolExports" }
Write-Host "  encoding             : $majEnc"

Write-Host ''
if ($anomalies.Count -eq 0) {
    Write-Host 'No anomalies.' -ForegroundColor Green
} else {
    Write-Host "$($anomalies.Count) anomal$(if ($anomalies.Count -eq 1) { 'y' } else { 'ies' }):" -ForegroundColor Yellow
    foreach ($x in $anomalies) { Write-Host "  $x" -ForegroundColor Yellow }
}

@($payloads) + @($exports) | Export-Csv -Path $ReportCsv -NoTypeInformation -Encoding ASCII
Write-Host ''
Write-Host "Report CSV: $ReportCsv" -ForegroundColor DarkGray
