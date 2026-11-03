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

# ---------------------------------------------------------------- manual steps at the gate (owner, 2026-09-30)
It 'Get-ManualSteps matches config.manualSteps.afterStatusPush against the run''s cases and Format-ManualStepBanner frames them' {
    $cfgMs = [pscustomobject]@{ manualSteps = [pscustomobject]@{ afterStatusPush = @(
        [pscustomobject]@{ match = '*PDRY*'; step = 'Change the CARRIER to SCDS and the SERVICE ID to P-DRY' },
        [pscustomobject]@{ match = '*NOSUCH*'; step = 'never shown' },
        [pscustomobject]@{ match = ''; step = 'ignored - no pattern' }) } }
    $cases = @(
        [pscustomobject]@{ ScenarioId = 'S01_NON_ALC'; Name = 'Non Alc'; TestCaseId = 'S01_NON_ALC@PLANNED'; LegacyShipNum = '95000001'; SystemLoadId = '111' },
        [pscustomobject]@{ ScenarioId = 'S23_PDRY_SWAP_PDCN_DRY_REFER'; Name = 'PDRY Swap PDCN(DRY>>Refer)'; TestCaseId = 'S23_PDRY_SWAP_PDCN_DRY_REFER@TENDERED'; LegacyShipNum = '95000002'; SystemLoadId = '222'; Service = 'P-DRY' },
        [pscustomobject]@{ ScenarioId = 'S22_X'; Name = 'PDRY mirror'; TestCaseId = 'S22_X@TENDER_ACCEPTED'; LegacyShipNum = '95000003'; SystemLoadId = '' })
    $steps = @(Get-ManualSteps -Config $cfgMs -Cases $cases)
    Assert-Equal 1 $steps.Count 'one step matched (the NOSUCH and blank entries drop out)'
    Assert-Equal '*PDRY*' $steps[0].Match
    Assert-Equal 2 @($steps[0].Cases).Count 'matched on the scenario id (S23) and on the test name (S22_X)'
    Assert-Equal '95000002' ([string]$steps[0].Cases[0].LegacyShipNum) 'cases keep their order'
    Assert-Equal 0 @(Get-ManualSteps -Config $cfgMs -Cases @($cases[0])).Count 'no PDRY case, no step'
    Assert-Equal 0 @(Get-ManualSteps -Config ([pscustomobject]@{ mq = 1 }) -Cases $cases).Count 'no manualSteps block, no step'
    $lines = @(Format-ManualStepBanner -Steps $steps)
    Assert-True ($lines.Count -ge 6) 'bars, heading, step, two cases'
    Assert-Match $lines[0] '^!{20,}$' 'framed'
    Assert-Match $lines[1] 'MANUAL STEP BEFORE SEND MODIFY' 'says when'
    Assert-Match ($lines -join "`n") 'CHANGE THE CARRIER TO SCDS AND THE SERVICE ID TO P-DRY' 'the step, upper-case'
    Assert-Match ($lines -join "`n") 'S23_PDRY_SWAP_PDCN_DRY_REFER@TENDERED\s+ship 95000002\s+load 222' 'ship and load id per case'
    Assert-Match ($lines -join "`n") 'ship 95000003\s+load \?' 'an unknown load id reads ?'
    Assert-Equal 0 @(Format-ManualStepBanner -Steps @()).Count 'nothing to say, no lines'
    # The shipped config carries the PDRY step (picked by the record's service since 2026-10-30: a P-DRY case gets the SCDS / P-DRY one).
    $shipped = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $ms = @(Get-ManualSteps -Config $shipped -Cases @($cases[1]))
    Assert-Equal 1 $ms.Count 'config.json: a PDRY case has a manual step'
    Assert-Match $ms[0].Step '(?i)carrier SCDS.*service id P-DRY' 'carrier SCDS, service P-DRY'
    Assert-Equal 0 @(Get-ManualSteps -Config $shipped -Cases @($cases[2])).Count 'a PDRY case whose record service is unknown gets none of the service-bound steps'
    Assert-True (@(Get-ManualSteps -Config $shipped -Cases @($cases[2]) -IgnoreService).Count -gt 0) '-IgnoreService: the row still counts as a manual-step row (performance eligibility)'
    $lib = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Harness.Common.ps1'))
    Assert-Match $lib 'Get-ManualSteps -Config \$Config -Cases @\(\$case\) -IgnoreService\)\.Count -gt 0\) \{ return ''it needs a manual step at the gate' 'Test-PerformanceEligible asks by name alone - no ADD record exists yet to read a service from'
}

