<#
    Build-Embed.ps1  - (re)compile the Java 6 classes and splice them into the
    one-file installers. Run this on a machine with a JDK, NOT on the AVD.

    Needs javac able to emit -target 1.6, i.e. JDK 8 through 11. JDK 12+
    removed target 6 and will fail here with a clear error - install a
    Temurin/Zulu 8 alongside and pass -Javac.

    What it does:
      1. javac -source 1.6 -target 1.6 MqPut.java DbCheck.java DbQuery.java -> build/
         (DbQuery is built to prove it is Java 6 but is NOT embedded anywhere:
         the harness source-launches java/DbQuery.java at run time)
      2. verifies both class files are CAFEBABE major version 50
      3. base64-encodes them between the ===EMBEDDED-CLASS=== markers of
         java\Bootstrap-AVD.ps1 and ..\Install-DbCheck.ps1
      4. decodes them back OUT of the scripts and byte-compares against the
         compiled originals, so a splice error is impossible to miss

    Alternatively -FromClasses skips compiling and embeds existing .class
    files (e.g. taken from an AVD where the proven-working ones live).
#>
[CmdletBinding()]
param(
    [string] $Javac = 'javac',
    [switch] $FromClasses,
    [string] $BuildDir = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $BuildDir) { $BuildDir = Join-Path $PSScriptRoot 'build' }

function Invoke-NativeHere {
    param([string]$Exe, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2>&1 | ForEach-Object { $_.ToString() }
        return [pscustomobject]@{ Output = @($out); ExitCode = $LASTEXITCODE }
    }
    finally { $ErrorActionPreference = $prev }
}

function Assert-Java6Class {
    param([string]$Path)
    $b = [System.IO.File]::ReadAllBytes($Path)
    if ($b.Length -lt 8 -or $b[0] -ne 0xCA -or $b[1] -ne 0xFE -or $b[2] -ne 0xBA -or $b[3] -ne 0xBE) {
        throw "$Path is not a class file"
    }
    $major = ($b[6] * 256) + $b[7]
    if ($major -ne 50) { throw "$Path is class file major version $major, not 50 (Java 6) - wrong javac?" }
    return $b
}

function Set-EmbeddedClass {
    param([string]$ScriptPath, [byte[]]$ClassBytes)
    $b64 = [Convert]::ToBase64String($ClassBytes)
    # wrap at 76 columns for readability
    $lines = @()
    for ($i = 0; $i -lt $b64.Length; $i += 76) {
        $lines += $b64.Substring($i, [Math]::Min(76, $b64.Length - $i))
    }
    $text = [System.IO.File]::ReadAllText($ScriptPath)
    $pattern = "(?s)(# ===EMBEDDED-CLASS-BEGIN===.*?\r?\n\`$EmbeddedClassBase64 = @')\r?\n.*?\r?\n('@\r?\n# ===EMBEDDED-CLASS-END===)"
    if ($text -notmatch $pattern) { throw "$ScriptPath has no EMBEDDED-CLASS markers" }
    $replacement = '${1}' + "`n" + ($lines -join "`n") + "`n" + '${2}'
    $new = [regex]::Replace($text, $pattern, $replacement)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ScriptPath, $new, $utf8)

    # Round-trip proof: decode it back out and byte-compare.
    $again = [System.IO.File]::ReadAllText($ScriptPath)
    $m = [regex]::Match($again, "(?s)\`$EmbeddedClassBase64 = @'\r?\n(.*?)\r?\n'@")
    if (-not $m.Success) { throw "$ScriptPath - could not re-read the embedded blob" }
    $roundTrip = [Convert]::FromBase64String(($m.Groups[1].Value -replace '\s', ''))
    if ($roundTrip.Length -ne $ClassBytes.Length) { throw "$ScriptPath round-trip length mismatch" }
    for ($i = 0; $i -lt $roundTrip.Length; $i++) {
        if ($roundTrip[$i] -ne $ClassBytes[$i]) { throw "$ScriptPath round-trip byte mismatch at $i" }
    }
    Write-Host "  embedded $($ClassBytes.Length) bytes into $ScriptPath (round-trip verified)" -ForegroundColor Green
}

if (-not $FromClasses) {
    $r = Invoke-NativeHere -Exe $Javac -Arguments @('-version')
    if ($r.ExitCode -ne 0) { throw "javac not runnable ('$Javac'): $($r.Output -join ' ')" }
    Write-Host "javac: $($r.Output -join ' ')" -ForegroundColor Gray

    if (-not (Test-Path $BuildDir)) { New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null }
    $r = Invoke-NativeHere -Exe $Javac -Arguments @(
            '-source', '1.6', '-target', '1.6', '-d', $BuildDir,
            (Join-Path $PSScriptRoot 'MqPut.java'), (Join-Path $PSScriptRoot 'DbCheck.java'),
            (Join-Path $PSScriptRoot 'DbQuery.java'))
    if ($r.ExitCode -ne 0) {
        $msg = $r.Output -join "`n"
        if ($msg -match 'no longer supported') {
            throw "This javac cannot target Java 6. Use JDK 8-11 (e.g. Temurin 8) and pass -Javac <path>.`n$msg"
        }
        throw "javac failed:`n$msg"
    }
}

$mqPut   = Assert-Java6Class -Path (Join-Path $BuildDir 'MqPut.class')
$dbCheck = Assert-Java6Class -Path (Join-Path $BuildDir 'DbCheck.class')
# DbQuery is compiled and checked here too, but has NO installer: at run time
# the harness source-launches java/DbQuery.java under SQL Developer's Java 17
# (which carries jdk.compiler), and only uses java/classes/DbQuery.class if
# someone has copied one there. Building it here keeps the Java 6 promise
# honest - a construct the source lint misses would fail right here.
if (Test-Path (Join-Path $BuildDir 'DbQuery.class')) {
    [void](Assert-Java6Class -Path (Join-Path $BuildDir 'DbQuery.class'))
    Write-Host 'all three classes are CAFEBABE major version 50 (Java 6)' -ForegroundColor Gray
} else {
    Write-Host 'both classes are CAFEBABE major version 50 (Java 6)' -ForegroundColor Gray
}

Set-EmbeddedClass -ScriptPath (Join-Path $PSScriptRoot 'Bootstrap-AVD.ps1') -ClassBytes $mqPut
Set-EmbeddedClass -ScriptPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Install-DbCheck.ps1') -ClassBytes $dbCheck

Write-Host ''
Write-Host 'Installers updated. Copy them to the AVD and run them there.' -ForegroundColor Cyan
