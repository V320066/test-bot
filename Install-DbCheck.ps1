<#
    Install-DbCheck.ps1  - one-file installer for the JDBC shipment checker.

    Same pattern as java\Bootstrap-AVD.ps1: DbCheck.class (compiled elsewhere
    with JDK 8 at -source 1.6 -target 1.6, class file major version 50) is
    embedded below as base64 and decoded into java\classes\.

    DbCheck uses only java.sql, so the Oracle driver is needed at RUN time
    only: set database.oracleJdbcJar in config.json to SQL Developer's
    ojdbc*.jar. If that driver is ojdbc8 or newer it needs Java 8+, so also
    set database.javaExe to SQL Developer's own java.exe - the MQ Explorer
    JRE is only Java 6. With no driver configured the harness stays in
    offline SQL mode, which always works.

    Usage (on the AVD, PowerShell 5.1):
      .\Install-DbCheck.ps1
      .\Install-DbCheck.ps1 -Force
#>
[CmdletBinding()]
param(
    [string] $ClassDir = '',
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ClassDir) { $ClassDir = Join-Path $PSScriptRoot 'java/classes' }

# ===EMBEDDED-CLASS-BEGIN=== (managed by Build-Embed.ps1 - do not hand-edit)
$EmbeddedClassBase64 = @'
yv66vgAAADIAqgoAMgBJCQBKAEsIAEwKAE0ATgoASgBPBwBQBwBRCQBKAFIIAFMKAAcAVAoABgBV
CgAGAFYIAFcIAFgKAFkAWgcAWwoAXABdBwBeCgASAEkHAF8HAGAKABUASQgAYQoAFQBiCABjCABk
CABlCgAVAGYKABUAZwsAaABpCwBqAGsLAGoAbAsAbQBuCwBtAG8KAHAAcQoAEgByCwBtAHMLAGoA
cwoAEgB0CQBKAHUHAHYKACkASQgAdwoAKQB4CgApAGcIAHkLAGgAcwgAegoAEABnBwB7AQAFQ0hV
TksBAAFJAQANQ29uc3RhbnRWYWx1ZQMAAAOEAQAGPGluaXQ+AQADKClWAQAEQ29kZQEAD0xpbmVO
dW1iZXJUYWJsZQEABG1haW4BABYoW0xqYXZhL2xhbmcvU3RyaW5nOylWAQANU3RhY2tNYXBUYWJs
ZQcAfAcAfQcAfgcAUAcAWwcAXgcAYAcAfwcAgAEAClNvdXJjZUZpbGUBAAxEYkNoZWNrLmphdmEM
ADcAOAcAgQwAggCDAQBVdXNhZ2U6IERiQ2hlY2sgPGpkYmNVcmw+IDx1c2VyPiA8dGFibGU+IDxj
b2x1bW4+IDxpZD4gWzxpZD4gLi4uXSAgKHBhc3N3b3JkIG9uIHN0ZGluKQcAhAwAhQCGDACHAIgB
ABZqYXZhL2lvL0J1ZmZlcmVkUmVhZGVyAQAZamF2YS9pby9JbnB1dFN0cmVhbVJlYWRlcgwAiQCK
AQAFVVRGLTgMADcAiwwANwCMDACNAI4BAAABABhvcmFjbGUuamRiYy5PcmFjbGVEcml2ZXIHAI8M
AJAAkQEAE2phdmEvbGFuZy9UaHJvd2FibGUHAJIMAJMAlAEAEWphdmEvdXRpbC9IYXNoU2V0AQAH
RGJDaGVjawEAFmphdmEvbGFuZy9TdHJpbmdCdWZmZXIBAAdTRUxFQ1QgDACVAJYBAAYgRlJPTSAB
AAcgV0hFUkUgAQAFIElOICgMAJUAlwwAmACOBwB8DACZAJoHAH8MAJsAnAwAnQCeBwCADACfAKAM
AKEAogcAfgwAowCODACkAKUMAKYAOAwApwClDACoAIMBABdqYXZhL2xhbmcvU3RyaW5nQnVpbGRl
cgEACEZPVU5EICAgDACVAKkBAAhNSVNTSU5HIAEAEERiQ2hlY2sgRkFJTEVEOiABABBqYXZhL2xh
bmcvT2JqZWN0AQATamF2YS9zcWwvQ29ubmVjdGlvbgEAE1tMamF2YS9sYW5nL1N0cmluZzsBABBq
YXZhL2xhbmcvU3RyaW5nAQAaamF2YS9zcWwvUHJlcGFyZWRTdGF0ZW1lbnQBABJqYXZhL3NxbC9S
ZXN1bHRTZXQBABBqYXZhL2xhbmcvU3lzdGVtAQADZXJyAQAVTGphdmEvaW8vUHJpbnRTdHJlYW07
AQATamF2YS9pby9QcmludFN0cmVhbQEAB3ByaW50bG4BABUoTGphdmEvbGFuZy9TdHJpbmc7KVYB
AARleGl0AQAEKEkpVgEAAmluAQAVTGphdmEvaW8vSW5wdXRTdHJlYW07AQAqKExqYXZhL2lvL0lu
cHV0U3RyZWFtO0xqYXZhL2xhbmcvU3RyaW5nOylWAQATKExqYXZhL2lvL1JlYWRlcjspVgEACHJl
YWRMaW5lAQAUKClMamF2YS9sYW5nL1N0cmluZzsBAA9qYXZhL2xhbmcvQ2xhc3MBAAdmb3JOYW1l
AQAlKExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS9sYW5nL0NsYXNzOwEAFmphdmEvc3FsL0RyaXZl
ck1hbmFnZXIBAA1nZXRDb25uZWN0aW9uAQBNKExqYXZhL2xhbmcvU3RyaW5nO0xqYXZhL2xhbmcv
U3RyaW5nO0xqYXZhL2xhbmcvU3RyaW5nOylMamF2YS9zcWwvQ29ubmVjdGlvbjsBAAZhcHBlbmQB
ACwoTGphdmEvbGFuZy9TdHJpbmc7KUxqYXZhL2xhbmcvU3RyaW5nQnVmZmVyOwEAGyhDKUxqYXZh
L2xhbmcvU3RyaW5nQnVmZmVyOwEACHRvU3RyaW5nAQAQcHJlcGFyZVN0YXRlbWVudAEAMChMamF2
YS9sYW5nL1N0cmluZzspTGphdmEvc3FsL1ByZXBhcmVkU3RhdGVtZW50OwEACXNldFN0cmluZwEA
FihJTGphdmEvbGFuZy9TdHJpbmc7KVYBAAxleGVjdXRlUXVlcnkBABYoKUxqYXZhL3NxbC9SZXN1
bHRTZXQ7AQAEbmV4dAEAAygpWgEACWdldFN0cmluZwEAFShJKUxqYXZhL2xhbmcvU3RyaW5nOwEA
BHRyaW0BAANhZGQBABUoTGphdmEvbGFuZy9PYmplY3Q7KVoBAAVjbG9zZQEACGNvbnRhaW5zAQAD
b3V0AQAtKExqYXZhL2xhbmcvU3RyaW5nOylMamF2YS9sYW5nL1N0cmluZ0J1aWxkZXI7ACEAFAAy
AAAAAQAaADMANAABADUAAAACADYAAgABADcAOAABADkAAAAdAAEAAQAAAAUqtwABsQAAAAEAOgAA
AAYAAQAAABoACQA7ADwAAQA5AAAEkAAGABQAAAItAzwBTSq+CKIAD7IAAhIDtgAEBbgABSoDMk4q
BDI6BCoFMjoFKgYyOga7AAZZuwAHWbIACBIJtwAKtwALOgcZB7YADDoIGQjHAAcSDToIEg64AA9X
pwAFOgktGQQZCLgAEU27ABJZtwATOgkHNgoVCiq+ogEKFQoRA4RgNgsVCyq+pAAHKr42C7sAFVm3
ABY6DBkMEhe2ABgZBrYAGBIZtgAYGQW2ABgSGrYAGBkGtgAYEhu2ABhXFQo2DRUNFQuiACAVDRUK
pAALGQwQLLYAHFcZDBA/tgAcV4QNAaf/3xkMECm2ABxXLBkMtgAduQAeAgA6DRUKNg4VDhULogAb
GQ0VDhUKZARgKhUOMrkAHwMAhA4Bp//kGQ25ACABADoOGQ65ACEBAJkAIBkOBLkAIgIAOg8ZD8YA
DhkJGQ+2ACO2ACRXp//cGQ65ACUBAKcADzoQGQ65ACUBABkQvxkNuQAmAQCnAA86ERkNuQAmAQAZ
Eb/EhAAKA4Sn/vUHNgoVCiq+ogBQGQkqFQoytgAnmQAisgAouwApWbcAKhIrtgAsKhUKMrYALLYA
LbYABKcAH7IAKLsAKVm3ACoSLrYALCoVCjK2ACy2AC22AASECgGn/68sxgBULLkALwEApwBLTqcA
R06yAAK7AClZtwAqEjC2ACwttgAxtgAstgAttgAEBTwsxgAkLLkALwEApwAbTqcAFzoSLMYADiy5
AC8BAKcABToTGRK/G7gABbEADABOAFQAVwAQASABRwFRAAABUQFTAVEAAAD0AV0BZwAAAWcBaQFn
AAAB1wHdAeAAEAAEAdMB5AAQAgcCDQIQABAABAHTAhQAAAHkAgMCFAAAAhoCIAIjABACFAIWAhQA
AAACADoAAAEuAEsAAAAfAAIAIAAEACIACgAjABIAJAAWACYAGgAnAB8AKAAkACkAKQAuAD4ALwBF
ADAASgAxAE4ANgBUADgAVwA3AFkAOgBiADwAawA9AHUAPgB9AD8AhABAAIgAQgCRAEMAqQBEALcA
RQDCAEYAyQBHANEASQDZAEUA3wBLAOcATQD0AE8A/wBQAREATwEXAFIBIABUASoAVQE0AFYBOQBX
AUQAWQFHAFsBTgBcAVEAWwFaAFwBXQBeAWQAXwFnAF4BcABfAXMAPQF8AGIBhgBjAZIAZAGxAGYB
zQBiAdMAbQHXAG8B3QBxAeAAcAHhAHEB5ABpAeUAagIBAGsCAwBtAgcAbwINAHECEABwAhEAcQIU
AG0CGgBvAiAAcQIjAHACJQBzAigAdAIsAHUAPQAAAL0AHv0AFgEHAD7/ADcACQcAPwEHAD4HAEAH
AEAHAEAHAEAHAEEHAEAAAEgHAEIB/QAUBwBDAfwAGQH9ADIHAEQBFfoADf0AGAcARQH6AB78AAgH
AEYjAkkHAEL6AAtJBwBC+AAL+gAI/AACATEb/wAFAAMHAD8BBwA+AABMBwBCQwcAQmsHAEJDBwBC
/wAOABMHAD8BBwA+AAAAAAAAAAAAAAAAAAAABwBCAAEHAEIB/wACAAMHAD8BBwA+AAAAAQBHAAAA
AgBI
'@
# ===EMBEDDED-CLASS-END===
$ClassFileName = 'DbCheck.class'

