# Send-Payloads against the stub transport: gates, ordering, resume, -Only,
# the failed-ADD stop, the hash gate, dry-run, prod guard.

$gen  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$tp   = Join-Path $RepoRoot 'Test-Payload.ps1'
$send = Join-Path $RepoRoot 'Send-Payloads.ps1'
$script:OutRootA = Join-Path $TestTmp 'out'
$script:RunA = Join-Path $script:OutRootA 'run-A'
$runlogA = Join-Path $script:RunA 'runlog.csv'

It 'refuses a real send without the Test-Payload proof (guardrail 7)' {
    & $gen -ConfigPath $TestConfig -OutRoot $script:OutRootA -StateDir (Join-Path $TestTmp 'state-gen') -RunId 'run-B' 6>$null
    Assert-Throws { & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir (Join-Path $script:OutRootA 'run-B') 6>$null } 'verify-payloads'
}

It '-DryRun walks the whole manifest, connects to nothing, logs nothing (guardrail 8)' {
    & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir (Join-Path $script:OutRootA 'run-B') -DryRun 6>$null
    Assert-True (-not (Test-Path (Join-Path $script:OutRootA 'run-B/runlog.csv'))) 'no runlog from dry run'
}

It 'sends a verified run in manifest order and logs every message OK' {
    $env:MQPUT_LOG = Join-Path $TestTmp 'mqput-A.log'
    try {
        & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $script:RunA 6>$null
    } finally { Remove-Item Env:MQPUT_LOG -ErrorAction SilentlyContinue }
    $rows = @(Import-Csv -Path $runlogA)
    # The registry is the owner's sheet (27 rows, mixed statuses and MODIFY2s),
    # so the message count is the manifest's, not a multiplied-out literal.
    $expected = @(Get-RunManifest $script:RunA).Count
    Assert-Equal $expected $rows.Count 'one row per message'
    Assert-Equal 0 (@($rows | Where-Object { $_.Status -ne 'OK' })).Count 'all OK'
    Assert-Equal $expected (@(Get-Content (Join-Path $TestTmp 'mqput-A.log'))).Count "transport called $expected times"
    Assert-Equal '414d5120534341474641414b45303031' $rows[0].MqMessageId 'msgid captured from putter output'
    Assert-Match $rows[0].TimestampUtc '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$' 'UTC ISO timestamp'
    # ordering equals manifest Seq
    $m = Get-RunManifest $script:RunA | Sort-Object { [int]$_.Seq }
    for ($i = 0; $i -lt 5; $i++) {
        Assert-Equal $m[$i].LegacyShipNum $rows[$i].LegacyShipNum "order at $i"
        Assert-Equal $m[$i].MsgType $rows[$i].MsgType "type at $i"
    }
}

It '-Resume skips everything already OK (guardrail 9)' {
    $before = @(Import-Csv -Path $runlogA).Count
    & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $script:RunA -Resume 6>$null
    Assert-Equal $before (@(Import-Csv -Path $runlogA)).Count 'no new rows'
}

It '-Only re-runs just the named scenario (guardrail 10)' {
    $before = @(Import-Csv -Path $runlogA).Count
    $s01Msgs = @(Get-RunManifest $script:RunA | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' }).Count
    & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $script:RunA -Only 'S01_NON_ALC' 6>$null
    $rows = @(Import-Csv -Path $runlogA)
    Assert-Equal ($before + $s01Msgs) $rows.Count "$s01Msgs more rows (every S01_NON_ALC message, 4 statuses x 2 msgs)"
    Assert-Equal $s01Msgs (@($rows[$before..($rows.Count - 1)] | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' })).Count
}

It 'a failed ADD stops the entire run after logging it (guardrail 6)' {
    $hdr = 'scenario_id,description,queue,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates'
    $csv = Join-Path $TestTmp 'fail.csv'
    Set-Content -Path $csv -Value @($hdr,
        'F1,dies on add,FAIL.QUEUE,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,',
        'F2,never reached,LA,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,') -Encoding UTF8
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir (Join-Path $TestTmp 'state-gen') -RunId 'run-F' 6>$null
    $dirF = Join-Path $script:OutRootA 'run-F'
    & $tp -ConfigPath $TestConfig -RunDir $dirF 6>$null
    Assert-Throws { & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $dirF 6>$null } 'stopping the run'
    $rows = @(Import-Csv -Path (Join-Path $dirF 'runlog.csv'))
    Assert-Equal 1 $rows.Count 'exactly the failed ADD was logged'
    Assert-Equal 'FAIL' $rows[0].Status
    Assert-Equal 'F1' $rows[0].ScenarioId
    Assert-Match $rows[0].Error 'MQJE001'
}

It 'a payload changed after verification is caught by the hash gate and nothing is sent' {
    $hdr = 'scenario_id,description,queue,fields,add_fields,modify_fields,modify2_fields,modify_ship_id,delay_seconds,allow_invalid_dates'
    $csv = Join-Path $TestTmp 'hash.csv'
    Set-Content -Path $csv -Value @($hdr, 'H1,hash gate,LA,PICKUP_DATE_1={{TODAY+3}};DELIVERY_DATE_1={{TODAY+5}},,,,,,') -Encoding UTF8
    & $gen -ConfigPath $TestConfig -ScenarioCsv $csv -OutRoot $script:OutRootA -StateDir (Join-Path $TestTmp 'state-gen') -RunId 'run-H' 6>$null
    $dirH = Join-Path $script:OutRootA 'run-H'
    & $tp -ConfigPath $TestConfig -RunDir $dirH 6>$null
    # tamper INSIDE an intended field - Test-Payload would still pass this,
    # only the hash gate can catch it
    $m = Get-RunManifest $dirH
    $p = Join-Path $dirH $m[0].File
    $text = [System.IO.File]::ReadAllText($p)
    $text = $text.Replace((Get-Date).Date.AddDays(3).ToString('yyyyMMdd'), (Get-Date).Date.AddDays(4).ToString('yyyyMMdd'))
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $dirH 6>$null } 'CHANGED since Test-Payload'
    Assert-True (-not (Test-Path (Join-Path $dirH 'runlog.csv'))) 'nothing was sent or logged'
}

It 'refuses to run against a queue manager that looks like Production' {
    Assert-Throws { & $send -ConfigPath $TestConfigProd -RunDir $script:RunA -DryRun 6>$null } 'PRODUCTION'
}

It '-Only warns about (and rejects) a scenario id that is not in the manifest' {
    Assert-Throws { & $send -SkipIdCheck -ConfigPath $TestConfig -RunDir $script:RunA -Only 'NOT_THERE' 6>$null } 'matched nothing'
}
