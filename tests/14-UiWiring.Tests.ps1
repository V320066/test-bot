# The runner capabilities the UI is built on, plus a parse check over every
# script in the repo.
#
# The UI itself is a thin shell with no business logic, so there is nothing in
# ui\Start-Harness.ps1 worth testing that is not already tested here or in the
# loader/status/report files. What IS worth pinning is that the shell has
# something real to call: -Only and -RequiredStatusOverride on the generator,
# -MsgTypes and -CancelFlag on the sender. All four work headless too - that is
# the point of putting them in the runner rather than in the form.

$gen  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$send = Join-Path $RepoRoot 'Send-Payloads.ps1'
$outRoot14 = Join-Path $TestTmp 'out-14'
$state14   = Join-Path $TestTmp 'state-14'

It 'every script in the repo parses' {
    # A syntax error in the UI would only show up when someone double-clicks
    # the launcher on the AVD, which is the worst possible time to find it.
    $dirs = @($RepoRoot,
              (Join-Path $RepoRoot 'lib'), (Join-Path $RepoRoot 'ui'),
              (Join-Path $RepoRoot 'tools'), (Join-Path $RepoRoot 'java'),
              (Join-Path $RepoRoot 'tests'))
    $bad = @()
    $count = 0
    foreach ($d in $dirs) {
        if (-not (Test-Path $d)) { continue }
        foreach ($f in @(Get-ChildItem -Path $d -Filter '*.ps1' -File)) {
            $count++
            $errs = $null; $toks = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$toks, [ref]$errs)
            if ($errs -and $errs.Count -gt 0) {
                $bad += ('{0}:{1} {2}' -f $f.Name, $errs[0].Extent.StartLineNumber, $errs[0].Message)
            }
        }
    }
    Assert-True ($count -gt 15) "expected to have parsed the repo's scripts, saw $count"
    Assert-Equal '' ($bad -join ' | ') 'parse errors'
}

It 'the UI ships with its STA launcher, and the launcher uses -STA' {
    # WinForms will not run on an MTA thread and powershell.exe defaults to
    # MTA, so without -STA the form silently never appears.
    $cmd = Join-Path $RepoRoot 'ui/Start-Harness.cmd'
    Assert-True (Test-Path $cmd) 'ui/Start-Harness.cmd exists'
    Assert-True (Test-Path (Join-Path $RepoRoot 'ui/Start-Harness.ps1')) 'ui/Start-Harness.ps1 exists'
    $text = [System.IO.File]::ReadAllText($cmd)
    Assert-Match $text '-STA'
    Assert-Match $text 'Start-Harness\.ps1'
}

It 'the UI contains no business logic - it only calls the harness scripts' {
    # The hard rule for this window. If a record edit, a field map read or an
    # envelope ever appears in the form, it has started reimplementing the
    # core and the two paths can drift.
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    foreach ($forbidden in @('Set-RecordField', 'New-EnvelopeXml', 'Send-MqPayload',
                             'Reserve-ShipmentIds', 'New-StatusApiEnvelope', 'Invoke-DbCheckJava')) {
        Assert-True ($ui.IndexOf($forbidden) -lt 0) "the UI calls $forbidden directly - that belongs in the core"
    }
    # And it must go through the real entry points.
    foreach ($script in @('Generate-Payloads.ps1', 'Test-Payload.ps1', 'Send-Payloads.ps1', 'Publish-RunReport.ps1')) {
        Assert-True ($ui.IndexOf($script) -ge 0) "the UI never invokes $script"
    }
}

# ---- generator: -Only and -RequiredStatusOverride --------------------------
It '-Only restricts the run and burns no ids for unselected scenarios' {
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-only' -Only @('S01_NON_ALC') -Statuses TENDERED 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-only'))
    $ids = @($m | ForEach-Object { [string]$_.ScenarioId } | Sort-Object -Unique)
    Assert-Equal 'S01_NON_ALC' ($ids -join ',') 'only the selected scenario is generated'

    # One scenario, one status, WM only = one test case, so exactly ONE id was
    # burned rather than one per scenario in the file.
    $watermark = [int]((Get-Content (Join-Path $state14 'next_id.txt') -Raw).Trim())
    $cfg14 = Import-HarnessConfig -Path $TestConfig
    Assert-Equal ([int]$cfg14.idAllocation.start + 1) $watermark 'one id burned, not one per scenario in the file'
}

