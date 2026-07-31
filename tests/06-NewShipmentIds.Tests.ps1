# New-ShipmentIds: the single-use pool across all three Oracle paths.

$ns = Join-Path $RepoRoot 'New-ShipmentIds.ps1'

It '-SkipDbCheck writes N unique 8-digit ids straight to the pool, all below the watermark band' {
    $sd = Join-Path $TestTmp 'state-ids1'
    & $ns -Count 5 -ConfigPath $TestConfig -StateDir $sd -SkipDbCheck 6>$null
    $pool = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 5 $pool.Count
    Assert-Equal 5 (@($pool | Sort-Object -Unique)).Count 'unique'
    # test config idAllocation.start = 90000001: pool ids must sit below it so
    # a random pool id can never collide with a watermark-issued id
    Assert-Equal 0 (@($pool | Where-Object { [int]$_ -ge 90000001 })).Count 'below the watermark band'
}

It 'JDBC path drops ids the db already knows (stub: ids ending in 7 exist)' {
    $sd = Join-Path $TestTmp 'state-ids2'
    & $ns -Count 6 -ConfigPath $TestConfigJdbc -StateDir $sd -DbPassword 'x' 6>$null
    $pool = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 6 $pool.Count
    Assert-Equal 0 (@($pool | Where-Object { $_ -like '*7' })).Count 'no id the db reported FOUND'
}

It 'offline path: first run emits candidates + SQL, read-back run filters and writes the pool' {
    $sd = Join-Path $TestTmp 'state-ids3'
    & $ns -Count 4 -ConfigPath $TestConfig -StateDir $sd 6>$null
    $candPath = Join-Path $sd 'id-candidates.txt'
    Assert-True (Test-Path $candPath) 'candidates written'
    Assert-True (Test-Path (Join-Path $sd 'id-candidates.sql')) 'sql written'
    Assert-True (-not (Test-Path (Join-Path $sd 'id-pool.txt'))) 'no pool yet'
    $cands = @(Get-Content $candPath | Where-Object { $_ -match '^\d{8}$' })
    Assert-True ($cands.Count -ge 4) 'over-drawn for collisions'

    # pretend the first candidate is already taken in Oracle
    $taken = $cands[0]
    $csv = Join-Path $TestTmp 'ids-taken.csv'
    Set-Content -Path $csv -Value @('MSG_ID', $taken) -Encoding UTF8
    & $ns -Count 4 -ConfigPath $TestConfig -StateDir $sd -ResultsCsv $csv 6>$null
    $pool = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 4 $pool.Count
    Assert-True ($pool -notcontains $taken) 'taken id excluded'
    Assert-True (-not (Test-Path $candPath)) 'candidates consumed'
}

It 'read-back without a prior candidates file is a clear error' {
    $sd = Join-Path $TestTmp 'state-ids4'
    New-Item -ItemType Directory -Force -Path $sd | Out-Null
    $csv = Join-Path $TestTmp 'ids-empty.csv'
    Set-Content -Path $csv -Value @('MSG_ID') -Encoding UTF8
    Assert-Throws { & $ns -Count 2 -ConfigPath $TestConfig -StateDir $sd -ResultsCsv $csv 6>$null } 'id-candidates'
}

It 'a second batch merges into the existing pool without duplicates' {
    $sd = Join-Path $TestTmp 'state-ids1'
    & $ns -Count 3 -ConfigPath $TestConfig -StateDir $sd -SkipDbCheck 6>$null
    $pool = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 8 $pool.Count '5 + 3'
    Assert-Equal 8 (@($pool | Sort-Object -Unique)).Count 'still unique'
}