# ---------------------------------------------------------------- databases by engine and by queue (owner, 2026-09-30)
It 'Get-DbJdbcUrl spells Oracle by SID or service and MySQL by databaseName; Get-DbJdbcJar prefers jdbcJar' {
    Assert-Equal 'jdbc:oracle:thin:@h:1521:SID1' (Get-DbJdbcUrl -Section ([pscustomobject]@{ host = 'h'; port = 1521; sid = 'SID1' })) 'oracle SID'
    Assert-Equal 'jdbc:oracle:thin:@//h:3105/ORAT' (Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'oracle'; host = 'h'; port = 3105; serviceName = 'ORAT' })) 'oracle service'
    Assert-Equal 'jdbc:mysql://mh:3306/pcs_wm' (Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'mysql'; host = 'mh'; databaseName = 'pcs_wm' })) 'mysql, port 3306 by default'
    Assert-Equal 'jdbc:mysql://mh:3307/pcs_wm?useSSL=false' (Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'MySQL'; host = 'mh'; port = 3307; databaseName = 'pcs_wm'; jdbcParams = '?useSSL=false' })) 'mysql with params; type is case-insensitive'
    Assert-Equal 'jdbc:mysql://mh:3306/pcs_wm' (Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'mysql'; host = 'mh'; databaseName = 'pcs_wm'; sid = 'LEFTOVER'; serviceName = 'X' })) 'mysql ignores sid / serviceName'
    Assert-Throws { Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'mysql'; host = 'mh' }) } 'databaseName'
    Assert-Throws { Get-DbJdbcUrl -Section ([pscustomobject]@{ host = 'h'; sid = 'A'; serviceName = 'B' }) } 'EITHER sid OR serviceName'
    Assert-Throws { Get-DbJdbcUrl -Section ([pscustomobject]@{ host = 'h' }) } 'needs a sid or a serviceName'
    Assert-Throws { Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'postgres'; host = 'h' }) } 'not supported'
    Assert-Equal 'jdbc:sqlserver://sh:1433;databaseName=tmdb' (Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'sqlserver'; host = 'sh'; databaseName = 'tmdb' })) 'sqlserver, port 1433 by default'
    Assert-Equal 'sqlserver' (Get-DbType ([pscustomobject]@{ type = 'MSSQL' })) 'mssql is an alias'
    Assert-Throws { Get-DbJdbcUrl -Section ([pscustomobject]@{ type = 'sqlserver'; host = 'sh' }) } 'databaseName'
    Assert-Match (Format-DbTarget ([pscustomobject]@{ type = 'sqlserver'; host = 'sh'; databaseName = 'tmdb'; user = 'ro' })) '^sqlserver ro@sh:1433/tmdb$' 'console target for SQL Server'
    Assert-Equal 'X:\mysql-connector-j.jar' (Get-DbJdbcJar ([pscustomobject]@{ jdbcJar = 'X:\mysql-connector-j.jar'; oracleJdbcJar = 'Y:\ojdbc.jar' })) 'jdbcJar first'
    Assert-Equal 'Y:\ojdbc.jar' (Get-DbJdbcJar ([pscustomobject]@{ oracleJdbcJar = 'Y:\ojdbc.jar' })) 'then the historical key'
    Assert-Equal '' (Get-DbJdbcJar ([pscustomobject]@{ host = 'h' })) 'none'
    Assert-Match (Format-DbTarget ([pscustomobject]@{ type = 'mysql'; host = 'mh'; databaseName = 'pcs_wm'; user = 'wm_ro' })) '^mysql wm_ro@mh:3306/pcs_wm$' 'a console-safe target, no password'
}

