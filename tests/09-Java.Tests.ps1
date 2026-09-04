# The Java 6 constraint and the one-file installers.

$mqSrc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'java/MqPut.java'))
$dbSrc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'java/DbCheck.java'))
$dqSrc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'java/DbQuery.java'))

# Lint the CODE, not the comments (they deliberately name the forbidden
# constructs). For the constructs check, string literals are stripped too -
# the usage string's <user|-> is not a lambda.
function Remove-JavaComments {
    param([string]$Src)
    $s = [regex]::Replace($Src, '(?s)/\*.*?\*/', '')
    return [regex]::Replace($s, '(?m)//.*$', '')
}
function Remove-JavaStrings {
    param([string]$Src)
    return [regex]::Replace($Src, '"(\\.|[^"\\])*"', '""')
}
$mqCode = Remove-JavaComments $mqSrc
$dbCode = Remove-JavaComments $dbSrc
$dqCode = Remove-JavaComments $dqSrc

It 'sources contain nothing Java 6 cannot express' {
    foreach ($pair in @(@('MqPut', (Remove-JavaStrings $mqCode)), @('DbCheck', (Remove-JavaStrings $dbCode)), @('DbQuery', (Remove-JavaStrings $dqCode)))) {
        $name = $pair[0]; $src = $pair[1]
        Assert-True ($src -notmatch 'java\.nio') "$name uses java.nio"
        Assert-True ($src -notmatch '->') "$name uses a lambda arrow"
        Assert-True ($src -notmatch 'try\s*\(') "$name uses try-with-resources"
        Assert-True ($src -notmatch 'catch\s*\([^)]*\|') "$name uses multi-catch"
        Assert-True ($src -notmatch '<>') "$name uses the diamond operator"
        Assert-True ($src -notmatch '(HashSet|ArrayList|HashMap|List|Set|Map)\s*<') "$name uses generics"
    }
}

It 'MqPut loads every MQ class by reflection - no compile-time com.ibm.mq references' {
    Assert-True ($mqCode -notmatch 'import\s+com\.ibm') 'no com.ibm imports'
    Assert-Match $mqCode 'Class\.forName\("com\.ibm\.mq\.MQQueueManager"\)' 'reflection'
    Assert-Match $mqCode '"write"' 'raw byte write'
    Assert-True ($mqCode -notmatch 'writeString') 'writeString would re-encode - raw bytes only'
}

It 'DbCheck uses only java.sql and chunks IN lists at 900' {
    Assert-True ($dbCode -notmatch 'import\s+oracle\.') 'no compile-time oracle imports'
    Assert-Match $dbCode 'CHUNK\s*=\s*900' 'chunk size'
    Assert-Match $dbCode 'readLine' 'password from stdin'
}

It 'DbQuery uses only java.sql, reads the password from stdin and refuses anything but a SELECT' {
    # It reads the TMS load database, which the harness must never write to.
    # The read-only guard is in the tool itself, on top of the account grant.
    Assert-True ($dqCode -notmatch 'import\s+oracle\.') 'no compile-time oracle imports'
    Assert-Match $dqCode 'readLine' 'password from stdin'
    Assert-Match $dqCode 'isReadOnlySql' 'SELECT-only guard present'
    Assert-Match $dqCode 'setReadOnly\(true\)' 'connection put in read-only mode'
    Assert-Match $dqCode 'System\.exit\(3\)' 'refusal has its own exit code'
    Assert-Match $dqCode '"END\\t"' 'END marker so torn output is detectable'
    Assert-True ($dqCode -notmatch 'executeUpdate') 'never an update'
}

It 'Bootstrap-AVD installs an embedded MqPut.class with CAFEBABE major version 50' {
    $dir = Join-Path $TestTmp 'boot1'
    & (Join-Path $RepoRoot 'java/Bootstrap-AVD.ps1') -ClassDir $dir 6>$null
    $b = [System.IO.File]::ReadAllBytes((Join-Path $dir 'MqPut.class'))
    Assert-Equal 0xCA $b[0]; Assert-Equal 0xFE $b[1]; Assert-Equal 0xBA $b[2]; Assert-Equal 0xBE $b[3]
    Assert-Equal 50 (($b[6] * 256) + $b[7]) 'Java 6 class file'
    $built = Join-Path $RepoRoot 'java/build/MqPut.class'
    if (Test-Path $built) {
        Assert-Equal (Get-FileHash $built).Hash (Get-FileHash (Join-Path $dir 'MqPut.class')).Hash 'embed matches the compiler output'
    }
}

It 'Bootstrap-AVD leaves an existing valid class alone without -Force' {
    $dir = Join-Path $TestTmp 'boot1'
    $before = (Get-FileHash (Join-Path $dir 'MqPut.class')).Hash
    & (Join-Path $RepoRoot 'java/Bootstrap-AVD.ps1') -ClassDir $dir 6>$null
    Assert-Equal $before (Get-FileHash (Join-Path $dir 'MqPut.class')).Hash 'untouched'
}

It 'Install-DbCheck installs an embedded DbCheck.class with major version 50' {
    $dir = Join-Path $TestTmp 'boot2'
    & (Join-Path $RepoRoot 'Install-DbCheck.ps1') -ClassDir $dir 6>$null
    $b = [System.IO.File]::ReadAllBytes((Join-Path $dir 'DbCheck.class'))
    Assert-Equal 50 (($b[6] * 256) + $b[7]) 'Java 6 class file'
    $built = Join-Path $RepoRoot 'java/build/DbCheck.class'
    if (Test-Path $built) {
        Assert-Equal (Get-FileHash $built).Hash (Get-FileHash (Join-Path $dir 'DbCheck.class')).Hash 'embed matches the compiler output'
    }
}

It 'sources compile clean at -source/-target 1.6 (needs HARNESS_TEST_JAVAC, else skipped)' {
    if (-not $env:HARNESS_TEST_JAVAC) { return }
    $outDir = Join-Path $TestTmp 'javac-out'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $r = Invoke-NativeCommand -Exe $env:HARNESS_TEST_JAVAC -Arguments @(
            '-source', '1.6', '-target', '1.6', '-d', $outDir,
            (Join-Path $RepoRoot 'java/MqPut.java'), (Join-Path $RepoRoot 'java/DbCheck.java'), (Join-Path $RepoRoot 'java/DbQuery.java'))
    Assert-Equal 0 $r.ExitCode "javac: $($r.Output -join ' ')"
    foreach ($c in @('MqPut.class', 'DbCheck.class', 'DbQuery.class')) {
        $b = [System.IO.File]::ReadAllBytes((Join-Path $outDir $c))
        Assert-Equal 50 (($b[6] * 256) + $b[7]) "$c major version"
    }
}
