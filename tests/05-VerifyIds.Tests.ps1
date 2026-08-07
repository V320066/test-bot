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
    Assert-Equal 18 ([regex]::Matches($sql, "'\d{$width}'")).Count 'all 18 run ids in the IN list'
    Assert-Match $sql ("SELECT $($cfgA.database.legacyIdColumn) FROM $($cfgA.database.shipmentTable)")
}

It 'PostRun with a read-back CSV passes when every ADDed id is present' {
    $m = Get-RunManifest $script:RunA
    $addIds = @($m | Where-Object { $_.MsgType -eq 'ADD' } | ForEach-Object { $_.LegacyShipNum } | Sort-Object -Unique)
    $csv = Join-Path $TestTmp 'found-all.csv'
    Set-Content -Path $csv -Value (@('MSG_ID') + $addIds) -Encoding UTF8
    & $vi -Mode PostRun -ConfigPath $TestConfig -RunDir $script:RunA -ResultsCsv $csv 6>$null
    $res = @(Import-Csv -Path (Join-Path $script:RunA 'verify-postrun-results.csv'))
    Assert-Equal 18 $res.Count 'all ids evaluated'
    Assert-Equal 2 (@($res | Where-Object { $_.Role -eq 'MODIFY_ONLY' })).Count 'never-added ids reported separately'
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