It '-Statuses narrows the matrix, and the full run covers every settable status' {
    # The matrix is the point: every scenario x its applicable statuses, narrowed on demand.
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-two-statuses' -Only @('S01_NON_ALC') -Statuses @('PLANNED', 'TENDERED') 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-two-statuses'))
    $sts = @($m | ForEach-Object { Get-RowValue $_ 'Status' } | Sort-Object -Unique)
    Assert-Equal 'PLANNED,TENDERED' ($sts -join ',') 'exactly the two asked for'
    $adds = @($m | Where-Object { $_.MsgType -eq 'ADD' })
    Assert-Equal 2 $adds.Count 'one test case per status'
}

It '-Queue overrides every row''s queue column, so the window''s LA / WM choice is a headless capability too' {
    # The registry says WM everywhere; the operator can still point a run at
    # LA (owner, 2026-09-07). A label, a full name and BOTH all resolve
    # through the same rule as the CSV column; a typo fails before any id.
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-queue-la' -Only @('S01_NON_ALC') -Statuses TENDERED -Queue LA 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-queue-la'))
    Assert-Equal 'PCS.LA.I2.PAYLOAD' (@($m | ForEach-Object { $_.Queue } | Sort-Object -Unique) -join ',') 'LA label puts every message on the LA queue'
    Assert-Equal 'LA' (@($m | ForEach-Object { $_.QueueLabel } | Sort-Object -Unique) -join ',')

    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-queue-wm' -Only @('S01_NON_ALC') -Statuses TENDERED -Queue PCS.WM.I2.PAYLOAD 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-queue-wm'))
    Assert-Equal 'PCS.WM.I2.PAYLOAD' (@($m | ForEach-Object { $_.Queue } | Sort-Object -Unique) -join ',') 'a full queue name works too'

    # The third side (2026-09-13): the ASB label is a config line in
    # routing.queueLabels, and resolves like the other two.
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-queue-asb' -Only @('S01_NON_ALC') -Statuses TENDERED -Queue ASB 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-queue-asb'))
    Assert-Equal 'PCS.WM.I2.PAYLOAD_ASB' (@($m | ForEach-Object { $_.Queue } | Sort-Object -Unique) -join ',') 'ASB label puts every message on the ASB queue'
    Assert-Equal 'ASB' (@($m | ForEach-Object { $_.QueueLabel } | Sort-Object -Unique) -join ',')

    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-queue-both' -Only @('S01_NON_ALC') -Statuses TENDERED -Queue BOTH 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-queue-both'))
    Assert-Equal 2 @($m | Where-Object { $_.MsgType -eq 'ADD' }).Count 'BOTH gives one case per side'
    Assert-Equal 'PCS.LA.I2.PAYLOAD,PCS.WM.I2.PAYLOAD' (@($m | ForEach-Object { $_.Queue } | Sort-Object -Unique) -join ',') 'BOTH is still the LA + WM pair - ASB is not in it'

    $before = (Get-Content (Join-Path $state14 'next_id.txt') -Raw).Trim()
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-queue-bad' -Only @('S01_NON_ALC') -Statuses TENDERED -Queue XX 6>$null
    } 'Unknown queue'
    Assert-Equal $before ((Get-Content (Join-Path $state14 'next_id.txt') -Raw).Trim()) 'a bad -Queue burns no ids'
}

It '-Only naming a scenario that is not in the file fails rather than running an empty set' {
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-only-bad' -Only @('NOPE') 6>$null
    } 'not in'
}

