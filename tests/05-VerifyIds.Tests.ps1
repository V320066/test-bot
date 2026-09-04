# Verify-Ids: PreFlight/PostRun semantics across all three Oracle paths
# (offline emit, CSV read-back, JDBC via the stub).

$vi = Join-Path $RepoRoot 'Verify-Ids.ps1'
$script:OutRootA = Join-Path $TestTmp 'out'
$script:RunA = Join-Path $script:OutRootA 'run-A'

It 'offline mode emits chunked SQL and instructions instead of failing (no driver is never fatal)' {
    & $vi -Mode PreFlight -ConfigPath $TestConfig -RunDir $script:RunA 6>$null
    $sqlPath = Join-Path $script:RunA 'verify-preflight.sql'
    Assert-True (Test-Path $sqlPath) 'sql emitted'
    $sql = [System.IO.File]::ReadAllText($sqlPath)
    # The literals are legacyIdPrefix + the 8-digit id, so match that width.
    $cfgA   = Import-HarnessConfig -Path $TestConfig
    $prefix = Get-LegacyIdPrefix -Config $cfgA
    $width  = 8 + $prefix.Length
    # Derived from the run, not hard-coded - the id count moves whenever the
    # scenario x status matrix does.
    $runIds = @(Get-RunManifest $script:RunA | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $runIds.Count ([regex]::Matches($sql, "'\d{$width}'")).Count 'every run id in the IN list'
    Assert-Match $sql ("SELECT $($cfgA.database.legacyIdColumn) FROM $($cfgA.database.shipmentTable)")
}

It 'PostRun with a read-back CSV passes when every ADDed id is present' {
    $m = Get-RunManifest $script:RunA
    $addIds = @($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    $csv = Join-Path $TestTmp 'found-all.csv'
    Set-Content -Path $csv -Value (@('MSG_ID') + $addIds) -Encoding UTF8
    & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $script:RunA -ResultsCsv $csv 6>$null
    $res = @(Import-Csv -Path (Join-Path $script:RunA 'verify-postrun-results.csv'))
    $allIds = @($m | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    Assert-Equal $allIds.Count $res.Count 'all ids evaluated'
    # A never-added scenario (modify_ship_id=NEW) contributes one modify-only
    # id per test case. None ships in the registry today (removed 2026-09-03),
    # so this is 0 = 0 - but it stays derived from the manifest, so putting one
    # back keeps the test honest.
    $s07 = @($m | Where-Object { (Get-RowValue $_ 'ActionSequence') -notmatch 'ADD' -and $_.MsgType -eq 'MODIFY' }).Count
    Assert-Equal $s07 (@($res | Where-Object { $_.Role -eq 'MODIFY_ONLY' })).Count 'never-added ids reported separately'
}

It 'PostRun fails when an ADDed id is missing from the read-back' {
    $m = Get-RunManifest $script:RunA
    $addIds = @($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    $csv = Join-Path $TestTmp 'found-partial.csv'
    Set-Content -Path $csv -Value (@('MSG_ID') + @($addIds | Select-Object -Skip 1)) -Encoding UTF8
    Assert-Throws { & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $script:RunA -ResultsCsv $csv 6>$null } 'expected present'
}

It 'PreFlight fails when any id already exists (guardrail: ids must be virgin)' {
    $m = Get-RunManifest $script:RunA
    $one = @($m | Where-Object { $_.MsgType -eq 'ADD' })[0].LegacyShipNum
    $csv = Join-Path $TestTmp 'found-one.csv'
    Set-Content -Path $csv -Value @('MSG_ID', $one) -Encoding UTF8
    Assert-Throws { & $vi -Mode PreFlight -ConfigPath $TestConfig -RunDir $script:RunA -ResultsCsv $csv 6>$null } 'expected absent'
}

It 'PreFlight passes on an empty read-back (nothing exists yet)' {
    $csv = Join-Path $TestTmp 'found-none.csv'
    Set-Content -Path $csv -Value @('MSG_ID') -Encoding UTF8
    & $vi -Mode PreFlight -ConfigPath $TestConfig -RunDir $script:RunA -ResultsCsv $csv 6>$null
    Assert-True (Test-Path (Join-Path $script:RunA 'verify-preflight-results.csv'))
}

# ---- JDBC path via the stub (ids ending in 7 are FOUND) -------------------
It 'JDBC PostRun passes when the db reports the ids present' {
    & $vi -Mode PostRun -ConfigPath $TestConfigJdbc -Ids 10000007,10000017 -DbPassword 'x' 6>$null
}

It 'JDBC PostRun fails when the db is missing an id' {
    Assert-Throws { & $vi -Mode PostRun -ConfigPath $TestConfigJdbc -Ids 10000007,10000001 -DbPassword 'x' 6>$null } '10000001 expected present'
}

It 'JDBC PreFlight fails when an id already exists' {
    Assert-Throws { & $vi -Mode PreFlight -ConfigPath $TestConfigJdbc -Ids 10000007 -DbPassword 'x' 6>$null } 'expected absent'
}

It 'JDBC PreFlight passes for virgin ids' {
    & $vi -Mode PreFlight -ConfigPath $TestConfigJdbc -Ids 10000001,10000002 -DbPassword 'x' 6>$null
}

It 'rejects a malformed id early' {
    Assert-Throws { & $vi -Mode PreFlight -ConfigPath $TestConfig -Ids 'abc' 6>$null } 'not an 8-digit'
}

# ---- expected_status (manifest ExpectedStatus column, added 2026-08-27) ----
# Blank keeps the old defaults - the run-A tests above already prove that.
$script:RunES = Join-Path $script:OutRootA 'run-ES'
$esHdr = 'RunId,Seq,ScenarioId,Name,Description,Queue,QueueLabel,MsgType,LegacyShipNum,File,AppliedFields,DelayAfterSeconds,ExpectedStatus'

It 'PostRun honours ExpectedStatus=ABSENT, including enforcing modify-only ids' {
    New-Item -ItemType Directory -Force -Path $script:RunES | Out-Null
    Set-Content -Path (Join-Path $script:RunES 'manifest.csv') -Encoding UTF8 -Value @(
        $esHdr
        'run-ES,1,E1,,a,PCS.LA.I2.PAYLOAD,LA,ADD,11000001,f1.xml,,0,ABSENT'
        'run-ES,2,E1,,a,PCS.LA.I2.PAYLOAD,LA,MODIFY,11000001,f2.xml,,0,ABSENT'
        'run-ES,3,E2,,b,PCS.LA.I2.PAYLOAD,LA,MODIFY,11000002,f3.xml,,0,ABSENT'
    )
    $csv = Join-Path $TestTmp 'es-none.csv'
    Set-Content -Path $csv -Value @('MSG_ID') -Encoding UTF8
    & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $script:RunES -ResultsCsv $csv 6>$null
    $res = @(Import-Csv -Path (Join-Path $script:RunES 'verify-postrun-results.csv'))
    Assert-Equal 'absent' (@($res | Where-Object { $_.Id -eq '11000001' })[0].Expected) 'ADDed id expectation flipped'
    Assert-Equal 'absent' (@($res | Where-Object { $_.Id -eq '11000002' })[0].Expected) 'modify-only enforced, not informational'
}

It 'PostRun fails when an ExpectedStatus=ABSENT id turns up in the read-back' {
    $csv = Join-Path $TestTmp 'es-found.csv'
    Set-Content -Path $csv -Value @('MSG_ID', '11000002') -Encoding UTF8
    Assert-Throws { & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $script:RunES -ResultsCsv $csv 6>$null } 'expected absent'
}

It 'conflicting ExpectedStatus values for one id throw' {
    $dirC = Join-Path $script:OutRootA 'run-ESC'
    New-Item -ItemType Directory -Force -Path $dirC | Out-Null
    Set-Content -Path (Join-Path $dirC 'manifest.csv') -Encoding UTF8 -Value @(
        $esHdr
        'run-ESC,1,E3,,a,PCS.LA.I2.PAYLOAD,LA,ADD,11000003,f1.xml,,0,PRESENT'
        'run-ESC,2,E3,,a,PCS.LA.I2.PAYLOAD,LA,MODIFY,11000003,f2.xml,,0,ABSENT'
    )
    $csv = Join-Path $TestTmp 'es-conflict.csv'
    Set-Content -Path $csv -Value @('MSG_ID') -Encoding UTF8
    Assert-Throws { & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $dirC -ResultsCsv $csv 6>$null } 'conflicting ExpectedStatus'
}
