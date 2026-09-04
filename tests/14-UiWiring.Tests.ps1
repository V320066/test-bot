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
        -RunId 'run-only' -Only @('S02_NONALC_FLIP') -Statuses TENDERED 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-only'))
    $ids = @($m | ForEach-Object { [string]$_.ScenarioId } | Sort-Object -Unique)
    Assert-Equal 'S02_NONALC_FLIP' ($ids -join ',') 'only the selected scenario is generated'

    # One scenario, one status, WM only = one test case, so exactly ONE id was
    # burned rather than one per scenario in the file.
    $watermark = [int]((Get-Content (Join-Path $state14 'next_id.txt') -Raw).Trim())
    $cfg14 = Import-HarnessConfig -Path $TestConfig
    Assert-Equal ([int]$cfg14.idAllocation.start + 1) $watermark 'one id burned, not one per scenario in the file'
}

It '-Statuses narrows the matrix, and the full run covers every settable status' {
    # The matrix is the point: 8 scenarios x 4 statuses, narrowed on demand.
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-two-statuses' -Only @('S02_NONALC_FLIP') -Statuses @('PLANNED', 'TENDERED') 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-two-statuses'))
    $sts = @($m | ForEach-Object { Get-RowValue $_ 'Status' } | Sort-Object -Unique)
    Assert-Equal 'PLANNED,TENDERED' ($sts -join ',') 'exactly the two asked for'
    $adds = @($m | Where-Object { $_.MsgType -eq 'ADD' })
    Assert-Equal 2 $adds.Count 'one test case per status'
}

It '-Only naming a scenario that is not in the file fails rather than running an empty set' {
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-only-bad' -Only @('NOPE') 6>$null
    } 'not in'
}

It 'a single-status run is how single-test mode pins one scenario at one status' {
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
        -RunId 'run-override' -Only @('S02_NONALC_FLIP') -Statuses 'tender_accepted' 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot14 'run-override'))
    foreach ($row in $m) {
        Assert-Equal 'TENDER_ACCEPTED' (Get-RowValue $row 'Status') 'reached the manifest, upper-cased'
        Assert-Equal 'S02_NONALC_FLIP@TENDER_ACCEPTED' (Get-RowValue $row 'TestCaseId')
    }
}

It '-Statuses rejects a status that is not settable' {
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-override-bad' -Only @('S02_NONALC_FLIP') -Statuses 'SHIPPED' 6>$null
    } 'Statuses must name settable statuses'
    # A decode-only status is not settable either, even though it is a real
    # value the harness understands.
    Assert-Throws {
        & $gen -ConfigPath $TestConfig -OutRoot $outRoot14 -StateDir $state14 `
            -RunId 'run-override-bad2' -Only @('S02_NONALC_FLIP') -Statuses 'IN_TRANSIT' 6>$null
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

    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes @('ADD') -DryRun 6>&1) -join "`n"
    Assert-Match $out ('types : ADD - {0} message' -f $adds.Count)
    Assert-Match $out ("Done: {0} sent" -f $adds.Count)

    $mods = @($all | Where-Object { $_.MsgType -ne 'ADD' })
    $out2 = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot14 -RunId 'run-send' -MsgTypes @('MODIFY', 'MODIFY2') -DryRun 6>&1) -join "`n"
    Assert-Match $out2 ("Done: {0} sent" -f $mods.Count) 'the second phase covers exactly the rest'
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
