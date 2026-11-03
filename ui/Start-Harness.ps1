<#
    Start-Harness.ps1 - the harness UI.

    A THIN SHELL over code that already works. There is deliberately NO
    business logic in this file: it calls the same scenario loader, generator,
    payload verifier, sender, status API and reporter that a headless run
    uses, and everything it does here can still be done from the command line
    exactly as before. If you find yourself about to reimplement something in
    this file, put it in the core instead and call it from both.

    Launch it with ui\Start-Harness.cmd - WinForms requires an STA thread and
    powershell.exe defaults to MTA.

    THE POINT OF THIS WINDOW is the gate at the bottom. ADDs go out, you read
    the interim report and check the shipment ids against the test names, you
    tick the box, and only then can MODIFYs be sent. There is no other path to
    a MODIFY from this window.

    Threading: a 100-case run takes minutes, so the work happens in a
    background runspace and the UI thread only drains a message queue on a
    250ms timer. No control is ever touched from inside the runspace. Abort
    sets a Cancelled flag that the runner checks BETWEEN messages, so a run
    stops at a message boundary rather than mid-put.
#>
[CmdletBinding()]
param(
    [string] $RepoRoot   = '',
    [string] $ConfigPath = '',
    [string] $ScenarioCsv = '',
    # The non-SSM registry behind the Modify Non-SSM button (2026-10-06):
    # blank = config.registries.modifyNonSsm (scenarios-nonssm.csv).
    [string] $NonSsmScenarioCsv = ''
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block.
if (-not $RepoRoot)    { $RepoRoot    = Split-Path $PSScriptRoot -Parent }
if (-not $ConfigPath)  { $ConfigPath  = Join-Path $RepoRoot 'config.json' }
if (-not $ScenarioCsv) { $ScenarioCsv = Join-Path $RepoRoot 'scenarios.csv' }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    [System.Windows.Forms.MessageBox]::Show(
        "This window needs an STA thread; PowerShell started MTA.`r`n`r`nLaunch it with ui\Start-Harness.cmd instead.",
        'Harness', 'OK', 'Error') | Out-Null
    return
}

. (Join-Path $RepoRoot 'lib/Harness.Common.ps1')
. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')
. (Join-Path $RepoRoot 'lib/Performance.Common.ps1')   # the performance kinds: existing shipments, the EDI flows (2026-10-14) and the TU status messages (2026-10-21)

# ============================================================== shared state
# The ONLY thing the runspace and the UI thread both touch. Synchronized so
# the enqueue/dequeue pair is safe; every field here is either written by one
# side and read by the other, or a counter the UI only reads.
$sync = [hashtable]::Synchronized(@{})
$sync['Queue']      = [System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue))
$sync['Cancelled']  = $false
$sync['Completed']  = $true
$sync['Phase']      = ''
$sync['RunId']      = ''
$sync['Error']      = ''
$sync['AddDone']    = $false
# The FIRST gate (owner, 2026-10-30): the ADD phase of a regression run with
# setup messages or a PDRY case stops BEFORE the status push and leaves
# out\<RunId>\check-before-push.csv; while that file exists the push is owed.
# The box and the button below then read 'Push Status'; the push stage
# (Send-Payloads -MsgTypes ADD -Resume) clears the file, and the second gate
# (Send MODIFY) opens as before.
$sync['PushPending'] = $false

$script:Runspace   = $null
$script:Shell      = $null
$script:AsyncState = $null
$script:PhaseTotal = 0
$script:ConfigOk   = $false
$script:DbPassword = ''
$script:ApiToken   = ''

# ============================================================== config load
$cfg = $null
$scenarios = @()
$scenariosNonSsm = @()
$script:NonSsmNote = ''
$envName = 'CONFIG NOT LOADED'
$loadError = ''
try {
    $cfg = Import-HarnessConfig -Path $ConfigPath
    $fieldMap = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
    # The same loader the generator uses - the UI does not parse scenarios.csv
    # itself, so a row that fails validation fails identically in both.
    $scenarios = @(Import-HarnessScenarios -Path $ScenarioCsv -FieldMap $fieldMap -Config $cfg)
    # The NON-SSM registry (owner, 2026-10-06: "modify non ssm is different
    # workflow so please add another button for that") - the same loader,
    # each row checked against its own family's field map. A missing file
    # or map leaves the Modify Non-SSM mode off, with the reason in the log;
    # it never stops the SSM registry from loading.
    if (-not $NonSsmScenarioCsv) {
        $NonSsmScenarioCsv = 'scenarios-nonssm.csv'
        if ($cfg.PSObject.Properties['registries'] -and $cfg.registries -and $cfg.registries.PSObject.Properties['modifyNonSsm'] -and $cfg.registries.modifyNonSsm) {
            $NonSsmScenarioCsv = [string]$cfg.registries.modifyNonSsm
        }
        $NonSsmScenarioCsv = Resolve-HarnessPath -HarnessRoot $RepoRoot -Path $NonSsmScenarioCsv
    }
    try {
        if (-not (Test-Path $NonSsmScenarioCsv)) { throw "registry not found: $NonSsmScenarioCsv (tools\Import-ScenarioSheet.ps1 -SheetName 'Modify Nonssm' -OutPath scenarios-nonssm.csv)" }
        $familyMaps = @{ 'SSM' = $fieldMap }
        foreach ($fn in @(Get-HarnessFamilyNames -Config $cfg | Where-Object { $_ -ne 'SSM' })) {
            $familyMaps[$fn] = Import-HarnessFieldMap -Path (Get-HarnessFamily -Config $cfg -Name $fn -HarnessRoot $RepoRoot).FieldMapPath
        }
        $scenariosNonSsm = @(Import-HarnessScenarios -Path $NonSsmScenarioCsv -FieldMap $fieldMap -FieldMaps $familyMaps -Config $cfg)
    } catch {
        $scenariosNonSsm = @()
        $script:NonSsmNote = "Modify Non-SSM mode is OFF: $($_.Exception.Message)"
    }
    # The queue sides the operator can pick from (routing.queueLabels: LA, WM
    # and ASB), in config order. The run goes to the one selected in the window -
    # never to config's mq.queue default, which is only what a BLANK queue
    # column means and used to be what this banner showed (owner, 2026-09-07:
    # "it says PCS.LA.I2.PAYLOAD but should have written PCS.WM.I2.PAYLOAD").
    $script:QueueChoices = @()
    foreach ($p in $cfg.routing.queueLabels.PSObject.Properties) {
        if ($p.Name -notlike '_*') { $script:QueueChoices += [pscustomobject]@{ Label = [string]$p.Value; Name = [string]$p.Name; Profile = (Get-QueueProfile -Config $cfg -Queue ([string]$p.Name)) } }
    }
    if ($script:QueueChoices.Count -eq 0) { throw 'config routing.queueLabels names no queues' }
    # Default to the side the registry rows themselves target when they all
    # agree (WM by owner decision), else the config default.
    $rowQueues = @{}
    foreach ($s in $scenarios) { foreach ($q in @(Get-QueueTargets -Config $cfg -QueueColumn $s.Queue)) { $rowQueues[$q] = $true } }
    $script:DefaultQueue = [string]$cfg.mq.queue
    if ($rowQueues.Count -eq 1) { $script:DefaultQueue = [string]@($rowQueues.Keys)[0] }
    $envName = ('{0}   {1}   {2}' -f $cfg.mq.queueManager, $cfg.mq.host, $script:DefaultQueue)
    $script:ConfigOk = $true
} catch {
    $loadError = "$($_.Exception.Message)"
    $envName = 'CONFIG ERROR - see the log'
}

# A wrong-environment run is the worst failure mode here, so the banner is
# loud and its colour is driven by what the config actually says. Anything
# that does not positively look like the known TEST queue manager is treated
# as suspect rather than assumed safe.
$envColour = [System.Drawing.Color]::FromArgb(176, 0, 32)      # red: unknown
$envBack   = [System.Drawing.Color]::FromArgb(255, 235, 238)
if ($script:ConfigOk) {
    $qm = [string]$cfg.mq.queueManager
    if ($qm -match '(?i)PR|BPR101') {
        $envName = "PRODUCTION-LOOKING QUEUE MANAGER: $qm  -  DO NOT RUN"
    } elseif ($qm -eq 'STLSG182') {
        $envColour = [System.Drawing.Color]::FromArgb(27, 94, 32)   # green: known TEST
        $envBack   = [System.Drawing.Color]::FromArgb(232, 245, 233)
    } else {
        $envColour = [System.Drawing.Color]::FromArgb(230, 81, 0)   # amber: unrecognised
        $envBack   = [System.Drawing.Color]::FromArgb(255, 243, 224)
    }
}

# ============================================================== form
$form = New-Object System.Windows.Forms.Form
$form.Text = 'MQ Regression Harness'
$form.ClientSize = New-Object System.Drawing.Size(634, 524)
$form.MinimumSize = New-Object System.Drawing.Size(650, 560)
$form.StartPosition = 'CenterScreen'

$lblEnv = New-Object System.Windows.Forms.Label
$lblEnv.Text = $envName
$lblEnv.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
$lblEnv.ForeColor = $envColour
$lblEnv.BackColor = $envBack
$lblEnv.TextAlign = 'MiddleCenter'
$lblEnv.Location = New-Object System.Drawing.Point(10, 8)
$lblEnv.Size = New-Object System.Drawing.Size(614, 32)
$lblEnv.Anchor = 'Top, Left, Right'
$form.Controls.Add($lblEnv)

