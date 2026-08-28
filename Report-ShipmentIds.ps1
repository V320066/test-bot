<#
    Report-ShipmentIds.ps1

    Every shipment id this harness has ever used, and what it was used for.

    Ids are burned at allocation and never recycled, so this is the record of
    what has been spent - across BOTH tools, which write different shapes:

      out/<RunId>/          batch runs: manifest.csv gives scenario, queue and
                            message types; runlog.csv (if present) says which
                            messages actually reached MQ
      out/quick/<stamp>/    Quick-Test: no manifest, so id and message type are
                            read from the filename <id>_<TYPE>.xml and the time
                            from the folder name

    -CheckDb additionally asks Oracle whether each id is present, using the
    same COMM_DTL.MSG_ID lookup (with database.legacyIdPrefix) as Verify-Ids.
    An id that EXISTS has already landed and must never be issued again - use
    .\New-ShipmentIds.ps1 to draw a fresh verified-absent pool.

    Examples
      .\Report-ShipmentIds.ps1
      .\Report-ShipmentIds.ps1 -CheckDb
      .\Report-ShipmentIds.ps1 -CheckDb -OutFile .\out\id-report.csv
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = '',
    [string] $OutRoot    = '',
    [string] $StateDir   = '',
    [string] $OutFile    = '',
    [switch] $CheckDb,
    [string] $DbPassword
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
if (-not $StateDir) { $StateDir = Join-Path $PSScriptRoot 'state' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath

# key "<id>|<source>" -> row. One row per id per run, because the same id can
# legitimately carry an ADD, a MODIFY and a MODIFY2 within one run.
$rows = [ordered]@{}

function Add-Use {
    param(
        [string]$Id, [string]$Source, [string]$Kind, [string]$ScenarioId,
        [string]$Description, [string]$QueueLabel, [string]$Queue,
        [string]$MsgType, [string]$When
    )
    if ($Id -notmatch '^\d{8}$') { return }
    $key = "$Id|$Source"
    if (-not $rows.Contains($key)) {
        $rows[$key] = [pscustomobject]@{
            ShipmentId  = $Id
            Source      = $Source
            Kind        = $Kind
            ScenarioId  = $ScenarioId
            Description = $Description
            QueueLabel  = $QueueLabel
            Queue       = $Queue
            MsgTypes    = ''
            Generated   = 0
            SentOk      = 0
            Failed      = 0
            FirstSeen   = $When
            InDatabase  = ''
        }
    }
    $r = $rows[$key]
    $r.Generated = $r.Generated + 1
    if ($MsgType) {
        $seen = @($r.MsgTypes -split ';' | Where-Object { $_ })
        if ($seen -notcontains $MsgType) {
            $seen += $MsgType
            $r.MsgTypes = ($seen -join ';')
        }
    }
    # A blank scenario/description from Quick-Test must not overwrite a real one.
    if (-not $r.ScenarioId  -and $ScenarioId)  { $r.ScenarioId  = $ScenarioId }
    if (-not $r.Description -and $Description) { $r.Description = $Description }
    if (-not $r.QueueLabel  -and $QueueLabel)  { $r.QueueLabel  = $QueueLabel }
    if (-not $r.Queue       -and $Queue)       { $r.Queue       = $Queue }
    if ($When -and ((-not $r.FirstSeen) -or ($When -lt $r.FirstSeen))) { $r.FirstSeen = $When }
}

Write-Host ''
Write-Host 'Report-ShipmentIds' -ForegroundColor White

if (-not (Test-Path $OutRoot)) {
    Write-Host "  no out/ directory at $OutRoot - nothing has been generated yet." -ForegroundColor Yellow
}
else {
    # -------------------------------------------------------- batch runs
    foreach ($dir in @(Get-ChildItem -Path $OutRoot -Directory | Sort-Object Name)) {
        $manifestPath = Join-Path $dir.FullName 'manifest.csv'
        if (-not (Test-Path $manifestPath)) { continue }
        $runId = $dir.Name
        foreach ($m in @(Import-Csv -Path $manifestPath)) {
            Add-Use -Id (Get-RowValue -Row $m -Name 'LegacyShipNum') `
                    -Source $runId -Kind 'batch' `
                    -ScenarioId  (Get-RowValue -Row $m -Name 'ScenarioId') `
                    -Description (Get-RowValue -Row $m -Name 'Description') `
                    -QueueLabel  (Get-RowValue -Row $m -Name 'QueueLabel') `
                    -Queue       (Get-RowValue -Row $m -Name 'Queue') `
                    -MsgType     (Get-RowValue -Row $m -Name 'MsgType') `
                    -When ''
        }
        # runlog.csv turns "generated" into "actually sent".
        $runlogPath = Join-Path $dir.FullName 'runlog.csv'
        if (Test-Path $runlogPath) {
            foreach ($l in @(Import-Csv -Path $runlogPath)) {
                $id = Get-RowValue -Row $l -Name 'LegacyShipNum'
                $key = "$id|$runId"
                if (-not $rows.Contains($key)) { continue }
                $r = $rows[$key]
                $status = Get-RowValue -Row $l -Name 'Status'
                if ($status -eq 'OK') { $r.SentOk = $r.SentOk + 1 } else { $r.Failed = $r.Failed + 1 }
                $ts = Get-RowValue -Row $l -Name 'TimestampUtc'
                if ($ts -and ((-not $r.FirstSeen) -or ($ts -lt $r.FirstSeen))) { $r.FirstSeen = $ts }
            }
        }
    }

    # -------------------------------------------------------- Quick-Test runs
    $quickRoot = Join-Path $OutRoot 'quick'
    if (Test-Path $quickRoot) {
        foreach ($stamp in @(Get-ChildItem -Path $quickRoot -Directory | Sort-Object Name)) {
            foreach ($f in @(Get-ChildItem -Path $stamp.FullName -Filter '*.xml')) {
                $m = [regex]::Match($f.Name, '^(\d{8})_([A-Z0-9]+)\.xml$')
                if (-not $m.Success) { continue }
                Add-Use -Id $m.Groups[1].Value `
                        -Source ('quick/' + $stamp.Name) -Kind 'quick' `
                        -ScenarioId '' -Description '(Quick-Test - interactive, no scenario)' `
                        -QueueLabel '' -Queue '' `
                        -MsgType $m.Groups[2].Value `
                        -When $stamp.Name
            }
        }
    }
}

