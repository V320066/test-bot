# PERFORMANCE RUNS (owner, 2026-10-14: "create in UI for addssm, addnonssm,
# modifyssm and modifynonssm, where i can choose any one of these and it
# will ask for number of shipments and then send that many payloads for
# that in the queue i selected for performance testing following the rules
# i gave like it should exist in db and select any add or modify i have in
# our harness which only need one modify or add and the create report to
# check before the modify the fields we usually check and after modify what
# happened - after add and modify are sent wait for 120 secs").
#
# A performance run is N cases of ONE kind cut from a registry the harness
# already has. These tests pin the kinds, the eligibility rules against the
# SHAPE of the shipped registries (never their values), the cut registry,
# the generator's RunKind column, the sender's one wait, the headless tool
# and the UI wiring. Nothing here talks to MQ or a database.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

$gen19  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$tool19 = Join-Path $RepoRoot 'tools/New-PerformanceRegistry.ps1'
$dir19  = Join-Path $TestTmp 'perf-19'
$null = New-Item -ItemType Directory -Force -Path $dir19

$cfg19 = Import-HarnessConfig -Path $TestConfig
$fm19  = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$maps19 = @{ 'SSM' = $fm19 }
foreach ($fn in @(Get-HarnessFamilyNames -Config $cfg19 | Where-Object { $_ -ne 'SSM' })) {
    $fp = (Get-HarnessFamily -Config $cfg19 -Name $fn -HarnessRoot $RepoRoot).FieldMapPath
    if ($fp -and (Test-Path $fp)) { $maps19[$fn] = Import-HarnessFieldMap -Path $fp }
}
$ssmCsv19 = Join-Path $RepoRoot 'scenarios.csv'
$nonCsv19 = Join-Path $RepoRoot 'scenarios-nonssm.csv'
$ssm19 = @(Import-HarnessScenarios -Path $ssmCsv19 -FieldMap $fm19 -Config $cfg19)
$non19 = @()
if (Test-Path $nonCsv19) { $non19 = @(Import-HarnessScenarios -Path $nonCsv19 -FieldMap $fm19 -FieldMaps $maps19 -Config $cfg19) }

It 'the four kinds: two ADD, two MODIFY, each naming its registry; a kind resolves by any spelling and a bad name is refused with the list' {
    $kinds = @(Get-PerformanceKinds)
    Assert-Equal 'ADD_SSM;ADD_NONSSM;MODIFY_SSM;MODIFY_NONSSM' (@($kinds | ForEach-Object { $_.Kind }) -join ';')
    Assert-Equal 'ADD;ADD;MODIFY;MODIFY' (@($kinds | ForEach-Object { $_.MsgType }) -join ';')
    Assert-Equal 'regression;modifyNonSsm;regression;modifyNonSsm' (@($kinds | ForEach-Object { $_.RegistryKey }) -join ';')
    Assert-Equal 'MODIFY_NONSSM' (Get-PerformanceKind -Kind 'modify non-SSM').Kind 'the UI label resolves'
    Assert-Equal 'ADD_SSM' (Get-PerformanceKind -Kind 'add ssm').Kind
    Assert-Throws { Get-PerformanceKind -Kind 'DELETE_SSM' } 'unknown performance kind .* ADD_SSM, ADD_NONSSM, MODIFY_SSM, MODIFY_NONSSM'
    Assert-Equal (Join-Path $RepoRoot 'scenarios.csv') (Get-PerformanceRegistryPath -Config $cfg19 -Kind MODIFY_SSM -HarnessRoot $RepoRoot) 'config.registries.regression'
    Assert-Equal (Join-Path $RepoRoot 'scenarios-nonssm.csv') (Get-PerformanceRegistryPath -Config $cfg19 -Kind ADD_NONSSM -HarnessRoot $RepoRoot) 'config.registries.modifyNonSsm'
    Assert-Equal '' (@(Get-HarnessRunKinds)[0]) 'an ordinary run has a blank kind'
    Assert-Equal 'PERFORMANCE' (Get-HarnessRunKindPerformance)
}