# ---- mode ----------------------------------------------------------------
$rbFull = New-Object System.Windows.Forms.RadioButton
$rbFull.Text = 'Full regression'
$rbFull.Location = New-Object System.Drawing.Point(12, 46)
$rbFull.Size = New-Object System.Drawing.Size(130, 22)
$rbFull.Checked = $true
$form.Controls.Add($rbFull)

$rbSingle = New-Object System.Windows.Forms.RadioButton
$rbSingle.Text = 'Single test'
$rbSingle.Location = New-Object System.Drawing.Point(150, 46)
$rbSingle.Size = New-Object System.Drawing.Size(110, 22)
$form.Controls.Add($rbSingle)

# The third mode (owner, 2026-10-06): the MODIFY NON-SSM registry - the
# WRS / WMS families, whose ADD lands at OPEN and is never pushed. Same
# window, same gate, same scripts: the test cases list switches to
# scenarios-nonssm.csv and Generate-Payloads is given that file.
$rbNonSsm = New-Object System.Windows.Forms.RadioButton
$rbNonSsm.Text = 'Modify Non-SSM'
$rbNonSsm.Location = New-Object System.Drawing.Point(268, 46)
$rbNonSsm.Size = New-Object System.Drawing.Size(140, 22)
$rbNonSsm.Enabled = ($scenariosNonSsm.Count -gt 0)
$form.Controls.Add($rbNonSsm)

# The fourth mode (owner, 2026-10-14): PERFORMANCE - N shipments of ONE kind
# (ADD SSM / ADD non-SSM / MODIFY SSM / MODIFY non-SSM) cut from the registry
# the harness already has for that kind, every case at the status its ADD
# lands at (verified in the database, no status call), 40 s after the ADDs
# and after the MODIFYs, the same scripts and the same gate. The cut is the
# core's (tools\New-PerformanceRegistry.ps1 over lib New-PerformanceRegistry
# - which rows qualify, the renaming, the landing status); the window only
# picks the kind and the count.
$rbPerf = New-Object System.Windows.Forms.RadioButton
$rbPerf.Text = 'Performance'
$rbPerf.Location = New-Object System.Drawing.Point(416, 46)
$rbPerf.Size = New-Object System.Drawing.Size(110, 22)
$form.Controls.Add($rbPerf)

# ---- scenario filter -----------------------------------------------------
$txtFilter = New-Object System.Windows.Forms.TextBox
$txtFilter.Location = New-Object System.Drawing.Point(12, 74)
$txtFilter.Size = New-Object System.Drawing.Size(380, 22)
$txtFilter.Anchor = 'Top, Left, Right'
$form.Controls.Add($txtFilter)

$lblFilter = New-Object System.Windows.Forms.Label
$lblFilter.Text = 'filter'
$lblFilter.ForeColor = [System.Drawing.Color]::Gray
$lblFilter.Location = New-Object System.Drawing.Point(398, 77)
$lblFilter.Size = New-Object System.Drawing.Size(40, 20)
$lblFilter.Anchor = 'Top, Right'
$form.Controls.Add($lblFilter)

$btnAll = New-Object System.Windows.Forms.Button
$btnAll.Text = 'Select All'
$btnAll.Location = New-Object System.Drawing.Point(444, 73)
$btnAll.Size = New-Object System.Drawing.Size(85, 24)
$btnAll.Anchor = 'Top, Right'
$form.Controls.Add($btnAll)

$btnNone = New-Object System.Windows.Forms.Button
$btnNone.Text = 'Select None'
$btnNone.Location = New-Object System.Drawing.Point(535, 73)
$btnNone.Size = New-Object System.Drawing.Size(89, 24)
$btnNone.Anchor = 'Top, Right'
$form.Controls.Add($btnNone)

$clbScenarios = New-Object System.Windows.Forms.CheckedListBox
$clbScenarios.Location = New-Object System.Drawing.Point(12, 102)
$clbScenarios.Size = New-Object System.Drawing.Size(612, 124)
$clbScenarios.Anchor = 'Top, Left, Right'
$clbScenarios.CheckOnClick = $true
$form.Controls.Add($clbScenarios)

# ---- target status -------------------------------------------------------
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = 'Target status:'
$lblStatus.Location = New-Object System.Drawing.Point(12, 236)
$lblStatus.Size = New-Object System.Drawing.Size(90, 22)
$form.Controls.Add($lblStatus)

$cboStatus = New-Object System.Windows.Forms.ComboBox
$cboStatus.Location = New-Object System.Drawing.Point(104, 233)
$cboStatus.Size = New-Object System.Drawing.Size(170, 22)
$cboStatus.DropDownStyle = 'DropDownList'
foreach ($s in (Get-HarnessOperationalStatuses)) { [void]$cboStatus.Items.Add($s) }
$cboStatus.SelectedIndex = 0
$cboStatus.Enabled = $false      # regression mode uses each row's own column
$form.Controls.Add($cboStatus)

$lblStatusHint = New-Object System.Windows.Forms.Label
$lblStatusHint.Text = 'regression mode: every scenario x every applicable status'
$lblStatusHint.ForeColor = [System.Drawing.Color]::Gray
$lblStatusHint.Location = New-Object System.Drawing.Point(282, 236)
$lblStatusHint.Size = New-Object System.Drawing.Size(342, 22)
$lblStatusHint.Anchor = 'Top, Left, Right'
$form.Controls.Add($lblStatusHint)

# ---- performance: kind + shipments (Performance mode only) ---------------
# The kinds come from the core (Get-PerformanceKinds), so a new kind is a
# library entry, not a UI change. These three sit on the status row and
# swap in for the status combo when the Performance mode is picked.
$cboPerfKind = New-Object System.Windows.Forms.ComboBox
$cboPerfKind.Location = New-Object System.Drawing.Point(104, 233)
$cboPerfKind.Size = New-Object System.Drawing.Size(170, 22)
$cboPerfKind.DropDownStyle = 'DropDownList'
# The four built-in kinds plus one per EDI flow (scenarios-edi.csv) - the
# core's list, read once the config is known to load.
$script:PerfKinds = @()
if ($script:ConfigOk) { try { $script:PerfKinds = @(Get-AllPerformanceKinds -Config $cfg -HarnessRoot $RepoRoot) } catch { $script:PerfKinds = @(Get-PerformanceKinds); Write-Host "EDI / TU kinds off: $($_.Exception.Message)" } }
foreach ($pk in $script:PerfKinds) { [void]$cboPerfKind.Items.Add($pk.Label) }
if ($cboPerfKind.Items.Count -gt 0) { $cboPerfKind.SelectedIndex = 0 }
$cboPerfKind.Visible = $false
$form.Controls.Add($cboPerfKind)

$lblPerfCount = New-Object System.Windows.Forms.Label
$lblPerfCount.Text = 'shipments:'
$lblPerfCount.Location = New-Object System.Drawing.Point(282, 236)
$lblPerfCount.Size = New-Object System.Drawing.Size(68, 22)
$lblPerfCount.Visible = $false
$form.Controls.Add($lblPerfCount)

$nudPerfCount = New-Object System.Windows.Forms.NumericUpDown
$nudPerfCount.Location = New-Object System.Drawing.Point(352, 233)
$nudPerfCount.Size = New-Object System.Drawing.Size(64, 22)
$nudPerfCount.Minimum = 1
$nudPerfCount.Maximum = 999
$nudPerfCount.Value = 10
$nudPerfCount.Visible = $false
$form.Controls.Add($nudPerfCount)

$lblPerfHint = New-Object System.Windows.Forms.Label
$lblPerfHint.ForeColor = [System.Drawing.Color]::Gray
$lblPerfHint.Location = New-Object System.Drawing.Point(424, 236)
$lblPerfHint.Size = New-Object System.Drawing.Size(200, 22)
$lblPerfHint.Anchor = 'Top, Left, Right'
$lblPerfHint.Visible = $false
$form.Controls.Add($lblPerfHint)

function Get-SelectedPerfKind {
    # The core's kind record for the combo's pick ('' when none).
    $kinds = @($script:PerfKinds)
    if ($cboPerfKind.SelectedIndex -lt 0 -or $cboPerfKind.SelectedIndex -ge $kinds.Count) { return $null }
    return $kinds[$cboPerfKind.SelectedIndex]
}
function Test-PerfKindIsFlow { param($KindInfo) return (Test-PerformanceKindIsFlow $KindInfo) }   # an EDI or TU kind: one flow, nothing to tick (the core says)
function Get-PerfSourceScenarios {
    # The loaded registry a kind cuts from: the SSM list or the non-SSM one;
    # an EDI or TU kind has no scenario list (its one row is the kind itself).
    param($KindInfo)
    if (Test-PerfKindIsFlow $KindInfo) { return @() }
    if ($KindInfo -and $KindInfo.RegistryKey -eq 'modifyNonSsm') { return @($scenariosNonSsm) }
    return @($scenarios)
}

# ---- buttons -------------------------------------------------------------
$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = 'Run ADD + Push Status'
$btnRun.Location = New-Object System.Drawing.Point(12, 264)
$btnRun.Size = New-Object System.Drawing.Size(170, 30)
$form.Controls.Add($btnRun)

$btnAbort = New-Object System.Windows.Forms.Button
$btnAbort.Text = 'Abort'
$btnAbort.Location = New-Object System.Drawing.Point(190, 264)
$btnAbort.Size = New-Object System.Drawing.Size(90, 30)
$btnAbort.Enabled = $false
$form.Controls.Add($btnAbort)

$btnReport = New-Object System.Windows.Forms.Button
$btnReport.Text = 'Open Report'
$btnReport.Location = New-Object System.Drawing.Point(288, 264)
$btnReport.Size = New-Object System.Drawing.Size(110, 30)
$form.Controls.Add($btnReport)