It 'a single-status run is how single-test mode pins one scenario at one status' {
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-override' -Only @('S01_NON_ALC') -Statuses 'tender_accepted' 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-override'))
    foreach ($row in $m) {
        Assert-Equal 'TENDER_ACCEPTED' (Get-RowValue $row 'Status') 'reached the manifest, upper-cased'
        Assert-Equal 'S01_NON_ALC@TENDER_ACCEPTED' (Get-RowValue $row 'TestCaseId')
    }
}

It '-Statuses rejects a status that is not settable' {
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-override-bad' -Only @('S01_NON_ALC') -Statuses 'SHIPPED' 6>$null
    } 'Statuses must name settable statuses'
    # A decode-only status is not settable either, even though it is a real
    # value the harness understands.
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-override-bad2' -Only @('S01_NON_ALC') -Statuses 'IN_TRANSIT' 6>$null
    } 'Statuses must name settable statuses'
}

# ---- sender: -MsgTypes and -CancelFlag -------------------------------------
# -DryRun walks the manifest without connecting to anything (guardrail 8), so
# these run everywhere - no MQ, no stub shell scripts.
$script:Run14 = Join-Path $outRoot14 'run-send'
It '-MsgTypes ADD sends the ADDs and leaves the MODIFYs for the gate' {
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 -RunId 'run-send' 6>$null
    $all = @(Get-RunManifest $script:Run14)
    $adds = @($all | Where-Object { $_.MsgType -eq 'ADD' })
    Assert-True ($adds.Count -gt 0 -and $adds.Count -lt $all.Count) 'the fixture has both ADDs and MODIFYs'
    # Since 2026-09-24 (owner) the DD rows' second stop is a SETUP message:
    # it rides the ADD phase (ADDs, settle, setups, settle, push) and never
    # the MODIFY phase; every other MODIFY kind waits for the gate.
    $setups = @($all | Where-Object { (Get-RowValue $_ 'Phase') -eq 'SETUP' })
    Assert-True ($setups.Count -gt 0) 'the shipped registry has setup messages (the DD rows)'

    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes @('ADD') -DryRun 6>&1) -join "`n"
    Assert-Match $out ('types : ADD - {0} message' -f ($adds.Count + $setups.Count))
    Assert-Match $out ("Done: {0} sent" -f ($adds.Count + $setups.Count))
    Assert-Match $out ('then {0} setup message\(s\) after the settle wait' -f $setups.Count) 'the setups are announced as their own round'

    $mods = @($all | Where-Object { $_.MsgType -ne 'ADD' -and (Get-RowValue $_ 'Phase') -ne 'SETUP' })
    # Every MODIFY kind the core knows (MODIFY .. MODIFY5), exactly as the UI passes them.
    $out2 = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes @(Get-HarnessModifyMsgTypes) -DryRun 6>&1) -join "`n"
    Assert-Match $out2 ("Done: {0} sent" -f $mods.Count) 'the second phase covers exactly the rest'
    Assert-Equal $all.Count ($adds.Count + $setups.Count + $mods.Count) 'the two phases partition the manifest (setups in the first)'
}