It 'eligibility on the shipped SSM registry: an ADD kind takes rows that start with an ADD and send no setup message; a MODIFY kind exactly ADD then one MODIFY; every row left out says why' {
    $add = @(Get-PerformanceEligibleScenarios -Scenarios $ssm19 -Kind ADD_SSM -Config $cfg19 -HarnessRoot $RepoRoot)
    $mod = @(Get-PerformanceEligibleScenarios -Scenarios $ssm19 -Kind MODIFY_SSM -Config $cfg19 -HarnessRoot $RepoRoot)
    Assert-Equal $ssm19.Count $add.Count 'every row gets a verdict'
    Assert-Equal $ssm19.Count $mod.Count
    $addIn = @($add | Where-Object { $_.Eligible }); $modIn = @($mod | Where-Object { $_.Eligible })
    Assert-True ($modIn.Count -gt 0) 'the shipped registry has MODIFY performance rows'
    Assert-True ($addIn.Count -ge $modIn.Count) 'every MODIFY row is an ADD row too'
    foreach ($v in $add) {
        $s = $v.Scenario
        $startsWithAdd = (@($s.ActionSequence).Count -gt 0 -and $s.ActionSequence[0] -eq 'ADD')
        $noSetup = (@($s.SetupActions).Count -eq 0)
        $atLanding = (@($s.ApplicableStatuses) -contains 'PLANNED')
        $manual = (@(Get-ManualSteps -Config $cfg19 -Cases @([pscustomobject]@{ ScenarioId = $s.ScenarioId; Name = $s.Name })).Count -gt 0)
        $expected = ($startsWithAdd -and $noSetup -and $atLanding -and -not $manual -and "$($s.ModifyShipId)" -eq '')
        Assert-Equal $expected $v.Eligible "ADD_SSM verdict for $($s.ScenarioId) (reason: $($v.Reason))"
        if (-not $v.Eligible) { Assert-True ($v.Reason -ne '') "$($s.ScenarioId) is left out with a reason" } else { Assert-Equal '' $v.Reason }
        Assert-Equal 'PLANNED' $v.LandsAt "an SSM row lands at PLANNED ($($s.ScenarioId))"
    }
    foreach ($v in $mod) {
        $s = $v.Scenario
        if ($v.Eligible) {
            Assert-Equal 'ADD;MODIFY' (@($s.ActionSequence) -join ';') "$($s.ScenarioId): exactly one ADD and one MODIFY"
            Assert-Equal 0 @($s.SetupActions).Count "$($s.ScenarioId): no setup message"
            Assert-True (@($s.ApplicableStatuses) -contains 'PLANNED') "$($s.ScenarioId) runs at PLANNED"
            Assert-True ($s.ScenarioId -notlike '*PDRY*') "$($s.ScenarioId): a manual-step row never qualifies"
        } elseif ((@($s.ActionSequence) -join ';') -eq 'ADD;MODIFY' -and @($s.SetupActions).Count -eq 0 -and (@($s.ApplicableStatuses) -contains 'PLANNED')) {
            Assert-Match $v.Reason 'manual step|modify_ship_id|ABSENT' "$($s.ScenarioId) has the shape but is out for another rule"
        }
    }
    # The two-stop rows send a setup message, so none of them qualifies for either kind.
    foreach ($v in @($add + $mod | Where-Object { @($_.Scenario.SetupActions).Count -gt 0 })) {
        Assert-True (-not $v.Eligible) "$($v.ScenarioId) sends a setup message and is out"
        Assert-Match $v.Reason 'setup message'
    }
    # A MODIFY-only row (no ADD) is out of both.
    foreach ($v in @($add + $mod | Where-Object { $_.Scenario.ActionSequence[0] -ne 'ADD' })) {
        Assert-True (-not $v.Eligible); Assert-Match $v.Reason 'does not start with an ADD'
    }
    # A row with MODIFY2 is an ADD row but not a MODIFY row.
    foreach ($v in @($mod | Where-Object { @($_.Scenario.ActionSequence).Count -gt 2 -and $_.Scenario.ActionSequence[0] -eq 'ADD' -and @($_.Scenario.SetupActions).Count -eq 0 })) {
        Assert-True (-not $v.Eligible) "$($v.ScenarioId): more than one MODIFY"
        Assert-Match $v.Reason 'not exactly ADD then one MODIFY'
    }
    # An empty list is fine (the UI asks before a registry may be loaded).
    Assert-Equal 0 @(Get-PerformanceEligibleScenarios -Scenarios @() -Kind ADD_SSM -Config $cfg19).Count
}