# ---- queue side ----------------------------------------------------------
# Which queue the run goes to: LA (legacy WebMethods), WM (Azure Logic Apps)
# or ASB (PCS.WM.I2.PAYLOAD_ASB, the Azure Service Bus route, 2026-09-13).
# The list comes from config routing.queueLabels, so a new queue is a config
# line, not a UI change. Passed to Generate-Payloads -Queue, which is the same
# override a headless run uses; the banner above follows the choice.
$lblQueue = New-Object System.Windows.Forms.Label
$lblQueue.Text = 'Queue:'
$lblQueue.Location = New-Object System.Drawing.Point(408, 269)
$lblQueue.Size = New-Object System.Drawing.Size(48, 22)
$lblQueue.Anchor = 'Top, Right'
$form.Controls.Add($lblQueue)

$cboQueue = New-Object System.Windows.Forms.ComboBox
$cboQueue.Location = New-Object System.Drawing.Point(456, 268)
$cboQueue.Size = New-Object System.Drawing.Size(168, 22)
$cboQueue.DropDownStyle = 'DropDownList'
# The dropped list is wider than the box so the longest row
# ('ASB  PCS.WM.I2.PAYLOAD_ASB  [AZURE_TMS]') reads in full while choosing.
# The bracketed name is the queue's PROFILE (config routing.queueProfiles,
# 2026-10-13): the rule set - TMS database, status API, waits - that queue
# carries today. The WM / ASB routes get interchanged on the queue manager,
# so the profile moves between them (tools/Swap-WmAsbQueues.ps1) while the
# labels stay with their names; the box shows where it is right now.
$cboQueue.DropDownWidth = 330
$cboQueue.Anchor = 'Top, Right'
$cboQueue.Enabled = $false
if ($script:ConfigOk) {
    foreach ($c in $script:QueueChoices) {
        $row = ('{0}  {1}' -f $c.Label, $c.Name)
        if ($c.Profile) { $row += ('  [{0}]' -f $c.Profile) }
        [void]$cboQueue.Items.Add($row)
    }
    for ($i = 0; $i -lt $script:QueueChoices.Count; $i++) { if ($script:QueueChoices[$i].Name -eq $script:DefaultQueue) { $cboQueue.SelectedIndex = $i } }
    if ($cboQueue.SelectedIndex -lt 0) { $cboQueue.SelectedIndex = 0 }
    $cboQueue.Enabled = $true
}
$form.Controls.Add($cboQueue)

function Get-SelectedQueue {
    # The full queue name behind the combo's current row.
    if (-not $script:ConfigOk -or $cboQueue.SelectedIndex -lt 0) { return '' }
    return [string]$script:QueueChoices[$cboQueue.SelectedIndex].Name
}
function Update-EnvBanner {
    if (-not $script:ConfigOk) { return }
    $lblEnv.Text = ('{0}   {1}   {2}' -f $cfg.mq.queueManager, $cfg.mq.host, (Get-SelectedQueue))
}
$cboQueue.Add_SelectedIndexChanged({ Update-EnvBanner })

# ---- log -----------------------------------------------------------------
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(12, 302)
$txtLog.Size = New-Object System.Drawing.Size(612, 150)
$txtLog.Anchor = 'Top, Bottom, Left, Right'
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Both'
$txtLog.WordWrap = $false
$txtLog.BackColor = [System.Drawing.Color]::White
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($txtLog)

# ---- the gate ------------------------------------------------------------
$chkVerified = New-Object System.Windows.Forms.CheckBox
$chkVerified.Text = 'I have verified the shipments and their statuses'
$chkVerified.Location = New-Object System.Drawing.Point(12, 460)
$chkVerified.Size = New-Object System.Drawing.Size(340, 24)
$chkVerified.Enabled = $false
$chkVerified.Anchor = 'Bottom, Left'
$form.Controls.Add($chkVerified)

# MANUAL STEP notice (owner, 2026-09-30): when a case in the run matches
# config.manualSteps.afterStatusPush (the PDRY rows: carrier SCDS, service
# P-DRY in TMS) this label appears in red above the gate once the ADD phase
# is done, the gate checkbox turns red too, and the log carries the banner
# with every ship id / load id. Hidden on every other run.
$lblManual = New-Object System.Windows.Forms.Label
$lblManual.Location = New-Object System.Drawing.Point(12, 430)
$lblManual.Size = New-Object System.Drawing.Size(612, 26)
$lblManual.Anchor = 'Bottom, Left, Right'
$lblManual.ForeColor = [System.Drawing.Color]::White
$lblManual.BackColor = [System.Drawing.Color]::Firebrick
$lblManual.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
$lblManual.TextAlign = 'MiddleLeft'
$lblManual.Visible = $false
$form.Controls.Add($lblManual)
$script:ManualShown = $false
$script:GateForeColor = $chkVerified.ForeColor
$script:GateFont = $chkVerified.Font

$btnModify = New-Object System.Windows.Forms.Button
$btnModify.Text = 'Send MODIFY'
$btnModify.Location = New-Object System.Drawing.Point(494, 456)
$btnModify.Size = New-Object System.Drawing.Size(130, 30)
$btnModify.Enabled = $false
$btnModify.Anchor = 'Bottom, Right'
$form.Controls.Add($btnModify)

# ---- status bar ----------------------------------------------------------
$statusBar = New-Object System.Windows.Forms.StatusStrip
$lblProgress = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblProgress.Text = 'Idle'
$lblProgress.Spring = $true
$lblProgress.TextAlign = 'MiddleLeft'
$lblCounts = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblCounts.Text = '0 passed, 0 failed'
[void]$statusBar.Items.Add($lblProgress)
[void]$statusBar.Items.Add($lblCounts)
$form.Controls.Add($statusBar)

# The log pane gets the room (owner, 2026-09-30: "i cant see whats happening
# in the update box"). The layout above is drawn for a 524-high client area
# with the log at 150 px; the log is the ONLY control anchored top and
# bottom, so growing the client area now - after every control is in - hands
# all the extra height to the log and slides the gate row and the status bar
# down with it. As tall as the screen sensibly allows, 780 at most.
$screenH = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea.Height
$wantH = [Math]::Min(780, $screenH - 80)
if ($wantH -gt $form.ClientSize.Height) { $form.ClientSize = New-Object System.Drawing.Size($form.ClientSize.Width, $wantH) }

# ============================================================== log helper
function Write-UiLog {
    param([string]$Text)
    if ($null -eq $Text) { return }
    # Errors go in FULL and VERBATIM - nothing in this pipeline truncates
    # error text, and the UI is no exception.
    $txtLog.AppendText($Text.TrimEnd() + "`r`n")
}

# ============================================================== scenarios
$script:AllScenarios = $scenarios
function Update-ScenarioList {
    $filter = $txtFilter.Text.Trim()
    $checked = @{}
    for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) {
        if ($clbScenarios.GetItemChecked($i)) { $checked[[string]$clbScenarios.Items[$i]] = $true }
    }
    $clbScenarios.BeginUpdate()
    $clbScenarios.Items.Clear()
    foreach ($s in $script:AllScenarios) {
        $label = ('{0}  -  {1}' -f $s.ScenarioId, $s.Name)
        if ($filter -and ($label -notmatch [regex]::Escape($filter))) { continue }
        $idx = $clbScenarios.Items.Add($label)
        if ($checked.ContainsKey($label)) { $clbScenarios.SetItemChecked($idx, $true) }
    }
    $clbScenarios.EndUpdate()
}

function Get-SelectedScenarioIds {
    $ids = @()
    for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) {
        if ($clbScenarios.GetItemChecked($i)) {
            $ids += ([string]$clbScenarios.Items[$i]).Split('-')[0].Trim()
        }
    }
    return $ids
}

