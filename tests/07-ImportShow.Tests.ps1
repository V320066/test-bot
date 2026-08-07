# Import-Sample (regex extraction, byte fidelity) and Show-Record (field-map
# verification).

$imp = Join-Path $RepoRoot 'Import-Sample.ps1'
$show = Join-Path $RepoRoot 'Show-Record.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))
$tpl = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))

It 'imports a record byte-for-byte, including XML-escaped characters and space runs' {
    # plant &, < and > in the trailer so escaping round-trips are exercised
    $rec = $baseline.Substring(0, 3319) + '&<>' + $baseline.Substring(3322)
    $sample = Join-Path $TestTmp 'sample-modify.xml'
    Write-PayloadFile -Path $sample -Content (New-EnvelopeXml -Template $tpl -SenderId 'SSM' -DestinationId 'ITM' -Action 'MODIFY' -Record $rec)

    $outP = Join-Path $TestTmp 'imported-baseline.txt'
    & $imp -SamplePath $sample -OutPath $outP 6>$null
    $imported = [System.IO.File]::ReadAllText($outP)
    Assert-Equal $rec.Length $imported.Length 'length'
    Assert-True ($imported -ceq $rec) 'byte-identical record'
    Assert-Equal 0 (@(Test-PayloadFileBytes -Path $outP)).Count 'no BOM / trailing newline'
}

It 'auto-detects ADD vs MODIFY from the Action element (padded ADD included)' {
    $sample = Join-Path $TestTmp 'sample-add.xml'
    Write-PayloadFile -Path $sample -Content (New-EnvelopeXml -Template $tpl -SenderId 'SSM' -DestinationId 'ITM' -Action 'ADD   ' -Record $baseline)
    $outP = Join-Path $TestTmp 'auto-add'
    New-Item -ItemType Directory -Force -Path $outP | Out-Null
    & $imp -SamplePath $sample -TemplatesDir $outP 6>$null
    Assert-True (Test-Path (Join-Path $outP 'record-baseline-add.txt')) 'ADD sample lands in the add baseline'
}

It 'backs up the previous baseline before overwriting' {
    $sample = Join-Path $TestTmp 'sample-modify.xml'
    $outP = Join-Path $TestTmp 'imported-baseline.txt'
    & $imp -SamplePath $sample -OutPath $outP 6>$null   # second import over the first
    Assert-True (@(Get-ChildItem -Path $TestTmp -Filter 'imported-baseline.txt.bak-*').Count -ge 1) 'backup kept'
}

It '-NoWrite inspects without touching anything' {
    $sample = Join-Path $TestTmp 'sample-modify.xml'
    $outP = Join-Path $TestTmp 'nowrite-target.txt'
    & $imp -SamplePath $sample -OutPath $outP -NoWrite 6>$null
    Assert-True (-not (Test-Path $outP)) 'nothing written'
}

It 'Show-Record passes a clean baseline' {
    $issues = @(& $show -RecordPath (Join-Path $RepoRoot 'templates/record-baseline.txt') -PassThru 6>$null)
    Assert-Equal 0 $issues.Count "issues: $($issues -join '; ')"
}

It 'Show-Record catches a broken origin pair and a bad date' {
    # Pick an origin that differs from whatever the imported baseline carries -
    # hard-coding FCL here silently stopped breaking the pair the moment a real
    # FCL sample became the baseline, and the test passed on the date check alone.
    $other = 'FCL'
    if ((Get-RecordField $baseline $fm 'ORIGIN_1').Trim() -eq 'FCL') { $other = 'STL' }
    $bad = Set-RecordField -Record $baseline -FieldMap $fm -Name 'ORIGIN_2' -Value $other
    $bad = Set-RecordField -Record $bad -FieldMap $fm -Name 'PICKUP_DATE_1' -Value 'XXXXXXXX'
    $p = Join-Path $TestTmp 'bad-record.txt'
    Write-PayloadFile -Path $p -Content $bad
    $issues = @(& $show -RecordPath $p -PassThru 6>$null)
    Assert-Match ($issues -join '; ') 'ORIGIN_1' 'origin mismatch reported'
    Assert-Match ($issues -join '; ') 'PICKUP_DATE_1' 'bad date reported'
}

It 'a sample that is not valid UTF-8 is refused instead of silently corrupting the baseline' {
    $p = Join-Path $TestTmp 'bad-encoding.xml'
    $bytes = [System.Text.Encoding]::ASCII.GetBytes('<LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>MODIFY</Action></PCSHeader><Data>RECORD</Data></LegacyData>')
    $bytes[120] = 0xE9   # a lone Windows-1252 byte - invalid UTF-8
    [System.IO.File]::WriteAllBytes($p, $bytes)
    Assert-Throws { & $imp -SamplePath $p -OutPath (Join-Path $TestTmp 'never-written.txt') 6>$null } 'not valid UTF-8'
    Assert-True (-not (Test-Path (Join-Path $TestTmp 'never-written.txt'))) 'nothing installed'
}

It 'a sample using an entity the harness cannot decode is refused' {
    $p = Join-Path $TestTmp 'entity-sample.xml'
    Write-PayloadFile -Path $p -Content '<LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>MODIFY</Action></PCSHeader><Data>A&quot;B</Data></LegacyData>'
    Assert-Throws { & $imp -SamplePath $p -OutPath (Join-Path $TestTmp 'never-written2.txt') 6>$null } 'entity'
}

It 'Show-Record reports a truncated record instead of crashing mid-report' {
    $p = Join-Path $TestTmp 'short-record.txt'
    Write-PayloadFile -Path $p -Content $baseline.Substring(0, 150)
    $issues = @(& $show -RecordPath $p -PassThru 6>$null)
    Assert-Match ($issues -join '; ') 'past the end' 'short record reported as issues'
}

It 'Show-Record rejects a nonsense -RulerWidth instead of looping forever' {
    Assert-Throws { & $show -Ruler -RulerWidth 0 6>$null } ''
}

It 'Show-Record reads the record out of a payload file too' {
    $issues = @(& $show -PayloadPath (Join-Path $TestTmp 'sample-add.xml') -PassThru 6>$null)
    Assert-Equal 0 $issues.Count
}
