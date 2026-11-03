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
$queueById = @{}       # id -> the queue its messages went to (config.*.byQueue, 2026-09-30)
$familyById = @{}      # id -> its message family (manifest Family, 2026-10-06): the TMS key differs per family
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
    $noShipment = 0
    foreach ($row in $manifest) {
        $id = ([string]$row.LegacyShipNum).Trim()
        # A message to NO shipment (a Budex GetLocDetail request, 2026-11-03)
        # has no id to look for in either database.
        if ($id -eq '') { $noShipment++; continue }
        $allSet[$id] = $true
        if ([string]$row.MsgType -eq 'ADD') { $addSet[$id] = $true }
        $q = [string](Get-RowValue $row 'Queue')
        if ($q) { $queueById[$id] = $q }
        $fam = Get-RowFamily $row
        if ($familyById.ContainsKey($id) -and $familyById[$id] -ne $fam) { throw "manifest gives id $id two families ('$($familyById[$id])' and '$fam')" }
        $familyById[$id] = $fam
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
if ((Test-Path 'variable:noShipment') -and $noShipment -gt 0) { Write-Host "  $noShipment message(s) to no shipment (a request, blank LegacyShipNum) - nothing to look for" -ForegroundColor DarkGray }
if ($allIds.Count -eq 0) { Write-Host '  no shipment ids in this run - nothing to verify' -ForegroundColor DarkGray; return }

# ---------------------------------------------------------------- reach Oracle
$found = $null   # hashtable id -> $true once we know

if ($ResultsCsv) {
    $found = Read-FoundIdsFromCsv -Path $ResultsCsv -Prefix (Get-LegacyIdPrefix -Config $cfg)
    Write-Host "  read-back: $($found.Count) distinct id(s) present in $ResultsCsv" -ForegroundColor DarkGray
}
elseif (Test-DbCheckAvailable -Config $cfg -HarnessRoot $PSScriptRoot) {
    # BY QUEUE (2026-09-30): a queue with its own database in
    # config.database.byQueue (the WM payload queue's MySQL store) is checked
    # THERE; every other id in the shipped PCS database. Ids given on the
    # command line have no queue and use the shipped database. The password
    # follows each database's credentialTarget (-DbPassword covers only the
    # shipped one).
    $found = @{}
    $groups = @{ '' = @() }
    foreach ($id in $allIds) {
        $q = ''
        if ($queueById.ContainsKey($id)) { $q = [string]$queueById[$id] }
        if (-not (Test-QueueSectionOverride -Config $cfg -Queue $q -Section 'database')) { $q = '' }
        if (-not $groups.ContainsKey($q)) { $groups[$q] = @() }
        $groups[$q] += $id
    }
    foreach ($q in @($groups.Keys | Sort-Object)) {
        $ids = @($groups[$q])
        if ($ids.Count -eq 0) { continue }
        $qcfg = $cfg
        $pw = ''
        if ($q) {
            $qcfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $q
            foreach ($n in @(Get-QueueDbNotes -Config $cfg -Queue $q | Where-Object { $_ -like 'database:*' })) { Write-Host "  $n" -ForegroundColor Cyan }
            if (-not (Test-DbCheckAvailable -Config $qcfg -HarnessRoot $PSScriptRoot)) { throw "the message database for queue $q is configured (config.database.byQueue) but its driver jar is missing - set jdbcJar to the engine's JDBC driver" }
            $pw = Get-DbPassword -Config $qcfg
        } else {
            if ($PSBoundParameters.ContainsKey('DbPassword')) { $pw = $DbPassword }
            else { $pw = Get-DbPassword -Config $cfg }   # env <target>_PASSWORD -> Credential Manager -> prompt (in memory only)
        }
        foreach ($r in @(Invoke-DbCheckJava -Config $qcfg -HarnessRoot $PSScriptRoot -Ids $ids -Password $pw)) {
            if ($r.Found) { $found[$r.Id] = $true }
        }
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
# BY QUEUE (2026-09-30): the WM payload queue's loads live in a DIFFERENT
# TMS (Azure SQL, config.loadDatabase.byQueue) - today's WM runs found "no
# load id" because the Oracle instance was asked. Each id is checked in the
# TMS of the queue its messages went to; ids given on the command line use
# the shipped section.
# BY FAMILY too (2026-10-06): the key the TMS stores differs per message
# family (S<id>_1_1 for SSM, W<id>_1 for WRS, R14<id> for WMS -
# config.families.<name>.loadDatabase.shipmentKeyFormat), so the ids are
# grouped by queue AND family and each group is resolved for both.
$tmsGroups = [ordered]@{}
foreach ($id in $allIds) {
    $q = ''
    if ($queueById.ContainsKey($id)) { $q = [string]$queueById[$id] }
    if (-not (Test-QueueSectionOverride -Config $cfg -Queue $q -Section 'loadDatabase')) { $q = '' }
    $fam = 'SSM'
    if ($familyById.ContainsKey($id)) { $fam = [string]$familyById[$id] }
    $gk = $q + '|' + $fam
    if (-not $tmsGroups.Contains($gk)) { $tmsGroups[$gk] = @() }
    $tmsGroups[$gk] += $id
}
foreach ($tg in @($tmsGroups.Keys)) {
$tIds = @($tmsGroups[$tg])
$tq = $tg.Split('|')[0]; $tfam = $tg.Split('|')[1]
$tcfg = $cfg
if ($tq) {
    $tcfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $tq
    Write-Host ''
    foreach ($n in @(Get-QueueDbNotes -Config $cfg -Queue $tq | Where-Object { $_ -like 'loadDatabase:*' })) { Write-Host "  $n" -ForegroundColor Cyan }
}
if ($tfam -and $tfam -ne 'SSM') { $tcfg = Resolve-HarnessConfigForFamily -Config $tcfg -Family $tfam }
$ld = Get-LoadDbSettings -Config $tcfg
if ($ld -and (Test-DbQueryAvailable -Config $tcfg -HarnessRoot $PSScriptRoot -Settings $ld)) {
    Write-Host ''
    $famNote = ''
    if ($tfam -and $tfam -ne 'SSM') { $famNote = " [family $tfam, key $($ld.ShipmentKeyFormat)]" }
    if ($Mode -eq 'PreFlight') { Write-Host "  TMS side ($($ld.User)@$($ld.JdbcUrl))${famNote}: none of these may already be a shipment in SHPM_T" -ForegroundColor DarkGray }
    else                       { Write-Host "  TMS side ($($ld.User)@$($ld.JdbcUrl))${famNote}: every ADDed id must now be a shipment in SHPM_T" -ForegroundColor DarkGray }
    try {
        $present = Get-LoadDbShipmentPresence -Settings $ld -ShipmentNumbers $tIds -Config $tcfg -HarnessRoot $PSScriptRoot
        $tmsRan = $true
        foreach ($id in $tIds) {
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
            } elseif ($expStatusById.ContainsKey($id) -and $expStatusById[$id] -eq 'ABSENT') {
                # A modify-only id whose message DELETES the shipment (manifest
                # ExpectedStatus ABSENT - the TU Delete rows, 2026-10-27: "this
                # payload will cause it to get deleted and shipment wont
                # exist"): TMS is the authority, and the shipment must be GONE.
                $ok = -not $isThere
                $results += [pscustomobject]@{ Id = $id; Role = 'TMS'; State = $state; Expected = 'absent'; Ok = $ok }
                if (-not $ok) { $failures += "$id was to be DELETED but is still a shipment in TMS (SHPM_T.SHPM_NUM = '$key')" }
                $colour = 'Green'; if (-not $ok) { $colour = 'Red' }
                Write-Host ("  {0}  {1,-7} (TMS SHPM_T, expected absent - deleted)" -f $id, $state) -ForegroundColor $colour
            } elseif ($expStatusById.ContainsKey($id) -and $expStatusById[$id] -eq 'PRESENT') {
                $ok = $isThere
                $results += [pscustomobject]@{ Id = $id; Role = 'TMS'; State = $state; Expected = 'present'; Ok = $ok }
                if (-not $ok) { $failures += "$id was expected to be a shipment in TMS but is not (no SHPM_T.SHPM_NUM = '$key')" }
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
    Write-Host "  TMS side$(if ($tq) { " ($tq)" }): NOT checked - config.json loadDatabase is not configured (or DbQuery is unavailable). Only the PCS log was checked, which does not see WM-route messages." -ForegroundColor Yellow
}
}   # foreach TMS queue group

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