It 'Resolve-HarnessConfigForQueue: the shipped config gives the queue carrying AZURE_TMS its own TMS (Azure SQL) and nothing else; a template is ignored; the original is untouched' {
    $cfgQ = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    # Owner, 2026-09-30: the WM route's loads live in the Azure SQL TMS
    # (bg18ts2tmdb, SQL Server authentication) - today's WM single tests
    # failed every push with "no load id" against the Oracle instance while
    # the loads sat there. So loadDatabase moves for that queue; the PCS
    # message log does not (no WM message store is known); the status API
    # moves too since 2026-10-05 - the Azure APIM JSON endpoint (tests/13
    # covers the transport; here only that it resolves).
    # Since 2026-10-13 the entries are keyed by the PROFILE name AZURE_TMS
    # and routing.queueProfiles says which of the two WM-side queues carries
    # it - they get interchanged on the queue manager - so this test derives
    # the queue and never pins its name (tests/18 covers the indirection).
    $pair = Get-AzureQueuePair
    $azureQ = $pair.Azure; $otherQ = $pair.Other
    $r = Resolve-HarnessConfigForQueue -Config $cfgQ -Queue $azureQ
    Assert-True (-not [object]::ReferenceEquals($cfgQ, $r)) 'a copy'
    Assert-Equal $azureQ ([string]$r._resolvedForQueue) 'stamped with the queue'
    Assert-Equal 'AZURE_TMS' ([string]$r._resolvedProfile) 'and the profile it was reached through'
    Assert-Equal 'sqlserver' (Get-DbType $r.loadDatabase) 'the WM TMS is SQL Server'
    Assert-Equal 'otldgx8t2ubgijn8f437kd9x.database.windows.net' ([string]$r.loadDatabase.host)
    Assert-Equal 'bg18ts2tmdb' ([string]$r.loadDatabase.databaseName)
    Assert-Equal 'hu_ro_tmuser' ([string]$r.loadDatabase.user)
    Assert-Equal 'TMS_WM_DB' ([string]$r.loadDatabase.credentialTarget) 'its own Credential Manager entry'
    Assert-Equal 'jdbc:sqlserver://otldgx8t2ubgijn8f437kd9x.database.windows.net:1433;databaseName=bg18ts2tmdb' (Get-DbJdbcUrl -Section $r.loadDatabase) 'the identifier URL'
    Assert-Equal '' ([string]$r.loadDatabase.sid) 'the Oracle SID is blanked so it cannot leak'
    Assert-Equal ([string]$cfgQ.loadDatabase.queries.statusSql) ([string]$r.loadDatabase.queries.statusSql) 'the queries are inherited - same table names on both TMSs'
    Assert-Equal ([string]$cfgQ.loadDatabase.shipmentKeyFormat) ([string]$r.loadDatabase.shipmentKeyFormat) 'and the key format'
    Assert-True ($cfgQ.PSObject.Properties['_resolvedForQueue'] -eq $null) 'the original carries no stamp'
    Assert-Equal 'ABIQATM' ([string]$cfgQ.loadDatabase.sid) 'the original is untouched - still the Oracle TMS'
    Assert-True ([object]::ReferenceEquals($cfgQ.database, $r.database)) 'the PCS message log is the same object - no WM message store is configured'
    Assert-True (-not [object]::ReferenceEquals($cfgQ.statusApi, $r.statusApi)) 'the status API moves for WM (2026-10-05: the APIM JSON endpoint)'
    Assert-Equal 'json' ([string]$r.statusApi.protocol) 'as a JSON transport'
    Assert-Equal 'TMS_APIM_KEY' ([string]$r.statusApi.credentialTarget) 'with its own secret'
    Assert-Match ([string]$r.statusApi.baseUrl) '^https://apim-tms-non-prod\.azure-api\.net/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1$' 'the APIM route, %2F kept'
    Assert-True ($null -eq $cfgQ.statusApi.PSObject.Properties['protocol']) 'the shipped section names no protocol - SOAP by default (the other WM-side queue / LA; tests/13 proves the transport)'
    Assert-True (Test-QueueSectionOverride -Config $cfgQ -Queue $azureQ -Section 'statusApi') 'statusApi moves for the Azure queue'
    Assert-True (Test-QueueSectionOverride -Config $cfgQ -Queue $azureQ -Section 'loadDatabase') 'loadDatabase moves for the Azure queue'
    Assert-True (-not (Test-QueueSectionOverride -Config $cfgQ -Queue $azureQ -Section 'database')) 'database does not'
    Assert-True (-not (Test-QueueSectionOverride -Config $cfgQ -Queue $otherQ -Section 'loadDatabase')) 'the other WM-side queue carries no profile - a different queue'
    Assert-True ([object]::ReferenceEquals($cfgQ, (Resolve-HarnessConfigForQueue -Config $cfgQ -Queue $otherQ))) 'the other WM-side queue: the ORIGINAL object'
    Assert-True ([object]::ReferenceEquals($cfgQ, (Resolve-HarnessConfigForQueue -Config $cfgQ -Queue 'PCS.LA.I2.PAYLOAD'))) 'LA: untouched'
    Assert-True ([object]::ReferenceEquals($cfgQ, (Resolve-HarnessConfigForQueue -Config $cfgQ -Queue ''))) 'no queue: untouched'
    Assert-Equal $azureQ ([string](Resolve-HarnessConfigForQueue -Config $cfgQ -Queue $azureQ.ToLower())._resolvedForQueue) 'matched case-insensitively, stamped as config spells it'
    $notes = @(Get-QueueDbNotes -Config $cfgQ -Queue $azureQ)
    Assert-Equal 2 $notes.Count 'two notes - the load side and the status API (2026-10-05); the message log stays'
    Assert-Match $notes[0] ('^loadDatabase: ' + [regex]::Escape($azureQ) + ' -> sqlserver hu_ro_tmuser@otldgx8t2ubgijn8f437kd9x\.database\.windows\.net:1433/bg18ts2tmdb \(config\.loadDatabase\.byQueue\.AZURE_TMS - routing\.queueProfiles\)$') 'the note names the profile the entry was reached through'
    Assert-Match $notes[1] ('^statusApi: ' + [regex]::Escape($azureQ) + ' -> https://apim-tms-non-prod\.azure-api\.net/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1 \(config\.statusApi\.byQueue\.AZURE_TMS - routing\.queueProfiles\)$')
    # A template (blank host) is ignored; a filled-in entry on the message log would merge the same way.
    $cfgT = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $cfgT.database.byQueue | Add-Member -NotePropertyName 'PCS.LA.I2.PAYLOAD' -NotePropertyValue ([pscustomobject]@{ type = 'mysql'; host = ''; port = 3306; databaseName = 'x'; user = 'u' })
    Assert-True ([object]::ReferenceEquals($cfgT, (Resolve-HarnessConfigForQueue -Config $cfgT -Queue 'PCS.LA.I2.PAYLOAD'))) 'blank host = template = ignored'
    $cfgT.database.byQueue.'PCS.LA.I2.PAYLOAD'.host = 'mh'
    $rT = Resolve-HarnessConfigForQueue -Config $cfgT -Queue 'PCS.LA.I2.PAYLOAD'
    Assert-Equal 'jdbc:mysql://mh:3306/x' (Get-DbJdbcUrl -Section $rT.database) 'filled in: merged, MySQL URL'
    Assert-Equal '' ([string]$rT.database.serviceName) 'the Oracle service name blanked'
    Assert-Equal ([string]$cfgT.database.javaExe) ([string]$rT.database.javaExe) 'an omitted key is inherited'
    Assert-Equal 'ORAT' ([string]$cfgT.database.serviceName) 'original untouched'
    # a statusApi entry counts as configured by its baseUrl (a queue of its own here - the WM entry is real now)
    $cfgS = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    $cfgS.statusApi.byQueue | Add-Member -NotePropertyName 'PCS.OTHER.QUEUE' -NotePropertyValue ([pscustomobject]@{ baseUrl = ''; environment = 'TS2' })
    Assert-True (-not (Test-QueueSectionOverride -Config $cfgS -Queue 'PCS.OTHER.QUEUE' -Section 'statusApi')) 'blank baseUrl = template'
    $cfgS.statusApi.byQueue.'PCS.OTHER.QUEUE'.baseUrl = 'https://ts2.example/ws'
    $rS = Resolve-HarnessConfigForQueue -Config $cfgS -Queue 'PCS.OTHER.QUEUE'
    Assert-Equal 'https://ts2.example/ws' ([string]$rS.statusApi.baseUrl) 'a filled-in status endpoint moves with the queue'
    Assert-Equal 'TS2' ([string]$rS.statusApi.environment)
    Assert-Equal ([string]$cfgS.statusApi.credentialTarget) ([string]$rS.statusApi.credentialTarget) 'the token target is inherited unless named'
    Assert-True ($null -eq $rS.statusApi.PSObject.Properties['protocol']) 'and so is the protocol (none named = soap)'
    Assert-Match (@(Get-QueueDbNotes -Config $cfgS -Queue 'PCS.OTHER.QUEUE') -join "`n") 'statusApi: PCS\.OTHER\.QUEUE -> https://ts2\.example/ws' 'and is announced'
    # Get-DbPassword follows the merged section: env var <credentialTarget>_PASSWORD first.
    $env:TMS_WM_DB_PASSWORD = 'from-env'
    try { Assert-Equal 'from-env' (Get-DbPassword -Config ([pscustomobject]@{ database = $r.loadDatabase })) 'a TMS_WM_DB login reads TMS_WM_DB_PASSWORD' } finally { Remove-Item Env:TMS_WM_DB_PASSWORD -ErrorAction SilentlyContinue }
    $env:TMS_DB_PASSWORD = 'pcs-env'
    try { Assert-Equal 'pcs-env' (Get-DbPassword -Config $cfgQ) 'the PCS login still reads TMS_DB_PASSWORD' } finally { Remove-Item Env:TMS_DB_PASSWORD -ErrorAction SilentlyContinue }
    # Get-ManifestQueues: distinct, first-seen order.
    $rows = @([pscustomobject]@{ Queue = 'B' }, [pscustomobject]@{ Queue = 'A' }, [pscustomobject]@{ Queue = 'B' }, [pscustomobject]@{ Queue = '' })
    Assert-Equal 'B;A' (@(Get-ManifestQueues -Rows $rows) -join ';')
}

