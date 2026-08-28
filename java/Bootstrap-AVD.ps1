<#
    Bootstrap-AVD.ps1  - one-file installer for the MQ putter.

    The AVD has no compiler, so MqPut.class (compiled elsewhere with JDK 8 at
    -source 1.6 -target 1.6, class file major version 50 for the MQ Explorer
    IBM J9 Java 1.6 JRE) is embedded below as base64. This script decodes it
    into java\classes\, verifies the class file magic and version, and can
    sanity-check the MQ classpath.

    If a valid MqPut.class is already installed (e.g. the one that made the
    verified successful put), it is LEFT ALONE unless you pass -Force.

    Usage (on the AVD, PowerShell 5.1):
      .\Bootstrap-AVD.ps1                    # install / verify the class
      .\Bootstrap-AVD.ps1 -VerifyClasspath   # also check jars + JRE
      .\Bootstrap-AVD.ps1 -Force             # overwrite an existing class

    To refresh the embedded payload after editing MqPut.java, run
    Build-Embed.ps1 on a machine with JDK 8-11 (javac supporting -target 1.6).
#>
[CmdletBinding()]
param(
    [string] $ClassDir   = '',
    [string] $ConfigPath = '',
    [switch] $Force,
    [switch] $VerifyClasspath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ClassDir) { $ClassDir = Join-Path $PSScriptRoot 'classes' }
if (-not $ConfigPath) { $ConfigPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'config.json' }

