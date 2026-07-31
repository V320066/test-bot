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
    [string] $ConfigPath   = (Join-Path $PSScriptRoot 'config.json'),
    [string] $ScenarioCsv  = (Join-Path $PSScriptRoot 'scenarios.csv'),
    [string] $FieldMapPath = (Join-Path $PSScriptRoot 'fieldmap.csv'),
    [string] $TemplatesDir = (Join-Path $PSScriptRoot 'templates'),
    [string] $OutRoot      = (Join-Path $PSScriptRoot 'out'),
    [string] $StateDir     = (Join-Path $PSScriptRoot 'state'),
    [string] $RunId        = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$cfg       = Import-HarnessConfig -Path $ConfigPath
$fieldMap  = Import-HarnessFieldMap -Path $FieldMapPath
$baselines = Read-BaselineRecords -TemplatesDir $TemplatesDir -Config $cfg
$template  = [System.IO.File]::ReadAllText((Join-Path $TemplatesDir 'envelope.xml'))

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

# ---------------------------------------------------------------- scenarios
if (-not (Test-Path $ScenarioCsv)) { throw "scenario file not found: $ScenarioCsv" }
$scenarios = @(Import-Csv -Path $ScenarioCsv | Where-Object { -not [string]::IsNullOrWhiteSpace((Get-RowValue $_ 'scenario_id')) })
if ($scenarios.Count -eq 0) { throw "no scenarios in $ScenarioCsv" }

# Guardrail 5: duplicate scenario_id fails the run.
$seen = @{}
foreach ($s in $scenarios) {
    $sid = (Get-RowValue $s 'scenario_id').Trim()
    if ($seen.ContainsKey($sid)) { throw "duplicate scenario_id '$sid' in $ScenarioCsv" }
    $seen[$sid] = $true
}