It 'the non-SSM registry: a row lands where its family says (WRS / WMS: OPEN), and the non-SSM kinds run it there' {
    if ($non19.Count -eq 0) { return }   # registry not on this machine - nothing to pin
    foreach ($k in 'ADD_NONSSM', 'MODIFY_NONSSM') {
        foreach ($v in @(Get-PerformanceEligibleScenarios -Scenarios $non19 -Kind $k -Config $cfg19 -HarnessRoot $RepoRoot)) {
            $fam = Get-HarnessFamily -Config $cfg19 -Name $v.Scenario.Family -HarnessRoot $RepoRoot
            Assert-Equal ([string]$fam.AddLandsAt) $v.LandsAt "$($v.ScenarioId) lands where family $($fam.Name) says"
            if ((@($v.Scenario.ActionSequence) -join ';') -eq 'ADD;MODIFY' -and (@($v.Scenario.ApplicableStatuses) -contains $v.LandsAt)) {
                Assert-True $v.Eligible "$($v.ScenarioId) qualifies for $k ($($v.Reason))"
            }
        }
    }
}

It 'New-PerformanceRegistry cuts N rows cycling the eligible ones, renamed _P001.., pinned to the landing status, one message per phase; CRLF, no BOM; loads back clean' {
    $out = Join-Path $dir19 'perf-modify-ssm.csv'
    $res = New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind MODIFY_SSM -Count 7 -OutPath $out -Config $cfg19 -FieldMap $fm19 -FieldMaps $maps19 -HarnessRoot $RepoRoot
    Assert-Equal 7 $res.Count; Assert-Equal $out $res.Path; Assert-Equal 'PLANNED' ($res.Statuses -join ';')
    Assert-True ($res.Eligible.Count -gt 0); Assert-True ($res.Excluded.Count -gt 0) 'the excluded rows travel with their reasons'
    $rows = @(Import-HarnessScenarios -Path $out -FieldMap $fm19 -FieldMaps $maps19 -Config $cfg19)
    Assert-Equal 7 $rows.Count
    for ($i = 0; $i -lt 7; $i++) {
        $exp = $res.Eligible[$i % $res.Eligible.Count]
        Assert-Equal ('{0}_P{1:000}' -f $exp, ($i + 1)) $rows[$i].ScenarioId "row $i cycles the eligible rows in registry order"
        Assert-Equal $exp $res.Rows[$i].Source
        Assert-Equal 'ADD;MODIFY' ($rows[$i].ActionSequence -join ';')
        Assert-Equal 'PLANNED' ($rows[$i].ApplicableStatuses -join ';') 'pinned to the landing status - the ADD phase verifies, never pushes'
        Assert-Equal 0 @($rows[$i].SetupActions).Count
        Assert-Equal '' (Get-RowValue $rows[$i].Row0 'modify2_fields') 'only the first MODIFY travels'
        Assert-True ((Get-RowValue $rows[$i].Row0 'modify_fields') -ne '') 'the MODIFY itself does'
        Assert-Equal '' (Get-RowValue $rows[$i].Row0 'modify_ship_id')
    }
    # The ADD kind: the ADD alone, every MODIFY column dropped.
    $outAdd = Join-Path $dir19 'perf-add-ssm.csv'
    $resA = New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind ADD_SSM -Count 3 -OutPath $outAdd -Config $cfg19 -FieldMap $fm19 -FieldMaps $maps19 -HarnessRoot $RepoRoot
    $rowsA = @(Import-HarnessScenarios -Path $outAdd -FieldMap $fm19 -FieldMaps $maps19 -Config $cfg19)
    Assert-Equal 3 $rowsA.Count
    foreach ($r in $rowsA) {
        Assert-Equal 'ADD' ($r.ActionSequence -join ';') "$($r.ScenarioId): the ADD alone"
        foreach ($mt in (Get-HarnessModifyMsgTypes)) { Assert-Equal '' (Get-RowValue $r.Row0 (Get-HarnessModifyFieldColumn $mt)) "$($r.ScenarioId): no $mt column" }
    }
    Assert-True ($resA.Eligible.Count -ge $res.Eligible.Count) 'more rows qualify for an ADD feed than for a MODIFY feed'
    # Bytes: CRLF rows, no BOM, the source's header.
    $bytes = [System.IO.File]::ReadAllBytes($out)
    Assert-True (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) 'no BOM'
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    Assert-True ($text.IndexOf("`r`n") -ge 0 -and $text -notmatch "[^`r]`n") 'CRLF line endings'
    Assert-Equal (Get-Content $ssmCsv19 -TotalCount 1) ($text -split "`r`n")[0] 'the source registry''s header'
    # Guards.
    Assert-Throws { New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind MODIFY_SSM -Count 0 -OutPath (Join-Path $dir19 'x.csv') -Config $cfg19 -FieldMap $fm19 } 'at least one shipment'
    Assert-Throws { New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind MODIFY_SSM -Count 2 -OutPath $out -Config $cfg19 -FieldMap $fm19 } 'exists - pass -Force'
    $res2 = New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind MODIFY_SSM -Count 2 -OutPath $out -Config $cfg19 -FieldMap $fm19 -FieldMaps $maps19 -HarnessRoot $RepoRoot -Force
    Assert-Equal 2 $res2.Count
}