# ============================================================== the work
# Runs INSIDE the background runspace. It only ever calls the existing
# scripts and pushes text into the shared queue - it never touches a control.
$workScript = {
    param($Sync, $RepoRoot, $Opts)

    function Send-Line { param([string]$Text) $Sync['Queue'].Enqueue($Text) }

    try {
        $Sync['Error'] = ''
        # Write-Host from the harness scripts lands on the information stream
        # (6). Redirecting it into the pipeline is what lets the existing
        # scripts stream into the log with no changes of their own.
        if ($Opts.Phase -eq 'ADD') {
            $Sync['Phase'] = 'Generating'
            Send-Line "=== Generate-Payloads (run $($Opts.RunId)) ==="
            $genArgs = @{
                ConfigPath = $Opts.ConfigPath; ScenarioCsv = $Opts.ScenarioCsv
                OutRoot = $Opts.OutRoot; StateDir = $Opts.StateDir; RunId = $Opts.RunId
                Only = $Opts.Only
            }
            # Single-test mode pins the run to one status. Regression mode
            # leaves it blank, which means the full matrix: every scenario
            # against every settable status it is applicable to.
            if ($Opts.StatusOverride) { $genArgs['Statuses'] = @($Opts.StatusOverride) }
            # The queue side chosen in the window, applied to every row.
            if ($Opts.Queue) { $genArgs['Queue'] = [string]$Opts.Queue }
            # Performance mode (2026-10-14): the core cuts a registry of
            # N cases of the chosen kind into the run folder first, and the
            # generator is told the run kind so the sender applies the
            # performance waits. Same generator, same files, same gate.
            if ($Opts.PerfKind) {
                # Performance mode: New-PerformanceRun.ps1 builds the whole
                # run - an ADD kind cuts the registry and generates; a MODIFY
                # kind finds the harness-made shipments that exist in the
                # queue's database and generates one MODIFY each; an EDI kind
                # finds shipments at the flow's status and builds the
                # messages. The -Only list is the ticked rows. It generates
                # with -RunKind PERFORMANCE itself; nothing is sent.
                $Sync['Phase'] = 'Building performance run'
                Send-Line "=== New-PerformanceRun ($($Opts.PerfKind) x $($Opts.PerfCount)) ==="
                & (Join-Path $RepoRoot 'New-PerformanceRun.ps1') -ConfigPath $Opts.ConfigPath `
                    -Kind ([string]$Opts.PerfKind) -Count ([int]$Opts.PerfCount) -RunId $Opts.RunId -Queue ([string]$Opts.Queue) `
                    -Only @($Opts.Only) -OutRoot $Opts.OutRoot -StateDir $Opts.StateDir 6>&1 |
                    ForEach-Object { Send-Line ([string]$_) }
            } else {
                & (Join-Path $RepoRoot 'Generate-Payloads.ps1') @genArgs 6>&1 |
                    ForEach-Object { Send-Line ([string]$_) }
            }

            if ($Sync['Cancelled']) { Send-Line 'Cancelled before verification.'; return }

            $Sync['Phase'] = 'Verifying payloads'
            Send-Line ''
            Send-Line '=== Test-Payload (guardrail 7 - required before any send) ==='
            & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $Opts.ConfigPath `
                -OutRoot $Opts.OutRoot -RunId $Opts.RunId 6>&1 |
                ForEach-Object { Send-Line ([string]$_) }

            if ($Sync['Cancelled']) { Send-Line 'Cancelled before sending.'; return }

            if ($Opts.PerfKind -and $Opts.PerfMsgType -ne 'ADD') {
                # A MODIFY or EDI performance run sends NOTHING in this
                # phase: the shipments already exist (New-PerformanceRun
                # found them in the database - existing-shipments.csv), the
                # payloads are proved, and the gate opens on that list.
                # Send MODIFY sends them. (owner: "i want to check db and
                # then do it, do for already existing shipments")
                Send-Line ''
                Send-Line '=== Existing shipments (nothing sent in this phase) ==='
                $listPath = Join-Path (Join-Path $Opts.OutRoot $Opts.RunId) 'existing-shipments.csv'
                if (Test-Path $listPath) {
                    foreach ($e in @(Import-Csv -Path $listPath)) {
                        if ($e.PSObject.Properties['Location'] -and "$($e.Location)" -ne '' -and "$($e.ShipmentNumber)" -eq '') {
                            # A message to no shipment (a Budex GetLocDetail request, 2026-11-03): the location it asks about.
                            Send-Line ("  location {0}  {1} ({2})" -f $e.Location, $e.Action, $e.Flow)
                            continue
                        }
                        Send-Line ("  {0}  load {1}  {2}  carrier {3}  {4}" -f $e.ShipmentNumber, $e.LoadId, $e.Status, $e.Carrier, $(if ($e.PSObject.Properties['Modify']) { "modify $($e.Modify) (created by $($e.Creator))" } else { "$($e.Action) ($($e.Flow))" }))
                    }
                    Send-Line "  list: $listPath"
                }
                Send-Line 'Check them in TMS if you like, then tick the box and press Send MODIFY to send the messages.'
                $Sync['AddDone'] = $true
            } else {
            # Guardrail 13: none of the run's shipment numbers may already
            # exist - in PCS (COMM_DTL) or as a shipment in TMS (SHPM_T). A
            # failure here stops the phase before anything reaches the queue;
            # Send-Payloads would refuse without a passing PreFlight anyway.
            $Sync['Phase'] = 'Checking shipment ids'
            Send-Line ''
            Send-Line '=== Verify-Ids (PreFlight - every id must be absent in PCS and TMS) ==='
            try {
                & (Join-Path $RepoRoot 'Verify-Ids.ps1') -ConfigPath $Opts.ConfigPath `
                    -OutRoot $Opts.OutRoot -Mode PreFlight -RunId $Opts.RunId 6>&1 |
                    ForEach-Object { Send-Line ([string]$_) }
            } catch {
                Send-Line "PreFlight FAILED - nothing sent: $($_.Exception.Message)"
                Send-Line 'Start a new run to get fresh shipment ids.'
                return
            }

            if ($Sync['Cancelled']) { Send-Line 'Cancelled before sending.'; return }

            $Sync['Phase'] = 'Sending ADDs'
            Send-Line ''
            Send-Line '=== Send-Payloads (ADD only) ==='
            & (Join-Path $RepoRoot 'Send-Payloads.ps1') -ConfigPath $Opts.ConfigPath `
                -OutRoot $Opts.OutRoot -RunId $Opts.RunId -MsgTypes @('ADD') `
                -CancelFlag $Sync 6>&1 | ForEach-Object { Send-Line ([string]$_) }

            if ($Opts.PerfMsgType -eq 'ADD') {
                # An ADD performance run has no MODIFY phase: the report
                # after the ADDs is its result, and the gate stays shut.
                Send-Line ''
                Send-Line 'Performance ADD run: there is no MODIFY phase - the report below is the result.'
                $Sync['AddDone'] = $false
            } elseif (Test-Path $Opts.PrePushCheckPath) {
                # The sender STOPPED before the status push (owner, 2026-10-30:
                # setup messages went out, or a PDRY case needs its manual
                # step while the loads are PLANNED). The check list is the
                # thing to read now; the push stage runs from the first gate.
                $Sync['PushPending'] = $true
                $Sync['AddDone'] = $false
            } else {
                $Sync['AddDone'] = $true
            }
            }   # end of the ADD-sending path
        }
        elseif ($Opts.Phase -eq 'PUSH') {
            # THE PUSH STAGE (owner, 2026-10-30): after the owner's check at the
            # first gate. Nothing is sent to the queue - every ADD and setup
            # message is already OK in the run log, so -Resume skips them -
            # the sender finishes what is left of the settle wait since the
            # last setup message, pushes every case to its status (a setup
            # case found at OPEN re-planned first) and clears the check list.
            $Sync['Phase'] = 'Pushing statuses'
            Send-Line ''
            Send-Line '=== Send-Payloads (push stage: -MsgTypes ADD -Resume - nothing re-sent, the statuses are pushed) ==='
            & (Join-Path $RepoRoot 'Send-Payloads.ps1') -ConfigPath $Opts.ConfigPath `
                -OutRoot $Opts.OutRoot -RunId $Opts.RunId -MsgTypes @('ADD') `
                -Resume -CancelFlag $Sync 6>&1 | ForEach-Object { Send-Line ([string]$_) }
            # Still there = cancelled before the pushes began: the gate stays on Push Status.
            $Sync['PushPending'] = [bool](Test-Path $Opts.PrePushCheckPath)
            $Sync['AddDone'] = -not $Sync['PushPending']
        }
        else {
            $Sync['Phase'] = 'Sending MODIFYs'
            Send-Line ''
            Send-Line '=== Send-Payloads (MODIFY / MODIFY2 .. MODIFY5) ==='
            Send-Line 'Scenarios that never reached their required status are SKIPPED here and say so.'
            & (Join-Path $RepoRoot 'Send-Payloads.ps1') -ConfigPath $Opts.ConfigPath `
                -OutRoot $Opts.OutRoot -RunId $Opts.RunId -MsgTypes @($Opts.ModifyTypes) `
                -Resume -CancelFlag $Sync 6>&1 | ForEach-Object { Send-Line ([string]$_) }

            if (-not $Sync['Cancelled']) {
                $Sync['Phase'] = 'Verifying in Oracle'
                Send-Line ''
                Send-Line '=== Verify-Ids (PostRun) ==='
                try {
                    & (Join-Path $RepoRoot 'Verify-Ids.ps1') -ConfigPath $Opts.ConfigPath `
                        -OutRoot $Opts.OutRoot -Mode PostRun -RunId $Opts.RunId 6>&1 |
                        ForEach-Object { Send-Line ([string]$_) }
                } catch {
                    # Verification failing must not lose the send results.
                    Send-Line "Verification failed (the sends above still stand): $($_.Exception.Message)"
                }
            }
        }

        # The interim report after ADD is the whole reason the gate works: it
        # is what the operator reads to check shipment ids against test names
        # before deciding to tick the box. At the FIRST gate (the stop before
        # the push) there are no status results yet: the check list the
        # sender printed is the thing to read, and the report comes after
        # the push stage.
        if ($Sync['PushPending']) { return }
        $Sync['Phase'] = 'Writing report'
        Send-Line ''
        Send-Line '=== Publish-RunReport ==='
        & (Join-Path $RepoRoot 'Publish-RunReport.ps1') -ConfigPath $Opts.ConfigPath `
            -OutRoot $Opts.OutRoot -RunId $Opts.RunId 6>&1 |
            ForEach-Object { Send-Line ([string]$_) }
    }
    catch {
        # Verbatim, with the stack, and never shortened.
        $Sync['Error'] = "$($_.Exception.Message)"
        Send-Line ''
        Send-Line '*** ERROR ***'
        Send-Line "$($_.Exception.Message)"
        if ($_.ScriptStackTrace) { Send-Line "$($_.ScriptStackTrace)" }
    }
    finally {
        $Sync['Phase'] = ''
        $Sync['Completed'] = $true
    }
}

function Start-Work {
    param([string]$Phase, [string]$RunId, [string[]]$Only, [string]$StatusOverride, [string]$Queue = '',
          # The registry the run generates from (2026-10-06): the SSM one,
          # or the non-SSM one behind the Modify Non-SSM mode.
          [string]$RegistryCsv = '',
          # Performance mode (2026-10-14): the kind (a Get-PerformanceKinds
          # record's Kind) and how many shipments; blank / 0 = not a
          # performance run.
          [string]$PerfKind = '', [int]$PerfCount = 0)

    $sync['Cancelled'] = $false
    $sync['Completed'] = $false
    $sync['Error'] = ''
    $sync['RunId'] = $RunId
    $csv = $RegistryCsv
    if (-not $csv) { $csv = $ScenarioCsv }
    $perfMsgType = ''
    if ($PerfKind) { $perfMsgType = [string](Get-AnyPerformanceKind -Config $cfg -Kind $PerfKind -HarnessRoot $RepoRoot).MsgType }

    $opts = @{
        Phase = $Phase; RunId = $RunId; Only = $Only; StatusOverride = $StatusOverride; Queue = $Queue
        PerfKind = $PerfKind; PerfCount = $PerfCount; PerfMsgType = $perfMsgType
        ConfigPath = $ConfigPath; ScenarioCsv = $csv
        OutRoot = (Join-Path $RepoRoot 'out'); StateDir = (Join-Path $RepoRoot 'state')
        # Every MODIFY kind the core knows (MODIFY, MODIFY2 .. MODIFY5) - read
        # here, where the libraries are loaded; the runspace only runs scripts.
        ModifyTypes = @(Get-HarnessModifyMsgTypes)
        # Where the sender leaves its check list when it stops before the
        # push (2026-10-30) - resolved here for the same reason.
        PrePushCheckPath = (Get-PrePushCheckPath -RunDir (Join-Path (Join-Path $RepoRoot 'out') $RunId))
    }

    $script:Runspace = [runspacefactory]::CreateRunspace()
    $script:Runspace.ApartmentState = 'STA'
    $script:Runspace.ThreadOptions = 'ReuseThread'
    $script:Runspace.Open()

    $script:Shell = [powershell]::Create()
    $script:Shell.Runspace = $script:Runspace
    [void]$script:Shell.AddScript($workScript).AddArgument($sync).AddArgument($RepoRoot).AddArgument($opts)
    $script:AsyncState = $script:Shell.BeginInvoke()

    $btnRun.Enabled = $false
    $btnModify.Enabled = $false
    $btnAbort.Enabled = $true
    # The queue is baked into the run's manifest at generation, so the combo
    # is frozen from the ADD phase until the MODIFY phase has gone - otherwise
    # the banner could disagree with the MODIFYs about to be sent.
    $cboQueue.Enabled = $false
    $timer.Start()
}

function Stop-Work {
    # Dispose in the completion handler, never by tearing the runspace down
    # mid-flight - that is how a shipment ends up half-sent.
    $timer.Stop()
    if ($script:Shell) {
        try { if ($script:AsyncState) { [void]$script:Shell.EndInvoke($script:AsyncState) } } catch { }
        $script:Shell.Dispose()
        $script:Shell = $null
    }
    if ($script:Runspace) {
        $script:Runspace.Close()
        $script:Runspace.Dispose()
        $script:Runspace = $null
    }
    $script:AsyncState = $null
    $btnAbort.Enabled = $false
    $btnRun.Enabled = $script:ConfigOk
    # Unfreeze the queue choice only when no run is waiting at a gate.
    $cboQueue.Enabled = ($script:ConfigOk -and -not $sync['AddDone'] -and -not $sync['PushPending'])
}

# ============================================================== progress
function Update-Progress {
    $runId = [string]$sync['RunId']
    if (-not $runId) { return }
    $runDir = Join-Path (Join-Path $RepoRoot 'out') $runId
    $pass = 0; $fail = 0; $done = 0
    $runlog = Join-Path $runDir 'runlog.csv'
    if (Test-Path $runlog) {
        try {
            foreach ($r in @(Import-Csv -Path $runlog)) {
                $done++
                if ([string]$r.Status -eq 'OK') { $pass++ } else { $fail++ }
            }
        } catch { }   # mid-append read: just try again on the next tick
    }
    $phase = [string]$sync['Phase']
    if ($script:PhaseTotal -gt 0 -and $phase -like 'Sending*') {
        $lblProgress.Text = ('{0} - case {1} of {2}' -f $phase, [Math]::Min($done + 1, $script:PhaseTotal), $script:PhaseTotal)
    } elseif ($phase) {
        $lblProgress.Text = $phase
    }
    $lblCounts.Text = ('{0} passed, {1} failed' -f $pass, $fail)
}

# ============================================================== timer
# The ONLY place the log pane and progress are written. Everything the
# runspace wants to say arrives through the queue.
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 250
$timer.Add_Tick({
    $drained = 0
    while ($sync['Queue'].Count -gt 0 -and $drained -lt 200) {
        Write-UiLog ([string]$sync['Queue'].Dequeue())
        $drained++
    }
    Update-Progress

    if ($sync['Completed']) {
        # Drain whatever landed between the loop above and completion.
        while ($sync['Queue'].Count -gt 0) { Write-UiLog ([string]$sync['Queue'].Dequeue()) }
        Stop-Work
        if ($sync['Cancelled']) {
            $lblProgress.Text = 'Cancelled'
            Write-UiLog ''
            Write-UiLog 'Run cancelled. The messages already sent are in the run log; nothing was torn down mid-put.'
        } elseif ($sync['Error']) {
            $lblProgress.Text = 'Failed'
        } else {
            $lblProgress.Text = 'Done'
        }

        # THE FIRST GATE (owner, 2026-10-30): the ADD phase stopped before the
        # status push - setup messages went out and / or a PDRY case needs
        # its manual step while the loads are PLANNED. The check list the
        # sender wrote goes in the log, the box and the button read Push
        # Status, and the push stage runs when the owner says go ahead.
        if ($sync['PushPending'] -and -not $sync['Cancelled']) {
            Show-PrePushCheck -RunId ([string]$sync['RunId'])
            Show-ManualSteps -RunId ([string]$sync['RunId']) -Stage 'beforeStatusPush'
            $chkVerified.Enabled = $true
            Write-UiLog ''
            Write-UiLog 'STOPPED BEFORE THE STATUS PUSH. Check the shipments above in TMS (two stops after the setup messages; the'
            Write-UiLog 'manual step if one is shown), then tick the box and press Push Status. The settle wait that is still owed'
            Write-UiLog 'since the last setup message runs first, then every case is pushed to its status and the Send MODIFY gate opens.'
        }
        # The gate opens only after the ADD phase actually completed.
        if ($sync['AddDone'] -and -not $sync['Cancelled']) {
            $chkVerified.Enabled = $true
            Show-ManualSteps -RunId ([string]$sync['RunId']) -Stage 'afterStatusPush'
            Write-UiLog ''
            Write-UiLog 'ADD phase complete. The interim report above lists every shipment id against its test name,'
            Write-UiLog 'and the regression CSV (path in the log above, under results\) has the load id, the status after'
            Write-UiLog 'ADD and the status reached per case. Check them, then tick the box to enable Send MODIFY.'
            Write-UiLog 'Check them, then tick the box at the bottom to unlock Send MODIFY.'
        }
        Update-ModifyGate
    }
})

# ============================================================== manual steps at the gate
function Show-ManualSteps {
    # config.manualSteps.afterStatusPush against the run's cases (manifest +
    # status-results.csv for the load ids): the banner in the log, the red
    # notice above the gate, the red gate checkbox. Nothing when no case
    # matches. Never lets a read failure stop the gate from opening.
    # -Stage (2026-10-30): beforeStatusPush at the first gate (the loads are
    # PLANNED - the PDRY step), afterStatusPush at the Send MODIFY gate.
    param([string]$RunId, [string]$Stage = '')
    try {
        if (-not $RunId) { return }
        $dir = Join-Path (Join-Path $RepoRoot 'out') $RunId
        $manifestPath = Join-Path $dir 'manifest.csv'
        if (-not (Test-Path $manifestPath)) { return }
        $loadIds = @{}
        # Load ids: status-results.csv after the push; before it, the check
        # list the sender wrote at the stop.
        foreach ($src in @((Join-Path $dir 'status-results.csv'), (Get-PrePushCheckPath -RunDir $dir))) {
            if (-not (Test-Path $src)) { continue }
            foreach ($sr in @(Import-Csv -Path $src)) {
                $id = (Get-RowValue $sr 'SystemLoadId').Trim()
                if ($id -and -not $loadIds.ContainsKey([string]$sr.LegacyShipNum)) { $loadIds[[string]$sr.LegacyShipNum] = $id }
            }
        }
        # The same case records Send-Payloads builds (the lib's, with each
        # ADD record's service token), so the window names the same steps
        # for the same loads as the console does.
        $cases = @(Get-ManualStepCases -Rows @(Import-Csv -Path $manifestPath | Where-Object { [string]$_.MsgType -eq 'ADD' }) -RunDir $dir -Config $cfg -LoadIds $loadIds)
        $steps = @(Get-ManualSteps -Config $cfg -Cases $cases -Stage $Stage)
        if ($steps.Count -eq 0) { return }
        Write-UiLog ''
        foreach ($line in @(Format-ManualStepBanner -Steps $steps)) { Write-UiLog $line }
        $lblManual.Text = '  MANUAL STEP: ' + [string]$steps[0].Step + $(if ($steps.Count -gt 1) { "  (+$($steps.Count - 1) more - see the log)" } else { '' })
        $lblManual.Visible = $true
        # Take the notice's 30 px off the log's CURRENT height (the window
        # may be maximised) - and only once; Hide-ManualSteps gives it back.
        if (-not $script:ManualShown) { $txtLog.Height = [Math]::Max(60, $txtLog.Height - 30); $script:ManualShown = $true }
        $chkVerified.Text = 'I have done the MANUAL STEP above and verified the shipments and their statuses'
        if ($sync['PushPending']) { $chkVerified.Text = 'I have done the MANUAL STEP above and checked the shipments after the setup messages' }
        $chkVerified.Size = New-Object System.Drawing.Size(470, 24)
        $chkVerified.ForeColor = [System.Drawing.Color]::Firebrick
        $chkVerified.Font = New-Object System.Drawing.Font($script:GateFont, [System.Drawing.FontStyle]::Bold)
    } catch {
        Write-UiLog "(manual-step check skipped: $($_.Exception.Message))"
    }
}

function Hide-ManualSteps {
    $lblManual.Visible = $false
    $lblManual.Text = ''
    if ($script:ManualShown) { $txtLog.Height = $txtLog.Height + 30; $script:ManualShown = $false }
    $chkVerified.Text = 'I have verified the shipments and their statuses'
    $chkVerified.Size = New-Object System.Drawing.Size(340, 24)
    $chkVerified.ForeColor = $script:GateForeColor
    $chkVerified.Font = $script:GateFont
}

# ============================================================== the first gate: the check before the push (owner, 2026-10-30)
function Show-PrePushCheck {
    # The check list Send-Payloads wrote when it stopped before the status
    # push (out\<RunId>\check-before-push.csv): one line per case - ship id,
    # load id, the status TMS holds, stops / legs, whether its setup message
    # went out - formatted by the same lib function the console uses. The
    # box reads 'checked the shipments after the setup messages', the button
    # 'Push Status'. Never lets a read failure stop the gate from opening.
    param([string]$RunId)
    try {
        if (-not $RunId) { return }
        $dir = Join-Path (Join-Path $RepoRoot 'out') $RunId
        $path = Get-PrePushCheckPath -RunDir $dir
        Write-UiLog ''
        Write-UiLog '=== Check before the status push (the loads as TMS holds them now) ==='
        if (Test-Path $path) {
            foreach ($line in @(Format-PrePushCheckLines -Rows @(Import-Csv -Path $path))) { Write-UiLog $line }
            Write-UiLog "  list: $path"
        } else {
            Write-UiLog '  (no check list was written - see the sender output above)'
        }
        $chkVerified.Text = 'I have checked the shipments after the setup messages (two stops, status)'
        $chkVerified.Size = New-Object System.Drawing.Size(470, 24)
    } catch {
        Write-UiLog "(pre-push check list not shown: $($_.Exception.Message))"
    }
}

# ============================================================== the gate
function Update-ModifyGate {
    # Send MODIFY needs BOTH: the ADD phase finished, and the operator has
    # ticked the box. There is deliberately no other route to a MODIFY.
    # The same box and button serve the FIRST gate (2026-10-30): while the
    # push is pending they read Push Status and start the push stage, which
    # is the only way to the second gate.
    $running = -not $sync['Completed']
    if ($sync['PushPending']) { $btnModify.Text = 'Push Status' } else { $btnModify.Text = 'Send MODIFY' }
    $btnModify.Enabled = (($sync['AddDone'] -or $sync['PushPending']) -and $chkVerified.Checked -and -not $running)
}

# ============================================================== events
$txtFilter.Add_TextChanged({ Update-ScenarioList })

$btnAll.Add_Click({
    for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) { $clbScenarios.SetItemChecked($i, $true) }
})
$btnNone.Add_Click({
    for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) { $clbScenarios.SetItemChecked($i, $false) }
})