$report = @($rows.Values | Sort-Object ShipmentId, Source)

# ---------------------------------------------------------------- Oracle
if ($CheckDb -and $report.Count -gt 0) {
    if (-not (Test-DbCheckAvailable -Config $cfg -HarnessRoot $PSScriptRoot)) {
        Write-Host ''
        Write-Host 'No Oracle JDBC driver configured - skipping the -CheckDb column.' -ForegroundColor Yellow
        Write-Host 'Run .\Verify-Ids.ps1 offline, or set database.oracleJdbcJar.' -ForegroundColor DarkGray
    }
    else {
        if (-not $PSBoundParameters.ContainsKey('DbPassword')) {
            # env TMS_DB_PASSWORD -> Windows Credential Manager -> prompt (in memory only)
            $DbPassword = Get-DbPassword -Config $cfg
        }
        $ids = @($report | ForEach-Object { $_.ShipmentId } | Sort-Object -Unique)
        Write-Host "  checking $($ids.Count) distinct id(s) against $(Get-OracleTableRef -Config $cfg).$($cfg.database.legacyIdColumn)..." -ForegroundColor DarkGray
        $found = @{}
        foreach ($r in @(Invoke-DbCheckJava -Config $cfg -HarnessRoot $PSScriptRoot -Ids $ids -Password $DbPassword)) {
            if ($r.Found) { $found[$r.Id] = $true }
        }
        foreach ($r in $report) {
            if ($found.ContainsKey($r.ShipmentId)) { $r.InDatabase = 'EXISTS' } else { $r.InDatabase = 'absent' }
        }
    }
}

# ---------------------------------------------------------------- output
Write-Host ''
if ($report.Count -eq 0) {
    Write-Host '  no shipment ids used yet.' -ForegroundColor Yellow
} else {
    $report | Format-Table ShipmentId, Source, ScenarioId, QueueLabel, MsgTypes, SentOk, Failed, InDatabase -AutoSize | Out-Host
}

# Allocation state, so the report also answers "what is spent and what is next".
Write-Host 'Allocation state' -ForegroundColor White
$wmPath = Join-Path $StateDir 'next_id.txt'
if (Test-Path $wmPath) {
    Write-Host "  watermark (next id to issue): $((Get-Content -Path $wmPath -Raw).Trim())" -ForegroundColor DarkGray
} else {
    Write-Host "  watermark: none yet - first run starts at idAllocation.start ($($cfg.idAllocation.start))" -ForegroundColor DarkGray
}
$poolPath = Join-Path $StateDir 'id-pool.txt'
if (Test-Path $poolPath) {
    $pool = @(Get-Content -Path $poolPath | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d{8}$' })
    Write-Host "  verified-absent pool: $($pool.Count) id(s) waiting in $poolPath" -ForegroundColor DarkGray
} else {
    Write-Host '  verified-absent pool: none - .\New-ShipmentIds.ps1 -Count <n> creates one' -ForegroundColor DarkGray
}

$distinct = @($report | ForEach-Object { $_.ShipmentId } | Sort-Object -Unique)
Write-Host ''
Write-Host "  $($distinct.Count) distinct id(s) used across $(@($report | ForEach-Object { $_.Source } | Sort-Object -Unique).Count) run(s)" -ForegroundColor DarkGray

if ($CheckDb) {
    $exists = @($report | Where-Object { $_.InDatabase -eq 'EXISTS' } | ForEach-Object { $_.ShipmentId } | Sort-Object -Unique)
    Write-Host ''
    if ($exists.Count -gt 0) {
        Write-Host "  $($exists.Count) id(s) EXIST in the database and must never be reissued:" -ForegroundColor Yellow
        Write-Host "    $($exists -join ', ')" -ForegroundColor Yellow
    } else {
        Write-Host '  none of these ids are in the database.' -ForegroundColor Green
    }
}

if (-not $OutFile) { $OutFile = Join-Path $OutRoot 'shipment-id-report.csv' }
if ($report.Count -gt 0) {
    $parent = Split-Path $OutFile -Parent
    if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $report | Export-Csv -Path $OutFile -NoTypeInformation -Encoding ASCII
    Write-Host ''
    Write-Host "Report written: $OutFile" -ForegroundColor Green
}
Write-Host ''
