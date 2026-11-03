<#
    New-PerformanceRun.ps1 - BUILD a performance run of one kind (owner,
    2026-10-14). Nothing is sent here: the result is out\<RunId>\ with its
    manifest, payloads and - for the kinds that work on existing shipments -
    existing-shipments.csv, the list the gate is opened on. Then, as for any
    run: Test-Payload, (PreFlight for an ADD kind), Send-Payloads.

    Kinds (Get-AllPerformanceKinds - the four built in, plus one per KIND of
    scenarios-edi.csv and of scenarios-tu.csv):

      ADD_SSM / ADD_NONSSM     N ADDs cut from the registry (-Only narrows
                               the rows cycled), generated with -RunKind
                               PERFORMANCE. Sent with Send-Payloads -MsgTypes
                               ADD; each verified in the database at its
                               landing status.
      MODIFY_SSM / MODIFY_NONSSM
                               NO ADD. N shipments the harness created that
                               EXIST in the database of -Queue, with a load,
                               at config.performance.kinds.<kind>.status (SSM
                               PLANNED, non-SSM OPEN), newest first; each gets
                               ONE MODIFY = its creating scenario's fields +
                               the modify_fields of the MODIFY scenario(s) in
                               -Only (all eligible ones when blank), cycled.
                               Sent with Send-Payloads -MsgTypes MODIFY.
      EDI_214 / EDI_990 (from the EDI sheet; since 2026-10-28 one kind per
      flow, EDI_214 = EDI 214 A + EDI214 AA, EDI_990 = EDI 990 D + EDI 990 A)
                               NO ADD. N shipments found in the database at
                               the flow's status with a carrier, dealt over
                               the kind's payloads in turn (an equal share
                               each, alternating in the send order); each
                               message is its row's payload with the row's
                               listed elements replaced by the shipment's
                               number / carrier. Sent with Send-Payloads
                               -MsgTypes MODIFY.
      TU_TENDERUPDATE / TU_PICKED / TU_DOWNLOAD / TU_CLOSED (from the TU
      sheet, scenarios-tu.csv; 2026-10-21)
                               NO ADD. N shipments that EXIST in the database
                               of -Queue at the row's status (TNRDUP:
                               TENDERED; the carrier-side events:
                               TENDER_ACCEPTED), newest first - the ones the
                               harness created, or ANY the database holds
                               when config.performance.kinds.<kind>
                               .shipmentSource is 'database' (TU_CLOSED
                               since 2026-10-27, the EDI kinds' pool); the
                               row's SSM message with the shipment number,
                               the load's carrier (TNRDUP) and the date
                               stamps (a week ahead) written into its
                               record, nothing else. Sent with Send-Payloads
                               -MsgTypes MODIFY.
      DELETE_SSM / DELETE_NONSSM (the TU sheet's Delete rows, 2026-10-27;
      DELETE_NONSSM = Delete WRS + Delete WMS, N split over them)
                               NO ADD. N shipments of ANY maker that EXIST
                               in the database of -Queue, in the row's
                               family's key shape, spread equally over
                               config.performance.tu.anyStatuses; the row's
                               DELETE (SSM / WRS) or CANCELLED (WMS) message
                               with the shipment number and, for WMS, the
                               load's brewery code and destination written
                               in. After the settle each shipment must be
                               GONE (manifest ExpectedStatus ABSENT).

    -Report lists what the database holds for the kind and writes nothing.

        .\New-PerformanceRun.ps1 -Kind MODIFY_SSM -Count 45 -Queue WM -Only S01_NON_ALC
        .\Test-Payload.ps1 -RunId <RunId>
        .\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = '',
    [Parameter(Mandatory = $true)][string] $Kind,
    [int]    $Count = 0,
    [string] $RunId = '',
    # The queue the run goes to - its label (WM / ASB / LA) or name. The
    # existing-shipment kinds look in the database THAT queue feeds.
    [string] $Queue = '',
    # ADD kinds: the registry rows to cycle. MODIFY kinds: the MODIFY
    # scenario(s) to apply. Blank = every eligible row.
    [string[]] $Only = @(),
    [string] $OutRoot  = '',
    [string] $StateDir = '',
    [string] $DbPassword = '',
    [switch] $Report
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config.json' }
if (-not $OutRoot)    { $OutRoot    = Join-Path $root 'out' }
if (-not $StateDir)   { $StateDir   = Join-Path $root 'state' }
. (Join-Path $root 'lib/Harness.Common.ps1')
. (Join-Path $root 'lib/StatusApi.Common.ps1')
. (Join-Path $root 'lib/Performance.Common.ps1')

$cfg = Import-HarnessConfig -Path $ConfigPath
$k = Get-AnyPerformanceKind -Config $cfg -Kind $Kind -HarnessRoot $root
if (-not $Report -and $Count -lt 1) { throw '-Count must be at least 1 (the number of shipments), or pass -Report' }
if (-not $RunId) { $RunId = New-RunId }
$runDir = Join-Path $OutRoot $RunId

# The queue: one name, resolved like a registry row's queue column. A kind
# that names ITS OWN queue (the Budex kinds: config.performance.budex.queue
# = PCS.WM.SCI.PAYLOAD - owner, 2026-11-03: "only for these 4") goes there
# when -Queue is blank and refuses any other queue by name.
$queueCol = $Queue.Trim()
$kindQueue = ''
if ($k.PSObject.Properties['Queue'] -and "$($k.Queue)".Trim() -ne '') { $kindQueue = "$($k.Queue)".Trim() }
if ($queueCol -eq '' -and $kindQueue -ne '') { $queueCol = $kindQueue }
if ($queueCol -eq '') { $queueCol = [string]$cfg.mq.queue }
$targets = @(Get-QueueTargets -Config $cfg -QueueColumn $queueCol)
if ($targets.Count -ne 1) { throw "-Queue '$Queue' resolves to $($targets.Count) queue(s) ($($targets -join ', ')) - a performance run goes to exactly one" }
$queueName = [string]$targets[0]
$queueLabel = Get-QueueLabel -Config $cfg -QueueName $queueName
if ($kindQueue -ne '' -and $queueName -ne $kindQueue) {
    throw "$($k.Kind) ($($k.Label)) goes to $(Get-QueueLabel -Config $cfg -QueueName $kindQueue) = $kindQueue only (config.performance.budex.queue; owner, 2026-11-03: 'only for these 4') - pass -Queue $(Get-QueueLabel -Config $cfg -QueueName $kindQueue) or leave it out, not '$Queue'"
}

$fieldMap = Import-HarnessFieldMap -Path (Join-Path $root 'fieldmap.csv')
$familyMaps = @{ 'SSM' = $fieldMap }
foreach ($fn in @(Get-HarnessFamilyNames -Config $cfg | Where-Object { $_ -ne 'SSM' })) {
    $fam = Get-HarnessFamily -Config $cfg -Name $fn -HarnessRoot $root
    if ($fam.FieldMapPath -and (Test-Path $fam.FieldMapPath)) { $familyMaps[$fn] = Import-HarnessFieldMap -Path $fam.FieldMapPath }
}
$onlyList = @($Only | ForEach-Object { [string]$_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

Write-Host "New-PerformanceRun  $($k.Kind) ($($k.Label))  run $RunId  queue $queueLabel = $queueName" -ForegroundColor White
Write-Host "  $($k.Description)" -ForegroundColor DarkGray

function Write-ExistingList {
    param([object[]] $Rows, [string] $Path)
    $Rows | Export-Csv -Path $Path -NoTypeInformation -Encoding ASCII
    Write-Host "  list     : $Path" -ForegroundColor Cyan
}

$isEdi = $k.PSObject.Properties['Edi'] -and $k.Edi
$isTu = $k.PSObject.Properties['Tu'] -and $k.Tu
$isBudex = $k.PSObject.Properties['Budex'] -and $k.Budex
function Get-PerformanceKindSource { param($Config, $KindInfo)
    # The kind's own Source when the library set one (a TU kind at ANY
    # status or whose shipments must be gone is always 'database'), else
    # the config lookup.
    if ($KindInfo.PSObject.Properties['Source'] -and "$($KindInfo.Source)" -ne '') { return [string]$KindInfo.Source }
    return (Get-PerformanceShipmentSource -Config $Config -KindInfo $KindInfo)
}

if (-not $isEdi -and -not $isTu -and $k.MsgType -eq 'ADD') {
    # ------------------------------------------------------------ ADD kinds
    $src = Get-PerformanceRegistryPath -Config $cfg -Kind $k.Kind -HarnessRoot $root
    if ($Report) {
        $rows = @(Import-HarnessScenarios -Path $src -FieldMap $fieldMap -FieldMaps $familyMaps -Config $cfg)
        foreach ($v in @(Get-PerformanceEligibleScenarios -Scenarios $rows -Kind $k.Kind -Config $cfg -HarnessRoot $root)) {
            if ($v.Eligible) { Write-Host ("  row      : {0} @{1}" -f $v.ScenarioId, $v.LandsAt) -ForegroundColor Gray }
            else { Write-Host ("  skipped  : {0} - {1}" -f $v.ScenarioId, $v.Reason) -ForegroundColor DarkGray }
        }
        return
    }
    $csv = Join-Path $runDir 'scenarios-performance.csv'
    $res = New-PerformanceRegistry -SourcePath $src -Kind $k.Kind -Count $Count -OutPath $csv -Config $cfg -FieldMap $fieldMap -FieldMaps $familyMaps -HarnessRoot $root -Only $onlyList
    Write-Host ("  registry : {0} row(s) cycling {1} -> {2}" -f $res.Count, ($res.Eligible -join ', '), $csv) -ForegroundColor Cyan
    & (Join-Path $root 'Generate-Payloads.ps1') -ConfigPath $ConfigPath -ScenarioCsv $csv -OutRoot $OutRoot -StateDir $StateDir -RunId $RunId -RunKind (Get-HarnessRunKindPerformance) -Queue $queueName
    Write-Host ''
    Write-Host 'Next:' -ForegroundColor White
    Write-Host "  .\Test-Payload.ps1 -RunId $RunId" -ForegroundColor White
    Write-Host "  .\Verify-Ids.ps1 -Mode PreFlight -RunId $RunId" -ForegroundColor White
    Write-Host "  .\Send-Payloads.ps1 -RunId $RunId -MsgTypes ADD      # the ADDs, $((Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' })))s, each verified in the database, report" -ForegroundColor White
    return
}

if ($isBudex -and -not $k.NeedsShipment) {
    # ------------------------------------------------------------ a Budex kind to the LOCATIONS (GetLocDetail, 2026-11-03)
    # No shipment, no database: N GetLocDetail requests cycling over
    # config.performance.budex.locations (owner: "Value can be GRAN, LA, STL,
    # OHCO, FCL, BLDV Choose any for performance testing and make them
    # equally used"), the kind's rows dealt in turn as well. Nothing to read
    # afterwards - the manifest rows carry no shipment.
    $rows = @($k.Rows)
    $locs = @(Get-BudexLocations -Config $cfg)
    if ($locs.Count -eq 0) { throw "config.performance.budex.locations is empty - which locations does $($k.Kind) ask about?" }
    $want = $Count; if ($Report) { $want = $locs.Count }
    Write-Host ("  locations: {0} message(s) over {1} in turn, each used equally - no shipment, no database" -f $want, ($locs -join ', ')) -ForegroundColor Cyan
    if ($rows.Count -gt 1) { Write-Host ("  dealt    : over {0} payloads in turn - {1}" -f $rows.Count, (@($rows | ForEach-Object { $_.ScenarioId }) -join ', ')) -ForegroundColor Cyan }
    $listRows = @()
    for ($i = 0; $i -lt $want; $i++) {
        $row = $rows[$i % $rows.Count]; $loc = $locs[$i % $locs.Count]
        Write-Host ("  message  : {0}  location {1}  -> {2}" -f ($i + 1), $loc, $row.ScenarioId) -ForegroundColor Gray
        $listRows += [pscustomobject]@{ ShipmentNumber = ''; LoadId = ''; Status = ''; Carrier = ''; Flow = $row.ScenarioId; Action = $row.Action; Location = $loc }
    }
    if ($Report) { Write-Host ''; Write-Host '-Report: nothing written.' -ForegroundColor Cyan; return }
    $files = Write-BudexRunFiles -Config $cfg -Rows $rows -Locations $locs -Count $Count -RunDir $runDir -RunId $RunId -Queue $queueName -QueueLabel $queueLabel
    Write-ExistingList -Rows $listRows -Path (Join-Path $runDir 'existing-shipments.csv')
    $uses = @($files.PerLocation.Keys | ForEach-Object { '{0} x {1}' -f $files.PerLocation[$_], $_ }) -join ', '
    Write-Host ("  manifest : {0} {1} message(s) - {2}; template(s) {3}" -f $files.Count, $k.Budex.Action, $uses, ($files.Templates -join ', ')) -ForegroundColor Green
    Write-Host ''
    Write-Host 'Next:' -ForegroundColor White
    Write-Host "  .\Test-Payload.ps1 -RunId $RunId" -ForegroundColor White
    Write-Host "  .\Send-Payloads.ps1 -RunId $RunId -MsgTypes MODIFY      # the requests, $((Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' })))s, report - no shipment to read, no ADD" -ForegroundColor White
    return
}

# The load database of the queue - where "exists" is decided.
$qcfg = Resolve-HarnessConfigForQueue -Config $cfg -Queue $queueName
$ldSsm = Get-LoadDbSettings -Config $qcfg
if (-not $ldSsm) { throw "no load database is configured for $queueName (config loadDatabase) - cannot tell which shipments exist" }
Write-Host "  database : $($ldSsm.User)@$($ldSsm.JdbcUrl)" -ForegroundColor Cyan

if ($isEdi) {
    # ------------------------------------------------------------ EDI kinds
    # A kind of SEVERAL rows (since 2026-10-28: EDI_214 = EDI 214 A + EDI214
    # AA, EDI_990 = EDI 990 D + EDI 990 A; owner: "combine ... sending them
    # equally") draws ONE pool of N at the kind's status - its rows share it
    # - and deals the shipments over the rows in turn (Write-EdiRunFiles),
    # so each row sends an equal share, no shipment is used twice and the
    # messages alternate in the send order. A one-row kind is as before.
    $edi = $k.Edi
    $rows = @($edi)
    if ($k.PSObject.Properties['Rows'] -and @($k.Rows).Count -gt 0) { $rows = @($k.Rows) }
    $pattern = Get-PerformanceShipmentKeyPattern -Config $cfg
    $want = $Count; if ($Report) { $want = 10 }
    Write-Host ("  looking  : {0} shipment(s) at {1} ({2}) with a carrier, newest first, key {3}" -f $want, $edi.Status, $edi.StatusId, $pattern) -ForegroundColor Cyan
    if ($rows.Count -gt 1) { Write-Host ("  dealt    : over {0} payloads in turn - {1}" -f $rows.Count, (@($rows | ForEach-Object { $_.ScenarioId }) -join ', ')) -ForegroundColor Cyan }
    $pool = @(Get-DbShipmentPool -Settings $ldSsm -StatusId $edi.StatusId -Count $want -KeyPattern $pattern -Config $qcfg -HarnessRoot $root -Password $DbPassword)
    $listRows = @(); $i = 0
    foreach ($s in $pool) {
        $row = $rows[$i % $rows.Count]; $i++
        Write-Host ("  shipment : {0}  load {1}  carrier {2}  {3}  -> {4}" -f $s.ShipmentNumber, $s.LoadId, $s.Carrier, $s.StatusName, $row.ScenarioId) -ForegroundColor Gray
        $listRows += [pscustomobject]@{ ShipmentNumber = $s.ShipmentNumber; LoadId = $s.LoadId; Status = $s.StatusName; Carrier = $s.Carrier; Flow = $row.ScenarioId; Action = $row.Action }
    }
    if ($Report) { Write-Host ''; Write-Host '-Report: nothing written.' -ForegroundColor Cyan; return }
    $files = Write-EdiRunFiles -Config $cfg -Rows $rows -Shipments $pool -RunDir $runDir -RunId $RunId -Queue $queueName -QueueLabel $queueLabel
    Write-ExistingList -Rows $listRows -Path (Join-Path $runDir 'existing-shipments.csv')
    $shares = @($files.PerRow.Keys | ForEach-Object { '{0} x {1}' -f $files.PerRow[$_], $_ }) -join ', '
    Write-Host ("  manifest : {0} {1} message(s) - {2}; template(s) {3}" -f $files.Count, $edi.Action, $shares, ($files.Templates -join ', ')) -ForegroundColor Green
} elseif ($isBudex) {
    # ------------------------------------------------------------ Budex kinds to SHIPMENTS (2026-11-03)
    # Accept/Decline, Budex Other, GetAvailable: ONE pool of N shipments of
    # ANY maker with a carrier, SSM-shaped keys, SPREAD EQUALLY over the
    # kind's statuses (TENDERED / IN_TRANSIT / TENDER_ACCEPTED - the brief's
    # "Tendered, In Transit, Accepted"; Get-DbShipmentPoolSpread, with the
    # load's date columns read along), dealt over the kind's rows in turn
    # (Write-BudexRunFiles - the EDI shape): each message is ITS row's
    # template with the load id / carrier / shipment number / status text /
    # dates written in, nothing else. Nothing is sent here.
    $rows = @($k.Rows)
    $pattern = Get-PerformanceShipmentKeyPattern -Config $cfg
    $dateCols = @(Get-BudexLoadDateColumns -Config $cfg)
    $want = $Count; if ($Report) { $want = 10 }
    $ids = @($k.StatusIds | ForEach-Object { [int]$_ })
    Write-Host ("  looking  : {0} shipment(s) of ANY maker spread over {1} with a carrier, newest first, key {2}, with the load's {3}" -f $want, $k.Status, $pattern, ($dateCols -join ' / ')) -ForegroundColor Cyan
    if ($rows.Count -gt 1) { Write-Host ("  dealt    : over {0} payloads in turn - {1}" -f $rows.Count, (@($rows | ForEach-Object { $_.ScenarioId }) -join ', ')) -ForegroundColor Cyan }
    $spread = Get-DbShipmentPoolSpread -Settings $ldSsm -StatusIds $ids -Count $want -KeyPattern $pattern -RequireCarrier $true -ExtraColumns $dateCols -Config $qcfg -HarnessRoot $root -Password $DbPassword
    $pool = @($spread.Taken)
    Write-Host ("  spread   : {0}" -f (@($spread.ByStatus.Keys | ForEach-Object { '{0} {1}' -f $spread.ByStatus[$_], $_ }) -join ', ')) -ForegroundColor Cyan
    $listRows = @(); $i = 0
    foreach ($s in $pool) {
        $row = $rows[$i % $rows.Count]; $i++
        $dateText = @($dateCols | ForEach-Object { '{0} {1}' -f $_, $(if ($s.PSObject.Properties[$_]) { "$($s.$_)" } else { '' }) }) -join '  '
        Write-Host ("  shipment : {0}  load {1}  carrier {2}  {3}  {4}  -> {5}" -f $s.ShipmentNumber, $s.LoadId, $s.Carrier, $s.StatusName, $dateText, $row.ScenarioId) -ForegroundColor Gray
        $listRows += [pscustomobject]@{ ShipmentNumber = $s.ShipmentNumber; LoadId = $s.LoadId; Status = $s.StatusName; Carrier = $s.Carrier; Flow = $row.ScenarioId; Action = $row.Action; Location = '' }
    }
    if ($Report) { Write-Host ''; Write-Host '-Report: nothing written.' -ForegroundColor Cyan; return }
    $files = Write-BudexRunFiles -Config $cfg -Rows $rows -Shipments $pool -RunDir $runDir -RunId $RunId -Queue $queueName -QueueLabel $queueLabel
    Write-ExistingList -Rows $listRows -Path (Join-Path $runDir 'existing-shipments.csv')
    $shares = @($files.PerRow.Keys | ForEach-Object { '{0} x {1}' -f $files.PerRow[$_], $_ }) -join ', '
    Write-Host ("  manifest : {0} message(s) - {1}; template(s) {2}" -f $files.Count, $shares, ($files.Templates -join ', ')) -ForegroundColor Green
} elseif ($isTu -and (Get-PerformanceKindSource -Config $cfg -KindInfo $k) -eq 'database') {
    # ------------------------------------------------------------ TU kinds from the DATABASE
    # config.performance.kinds.<kind>.shipmentSource = database (TU_CLOSED
    # since 2026-10-27; owner: "for closed its checking only the harness
    # sent add, check db and find any tender accepted shipments"): ANY
    # shipment the queue's database holds at the row's status with an
    # SSM-shaped key, newest first - the EDI kinds' pool - whoever made it.
    # A row that writes the carrier takes only loads that have one (never
    # defaulted); a row that does not takes any load at the status.
    # A kind of SEVERAL rows (DELETE_NONSSM = Delete WRS + Delete WMS, each
    # its own family) splits N over its rows, the first rows taking the
    # remainder; each row looks in the database with ITS family's key shape
    # (W<8>_1, R14<6>) and, at ANY status, spreads its share equally over
    # config.performance.tu.anyStatuses (Get-DbShipmentPoolSpread). Nothing
    # is sent here.
    $rows = @($k.Tu)
    if ($k.PSObject.Properties['Rows'] -and @($k.Rows).Count -gt 0) { $rows = @($k.Rows) }
    $want = $Count; if ($Report) { $want = 10 }
    $shares = @(); $base = [Math]::Floor($want / $rows.Count); $extra = $want - ($base * $rows.Count)
    for ($i = 0; $i -lt $rows.Count; $i++) { $n = $base; if ($i -lt $extra) { $n++ }; $shares += $n }
    $listRows = @(); $total = 0; $first = $true
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $tu = $rows[$i]
        $share = [int]$shares[$i]
        if ($share -lt 1) { Write-Host ("  row      : {0} ({1}) - no share of {2} (more rows than shipments asked)" -f $tu.ScenarioId, $tu.Family, $want) -ForegroundColor DarkGray; continue }
        $fcfg = $qcfg
        if ($tu.Family -ne 'SSM') { $fcfg = Resolve-HarnessConfigForFamily -Config $qcfg -Family $tu.Family }
        $ld = Get-LoadDbSettings -Config $fcfg
        $shape = Get-ShipmentKeyShape -KeyFormat ([string]$ld.ShipmentKeyFormat) -IdWidth ([int]$tu.IdWidth)
        $needCarrier = Test-TuNeedsCarrier $tu
        $carrierText = ''; if ($needCarrier) { $carrierText = ' with a carrier' }
        $pool = @()
        if ($tu.Status -eq 'ANY') {
            $ids = @(Get-TuAnyStatusIds -Config $cfg)
            $names = Get-HarnessStatusIdMap -Config $cfg
            Write-Host ("  looking  : {0} {1} shipment(s) of ANY maker spread over {2}{3}, newest first, key {4}" -f $share, $tu.Family, (@($ids | ForEach-Object { $names[[string]$_] }) -join ' / '), $carrierText, $shape.Pattern) -ForegroundColor Cyan
            $spread = Get-DbShipmentPoolSpread -Settings $ld -StatusIds $ids -Count $share -KeyPattern $shape.Pattern -KeyLike $shape.Like -RequireCarrier $needCarrier -Config $fcfg -HarnessRoot $root -Password $DbPassword
            $pool = @($spread.Taken)
            Write-Host ("  spread   : {0}" -f (@($spread.ByStatus.Keys | ForEach-Object { '{0} {1}' -f $spread.ByStatus[$_], $_ }) -join ', ')) -ForegroundColor Cyan
        } else {
            Write-Host ("  looking  : {0} {1} shipment(s) of ANY maker at {2} ({3}){4}, newest first, key {5}" -f $share, $tu.Family, $tu.Status, $tu.StatusId, $carrierText, $shape.Pattern) -ForegroundColor Cyan
            $pool = @(Get-DbShipmentPool -Settings $ld -StatusId $tu.StatusId -Count $share -KeyPattern $shape.Pattern -KeyLike $shape.Like -Config $fcfg -HarnessRoot $root -Password $DbPassword -RequireCarrier $needCarrier)
        }
        foreach ($s in $pool) { Write-Host ("  shipment : {0}  {1}  load {2}  carrier {3}  {4}" -f $s.ShipmentNumber, $s.Key, $s.LoadId, $s.Carrier, $s.StatusName) -ForegroundColor Gray }
        if ($Report) { continue }
        $files = Write-TuRunFiles -Config $cfg -Tu $tu -Shipments $pool -RunDir $runDir -RunId $RunId -Queue $queueName -QueueLabel $queueLabel -Append:(-not $first)
        $first = $false; $total += $files.Count
        $listRows += @($pool | ForEach-Object { [pscustomobject]@{ ShipmentNumber = $_.ShipmentNumber; LoadId = $_.LoadId; Status = $_.StatusName; Carrier = $_.Carrier; Flow = $tu.ScenarioId; Action = $tu.Action; Family = $tu.Family; Creator = '(any - database)'; CreatedIn = '' } })
        Write-Host ("  manifest : {0} {1} message(s) ({2}), template {3}{4}" -f $files.Count, $tu.Action, $tu.Family, $files.Template, $(if ($k.ExpectAbsent) { ' - each shipment must be GONE afterwards' } else { '' })) -ForegroundColor Green
    }
    if ($Report) { Write-Host ''; Write-Host '-Report: nothing written.' -ForegroundColor Cyan; return }
    if ($total -eq 0) { throw "nothing to send: no row of $($k.Kind) got a share of $want" }
    Write-ExistingList -Rows $listRows -Path (Join-Path $runDir 'existing-shipments.csv')
    Write-Host ''
    Write-Host 'Next:' -ForegroundColor White
    Write-Host "  .\Test-Payload.ps1 -RunId $RunId" -ForegroundColor White
    Write-Host "  .\Send-Payloads.ps1 -RunId $RunId -MsgTypes MODIFY      # the messages, $((Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' })))s, status read, report - no ADD" -ForegroundColor White
} else {
    # ------------------------------------------------------------ MODIFY and TU kinds: existing HARNESS-MADE shipments
    # Both work on shipments the HARNESS created that exist in the queue's
    # database at the kind's status: a MODIFY kind repeats the creator's
    # record with one change, a TU kind (2026-10-21) sends the row's status
    # message (TNRDUP / PICKED / DOWNLD / CLOSED) with the shipment's number,
    # the load's carrier and shifted dates written into the row's template.
    # (A TU kind whose shipmentSource is 'database' took the branch above.)
    if (-not $isTu -and (Get-PerformanceShipmentSource -Config $cfg -KindInfo $k) -eq 'database') {
        throw "config.performance: shipmentSource 'database' is for TU kinds only - a $($k.Kind) MODIFY repeats the creating scenario's record, which only a harness-made shipment has"
    }
    $status = Get-PerformanceKindStatus -Config $cfg -KindInfo $k
    if (-not $status) { throw "config.performance.kinds.$($k.Kind).status is not set - which status must the shipments be at?" }
    $families = @('SSM')
    if ($k.RegistryKey -eq 'modifyNonSsm') { $families = @(Get-HarnessFamilyNames -Config $cfg | Where-Object { $_ -ne 'SSM' }) }
    $selArgs = @{}
    if ($isTu) {
        # A TU message repeats nothing of the creating scenario, so the
        # creator need not be on file; a row that writes the carrier skips a
        # load without one (never defaulted).
        $selArgs['AnyCreator'] = $true
        if (Test-TuNeedsCarrier $k.Tu) { $selArgs['RequireCarrier'] = $true }
    }
    Write-Host ("  looking  : harness-made {0} shipment(s) in the database at {1} with a load{2}, newest first" -f ($families -join ' / '), $status, $(if ($selArgs.ContainsKey('RequireCarrier')) { ' and a carrier' } else { '' })) -ForegroundColor Cyan
    $created = @(Get-HarnessCreatedShipments -OutRoot $OutRoot -Families $families -Config $cfg -HarnessRoot $root)
    Write-Host ("  found    : {0} shipment(s) the harness ADDed (out\*\manifest.csv)" -f $created.Count) -ForegroundColor DarkGray
    $db = @{}
    foreach ($fam in @($created | ForEach-Object { $_.Family } | Sort-Object -Unique)) {
        $fcfg = $qcfg
        if ($fam -ne 'SSM') { $fcfg = Resolve-HarnessConfigForFamily -Config $qcfg -Family $fam }
        $ld = Get-LoadDbSettings -Config $fcfg
        $ids = @($created | Where-Object { $_.Family -eq $fam } | ForEach-Object { $_.ShipmentNumber })
        $part = Get-ExistingShipmentsFromDb -Settings $ld -ShipmentNumbers $ids -Config $fcfg -HarnessRoot $root -Password $DbPassword
        foreach ($key in $part.Keys) { $db[$key] = $part[$key] }
    }
    $sel = Select-ExistingShipments -Created $created -DbRows $db -Status $status -Count $Count @selArgs
    $byStatus = @($sel.ByStatus.Keys | Sort-Object | ForEach-Object { '{0} {1}' -f $sel.ByStatus[$_], $_ }) -join ', '
    Write-Host ("  in db    : {0} usable at {1}; {2} not in the database or without a load; {3} at another status ({4}); {5} whose creating scenario is not on file; {6} without a carrier" -f
        @($sel.Taken).Count, $status, $sel.Why['not in the database (or no load)'], $sel.Why['at another status'], $byStatus, $sel.Why['creating scenario not on file'], $sel.Why['no carrier on the load']) -ForegroundColor Cyan
    foreach ($s in @($sel.Taken)) { Write-Host ("  shipment : {0}  load {1}  carrier {2}  {3}  created by {4} in {5}" -f $s.ShipmentNumber, $s.LoadId, $s.Carrier, $s.StatusName, $s.ScenarioId, $s.RunId) -ForegroundColor Gray }
    if ($Report) { Write-Host ''; Write-Host '-Report: nothing written.' -ForegroundColor Cyan; return }
    if (@($sel.Taken).Count -lt $Count) {
        $remedy = 'Send ADDs first (the {0} kind) or lower the count.' -f $(if ($k.RegistryKey -eq 'modifyNonSsm') { 'ADD non-SSM' } else { 'ADD SSM' })
        # A harness-made shipment reaches TENDERED / TENDER_ACCEPTED only
        # through a regression run's status push: an ADD alone lands at
        # PLANNED.
        if ($isTu) { $remedy = "Run a regression (Full regression / Single test) whose cases are pushed to $status, or lower the count." }
        throw ("only {0} harness-made shipment(s) exist in {1} at {2} with a load{6}, {3} asked ({4} at another status: {5}). {7}" -f
            @($sel.Taken).Count, $queueName, $status, $Count, $sel.Why['at another status'], $byStatus, $(if ($selArgs.ContainsKey('RequireCarrier')) { ' and a carrier' } else { '' }), $remedy)
    }
    if ($isTu) {
        # -------------------------------------------------------- TU kinds
        $tu = $k.Tu
        $files = Write-TuRunFiles -Config $cfg -Tu $tu -Shipments $sel.Taken -RunDir $runDir -RunId $RunId -Queue $queueName -QueueLabel $queueLabel
        Write-ExistingList -Rows @($sel.Taken | ForEach-Object { [pscustomobject]@{ ShipmentNumber = $_.ShipmentNumber; LoadId = $_.LoadId; Status = $_.StatusName; Carrier = $_.Carrier; Flow = $tu.ScenarioId; Action = $tu.Action; Creator = $_.ScenarioId; CreatedIn = $_.RunId } }) -Path (Join-Path $runDir 'existing-shipments.csv')
        Write-Host ("  manifest : {0} {1} message(s), template {2}" -f $files.Count, $tu.Action, $files.Template) -ForegroundColor Green
        Write-Host ''
        Write-Host 'Next:' -ForegroundColor White
        Write-Host "  .\Test-Payload.ps1 -RunId $RunId" -ForegroundColor White
        Write-Host "  .\Send-Payloads.ps1 -RunId $RunId -MsgTypes MODIFY      # the messages, $((Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' })))s, status read, report - no ADD" -ForegroundColor White
        return
    }
    # The MODIFY scenario(s) to apply: the kind's registry, its MODIFY-eligible rows, narrowed by -Only.
    $src = Get-PerformanceRegistryPath -Config $cfg -Kind $k.Kind -HarnessRoot $root
    $rows = @(Import-HarnessScenarios -Path $src -FieldMap $fieldMap -FieldMaps $familyMaps -Config $cfg)
    $checked = @(Get-PerformanceEligibleScenarios -Scenarios $rows -Kind $k.Kind -Config $cfg -HarnessRoot $root)
    $mods = @($checked | Where-Object { $_.Eligible } | ForEach-Object { $_.Scenario })
    if ($onlyList.Count -gt 0) {
        foreach ($w in $onlyList) {
            if (@($mods | Where-Object { $_.ScenarioId -eq $w }).Count -eq 0) {
                $why = @($checked | Where-Object { $_.ScenarioId -eq $w } | ForEach-Object { $_.Reason })
                if ($why.Count -gt 0) { throw "-Only names $w, which cannot be applied as a performance MODIFY: $($why[0])" }
                throw "-Only names $w, which is not in $src"
            }
        }
        $mods = @($mods | Where-Object { $onlyList -contains $_.ScenarioId })
    }
    if ($mods.Count -eq 0) { throw "no MODIFY scenario to apply from $src" }
    Write-Host ("  modify   : {0} cycled over the shipments" -f (@($mods | ForEach-Object { $_.ScenarioId }) -join ', ')) -ForegroundColor Cyan
    $columns = @()
    foreach ($r in @(Import-Csv -Path $src | Select-Object -First 1)) { $columns = @($r.PSObject.Properties | ForEach-Object { [string]$_.Name }) }
    $csv = Join-Path $runDir 'scenarios-performance.csv'
    $reg = New-ExistingShipmentRegistry -Existing $sel.Taken -ModifyScenarios $mods -Status $status -OutPath $csv -Columns $columns -Config $cfg -FieldMap $fieldMap -FieldMaps $familyMaps
    Write-Host ("  registry : {0} MODIFY-only row(s) -> {1}" -f $reg.Count, $csv) -ForegroundColor Cyan
    Write-ExistingList -Rows @($reg.Rows) -Path (Join-Path $runDir 'existing-shipments.csv')
    & (Join-Path $root 'Generate-Payloads.ps1') -ConfigPath $ConfigPath -ScenarioCsv $csv -OutRoot $OutRoot -StateDir $StateDir -RunId $RunId -RunKind (Get-HarnessRunKindPerformance) -Queue $queueName
}

Write-Host ''
Write-Host 'Next:' -ForegroundColor White
Write-Host "  .\Test-Payload.ps1 -RunId $RunId" -ForegroundColor White
Write-Host "  .\Send-Payloads.ps1 -RunId $RunId -MsgTypes MODIFY      # the messages, $((Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' })))s, status read, report - no ADD" -ForegroundColor White