It 'the MODIFY phase goes out in rounds: every MODIFY, then every MODIFY2, then every MODIFY3 (owner, 2026-09-15)' {
    # TMS can take up to ten minutes over a MODIFY, so a case must never get
    # its MODIFY2 straight after its MODIFY. The shipped registry has rows
    # with MODIFY2 and MODIFY3, so the dry run of run-send proves the order.
    $all = @(Get-RunManifest $script:Run14)
    $kinds = @(Get-HarnessModifyMsgTypes)
    Assert-True (@($all | Where-Object { $_.MsgType -eq 'MODIFY3' }).Count -gt 0) 'the registry has three-MODIFY rows'
    $lines = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes $kinds -DryRun 6>&1 | ForEach-Object { [string]$_ })
    $out = $lines -join "`n"
    Assert-Match $out 'MODIFY phase: \d+ message\(s\) in \d+ round\(s\)' 'the phase announces its rounds'
    Assert-Match $out '--- round: MODIFY - ' 'round 1'
    Assert-Match $out '--- round: MODIFY2 - ' 'round 2'
    Assert-Match $out '--- round: MODIFY3 - ' 'round 3'
    # Every sent line, in output order: the kind index never goes down.
    $seen = @(); $r1 = @()
    foreach ($ln in $lines) {
        if ($ln -match '^\[\s*(\d+)\] (MODIFY\d?)\s') {
            $seen += $Matches[2]
            if ($Matches[2] -eq 'MODIFY') { $r1 += [int]$Matches[1] }
        }
    }
    Assert-Equal @($all | Where-Object { $_.MsgType -ne 'ADD' -and (Get-RowValue $_ 'Phase') -ne 'SETUP' }).Count $seen.Count 'every MODIFY kind message walked (setup messages belong to the ADD phase)'
    $last = -1
    foreach ($k in $seen) {
        $idx = [Array]::IndexOf($kinds, $k)
        Assert-True ($idx -ge $last) "a $k came after a $($kinds[$last]) - rounds are not in order"
        $last = $idx
    }
    $highest = @($kinds | Where-Object { $k = $_; @($all | Where-Object { $_.MsgType -eq $k }).Count -gt 0 })[-1]
    Assert-True ($seen[0] -eq 'MODIFY' -and $seen[-1] -eq $highest) "first message is a MODIFY, last a $highest"
    # Inside a round the manifest order holds.
    $sorted = @($r1 | Sort-Object)
    Assert-Equal ($sorted -join ',') ($r1 -join ',') 'round 1 in manifest Seq order'
    # The gap is config.timing.modifyRoundGapSeconds; zero in the test config so
    # the dry run does not sleep, and the sender must read it from there.
    $t = [System.IO.File]::ReadAllText($send)
    Assert-Match $t 'modifyRoundGapSeconds' 'the round gap comes from config.timing'
    Assert-Match $out '0s between rounds' 'the test config zeroes it'
}

It 'a SETUP message (setup_actions) rides with the ADDs and never with the gate phase - fixture' {
    # The 2026-09-14 mechanism, kept and switched on per registry row. It
    # completes the shipment before the status push, so the ADD phase is
    # ADD + SETUP and the gate phase is the rest. Off in the shipped
    # registry since 2026-09-15 (a second ADD dropped the load to OPEN).
    & $gen -ConfigPath $TestConfig -ScenarioCsv (Join-Path $RepoRoot 'tests/fixtures/scenarios-setup.csv') `
        -OutRoot $outRoot14 -StateDir (Join-Path $TestTmp 'state-14-setup') -RunId 'run-send-setup' 6>$null
    $all = @(Get-RunManifest (Join-Path $outRoot14 'run-send-setup'))
    $adds = @($all | Where-Object { $_.MsgType -eq 'ADD' })
    $setups = @($all | Where-Object { (Get-RowValue $_ 'Phase') -eq 'SETUP' })
    Assert-True ($setups.Count -gt 0) 'the fixture has setup messages'
    Assert-Equal 0 @($setups | Where-Object { $_.MsgType -eq 'ADD' }).Count 'a setup message is a MODIFY kind'

    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send-setup' -MsgTypes @('ADD') -DryRun 6>&1) -join "`n"
    Assert-Match $out ('types : ADD - {0} message' -f ($adds.Count + $setups.Count))
    Assert-Match $out ("Done: {0} sent" -f ($adds.Count + $setups.Count))
    Assert-Match $out ('{0} ADD\(s\), sent back to back, then {1} setup message\(s\) after the settle wait' -f $adds.Count, $setups.Count) 'the phase says what it carries'
    # The setup messages are a ROUND OF THEIR OWN after the ADD settle wait
    # (2026-09-22), never interleaved with the ADDs: back to back with its
    # ADD a second-stop message dropped the load to OPEN (2026-09-15); sent
    # to a load that had settled at PLANNED it attached (run-20260922-130256).
    $iSetup = $out.IndexOf('--- setup phase:')
    Assert-True ($iSetup -gt 0) 'the setup round is announced'
    Assert-Match $out.Substring(0, $iSetup) ('Done|\] ADD ') 'ADDs go out first'
    Assert-True ($out.Substring(0, $iSetup) -notmatch '\] MODIFY') 'no setup message before the setup round'
    Assert-True ($out.Substring($iSetup) -notmatch '\] ADD ') 'no ADD inside or after the setup round'
    Assert-Equal $setups.Count ([regex]::Matches($out.Substring($iSetup), '\] MODIFY\S*')).Count 'every setup message is in that round'
    # Setups go out in ROUNDS BY KIND (2026-09-24, the load-sequence rows:
    # ADD, stop 2, gap, stop 3, push): every setup MODIFY, then every setup
    # MODIFY2, never a case's MODIFY2 straight after its MODIFY.
    Assert-Match $out '--- setup round: MODIFY - ' 'setup round 1'
    Assert-Match $out '--- setup round: MODIFY2 - ' 'setup round 2 (X_SETUP_ALL)'
    $iR1 = $out.IndexOf('--- setup round: MODIFY - '); $iR2 = $out.IndexOf('--- setup round: MODIFY2 - ')
    Assert-True ($iR2 -gt $iR1) 'MODIFY round before MODIFY2 round'
    Assert-True ($out.Substring($iR1, $iR2 - $iR1) -notmatch '\] MODIFY2 ') 'no MODIFY2 inside the MODIFY round'
    Assert-Match $out.Substring($iR2) '\] MODIFY2 ' 'the MODIFY2 setups are in round 2'

    $mods = @($all | Where-Object { $_.MsgType -ne 'ADD' -and (Get-RowValue $_ 'Phase') -ne 'SETUP' })
    $out2 = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send-setup' -MsgTypes @(Get-HarnessModifyMsgTypes) -DryRun 6>&1) -join "`n"
    Assert-Match $out2 ("Done: {0} sent" -f $mods.Count) 'the second phase covers exactly the rest - never a setup message again'
    Assert-Equal $all.Count ($adds.Count + $setups.Count + $mods.Count) 'the two phases partition the manifest'
}

