<#
    Generate-Payloads.ps1

    Renders every scenario's ADD + MODIFY (and optional second MODIFY) by
    editing the baseline record at byte offsets, writes them under
    out/<RunId>/ exactly as they will be sent, and emits manifest.csv.

    Generation is OFFLINE - no MQ, no Oracle (guardrail 11). Only
    Send-Payloads.ps1 and Verify-Ids.ps1 need connectivity.

    Pipeline:   Generate-Payloads -> Test-Payload -> Send-Payloads -> Verify-Ids

    Guardrails enforced here:
      1. any edit that changes the record's total length fails the run
      2. a value longer than its field throws rather than truncating
      3. an unresolved {{TOKEN}} fails the run
      4. a field name not in fieldmap.csv fails the run
      5. a duplicate scenario_id fails the run
      -  the date business rule (future dates, delivery after pickup) fails the
         run unless the scenario sets allow_invalid_dates=Y

    Shipment ids come from the single-use pool state/id-pool.txt when present
    (see New-ShipmentIds.ps1), else from the persisted watermark
    state/next_id.txt. Ids are burned at allocation time, never recycled.

    Examples
      .\Generate-Payloads.ps1
      .\Generate-Payloads.ps1 -ScenarioCsv .\scenarios.csv -RunId run-smoke-01
#>
[CmdletBinding()]
param(
    [string] $ConfigPath   = '',
    [string] $ScenarioCsv  = '',
    [string] $FieldMapPath = '',
    [string] $TemplatesDir = '',
    [string] $OutRoot      = '',
    [string] $StateDir     = '',
    [string] $RunId        = '',

    # Restrict the run to these scenario ids. The filter runs BEFORE id
    # allocation, so unselected scenarios cost no shipment numbers - ids are
    # burned at allocation and never recycled.
    [string[]] $Only       = @(),
    # Which operational statuses this run covers. Blank = every settable
    # status, which is the full matrix. Naming one is how single-test mode
    # pins a run to a single status; it is a parameter rather than UI-side
    # logic so a headless run can do exactly the same thing.
    [string[]] $Statuses = @(),
    # Which queue side this run targets: blank = each row's own queue column
    # (the registry says WM everywhere); LA / WM / ASB / BOTH / a full queue
    # name overrides every row for this run. It is a parameter rather than
    # UI-side logic so a headless run can pick the side the same way the
    # window does (owner, 2026-09-07: "give option between these two").
    [string] $Queue = '',
    # What kind of run this is: blank = an ordinary regression / single-test
    # run; PERFORMANCE = a performance run (owner, 2026-10-14) cut by
    # tools\New-PerformanceRegistry.ps1 - stamped into every manifest row's
    # RunKind column so Send-Payloads applies timing.performanceSettleSeconds
    # (40 s after the ADDs and after the MODIFYs) in place of every other
    # wait rule. A parameter, not a registry column, so the same registry
    # file could be run either way headless.
    [string] $RunKind = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $ScenarioCsv) { $ScenarioCsv = Join-Path $PSScriptRoot 'scenarios.csv' }