# ===EMBEDDED-CLASS-BEGIN=== (managed by Build-Embed.ps1 - do not hand-edit)
$EmbeddedClassBase64 = @'
yv66vgAAADIA8AoAGQBpCQBqAGsIAGwKAG0AbgoAagBvCgAeAHAKAB8AcQgAcgoAFgBzCAB0CgAW
AHUKAHYAdwgAeAoAdgB5CAB6CAB7CgAXAHwIAH0IAH4IAH8IAIAHAIEHAIIKABYAgwcAhAoAhQCG
CACHCQAeAIgKABYAiQcAigcAiwoAHgCMCgCNAI4IAI8KABYAkAgAkQgAkggAkwgAlAcAlQgAlgoA
GQCXCACYCACZCgB2AJoIAJsIAJwJAGoAnQcAngoAMQBpCACfCgAxAKAKAB8AoQoAMQCiBwCjBwCk
CgA4AKUIAKYKADcAogcApwgAqAcAqQoAPgCqCgA+AKsHAKwIAK0KAEEAqgcArgoARACvCgBEALAI
ALEKAEQAsgcAswoASQBpCgAeALQKABcAtQoASQC2CgBJALcKAEkAogEADE9QRU5fT1BUSU9OUwEA
AUkBAA1Db25zdGFudFZhbHVlAwAAIBABAAY8aW5pdD4BAAMoKVYBAARDb2RlAQAPTGluZU51bWJl
clRhYmxlAQAEbWFpbgEAFihbTGphdmEvbGFuZy9TdHJpbmc7KVYBAA1TdGFja01hcFRhYmxlBwC4
BwCCBwCBBwCjAQAIcmVhZEZpbGUBABYoTGphdmEvbGFuZy9TdHJpbmc7KVtCBwCpBwCuAQAKRXhj
ZXB0aW9ucwEABXRvSGV4AQAWKFtCKUxqYXZhL2xhbmcvU3RyaW5nOwcAswEAClNvdXJjZUZpbGUB
AApNcVB1dC5qYXZhDABUAFUHALkMALoAuwEAUnVzYWdlOiBNcVB1dCA8cW1ncj4gPGhvc3Q+IDxw
b3J0PiA8Y2hhbm5lbD4gPGNjc2lkPiA8dXNlcnwtPiA8cXVldWU+IDxwYXlsb2FkRmlsZT4HALwM
AL0AvgwAvwDADADBAMIMAF8AYAEAGGNvbS5pYm0ubXEuTVFFbnZpcm9ubWVudAwAwwDEAQAIaG9z
dG5hbWUMAMUAxgcAxwwAyADJAQAEcG9ydAwAygDLAQAHY2hhbm5lbAEAAS0MAMwAzQEABnVzZXJJ
RAEACHBhc3N3b3JkAQAAAQAZY29tLmlibS5tcS5NUVF1ZXVlTWFuYWdlcgEAD2phdmEvbGFuZy9D
bGFzcwEAEGphdmEvbGFuZy9TdHJpbmcMAM4AzwEAEGphdmEvbGFuZy9PYmplY3QHANAMANEA0gEA
C2FjY2Vzc1F1ZXVlDADTANQMANUA1gEAEWphdmEvbGFuZy9JbnRlZ2VyAQAFTXFQdXQMAFQAwAcA
1wwA2ADZAQAUY29tLmlibS5tcS5NUU1lc3NhZ2UMANEA2gEADGNoYXJhY3RlclNldAEABmZvcm1h
dAEACE1RU1RSICAgAQAFd3JpdGUBAAJbQgEAHmNvbS5pYm0ubXEuTVFQdXRNZXNzYWdlT3B0aW9u
cwwA2wDcAQADcHV0AQAJbWVzc2FnZUlkDADdAN4BAAVjbG9zZQEACmRpc2Nvbm5lY3QMAN8AuwEA
F2phdmEvbGFuZy9TdHJpbmdCdWlsZGVyAQADT0sgDADgAOEMAGQAZQwA4gDjAQATamF2YS9sYW5n
L1Rocm93YWJsZQEAK2phdmEvbGFuZy9yZWZsZWN0L0ludm9jYXRpb25UYXJnZXRFeGNlcHRpb24M
AOQA5QEADk1xUHV0IEZBSUxFRDogAQAeamF2YS9sYW5nL05vQ2xhc3NEZWZGb3VuZEVycm9yAQCj
aGludDogaXMgY29ubmVjdG9yLmphciAoY29tLmlibS5tcS5ydW50aW1lLnRoaXJkcGFydHkgcGx1
Z2luLCBsaWIvKSBvbiB0aGUgY2xhc3NwYXRoPyBUaGUgY2xhc3NwYXRoIHJ1bGUgbXVzdCBtYXRj
aCBqYXIgUEFUSFMgY29udGFpbmluZyBjb20uaWJtLm1xLCBub3QgZmlsZW5hbWVzLgEADGphdmEv
aW8vRmlsZQwAVAC+DADmAOcBABNqYXZhL2xhbmcvRXhjZXB0aW9uAQAicGF5bG9hZCBmaWxlIGlz
IGVtcHR5IG9yIG1pc3Npbmc6IAEAF2phdmEvaW8vRmlsZUlucHV0U3RyZWFtDABUAOgMAOkA6gEA
F3VuZXhwZWN0ZWQgRU9GIHJlYWRpbmcgDACbAFUBABZqYXZhL2xhbmcvU3RyaW5nQnVmZmVyDADr
AOwMAOYA7QwA4ADuDADgAO8BABNbTGphdmEvbGFuZy9TdHJpbmc7AQAQamF2YS9sYW5nL1N5c3Rl
bQEAA2VycgEAFUxqYXZhL2lvL1ByaW50U3RyZWFtOwEAE2phdmEvaW8vUHJpbnRTdHJlYW0BAAdw
cmludGxuAQAVKExqYXZhL2xhbmcvU3RyaW5nOylWAQAEZXhpdAEABChJKVYBAAhwYXJzZUludAEA
FShMamF2YS9sYW5nL1N0cmluZzspSQEAB2Zvck5hbWUBACUoTGphdmEvbGFuZy9TdHJpbmc7KUxq
YXZhL2xhbmcvQ2xhc3M7AQAIZ2V0RmllbGQBAC0oTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL2xh
bmcvcmVmbGVjdC9GaWVsZDsBABdqYXZhL2xhbmcvcmVmbGVjdC9GaWVsZAEAA3NldAEAJyhMamF2
YS9sYW5nL09iamVjdDtMamF2YS9sYW5nL09iamVjdDspVgEABnNldEludAEAFihMamF2YS9sYW5n
L09iamVjdDtJKVYBAAZlcXVhbHMBABUoTGphdmEvbGFuZy9PYmplY3Q7KVoBAA5nZXRDb25zdHJ1
Y3RvcgEAMyhbTGphdmEvbGFuZy9DbGFzczspTGphdmEvbGFuZy9yZWZsZWN0L0NvbnN0cnVjdG9y
OwEAHWphdmEvbGFuZy9yZWZsZWN0L0NvbnN0cnVjdG9yAQALbmV3SW5zdGFuY2UBACcoW0xqYXZh
L2xhbmcvT2JqZWN0OylMamF2YS9sYW5nL09iamVjdDsBAARUWVBFAQARTGphdmEvbGFuZy9DbGFz
czsBAAlnZXRNZXRob2QBAEAoTGphdmEvbGFuZy9TdHJpbmc7W0xqYXZhL2xhbmcvQ2xhc3M7KUxq
YXZhL2xhbmcvcmVmbGVjdC9NZXRob2Q7AQAYamF2YS9sYW5nL3JlZmxlY3QvTWV0aG9kAQAGaW52
b2tlAQA5KExqYXZhL2xhbmcvT2JqZWN0O1tMamF2YS9sYW5nL09iamVjdDspTGphdmEvbGFuZy9P
YmplY3Q7AQAUKClMamF2YS9sYW5nL09iamVjdDsBAAhnZXRDbGFzcwEAEygpTGphdmEvbGFuZy9D
bGFzczsBAANnZXQBACYoTGphdmEvbGFuZy9PYmplY3Q7KUxqYXZhL2xhbmcvT2JqZWN0OwEAA291
dAEABmFwcGVuZAEALShMamF2YS9sYW5nL1N0cmluZzspTGphdmEvbGFuZy9TdHJpbmdCdWlsZGVy
OwEACHRvU3RyaW5nAQAUKClMamF2YS9sYW5nL1N0cmluZzsBABJnZXRUYXJnZXRFeGNlcHRpb24B
ABcoKUxqYXZhL2xhbmcvVGhyb3dhYmxlOwEABmxlbmd0aAEAAygpSgEAEShMamF2YS9pby9GaWxl
OylWAQAEcmVhZAEAByhbQklJKUkBAAt0b0hleFN0cmluZwEAFShJKUxqYXZhL2xhbmcvU3RyaW5n
OwEAAygpSQEAGyhDKUxqYXZhL2xhbmcvU3RyaW5nQnVmZmVyOwEALChMamF2YS9sYW5nL1N0cmlu
ZzspTGphdmEvbGFuZy9TdHJpbmdCdWZmZXI7ACEAHwAZAAAAAQAaAFAAUQABAFIAAAACAFMABAAB
AFQAVQABAFYAAAAdAAEAAQAAAAUqtwABsQAAAAEAVwAAAAYAAQAAAB8ACQBYAFkAAQBWAAADZwAI
ABgAAAIwKr4QCKIAD7IAAhIDtgAEBbgABSoDMkwqBDJNKgUyuAAGPioGMjoEKgcyuAAGNgUqCDI6
BioQBjI6ByoQBzI6CBkIuAAHOgkSCLgACToKGQoSCrYACwEstgAMGQoSDbYACwEdtgAOGQoSD7YA
CwEZBLYADBIQGQa2ABGaAB0ZChIStgALARkGtgAMGQoSE7YACwESFLYADBIVuAAJOgsZCwS9ABZZ
AxIXU7YAGAS9ABlZAytTtgAaOgwZCxIbBb0AFlkDEhdTWQSyABxTtgAdOg0ZDRkMBb0AGVkDGQdT
WQS7AB5ZESAQtwAgU7YAIToOEiK4AAk6DxkPtgAjOhAZDxIktgALGRAVBbYADhkPEiW2AAsZEBIm
tgAMGQ8SJwS9ABZZAxIoU7YAHToRGREZEAS9ABlZAxkJU7YAIVcSKbgACToSGRK2ACM6ExkOtgAq
EisFvQAWWQMZD1NZBBkSU7YAHToUGRQZDgW9ABlZAxkQU1kEGRNTtgAhVxkPEiy2AAsZELYALcAA
KMAAKDoVGQ62ACoSLgO9ABa2AB06FhkWGQ4DvQAZtgAhVxkLEi8DvQAWtgAdOhcZFxkMA70AGbYA
IVeyADC7ADFZtwAyEjO2ADQZFbgANbYANLYANrYABAO4AAWnAEpMK00rwQA4mQARK8AAOLYAOU4t
xgAFLU2yAAK7ADFZtwAyEjq2ADQstgA7tgA0tgA2tgAELMEAPJkAC7IAAhI9tgAEBbgABbEAAQAA
AeUB6AA3AAIAVwAAANYANQAAACYABwAnAA8AKAATACoAFwArABsALAAiAC0AJwAuAC8ALwA0ADAA
OgAxAEAAMwBHADUATgA2AFoANwBmADgAcwA5AH0AOgCKADsAlwA+AJ4APwC0AEAAuQBCANEARADw
AEcA9wBIAP4ASQEMAEoBGgBLASwATAE9AE4BRABPAUsAUQFlAFIBewBUAY8AVgGfAFcBqwBYAbgA
WQHEAFsB4QBcAeUAagHoAF0B6QBeAesAXwHyAGAB+gBhAf4AYgIAAGUCHABmAiMAZwIrAGkCLwBr
AFoAAABBAAYT/wCDAAsHAFsHAFwHAFwBBwBcAQcAXAcAXAcAXAcAKAcAXQAA/wFQAAEHAFsAAQcA
Xv0AFwcAXgcAXir5AAMACgBfAGAAAgBWAAABKwAFAAkAAACauwA+WSq3AD9MK7YAQEEgCZSdAB67
AEFZuwAxWbcAMhJCtgA0KrYANLYANrcAQ78giLwIOgS7AERZK7cARToFAzYGFQYZBL6iAD4ZBRkE
FQYZBL4VBmS2AEY2BxUHnAAeuwBBWbsAMVm3ADISR7YANCq2ADS2ADa3AEO/FQYVB2A2Bqf/wBkF
tgBIpwANOggZBbYASBkIvxkEsAACAD8AhQCNAAAAjQCPAI0AAAACAFcAAABKABIAAABuAAkAbwAO
AHAAFABxAC8AcwA1AHQAPwB2AEIAdwBKAHgAWwB5AGAAegB7AHwAggB9AIUAfwCKAIAAjQB/AJQA
gACXAIEAWgAAAB8ABv0ALwcAYQT+ABIHACgHAGIB/AA4AfkACUcHAF4JAGMAAAAEAAEAQQAKAGQA
ZQABAFYAAACXAAIABAAAAEIqxwAGEhSwuwBJWbcASkwDPRwqvqIAKSocMxEA/364AEtOLbYATASg
AAorEDC2AE1XKy22AE5XhAIBp//XK7YAT7AAAAACAFcAAAAqAAoAAACFAAQAhgAHAIgADwCJABcA
igAiAIsAKgCMADEAjgA3AIkAPQCQAFoAAAATAAQH/QAJBwBmAfwAHwcAXPkACwABAGcAAAACAGg=
'@
# ===EMBEDDED-CLASS-END===
$ClassFileName = 'MqPut.class'