It 'Verify-Ids checks each id in its queue''s database and Send-Payloads resolves the config once for the run''s queue' {
    $v = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Verify-Ids.ps1'))
    Assert-Match $v '\$queueById\[\$id\] = \$q' 'the manifest walk remembers each id''s queue'
    Assert-Match $v 'Test-QueueSectionOverride -Config \$cfg -Queue \$q -Section ''database''' 'the PCS-side groups split only when the message log itself moves'
    Assert-Match $v 'Test-QueueSectionOverride -Config \$cfg -Queue \$q -Section ''loadDatabase''' 'the TMS-side groups split only when the load side moves'
    Assert-Match $v 'Get-LoadDbShipmentPresence -Settings \$ld -ShipmentNumbers \$tIds -Config \$tcfg' 'the TMS side asks the queue''s own TMS'
    Assert-Match $v '\$qcfg = Resolve-HarnessConfigForQueue -Config \$cfg -Queue \$q' 'resolved per queue group'
    Assert-Match $v 'Invoke-DbCheckJava -Config \$qcfg -HarnessRoot \$PSScriptRoot -Ids \$ids -Password \$pw' 'DbCheck runs against the queue''s database'
    Assert-Match $v '\$pw = Get-DbPassword -Config \$qcfg' 'with that database''s own password chain'
    Assert-Match $v 'set jdbcJar to the engine''s JDBC driver' 'a configured queue database without its driver is a clear error'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t '\$runQueues = @\(Get-ManifestQueues -Rows \$manifestAll\)' 'the run''s queues'
    Assert-Match $t '\$cfg = \$resolved\[\$runQueues\[0\]\]' 'one queue: the resolved config replaces $cfg before any reader is built'
    Assert-Match $t 'One run can use one database set - generate a run per queue' 'mixed queues with differing databases are refused with the remedy'
    Assert-True ($t.IndexOf('$cfg = $resolved[$runQueues[0]]') -lt $t.IndexOf('New-LoadDbReaders -Config $cfg')) 'resolved before the readers'
    # A queue with its own TMS but no status API of its own is called out (run-20260930-170417: three WM pushes, HTTP 200, nothing moved).
    Assert-Match $t "Test-QueueSectionOverride -Config \`$cfg -Queue \`$runQueues\[0\] -Section 'loadDatabase'\) -and -not \(Test-QueueSectionOverride -Config \`$cfg -Queue \`$runQueues\[0\] -Section 'statusApi'\)" 'load side moved, status side did not'
    Assert-Match $t 'STATUS PUSHES WILL NOT WORK ON THIS QUEUE' 'said under the header, highlighted'
    Assert-Match $t 'pushed to a TMS that does not hold this load' 'and on every failed push'
    # ... and such a push is not attempted at all (runs 170417 / 171821: 3 x 120 s of polling for a 2xx into the void)
    # (since 2026-10-06 only for a case of a PUSHED family; since 2026-10-08 "needs a call" = off the family's landing status - PLANNED for SSM, OPEN for WRS / WMS - Test-RowNeedsCall)
    Assert-Match $t "if \(\`$script:statusApiMismatch -and \(Test-RowNeedsCall \`$row\)\) \{" 'fail fast for every status that needs a call'
    Assert-Match $t "StatusReached = 'NOT PUSHED'; Ok = \`$false" 'recorded as NOT PUSHED, failed, with the load id'
    Assert-True ($t.IndexOf("StatusReached = 'NOT PUSHED'") -lt $t.IndexOf('$sres = Set-ShipmentStatus -ShipmentNumber $ship -TargetStatus $required')) 'decided before the call'
    Assert-True ($t.IndexOf('$cfg = $resolved[$runQueues[0]]') -lt $t.IndexOf('Get-StatusApiSettings -Config $cfg')) 'and before the status settings'
    $lib = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Harness.Common.ps1'))
    Assert-Match $lib '\$url = Get-DbJdbcUrl -Section \$db\s+\$cp  = @\(\$jar, \$classDir\)' 'DbCheck''s URL comes from the engine-aware builder'
    Assert-True ($lib -notmatch 'jdbc:oracle:thin:@//\$\(\$db\.host\)') 'no hard-coded Oracle URL left on the DbCheck path'
}