# ---------------------------------------------------------------- id demand
# One id per scenario per side; a NEW modify_ship_id consumes one more per side.
$plan = @()
foreach ($s in $scenarios) {
    $sid     = (Get-RowValue $s 'scenario_id').Trim()
    $targets = @(Get-QueueTargets -Config $cfg -QueueColumn (Get-RowValue $s 'queue'))
    foreach ($q in $targets) {
        $plan += [pscustomobject]@{ Scenario = $s; ScenarioId = $sid; Queue = $q }
    }
}
$idsNeeded = 0
foreach ($p in $plan) {
    $idsNeeded++
    if ((Get-RowValue $p.Scenario 'modify_ship_id').Trim() -ceq 'NEW') { $idsNeeded++ }
}
$idQueue = New-Object System.Collections.Queue
foreach ($id in @(Reserve-ShipmentIds -Config $cfg -StateDir $StateDir -Count $idsNeeded)) { $idQueue.Enqueue($id) }
Write-Host "  ids      : $idsNeeded allocated ($($plan.Count) scenario-sides)" -ForegroundColor DarkGray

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
    param([string]$Baseline, $FieldPairs, [hashtable]$TokenMap, [bool]$AllowInvalidDates)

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
        $rec = Set-RecordField -Record $rec -FieldMap $fieldMap -Name $k -Value ([string]$resolved[$k])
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

    $shipId = [string]$idQueue.Dequeue()
    $modifyShipCol = (Get-RowValue $s 'modify_ship_id').Trim()
    $modShipId = $shipId
    if ($modifyShipCol -ceq 'NEW') { $modShipId = [string]$idQueue.Dequeue() }
    elseif ($modifyShipCol -match '^\d{8}$') { $modShipId = $modifyShipCol }
    elseif ($modifyShipCol -ne '') { throw "scenario ${sid}: modify_ship_id must be blank, NEW, or 8 digits - got '$modifyShipCol'" }

    $gap = $defaultGap
    $gapCol = (Get-RowValue $s 'delay_seconds').Trim()
    if ($gapCol -match '^\d+$') { $gap = [int]$gapCol }
    elseif ($gapCol -ne '') { throw "scenario ${sid}: delay_seconds must be a whole number - got '$gapCol'" }

    $allowInvalid = ((Get-RowValue $s 'allow_invalid_dates').Trim().ToUpper() -eq 'Y')

    $sharedPairs  = @(ConvertFrom-FieldSpec -Text (Get-RowValue $s 'fields'))
    $addPairs     = @(ConvertFrom-FieldSpec -Text (Get-RowValue $s 'add_fields'))
    $modPairs     = @(ConvertFrom-FieldSpec -Text (Get-RowValue $s 'modify_fields'))
    $mod2Spec     = Get-RowValue $s 'modify2_fields'
    $mod2Pairs    = @(ConvertFrom-FieldSpec -Text $mod2Spec)

    # Message plan for this scenario-side: ADD, MODIFY, optional MODIFY2.
    $messages = @(
        [pscustomobject]@{ MsgType='ADD';    ShipId=$shipId;    Action=[string]$cfg.envelope.actionAdd;    Baseline=$baselines.Add;
                           Pairs=@($defaultsBoth + $defaultsAdd    + $sharedPairs + $addPairs) }
        [pscustomobject]@{ MsgType='MODIFY'; ShipId=$modShipId; Action=[string]$cfg.envelope.actionModify; Baseline=$baselines.Modify;
                           Pairs=@($defaultsBoth + $defaultsModify + $sharedPairs + $modPairs) }
    )
    if (-not [string]::IsNullOrWhiteSpace($mod2Spec)) {
        $messages += [pscustomobject]@{ MsgType='MODIFY2'; ShipId=$modShipId; Action=[string]$cfg.envelope.actionModify; Baseline=$baselines.Modify;
                                        Pairs=@($defaultsBoth + $defaultsModify + $sharedPairs + $modPairs + $mod2Pairs) }
    }

    Write-Host ("[{0}/{1}] {2} -> {3}  ship {4}{5}" -f ($pi + 1), $plan.Count, $sid, $queueLabel, $shipId,
        $(if ($modShipId -ne $shipId) { " (MODIFY uses $modShipId)" } else { '' })) -ForegroundColor White

    for ($mi = 0; $mi -lt $messages.Count; $mi++) {
        $msg = $messages[$mi]
        $seq++
        $tokenMap = @{ SHIPMENT_ID = $msg.ShipId; SCENARIO_ID = $sid }

        $built = New-RecordFromBaseline -Baseline $msg.Baseline -FieldPairs $msg.Pairs `
                    -TokenMap $tokenMap -AllowInvalidDates $allowInvalid

        $xml = New-EnvelopeXml -Template $template `
                -SenderId ([string]$cfg.envelope.senderId) -DestinationId ([string]$cfg.envelope.destinationId) `
                -Action $msg.Action -Record $built.Record

        $file = ('{0:d3}_{1}_{2}_{3}_{4}.xml' -f $seq, $sid, $queueLabel, $msg.ShipId, $msg.MsgType)
        Write-PayloadFile -Path (Join-Path $runDir $file) -Content $xml

        # Delay AFTER this message: the ADD->MODIFY (and MODIFY->MODIFY2) gap
        # inside a scenario, the scenario gap after its last message.
        $delayAfter = $scenarioGap
        if ($mi -lt ($messages.Count - 1)) { $delayAfter = $gap }

        $manifest += [pscustomobject]@{
            RunId             = $RunId
            Seq               = $seq
            ScenarioId        = $sid
            Description       = (Get-RowValue $s 'description')
            Queue             = $p.Queue
            QueueLabel        = $queueLabel
            MsgType           = $msg.MsgType
            LegacyShipNum     = $msg.ShipId
            File              = $file
            AppliedFields     = $built.AppliedFields
            DelayAfterSeconds = $delayAfter
        }
        Write-Host ("        {0,-7} {1}" -f $msg.MsgType, $file) -ForegroundColor DarkGray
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
