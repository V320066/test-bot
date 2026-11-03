<#
    Probe-LoadDb.ps1 - confirm the TMS load database is what config says it is,
    READ-ONLY, using the same java/DbQuery.java the harness itself uses.

    This is the rehearsal before the first real status push. It answers, in
    order, and stops at the first thing that fails:

      1. Can we connect as config.loadDatabase.user, and to which database?
      2. Are SHPM_T, LD_LEG_DETL_T, LD_LEG_T and CARR_T visible, with the
         columns the queries use (SHPM_ID, SHPM_NUM, LD_LEG_ID,
         CUR_OPTLSTAT_ID, CARR_CD)?
      3. What does SHPM_NUM actually look like? A handful of recent values,
         so the shipmentKeyFormat (S<8 digits>_1_1) can be checked by eye.
      4. For -ShipmentNumber: does the templated key find exactly one load?
         If not, a LIKE scan on the 8 digits shows what the stored form
         really is. Then the three configured queries are run for it exactly
         as the harness would run them - load id, status, carrier.
      5. The live CUR_OPTLSTAT_ID distribution, checked against the confirmed
         13-value map (anything outside 300-360 means the map has grown).
      6. A few loads sitting at PLANNED (305) WITH a carrier: candidates for
         the first real processTender, if one is wanted.

    Every statement goes through DbQuery, which refuses anything but a single
    SELECT. Nothing is written, locked or committed.

    THE PASSWORD is the one thing this cannot supply for itself. Store it once
    (the harness reads the same place):

        cmdkey /generic:TMS_LOAD_DB /user:SUPPORT /pass
        $env:TMS_LOAD_DB_PASSWORD = '...'          # this session only

    or pass -DbPassword for a one-off. The probe never prompts - it is meant
    to be runnable unattended.

    Examples
      .\tools\Probe-LoadDb.ps1
      .\tools\Probe-LoadDb.ps1 -ShipmentNumber 45674683
      .\tools\Probe-LoadDb.ps1 -ShipmentNumber 45674683 -LoadId 23354896