if (-not $FieldMapPath) { $FieldMapPath = Join-Path $PSScriptRoot 'fieldmap.csv' }
if (-not $TemplatesDir) { $TemplatesDir = Join-Path $PSScriptRoot 'templates' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
if (-not $StateDir) { $StateDir = Join-Path $PSScriptRoot 'state' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')
. (Join-Path $PSScriptRoot 'lib/StatusApi.Common.ps1')   # Get-StatusApiOperationGap: can each case's queue drive its status walk? (2026-10-13)

$cfg       = Import-HarnessConfig -Path $ConfigPath
$fieldMap  = Import-HarnessFieldMap -Path $FieldMapPath
$baselines = Read-BaselineRecords -TemplatesDir $TemplatesDir -Config $cfg
$template  = [System.IO.File]::ReadAllText((Join-Path $TemplatesDir 'envelope.xml'))

# MESSAGE FAMILIES (2026-10-06): a row's `family` column picks its message
# shape - envelope, field map, baseline, id band, where the id sits. The SSM
# family (blank) is the map / baseline / template loaded above, from this
# script's own parameters as always; every other family's assets come from
# config.families through the library, read once and cached. Nothing about
# the shipped registry moves.
$familyByName = @{}
$assetsByFamily = @{}
function Get-FamilyInfo { param([string]$Name)
    $n = $Name; if (-not $n) { $n = 'SSM' }
    if (-not $familyByName.ContainsKey($n)) { $familyByName[$n] = Get-HarnessFamily -Config $cfg -Name $n -HarnessRoot $PSScriptRoot }
    return $familyByName[$n]
}
function Get-FamilyAssets { param([string]$Name)
    $fam = Get-FamilyInfo $Name
    if (-not $assetsByFamily.ContainsKey($fam.Name)) {
        if ($fam.IsDefault) {
            $assetsByFamily[$fam.Name] = [pscustomobject]@{ Family = $fam; FieldMap = $fieldMap; Baselines = $baselines; Template = $template }
        } else {
            $assetsByFamily[$fam.Name] = Get-HarnessFamilyAssets -Family $fam -Config $cfg
        }
    }
    return $assetsByFamily[$fam.Name]
}
# The field maps of every family the CSV names, so the loader can width-check
# each row against its own map before a single id is burned.
$fieldMapsByFamily = @{ 'SSM' = $fieldMap }
if (Test-Path $ScenarioCsv) {
    foreach ($fcol in @(Import-Csv -Path $ScenarioCsv | ForEach-Object { (Get-RowValue $_ 'family').Trim() } | Where-Object { $_ } | Sort-Object -Unique)) {
        $famX = Get-FamilyInfo $fcol
        if (-not $famX.IsDefault) { $fieldMapsByFamily[$famX.Name] = (Get-FamilyAssets $famX.Name).FieldMap }
    }
}

if (-not $RunId) { $RunId = New-RunId }
$runDir = Join-Path $OutRoot $RunId
if (Test-Path (Join-Path $runDir 'manifest.csv')) {
    throw "run '$RunId' already has a manifest under $runDir - pick a new RunId rather than overwriting a run"
}
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

Write-Host ''
Write-Host "Generate-Payloads  RunId $RunId" -ForegroundColor White
Write-Host "  scenarios: $ScenarioCsv" -ForegroundColor DarkGray
Write-Host "  baseline : $($baselines.Modify.Length) chars (MODIFY)$(if ($baselines.Add.Length -ne $baselines.Modify.Length -or -not [object]::ReferenceEquals($baselines.Add,$baselines.Modify)) { ', separate ADD baseline' })" -ForegroundColor DarkGray
foreach ($fk in @($assetsByFamily.Keys | Where-Object { $_ -ne 'SSM' } | Sort-Object)) {
    $fa = $assetsByFamily[$fk]
    Write-Host ("  family   : {0} - {1}-char baseline {2}, field map {3}, ids {4} digits from {5}" -f $fk, $fa.Baselines.Modify.Length, $fa.BaselinePath, (Split-Path $fa.FieldMapPath -Leaf), $fa.Family.IdWidth, $fa.Family.IdStateFile) -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- scenarios
# The loader validates EVERY row - duplicate ids, unknown field names,
# over-wide values, enabled, queue, required_status, action_sequence,
# modify_ship_id, delay_seconds, expected_status - and names the CSV row it
# failed on. It runs BEFORE id allocation on purpose: ids are burned at
# allocation time and never recycled, so a bad file must fail at zero cost.
$allScenarios = @(Import-HarnessScenarios -Path $ScenarioCsv -FieldMap $fieldMap -FieldMaps $fieldMapsByFamily -Config $cfg -IncludeDisabled)
$scenarios    = @($allScenarios | Where-Object { $_.Enabled })
$disabled     = @($allScenarios | Where-Object { -not $_.Enabled })
if ($disabled.Count -gt 0) {
    Write-Host "  disabled : $($disabled.Count) scenario(s) skipped ($(@($disabled | ForEach-Object { $_.ScenarioId }) -join ', '))" -ForegroundColor DarkGray
}

# -Only, applied before id allocation so an unselected scenario costs nothing.
if ($Only.Count -gt 0) {
    $wanted = @{}
    # Under `powershell.exe -File` (the runbook's launch shape) "S01,S02" arrives
    # as ONE string, not an array - split it, as Send-Payloads does for -MsgTypes.
    foreach ($o in @($Only | ForEach-Object { [string]$_ -split ',' })) { if ($o.Trim()) { $wanted[$o.Trim()] = $true } }
    $known = @{}
    foreach ($s in $allScenarios) { $known[$s.ScenarioId] = $true }
    foreach ($o in $wanted.Keys) {
        if (-not $known.ContainsKey($o)) { throw "-Only names scenario '$o', which is not in $ScenarioCsv" }
    }
    $scenarios = @($scenarios | Where-Object { $wanted.ContainsKey($_.ScenarioId) })
    Write-Host "  only     : $($scenarios.Count) scenario(s) selected" -ForegroundColor Cyan
}

if ($scenarios.Count -eq 0) { throw "no enabled scenarios in $ScenarioCsv" }

# ---------------------------------------------------------------- the matrix
# A full regression is the MATRIX of scenarios x settable operational
# statuses: every scenario runs against every status it is applicable to, and
# each scenario x status pair is its own test case with its own shipment id.
# -Statuses narrows the run; blank means every settable status.
$runStatuses = @()
$validStatuses = Get-HarnessOperationalStatuses
if ($Statuses.Count -gt 0) {
    foreach ($st in $Statuses) {
        $t = $st.Trim().ToUpper()
        if ($t -eq '') { continue }
        if ($validStatuses -notcontains $t) {
            throw "-Statuses must name settable statuses ($($validStatuses -join ', ')) - got '$st'"
        }
        if ($runStatuses -notcontains $t) { $runStatuses += $t }
    }
    if ($runStatuses.Count -eq 0) { throw '-Statuses names no statuses' }
} else {
    $runStatuses = @($validStatuses)
}
Write-Host "  statuses : $($runStatuses -join ', ')" -ForegroundColor Cyan

# Run kind (2026-10-14): blank or PERFORMANCE, refused by name otherwise -
# a misspelt kind would silently give a performance feed the regression waits.
$RunKind = $RunKind.Trim().ToUpper()
if ((Get-HarnessRunKinds) -notcontains $RunKind) {
    throw "-RunKind must be blank or $(@(Get-HarnessRunKinds | Where-Object { $_ }) -join ' / ') - got '$RunKind'"
}
if ($RunKind) { Write-Host "  run kind : $RunKind - Send-Payloads waits timing.performanceSettleSeconds after the ADDs and after the MODIFYs; every case at its landing status" -ForegroundColor Cyan }

# -Queue: resolved through the same rule as a row's queue column, so LA / WM /
# ASB / BOTH / a full name all work and a typo fails here, before any id is burned.
$queueOverride = $Queue.Trim()
if ($queueOverride -ne '') {
    $resolved = @(Get-QueueTargets -Config $cfg -QueueColumn $queueOverride)
    Write-Host ("  queue    : {0} (-Queue overrides every row's queue column)" -f (@($resolved | ForEach-Object { '{0} ({1})' -f $_, (Get-QueueLabel -Config $cfg -QueueName $_) }) -join ' + ')) -ForegroundColor Cyan
}

# ---------------------------------------------------------------- id demand
# One id per test case (scenario x status) per queue side; a NEW
# modify_ship_id consumes one more.
$plan = @()
foreach ($st in $runStatuses) {
    foreach ($s in $scenarios) {
        # A scenario unique to one status only runs there.
        if ($s.ApplicableStatuses -notcontains $st) { continue }
        $queueColumn = $s.Queue
        if ($queueOverride -ne '') { $queueColumn = $queueOverride }
        foreach ($q in @(Get-QueueTargets -Config $cfg -QueueColumn $queueColumn)) {
            $plan += [pscustomobject]@{
                Scenario   = $s
                ScenarioId = $s.ScenarioId
                Status     = $st
                TestCaseId = (Get-TestCaseId -ScenarioId $s.ScenarioId -Status $st)
                Queue      = $q
            }
        }
    }
}
if ($plan.Count -eq 0) {
    throw ("no test cases: none of the selected scenarios are applicable to $($runStatuses -join ', '). " +
           'Check the applicable_statuses column.')
}
Write-Host "  cases    : $($plan.Count) (scenario x status x queue side)" -ForegroundColor Cyan

# Every case's status walk must be one the status API of ITS queue can
# drive - asked here, BEFORE an id is allocated or a file written
# (2026-10-13: run-20261013-144723 and run-20261013-152009 each burned four
# WRS ids on the SOAP-side queue, whose TS1 service had no setLoadToPlanned,
# the first step up from OPEN; the Azure JSON API was on the other queue -
# since 2026-11-02 the SOAP side has it once config.statusApi.operations.
# setLoadToPlanned names the operation).
# The same lib question Send-Payloads asks again before its first ADD; the
# message names the queue to use (-Queue / the UI's Queue box).
$gapCases = @($plan | ForEach-Object { [pscustomobject]@{ TestCaseId = $_.TestCaseId; Status = $_.Status; Queue = $_.Queue; Family = [string]$_.Scenario.Family } })
$gap = Get-StatusApiOperationGap -Config $cfg -Cases $gapCases -HarnessRoot $PSScriptRoot -Consequence 'No payload was written and no shipment id was allocated.'
if ($gap) { throw "this run's $gap" }
# One id queue PER FAMILY: the SSM band (pool, then next_id.txt) as always;
# a configured family its own band and watermark file (2026-10-06).
function Test-PlanNeedsOwnId {
    # $false for a MODIFY-only case aimed at a fixed shipment: its messages
    # carry modify_ship_id and nothing of its own is ever ADDed.
    param($Plan)
    $seq = @($Plan.Scenario.ActionSequence)
    if ($seq -contains 'ADD') { return $true }
    $m = [string]$Plan.Scenario.ModifyShipId
    if ($m -eq '' -or $m -ceq 'NEW') { return $true }
    return $false
}
$idsNeededByFamily = [ordered]@{}
foreach ($p in $plan) {
    $fk = [string](Get-FamilyInfo $p.Scenario.Family).Name
    if (-not $idsNeededByFamily.Contains($fk)) { $idsNeededByFamily[$fk] = 0 }
    # A MODIFY-only row aimed at a FIXED shipment (modify_ship_id = digits,
    # no ADD in its sequence - a performance run on existing shipments,
    # 2026-10-14) needs no id of its own: ids are burned and never
    # recycled, so none is drawn for it.
    if (-not (Test-PlanNeedsOwnId $p)) { continue }
    $idsNeededByFamily[$fk]++
    if ($p.Scenario.ModifyShipId -ceq 'NEW') { $idsNeededByFamily[$fk]++ }
}
$idQueues = @{}
$idsNeeded = 0
foreach ($fk in @($idsNeededByFamily.Keys)) {
    $q = New-Object System.Collections.Queue
    if ([int]$idsNeededByFamily[$fk] -gt 0) {
        foreach ($id in @(Reserve-ShipmentIds -Config $cfg -StateDir $StateDir -Count ([int]$idsNeededByFamily[$fk]) -Family (Get-FamilyInfo $fk))) { $q.Enqueue($id) }
    }
    $idQueues[$fk] = $q
    $idsNeeded += [int]$idsNeededByFamily[$fk]
}
Write-Host ("  ids      : {0} allocated ({1} scenario-sides){2}" -f $idsNeeded, $plan.Count,
    $(if ($idsNeededByFamily.Count -gt 1) { ' - ' + (@($idsNeededByFamily.Keys | ForEach-Object { '{0} x {1}' -f $idsNeededByFamily[$_], $_ }) -join ', ') } else { '' })) -ForegroundColor DarkGray

# ---------------------------------------------------------------- helpers
function Get-ConfigFieldDefaults {
    param($Section)   # a config object like fieldDefaults / fieldDefaultsAdd
    $pairs = @()
    if ($null -eq $Section) { return $pairs }
    foreach ($p in $Section.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }
        $pairs += [pscustomobject]@{ Field = $p.Name; Value = [string]$p.Value }
    }
    return $pairs
}

$defaultsBoth   = @(Get-ConfigFieldDefaults -Section $cfg.fieldDefaults)
$defaultsAdd    = @(Get-ConfigFieldDefaults -Section $cfg.fieldDefaultsAdd)
$defaultsModify = @(Get-ConfigFieldDefaults -Section $cfg.fieldDefaultsModify)

function New-RecordFromBaseline {
    # -FieldMap / -Family (2026-10-06): the row's own family's map and its
    # derived-field rule; absent = the SSM map and config.record.derivedFields.
    param([string]$Baseline, $FieldPairs, [hashtable]$TokenMap, [bool]$AllowInvalidDates, [hashtable]$FieldMap, $Family)
    if (-not $FieldMap) { $FieldMap = $fieldMap }

    # Last write wins, but insertion order is kept for the AppliedFields proof.
    $resolved = [ordered]@{}
    foreach ($pair in $FieldPairs) {
        $resolved[$pair.Field] = Resolve-HarnessTokens -Text ([string]$pair.Value) -TokenMap $TokenMap
    }

    # Date business rule (hard fail unless the scenario opts out).
    $ht = @{}
    foreach ($k in $resolved.Keys) { $ht[$k] = $resolved[$k] }
    $dateIssues = @(Test-HarnessDateRule -Fields $ht)
    foreach ($issue in $dateIssues) {
        if ($AllowInvalidDates) { Write-Host "    warning: $issue" -ForegroundColor Yellow }
        else { throw "$issue  (set allow_invalid_dates=Y on the scenario if this is deliberate)" }
    }

    $rec = $Baseline
    foreach ($k in $resolved.Keys) {
        $rec = Set-RecordField -Record $rec -FieldMap $FieldMap -Name $k -Value ([string]$resolved[$k])
    }

    # Derived fields (config record.derivedFields): a field that must ALWAYS
    # equal another - DATE_197 (the pull date) equals the pickup date, by the
    # owner's rule of 2026-09-03. Read from the record AFTER the edits above,
    # so it follows whatever the pickup became on this message: today on an
    # ADD whose pickup is today, moved on a date-change MODIFY, unchanged
    # otherwise. An explicit value from the scenario or a defaults block wins.
    # Written only when it actually differs, so an untouched baseline stays
    # byte-identical - but when written it goes into AppliedFields, because
    # Test-Payload must be able to account for every changed byte.
    $derivedSection = $null
    if ($Family -and -not $Family.IsDefault) { $derivedSection = $Family.DerivedFields }
    elseif ($cfg.record.PSObject.Properties['derivedFields']) { $derivedSection = $cfg.record.derivedFields }
    if ($derivedSection) {
        foreach ($dp in $derivedSection.PSObject.Properties) {
            if ($dp.Name -like '_*') { continue }
            $target = [string]$dp.Name; $source = [string]$dp.Value
            if ($resolved.Contains($target)) { continue }        # explicit wins
            if (-not $FieldMap.ContainsKey($target)) { throw "record.derivedFields: '$target' is not in fieldmap.csv" }
            if (-not $FieldMap.ContainsKey($source)) { throw "record.derivedFields: source '$source' for '$target' is not in fieldmap.csv" }
            $want = Get-RecordField $rec $FieldMap $source
            if ((Get-RecordField $rec $FieldMap $target) -ne $want) {
                $rec = Set-RecordField -Record $rec -FieldMap $FieldMap -Name $target -Value $want
                $resolved[$target] = $want
            }
        }
    }

    # Guardrail 1: the single most important check in the generator.
    if ($cfg.record.enforceLength -and $rec.Length -ne $Baseline.Length) {
        throw "record length changed from $($Baseline.Length) to $($rec.Length) - an edit altered the record width"
    }
    return [pscustomobject]@{
        Record        = $rec
        AppliedFields = (@($resolved.Keys) -join ';')
    }
}

# ---------------------------------------------------------------- generate
$manifest = @()
$seq = 0
$defaultGap  = [int]$cfg.timing.addToModifyDelaySeconds
$scenarioGap = [int]$cfg.timing.scenarioGapSeconds

for ($pi = 0; $pi -lt $plan.Count; $pi++) {
    $p   = $plan[$pi]
    $s   = $p.Scenario
    $sid = $p.ScenarioId
    $queueLabel = Get-QueueLabel -Config $cfg -QueueName $p.Queue

    # The row's family: its assets (map, baseline, envelope), its id queue,
    # its Action strings and - for a non-SSM family - its id fields in place
    # of config.fieldDefaults (SHIP_NUM_A / SHIP_NUM_B are SSM fields).
    $family  = Get-FamilyInfo $s.Family
    $assets  = Get-FamilyAssets $family.Name
    $famMap  = $assets.FieldMap
    $idQueue = $idQueues[$family.Name]

    $shipId = ''
    if (Test-PlanNeedsOwnId $p) { $shipId = [string]$idQueue.Dequeue() }
    else { $shipId = [string]$s.ModifyShipId }          # a MODIFY-only case on an existing shipment: no id of its own
    $modShipId = $shipId
    if ($s.ModifyShipId -ceq 'NEW') { $modShipId = [string]$idQueue.Dequeue() }
    elseif ($s.ModifyShipId -ne '') { $modShipId = $s.ModifyShipId }

    $gap = $defaultGap
    if ($s.DelaySeconds -ne '') { $gap = [int]$s.DelaySeconds }

    $allowInvalid = $s.AllowInvalidDates
    $scenarioName = $s.Name
    $expStatus    = $s.ExpectedStatus
    $reqStatus    = $p.Status          # this case's status, not the scenario's
    $testCaseId   = $p.TestCaseId

    $sharedPairs  = @(ConvertFrom-FieldSpec -Text (Get-RowValue $s.Row0 'fields'))
    $addPairs     = @(ConvertFrom-FieldSpec -Text (Get-RowValue $s.Row0 'add_fields'))

    # Message plan for this scenario-side, in the order action_sequence asks
    # for. Each MODIFYn stacks on top of the previous MODIFY's edits - it is
    # the n-th MODIFY of the in-a-row shape, not an independent message, so
    # a later MODIFY's pairs are applied AFTER every earlier one's.
    $famBoth = $defaultsBoth; $famAdd = $defaultsAdd; $famModify = $defaultsModify
    if (-not $family.IsDefault) {
        $famBoth = @(Get-FamilyIdFieldDefaults -Family $family); $famAdd = @(); $famModify = @()
        # A family whose action is a FIELD (the WMS SMTStatus) stamps it per
        # message kind; the envelope Action is still recorded for the manifest.
        if ($family.ActionField) {
            $famAdd    = @([pscustomobject]@{ Field = $family.ActionField.Field; Value = $family.ActionField.Add })
            $famModify = @([pscustomobject]@{ Field = $family.ActionField.Field; Value = $family.ActionField.Modify })
        }
    }
    $byType = @{
        ADD = [pscustomobject]@{ MsgType='ADD'; ShipId=$shipId; Action=[string]$family.ActionAdd; Baseline=$assets.Baselines.Add;
                                 Pairs=@($famBoth + $famAdd + $sharedPairs + $addPairs) }
    }
    $stacked = @($famBoth + $famModify + $sharedPairs)
    foreach ($mt in (Get-HarnessModifyMsgTypes)) {
        $stacked = @($stacked) + @(ConvertFrom-FieldSpec -Text (Get-RowValue $s.Row0 (Get-HarnessModifyFieldColumn $mt)))
        # A stop-add message (stop_add_actions) travels with Action ADD, the
        # way real traffic introduces a new destination; everything else
        # about it is the n-th MODIFY.
        $action = [string]$family.ActionModify
        if ($s.StopAddActions -contains $mt) { $action = [string]$family.ActionAdd }
        $byType[$mt] = [pscustomobject]@{ MsgType=$mt; ShipId=$modShipId; Action=$action; Baseline=$assets.Baselines.Modify;
                                          Pairs=@($stacked) }
    }
    $messages = @()
    foreach ($mt in $s.ActionSequence) { $messages += $byType[$mt] }

    Write-Host ("[{0}/{1}] {2} -> {3}  ship {4}{5}{6}" -f ($pi + 1), $plan.Count, $testCaseId, $queueLabel, $shipId,
        $(if ($modShipId -ne $shipId) { " (MODIFY uses $modShipId)" } else { '' }),
        $(if (-not $family.IsDefault) { "  [$($family.Name)]" } else { '' })) -ForegroundColor White

    for ($mi = 0; $mi -lt $messages.Count; $mi++) {
        $msg = $messages[$mi]
        $seq++
        $tokenMap = @{ SHIPMENT_ID = $msg.ShipId; SCENARIO_ID = $sid }

        $built = New-RecordFromBaseline -Baseline $msg.Baseline -FieldPairs $msg.Pairs `
                    -TokenMap $tokenMap -AllowInvalidDates $allowInvalid -FieldMap $famMap -Family $family

        # The envelope of the family: SenderID / DestinationID / Action
        # around the record (SSM, WRS), or the record as the whole message
        # (WMS - no PCSHeader, nothing escaped).
        $xml = New-FamilyPayload -Family $family -Template $assets.Template -Action $msg.Action -Record $built.Record

        # The status is in the filename too: the same scenario now appears
        # once per status, and without it the four files differ only by an
        # opaque shipment number.
        $file = ('{0:d3}_{1}_{2}_{3}_{4}_{5}.xml' -f $seq, $sid, $reqStatus, $queueLabel, $msg.ShipId, $msg.MsgType)
        Write-PayloadFile -Path (Join-Path $runDir $file) -Content $xml

        # Delay AFTER this message: the ADD->MODIFY (and MODIFY->MODIFYn) gap
        # inside a scenario, the scenario gap after its last message.
        $delayAfter = $scenarioGap
        if ($mi -lt ($messages.Count - 1)) { $delayAfter = $gap }

        # Which send phase the message belongs to: ADD, SETUP (a MODIFY kind
        # that finishes creating the shipment - sent with the ADD, before the
        # status push) or MODIFY (the test, sent after the push).
        $phase = 'MODIFY'
        if ($msg.MsgType -eq 'ADD') { $phase = 'ADD' }
        elseif ($s.SetupActions -contains $msg.MsgType) { $phase = 'SETUP' }
        $envelopeAction = 'MODIFY'
        if ($msg.Action -ceq [string]$family.ActionAdd) { $envelopeAction = 'ADD' }

        $manifest += [pscustomobject]@{
            RunId             = $RunId
            Seq               = $seq
            ScenarioId        = $sid
            TestCaseId        = $testCaseId
            Status            = $reqStatus
            Name              = $scenarioName
            Description       = $s.Description
            Queue             = $p.Queue
            QueueLabel        = $queueLabel
            MsgType           = $msg.MsgType
            LegacyShipNum     = $msg.ShipId
            File              = $file
            AppliedFields     = $built.AppliedFields
            DelayAfterSeconds = $delayAfter
            ExpectedStatus    = $expStatus
            RequiredStatus    = $reqStatus
            ActionSequence    = ($s.ActionSequence -join ';')
            Phase             = $phase
            EnvelopeAction    = $envelopeAction
            Family            = $family.Name
            RunKind           = $RunKind
        }
        $tag = ''
        if ($phase -eq 'SETUP') { $tag = '  (setup - sent with the ADD, before the status push)' }
        if ($envelopeAction -eq 'ADD' -and $msg.MsgType -ne 'ADD') { $tag += '  [Action ADD - new stop]' }
        Write-Host ("        {0,-7} {1}{2}" -f $msg.MsgType, $file, $tag) -ForegroundColor DarkGray
    }
}

$manifestPath = Join-Path $runDir 'manifest.csv'
$manifest | Export-Csv -Path $manifestPath -NoTypeInformation -Encoding ASCII

Write-Host ''
Write-Host "Manifest: $manifestPath  ($($manifest.Count) messages)" -ForegroundColor Cyan
Write-Host ''
Write-Host 'Next:' -ForegroundColor White
Write-Host "  .\Test-Payload.ps1 -RunId $RunId        # REQUIRED before sending" -ForegroundColor White
Write-Host "  .\Verify-Ids.ps1 -Mode PreFlight -RunId $RunId" -ForegroundColor DarkGray
Write-Host "  .\Send-Payloads.ps1 -RunId $RunId" -ForegroundColor DarkGray
Write-Host ''
