# The shared engine: byte-exact edits, tokens, escaping, comparison, ids, SQL.

$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))
$libCfg = Import-HarnessConfig -Path $TestConfig

It 'Set-RecordField left-justifies with spaces (origin STL -> STL+space)' {
    $r = Set-RecordField -Record $baseline -FieldMap $fm -Name 'ORIGIN_1' -Value 'FCL'
    Assert-Equal 'FCL ' $r.Substring(26, 4) 'padded origin'
    Assert-Equal $baseline.Length $r.Length 'length invariant'
}

It 'Set-RecordField right-justifies numerics with zeros' {
    $r = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '123'
    Assert-Equal '00123' $r.Substring(39, 5) 'zero-padded destination'
}

It 'Set-RecordField writes at the exact 1-based offset, neighbours untouched' {
    $r = Set-RecordField -Record $baseline -FieldMap $fm -Name 'NON_ALC_FLAG' -Value 'N'
    Assert-Equal 'N' $r.Substring(125, 1) 'flag at offset 126'
    Assert-Equal $baseline.Substring(0, 125) $r.Substring(0, 125) 'prefix untouched'
    Assert-Equal $baseline.Substring(126) $r.Substring(126) 'suffix untouched'
}

It 'Set-RecordField THROWS on a value longer than the field (guardrail 2)' {
    Assert-Throws { Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '123456' } 'chars but field'
}

It 'Set-RecordField THROWS on an unknown field (guardrail 4)' {
    Assert-Throws { Set-RecordField -Record $baseline -FieldMap $fm -Name 'NOPE' -Value 'x' } 'not in fieldmap'
}

It 'tokens resolve: SHIPMENT_ID, SCENARIO_ID, TODAY+n' {
    $map = @{ SHIPMENT_ID = '12345678'; SCENARIO_ID = 'S01' }
    Assert-Equal '12345678/S01' (Resolve-HarnessTokens -Text '{{SHIPMENT_ID}}/{{SCENARIO_ID}}' -TokenMap $map)
    Assert-Equal ((Get-Date).Date.AddDays(7).ToString('yyyyMMdd')) (Resolve-HarnessTokens -Text '{{TODAY+7}}' -TokenMap $map)
    Assert-Equal ((Get-Date).Date.AddDays(-3).ToString('yyyyMMdd')) (Resolve-HarnessTokens -Text '{{TODAY-3}}' -TokenMap $map)
    Assert-Equal ((Get-Date).Date.ToString('yyyyMMdd')) (Resolve-HarnessTokens -Text '{{TODAY}}' -TokenMap $map)
}

It 'an unresolved token THROWS (guardrail 3)' {
    Assert-Throws { Resolve-HarnessTokens -Text 'x{{NOPE}}y' -TokenMap @{} } 'Unresolved token'
}

It 'token resolution never touches surrounding whitespace' {
    $v = Resolve-HarnessTokens -Text '  {{SHIPMENT_ID}}   ' -TokenMap @{ SHIPMENT_ID = '11112222' }
    Assert-Equal '  11112222   ' $v 'spaces preserved'
}

It 'XML escape/unescape round-trips including & < > and space runs' {
    $s = 'A &  <thing>   B &amp; already'
    Assert-Equal $s (ConvertFrom-XmlEscapedRecord -Text (ConvertTo-XmlEscapedRecord -Record $s))
}

It 'Get-PayloadRecord extracts by regex and preserves internal space runs' {
    $rec = 'AB   CD  ' + '   EF'
    $xml = New-EnvelopeXml -Template ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))) `
            -SenderId 'SSM' -DestinationId 'ITM' -Action 'MODIFY' -Record $rec
    Assert-Equal $rec (Get-PayloadRecord -PayloadText $xml)
}

It 'Get-PayloadRecord THROWS when there is no Data element' {
    Assert-Throws { Get-PayloadRecord -PayloadText '<x>y</x>' } 'no <Data>'
}

It 'New-EnvelopeXml keeps the six-char ADD action intact' {
    $xml = New-EnvelopeXml -Template ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))) `
            -SenderId 'SSM' -DestinationId 'ITM' -Action 'ADD   ' -Record 'R'
    Assert-True ($xml.IndexOf('<Action>ADD   </Action>') -ge 0) 'padded ADD survived'
}