It 'Generate-Payloads -RunKind PERFORMANCE stamps every manifest row; a performance registry of N rows is N cases, one per row, at its landing status; any other kind is refused' {
    $csv = Join-Path $dir19 'perf-gen.csv'
    $null = New-PerformanceRegistry -SourcePath $ssmCsv19 -Kind MODIFY_SSM -Count 4 -OutPath $csv -Config $cfg19 -FieldMap $fm19 -FieldMaps $maps19 -HarnessRoot $RepoRoot
    $outRoot = Join-Path $dir19 'out'; $state = Join-Path $dir19 'state'
    & $gen19 -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $outRoot -StateDir $state -RunId 'run-perf' -RunKind PERFORMANCE -Queue WM 6>$null
    $m = @(Get-RunManifest (Join-Path $outRoot 'run-perf'))
    Assert-Equal 8 $m.Count '4 ADDs + 4 MODIFYs'
    Assert-Equal 4 @($m | Where-Object { $_.MsgType -eq 'ADD' }).Count 'one case per row'
    foreach ($row in $m) {
        Assert-Equal 'PERFORMANCE' (Get-RowValue $row 'RunKind') 'every row carries the run kind'
        Assert-Equal 'PLANNED' (Get-RowValue $row 'Status') 'at the landing status'
        Assert-Match $row.ScenarioId '_P\d{3}$'
    }
    Assert-True (Test-PerformanceManifest -Manifest $m)
    Assert-Equal 40 (Get-PerformanceSettleSeconds -Config $cfg19 -Manifest $m) 'the test config has no performanceSettleSeconds: 40 by default'
    # An ordinary run: blank kind, the ordinary rules.
    & $gen19 -ConfigPath $TestConfig -OutRoot $outRoot -StateDir $state -RunId 'run-plain' -Only @('S01_NON_ALC') -Statuses PLANNED 6>$null
    $mp = @(Get-RunManifest (Join-Path $outRoot 'run-plain'))
    Assert-Equal '' (Get-RowValue $mp[0] 'RunKind')
    Assert-True (-not (Test-PerformanceManifest -Manifest $mp))
    Assert-Equal -1 (Get-PerformanceSettleSeconds -Config $cfg19 -Manifest $mp)
    Assert-Throws { & $gen19 -ConfigPath $TestConfig -OutRoot $outRoot -StateDir $state -RunId 'run-badkind' -Only @('S01_NON_ALC') -RunKind SPEED 6>$null } 'RunKind must be blank or PERFORMANCE'
    Assert-True (-not (Test-Path (Join-Path $outRoot 'run-badkind/manifest.csv'))) 'refused before anything was written'
}

