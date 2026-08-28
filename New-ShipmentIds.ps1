<#
    New-ShipmentIds.ps1

    Generates random 8-digit shipment ids, verifies none exist in Oracle
    (MSG_ID), and writes them to the single-use pool state/id-pool.txt.
    Generate-Payloads.ps1 consumes the pool when present and falls back to
    the watermark state/next_id.txt otherwise.

    Remember a BOTH scenario consumes TWO ids - 60 comparison scenarios need
    120 (plus one extra per never-added scenario side).

    With JDBC wired (database.oracleJdbcJar + DbCheck.class): one step.
    Without, two steps - the offline path always works:
      1. .\New-ShipmentIds.ps1 -Count 120
         -> writes state/id-candidates.txt + state/id-candidates.sql
      2. Run the .sql in SQL Developer, export the grid as CSV, then
         .\New-ShipmentIds.ps1 -Count 120 -ResultsCsv <export.csv>
         -> candidates found in Oracle are dropped, the rest become the pool.

    -SkipDbCheck writes the pool immediately with no Oracle check (random ids
    in a reserved range are very unlikely to collide, but the check is the
    point of this script - only skip deliberately).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]    $Count,
    [string] $ConfigPath = '',
    [string] $StateDir   = '',
    [string] $ResultsCsv = '',
    [switch] $SkipDbCheck,
    [string] $DbPassword
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $StateDir) { $StateDir = Join-Path $PSScriptRoot 'state' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
if ($Count -le 0) { throw '-Count must be positive' }

if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }
$poolPath       = Join-Path $StateDir 'id-pool.txt'
$candidatesPath = Join-Path $StateDir 'id-candidates.txt'
$sqlPath        = Join-Path $StateDir 'id-candidates.sql'

# Random pool ids are drawn BELOW idAllocation.start: [start, max] is the
# watermark band (state/next_id.txt climbs through it), and a random id inside
# that band could later be issued a second time by the watermark.
# Reserve-ShipmentIds refuses pools that violate this.
$min = [int]$cfg.idAllocation.min
$max = [int]$cfg.idAllocation.start - 1
if ($max -le $min) { throw "idAllocation.start ($($cfg.idAllocation.start)) must sit well above idAllocation.min ($min) to leave room for the random pool band" }

