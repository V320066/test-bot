# Test-Payload: the proof. It must pass a clean run and catch every kind of
# corruption - that asymmetry is the whole point of the harness.

$tp = Join-Path $RepoRoot 'Test-Payload.ps1'
$script:OutRootA = Join-Path $TestTmp 'out'
$script:RunA = Join-Path $script:OutRootA 'run-A'

function Copy-Run {
    param([string]$NewName)
    $dst = Join-Path $script:OutRootA $NewName
    Copy-Item -Path $script:RunA -Destination $dst -Recurse -Force
    Remove-Item -Path (Join-Path $dst 'verify-payloads.csv') -Force -ErrorAction SilentlyContinue
    return $dst
}

function Edit-RecordByte {
    # Flip one character of the record inside a payload file, preserving the
    # rest byte for byte (the synthetic record contains no XML escapes, so
    # text index == record offset).
    param([string]$Path, [int]$RecordOffset1Based, [char]$NewChar)
    $text = [System.IO.File]::ReadAllText($Path)
    $dataAt = $text.IndexOf('<Data>') + '<Data>'.Length
    $i = $dataAt + ($RecordOffset1Based - 1)
    $text = $text.Substring(0, $i) + $NewChar + $text.Substring($i + 1)
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

It 'a clean generated run passes and writes the proof with SHA-256 per payload' {
    & $tp -ConfigPath $TestConfig -RunDir $script:RunA 6>$null
    $proof = @(Import-Csv -Path (Join-Path $script:RunA 'verify-payloads.csv'))
    # Derived from the manifest, not hard-coded: the run shape changes
    # whenever the registry or the status matrix does, and a literal here
    # would fail for reasons that have nothing to do with the proof.
    Assert-Equal (@(Get-RunManifest $script:RunA)).Count $proof.Count 'one proof row per manifest message'
    Assert-Equal 0 (@($proof | Where-Object { $_.Result -ne 'PASS' })).Count 'all PASS'
    foreach ($row in $proof) { Assert-Match $row.Sha256 '^[0-9A-F]{64}$' "hash for $($row.File)" }
}

It 'a byte changed OUTSIDE any intended field fails that payload with its offset' {
    $dir = Copy-Run 'run-corrupt-outside'
    $m = Get-RunManifest $dir
    $victim = @($m | Where-Object { $_.MsgType -eq 'ADD' })[0]
    Edit-RecordByte -Path (Join-Path $dir $victim.File) -RecordOffset1Based 130 -NewChar 'X'
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
    $proof = @(Import-Csv -Path (Join-Path $dir 'verify-payloads.csv'))
    $bad = @($proof | Where-Object { $_.File -eq $victim.File })[0]
    Assert-Equal 'FAIL' $bad.Result
    Assert-Match $bad.Detail 'offset 130' 'names the corrupted offset'
    Assert-Equal ($m.Count - 1) (@($proof | Where-Object { $_.Result -eq 'PASS' })).Count 'only the victim fails'
}

It 'a trailing newline on a payload file fails it' {
    $dir = Copy-Run 'run-corrupt-newline'
    $m = Get-RunManifest $dir
    $victim = @($m)[1]
    [System.IO.File]::AppendAllText((Join-Path $dir $victim.File), "`n", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
    $proof = @(Import-Csv -Path (Join-Path $dir 'verify-payloads.csv'))
    Assert-Match (@($proof | Where-Object { $_.File -eq $victim.File })[0].Detail) 'newline'
}

It 'a UTF-8 BOM on a payload file fails it' {
    $dir = Copy-Run 'run-corrupt-bom'
    $m = Get-RunManifest $dir
    $victim = @($m)[2]
    $p = Join-Path $dir $victim.File
    $bytes = [System.IO.File]::ReadAllBytes($p)
    [System.IO.File]::WriteAllBytes($p, ([byte[]](0xEF,0xBB,0xBF) + $bytes))
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
    $proof = @(Import-Csv -Path (Join-Path $dir 'verify-payloads.csv'))
    Assert-Match (@($proof | Where-Object { $_.File -eq $victim.File })[0].Detail) 'BOM'
}

It 'a record length change fails it' {
    $dir = Copy-Run 'run-corrupt-length'
    $m = Get-RunManifest $dir
    $victim = @($m)[3]
    $p = Join-Path $dir $victim.File
    $text = [System.IO.File]::ReadAllText($p)
    $text = $text.Replace('</Data>', 'X</Data>')
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
    $proof = @(Import-Csv -Path (Join-Path $dir 'verify-payloads.csv'))
    Assert-Match (@($proof | Where-Object { $_.File -eq $victim.File })[0].Detail) 'length'
}

It 'a trimmed ADD action (the classic mistake) fails it' {
    $dir = Copy-Run 'run-corrupt-action'
    $m = Get-RunManifest $dir
    $victim = @($m | Where-Object { $_.MsgType -eq 'ADD' })[0]
    $p = Join-Path $dir $victim.File
    $text = [System.IO.File]::ReadAllText($p)
    $text = $text.Replace('<Action>ADD   </Action>', '<Action>ADD</Action>')
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
    $proof = @(Import-Csv -Path (Join-Path $dir 'verify-payloads.csv'))
    Assert-Match (@($proof | Where-Object { $_.File -eq $victim.File })[0].Detail) 'trailing spaces'
}

It 'a missing payload file fails its manifest row' {
    $dir = Copy-Run 'run-corrupt-missing'
    $m = Get-RunManifest $dir
    Remove-Item -Path (Join-Path $dir (@($m)[4].File)) -Force
    Assert-Throws { & $tp -ConfigPath $TestConfig -RunDir $dir 6>$null } 'payload\(s\) failed'
}