#>
[CmdletBinding()]
param(
    [string]   $ConfigPath = '',
    # Deliberately blank: this file is tracked, and a default here would
    # commit a password. Resolves from TMS_LOAD_DB_PASSWORD, then Credential
    # Manager; -DbPassword is for a genuine one-off.
    [string]   $DbPassword = '',
    # Shipment numbers (8 digits) known to exist on the TMS side - a real
    # sample's number is ideal. Each is resolved exactly as the harness would.
    [string[]] $ShipmentNumber = @(),
    # A load id to display in full (23354896 is the only one ever observed).
    [string]   $LoadId = '',
    [int]      $SampleRows = 8,
    # Probe the load database of THIS queue (config.loadDatabase.byQueue,
    # 2026-09-30) - the queue carrying the AZURE_TMS profile
    # (routing.queueProfiles, 2026-10-13; tools\Swap-WmAsbQueues.ps1 -Show
    # says which) gets the Azure SQL TMS. Blank = the shipped section.
    [string]   $Queue = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so paths default HERE rather than in the param block.
$repoRoot = Split-Path $PSScriptRoot -Parent
if (-not $ConfigPath) { $ConfigPath = Join-Path $repoRoot 'config.json' }
. (Join-Path $repoRoot 'lib/Harness.Common.ps1')
. (Join-Path $repoRoot 'lib/StatusApi.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
if ($Queue) {
    $qcfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $Queue
    if (-not $qcfg.PSObject.Properties['_resolvedForQueue']) { throw "queue '$Queue' has no entry of its own under config.loadDatabase.byQueue - neither by name nor through a profile in routing.queueProfiles (or its host is blank) - the shipped section would be probed; drop -Queue for that, or tools\Swap-WmAsbQueues.ps1 -Show to see which queue carries AZURE_TMS" }
    foreach ($n in @(Get-QueueDbNotes -Config $cfg -Queue $Queue)) { Write-Host "  $n" -ForegroundColor Cyan }
    $cfg = $qcfg
}
$s = Get-LoadDbSettings -Config $cfg
if (-not $s) { throw 'config.json has no usable loadDatabase section (host is blank) - nothing to probe' }
$statusSettings = Get-StatusApiSettings -Config $cfg

# ---------------------------------------------------------------- credential
$pw = $DbPassword
if (-not $pw) { $pw = [Environment]::GetEnvironmentVariable($s.EnvVar) }
if (-not $pw) { $pw = Get-CredManPassword -Target $s.CredentialTarget }
if (-not $pw) {
    throw ("no password for $($s.User) on the load database. This probe will not prompt - it is meant to run " +
           "unattended. Set one up with:  cmdkey /generic:$($s.CredentialTarget) /user:$($s.User) /pass   " +
           "or `$env:$($s.EnvVar) = '...'  or pass -DbPassword.")
}
if (-not (Test-DbQueryAvailable -Config $cfg -HarnessRoot $repoRoot -Settings $s)) {
    throw ("DbQuery cannot run: need oracleJdbcJar ($($s.OracleJdbcJar)), javaExe ($($s.JavaExe)) and " +
           "java/DbQuery.java or java/classes/DbQuery.class")
}

$script:Queries = 0
function Q {
    param([string]$Sql, [string[]]$Binds = @())
    $script:Queries++
    return (Invoke-DbQuery -Settings $s -Sql $Sql -Binds $Binds -Password $pw -Config $cfg -HarnessRoot $repoRoot)
}
function Show-Rows {
    param($Result, [int]$Max = 50)
    if ($Result.RowCount -eq 0) { Write-Host '      (no rows)' -ForegroundColor DarkGray; return }
    $cols = @($Result.Columns)
    Write-Host ('      ' + ($cols -join '  |  ')) -ForegroundColor DarkGray
    $n = 0
    foreach ($r in $Result.Rows) {
        $vals = @()
        foreach ($c in $cols) {
            $v = $r.$c
            if ($null -eq $v) { $v = '<null>' }
            $vals += [string]$v
        }
        Write-Host ('      ' + ($vals -join '  |  '))
        $n++
        if ($n -ge $Max) { Write-Host "      ... ($($Result.RowCount) rows)" -ForegroundColor DarkGray; break }
    }
}

Write-Host ''
Write-Host "Probe-LoadDb  $($s.User)@$($s.JdbcUrl)" -ForegroundColor White
Write-Host '  read-only: every statement goes through DbQuery, which accepts only a single SELECT' -ForegroundColor DarkGray
Write-Host ''
# The harness's own queries are plain ANSI and run on both engines; the
# probe's diagnostics below are not (SYS_CONTEXT / DUAL / ALL_TAB_COLUMNS /
# ROWNUM), so each has a SQL Server spelling (2026-09-30, the WM route's
# Azure SQL TMS).
$isSqlServer = ((Get-SettingsDbType $s) -eq 'sqlserver')

# ---- 1. identity -----------------------------------------------------------
Write-Host '(1) connected as / to' -ForegroundColor White
if ($isSqlServer) { $id = Q "SELECT SUSER_SNAME() AS CONNECTED_AS, DB_NAME() AS DB_NAME, @@SERVERNAME AS INSTANCE_NAME, SERVERPROPERTY('MachineName') AS SERVER_HOST" }
else { $id = Q "SELECT USER AS CONNECTED_AS, SYS_CONTEXT('USERENV','DB_NAME') AS DB_NAME, SYS_CONTEXT('USERENV','INSTANCE_NAME') AS INSTANCE_NAME, SYS_CONTEXT('USERENV','SERVER_HOST') AS SERVER_HOST FROM DUAL" }
Show-Rows $id
Write-Host ''

# ---- 2. the objects the queries need ---------------------------------------
Write-Host '(2) are the join tables visible, with the columns the queries use?' -ForegroundColor White
$need = @(
    @('SHPM_T',        @('SHPM_ID', 'SHPM_NUM', 'SHPM_DESC')),
    @('LD_LEG_DETL_T', @('SHPM_ID', 'LD_LEG_ID')),
    @('LD_LEG_T',      @('LD_LEG_ID', 'CUR_OPTLSTAT_ID', 'CARR_CD', 'LD_DESC')),
    @('CARR_T',        @('CARR_CD')))
$missing = @()
foreach ($pair in $need) {
    $tab = $pair[0]; $cols = $pair[1]
    if ($isSqlServer) { $r = Q "SELECT TABLE_SCHEMA AS OWNER, COLUMN_NAME, DATA_TYPE, CHARACTER_MAXIMUM_LENGTH AS DATA_LENGTH FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_NAME = ? ORDER BY TABLE_SCHEMA, ORDINAL_POSITION" @($tab) }
    else { $r = Q "SELECT OWNER, COLUMN_NAME, DATA_TYPE, DATA_LENGTH FROM ALL_TAB_COLUMNS WHERE TABLE_NAME = ? ORDER BY OWNER, COLUMN_ID" @($tab) }
    if ($r.RowCount -eq 0) {
        Write-Host "  $tab : NOT VISIBLE to $($s.User)" -ForegroundColor Red
        $missing += $tab
        continue
    }
    $owners = @($r.Rows | ForEach-Object { $_.OWNER } | Sort-Object -Unique)
    Write-Host "  $tab : $($r.RowCount) column(s), owner(s) $($owners -join ', ')" -ForegroundColor Green
    foreach ($c in $cols) {
        $hit = @($r.Rows | Where-Object { $_.COLUMN_NAME -eq $c })
        if ($hit.Count -gt 0) { Write-Host ("      {0,-16} {1}({2})" -f $c, $hit[0].DATA_TYPE, $hit[0].DATA_LENGTH) -ForegroundColor Green }
        else { Write-Host ("      {0,-16} MISSING" -f $c) -ForegroundColor Red; $missing += "$tab.$c" }
    }
    if ($owners.Count -gt 1) {
        Write-Host "      NOTE: $tab exists under several owners - the unqualified name resolves through a synonym or the" -ForegroundColor Yellow
        Write-Host '            current schema; if the wrong one wins, qualify it in config.loadDatabase.queries.' -ForegroundColor Yellow
    }
}
Write-Host ''
if ($missing.Count -gt 0) {
    Write-Host "Stopping: $($missing -join ', ') not visible. The queries in config.loadDatabase.queries cannot run as written." -ForegroundColor Red
    Write-Host "  queries run: $script:Queries" -ForegroundColor DarkGray
    return
}

# ---- 3. what does SHPM_NUM look like? --------------------------------------
Write-Host "(3) recent SHPM_NUM values - the configured key format is '$($s.ShipmentKeyFormat)'" -ForegroundColor White
if ($isSqlServer) { $sample = Q ("SELECT TOP {0} SHPM_NUM, SHPM_ID FROM SHPM_T ORDER BY SHPM_ID DESC" -f [int]$SampleRows) }
else { $sample = Q "SELECT SHPM_NUM, SHPM_ID FROM (SELECT SHPM_NUM, SHPM_ID FROM SHPM_T ORDER BY SHPM_ID DESC) WHERE ROWNUM <= ?" @([string]$SampleRows) }
Show-Rows $sample
$parts = [string]$s.ShipmentKeyFormat -split '\{SHIPMENT_ID\}', 2
$pattern = '^' + [regex]::Escape($parts[0]) + '\d{8}' + [regex]::Escape($parts[1]) + '$'
$fits = @($sample.Rows | Where-Object { [string]$_.SHPM_NUM -match $pattern }).Count
Write-Host "      $fits of $($sample.RowCount) fit the format exactly (case-sensitive; other legs such as _1_2 legitimately do not)" -ForegroundColor $(if ($fits -gt 0) { 'Green' } else { 'Yellow' })
Write-Host ''

# ---- 4. resolve real shipments exactly as the harness would ----------------
foreach ($ship in @($ShipmentNumber)) {
    $ship = "$ship".Trim()
    if ($ship -notmatch '^\d{8}$') { Write-Host "(4) skipping '$ship' - not 8 digits" -ForegroundColor Yellow; continue }
    $key = ConvertTo-LoadDbShipmentKey -Settings $s -ShipmentNumber $ship
    Write-Host "(4) shipment $ship  ->  key '$key'" -ForegroundColor White

    $hit = Q "SELECT SHPM_ID, SHPM_NUM FROM SHPM_T WHERE SHPM_NUM = ?" @($key)
    if ($hit.RowCount -eq 0) {
        Write-Host "      no SHPM_T row has SHPM_NUM = '$key'. Looking for the 8 digits anywhere in SHPM_NUM:" -ForegroundColor Yellow
        if ($isSqlServer) { $like = Q "SELECT TOP 10 SHPM_ID, SHPM_NUM FROM SHPM_T WHERE SHPM_NUM LIKE ?" @("%$ship%") }
        else { $like = Q "SELECT SHPM_ID, SHPM_NUM FROM SHPM_T WHERE SHPM_NUM LIKE ? AND ROWNUM <= 10" @("%$ship%") }
        Show-Rows $like
        if ($like.RowCount -gt 0) {
            Write-Host '      -> adjust config.loadDatabase.shipmentKeyFormat to match the stored form above.' -ForegroundColor Yellow
        } else {
            Write-Host '      -> this shipment is not on the TMS side at all (or is under a different number).' -ForegroundColor Yellow
        }
        Write-Host ''
        continue
    }
    Write-Host "      SHPM_T: $($hit.RowCount) row(s)" -ForegroundColor $(if ($hit.RowCount -eq 1) { 'Green' } else { 'Yellow' })
    Show-Rows $hit

    Write-Host '      loadIdSql  :' -ForegroundColor DarkGray
    $lid = Q $s.LoadIdSql @($key)
    Show-Rows $lid
    if ($lid.RowCount -ne 1) {
        Write-Host "      -> $($lid.RowCount) load id(s). The harness needs EXACTLY ONE and refuses to guess otherwise." -ForegroundColor Yellow
    }
    Write-Host '      statusSql  :' -ForegroundColor DarkGray
    $st = Q $s.StatusSql @($key)
    Show-Rows $st
    foreach ($r in $st.Rows) {
        $raw = [string]($r.PSObject.Properties | Select-Object -First 1).Value
        Write-Host "      -> $(ConvertFrom-StatusId -Settings $statusSettings -StatusId $raw)  ($(Get-StatusDescription -Settings $statusSettings -StatusName (ConvertFrom-StatusId -Settings $statusSettings -StatusId $raw)))" -ForegroundColor Cyan
    }
    if ($s.CarrierSql -and $lid.RowCount -ge 1) {
        foreach ($r in $lid.Rows) {
            $l = [string]($r.PSObject.Properties | Select-Object -First 1).Value
            Write-Host "      carrierSql for load ${l}:" -ForegroundColor DarkGray
            Show-Rows (Q $s.CarrierSql @($l))
        }
    }
    Write-Host ''
}

if ($LoadId) {
    Write-Host "(4b) load $LoadId in LD_LEG_T" -ForegroundColor White
    Show-Rows (Q "SELECT LD_LEG_ID, CUR_OPTLSTAT_ID, CARR_CD, LD_DESC FROM LD_LEG_T WHERE LD_LEG_ID = ?" @($LoadId))
    Write-Host '      shipments on it:' -ForegroundColor DarkGray
    Show-Rows (Q "SELECT DISTINCT A.SHPM_NUM FROM SHPM_T A JOIN LD_LEG_DETL_T B ON A.SHPM_ID = B.SHPM_ID WHERE B.LD_LEG_ID = ?" @($LoadId))
    Write-Host ''
}

# ---- 5. status distribution vs the confirmed map ---------------------------
Write-Host '(5) live CUR_OPTLSTAT_ID distribution against the confirmed map' -ForegroundColor White
$dist = Q "SELECT CUR_OPTLSTAT_ID, COUNT(*) AS LOADS FROM LD_LEG_T GROUP BY CUR_OPTLSTAT_ID ORDER BY CUR_OPTLSTAT_ID"
$unmapped = @()
foreach ($r in $dist.Rows) {
    $idv = [string]$r.CUR_OPTLSTAT_ID
    $name = ConvertFrom-StatusId -Settings $statusSettings -StatusId $idv
    $colour = 'Green'
    if ($name -like 'UNMAPPED*') { $colour = 'Yellow'; $unmapped += $idv }
    Write-Host ("      {0,-8} {1,-18} {2,10} loads" -f $idv, $name, $r.LOADS) -ForegroundColor $colour
}
if ($unmapped.Count -gt 0) { Write-Host "      -> ids not in config.statusApi.statusIdMap: $($unmapped -join ', ') - the map has grown." -ForegroundColor Yellow }
Write-Host ''

# ---- 6. safe candidates for a first real tender ----------------------------
Write-Host '(6) loads at PLANNED (305) with a carrier - candidates for a first real processTender' -ForegroundColor White
Write-Host '    (tendering one CHANGES REAL STATE on TS1 - pick one nobody minds, and a human says go)' -ForegroundColor DarkGray
if ($isSqlServer) { $cand = Q "SELECT TOP 5 C.LD_LEG_ID, C.CARR_CD, C.LD_DESC, (SELECT MIN(A.SHPM_NUM) FROM SHPM_T A JOIN LD_LEG_DETL_T B ON A.SHPM_ID = B.SHPM_ID WHERE B.LD_LEG_ID = C.LD_LEG_ID) AS A_SHPM_NUM FROM LD_LEG_T C WHERE C.CUR_OPTLSTAT_ID = 305 AND C.CARR_CD IS NOT NULL" }
else { $cand = Q "SELECT C.LD_LEG_ID, C.CARR_CD, C.LD_DESC, (SELECT MIN(A.SHPM_NUM) FROM SHPM_T A JOIN LD_LEG_DETL_T B ON A.SHPM_ID = B.SHPM_ID WHERE B.LD_LEG_ID = C.LD_LEG_ID) AS A_SHPM_NUM FROM LD_LEG_T C WHERE C.CUR_OPTLSTAT_ID = 305 AND C.CARR_CD IS NOT NULL AND ROWNUM <= 5" }
Show-Rows $cand
Write-Host ''

Write-Host "queries run: $script:Queries" -ForegroundColor DarkGray
Write-Host ''
Write-Host 'If (2)-(4) came back clean the harness is ready: Set-ShipmentStatus.ps1 and Send-Payloads.ps1 will' -ForegroundColor White
Write-Host 'resolve load ids, poll status and read carriers from this database with no further configuration.' -ForegroundColor White
Write-Host ''
