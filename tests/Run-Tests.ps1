<#
    Run-Tests.ps1 - the harness's test suite runner.

    Runs on the Mac (or any machine) under PowerShell 7:
        pwsh -NoProfile -File tests/Run-Tests.ps1
    Optionally filter files:  ... Run-Tests.ps1 -Filter 02,04

    The suite never talks to MQ or Oracle. It builds a sandbox under the temp
    dir with a STUB transport (tests/stubs/*.sh pretending to be java) plus a
    fake MQ Explorer directory tree, and drives the real scripts end to end
    against it. Repo files are only read; all writes go to the sandbox
    (plus the gitignored state/ for Quick-Test's own watermark).

    Test files run in name order and 02 -> 03 -> 04 share a generated run on
    purpose (generate, then prove, then send it).

    Set HARNESS_TEST_JAVAC to a JDK 8-11 javac to also compile-check the Java
    sources at -target 1.6 (skipped otherwise).
#>
[CmdletBinding()]
param([string[]] $Filter = @())

$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path $PSScriptRoot -Parent
$script:TestsDir = $PSScriptRoot
$script:StubsDir = Join-Path $PSScriptRoot 'stubs'
$script:TestTmp  = Join-Path ([System.IO.Path]::GetTempPath()) ('harness-tests-' + [datetime]::Now.Ticks)
New-Item -ItemType Directory -Force -Path $script:TestTmp | Out-Null

# The shared lib is also the test toolkit for byte-level assertions.
. (Join-Path $script:RepoRoot 'lib/Harness.Common.ps1')

# ---------------------------------------------------------------- sandbox
# Fake MQ Explorer tree: one runtime jar, connector.jar inside a
# DIRECTORY-FORM plugin (the path-vs-filename classpath rule), and a decoy
# jar that must NOT be picked up.
$mqRoot = Join-Path $script:TestTmp 'mqroot'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $mqRoot 'plugins/com.ibm.mq.runtime_7.5.0.1')
$null = New-Item -ItemType Directory -Force -Path (Join-Path $mqRoot 'plugins/com.ibm.mq.runtime.thirdparty_7.5.0.1/lib')
$null = New-Item -ItemType Directory -Force -Path (Join-Path $mqRoot 'plugins/org.decoy_1.0')
Set-Content -Path (Join-Path $mqRoot 'plugins/com.ibm.mq.runtime_7.5.0.1/com.ibm.mq.jar') -Value 'fake'
Set-Content -Path (Join-Path $mqRoot 'plugins/com.ibm.mq.runtime.thirdparty_7.5.0.1/lib/connector.jar') -Value 'fake'
Set-Content -Path (Join-Path $mqRoot 'plugins/org.decoy_1.0/decoy.jar') -Value 'fake'

$classDir = Join-Path $script:TestTmp 'classes'
$null = New-Item -ItemType Directory -Force -Path $classDir
Set-Content -Path (Join-Path $classDir 'MqPut.class') -Value 'fake'
Set-Content -Path (Join-Path $classDir 'DbCheck.class') -Value 'fake'

$fakeJar = Join-Path $script:TestTmp 'fake-ojdbc.jar'
Set-Content -Path $fakeJar -Value 'fake'

$mqStub = Join-Path $script:StubsDir 'mqput-stub.sh'
$dbStub = Join-Path $script:StubsDir 'dbcheck-stub.sh'
# $IsWindows only exists on PowerShell 6+. On 5.1 it is undefined, so a bare
# "-not $IsWindows" is TRUE and sends us to /bin/chmod on the one platform that
# certainly has no such thing. Default to Windows when the variable is absent.
$onWindows = $true
if (Test-Path 'variable:IsWindows') { $onWindows = $IsWindows }
if (-not $onWindows) {
    & /bin/chmod +x $mqStub $dbStub | Out-Null
}

function New-TestConfig {
    param([string]$Name, [scriptblock]$Mutate)
    $cfg = Get-Content -Path (Join-Path $script:RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $cfg.transportPaths.javaExe = $mqStub
    $cfg.transportPaths.mqRoot = $mqRoot
    $cfg.transportPaths.javaClassDir = $classDir
    # Blank the real Oracle driver inherited from config.json. Once someone
    # wires a genuine ojdbc jar, "no driver configured" tests would otherwise
    # find one and take the JDBC path instead of the offline path they exist
    # to prove. TestConfigJdbc opts back in explicitly.
    $cfg.database.oracleJdbcJar = ''
    $cfg.database.javaExe = ''
    $cfg.timing.addToModifyDelaySeconds = 0
    $cfg.timing.scenarioGapSeconds = 0
    # No settle waits in tests, and NO load database: a configured one would
    # make Send-Payloads resolve the SUPPORT password (and prompt for it on a
    # box without the credential). tests/15 opts back in from config.json.
    if ($cfg.timing.PSObject.Properties['addSettleSeconds'])   { $cfg.timing.addSettleSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['batchSettleSeconds']) { $cfg.timing.batchSettleSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['setupGapSeconds']) { $cfg.timing.setupGapSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['setupSettleSeconds']) { $cfg.timing.setupSettleSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['modifyRoundGapSeconds']) { $cfg.timing.modifyRoundGapSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['afterLastModifySettleSeconds']) { $cfg.timing.afterLastModifySettleSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['singleTestSettleSeconds']) { $cfg.timing.singleTestSettleSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['addSettleMinimumByQueue']) { $cfg.timing.addSettleMinimumByQueue = [pscustomobject]@{} }
    if ($cfg.timing.PSObject.Properties['addSettleByQueue']) { $cfg.timing.addSettleByQueue = [pscustomobject]@{} }
    if ($cfg.timing.PSObject.Properties['modifySettleMinimumByQueue']) { $cfg.timing.modifySettleMinimumByQueue = [pscustomobject]@{} }
    if ($cfg.timing.PSObject.Properties['regressionMinimumSeconds']) { $cfg.timing.regressionMinimumSeconds = 0 }
    if ($cfg.timing.PSObject.Properties['modifyRegressionMinimumSeconds']) { $cfg.timing.modifyRegressionMinimumSeconds = 0 }
    if ($cfg.PSObject.Properties['statusApi'] -and $cfg.statusApi.PSObject.Properties['pushGapSeconds']) { $cfg.statusApi.pushGapSeconds = 0 }
    if ($cfg.PSObject.Properties['loadDatabase']) { $cfg.loadDatabase.host = '' }
    # A byQueue entry with a host (the WM queue's Azure SQL TMS since
    # 2026-09-30) would put a LIVE database back into a test run through the
    # queue resolver - the read-back Verify-Ids tests hit it on the first
    # run. The test config carries no per-queue overrides at all.
    foreach ($sec in 'database', 'loadDatabase', 'statusApi') {
        if ($cfg.PSObject.Properties[$sec] -and $cfg.$sec.PSObject.Properties['byQueue']) { $cfg.$sec.byQueue = [pscustomobject]@{} }
    }
    $cfg.idAllocation.start = 90000001
    if ($Mutate) { & $Mutate $cfg }
    $path = Join-Path $script:TestTmp $Name
    $cfg | ConvertTo-Json -Depth 10 | Set-Content -Path $path -Encoding UTF8
    return $path
}

$script:TestConfig     = New-TestConfig -Name 'testconfig.json' -Mutate $null
$script:TestConfigJdbc = New-TestConfig -Name 'testconfig-jdbc.json' -Mutate {
    param($c)
    $c.database.oracleJdbcJar = $fakeJar
    $c.database.javaExe = $dbStub
}
$script:TestConfigProd = New-TestConfig -Name 'testconfig-prod.json' -Mutate {
    param($c) $c.mq.queueManager = 'STLPR9'
}

# ---------------------------------------------------------------- framework
$script:Passed = 0
$script:Failed = 0
$script:FailList = @()
$script:CurrentFile = ''

function It {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host "    ok   $Name" -ForegroundColor Green
    } catch {
        $script:Failed++
        $msg = "$_"
        $script:FailList += "[$($script:CurrentFile)] $Name :: $msg"
        Write-Host "    FAIL $Name" -ForegroundColor Red
        Write-Host "         $msg" -ForegroundColor Red
    }
}

function Assert-True {
    param($Cond, [string]$Msg = '')
    if (-not $Cond) { throw "expected TRUE. $Msg" }
}
function Assert-Equal {
    param($Expected, $Actual, [string]$Msg = '')
    if ("$Expected" -cne "$Actual") { throw "expected [$Expected] got [$Actual]. $Msg" }
}
function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Msg = '')
    if ($Text -notmatch $Pattern) {
        $peek = $Text
        if ($peek.Length -gt 300) { $peek = $peek.Substring(0, 300) + '...' }
        throw "no match for '$Pattern'. $Msg (text: $peek)"
    }
}
function Assert-Throws {
    param([scriptblock]$Block, [string]$Pattern = '', [string]$Msg = '')
    $threw = $false
    $err = ''
    try { & $Block | Out-Null } catch { $threw = $true; $err = "$_" }
    if (-not $threw) { throw "expected an exception. $Msg" }
    if ($Pattern -and ($err -notmatch $Pattern)) { throw "exception [$err] did not match '$Pattern'. $Msg" }
}

# Shared accessors used across test files.
function Get-AzureQueuePair {
    # The two WM-side queues of the shipped config, by LABEL (WM / ASB), and
    # which of them carries the Azure profile AZURE_TMS TODAY
    # (routing.queueProfiles, 2026-10-13). The routes get interchanged on
    # the queue manager, so no test pins WHICH queue by name: everything
    # Azure-side is asserted on .Azure and the shipped Oracle / SOAP
    # behaviour on .Other, whichever way round config.json stands.
    $cfg = Get-Content -Path (Join-Path $script:RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $wm = ''; $asb = ''
    foreach ($p in $cfg.routing.queueLabels.PSObject.Properties) {
        if ([string]$p.Value -eq 'WM')  { $wm  = [string]$p.Name }
        if ([string]$p.Value -eq 'ASB') { $asb = [string]$p.Name }
    }
    if (-not $wm -or -not $asb) { throw 'config.json routing.queueLabels must label a WM and an ASB queue' }
    $carriers = @(Get-QueuesForRuleKey -Config $cfg -Key 'AZURE_TMS' | Where-Object { $_ -eq $wm -or $_ -eq $asb })
    if ($carriers.Count -ne 1) { throw "exactly one of $wm / $asb must carry AZURE_TMS in routing.queueProfiles - found [$($carriers -join ',')]" }
    $azure = [string]$carriers[0]
    $other = $wm; if ($azure -eq $wm) { $other = $asb }
    return [pscustomobject]@{ Profile = 'AZURE_TMS'; Azure = $azure; Other = $other; Wm = $wm; Asb = $asb }
}

function Get-RunManifest {
    param([string]$RunDirPath)
    return @(Import-Csv -Path (Join-Path $RunDirPath 'manifest.csv'))
}

# ---------------------------------------------------------------- run files
$files = @(Get-ChildItem -Path $script:TestsDir -Filter '*.Tests.ps1' | Sort-Object Name)
if ($Filter.Count -gt 0) {
    # pwsh -File passes "00,01" as one literal string - split it ourselves.
    $patterns = @($Filter | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
    $files = @($files | Where-Object { $f = $_.Name; @($patterns | Where-Object { $f -like "*$_*" }).Count -gt 0 })
}

Write-Host ''
Write-Host "Harness test suite - sandbox: $script:TestTmp" -ForegroundColor White
foreach ($file in $files) {
    $script:CurrentFile = $file.Name
    Write-Host ''
    Write-Host "  $($file.Name)" -ForegroundColor Cyan
    . $file.FullName
}

Write-Host ''
Write-Host ('=' * 60) -ForegroundColor White
Write-Host "  $script:Passed passed, $script:Failed failed" -ForegroundColor $(if ($script:Failed -eq 0) { 'Green' } else { 'Red' })
if ($script:Failed -gt 0) {
    Write-Host ''
    foreach ($f in $script:FailList) { Write-Host "  $f" -ForegroundColor Red }
    Write-Host ''
    exit 1
}
Write-Host ''
exit 0