It 'Compare-RecordToBaseline: identical records diff nowhere' {
    $c = Compare-RecordToBaseline -Record $baseline -Baseline $baseline -FieldMap $fm -AllowedFields @()
    Assert-Equal 0 $c.DiffCount
    Assert-Equal 0 $c.Violations.Count
}

It 'Compare-RecordToBaseline: a diff inside an intended field is allowed' {
    $r = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '21200'
    $c = Compare-RecordToBaseline -Record $r -Baseline $baseline -FieldMap $fm -AllowedFields @('DESTINATION')
    Assert-True ($c.DiffCount -gt 0) 'something changed'
    Assert-Equal 0 $c.Violations.Count 'no violations'
}

It 'Compare-RecordToBaseline: a diff OUTSIDE intended fields is a violation with its offset' {
    $r = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '21200'
    $c = Compare-RecordToBaseline -Record $r -Baseline $baseline -FieldMap $fm -AllowedFields @('ORIGIN_1')
    Assert-True ($c.Violations.Count -gt 0) 'expected violations'
    Assert-Match ($c.Violations[0]) 'offset 4[0-4]' 'reports the 1-based offset'
}

It 'Compare-RecordToBaseline: a length change is fatal on its own' {
    $c = Compare-RecordToBaseline -Record ($baseline + 'X') -Baseline $baseline -FieldMap $fm -AllowedFields @()
    Assert-True (-not $c.LengthOk)
    Assert-Match ($c.Violations[0]) 'length'
}

It 'offline SQL chunks IN lists at 900 and ORs the groups (Oracle 1000 cap)' {
    $ids = @(1..2000 | ForEach-Object { $_.ToString('00000000') })
    $sql = Get-OfflineIdSql -Config $libCfg -Ids $ids
    Assert-Equal 3 ([regex]::Matches($sql, 'IN \(')).Count 'three groups for 2000 ids'
    Assert-Equal 2 ([regex]::Matches($sql, ' OR ')).Count 'two ORs'
    # Ids in the emitted SQL carry database.legacyIdPrefix (COMM_DTL.MSG_ID
    # stores the shipment number with a leading zero), so build the expected
    # literal from config instead of hard-coding it.
    $prefix = Get-LegacyIdPrefix -Config $libCfg
    Assert-True ($sql.IndexOf("'${prefix}00000001'") -ge 0) 'ids quoted, with the prefix applied'
    Assert-Match $sql ("SELECT $($libCfg.database.legacyIdColumn) FROM $($libCfg.database.shipmentTable)") 'table/column from config'
}

It 'Reserve-ShipmentIds: watermark starts at config start and burns before use' {
    $sd = Join-Path $TestTmp 'state-lib'
    $ids = Reserve-ShipmentIds -Config $libCfg -StateDir $sd -Count 3
    Assert-Equal '90000001,90000002,90000003' ($ids -join ',')
    Assert-Equal '90000004' ((Get-Content (Join-Path $sd 'next_id.txt') -Raw).Trim()) 'watermark advanced'
    $ids2 = Reserve-ShipmentIds -Config $libCfg -StateDir $sd -Count 2
    Assert-Equal '90000004,90000005' ($ids2 -join ',') 'no id recycled'
}

It 'Reserve-ShipmentIds: the pool is consumed first, then the watermark' {
    $sd = Join-Path $TestTmp 'state-lib'
    Set-Content -Path (Join-Path $sd 'id-pool.txt') -Value "77000001`n77000002" -Encoding ASCII
    $ids = Reserve-ShipmentIds -Config $libCfg -StateDir $sd -Count 3
    Assert-Equal '77000001,77000002,90000006' ($ids -join ',')
    $poolLeft = @(Get-Content (Join-Path $sd 'id-pool.txt') | Where-Object { $_ -match '^\d{8}$' })
    Assert-Equal 0 $poolLeft.Count 'pool exhausted'
}