# ---------------------------------------------------------------- manual steps have a STAGE; the stop before the push (owner, 2026-10-30)
It 'Get-ManualSteps knows two stages - beforeStatusPush (the stop after the setup messages, loads PLANNED) and afterStatusPush (the Send MODIFY gate) - and the shipped PDRY step sits BEFORE the push' {
    # Owner, 2026-10-30: "pdry changes can only be done in planned status
    # and hence we need to wait after setup messages".
    $cfgMs = [pscustomobject]@{ manualSteps = [pscustomobject]@{
        beforeStatusPush = @([pscustomobject]@{ match = '*PDRY*'; step = 'carrier SCDS, service P-DRY' })
        afterStatusPush  = @([pscustomobject]@{ match = 'S01*'; step = 'after the push' }) } }
    $cases = @(
        [pscustomobject]@{ ScenarioId = 'S01_NON_ALC'; Name = 'Non Alc'; TestCaseId = 'S01_NON_ALC@PLANNED'; LegacyShipNum = '95000001'; SystemLoadId = '111' },
        [pscustomobject]@{ ScenarioId = 'S23_PDRY_SWAP_PDCN_DRY_REFER'; Name = 'PDRY Swap'; TestCaseId = 'S23_PDRY_SWAP_PDCN_DRY_REFER@TENDERED'; LegacyShipNum = '95000002'; SystemLoadId = ''; Service = 'P-DRY' })
    $all = @(Get-ManualSteps -Config $cfgMs -Cases $cases)
    Assert-Equal 2 $all.Count 'no -Stage = every stage (for "does this case need a manual step at all")'
    Assert-Equal 'beforeStatusPush;afterStatusPush' (($all | ForEach-Object { $_.Stage }) -join ';') 'in run order, each record naming its stage'
    $before = @(Get-ManualSteps -Config $cfgMs -Cases $cases -Stage 'beforeStatusPush')
    Assert-Equal 1 $before.Count; Assert-Equal '*PDRY*' $before[0].Match; Assert-Equal '95000002' ([string]$before[0].Cases[0].LegacyShipNum)
    $after = @(Get-ManualSteps -Config $cfgMs -Cases $cases -Stage 'afterStatusPush')
    Assert-Equal 1 $after.Count; Assert-Equal 'S01*' $after[0].Match
    Assert-Throws { Get-ManualSteps -Config $cfgMs -Cases $cases -Stage 'duringLunch' } 'must be one of'
    # The banner heads itself by stage; -Title overrides.
    $lb = @(Format-ManualStepBanner -Steps $before)
    Assert-Match $lb[1] 'MANUAL STEP BEFORE THE STATUS PUSH' 'the pre-push stop says so'
    Assert-Match $lb[1] 'PLANNED' 'and why it is now'
    $la = @(Format-ManualStepBanner -Steps $after)
    Assert-Match $la[1] 'MANUAL STEP BEFORE SEND MODIFY' 'the gate as before'
    Assert-Match (@(Format-ManualStepBanner -Steps $all))[1] 'MANUAL STEP BEFORE SEND MODIFY' 'mixed stages read as the gate'
    Assert-Equal '!!  CUSTOM' (@(Format-ManualStepBanner -Steps $before -Title '!!  CUSTOM'))[1]
    # Legacy: a Stage-less step record (older callers) still gets the gate heading.
    Assert-Match (@(Format-ManualStepBanner -Steps @([pscustomobject]@{ Match = 'x'; Step = 's'; Cases = @() })))[1] 'BEFORE SEND MODIFY'
    # The shipped config: the PDRY step is BEFORE the push now, nothing after; a PDRY row still counts as needing a manual step (performance eligibility).
    $shipped = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $sb = @(Get-ManualSteps -Config $shipped -Cases @($cases[1]) -Stage 'beforeStatusPush')
    Assert-Equal 1 $sb.Count 'config.json: the PDRY step is at the stop before the push'
    Assert-Match $sb[0].Step '(?i)carrier SCDS.*service id P-DRY.*equipment type 1BVDP'
    Assert-Equal 0 @(Get-ManualSteps -Config $shipped -Cases @($cases[1]) -Stage 'afterStatusPush').Count 'and no longer at the Send MODIFY gate'
    Assert-Equal 1 @(Get-ManualSteps -Config $shipped -Cases @($cases[1])).Count 'still a manual-step case overall'
    Assert-True ([bool]$shipped.prePushCheck.enabled) 'config.json: the stop before the push is on'
}

