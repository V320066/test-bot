<#
    Verify-Ids.ps1

    Oracle checks around a run, against <table>.<column> from config
    (SHPM_T.MSG_ID - the 8-digit shipment number).

      -Mode PreFlight   ids must NOT exist yet (run before Send-Payloads)
      -Mode PostRun     ids from ADD messages MUST exist; ids that only ever
                        appeared on a MODIFY (the never-added scenario) are
                        reported separately - them showing up would mean the
                        integration created a shipment from a bare MODIFY

    A scenario may override the PostRun expectation with expected_status
    (scenarios.csv -> manifest ExpectedStatus): PRESENT / ABSENT. ABSENT on an
    ADDed id enforces absence; either value on a modify-only id turns its
    informational check into an enforced one. Blank keeps the defaults above.
    PreFlight ignores it - before a send every id must be absent regardless.

    Three ways to reach Oracle, in order of preference:
      1. JDBC - database.oracleJdbcJar + DbCheck.class wired up. Password is
         prompted (or -DbPassword) and travels via stdin.
      2. Offline read-back - you ran the emitted .sql in SQL Developer and
         exported the result; pass the export with -ResultsCsv.
      3. Offline emit - with neither, the script writes the .sql (IN lists
         chunked at 900, Oracle caps at 1000) and tells you what to do.
         The offline path always works; the driver is never mandatory.

    Examples
      .\Verify-Ids.ps1 -Mode PreFlight -RunId run-20260730-101500
      .\Verify-Ids.ps1 -Mode PostRun  -RunId run-20260730-101500
      .\Verify-Ids.ps1 -Mode PostRun  -RunId run-20260730-101500 -ResultsCsv export.csv
      .\Verify-Ids.ps1 -Mode PostRun  -Ids 10450001,10450002
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('PreFlight', 'PostRun')]
    [string]   $Mode,
    [string]   $ConfigPath = '',
    [string]   $OutRoot    = '',
    [string]   $RunId      = '',
    [string]   $RunDir     = '',
    [string[]] $Ids        = @(),
    [string]   $ResultsCsv = '',
    [string]   $DbPassword
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath

# ---------------------------------------------------------------- collect ids
$addIds = @()          # sent as an ADD (with or without a later MODIFY)
$modifyOnlyIds = @()   # only ever on a MODIFY - the never-added scenario
$expStatusById = @{}   # id -> PRESENT/ABSENT where a scenario declared one
$dir = ''