$modeChanged = {
    $single = $rbSingle.Checked
    $nonSsm = $rbNonSsm.Checked
    $perf = $rbPerf.Checked
    $cboStatus.Enabled = $single
    # Performance mode swaps the status combo for the kind + shipments
    # controls; the other modes get the status row back.
    $cboStatus.Visible = -not $perf
    $lblStatusHint.Visible = -not $perf
    $cboPerfKind.Visible = $perf
    $lblPerfCount.Visible = $perf
    $nudPerfCount.Visible = $perf
    $lblPerfHint.Visible = $perf
    $lblStatus.Text = 'Target status:'
    if ($perf) { $lblStatus.Text = 'Perf kind:' }
    # The test cases page follows the mode: the SSM registry for Full
    # regression / Single test, the non-SSM registry for Modify Non-SSM,
    # and in Performance mode the rows the core says qualify for the kind
    # (read-only - the run cycles them; the cut is the core's, not a tick).
    $wantList = $scenarios
    if ($nonSsm) { $wantList = $scenariosNonSsm }
    if ($perf) {
        $kinfo = Get-SelectedPerfKind
        $wantList = @()
        if ($kinfo -and (Test-PerfKindIsFlow $kinfo)) {
            # An EDI or TU kind is one flow: the page names it, nothing to tick.
            # A kind of several rows (EDI_214 = 214 A + 214 AA, EDI_990 = 990 D
            # + 990 A, DELETE_NONSSM = Delete WRS + Delete WMS) lists each row:
            # the N shipments are dealt over them equally (the core's Rows).
            $flowRows = @($kinfo.Flow)
            if ($kinfo.PSObject.Properties['Rows'] -and @($kinfo.Rows).Count -gt 1) { $flowRows = @($kinfo.Rows) }
            # To what: the core's Target when the kind says (a Budex kind:
            # a spread over three statuses, or the locations list - no
            # shipment), else shipments at the kind's status.
            $where = "shipments the database holds at $($kinfo.Status)"
            if ($kinfo.PSObject.Properties['Target'] -and "$($kinfo.Target)" -ne '') { $where = [string]$kinfo.Target }
            $wantList = @($flowRows | ForEach-Object { [pscustomobject]@{ ScenarioId = $_.ScenarioId; Name = ('{0} to {1}{2}' -f $_.Action, $where, $(if ($flowRows.Count -gt 1) { ' - 1 in {0} of the messages' -f $flowRows.Count } else { '' })) } })
            $lblPerfHint.Text = "$($kinfo.Label): $where$(if ($flowRows.Count -gt 1) { " dealt equally over $($flowRows.Count) payloads" } else { '' })"
        } elseif ($kinfo) {
            # ADD kinds: the rows whose ADD is cycled. MODIFY kinds: the
            # MODIFY scenarios applied to the existing shipments, cycled -
            # tick one to make every message that change (owner: "do non
            # alc change"). The core says which rows qualify.
            $wantList = @(Get-PerformanceEligibleScenarios -Scenarios (Get-PerfSourceScenarios $kinfo) -Kind $kinfo.Kind -Config $cfg -HarnessRoot $RepoRoot |
                          Where-Object { $_.Eligible } | ForEach-Object { $_.Scenario })
            if ($kinfo.MsgType -eq 'ADD') { $lblPerfHint.Text = "$($kinfo.Label): $($wantList.Count) row(s) to cycle - tick which" }
            else { $lblPerfHint.Text = "$($kinfo.Label): tick the MODIFY(s) to apply" }
        }
        $script:AllScenarios = $wantList
        Update-ScenarioList
        for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) { $clbScenarios.SetItemChecked($i, $true) }
        $clbScenarios.Enabled = ($kinfo -and -not (Test-PerfKindIsFlow $kinfo))
    } else {
        $clbScenarios.Enabled = $true
        if (-not [object]::ReferenceEquals($script:AllScenarios, $wantList)) {
            $script:AllScenarios = $wantList
            Update-ScenarioList
        }
    }
    if ($nonSsm) {
        # Since 2026-10-08 the non-SSM registry is a matrix too (owner: "i
        # want all status"): the ADD lands at OPEN and the push climbs from
        # there (setLoadToPlanned, tender, accept) to every applicable status.
        $lblStatusHint.Text = 'modify non-SSM: ADD lands at OPEN, pushed from there to every applicable status, gate, then MODIFY'
        # That walk starts with setLoadToPlanned: the JSON status API's
        # template, or - since 2026-11-02 (owner: "modify non ssm for asb
        # queue is not working use the soap calls we use for modify") -
        # the SOAP operation config.statusApi.operations.setLoadToPlanned
        # names. A queue whose status API has neither would fail every
        # case above OPEN by name (2026-10-13, run-20261013-144723: the box
        # stood on the SOAP-side queue and 3 of 4 cases failed before
        # anyone looked). Point the box at a queue whose status API can
        # make the call when the current choice cannot - the same question
        # Send-Payloads asks before its first ADD; the operator can still
        # pick another queue by hand. With the SOAP name configured every
        # queue can, and the box stays where the operator put it.
        if ($script:ConfigOk -and $cboQueue.Enabled) {
            $cur = Get-SelectedQueue
            $able = @(Get-QueuesWithStatusApiOperation -Config $cfg -Operation 'setLoadToPlanned')
            if ($able.Count -gt 0 -and $able -notcontains $cur) {
                for ($i = 0; $i -lt $script:QueueChoices.Count; $i++) { if ($script:QueueChoices[$i].Name -eq $able[0]) { $cboQueue.SelectedIndex = $i } }
                Write-UiLog "Queue box   : switched to $(Get-QueueLabel -Config $cfg -QueueName $able[0]) = $($able[0]) for Modify Non-SSM - its walk starts with setLoadToPlanned, which that queue's status API has and $cur's does not (a SOAP service plans a load only once config.statusApi.operations.setLoadToPlanned names the operation); $cur would fail every case above OPEN by name."
            }
        }
    }
    $btnRun.Text = 'Run ADD + Push Status'
    if ($perf) {
        $btnRun.Text = 'Run Performance'
        $kinfo = Get-SelectedPerfKind
        if ($kinfo) {
            $flow = 'ADDs, 40 s, each verified in the database, report'
            if ($kinfo.MsgType -eq 'MODIFY') { $flow = 'NO ADD: existing shipments found in the database, report, gate, the messages, 40 s, report' }
            $lblStatusHint.Text = "performance: N x $($kinfo.Label) - $flow"
            # A kind that names ITS OWN queue (the Budex kinds, 2026-11-03:
            # "only for these 4 thats PCS.WM.SCI.PAYLOAD" - the core's
            # Queue): the box moves there; New-PerformanceRun refuses any
            # other queue by name, so the operator sees it before the run.
            if ($script:ConfigOk -and $cboQueue.Enabled -and $kinfo.PSObject.Properties['Queue'] -and "$($kinfo.Queue)" -ne '' -and (Get-SelectedQueue) -ne [string]$kinfo.Queue) {
                for ($i = 0; $i -lt $script:QueueChoices.Count; $i++) { if ($script:QueueChoices[$i].Name -eq [string]$kinfo.Queue) { $cboQueue.SelectedIndex = $i } }
                Write-UiLog "Queue box   : switched to $($kinfo.QueueLabel) = $($kinfo.Queue) for $($kinfo.Label) - the Budex kinds go to that queue only (config.performance.budex.queue)"
            }
        }
    } elseif ($single) {
        $lblStatusHint.Text = 'single test mode: one scenario at this one status'
        # Single-select: keep only the first ticked row.
        $first = -1
        for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) {
            if ($clbScenarios.GetItemChecked($i)) {
                if ($first -lt 0) { $first = $i } else { $clbScenarios.SetItemChecked($i, $false) }
            }
        }
    } elseif (-not $nonSsm) {
        $lblStatusHint.Text = 'regression mode: every scenario x every applicable status'
    }
}
$rbFull.Add_CheckedChanged($modeChanged)
$rbSingle.Add_CheckedChanged($modeChanged)
$rbNonSsm.Add_CheckedChanged($modeChanged)
$rbPerf.Add_CheckedChanged($modeChanged)
$cboPerfKind.Add_SelectedIndexChanged({ if ($rbPerf.Checked) { & $modeChanged } })