It 'a manual step can be picked by the SERVICE the ADD record carries: Get-RecordServiceToken reads bytes 221-230, Get-ManualStepCases puts it on each case, and the shipped steps name carrier / service / equipment per load (owner, 2026-10-30)' {
    # Owner, after run-20261030-190459: "please also include R-dry test
    # cases - and also mention what to change to MATU, P-REEFER, 1LARP;
    # SCDS, P-DRY, 1BVDP; UP, R-DRY, SLDR".
    $shipped = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    # A record with the equipment type at 216-220 and the service at 221-230, like a real one.
    function New-Rec([string]$eq, [string]$svc) { return ('x' * 215) + $eq.PadRight(5) + $svc.PadRight(10) + ('y' * 10) }
    function New-Msg([string]$rec) { return "<PCSHeader><Action>ADD   </Action></PCSHeader><Data>$rec</Data>" }
    Assert-Equal 'P-REEFER' (Get-RecordServiceToken -PayloadText (New-Msg (New-Rec '1BVRP' 'P-REEFER')) -Config $shipped)
    Assert-Equal 'P-DRY' (Get-RecordServiceToken -PayloadText (New-Msg (New-Rec '1BVDP' 'P-DRY')))  'default offsets without config'
    Assert-Equal 'R-DRY' (Get-RecordServiceToken -PayloadText (New-Msg (New-Rec '1FCDR' 'R-DRY')) -Config $shipped)
    Assert-Equal '' (Get-RecordServiceToken -PayloadText '<RMRLoadDetails RMRKey="800001"/>' -Config $shipped) 'no <Data> record (a WMS message) = unknown, never a throw'
    Assert-Equal '' (Get-RecordServiceToken -PayloadText (New-Msg 'short') -Config $shipped) 'too short = unknown'
    Assert-Equal 'Z' (Get-RecordServiceToken -PayloadText (New-Msg 'abcZ') -Config ([pscustomobject]@{ manualSteps = [pscustomobject]@{ recordService = [pscustomobject]@{ offset = 4; length = 1 } } })) 'the offsets come from config'
    # Cases from a run folder: the token comes off each ADD's file.
    $runDir = Join-Path $TestTmp 'manual-cases'
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $runDir 'a_ADD.xml'), (New-Msg (New-Rec '1BVRP' 'P-REEFER')))
    [System.IO.File]::WriteAllText((Join-Path $runDir 'b_ADD.xml'), (New-Msg (New-Rec '1BVDP' 'P-DRY')))
    [System.IO.File]::WriteAllText((Join-Path $runDir 'c_ADD.xml'), (New-Msg (New-Rec '1FCDR' 'R-DRY')))
    $rows = @(
        [pscustomobject]@{ ScenarioId = 'S22_PDRY_SWAP_PDCN_REFER_DRY'; Name = 'PDRY Swap PDCN(Refer>>DRY)'; TestCaseId = 'S22_PDRY_SWAP_PDCN_REFER_DRY@TENDERED'; LegacyShipNum = '95010122'; Status = 'TENDERED'; QueueLabel = 'WM'; MsgType = 'ADD'; File = 'a_ADD.xml' },
        [pscustomobject]@{ ScenarioId = 'S23_PDRY_SWAP_PDCN_DRY_REFER'; Name = 'PDRY Swap PDCN(DRY>>Refer)'; TestCaseId = 'S23_PDRY_SWAP_PDCN_DRY_REFER@TENDERED'; LegacyShipNum = '95010123'; Status = 'TENDERED'; QueueLabel = 'WM'; MsgType = 'ADD'; File = 'b_ADD.xml' },
        [pscustomobject]@{ ScenarioId = 'S18_RDRY_PICK_DELIVERY_CHANGE'; Name = 'RDRY Pick Delivery Change'; TestCaseId = 'S18_RDRY_PICK_DELIVERY_CHANGE@TENDERED'; LegacyShipNum = '95010118'; Status = 'TENDERED'; QueueLabel = 'WM'; MsgType = 'ADD'; File = 'c_ADD.xml' },
        [pscustomobject]@{ ScenarioId = 'S01_NON_ALC'; Name = 'Non Alc'; TestCaseId = ''; LegacyShipNum = '95010042'; Status = 'PLANNED'; QueueLabel = 'WM'; MsgType = 'ADD'; File = 'missing_ADD.xml' })
    $cases = @(Get-ManualStepCases -Rows $rows -RunDir $runDir -Config $shipped -LoadIds @{ '95010122' = '23760389' })
    Assert-Equal 4 $cases.Count
    Assert-Equal 'P-REEFER;P-DRY;R-DRY;' (($cases | ForEach-Object { $_.Service }) -join ';') 'the service token per case; a missing file reads blank'
    Assert-Equal '23760389' $cases[0].SystemLoadId 'load ids from the caller (status-results / the check list)'
    Assert-Equal 'S01_NON_ALC@PLANNED' $cases[3].TestCaseId 'a blank TestCaseId is derived'
    # The shipped steps: one per combination, each load gets exactly its own.
    $steps = @(Get-ManualSteps -Config $shipped -Cases $cases -Stage 'beforeStatusPush')
    Assert-Equal 3 $steps.Count 'reefer PDRY, dry PDRY, RDRY'
    $byShip = @{}
    foreach ($st in $steps) { foreach ($c in $st.Cases) { $byShip[[string]$c.LegacyShipNum] = [string]$st.Step } }
    Assert-Equal 3 $byShip.Count 'the S01 case gets none'
    Assert-Match $byShip['95010122'] 'CARRIER MATU, SERVICE ID P-REEFER, EQUIPMENT TYPE 1LARP' 'the reefer PDRY load'
    Assert-Match $byShip['95010123'] 'CARRIER SCDS, SERVICE ID P-DRY, EQUIPMENT TYPE 1BVDP' 'the dry PDRY load'
    Assert-Match $byShip['95010118'] 'CARRIER UP, SERVICE ID R-DRY, EQUIPMENT TYPE SLDR' 'the RDRY load'
    Assert-Equal 'P-REEFER;P-DRY;R-DRY' (($steps | ForEach-Object { $_.Service }) -join ';') 'each record names the service it matched'
    # An entry with a service never matches a case whose token is unknown; an entry without one still matches by name alone.
    $unknown = [pscustomobject]@{ ScenarioId = 'S22_PDRY_X'; Name = 'PDRY'; TestCaseId = 'S22_PDRY_X@TENDERED'; LegacyShipNum = '1'; SystemLoadId = ''; Service = '' }
    Assert-Equal 0 @(Get-ManualSteps -Config $shipped -Cases @($unknown) -Stage 'beforeStatusPush').Count 'no token, no service-bound step'
    $plain = [pscustomobject]@{ manualSteps = [pscustomobject]@{ beforeStatusPush = @([pscustomobject]@{ match = '*PDRY*'; step = 'anything' }) } }
    Assert-Equal 1 @(Get-ManualSteps -Config $plain -Cases @($unknown) -Stage 'beforeStatusPush').Count 'name-only entries are as before'
    # The banner shows each load's record service next to its ids.
    $lines = @(Format-ManualStepBanner -Steps $steps)
    Assert-Match ($lines -join "`n") 'S22_PDRY_SWAP_PDCN_REFER_DRY@TENDERED\s+ship 95010122\s+load 23760389\s+\(record service P-REEFER\)'
    Assert-Match ($lines -join "`n") 'SET CARRIER UP, SERVICE ID R-DRY, EQUIPMENT TYPE SLDR'
    # Send-Payloads and the UI build their cases through the same lib function.
    $sp = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $sp 'return @\(Get-ManualStepCases -Rows \$Rows -RunDir \$dir -Config \$cfg -LoadIds \$loadIds\)' 'Send-Payloads'
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $ui '\$cases = @\(Get-ManualStepCases -Rows @\(Import-Csv -Path \$manifestPath \| Where-Object \{ \[string\]\$_\.MsgType -eq ''ADD'' \}\) -RunDir \$dir -Config \$cfg -LoadIds \$loadIds\)' 'the UI'
}