It 'Get-MqClasspath matches jar PATHS (connector.jar in the directory-form plugin) and skips decoys' {
    $cp = Get-MqClasspath -Config $libCfg -HarnessRoot $RepoRoot
    Assert-True ($cp.IndexOf('com.ibm.mq.jar') -ge 0) 'runtime jar present'
    Assert-True ($cp.IndexOf('connector.jar') -ge 0) 'connector.jar found via PATH match'
    Assert-True ($cp.IndexOf('decoy.jar') -lt 0) 'decoy excluded'
    Assert-True ($cp.IndexOf([string][System.IO.Path]::PathSeparator) -ge 0) 'platform separator'
}

It 'record dates are YEAR-MONTH-DAY: 25 December renders as 20261225 - the Logic App proved it' {
    # 2026-09-03: prompt.md said year-DAY-month and the harness briefly wrote
    # it; the Logic App answered "In function 'addHours', the value provided
    # for date time string '2026-14-09T06:00:00' was not valid" - it had read
    # our '20261409' as month 14. The system under test parses yyyyMMdd, so
    # that is what the record is. One shared format, one shared code path.
    Assert-Equal 'yyyyMMdd' (Get-HarnessDateFormat)
    $xmas = [datetime]::new(2026, 12, 25)
    Assert-Equal '20261225' (ConvertTo-HarnessDate -Date $xmas) 'year, month, day'
    Assert-True ((ConvertTo-HarnessDate -Date $xmas) -ne '20262512') 'never year-day-month'
    Assert-Equal $xmas (ConvertFrom-HarnessDate -Value '20261225') 'parses back'
    # Day arithmetic is on a real date, with rollover, then formatted:
    # 25 Dec 2026 + 9 days = 3 Jan 2027.
    Assert-Equal '20270103' (ConvertTo-HarnessDate -Date $xmas.AddDays(9)) 'month AND year rollover'
    Assert-Equal '20260301' (ConvertTo-HarnessDate -Date ([datetime]::new(2026, 3, 1))) '1 March, zero-padded'
    # Month 14 is exactly what the Logic App choked on - the harness refuses it too.
    Assert-Throws { ConvertFrom-HarnessDate -Value '20261409' } 'not a valid YYYYMMDD'
    Assert-Throws { ConvertFrom-HarnessDate -Value '2026-12-25' } 'YYYYMMDD'
    # The token resolver uses the same path.
    Assert-Equal (ConvertTo-HarnessDate -Date (Get-Date).Date.AddDays(9)) (Resolve-HarnessTokens -Text '{{TODAY+9}}' -TokenMap @{})
}

It 'date rule: past dates and delivery-before-pickup are reported, valid pairs are silent' {
    $bad = Test-HarnessDateRule -Fields @{ PICKUP_DATE_1 = '20200101'; DELIVERY_DATE_1 = '20190101' }
    Assert-True ($bad.Count -ge 3) "expected >=3 issues, got $($bad.Count)"
    $ok = Test-HarnessDateRule -Fields @{
        PICKUP_DATE_1 = (Get-Date).Date.AddDays(5).ToString('yyyyMMdd')
        DELIVERY_DATE_1 = (Get-Date).Date.AddDays(7).ToString('yyyyMMdd') }
    Assert-Equal 0 $ok.Count 'valid pair'
    # Same-day delivery is real traffic (11 of 75 raw export records, and the
    # owner's 2026-09-06 sheet), so pickup = delivery is NOT an issue.
    $same = Test-HarnessDateRule -Fields @{
        PICKUP_DATE_1 = (Get-Date).Date.AddDays(5).ToString('yyyyMMdd')
        DELIVERY_DATE_1 = (Get-Date).Date.AddDays(5).ToString('yyyyMMdd') }
    Assert-Equal 0 $same.Count 'same-day delivery is allowed'
    $before = @(Test-HarnessDateRule -Fields @{
        PICKUP_DATE_1 = (Get-Date).Date.AddDays(6).ToString('yyyyMMdd')
        DELIVERY_DATE_1 = (Get-Date).Date.AddDays(5).ToString('yyyyMMdd') })
    Assert-Equal 1 $before.Count 'delivery before pickup is still reported'
    Assert-Match $before[0] 'is before'
}