function Test-ClassBytes {
    param([byte[]]$Bytes, [string]$Label)
    if ($Bytes.Length -lt 8) { throw "$Label is too small to be a class file" }
    if (-not ($Bytes[0] -eq 0xCA -and $Bytes[1] -eq 0xFE -and $Bytes[2] -eq 0xBA -and $Bytes[3] -eq 0xBE)) {
        throw "$Label does not start with the CAFEBABE class file magic"
    }
    $major = ($Bytes[6] * 256) + $Bytes[7]
    if ($major -ne 50) {
        throw "$Label is class file major version $major - the MQ Explorer JRE is Java 6 and needs major version 50. Recompile with: javac -source 1.6 -target 1.6"
    }
    return $major
}

Write-Host ''
Write-Host "Bootstrap-AVD  installing $ClassFileName" -ForegroundColor White

$target = Join-Path $ClassDir $ClassFileName
if ((Test-Path $target) -and -not $Force) {
    $existing = [System.IO.File]::ReadAllBytes($target)
    [void](Test-ClassBytes -Bytes $existing -Label "existing $target")
    Write-Host "  $target already installed and valid (major version 50). Use -Force to overwrite." -ForegroundColor Green
}
else {
    if ($EmbeddedClassBase64.Trim() -eq 'REPLACE_ME_BASE64') {
        throw "No class is embedded in this copy of the script. Run java\Build-Embed.ps1 on a machine with JDK 8-11, then bring the updated script over."
    }
    $bytes = [Convert]::FromBase64String(($EmbeddedClassBase64 -replace '\s', ''))
    [void](Test-ClassBytes -Bytes $bytes -Label 'embedded class')
    if (-not (Test-Path $ClassDir)) { New-Item -ItemType Directory -Force -Path $ClassDir | Out-Null }
    [System.IO.File]::WriteAllBytes($target, $bytes)
    Write-Host "  wrote $target ($($bytes.Length) bytes, class file major version 50 = Java 6)" -ForegroundColor Green
}