$clbScenarios.Add_ItemCheck({
    param($sender, $e)
    # In single-test mode the list behaves as single-select.
    if ($rbSingle.Checked -and $e.NewValue -eq 'Checked') {
        for ($i = 0; $i -lt $clbScenarios.Items.Count; $i++) {
            if ($i -ne $e.Index) { $clbScenarios.SetItemChecked($i, $false) }
        }
    }
})

$chkVerified.Add_CheckedChanged({ Update-ModifyGate })

$btnRun.Add_Click({
    $perfKind = $null
    if ($rbPerf.Checked) {
        # Performance mode: the core picks the rows; the window supplies the
        # kind, the count and the queue. A kind whose registry is off (the
        # non-SSM one missing) is refused here, before any id is burned.
        $perfKind = Get-SelectedPerfKind
        if (-not $perfKind) { return }
        if ($perfKind.RegistryKey -eq 'modifyNonSsm' -and $scenariosNonSsm.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("$($perfKind.Label) needs the non-SSM registry, which is off (see the startup log).", 'Registry missing', 'OK', 'Warning') | Out-Null
            return
        }
        if ($script:AllScenarios.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("No row of the registry qualifies for $($perfKind.Label).", 'Nothing to send', 'OK', 'Warning') | Out-Null
            return
        }
    }
    $ids = @(Get-SelectedScenarioIds)
    if (-not $perfKind -and $ids.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show('Tick at least one scenario first.', 'Nothing selected', 'OK', 'Warning') | Out-Null
        return
    }
    if ($rbSingle.Checked -and $ids.Count -ne 1) {
        [System.Windows.Forms.MessageBox]::Show('Single test mode runs exactly one scenario.', 'Too many selected', 'OK', 'Warning') | Out-Null
        return
    }

    # Ticking the gate has to mean "I checked THESE shipments", so a new run
    # closes it again.
    $chkVerified.Checked = $false
    $chkVerified.Enabled = $false
    $sync['AddDone'] = $false
    $sync['PushPending'] = $false
    Hide-ManualSteps
    $txtLog.Clear()

    $runId = New-RunId
    $override = ''
    if ($rbSingle.Checked) { $override = [string]$cboStatus.SelectedItem }

    # Messages in the ADD phase = one per scenario-side.
    $script:PhaseTotal = 0
    $queue = Get-SelectedQueue
    if ($perfKind) {
        $count = [int]$nudPerfCount.Value
        $isFlow = Test-PerfKindIsFlow $perfKind
        $perfOnly = @()
        if (-not $isFlow) {
            # The ticked rows: an ADD kind cycles their ADDs, a MODIFY kind
            # applies their MODIFYs to the existing shipments.
            $perfOnly = $ids
            if ($perfOnly.Count -eq 0) {
                [System.Windows.Forms.MessageBox]::Show('Tick at least one row to cycle.', 'Nothing selected', 'OK', 'Warning') | Out-Null
                return
            }
        }
        Write-UiLog "Run $runId  -  PERFORMANCE $($perfKind.Label): $count shipment(s)"
        Write-UiLog "Queue: $queue"
        if ($isFlow) {
            # An EDI or TU kind: the core's own description of the row (what
            # is looked for, what is put in) - the window adds nothing.
            Write-UiLog "Flow: $($perfKind.Description); verified; report; then the gate, the messages, timing.performanceSettleSeconds, report"
        } elseif ($perfKind.MsgType -eq 'ADD') {
            Write-UiLog "Rows cycled: $($perfOnly -join ', ')"
            Write-UiLog 'Flow: ADDs, then timing.performanceSettleSeconds, each shipment verified in the database at its landing status (no status call), report; no MODIFY phase'
        } else {
            Write-UiLog "MODIFY(s) applied, cycled: $($perfOnly -join ', ')"
            Write-UiLog "Flow: NO ADD - $count harness-made shipment(s) that exist in that queue's database at $(Get-PerformanceKindStatus -Config $cfg -KindInfo $perfKind) with a load, newest first; one MODIFY each; verified; report; then the gate, the MODIFYs, timing.performanceSettleSeconds, report"
        }
        Write-UiLog ''
        Start-Work -Phase 'ADD' -RunId $runId -Only $perfOnly -StatusOverride '' -Queue $queue -PerfKind $perfKind.Kind -PerfCount $count
        return
    }
    $registry = ''
    if ($rbNonSsm.Checked) { $registry = $NonSsmScenarioCsv }
    Write-UiLog "Run $runId  -  $($ids.Count) scenario(s): $($ids -join ', ')"
    Write-UiLog "Queue: $queue"
    if ($override) { Write-UiLog "Target status override: $override" }
    if ($registry) { Write-UiLog "Registry: $registry (modify non-SSM - the ADD lands at OPEN and is pushed from there to each case's status; then the gate, then the MODIFY)" }
    Write-UiLog ''
    Start-Work -Phase 'ADD' -RunId $runId -Only $ids -StatusOverride $override -Queue $queue -RegistryCsv $registry
})

