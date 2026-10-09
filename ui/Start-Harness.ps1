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
        if ($p.Name -notlike '_*') { $script:QueueChoices += [pscustomobject]@{ Label = [string]$p.Value; Name = [string]$p.Name } }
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
# The dropped list is wider than the box so the longest name
# ('ASB  PCS.WM.I2.PAYLOAD_ASB') reads in full while choosing.
$cboQueue.DropDownWidth = 240
$cboQueue.Anchor = 'Top, Right'
$cboQueue.Enabled = $false
if ($script:ConfigOk) {
    foreach ($c in $script:QueueChoices) { [void]$cboQueue.Items.Add(('{0}  {1}' -f $c.Label, $c.Name)) }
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
            & (Join-Path $RepoRoot 'Generate-Payloads.ps1') @genArgs 6>&1 |
                ForEach-Object { Send-Line ([string]$_) }

            if ($Sync['Cancelled']) { Send-Line 'Cancelled before verification.'; return }

            $Sync['Phase'] = 'Verifying payloads'
            Send-Line ''
            Send-Line '=== Test-Payload (guardrail 7 - required before any send) ==='
            & (Join-Path $RepoRoot 'Test-Payload.ps1') -ConfigPath $Opts.ConfigPath `
                -OutRoot $Opts.OutRoot -RunId $Opts.RunId 6>&1 |
                ForEach-Object { Send-Line ([string]$_) }

            if ($Sync['Cancelled']) { Send-Line 'Cancelled before sending.'; return }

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

            $Sync['AddDone'] = $true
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
        # before deciding to tick the box.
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
          [string]$RegistryCsv = '')

    $sync['Cancelled'] = $false
    $sync['Completed'] = $false
    $sync['Error'] = ''
    $sync['RunId'] = $RunId
    $csv = $RegistryCsv
    if (-not $csv) { $csv = $ScenarioCsv }

    $opts = @{
        Phase = $Phase; RunId = $RunId; Only = $Only; StatusOverride = $StatusOverride; Queue = $Queue
        ConfigPath = $ConfigPath; ScenarioCsv = $csv
        OutRoot = (Join-Path $RepoRoot 'out'); StateDir = (Join-Path $RepoRoot 'state')
        # Every MODIFY kind the core knows (MODIFY, MODIFY2 .. MODIFY5) - read
        # here, where the libraries are loaded; the runspace only runs scripts.
        ModifyTypes = @(Get-HarnessModifyMsgTypes)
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
    # Unfreeze the queue choice only when no run is waiting at the gate.
    $cboQueue.Enabled = ($script:ConfigOk -and -not $sync['AddDone'])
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

        # The gate opens only after the ADD phase actually completed.
        if ($sync['AddDone'] -and -not $sync['Cancelled']) {
            $chkVerified.Enabled = $true
            Show-ManualSteps -RunId ([string]$sync['RunId'])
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
    param([string]$RunId)
    try {
        if (-not $RunId) { return }
        $dir = Join-Path (Join-Path $RepoRoot 'out') $RunId
        $manifestPath = Join-Path $dir 'manifest.csv'
        if (-not (Test-Path $manifestPath)) { return }
        $loadIds = @{}
        $srPath = Join-Path $dir 'status-results.csv'
        if (Test-Path $srPath) {
            foreach ($sr in @(Import-Csv -Path $srPath)) {
                $id = (Get-RowValue $sr 'SystemLoadId').Trim()
                if ($id) { $loadIds[[string]$sr.LegacyShipNum] = $id }
            }
        }
        $cases = @()
        foreach ($m in @(Import-Csv -Path $manifestPath | Where-Object { [string]$_.MsgType -eq 'ADD' })) {
            $ship = [string]$m.LegacyShipNum
            $load = ''; if ($loadIds.ContainsKey($ship)) { $load = $loadIds[$ship] }
            $tcId = (Get-RowValue $m 'TestCaseId')
            if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$m.ScenarioId) -Status (Get-RowValue $m 'Status') }
            $cases += [pscustomobject]@{ ScenarioId = [string]$m.ScenarioId; Name = (Get-RowValue $m 'Name'); TestCaseId = $tcId
                                         LegacyShipNum = $ship; SystemLoadId = $load }
        }
        $steps = @(Get-ManualSteps -Config $cfg -Cases $cases)
        if ($steps.Count -eq 0) { return }
        Write-UiLog ''
        foreach ($line in @(Format-ManualStepBanner -Steps $steps)) { Write-UiLog $line }
        $lblManual.Text = '  MANUAL STEP: ' + [string]$steps[0].Step + $(if ($steps.Count -gt 1) { "  (+$($steps.Count - 1) more - see the log)" } else { '' })
        $lblManual.Visible = $true
        # Take the notice's 30 px off the log's CURRENT height (the window
        # may be maximised) - and only once; Hide-ManualSteps gives it back.
        if (-not $script:ManualShown) { $txtLog.Height = [Math]::Max(60, $txtLog.Height - 30); $script:ManualShown = $true }
        $chkVerified.Text = 'I have done the MANUAL STEP above and verified the shipments and their statuses'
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

# ============================================================== the gate
function Update-ModifyGate {
    # Send MODIFY needs BOTH: the ADD phase finished, and the operator has
    # ticked the box. There is deliberately no other route to a MODIFY.
    $running = -not $sync['Completed']
    $btnModify.Enabled = ($sync['AddDone'] -and $chkVerified.Checked -and -not $running)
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
    $cboStatus.Enabled = $single
    # The test cases page follows the mode: the SSM registry for Full
    # regression / Single test, the non-SSM registry for Modify Non-SSM.
    $wantList = $scenarios
    if ($nonSsm) { $wantList = $scenariosNonSsm }
    if (-not [object]::ReferenceEquals($script:AllScenarios, $wantList)) {
        $script:AllScenarios = $wantList
        Update-ScenarioList
    }
    if ($nonSsm) {
        # Since 2026-10-08 the non-SSM registry is a matrix too (owner: "i
        # want all status"): the ADD lands at OPEN and the push climbs from
        # there (setLoadToPlanned, tender, accept) to every applicable status.
        $lblStatusHint.Text = 'modify non-SSM: ADD lands at OPEN, pushed from there to every applicable status, gate, then MODIFY'
    }
    $btnRun.Text = 'Run ADD + Push Status'
    if ($single) {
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
    $ids = @(Get-SelectedScenarioIds)
    if ($ids.Count -eq 0) {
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
    Hide-ManualSteps
    $txtLog.Clear()

    $runId = New-RunId
    $override = ''
    if ($rbSingle.Checked) { $override = [string]$cboStatus.SelectedItem }

    # Messages in the ADD phase = one per scenario-side.
    $script:PhaseTotal = 0
    $queue = Get-SelectedQueue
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
    Write-UiLog "Queues      : $(@($script:QueueChoices | ForEach-Object { '{0} = {1}' -f $_.Label, $_.Name }) -join ', ')  -  pick one in the Queue box; the run goes there"
    Write-UiLog "Database    : $($cfg.database.user)@$($cfg.database.host):$($cfg.database.port)/$($cfg.database.serviceName)"
    Write-UiLog "Scenarios   : $($scenarios.Count) enabled in $ScenarioCsv"
    if ($scenariosNonSsm.Count -gt 0) {
        $fams = @($scenariosNonSsm | ForEach-Object { $_.Family } | Sort-Object -Unique) -join ', '
        Write-UiLog "Non-SSM     : $($scenariosNonSsm.Count) enabled in $NonSsmScenarioCsv (families $fams) - the Modify Non-SSM mode: ADD lands at OPEN, pushed from there to every applicable status, gate, MODIFY"
    } elseif ($script:NonSsmNote) {
        Write-UiLog "Non-SSM     : $($script:NonSsmNote)"
    }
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
        $bqp = $cfg.statusApi.PSObject.Properties['byQueue']
        if ($bqp -and $bqp.Value) {
            foreach ($qe in @($bqp.Value.PSObject.Properties | Where-Object { $_.Name -notlike '_*' })) {
                if (-not (Test-QueueSectionOverride -Config $cfg -Queue $qe.Name -Section 'statusApi')) { continue }
                $sq = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $qe.Name)
                if (Test-StatusApiTokenAvailable -Settings $sq) {
                    Write-UiLog "Status API ($($qe.Name)): $($sq.Environment) [$($sq.Protocol)] - secret resolved (env or Credential Manager '$($sq.CredentialTarget)')."
                } else {
                    Write-UiLog "Status API ($($qe.Name)): $($sq.Environment) [$($sq.Protocol)] - secret NOT resolvable; a run on this queue will stop before its first ADD. Set it with:"
                    Write-UiLog "  cmdkey /generic:$($sq.CredentialTarget) /user:api /pass"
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