It 'date rule: a malformed date always THROWS regardless of allow flags' {
    Assert-Throws { Test-HarnessDateRule -Fields @{ PICKUP_DATE_1 = '2026-01-01' } } 'YYYYMMDD'
}

It 'ConvertFrom-FieldSpec keeps value bytes after the first = and trims only the name' {
    $pairs = ConvertFrom-FieldSpec -Text ' ORIGIN_1 =FCL;SECOND_NUM=a=b; ;'
    Assert-Equal 2 $pairs.Count
    Assert-Equal 'ORIGIN_1' $pairs[0].Field
    Assert-Equal 'FCL' $pairs[0].Value
    Assert-Equal 'a=b' $pairs[1].Value 'value may contain ='
    Assert-Throws { ConvertFrom-FieldSpec -Text 'NOEQUALS' } 'Malformed'
}

It 'Test-PayloadFileBytes flags BOM and trailing newline' {
    $p1 = Join-Path $TestTmp 'bytes-bom.xml'
    [System.IO.File]::WriteAllBytes($p1, ([byte[]](0xEF,0xBB,0xBF) + [System.Text.Encoding]::UTF8.GetBytes('<x/>')))
    Assert-Match ((Test-PayloadFileBytes -Path $p1) -join ';') 'BOM'
    $p2 = Join-Path $TestTmp 'bytes-nl.xml'
    [System.IO.File]::WriteAllText($p2, "<x/>`n", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Match ((Test-PayloadFileBytes -Path $p2) -join ';') 'newline'
    $p3 = Join-Path $TestTmp 'bytes-ok.xml'
    Write-PayloadFile -Path $p3 -Content '<x/>'
    Assert-Equal 0 (@(Test-PayloadFileBytes -Path $p3)).Count 'clean file'
}

It 'Write-PayloadFile refuses content that ends in a newline' {
    Assert-Throws { Write-PayloadFile -Path (Join-Path $TestTmp 'never.xml') -Content "x`n" } 'newline'
}

It '{{TODAY}} renders Gregorian digits regardless of the current culture' {
    $prev = [System.Globalization.CultureInfo]::CurrentCulture
    try {
        [System.Globalization.CultureInfo]::CurrentCulture = New-Object System.Globalization.CultureInfo 'ar-SA'
        $v = Resolve-HarnessTokens -Text '{{TODAY}}' -TokenMap @{}
    } finally { [System.Globalization.CultureInfo]::CurrentCulture = $prev }
    Assert-Equal ((Get-Date).Date.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)) $v 'invariant calendar'
}

It 'Get-PayloadRecord refuses entities outside the minimal escape set' {
    Assert-Throws { Get-PayloadRecord -PayloadText '<Data>A&quot;B</Data>' } 'entity'
    Assert-Throws { Get-PayloadRecord -PayloadText '<Data>A&#65;B</Data>' } 'entity'
    Assert-Equal 'a&b<c>' (Get-PayloadRecord -PayloadText '<Data>a&amp;b&lt;c&gt;</Data>') 'handled set still decodes'
}

It 'a pool id inside the watermark band is refused (it could be issued twice)' {
    $sd = Join-Path $TestTmp 'state-band'
    New-Item -ItemType Directory -Force -Path $sd | Out-Null
    Set-Content -Path (Join-Path $sd 'id-pool.txt') -Value '95000001' -Encoding ASCII
    Assert-Throws { Reserve-ShipmentIds -Config $libCfg -StateDir $sd -Count 1 } 'idAllocation.start'
}