It 'Test-PrePushCheckWanted: a regression run stops before the push when a setup message went out or a pre-push manual step applies - never a single test, never when switched off' {
    $on = [pscustomobject]@{ prePushCheck = [pscustomobject]@{ enabled = $true } }
    Assert-True (Test-PrePushCheckWanted -Config $on -IsSingleTest $false -HasSetupMessages $true -HasManualSteps $false) 'setup messages (the DD rows)'
    Assert-True (Test-PrePushCheckWanted -Config $on -IsSingleTest $false -HasSetupMessages $false -HasManualSteps $true) 'a PDRY case'
    Assert-True (Test-PrePushCheckWanted -Config $on -IsSingleTest $false -HasSetupMessages $true -HasManualSteps $true) 'both'
    Assert-True (-not (Test-PrePushCheckWanted -Config $on -IsSingleTest $false -HasSetupMessages $false -HasManualSteps $false)) 'nothing to check = straight to the push'
    Assert-True (-not (Test-PrePushCheckWanted -Config $on -IsSingleTest $true -HasSetupMessages $true -HasManualSteps $true)) 'a single test never stops (owner: "in regression testing")'
    $off = [pscustomobject]@{ prePushCheck = [pscustomobject]@{ enabled = $false } }
    Assert-True (-not (Test-PrePushCheckWanted -Config $off -IsSingleTest $false -HasSetupMessages $true -HasManualSteps $true)) 'enabled false switches it off'
    Assert-True (Test-PrePushCheckWanted -Config ([pscustomobject]@{ mq = 1 }) -IsSingleTest $false -HasSetupMessages $true) 'no block = on'
}