It '-MsgTypes rejects a type that is not a real message type' {
    Assert-Throws {
        & $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes @('DELETE') -DryRun 6>$null
    } 'MsgTypes must name'
}

It 'a cancel flag stops the run at a message boundary, and reports stopped not failed' {
    # Pre-set the flag: the runner checks it BEFORE each message, so nothing
    # is sent at all and the exit is clean rather than an error.
    $flag = @{ Cancelled = $true }
    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -DryRun -CancelFlag $flag 6>&1) -join "`n"
    Assert-Match $out 'Cancelled'
    Assert-Match $out 'Run CANCELLED after 0 message'
    Assert-True ($out -notmatch 'message\(s\) failed') 'a cancelled run is not reported as a failed one'
}

It 'no cancel flag means no behaviour change at all' {
    $all = @(Get-RunManifest $script:Run14)
    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -DryRun 6>&1) -join "`n"
    Assert-Match $out ("Done: {0} sent" -f $all.Count)
}

# ---------------------------------------------------------------- the manual-step notice at the gate (owner, 2026-09-30)
It 'the UI shows the manual step when the gate opens: banner in the log, red notice above the gate, red gate checkbox; cleared by the next run' {
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u '\$lblManual = New-Object System\.Windows\.Forms\.Label' 'a notice label'
    Assert-Match $u '\$lblManual\.BackColor = \[System\.Drawing\.Color\]::Firebrick' 'in red'
    Assert-Match $u '\$lblManual\.Visible = \$false' 'hidden by default'
    Assert-Match $u 'function Show-ManualSteps' 'the helper'
    Assert-Match $u 'Get-ManualSteps -Config \$cfg -Cases \$cases' 'reads the same config rule as Send-Payloads'
    Assert-Match $u 'Format-ManualStepBanner -Steps \$steps\)\) \{ Write-UiLog \$line \}' 'the same banner in the log pane'
    Assert-Match $u 'if \(\$sync\[''AddDone''\] -and -not \$sync\[''Cancelled''\]\) \{\s+\$chkVerified\.Enabled = \$true\s+Show-ManualSteps -RunId' 'shown exactly when the gate opens'
    Assert-Match $u '\$chkVerified\.ForeColor = \[System\.Drawing\.Color\]::Firebrick' 'the gate checkbox turns red'
    Assert-Match $u 'I have done the MANUAL STEP above' 'and says what ticking it means'
    Assert-Match $u 'function Hide-ManualSteps' 'and a reset'
    Assert-Match $u '\$sync\[''AddDone''\] = \$false\s+\$sync\[''PushPending''\] = \$false\s+Hide-ManualSteps\s+\$txtLog\.Clear\(\)' 'a new run clears it (and both gates) before the log'
    Assert-Match $u '\} catch \{\s+Write-UiLog "\(manual-step check skipped' 'a read failure never keeps the gate shut'
}