$btnModify.Add_Click({
    $runId = [string]$sync['RunId']
    if (-not $runId) { return }
    if ($sync['PushPending']) {
        # THE FIRST GATE (owner, 2026-10-30): go ahead with the status push.
        # Nothing is re-sent; the sender finishes the settle wait still owed
        # since the last setup message, pushes, and the Send MODIFY gate
        # opens on completion.
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "Push every case of run $runId to its operational status now?`r`n`r`nThe wait still owed since the last setup message runs first. A two-stop load found at OPEN is set to PLANNED first, then tendered as its case asks.",
            'Push Status', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        $script:PhaseTotal = 0
        $chkVerified.Checked = $false
        $chkVerified.Enabled = $false
        Hide-ManualSteps
        Start-Work -Phase 'PUSH' -RunId $runId -Only @() -StatusOverride ''
        return
    }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "Send the MODIFY messages for run $runId?`r`n`r`nScenarios that never reached their required status will be skipped.",
        'Send MODIFY', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    $script:PhaseTotal = 0
    # The MODIFY phase clears the gate on completion, which is what lets the
    # queue choice thaw for the next run.
    $sync['AddDone'] = $false
    Start-Work -Phase 'MODIFY' -RunId $runId -Only @() -StatusOverride ''
})

$btnAbort.Add_Click({
    # Set the flag and let the runner stop at a message boundary. Nothing is
    # killed mid-put or mid-API-call.
    $sync['Cancelled'] = $true
    $btnAbort.Enabled = $false
    Write-UiLog ''
    Write-UiLog 'Abort requested - stopping cleanly after the message in flight...'
})

$btnReport.Add_Click({
    $repDir = Join-Path $RepoRoot 'reports'
    if ($script:ConfigOk -and $cfg.PSObject.Properties['reporting'] -and $cfg.reporting.PSObject.Properties['dir'] -and $cfg.reporting.dir) {
        $repDir = Resolve-HarnessPath -HarnessRoot $RepoRoot -Path ([string]$cfg.reporting.dir)
    }
    if (-not (Test-Path $repDir)) {
        [System.Windows.Forms.MessageBox]::Show("No reports yet - $repDir does not exist.", 'Open Report', 'OK', 'Information') | Out-Null
        return
    }
    $books = @(Get-ChildItem -Path $repDir -Filter '*.xlsx' -File | Sort-Object LastWriteTime -Descending)
    if ($books.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("No workbooks in $repDir yet.", 'Open Report', 'OK', 'Information') | Out-Null
        return
    }
    Invoke-Item -Path $books[0].FullName
})

$form.Add_FormClosing({
    param($sender, $e)
    if (-not $sync['Completed']) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "A run is still in progress.`r`n`r`nClose anyway? The run will be asked to stop cleanly first - shipments already sent stay sent.",
            'Run in progress', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { $e.Cancel = $true; return }

        # Ask for a clean stop and WAIT for it rather than tearing the
        # runspace down underneath an MQ put or an API call.
        $sync['Cancelled'] = $true
        $deadline = [datetime]::UtcNow.AddSeconds(60)
        while (-not $sync['Completed'] -and [datetime]::UtcNow -lt $deadline) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 200
        }
    }
    Stop-Work
})