if ($Ids.Count -gt 0) {
    $addIds = @($Ids | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    foreach ($id in $addIds) {
        if ($id -notmatch '^\d{8}$') { throw "'$id' is not an 8-digit shipment id" }
    }
} else {
    $dir = Resolve-RunDir -OutRoot $OutRoot -RunId $RunId -RunDir $RunDir
    $manifestPath = Join-Path $dir 'manifest.csv'
    if (-not (Test-Path $manifestPath)) { throw "no manifest.csv in $dir" }
    $manifest = @(Import-Csv -Path $manifestPath)
    $addSet = @{}; $allSet = [ordered]@{}
    foreach ($row in $manifest) {
        $id = [string]$row.LegacyShipNum
        $allSet[$id] = $true
        if ([string]$row.MsgType -eq 'ADD') { $addSet[$id] = $true }
        # Get-RowValue: manifests written before the ExpectedStatus column read as ''.
        $es = (Get-RowValue $row 'ExpectedStatus').Trim().ToUpper()
        if ($es) {
            if ($expStatusById.ContainsKey($id) -and $expStatusById[$id] -ne $es) {
                throw "manifest gives conflicting ExpectedStatus values ('$($expStatusById[$id])' vs '$es') for id $id"
            }
            $expStatusById[$id] = $es
        }
    }
    $addIds        = @($allSet.Keys | Where-Object { $addSet.ContainsKey($_) })
    $modifyOnlyIds = @($allSet.Keys | Where-Object { -not $addSet.ContainsKey($_) })
}
$allIds = @($addIds + $modifyOnlyIds)

Write-Host ''
Write-Host "Verify-Ids  $Mode  ($($allIds.Count) id(s): $($addIds.Count) ADDed, $($modifyOnlyIds.Count) modify-only)" -ForegroundColor White

# ---------------------------------------------------------------- reach Oracle
$found = $null   # hashtable id -> $true once we know

if ($ResultsCsv) {
    $found = Read-FoundIdsFromCsv -Path $ResultsCsv -Prefix (Get-LegacyIdPrefix -Config $cfg)
    Write-Host "  read-back: $($found.Count) distinct id(s) present in $ResultsCsv" -ForegroundColor DarkGray
}
elseif (Test-DbCheckAvailable -Config $cfg -HarnessRoot $PSScriptRoot) {
    if (-not $PSBoundParameters.ContainsKey('DbPassword')) {
        # env TMS_DB_PASSWORD -> Windows Credential Manager -> prompt (in memory only)
        $DbPassword = Get-DbPassword -Config $cfg
    }
    $found = @{}
    foreach ($r in @(Invoke-DbCheckJava -Config $cfg -HarnessRoot $PSScriptRoot -Ids $allIds -Password $DbPassword)) {
        if ($r.Found) { $found[$r.Id] = $true }
    }
}
else {
    # Offline emit - never make a driver mandatory.
    $sql = Get-OfflineIdSql -Config $cfg -Ids $allIds
    $sqlPath = ''
    if ($dir) { $sqlPath = Join-Path $dir ("verify-{0}.sql" -f $Mode.ToLower()) }
    else      { $sqlPath = Join-Path (Get-Location) ("verify-{0}.sql" -f $Mode.ToLower()) }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($sqlPath, $sql + [Environment]::NewLine, $utf8)
    Write-Host ''
    Write-Host 'No Oracle JDBC driver configured - offline mode.' -ForegroundColor Yellow
    Write-Host "  1. Run this in SQL Developer:  $sqlPath" -ForegroundColor White
    Write-Host '  2. Export the result grid as CSV.' -ForegroundColor White
    Write-Host "  3. Re-run:  .\Verify-Ids.ps1 -Mode $Mode $(if ($RunId) { "-RunId $RunId " })-ResultsCsv <export.csv>" -ForegroundColor White
    Write-Host ''
    Write-Host 'Wire database.oracleJdbcJar in config.json (SQL Developer ships ojdbc*.jar) to run it from here instead.' -ForegroundColor DarkGray
    Write-Host ''
    return
}

# ---------------------------------------------------------------- evaluate
$failures = @()
$results = @()

foreach ($id in $addIds) {
    $isFound = $found.ContainsKey($id)
    $ok = $true
    $expected = ''
    if ($Mode -eq 'PreFlight') { $expected = 'absent';  $ok = -not $isFound }
    else {
        $expected = 'present'
        if ($expStatusById.ContainsKey($id) -and $expStatusById[$id] -eq 'ABSENT') { $expected = 'absent' }
        if ($expected -eq 'present') { $ok = $isFound } else { $ok = -not $isFound }
    }
    $state = 'MISSING'
    if ($isFound) { $state = 'FOUND' }
    $results += [pscustomobject]@{ Id = $id; Role = 'ADD'; State = $state; Expected = $expected; Ok = $ok }
    if (-not $ok) { $failures += "$id expected $expected but is $($state.ToLower())" }
    $colour = 'Green'
    if (-not $ok) { $colour = 'Red' }
    Write-Host ("  {0}  {1,-7} (expected {2})" -f $id, $state, $expected) -ForegroundColor $colour
}

foreach ($id in $modifyOnlyIds) {
    $isFound = $found.ContainsKey($id)
    $state = 'MISSING'
    if ($isFound) { $state = 'FOUND' }
    if ($Mode -eq 'PreFlight') {
        # Before the run, even a modify-only id must not exist.
        $ok = -not $isFound
        $results += [pscustomobject]@{ Id = $id; Role = 'MODIFY_ONLY'; State = $state; Expected = 'absent'; Ok = $ok }
        if (-not $ok) { $failures += "$id (modify-only) expected absent but is found" }
        $colour = 'Green'
        if (-not $ok) { $colour = 'Red' }
        Write-Host ("  {0}  {1,-7} (modify-only, expected absent)" -f $id, $state) -ForegroundColor $colour
    } elseif ($expStatusById.ContainsKey($id)) {
        # The scenario declared expected_status, so the check is enforced.
        $expected = 'absent'
        if ($expStatusById[$id] -eq 'PRESENT') { $expected = 'present' }
        $ok = $false
        if ($expected -eq 'present') { $ok = $isFound } else { $ok = -not $isFound }
        $results += [pscustomobject]@{ Id = $id; Role = 'MODIFY_ONLY'; State = $state; Expected = $expected; Ok = $ok }
        if (-not $ok) { $failures += "$id (modify-only) expected $expected but is $($state.ToLower())" }
        $colour = 'Green'
        if (-not $ok) { $colour = 'Red' }
        Write-Host ("  {0}  {1,-7} (modify-only, expected {2})" -f $id, $state, $expected) -ForegroundColor $colour
    } else {
        # After the run this is informational: FOUND would mean the integration
        # created a shipment from a bare MODIFY - worth knowing either way.
        $results += [pscustomobject]@{ Id = $id; Role = 'MODIFY_ONLY'; State = $state; Expected = 'informational'; Ok = $true }
        $note = 'never added; absent as expected'
        $colour = 'Gray'
        if ($isFound) { $note = 'NOTE: created from a bare MODIFY?'; $colour = 'Yellow' }
        Write-Host ("  {0}  {1,-7} ({2})" -f $id, $state, $note) -ForegroundColor $colour
    }
}

# ---------------------------------------------------------------- TMS side
# The PCS check above is NOT evidence on the WM route. Proven 2026-09-03: a
# 24-case run showed 18 ADDs MISSING in COMM_DTL while every one had a load id
# and its status in TMS; the 6 "FOUND" were ITM -> SSM replies logged at the
# tender-accept, not our messages. ADDs put on PCS.WM.I2.PAYLOAD go to the
# Logic App and never appear in COMM_DTL. So the TMS load database is the
# authority on whether a shipment exists:
#   PreFlight  none of the ids may already be a shipment in SHPM_T (an ADD for
#              a number TMS already has would quietly behave like a MODIFY)
#   PostRun    every ADDed id MUST be a shipment in SHPM_T; a modify-only id
#              is informational (FOUND would mean a bare MODIFY created one)
# When the TMS check runs, the PCS rows above are downgraded to informational
# so an aged-out COMM_DTL row cannot fail a case that TMS proves succeeded.
$ld = Get-LoadDbSettings -Config $cfg
if ($ld -and (Test-DbQueryAvailable -Config $cfg -HarnessRoot $PSScriptRoot -Settings $ld)) {
    Write-Host ''
    if ($Mode -eq 'PreFlight') { Write-Host "  TMS side ($($ld.User)@$($ld.JdbcUrl)): none of these may already be a shipment in SHPM_T" -ForegroundColor DarkGray }
    else                       { Write-Host "  TMS side ($($ld.User)@$($ld.JdbcUrl)): every ADDed id must now be a shipment in SHPM_T" -ForegroundColor DarkGray }
    try {
        $present = Get-LoadDbShipmentPresence -Settings $ld -ShipmentNumbers $allIds -Config $cfg -HarnessRoot $PSScriptRoot
        $tmsRan = $true
        foreach ($id in $allIds) {
            $isThere = [bool]$present[$id]
            $state = 'MISSING'
            if ($isThere) { $state = 'FOUND' }
            $isAdd = ($addIds -contains $id)
            $key = ConvertTo-LoadDbShipmentKey -Settings $ld -ShipmentNumber $id
            if ($Mode -eq 'PreFlight') {
                $ok = -not $isThere
                $results += [pscustomobject]@{ Id = $id; Role = 'TMS'; State = $state; Expected = 'absent'; Ok = $ok }
                if (-not $ok) { $failures += "$id already exists as a shipment in TMS (SHPM_T.SHPM_NUM = '$key') - an ADD would not create a new shipment" }
                $colour = 'Green'; if (-not $ok) { $colour = 'Red' }
                Write-Host ("  {0}  {1,-7} (TMS SHPM_T, expected absent)" -f $id, $state) -ForegroundColor $colour
            } elseif ($isAdd) {
                $ok = $isThere
                $results += [pscustomobject]@{ Id = $id; Role = 'TMS'; State = $state; Expected = 'present'; Ok = $ok }
                if (-not $ok) { $failures += "$id was ADDed but is not a shipment in TMS (no SHPM_T.SHPM_NUM = '$key') - the ADD did not create a shipment" }
                $colour = 'Green'; if (-not $ok) { $colour = 'Red' }
                Write-Host ("  {0}  {1,-7} (TMS SHPM_T, expected present)" -f $id, $state) -ForegroundColor $colour
            } else {
                $results += [pscustomobject]@{ Id = $id; Role = 'TMS'; State = $state; Expected = 'informational'; Ok = $true }
                $note = 'never added; absent in TMS as expected'; $colour = 'Gray'
                if ($isThere) { $note = 'NOTE: TMS created a shipment from a bare MODIFY?'; $colour = 'Yellow' }
                Write-Host ("  {0}  {1,-7} (TMS SHPM_T, {2})" -f $id, $state, $note) -ForegroundColor $colour
            }
        }
        # PCS rows become informational: TMS has answered the real question.
        foreach ($r in $results) {
            if ($r.Role -ne 'TMS' -and -not $r.Ok) {
                $r.Expected = 'informational (WM-route messages are not logged in PCS; TMS is authoritative)'
                $r.Ok = $true
            }
        }
        $failures = @($failures | Where-Object { $_ -notmatch 'expected (present|absent) but is' })
    } catch {
        # A check that could not run is a failure, not a pass: the whole
        # point is a positive answer, before or after the send.
        $failures += "TMS-side check could not run: $($_.Exception.Message)"
        Write-Host "  TMS-side check FAILED to run: $($_.Exception.Message)" -ForegroundColor Red
    }
} else {
    Write-Host ''
    Write-Host '  TMS side: NOT checked - config.json loadDatabase is not configured (or DbQuery is unavailable). Only the PCS log was checked, which does not see WM-route messages.' -ForegroundColor Yellow
}

if ($dir) {
    $resPath = Join-Path $dir ("verify-{0}-results.csv" -f $Mode.ToLower())
    $results | Export-Csv -Path $resPath -NoTypeInformation -Encoding ASCII
    Write-Host ''
    Write-Host "Results written: $resPath" -ForegroundColor DarkGray
}

Write-Host ''
if ($failures.Count -gt 0) {
    throw "Verify-Ids ${Mode}: $($failures.Count) failure(s) - $($failures -join '; ')"
}
Write-Host "Verify-Ids ${Mode}: all checks passed." -ForegroundColor Green
Write-Host ''
