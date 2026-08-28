<#
    Probe-Schema.ps1

    Answers the three questions blocking the status API, READ-ONLY, using
    nothing but the DbCheck.class that is already installed:

      (a) which object visible to this account exposes LD_LEG_ID and
          CUR_OPTLSTAT_ID
      (b) which column on it could carry the harness's shipment number
      (c) which column on it is the carrier

    HOW IT WORKS. DbCheck runs

        SELECT <column> FROM <table> WHERE <column> IN (?,?,...)

    and prints FOUND/MISSING per value. Both <table> and <column> are free
    text, so pointing them at the data dictionary turns DbCheck into an
    EXISTENCE ORACLE. It cannot enumerate - it only answers "is this value
    there?" - so an object NAME is recovered one character at a time by
    asking "is character 3 an A? a B? ..." with the whole alphabet in a
    single IN list. That is one query per character, which is unglamorous but
    entirely mechanical and needs no new tooling, no compiler and no write
    access.

    Every query is a SELECT against ALL_TAB_COLUMNS. Nothing is written,
    locked or committed.

    THE PASSWORD is the one thing this cannot supply for itself. Set it up
    once, either way:

        cmdkey /generic:TMS_DB /user:PCS_RO /pass
        $env:TMS_DB_PASSWORD = '...'          # this session only

    or pass -DbPassword for a one-off.

    Examples
      .\tools\Probe-Schema.ps1
      .\tools\Probe-Schema.ps1 -DbPassword '...'
      .\tools\Probe-Schema.ps1 -Column CUR_OPTLSTAT_ID
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = '',
    # Deliberately blank. This file is tracked, so a default here would commit
    # the PCS_RO password to the repo - the one thing config.json's own notes
    # say must never happen. It resolves from TMS_DB_PASSWORD, then Credential
    # Manager, and -DbPassword stays available for a genuine one-off.
    [string] $DbPassword = '',
    # The column whose owning object we want to identify. LD_LEG_ID is the
    # one that unblocks the most: it is SystemLoadID.
    [string] $Column = 'LD_LEG_ID',
    [int]    $MaxObjects = 6,
    [int]    $MaxNameLength = 40
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so paths default HERE rather than in the param block.
$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $ConfigPath) { $ConfigPath = Join-Path $repoRoot 'config.json' }
. (Join-Path $repoRoot 'lib/Harness.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$db  = $cfg.database

# ---------------------------------------------------------------- credential
$pw = $DbPassword
if (-not $pw) { $pw = [Environment]::GetEnvironmentVariable('TMS_DB_PASSWORD') }
if (-not $pw) {
    $target = 'TMS_DB'
    if ($db.PSObject.Properties['credentialTarget'] -and $db.credentialTarget) { $target = [string]$db.credentialTarget }
    $pw = Get-CredManPassword -Target $target
    if (-not $pw) {
        throw ("no Oracle password available. This probe will not prompt - it is meant to run unattended. " +
               "Set one up with:  cmdkey /generic:$target /user:$($db.user) /pass   " +
               "or `$env:TMS_DB_PASSWORD = '...'  or pass -DbPassword.")
    }
}

$jar      = [string]$db.oracleJdbcJar
if (-not (Test-Path $jar)) { throw "database.oracleJdbcJar not found: $jar" }
$javaExe  = [string]$cfg.transportPaths.javaExe
if ($db.PSObject.Properties['javaExe'] -and $db.javaExe) { $javaExe = [string]$db.javaExe }
$classDir = Resolve-HarnessPath -HarnessRoot $repoRoot -Path ([string]$cfg.transportPaths.javaClassDir)
if (-not (Test-Path (Join-Path $classDir 'DbCheck.class'))) { throw "DbCheck.class missing from $classDir - run .\Install-DbCheck.ps1" }
$url = "jdbc:oracle:thin:@//$($db.host):$($db.port)/$($db.serviceName)"
$cp  = @($jar, $classDir) -join [System.IO.Path]::PathSeparator

# ---------------------------------------------------------------- oracle
$script:Queries = 0
function Test-Values {
    <#
        Returns the subset of $Values that the query found. This is the only
        primitive available: an existence test, never an enumeration.
    #>
    param([string]$Table, [string]$Col, [string[]]$Values)
    $script:Queries++
    $r = Invoke-NativeCommand -Exe $javaExe -StdIn $pw `
            -Arguments (@('-cp', $cp, 'DbCheck', $url, [string]$db.user, $Table, $Col) + $Values)
    if ($r.ExitCode -ne 0) {
        throw "DbCheck failed (exit $($r.ExitCode)): $(($r.Output | Where-Object { $_ -match 'ORA-|Exception|FAILED' }) -join ' ')"
    }
    $found = @()
    foreach ($line in $r.Output) {
        $m = [regex]::Match($line, '^FOUND\s+(\S+)')
        if ($m.Success) { $found += $m.Groups[1].Value }
    }
    return $found
}

# Oracle identifiers: letters, digits, underscore, $ and #. The dot joins
# OWNER to TABLE_NAME.
$charset = @()
foreach ($c in [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$#.') { $charset += [string]$c }

function Get-DistinctExpr {
    # The set of OWNER.TABLE_NAME values carrying $ForColumn, ordered so an
    # index means the same thing across calls.
    param([string]$ForColumn)
    return "(SELECT DISTINCT OWNER||'.'||TABLE_NAME AS T FROM ALL_TAB_COLUMNS WHERE COLUMN_NAME = '$ForColumn')"
}
function Get-NthExpr {
    param([string]$ForColumn, [int]$Index)
    return "(SELECT T, ROW_NUMBER() OVER (ORDER BY T) RN FROM $(Get-DistinctExpr -ForColumn $ForColumn))"
}

function Get-ObjectNames {
    <#
        Recovers every OWNER.TABLE_NAME exposing $ForColumn, one character at
        a time. Counting first, then length, then characters, keeps the number
        of round trips proportional to the answer rather than to the search
        space.
    #>
    param([string]$ForColumn)

    $countExpr = "(SELECT TO_CHAR(COUNT(*)) AS C FROM $(Get-DistinctExpr -ForColumn $ForColumn))"
    $counts = @(0..$MaxObjects | ForEach-Object { [string]$_ })
    $hit = @(Test-Values -Table $countExpr -Col 'C' -Values $counts)
    if ($hit.Count -eq 0) {
        Write-Host "  more than $MaxObjects objects expose $ForColumn - raise -MaxObjects" -ForegroundColor Yellow
        return @()
    }
    $n = [int]$hit[0]
    Write-Host "  objects exposing ${ForColumn}: $n" -ForegroundColor Cyan
    if ($n -eq 0) { return @() }

    $names = @()
    for ($idx = 1; $idx -le $n; $idx++) {
        $nth = Get-NthExpr -ForColumn $ForColumn -Index $idx
        $lenExpr = "(SELECT TO_CHAR(LENGTH(T)) AS C FROM $nth WHERE RN = $idx)"
        $lenHit = @(Test-Values -Table $lenExpr -Col 'C' -Values @(1..$MaxNameLength | ForEach-Object { [string]$_ }))
        if ($lenHit.Count -eq 0) { Write-Host "  could not size object $idx" -ForegroundColor Yellow; continue }
        $len = [int]$lenHit[0]

        $name = ''
        for ($pos = 1; $pos -le $len; $pos++) {
            $charExpr = "(SELECT SUBSTR(T,$pos,1) AS C FROM $nth WHERE RN = $idx)"
            $cHit = @(Test-Values -Table $charExpr -Col 'C' -Values $charset)
            if ($cHit.Count -eq 0) { $name += '?' } else { $name += $cHit[0] }
        }
        Write-Host "    [$idx] $name" -ForegroundColor Green
        $names += $name
    }
    return $names
}

function Get-ColumnsOn {
    # Which of $Candidates exist on $Owner.$Table. A plain existence test -
    # no name recovery needed, because we are asking about names we already
    # have in mind.
    param([string]$Owner, [string]$Table, [string[]]$Candidates)
    $expr = "(SELECT COLUMN_NAME AS C FROM ALL_TAB_COLUMNS WHERE OWNER = '$Owner' AND TABLE_NAME = '$Table')"
    return @(Test-Values -Table $expr -Col 'C' -Values $Candidates)
}

# ---------------------------------------------------------------- run
Write-Host ''
Write-Host "Probe-Schema  $($db.user)@$($db.host):$($db.port)/$($db.serviceName)" -ForegroundColor White
Write-Host '  read-only: every query is a SELECT against ALL_TAB_COLUMNS' -ForegroundColor DarkGray
Write-Host ''

# ---- (a) are the key columns visible AT ALL? ------------------------------
Write-Host '(a) which key columns can this account see?' -ForegroundColor White
$keyCols = @('LD_LEG_ID', 'CUR_OPTLSTAT_ID', 'CARR_CD', 'SHPM_ID', 'MSG_ID',
             'SCAC', 'CARRIER_CODE', 'CARR_ID', 'MRGE_CSLD_SEQ_NUM', 'SYSTEM_PLAN_ID')
$visible = @(Test-Values -Table 'ALL_TAB_COLUMNS' -Col 'COLUMN_NAME' -Values $keyCols)
foreach ($c in $keyCols) {
    if ($visible -contains $c) { Write-Host "  FOUND   $c" -ForegroundColor Green }
    else                       { Write-Host "  missing $c" -ForegroundColor DarkGray }
}
Write-Host ''

if ($visible -notcontains $Column) {
    Write-Host "$Column is NOT visible to $($db.user)." -ForegroundColor Red
    Write-Host 'That is the whole blocker: the column names are right, but no object carrying them' -ForegroundColor Red
    Write-Host 'is readable through this grant. The fix is a grant, not a query.' -ForegroundColor Red
    Write-Host ''
    Write-Host "  queries run: $script:Queries" -ForegroundColor DarkGray
    return
}

# ---- which object(s) carry it? -------------------------------------------
Write-Host "(a) which object exposes $Column?" -ForegroundColor White
$objects = @(Get-ObjectNames -ForColumn $Column)
Write-Host ''

# ---- (b) and (c) on each object ------------------------------------------
foreach ($full in $objects) {
    if ($full -notmatch '^([^.]+)\.(.+)$') { continue }
    $owner = $Matches[1]; $tab = $Matches[2]
    Write-Host "$owner.$tab" -ForegroundColor White

    Write-Host '  (b) columns that could carry the shipment number:' -ForegroundColor White
    $shipCands = @('MSG_ID', 'SHPM_ID', 'SHPM_NUM', 'SHIPMENT_ID', 'SHIPMENT_NUM', 'LEGACY_ID',
                   'EXT_ID', 'EXTRN_ID', 'REF_NUM', 'REF_ID', 'SHPM_REF_NUM', 'ORD_NUM', 'LD_LEG_ID')
    foreach ($c in (Get-ColumnsOn -Owner $owner -Table $tab -Candidates $shipCands)) {
        Write-Host "      $c" -ForegroundColor Green
    }

    Write-Host '  (c) carrier column:' -ForegroundColor White
    $carrCands = @('CARR_CD', 'CARRIER_CD', 'CARRIER_CODE', 'SCAC', 'SCAC_CD', 'CARR_ID', 'CARR_NUM', 'CARRIER')
    foreach ($c in (Get-ColumnsOn -Owner $owner -Table $tab -Candidates $carrCands)) {
        Write-Host "      $c" -ForegroundColor Green
    }

    Write-Host '  status column present?' -ForegroundColor White
    foreach ($c in (Get-ColumnsOn -Owner $owner -Table $tab -Candidates @('CUR_OPTLSTAT_ID', 'OPTLSTAT_ID', 'STAT_ID'))) {
        Write-Host "      $c" -ForegroundColor Green
    }
    Write-Host ''
}

Write-Host "queries run: $script:Queries" -ForegroundColor DarkGray
Write-Host ''
Write-Host 'Next: put the object + join + carrier column into CONTEXT.md, then wire' -ForegroundColor White
Write-Host 'Get-SystemLoadId / the status reader / the carrier reader to it.' -ForegroundColor White
Write-Host ''