# ---------------------------------------------------------------- the log pane gets the room (owner, 2026-09-30)
It 'the UI grows the window for the log pane after the controls are in, and the manual-step notice takes 30 px off the log''s current height, once, and gives it back' {
    # Owner, 2026-09-30: "there is too much gap between the open area which
    # shows the updates ... and the tick option ... i cant see whats
    # happening in the update box, the note to change the carrier and
    # service id is making it even more smaller". Two causes: a 150 px log
    # in a 524 px window, and Show-ManualSteps resetting the log to the
    # DESIGN height minus 30 (120 px) - on a maximised window that threw
    # away hundreds of pixels and left the gap.
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u '\$txtLog\.Anchor = ''Top, Bottom, Left, Right''' 'the log is the one control anchored top and bottom'
    Assert-Match $u '\$form\.Controls\.Add\(\$statusBar\)[\s\S]{0,900}\$wantH = \[Math\]::Min\(780, \$screenH - 80\)\s+if \(\$wantH -gt \$form\.ClientSize\.Height\) \{ \$form\.ClientSize = New-Object System\.Drawing\.Size\(\$form\.ClientSize\.Width, \$wantH\) \}' 'the client area grows after the last control is added, to the screen''s room, 780 at most - never shrinks'
    Assert-True ($u.IndexOf('$form.Controls.Add($statusBar)') -lt $u.IndexOf('$wantH = [Math]::Min(780')) 'after every control is in, so the anchors hand the height to the log'
    Assert-True ($u -notmatch 'LogHeightNormal') 'no reset to a design height any more'
    Assert-Match $u 'if \(-not \$script:ManualShown\) \{ \$txtLog\.Height = \[Math\]::Max\(60, \$txtLog\.Height - 30\); \$script:ManualShown = \$true \}' 'the notice takes 30 px off the CURRENT log height, once'
    Assert-Match $u 'if \(\$script:ManualShown\) \{ \$txtLog\.Height = \$txtLog\.Height \+ 30; \$script:ManualShown = \$false \}' 'and Hide-ManualSteps gives them back'
}