# ============================================================== startup
$form.Add_Shown({
    if (-not $script:ConfigOk) {
        # Config is broken: say so in full and leave the run buttons dead.
        $btnRun.Enabled = $false
        $btnModify.Enabled = $false
        Write-UiLog '*** CONFIGURATION ERROR - the harness cannot run ***'
        Write-UiLog $loadError
        Write-UiLog ''
        Write-UiLog "Config : $ConfigPath"
        Write-UiLog "Scenarios: $ScenarioCsv"
        $lblProgress.Text = 'Config error'
        return
    }

    Update-ScenarioList
    Write-UiLog "Environment : $($cfg.mq.queueManager)  $($cfg.mq.host):$($cfg.mq.port)  $($cfg.mq.channel)"
    Write-UiLog "Queues      : $(@($script:QueueChoices | ForEach-Object { if ($_.Profile) { '{0} = {1} [{2}]' -f $_.Label, $_.Name, $_.Profile } else { '{0} = {1}' -f $_.Label, $_.Name } }) -join ', ')  -  pick one in the Queue box; the run goes there"
    $profiled = @($script:QueueChoices | Where-Object { $_.Profile })
    if ($profiled.Count -gt 0) {
        Write-UiLog "Profiles    : $(@($profiled | ForEach-Object { '[{0}] on {1} ({2})' -f $_.Profile, $_.Label, $_.Name }) -join ', ')  -  the queue's TMS database, status API and waits (config routing.queueProfiles; tools\Swap-WmAsbQueues.ps1 moves it between WM and ASB)"
    }
    Write-UiLog "Database    : $($cfg.database.user)@$($cfg.database.host):$($cfg.database.port)/$($cfg.database.serviceName)"
    Write-UiLog "Scenarios   : $($scenarios.Count) enabled in $ScenarioCsv"
    if ($scenariosNonSsm.Count -gt 0) {
        $fams = @($scenariosNonSsm | ForEach-Object { $_.Family } | Sort-Object -Unique) -join ', '
        Write-UiLog "Non-SSM     : $($scenariosNonSsm.Count) enabled in $NonSsmScenarioCsv (families $fams) - the Modify Non-SSM mode: ADD lands at OPEN, pushed from there to every applicable status, gate, MODIFY"
    } elseif ($script:NonSsmNote) {
        Write-UiLog "Non-SSM     : $($script:NonSsmNote)"
    }
    # Performance mode (2026-10-14): which rows of each registry qualify
    # for each kind - the core's verdict, so the operator sees the cut
    # before picking a count.
    $perfParts = @()
    foreach ($pk in $script:PerfKinds) {
        if (Test-PerfKindIsFlow $pk) {
            $to = 'shipments at ' + $pk.Status
            if ($pk.PSObject.Properties['Target'] -and "$($pk.Target)" -ne '') { $to = [string]$pk.Target }
            $perfParts += ('{0} ({1})' -f $pk.Label, $to); continue
        }
        $n = @(Get-PerformanceEligibleScenarios -Scenarios (Get-PerfSourceScenarios $pk) -Kind $pk.Kind -Config $cfg -HarnessRoot $RepoRoot | Where-Object { $_.Eligible }).Count
        if ($pk.MsgType -eq 'ADD') { $perfParts += ('{0} ({1} row(s))' -f $pk.Label, $n) }
        else { $perfParts += ('{0} (existing shipments at {1}, {2} MODIFY(s))' -f $pk.Label, (Get-PerformanceKindStatus -Config $cfg -KindInfo $pk), $n) }
    }
    Write-UiLog "Performance : $($perfParts -join ', ') - N shipments of one kind; ADD kinds send ADDs, the others go to shipments that already exist in the queue's database; $(Get-PerformanceSettleSeconds -Config $cfg -Manifest @([pscustomobject]@{ RunKind = 'PERFORMANCE' }))s after the ADDs and after the MODIFYs (timing.performanceSettleSeconds), same gate"
    Write-UiLog ''

    # Credentials: prompt at startup only when they are not already
    # resolvable, and hold them in memory for the session. Neither secret is
    # ever written to disk or shown in this log.
    $dbTarget = 'TMS_DB'
    if ($cfg.database.PSObject.Properties['credentialTarget'] -and $cfg.database.credentialTarget) {
        $dbTarget = [string]$cfg.database.credentialTarget
    }
    $haveDb = [bool]([Environment]::GetEnvironmentVariable('TMS_DB_PASSWORD')) -or [bool](Get-CredManPassword -Target $dbTarget)
    if ($haveDb) {
        Write-UiLog "Oracle credential: resolved (env or Credential Manager '$dbTarget')."
    } else {
        Write-UiLog "Oracle credential: NOT resolvable - Verify-Ids will prompt, or set it with:"
        Write-UiLog "  cmdkey /generic:$dbTarget /user:$($cfg.database.user) /pass"
    }

    # Every scenario runs against every settable status it is applicable to,
    # and anything other than PLANNED needs an API call, so a token is
    # effectively always required now.
    $needsStatus = @($script:AllScenarios | Where-Object {
        @($_.ApplicableStatuses | Where-Object { $_ -ne 'PLANNED' }).Count -gt 0 }).Count
    try {
        $st = Get-StatusApiSettings -Config $cfg
        if (Test-StatusApiTokenAvailable -Settings $st) {
            Write-UiLog "Status API token : resolved (env or Credential Manager '$($st.CredentialTarget)')."
        } elseif ($needsStatus -gt 0) {
            Write-UiLog "Status API token : NOT resolvable, and $needsStatus scenario(s) need one. Set it with:"
            Write-UiLog "  cmdkey /generic:$($st.CredentialTarget) /user:api /pass"
        } else {
            Write-UiLog 'Status API token : not needed - every scenario is PLANNED-only.'
        }
        Write-UiLog "Status API       : $($st.Environment) [$($st.Protocol)]  plan id $($st.SystemPlanId)"
        Write-UiLog "Operations       : processTender / processTenderAccept / $($st.ReturnToOpenOperationName) - all four statuses verified live 2026-09-03."
        # A queue with a status API of its own (statusApi.byQueue - the WM
        # queue's APIM JSON endpoint since 2026-10-05) has its own secret;
        # say up front whether THAT one resolves, because Send-Payloads
        # stops before the first ADD when it does not.
        # An entry is keyed by a queue name or by a PROFILE name
        # (routing.queueProfiles, 2026-10-13); either way the line names
        # the QUEUE(s) it applies to, so the operator sees which side of
        # the Queue box has the JSON API today.
        $bqp = $cfg.statusApi.PSObject.Properties['byQueue']
        if ($bqp -and $bqp.Value) {
            foreach ($qe in @($bqp.Value.PSObject.Properties | Where-Object { $_.Name -notlike '_*' })) {
                foreach ($qn in @(Get-QueuesForRuleKey -Config $cfg -Key $qe.Name)) {
                    if (-not (Test-QueueSectionOverride -Config $cfg -Queue $qn -Section 'statusApi')) { continue }
                    $sq = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $qn)
                    $who = $qn
                    if ([string]$qe.Name -ne $qn) { $who = ('{0} = {1} [{2}]' -f (Get-QueueLabel -Config $cfg -QueueName $qn), $qn, [string]$qe.Name) }
                    if (Test-StatusApiTokenAvailable -Settings $sq) {
                        Write-UiLog "Status API ($who): $($sq.Environment) [$($sq.Protocol)] - secret resolved (env or Credential Manager '$($sq.CredentialTarget)')."
                    } else {
                        Write-UiLog "Status API ($who): $($sq.Environment) [$($sq.Protocol)] - secret NOT resolvable; a run on this queue will stop before its first ADD. Set it with:"
                        Write-UiLog "  cmdkey /generic:$($sq.CredentialTarget) /user:api /pass"
                    }
                }
            }
        }
        Write-UiLog 'NOTE: the status after each MODIFY is read and reported (Status After MODIFY column, and the regression'
        Write-UiLog '      CSV) - informational only; a move off the pushed status is recorded, not failed.'
    } catch {
        Write-UiLog "Status API: $($_.Exception.Message)"
    }

    # The TMS load database: where the load id, the status poll and the
    # carrier come from. Without it every push reports UNVERIFIED and its
    # MODIFY is skipped, so say so up front rather than after the ADDs.
    try {
        $ld = Get-LoadDbSettings -Config $cfg
        if (-not $ld) {
            Write-UiLog 'Load database    : NOT configured (config.json loadDatabase) - status pushes will be UNVERIFIED'
        } else {
            Write-UiLog "Load database    : $($ld.User)@$($ld.JdbcUrl)"
            if (Test-LoadDbPasswordAvailable -Settings $ld) {
                Write-UiLog "Load DB credential: resolved (env or Credential Manager '$($ld.CredentialTarget)')."
            } else {
                Write-UiLog 'Load DB credential: NOT resolvable - the ADD phase will prompt, or set it with:'
                Write-UiLog "  cmdkey /generic:$($ld.CredentialTarget) /user:$($ld.User) /pass"
            }
            if (-not $ld.SchemaKnown) { Write-UiLog 'Load database    : queries not configured - run tools\Probe-LoadDb.ps1. See TODO.md.' }
        }
    } catch {
        Write-UiLog "Load database: $($_.Exception.Message)"
    }
    Write-UiLog ''
    Write-UiLog 'Ready. Tick the scenarios to run, then Run ADD + Push Status.'
})

[void]$form.ShowDialog()
$form.Dispose()