It 'an empty watermark file is reported as corrupt, not a null-method crash' {
    $sd = Join-Path $TestTmp 'state-emptywm'
    New-Item -ItemType Directory -Force -Path $sd | Out-Null
    Set-Content -Path (Join-Path $sd 'next_id.txt') -Value '' -NoNewline -Encoding ASCII
    Assert-Throws { Reserve-ShipmentIds -Config $libCfg -StateDir $sd -Count 1 } 'corrupt or empty'
}

It 'a baseline containing a newline is rejected outright' {
    $dir = Join-Path $TestTmp 'templates-badnl'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $dir 'record-baseline.txt'), ($baseline + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Assert-Throws { Read-BaselineRecords -TemplatesDir $dir -Config $libCfg } 'newline'
}

It 'run log rows append immediately with CSV quoting for embedded commas' {
    $log = Join-Path $TestTmp 'runlog-lib.csv'
    Add-RunLogEntry -Path $log -Row @{ TimestampUtc='2026-01-01T00:00:00Z'; RunId='r'; ScenarioId='s'; MsgType='ADD';
                                       Queue='q'; LegacyShipNum='11112222'; Status='FAIL'; MqMessageId=''; Error='boom, with comma "x"' }
    $rows = @(Import-Csv -Path $log)
    Assert-Equal 1 $rows.Count
    Assert-Equal 'boom, with comma "x"' $rows[0].Error 'quoting round-trips'
    Assert-True (@($rows[0].PSObject.Properties.Name) -contains 'LegacyShipNum') 'LegacyShipNum column name (Datadog join)'
}

It 'no entry-point script resolves a path from $PSScriptRoot in its param block' {
    # $PSScriptRoot - and $PSCommandPath, and $MyInvocation.MyCommand.Path -
    # are ALL empty while parameters are bound under `powershell.exe -File` on
    # PS 5.1. A default of (Join-Path $PSScriptRoot 'config.json') therefore
    # dies with "Cannot bind argument to parameter 'Path' because it is an
    # empty string" - and RUNBOOK-AVD.md documents `-File` as the
    # execution-policy escape hatch, so this broke the harness on the AVD.
    # Defaults belong in the body, where $PSScriptRoot is populated again.
    $scripts = @(Get-ChildItem -Path $RepoRoot -Filter '*.ps1' -File) +
               @(Get-ChildItem -Path (Join-Path $RepoRoot 'tools') -Filter '*.ps1' -File -ErrorAction SilentlyContinue) +
               @(Get-ChildItem -Path (Join-Path $RepoRoot 'java') -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
    $bad = @()
    foreach ($s in $scripts) {
        $text = [System.IO.File]::ReadAllText($s.FullName)
        $m = [regex]::Match($text, '(?ms)^param\s*\((?<body>.*?)^\)\s*$')
        if (-not $m.Success) { continue }
        if ($m.Groups['body'].Value -match '\$PSScriptRoot') { $bad += $s.Name }
    }
    Assert-Equal '' ($bad -join ', ') 'these scripts break under powershell.exe -File'
}

It 'Add-CsvRow writes a header once and quotes embedded newlines' {
    # status-results.csv carries verbatim SOAP fault bodies, which contain
    # commas, quotes and newlines. If any of those broke the CSV the error
    # text would be silently mangled - the one thing this pipeline promises
    # not to do.
    $p = Join-Path $TestTmp 'addcsvrow.csv'
    $cols = @('A', 'B')
    $fault = "line1`r`nline2, `"quoted`""
    Add-CsvRow -Path $p -Columns $cols -Row @{ A = '1'; B = $fault }
    Add-CsvRow -Path $p -Columns $cols -Row @{ A = '2' }
    $rows = @(Import-Csv -Path $p)
    Assert-Equal 2 $rows.Count 'two rows, one header'
    Assert-Equal $fault $rows[0].B 'newlines, commas and quotes all round-trip'
    Assert-Equal '' $rows[1].B 'a missing key writes blank, not a shifted column'
}