# ---------------------------------------------------------------- the first gate: the stop before the status push (owner, 2026-10-30)
It 'the UI has a FIRST gate: when the ADD phase stops before the push it shows the check list, reads Push Status, runs the push stage (-MsgTypes ADD -Resume), and only then opens Send MODIFY' {
    # Owner, 2026-10-30: "in regression testing for modify after sending
    # setup messages stop the process and ask me to check then we can go
    # ahead and change operational status and then send modify". The
    # sender stops and leaves check-before-push.csv; the window turns that
    # into a gate with the same box and button, and the push stage is the
    # same script a headless operator runs. No business logic here: the
    # decision to stop, the list and the re-plan are all the sender's.
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u '\$sync\[''PushPending''\] = \$false' 'the gate state, off by default'
    # The ADD path: the check list's presence after Send-Payloads -MsgTypes ADD means the push is owed.
    Assert-Match $u '\} elseif \(Test-Path \$Opts\.PrePushCheckPath\) \{[\s\S]{0,700}\$Sync\[''PushPending''\] = \$true\s+\$Sync\[''AddDone''\] = \$false' 'stopped before the push: first gate, not the MODIFY gate'
    Assert-Match $u 'PrePushCheckPath = \(Get-PrePushCheckPath -RunDir \(Join-Path \(Join-Path \$RepoRoot ''out''\) \$RunId\)\)' 'the path is resolved where the libraries are loaded - the runspace only runs scripts'
    Assert-True ($u.IndexOf('Get-PrePushCheckPath -RunDir (Join-Path $Opts.OutRoot') -lt 0) 'the runspace never calls a lib function'
    # The push stage: the same sender, -MsgTypes ADD -Resume, nothing re-sent; still-there = cancelled, the gate stays.
    Assert-Match $u 'elseif \(\$Opts\.Phase -eq ''PUSH''\) \{[\s\S]{0,1200}Send-Payloads\.ps1''\) -ConfigPath \$Opts\.ConfigPath `\s+-OutRoot \$Opts\.OutRoot -RunId \$Opts\.RunId -MsgTypes @\(''ADD''\) `\s+-Resume -CancelFlag \$Sync' 'the push stage is the ADD phase resumed - the headless command'
    Assert-Match $u '\$Sync\[''PushPending''\] = \[bool\]\(Test-Path \$Opts\.PrePushCheckPath\)\s+\$Sync\[''AddDone''\] = -not \$Sync\[''PushPending''\]' 'the MODIFY gate opens only once the list is gone (the pushes began)'
    Assert-Match $u 'if \(\$Sync\[''PushPending''\]\) \{ return \}\s+\$Sync\[''Phase''\] = ''Writing report''' 'no interim report at the first gate - the check list is what to read'
    # The window: the list in the log, the manual step at its stage, the box and button relabelled.
    Assert-Match $u 'function Show-PrePushCheck[\s\S]{0,1500}Format-PrePushCheckLines -Rows @\(Import-Csv -Path \$path\)' 'the list is formatted by the same lib function the console uses'
    Assert-Match $u 'if \(\$sync\[''PushPending''\] -and -not \$sync\[''Cancelled''\]\) \{\s+Show-PrePushCheck -RunId \(\[string\]\$sync\[''RunId''\]\)\s+Show-ManualSteps -RunId \(\[string\]\$sync\[''RunId''\]\) -Stage ''beforeStatusPush''\s+\$chkVerified\.Enabled = \$true' 'first gate: the list, the PDRY step (loads PLANNED), the box'
    Assert-Match $u 'Show-ManualSteps -RunId \(\[string\]\$sync\[''RunId''\]\) -Stage ''afterStatusPush''' 'second gate: the after-push steps only'
    Assert-Match $u 'if \(\$sync\[''PushPending''\]\) \{ \$btnModify\.Text = ''Push Status'' \} else \{ \$btnModify\.Text = ''Send MODIFY'' \}' 'the button says which gate it is'
    Assert-Match $u '\$btnModify\.Enabled = \(\(\$sync\[''AddDone''\] -or \$sync\[''PushPending''\]\) -and \$chkVerified\.Checked -and -not \$running\)' 'either gate needs the box ticked and nothing running'
    Assert-Match $u '\$btnModify\.Add_Click\(\{[\s\S]{0,300}if \(\$sync\[''PushPending''\]\) \{[\s\S]{0,1200}Start-Work -Phase ''PUSH'' -RunId \$runId[\s\S]{0,100}return\s+\}' 'Push Status starts the push stage and nothing else'
    Assert-Match $u '\$cboQueue\.Enabled = \(\$script:ConfigOk -and -not \$sync\[''AddDone''\] -and -not \$sync\[''PushPending''\]\)' 'the queue stays frozen while either gate is open'
    # And the dry-run sender never stops: no status push, nothing to check (the stop needs a status API).
    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send-setup' -MsgTypes @('ADD') -DryRun 6>&1) -join "`n"
    Assert-True ($out -notmatch 'STOPPED BEFORE THE STATUS PUSH') 'a dry run pushes nothing, so it stops for nothing'
    Assert-True (-not (Test-Path (Get-PrePushCheckPath -RunDir (Join-Path $outRoot14 'run-send-setup')))) 'and writes no check list'
}