It 'the performance wait: timing.performanceSettleSeconds for a performance manifest (40 absent), -1 for any other run; an older manifest with no RunKind column is an ordinary run' {
    $perfM = @([pscustomobject]@{ ScenarioId = 'X_P001'; RunKind = 'PERFORMANCE' })
    $oldM  = @([pscustomobject]@{ ScenarioId = 'X' })
    $c = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    Assert-Equal 40 ([int]$c.timing.performanceSettleSeconds) 'shipped: 40 (owner, 2026-10-28; 120 from 2026-10-14)'
    Assert-Equal 40 (Get-PerformanceSettleSeconds -Config $c -Manifest $perfM)
    Assert-Equal -1 (Get-PerformanceSettleSeconds -Config $c -Manifest $oldM)
    Assert-Equal -1 (Get-PerformanceSettleSeconds -Config $c -Manifest @())
    $c.timing.performanceSettleSeconds = 45
    Assert-Equal 45 (Get-PerformanceSettleSeconds -Config $c -Manifest $perfM) 'the key wins'
    $c.timing.PSObject.Properties.Remove('performanceSettleSeconds')
    Assert-Equal 40 (Get-PerformanceSettleSeconds -Config $c -Manifest $perfM) 'absent = 40'
}

It 'Send-Payloads applies the performance wait LAST at every stage wait - after the ADDs, between MODIFY rounds, after the last MODIFY - and says so up front' {
    $s = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $s 'Test-PerformanceManifest -Manifest \$manifestAll' 'the run kind is read from the whole manifest'
    Assert-Match $s 'kind   : PERFORMANCE run' 'announced with the waits'
    $hits = [regex]::Matches($s, 'Get-PerformanceSettleSeconds -Config \$cfg -Manifest \$manifestAll').Count
    Assert-True ($hits -ge 4) "applied at the three stage waits plus the banner (saw $hits)"
    # After the ADDs: after the per-queue floor, never after a setup round.
    Assert-Match $s '(?s)Get-AddSettleFloor -Queues.*?if \(\$settleSetups\.Count -eq 0\) \{\s*\$perf = Get-PerformanceSettleSeconds' 'after the floors, ADD settle'
    Assert-Match $s '(?s)Get-ModifySettleFloor -Queues @\(\$mods.*?\$perfGap = Get-PerformanceSettleSeconds' 'after the floors, round gap'
    Assert-Match $s '(?s)Get-ModifySettleFloor -Queues @\(\$closedNow.*?\$perfSettle = Get-PerformanceSettleSeconds' 'after the floors, after-last settle'
}