function Write-Pool {
    param([string[]]$NewIds)
    # Merge-unique into any existing pool; the pool is single-use and consumed
    # from the top by Generate-Payloads.
    $existing = @()
    if (Test-Path $poolPath) {
        $existing = @(Get-Content -Path $poolPath -ErrorAction SilentlyContinue |
                      ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d{8}$' })
    }
    $merged = [ordered]@{}
    foreach ($id in ($existing + $NewIds)) { $merged[$id] = $true }
    Set-Content -Path $poolPath -Value (@($merged.Keys) -join [Environment]::NewLine) -Encoding ASCII
    Write-Host ''
    Write-Host "Pool now holds $($merged.Count) id(s): $poolPath" -ForegroundColor Green
    Write-Host 'Generate-Payloads.ps1 will consume it automatically.' -ForegroundColor DarkGray
}

function New-CandidateIds {
    param([int]$HowMany, [hashtable]$Exclude)
    $out = @()
    $seen = @{}
    $guard = 0
    while ($out.Count -lt $HowMany) {
        $guard++
        if ($guard -gt ($HowMany * 1000)) { throw 'could not generate enough unique candidate ids - is the range exhausted?' }
        $n = Get-Random -Minimum $min -Maximum ($max + 1)
        $id = $n.ToString('00000000')
        if ($seen.ContainsKey($id)) { continue }
        if ($Exclude.ContainsKey($id)) { continue }
        $seen[$id] = $true
        $out += $id
    }
    return $out
}

$excluded = @{}
if (Test-Path $poolPath) {
    foreach ($line in @(Get-Content -Path $poolPath -ErrorAction SilentlyContinue)) {
        $t = "$line".Trim()
        if ($t -match '^\d{8}$') { $excluded[$t] = $true }
    }
}

Write-Host ''
Write-Host "New-ShipmentIds  need $Count id(s), range $min..$max (below the watermark band)" -ForegroundColor White

# ---------------------------------------------------------------- read-back
if ($ResultsCsv) {
    if (-not (Test-Path $candidatesPath)) {
        throw "no $candidatesPath - run .\New-ShipmentIds.ps1 -Count $Count first to create candidates, then bring back the CSV"
    }
    $candidates = @(Get-Content -Path $candidatesPath | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d{8}$' })
    # The exported MSG_ID values carry database.legacyIdPrefix, so strip it on
    # the way back in - otherwise nothing matches and every taken id looks free.
    $found = Read-FoundIdsFromCsv -Path $ResultsCsv -Prefix (Get-LegacyIdPrefix -Config $cfg)
    $free = @($candidates | Where-Object { -not $found.ContainsKey($_) })
    Write-Host "  candidates: $($candidates.Count), found in Oracle: $(@($candidates | Where-Object { $found.ContainsKey($_) }).Count), free: $($free.Count)" -ForegroundColor DarkGray
    if ($free.Count -lt $Count) {
        throw "only $($free.Count) of $Count candidates are free - re-run without -ResultsCsv to draw a fresh batch"
    }
    Write-Pool -NewIds @($free[0..($Count - 1)])
    Remove-Item -Path $candidatesPath -Force
    return
}

# ---------------------------------------------------------------- generate
# Draw extra so a few Oracle collisions do not leave the pool short.
$batch = @(New-CandidateIds -HowMany ([Math]::Max($Count + 20, [int]($Count * 1.2))) -Exclude $excluded)

if ($SkipDbCheck) {
    Write-Host '  warning: -SkipDbCheck - ids NOT verified against Oracle' -ForegroundColor Yellow
    Write-Pool -NewIds @($batch[0..($Count - 1)])
    return
}

if (Test-DbCheckAvailable -Config $cfg -HarnessRoot $PSScriptRoot) {
    if (-not $PSBoundParameters.ContainsKey('DbPassword')) {
        # env TMS_DB_PASSWORD -> Windows Credential Manager -> prompt (in memory only)
        $DbPassword = Get-DbPassword -Config $cfg
    }
    $free = @()
    $rounds = 0
    $current = $batch
    while ($free.Count -lt $Count -and $rounds -lt 5) {
        $rounds++
        $results = @(Invoke-DbCheckJava -Config $cfg -HarnessRoot $PSScriptRoot -Ids $current -Password $DbPassword)
        foreach ($r in $results) {
            if (-not $r.Found -and $free.Count -lt $Count) { $free += $r.Id }
        }
        if ($free.Count -lt $Count) {
            foreach ($id in $current) { $excluded[$id] = $true }
            $current = @(New-CandidateIds -HowMany ($Count - $free.Count + 20) -Exclude $excluded)
        }
    }
    if ($free.Count -lt $Count) { throw "could not find $Count free ids after $rounds round(s)" }
    Write-Host "  verified absent from Oracle in $rounds round(s)" -ForegroundColor DarkGray
    Write-Pool -NewIds $free
    return
}

# ---------------------------------------------------------------- offline emit
Set-Content -Path $candidatesPath -Value ($batch -join [Environment]::NewLine) -Encoding ASCII
$sql = Get-OfflineIdSql -Config $cfg -Ids $batch
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($sqlPath, $sql + [Environment]::NewLine, $utf8)
Write-Host ''
Write-Host 'No Oracle JDBC driver configured - offline mode.' -ForegroundColor Yellow
Write-Host "  candidates: $candidatesPath ($($batch.Count) ids)" -ForegroundColor White
Write-Host "  1. Run this in SQL Developer:  $sqlPath" -ForegroundColor White
Write-Host '     (any rows it returns are ids already taken)' -ForegroundColor DarkGray
Write-Host '  2. Export the result grid as CSV (an empty result is fine).' -ForegroundColor White
Write-Host "  3. Re-run:  .\New-ShipmentIds.ps1 -Count $Count -ResultsCsv <export.csv>" -ForegroundColor White
Write-Host ''
