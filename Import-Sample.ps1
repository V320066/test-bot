<#
    Import-Sample.ps1

    Extracts the fixed-width record from a real payload and installs it as
    the baseline (templates/record-baseline.txt, or -Kind Add for
    templates/record-baseline-add.txt).

    The record is pulled with a REGEX against the raw file text - never an
    XML parser, because parsers may normalise whitespace and line endings in
    element text, and the whitespace between fields is data. XML entities
    (&amp; &lt; &gt;) are unescaped, nothing else is touched.

    The previous baseline (if any) is kept next to the new one as
    record-baseline*.txt.bak-<UTCstamp>.

    Examples
      .\Import-Sample.ps1 -SamplePath .\samples\48375093_MODIFY.xml
      .\Import-Sample.ps1 -SamplePath .\samples\48375093_ADD.xml -Kind Add
      .\Import-Sample.ps1 -SamplePath any.xml -NoWrite    # inspect only
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $SamplePath,
    [ValidateSet('Auto', 'Add', 'Modify')]
    [string] $Kind = 'Auto',
    [string] $TemplatesDir = '',
    [string] $OutPath = '',
    [switch] $NoWrite
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $TemplatesDir) { $TemplatesDir = Join-Path $PSScriptRoot 'templates' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

if (-not (Test-Path $SamplePath)) { throw "sample not found: $SamplePath" }
# STRICT UTF-8: the default lenient decoder would silently replace mis-encoded
# bytes (e.g. a Windows-1252 sample) with U+FFFD - and that corruption would
# become the baseline of every future payload. Fail loudly instead.
try {
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $text = [System.IO.File]::ReadAllText($SamplePath, $strictUtf8)
} catch [System.Text.DecoderFallbackException] {
    throw "$SamplePath is not valid UTF-8. Re-export the sample as UTF-8 (no BOM) - importing it as-is would silently corrupt the baseline."
}

$action = ''
try { $action = Get-PayloadAction -PayloadText $text } catch { }

if ($Kind -eq 'Auto') {
    if ($action.Trim() -eq 'ADD') { $Kind = 'Add' }
    elseif ($action.Trim() -eq 'MODIFY') { $Kind = 'Modify' }
    else { throw "could not detect ADD/MODIFY from the sample's <Action> ('$action') - pass -Kind explicitly" }
}

$record = Get-PayloadRecord -PayloadText $text

if (-not $OutPath) {
    $name = 'record-baseline.txt'
    if ($Kind -eq 'Add') { $name = 'record-baseline-add.txt' }
    $OutPath = Join-Path $TemplatesDir $name
}

Write-Host ''
Write-Host "Import-Sample  $SamplePath" -ForegroundColor White
Write-Host "  action : [$action]" -ForegroundColor DarkGray
Write-Host "  kind   : $Kind" -ForegroundColor DarkGray
Write-Host "  record : $($record.Length) chars" -ForegroundColor DarkGray
Write-Host "  head   : [$($record.Substring(0, [Math]::Min(60, $record.Length)))]" -ForegroundColor DarkGray

# Sanity peeks at the confirmed offsets, so a wrong extraction is obvious now
# rather than after a send.
if ($record.Length -ge 25) {
    $a = $record.Substring(1, 8); $b = $record.Substring(17, 8)
    Write-Host "  ship   : SHIP_NUM_A=[$a]  SHIP_NUM_B=[$b]$(if ($a -cne $b) { '  <-- MISMATCH, check the sample' })" -ForegroundColor DarkGray
}
if ($record.Length -ge 34) {
    Write-Host "  origin : [$($record.Substring(26, 4))] / [$($record.Substring(30, 4))]" -ForegroundColor DarkGray
}

if ($NoWrite) {
    Write-Host ''
    Write-Host '-NoWrite: nothing written.' -ForegroundColor Yellow
    Write-Host ''
    return
}

if (Test-Path $OutPath) {
    $bak = "$OutPath.bak-$([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
    Copy-Item -Path $OutPath -Destination $bak -Force
    Write-Host "  backup : previous baseline kept as $bak" -ForegroundColor Yellow
}

$dirName = Split-Path $OutPath -Parent
if ($dirName -and -not (Test-Path $dirName)) { New-Item -ItemType Directory -Force -Path $dirName | Out-Null }
Write-PayloadFile -Path $OutPath -Content $record

Write-Host ''
Write-Host "Baseline written: $OutPath ($($record.Length) chars, UTF-8 no BOM, no trailing newline)" -ForegroundColor Green
Write-Host 'Check the field map against it:  .\Show-Record.ps1' -ForegroundColor White
Write-Host ''