It 'Get-RemainingSettleSeconds waits only what is left of a settle since the last message; Get-LastSentUtcFromRunlog finds that moment in the run log' {
    $now = [datetime]::new(2026, 10, 30, 17, 0, 0, [System.DateTimeKind]::Utc)
    Assert-Equal 240 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc ([datetime]::MinValue) -NowUtc $now) 'no moment known = the whole wait'
    Assert-Equal 240 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now -NowUtc $now) 'sent just now = the whole wait'
    Assert-Equal 140 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now.AddSeconds(-100) -NowUtc $now) '100 s ago = 140 s left'
    Assert-Equal 0 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now.AddSeconds(-300) -NowUtc $now) 'long past = nothing'
    Assert-Equal 0 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now.AddSeconds(-240) -NowUtc $now) 'exactly = nothing'
    Assert-Equal 0 (Get-RemainingSettleSeconds -SettleSeconds 0 -LastSentUtc $now -NowUtc $now) 'no wait = nothing'
    Assert-Equal 240 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now.AddSeconds(60) -NowUtc $now) 'a clock in the future = the whole wait, never negative'
    Assert-Equal 101 (Get-RemainingSettleSeconds -SettleSeconds 240 -LastSentUtc $now.AddSeconds(-139.5) -NowUtc $now) 'rounded up (100.5 -> 101), never under'
    $rows = @(
        [pscustomobject]@{ TimestampUtc = '2026-10-30T16:49:13Z'; ScenarioId = 'S01'; MsgType = 'ADD';    Queue = 'Q'; LegacyShipNum = '1'; Status = 'OK' },
        [pscustomobject]@{ TimestampUtc = '2026-10-30T16:55:42Z'; ScenarioId = 'S28'; MsgType = 'MODIFY'; Queue = 'Q'; LegacyShipNum = '2'; Status = 'OK' },
        [pscustomobject]@{ TimestampUtc = '2026-10-30T16:58:00Z'; ScenarioId = 'S28'; MsgType = 'MODIFY'; Queue = 'Q'; LegacyShipNum = '3'; Status = 'FAIL' },
        [pscustomobject]@{ TimestampUtc = '2026-10-30T17:30:00Z'; ScenarioId = 'S01'; MsgType = 'MODIFY'; Queue = 'Q'; LegacyShipNum = '1'; Status = 'OK' })
    $keys = @{ 'S01|ADD|Q|1' = $true; 'S28|MODIFY|Q|2' = $true; 'S28|MODIFY|Q|3' = $true }
    $last = Get-LastSentUtcFromRunlog -RunlogRows $rows -Keys $keys
    Assert-Equal ([datetime]::new(2026, 10, 30, 16, 55, 42, [System.DateTimeKind]::Utc)) $last 'the latest OK row among the keys - the FAIL and the MODIFY-phase row do not count'
    Assert-Equal ([System.DateTimeKind]::Utc) $last.Kind 'read as UTC'
    Assert-Equal ([datetime]::MinValue) (Get-LastSentUtcFromRunlog -RunlogRows $rows -Keys @{ 'S99|ADD|Q|9' = $true }) 'no match = MinValue (the whole wait)'
    Assert-Equal ([datetime]::MinValue) (Get-LastSentUtcFromRunlog -RunlogRows @() -Keys $keys) 'no rows = MinValue'
}

It 'Format-PrePushCheckLines lists each case with ship id, load id, the status TMS holds, stops / legs, setup sent and the manual step, then the counts by status; the CSV columns are fixed' {
    Assert-Equal 'TimestampUtc,RunId,ScenarioId,TestCaseId,Status,QueueLabel,LegacyShipNum,SystemLoadId,StatusNow,Stops,Legs,SetupSent,ManualStep,Note' ($HarnessPrePushCheckColumns -join ',')
    Assert-Equal 'check-before-push.csv' (Split-Path (Get-PrePushCheckPath -RunDir 'C:\x\run-1') -Leaf)
    $rows = @(
        [pscustomobject]@{ TestCaseId = 'S28_DD_ALCHOHOL_CHANGE@TENDERED'; LegacyShipNum = '95009992'; SystemLoadId = '23760139'; StatusNow = 'OPEN'; Status = 'TENDERED'; Stops = '3'; Legs = '2'; SetupSent = 'True'; ManualStep = ''; Note = '' },
        [pscustomobject]@{ TestCaseId = 'S17_PDRY_PICK_DELIVERY_CHANGE@TENDERED'; LegacyShipNum = '95009982'; SystemLoadId = ''; StatusNow = 'PLANNED'; Status = 'TENDERED'; Stops = '2'; Legs = '1'; SetupSent = 'False'; ManualStep = 'carrier SCDS'; Note = 'facts: boom' },
        [pscustomobject]@{ TestCaseId = 'S01_NON_ALC@PLANNED'; LegacyShipNum = '95009907'; SystemLoadId = '23760122'; StatusNow = 'PLANNED'; Status = 'PLANNED'; Stops = ''; Legs = ''; SetupSent = 'False'; ManualStep = ''; Note = '' })
    $lines = @(Format-PrePushCheckLines -Rows $rows)
    Assert-Equal 4 $lines.Count 'three cases and the counts'
    Assert-Match $lines[0] 'S28_DD_ALCHOHOL_CHANGE@TENDERED\s+ship 95009992\s+load 23760139\s+now OPEN\s+wants TENDERED\s+setup sent; stops 3 legs 2'
    Assert-Match $lines[1] 'ship 95009982\s+load \?\s+now PLANNED\s+wants TENDERED\s+stops 2 legs 1; MANUAL: carrier SCDS; facts: boom' 'an unknown load id reads ?, the manual step and the note ride along'
    Assert-Match $lines[2] 'S01_NON_ALC@PLANNED\s+ship 95009907\s+load 23760122\s+now PLANNED\s+wants PLANNED$' 'no stops / legs, no extras'
    Assert-Equal '  now: 1 at OPEN, 2 at PLANNED' $lines[3]
    Assert-Equal 0 @(Format-PrePushCheckLines -Rows @()).Count
}