function Test-ClassBytes {
    param([byte[]]$Bytes, [string]$Label)
    if ($Bytes.Length -lt 8) { throw "$Label is too small to be a class file" }
    if (-not ($Bytes[0] -eq 0xCA -and $Bytes[1] -eq 0xFE -and $Bytes[2] -eq 0xBA -and $Bytes[3] -eq 0xBE)) {
        throw "$Label does not start with the CAFEBABE class file magic"
    }
    $major = ($Bytes[6] * 256) + $Bytes[7]
    if ($major -ne 50) {
        throw "$Label is class file major version $major - needs 50 (Java 6) so the MQ Explorer JRE can also run it. Recompile with: javac -source 1.6 -target 1.6"
    }
    return $major
}

Write-Host ''
Write-Host "Install-DbCheck  installing $ClassFileName" -ForegroundColor White

$target = Join-Path $ClassDir $ClassFileName
if ((Test-Path $target) -and -not $Force) {
    $existing = [System.IO.File]::ReadAllBytes($target)
    [void](Test-ClassBytes -Bytes $existing -Label "existing $target")
    Write-Host "  $target already installed and valid. Use -Force to overwrite." -ForegroundColor Green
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

Write-Host ''
Write-Host 'Next: set database.oracleJdbcJar (and database.javaExe for ojdbc8+) in config.json.' -ForegroundColor Cyan
Write-Host ''