It 'the headless tool: -Report lists the eligible rows and writes nothing; -Count cuts the registry into out\<RunId>\scenarios-performance.csv and names the generator command' {
    $outRoot = Join-Path $dir19 'tool-out'
    $null = New-Item -ItemType Directory -Force -Path $outRoot
    $rep = & $tool19 -ConfigPath $TestConfig -Kind MODIFY_SSM -Report -OutRoot $outRoot 6>&1 | ForEach-Object { [string]$_ }
    Assert-Match ($rep -join "`n") 'eligible : \d+ of \d+ row'
    Assert-Match ($rep -join "`n") 'nothing written'
    Assert-Equal 0 @(Get-ChildItem -Path $outRoot -Recurse -File).Count
    $outLines = & $tool19 -ConfigPath $TestConfig -Kind 'ADD SSM' -Count 4 -RunId 'run-tool' -OutRoot $outRoot 6>&1 | ForEach-Object { [string]$_ }
    $csv = Join-Path (Join-Path $outRoot 'run-tool') 'scenarios-performance.csv'
    Assert-True (Test-Path $csv) 'written into the run folder'
    Assert-Equal 4 @(Import-Csv -Path $csv).Count
    Assert-Match ($outLines -join "`n") '-RunKind PERFORMANCE -RunId run-tool'
    Assert-Throws { & $tool19 -ConfigPath $TestConfig -Kind MODIFY_SSM -OutRoot $outRoot 6>$null } '-Count must be at least 1'
    $t = [System.IO.File]::ReadAllText($tool19)
    Assert-True ($t -notmatch '\[string\]\s*\$\w+\s*=\s*\(Join-Path \$PSScriptRoot') 'no $PSScriptRoot default in the param block'
}

It 'the UI has the Performance mode: kind and count from the core, the tool and -RunKind through the same work script, the same gate - and an ADD kind never opens it' {
    $u = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $u '\$rbPerf = New-Object System\.Windows\.Forms\.RadioButton' 'the fourth mode button'
    Assert-Match $u '\$rbPerf\.Text = ''Performance'''
    Assert-Match $u 'foreach \(\$pk in \$script:PerfKinds\) \{ \[void\]\$cboPerfKind\.Items\.Add\(\$pk\.Label\) \}' 'the kinds come from the core'
    Assert-Match $u 'Get-AllPerformanceKinds -Config \$cfg -HarnessRoot \$RepoRoot' 'all of them, the EDI flows included (2026-10-14 evening)'
    Assert-Match $u '\$nudPerfCount = New-Object System\.Windows\.Forms\.NumericUpDown' 'it asks for the number of shipments'
    Assert-Match $u 'Get-PerformanceEligibleScenarios -Scenarios \(Get-PerfSourceScenarios \$kinfo\) -Kind \$kinfo\.Kind -Config \$cfg -HarnessRoot \$RepoRoot' 'the page shows the core''s eligible rows'
    Assert-Match $u 'New-PerformanceRun\.ps1' 'the build is the core script''s, inside the work script (2026-10-14 evening: it cuts, finds existing shipments or builds EDI, and generates with -RunKind PERFORMANCE itself)'
    Assert-Match $u '-Kind \(\[string\]\$Opts\.PerfKind\) -Count \(\[int\]\$Opts\.PerfCount\) -RunId \$Opts\.RunId -Queue \(\[string\]\$Opts\.Queue\)' 'kind, count, run and queue handed over'
    Assert-Match $u '-PerfKind \$perfKind\.Kind -PerfCount \$count' 'through the same Start-Work'
    Assert-Match $u '(?s)if \(\$Opts\.PerfMsgType -eq ''ADD''\) \{.*?\$Sync\[''AddDone''\] = \$false' 'an ADD kind leaves the gate shut'
    Assert-True ($u -notmatch 'Set-RecordField|New-EnvelopeXml|Send-MqPayload|Reserve-ShipmentIds|New-PerformanceRegistry -SourcePath') 'no business logic crept in - the window never cuts the registry itself'
    Assert-True ($u.IndexOf('Send-Payloads.ps1') -ge 0 -and $u.IndexOf('Generate-Payloads.ps1') -ge 0 -and $u.IndexOf('Publish-RunReport.ps1') -ge 0) 'still the harness scripts, still the report'
}