if ($VerifyClasspath) {
    Write-Host ''
    Write-Host 'Classpath check' -ForegroundColor White
    $cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
    $mqRoot = [string]$cfg.transportPaths.mqRoot
    if (-not (Test-Path $mqRoot)) { throw "transportPaths.mqRoot not found: $mqRoot" }

    # The rule: every .jar whose full PATH contains com.ibm.mq. Matching on
    # path, not filename, is what picks up connector.jar inside the
    # directory-form thirdparty plugin - it is REQUIRED (javax.resource).
    $jars = @(Get-ChildItem -Path $mqRoot -Recurse -Filter '*.jar' -ErrorAction SilentlyContinue |
              Where-Object { $_.FullName -like '*com.ibm.mq*' } |
              Select-Object -ExpandProperty FullName)
    Write-Host "  $($jars.Count) jar(s) match the com.ibm.mq path rule:" -ForegroundColor Gray
    foreach ($j in $jars) { Write-Host "    $j" -ForegroundColor DarkGray }
    $connector = @($jars | Where-Object { $_ -like '*connector.jar' })
    if ($connector.Count -eq 0) {
        Write-Host '  WARNING: connector.jar not found - the first put will die with NoClassDefFoundError (javax.resource).' -ForegroundColor Red
    } else {
        Write-Host "  connector.jar present: $($connector[0])" -ForegroundColor Green
    }

    # java -version writes to stderr on SUCCESS; drop to Continue for the call.
    $javaExe = [string]$cfg.transportPaths.javaExe
    if (Test-Path $javaExe) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $v = & $javaExe -version 2>&1 | ForEach-Object { $_.ToString() } }
        finally { $ErrorActionPreference = $prev }
        Write-Host "  JRE: $($v -join ' | ')" -ForegroundColor Gray
    } else {
        Write-Host "  WARNING: javaExe not found: $javaExe" -ForegroundColor Red
    }
}

Write-Host ''
Write-Host 'Done. Quick-Test.ps1 and Send-Payloads.ps1 can now put messages.' -ForegroundColor Cyan
Write-Host ''
