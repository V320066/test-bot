<#
    Split-Samples.ps1

    The real payload exports arrive as .txt files holding SEVERAL messages
    back to back - an ADD, one or more MODIFYs, sometimes a DELETE. That is a
    trap for Import-Sample.ps1: Get-PayloadRecord takes the FIRST <Data> match,
    so pointing it at a multi-message file silently imports the ADD and leaves
    the MODIFY baseline untouched. Split first, import a single message second.

    Each <LegacyData>...</LegacyData> block is written out byte-for-byte as its
    own file - extracted with a REGEX against raw text, never an XML parser,
    for the usual reason: the whitespace inside <Data> is data. Files are
    UTF-8 no BOM. The source files are only ever read.

    Output name: <SOURCE>_<NN>_<ACTION>_<SHIPNUM>.xml

    Examples
      .\tools\Split-Samples.ps1 -SourceDir "$env:USERPROFILE\Desktop\Payloads"
      .\tools\Split-Samples.ps1 -SourceDir .\raw -OutDir .\samples
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $SourceDir,
    [string] $OutDir = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so this path defaults HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $OutDir) { $OutDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'samples' }

if (-not (Test-Path $SourceDir)) { throw "source directory not found: $SourceDir" }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

Write-Host ''
Write-Host "Split-Samples  $SourceDir -> $OutDir" -ForegroundColor White

$total = 0
$rows = @()
foreach ($f in (Get-ChildItem -Path $SourceDir -File | Sort-Object Name)) {
    # STRICT UTF-8, same reasoning as Import-Sample: a lenient decode would
    # turn mis-encoded bytes into U+FFFD and that corruption would ride all
    # the way into the baseline.
    try {
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        $text = [System.IO.File]::ReadAllText($f.FullName, $strict)
    } catch [System.Text.DecoderFallbackException] {
        throw "$($f.Name) is not valid UTF-8 - re-export it as UTF-8 (no BOM) rather than importing it as-is."
    }

    $msgs = [regex]::Matches($text, '(?s)<LegacyData>.*?</LegacyData>')
    if ($msgs.Count -eq 0) {
        Write-Host "  $($f.Name): no <LegacyData> blocks - skipped" -ForegroundColor Yellow
        continue
    }

    $i = 0
    foreach ($m in $msgs) {
        $i++
        $msg = $m.Value
        $action = [regex]::Match($msg, '(?s)<Action>(.*?)</Action>').Groups[1].Value
        $rec    = [regex]::Match($msg, '(?s)<Data>(.*?)</Data>').Groups[1].Value
        $ship = ''
        if ($rec.Length -ge 25) { $ship = $rec.Substring(1, 8) }

        $tag  = ($f.BaseName -replace '[^A-Za-z0-9]', '_')
        $name = '{0}_{1:d2}_{2}_{3}.xml' -f $tag, $i, $action.Trim(), $ship
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $OutDir $name), $msg, $utf8)

        $total++
        $rows += [pscustomobject]@{
            Source = $f.Name
            Action = $action
            Ship   = $ship
            RecLen = $rec.Length
            File   = $name
        }
    }
    Write-Host "  $($f.Name): $i message(s)" -ForegroundColor DarkGray
}

Write-Host ''
$rows | Format-Table -AutoSize
$lens = @($rows | ForEach-Object { $_.RecLen } | Sort-Object -Unique)
Write-Host "$total message(s) written. Distinct record lengths: $($lens -join ', ')" -ForegroundColor Green
if ($lens.Count -gt 1) {
    Write-Host 'WARNING: records are not all the same length - inspect before importing a baseline.' -ForegroundColor Red
}
Write-Host ''
Write-Host 'Next:  .\Import-Sample.ps1 -SamplePath <one of the MODIFY files above>' -ForegroundColor White
Write-Host ''
