# Publish-RunReport + the raw OpenXML writer (lib/Xlsx.Common.ps1).
# No Excel anywhere: workbooks are verified structurally through
# System.IO.Compression + [xml], so this file passes on the Mac too.

. (Join-Path $RepoRoot 'lib/Xlsx.Common.ps1')
Add-Type -AssemblyName System.IO.Compression.FileSystem

$pub = Join-Path $RepoRoot 'Publish-RunReport.ps1'
$script:OutRootA = Join-Path $TestTmp 'out'
$script:RunA = Join-Path $script:OutRootA 'run-A'
$repDir = Join-Path $TestTmp 'reports'

function Read-XlsxEntry {
    param([string]$Path, [string]$EntryName)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $entry = $zip.GetEntry($EntryName)
        if ($null -eq $entry) { throw "entry $EntryName missing from $Path" }
        $sr = New-Object System.IO.StreamReader($entry.Open())
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $zip.Dispose() }
}

function Get-SheetCellTexts {
    # inline-string cell values of one worksheet, in document order
    param([string]$Path, [string]$EntryName)
    $xml = [xml](Read-XlsxEntry -Path $Path -EntryName $EntryName)
    $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $ns.AddNamespace('m', 'http://schemas.openxmlformats.org/spreadsheetml/2006/main')
    return @($xml.SelectNodes('//m:is/m:t', $ns) | ForEach-Object { $_.InnerText })
}

It 'column names: 1=A, 26=Z, 27=AA, 703=AAA' {
    Assert-Equal 'A' (Get-XlsxColumnName -Index 1)
    Assert-Equal 'Z' (Get-XlsxColumnName -Index 26)
    Assert-Equal 'AA' (Get-XlsxColumnName -Index 27)
    Assert-Equal 'AAA' (Get-XlsxColumnName -Index 703)
}

It 'sheet names are sanitised: bad chars replaced, 31-char cap, never empty' {
    Assert-Equal 'a_b_c' (Get-XlsxSafeSheetName -Name 'a[b]c')
    Assert-Equal 31 (Get-XlsxSafeSheetName -Name ('x' * 40)).Length
    Assert-Equal 'Sheet' (Get-XlsxSafeSheetName -Name '  ')
}

$wbPath = Join-Path $TestTmp 'unit.xlsx'
It 'New-XlsxWorkbook writes a zip with every required OpenXML part' {
    $null = New-XlsxWorkbook -Path $wbPath -Sheets @(
        @{ Name = 'One'; Header = @('H1', 'H2'); Rows = @(, @('a', 1)) }
        @{ Name = 'Two'; Header = @('X');        Rows = @() }
    )
    $zip = [System.IO.Compression.ZipFile]::OpenRead($wbPath)
    try { $names = @($zip.Entries | ForEach-Object { $_.FullName }) } finally { $zip.Dispose() }
    foreach ($want in @('[Content_Types].xml', '_rels/.rels', 'xl/workbook.xml',
                        'xl/_rels/workbook.xml.rels', 'xl/styles.xml',
                        'xl/worksheets/sheet1.xml', 'xl/worksheets/sheet2.xml')) {
        Assert-True ($names -contains $want) "missing $want"
    }
    Assert-True (-not (Test-Path ($wbPath + '.tmp'))) 'no .tmp left behind'
}

It 'every workbook part is well-formed XML and the sheet names land in workbook.xml' {
    foreach ($e in @('[Content_Types].xml', 'xl/workbook.xml', 'xl/styles.xml', 'xl/worksheets/sheet1.xml')) {
        $null = [xml](Read-XlsxEntry -Path $wbPath -EntryName $e)   # throws if malformed
    }
    $wb = [string](Read-XlsxEntry -Path $wbPath -EntryName 'xl/workbook.xml')
    Assert-Match $wb 'name="One"'
    Assert-Match $wb 'name="Two"'
}

It 'strings are inline and escaped; space runs survive; numbers are numeric cells' {
    $p = Join-Path $TestTmp 'escape.xlsx'
    $tricky = 'a &  <b>   c'    # & < > plus double/triple spaces
    $null = New-XlsxWorkbook -Path $p -Sheets @(@{ Name = 'S'; Header = @('H'); Rows = @(, @($tricky, 42)) })
    $texts = @(Get-SheetCellTexts -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-True ($texts -contains $tricky) 'tricky string round-trips through the XML parser'
    $raw = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $raw 'xml:space="preserve"'
    Assert-Match $raw '<c r="B2"><v>42</v></c>'
}

It 'a CRLF inside a cell survives instead of being normalised to a bare LF' {
    # XML parsers silently turn a literal CRLF in element text into LF. A
    # verbatim fault body is the one thing this pipeline promises not to
    # alter, so the writer encodes CR as a character reference.
    $p = Join-Path $TestTmp 'crlf.xlsx'
    $multi = "line one`r`nline two"
    $null = New-XlsxWorkbook -Path $p -Sheets @(@{ Name = 'S'; Header = @('H'); Rows = @(, @($multi)) })
    $raw = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $raw '&#13;' 'CR is encoded, not written raw'
    Assert-True (@(Get-SheetCellTexts -Path $p -EntryName 'xl/worksheets/sheet1.xml') -contains $multi) 'CRLF round-trips exactly'
}

It 'the PS comma trap is defused: @(, @(row1), @(row2)) still renders row1 as cells' {
    # Unary comma binds before the list comma, so the first element arrives
    # WRAPPED in a one-element array. The writer must unwrap it, not render
    # three cells as one string (found via real-Excel COM validation 2026-08-28).
    $p = Join-Path $TestTmp 'commatrap.xlsx'
    $null = New-XlsxWorkbook -Path $p -Sheets @(
        @{ Name = 'S'; Header = @('A', 'B', 'C'); Rows = @(, @(1, 'x', 'y'), @(2, 'p', 'q')) }
    )
    $raw = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $raw '<c r="A2"><v>1</v></c>' 'first row cell A2 is numeric, not a collapsed string'
    Assert-Match $raw '<c r="C2"' 'first row has a C2 cell'
}

It 'named styles map onto the stylesheet, and an unknown one fails at build time' {
    # Fill indices 0 and 1 are reserved by Excel (none, gray125), so a real
    # colour must start at 2. If these drift apart every colour lands one
    # slot off and the workbook silently mis-paints.
    Assert-Equal 0 (Get-XlsxStyleId -Style 'default')
    Assert-Equal 1 (Get-XlsxStyleId -Style 'header')
    Assert-Equal 2 (Get-XlsxStyleId -Style 'pass')
    Assert-Equal 3 (Get-XlsxStyleId -Style 'fail')
    Assert-Equal 2 (Get-XlsxStyleId -Style 'PASS') 'style names are case-insensitive'
    Assert-Throws { Get-XlsxStyleId -Style 'chartreuse' } 'unknown cell style'
    Assert-Throws { New-XlsxCell -Value 'x' -Style 'chartreuse' } 'unknown cell style'

    $p = Join-Path $TestTmp 'styled.xlsx'
    $null = New-XlsxWorkbook -Path $p -Sheets @(
        @{ Name = 'S'; Header = @('A', 'B'); Rows = @(, @((New-XlsxCell -Value 'OK' -Style 'pass'),
                                                          (New-XlsxCell -Value 'BAD' -Style 'fail'))) }
    )
    $raw = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $raw '<c r="A2" s="2" t="inlineStr">' 'pass cell carries style 2'
    Assert-Match $raw '<c r="B2" s="3" t="inlineStr">' 'fail cell carries style 3'
    # The stylesheet must actually define those xf entries, or Excel repairs.
    $styles = [xml](Read-XlsxEntry -Path $p -EntryName 'xl/styles.xml')
    $sns = New-Object System.Xml.XmlNamespaceManager($styles.NameTable)
    $sns.AddNamespace('m', 'http://schemas.openxmlformats.org/spreadsheetml/2006/main')
    Assert-True (@($styles.SelectNodes('//m:cellXfs/m:xf', $sns)).Count -ge 5) 'five cellXfs defined'
    Assert-True (@($styles.SelectNodes('//m:fills/m:fill', $sns)).Count -ge 5) 'five fills defined'
    # A styled value still round-trips as its value, not the hashtable.
    Assert-True (@(Get-SheetCellTexts -Path $p -EntryName 'xl/worksheets/sheet1.xml') -contains 'OK') 'styled cell keeps its text'
}

It 'a styled cell measures its value for column width, not the hashtable' {
    $p = Join-Path $TestTmp 'width.xlsx'
    $long = 'x' * 40
    $null = New-XlsxWorkbook -Path $p -Sheets @(
        @{ Name = 'S'; Header = @('A'); Rows = @(, @((New-XlsxCell -Value $long -Style 'pass'))) }
    )
    $raw = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $raw 'width="42"' 'width came from the 40-char value plus padding'
}

It 'AutoFilter is opt-in and lands AFTER sheetData, where the schema requires it' {
    $p = Join-Path $TestTmp 'filter.xlsx'
    $null = New-XlsxWorkbook -Path $p -Sheets @(
        @{ Name = 'On';  Header = @('A', 'B'); Rows = @(, @(1, 2)); AutoFilter = $true }
        @{ Name = 'Off'; Header = @('A', 'B'); Rows = @(, @(1, 2)) }
    )
    $on = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet1.xml')
    Assert-Match $on '</sheetData><autoFilter ref="A1:B2"/>' 'filter spans the header and data, after sheetData'
    $off = [string](Read-XlsxEntry -Path $p -EntryName 'xl/worksheets/sheet2.xml')
    Assert-True ($off.IndexOf('autoFilter') -lt 0) 'no filter unless asked for'
    $null = [xml]$on   # still well-formed
}

It 'duplicate sheet names after sanitising throw' {
    Assert-Throws {
        New-XlsxWorkbook -Path (Join-Path $TestTmp 'dup.xlsx') -Sheets @(
            @{ Name = 'a[1]'; Header = @('H'); Rows = @() }
            @{ Name = 'a_1_'; Header = @('H'); Rows = @() }
        )
    } 'duplicate sheet name'
}

# ---- Publish-RunReport against the shared run-A ---------------------------
It 'publishes a timestamped workbook and a per-case journal for run-A' {
    & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-A' -ReportDir $repDir 6>$null
    $books = @(Get-ChildItem -Path $repDir -Filter 'report-run-A-*.xlsx')
    Assert-Equal 1 $books.Count 'one workbook'
    $journal = Join-Path $script:RunA 'report-journal.jsonl'
    Assert-True (Test-Path $journal) 'journal written'
    $caseLines = @([System.IO.File]::ReadAllLines($journal) | Where-Object { $_ -match '"Type":"case"' })
    $m = Get-RunManifest $script:RunA
    Assert-Equal $m.Count $caseLines.Count 'one journal line per manifest message'
    # Sheet order is Summary, Results, Errors, Messages, Comparison,
    # Verification - Messages is sheet4.
    $texts = @(Get-SheetCellTexts -Path $books[0].FullName -EntryName 'xl/worksheets/sheet4.xml')
    foreach ($row in $m) { Assert-True ($texts -contains [string]$row.LegacyShipNum) "ship $($row.LegacyShipNum) on Messages sheet" }
    $wb = [string](Read-XlsxEntry -Path $books[0].FullName -EntryName 'xl/workbook.xml')
    foreach ($n in @('Summary', 'Results', 'Errors', 'Messages', 'Verification')) {
        Assert-Match $wb ('name="{0}"' -f $n) "$n sheet present"
    }
    # run-A is WM-only, so there is no LA side to compare against. The sheet
    # is omitted rather than shipped as a page of blank LA columns, which
    # would read as missing data instead of "not applicable".
    Assert-True ($wb -notmatch 'name="Comparison"') 'no Comparison sheet for a single-sided run'
}

It 'a BOTH-sided run does get the LA-vs-WM Comparison sheet' {
    $runB = Join-Path $script:OutRootA 'run-cmp'
    New-Item -ItemType Directory -Force -Path $runB | Out-Null
    Set-Content -Encoding ASCII -Path (Join-Path $runB 'manifest.csv') -Value @(
        'RunId,Seq,ScenarioId,TestCaseId,Status,Name,Description,Queue,QueueLabel,MsgType,LegacyShipNum,File,AppliedFields,DelayAfterSeconds,ExpectedStatus,ActionSequence',
        'run-cmp,1,S1,S1@TENDERED,TENDERED,n,d,PCS.LA.I2.PAYLOAD,LA,ADD,10000001,001.xml,,0,,ADD;MODIFY',
        'run-cmp,2,S1,S1@TENDERED,TENDERED,n,d,PCS.WM.I2.PAYLOAD,WM,ADD,10000002,002.xml,,0,,ADD;MODIFY')
    & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-cmp' -ReportDir $repDir 6>$null
    $book = @(Get-ChildItem -Path $repDir -Filter 'report-run-cmp-*.xlsx')[0]
    $wb = [string](Read-XlsxEntry -Path $book.FullName -EntryName 'xl/workbook.xml')
    Assert-Match $wb 'name="Comparison"' 'two sides in the run means the comparison is meaningful again'
}

It '-FromJournal rebuilds the workbook without touching run artifacts' {
    Get-ChildItem -Path $repDir -Filter 'report-run-A-*.xlsx' | Remove-Item -Force
    # prove it reads ONLY the journal: hide the manifest during the rebuild
    $mPath = Join-Path $script:RunA 'manifest.csv'
    Rename-Item -Path $mPath -NewName 'manifest.csv.hidden'
    try {
        & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-A' -ReportDir $repDir -FromJournal 6>$null
    } finally {
        Rename-Item -Path (Join-Path $script:RunA 'manifest.csv.hidden') -NewName 'manifest.csv'
    }
    Assert-Equal 1 @(Get-ChildItem -Path $repDir -Filter 'report-run-A-*.xlsx').Count 'workbook rebuilt from journal alone'
}

It 'a truncated journal still yields a workbook with the surviving cases (case-90 rule)' {
    $journal = Join-Path $script:RunA 'report-journal.jsonl'
    $backup = [System.IO.File]::ReadAllText($journal)
    $lines = @([System.IO.File]::ReadAllLines($journal))
    try {
        # keep meta + first 3 cases, then a torn half-written line
        $keep = @($lines | Select-Object -First 4) + ',{"Type":"case","Seq":99'
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($journal, (($keep -join "`n") + "`n"), $utf8)
        Get-ChildItem -Path $repDir -Filter 'report-run-A-*.xlsx' | Remove-Item -Force
        & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-A' -ReportDir $repDir -FromJournal 6>$null
        $book = @(Get-ChildItem -Path $repDir -Filter 'report-run-A-*.xlsx')[0]
        # Messages is sheet4 - one row per surviving journal case.
        $xml = [xml](Read-XlsxEntry -Path $book.FullName -EntryName 'xl/worksheets/sheet4.xml')
        $ns = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
        $ns.AddNamespace('m', 'http://schemas.openxmlformats.org/spreadsheetml/2006/main')
        $rows = @($xml.SelectNodes('//m:row', $ns))
        Assert-Equal 4 $rows.Count 'header + the 3 surviving cases; torn line skipped, not fatal'
    } finally {
        [System.IO.File]::WriteAllText($journal, $backup, (New-Object System.Text.UTF8Encoding($false)))
    }
}

# ---- Results / Errors / Summary against a purpose-built failing run --------
# A hand-written run so the failure modes are exact: one scenario that sends
# clean, one whose MODIFY fails with a long verbatim fault, one status push.
$script:RunF = Join-Path $script:OutRootA 'run-F'
$script:Fault = 'MQJE001: Completion Code ''2'', Reason ''2085''.' + [Environment]::NewLine +
                '<soapenv:Fault><faultcode>soapenv:Server.userException</faultcode>' +
                '<faultstring>java.lang.RuntimeException: plan 23354896 not open</faultstring></soapenv:Fault>' +
                ' ...trailing detail that must survive: ' + ('z' * 400)

It 'Results rolls messages up per test case and Errors keeps fault text verbatim' {
    New-Item -ItemType Directory -Force -Path $script:RunF | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    Set-Content -Encoding ASCII -Path (Join-Path $script:RunF 'manifest.csv') -Value @(
        'RunId,Seq,ScenarioId,TestCaseId,Status,Name,Description,Queue,QueueLabel,MsgType,LegacyShipNum,File,AppliedFields,DelayAfterSeconds,ExpectedStatus,ActionSequence',
        'run-F,1,S1,S1@TENDERED,TENDERED,Good case,d,PCS.WM.I2.PAYLOAD,WM,ADD,10000001,001.xml,,0,,ADD;MODIFY',
        'run-F,2,S1,S1@TENDERED,TENDERED,Good case,d,PCS.WM.I2.PAYLOAD,WM,MODIFY,10000001,002.xml,,0,,ADD;MODIFY',
        'run-F,3,S2,S2@OPEN,OPEN,Bad case,d,PCS.WM.I2.PAYLOAD,WM,ADD,10000002,003.xml,,0,,ADD;MODIFY',
        'run-F,4,S2,S2@OPEN,OPEN,Bad case,d,PCS.WM.I2.PAYLOAD,WM,MODIFY,10000002,004.xml,,0,,ADD;MODIFY',
        # A MODIFY-only case (the never-added shape, S26 in the registry).
        'run-F,5,S3,S3@PLANNED,PLANNED,Modify only,d,PCS.WM.I2.PAYLOAD,WM,MODIFY,10000003,005.xml,,0,,MODIFY')
    $log = @('TimestampUtc,RunId,ScenarioId,MsgType,Queue,LegacyShipNum,Status,MqMessageId,Error',
             '2026-08-28T10:00:00Z,run-F,S1,ADD,PCS.WM.I2.PAYLOAD,10000001,OK,aaa,',
             '2026-08-28T10:00:05Z,run-F,S1,MODIFY,PCS.WM.I2.PAYLOAD,10000001,OK,bbb,',
             '2026-08-28T10:00:09Z,run-F,S2,ADD,PCS.WM.I2.PAYLOAD,10000002,OK,ccc,',
             ('2026-08-28T10:00:12Z,run-F,S2,MODIFY,PCS.WM.I2.PAYLOAD,10000002,FAILED,,"{0}"' -f $script:Fault.Replace('"', '""')),
             '2026-08-28T10:00:15Z,run-F,S3,MODIFY,PCS.WM.I2.PAYLOAD,10000003,OK,ddd,')
    [System.IO.File]::WriteAllText((Join-Path $script:RunF 'runlog.csv'), (($log -join "`r`n") + "`r`n"), $utf8)
    # With what TMS made of the load (2026-09-22): carrier, service, stops, legs.
    Set-Content -Encoding ASCII -Path (Join-Path $script:RunF 'status-results.csv') -Value @(
        'ScenarioId,TestCaseId,Status,QueueLabel,LegacyShipNum,SystemLoadId,RequiredStatus,StatusReached,Ok,ElapsedMs,Error,CarrierCode,ServiceCode,Stops,Legs',
        'S1,S1@TENDERED,TENDERED,WM,10000001,23354896,TENDERED,TENDERED,True,1200,,WENL,T-DRY,2,1')
    # After S1's MODIFY the load fell back to PLANNED - the observation the
    # live runs of 2026-09-03 produced. Reported, never a verdict. TMS
    # re-rated it and the second leg attached.
    Set-Content -Encoding ASCII -Path (Join-Path $script:RunF 'status-after-modify.csv') -Value @(
        'TimestampUtc,RunId,ScenarioId,TestCaseId,Status,QueueLabel,LegacyShipNum,LastMsgType,RequiredStatus,StatusAfterModify,Changed,Ok,ObservedMs,Polls,Error,CarrierCode,ServiceCode,Stops,Legs',
        '2026-09-03T16:20:00Z,run-F,S1,S1@TENDERED,TENDERED,WM,10000001,MODIFY,TENDERED,PLANNED,True,True,47000,10,,,P-DRY,3,2')

    & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-F' -ReportDir $repDir 6>$null
    $book = @(Get-ChildItem -Path $repDir -Filter 'report-run-F-*.xlsx')[0]

    # Results (sheet2): one row per scenario-side, so 3 rows plus the header.
    $rx = [xml](Read-XlsxEntry -Path $book.FullName -EntryName 'xl/worksheets/sheet2.xml')
    $rns = New-Object System.Xml.XmlNamespaceManager($rx.NameTable)
    $rns.AddNamespace('m', 'http://schemas.openxmlformats.org/spreadsheetml/2006/main')
    Assert-Equal 4 @($rx.SelectNodes('//m:row', $rns)).Count 'header + one row per test case, not per message'
    $rTexts = @(Get-SheetCellTexts -Path $book.FullName -EntryName 'xl/worksheets/sheet2.xml')
    Assert-True ($rTexts -contains 'PASS') 'the clean case reads PASS'
    Assert-True ($rTexts -contains 'FAIL') 'the broken case reads FAIL'
    Assert-True ($rTexts -contains 'TENDERED') 'the status it reached is reported'
    Assert-True ($rTexts -contains 'Status After MODIFY') 'the post-MODIFY observation has its own column'
    Assert-True ($rTexts -contains 'PLANNED (changed after 47s)') 'where the load ended up, and when it moved'
    Assert-True ($rTexts -contains 'PASS') 'a changed status after the MODIFY is an observation, not a failure'
    # A test case is scenario@status, so both halves must be on the row.
    Assert-True ($rTexts -contains 'S1@TENDERED') 'the case id names scenario and status'
    Assert-True ($rTexts -contains 'S2@OPEN') 'the other case too'
    # What TMS made of the load, after the push and after the MODIFYs.
    foreach ($h in @('Carrier / Service after ADD', 'Legs after ADD', 'Changes after ADD', 'Carrier / Service after MODIFY', 'Legs after MODIFY', 'Changes after MODIFY')) {
        Assert-True ($rTexts -contains $h) "column '$h'"
    }
    Assert-True ($rTexts -contains 'WENL T-DRY') 'carrier and service after the push, as one cell'
    Assert-True ($rTexts -contains 'P-DRY') 'a re-rated load with no carrier shows the service alone'
    $rRaw = [string](Read-XlsxEntry -Path $book.FullName -EntryName 'xl/worksheets/sheet2.xml')
    Assert-Match $rRaw 's="2"' 'a pass cell is green-styled'
    Assert-Match $rRaw 's="3"' 'a fail cell is red-styled'
    Assert-Match $rRaw '<autoFilter' 'Results is filterable'
    # The MODIFY-only case's id sits in 'Shipment Id' (column G), not in
    # 'Modify Shipment Id' (I) where the owner's export missed it.
    Assert-Match $rRaw '<c r="G1"[^>]*><is><t[^>]*>Shipment Id</t>' 'column G is Shipment Id'
    Assert-Match $rRaw '<c r="I1"[^>]*><is><t[^>]*>Modify Shipment Id</t>' 'column I is Modify Shipment Id'
    Assert-Match $rRaw '<c r="G4"[^>]*><is><t[^>]*>10000003</t>' 'the never-added case shows its one id as the shipment id'
    Assert-True ($rRaw -notmatch '<c r="I4"[^>]*><is><t[^>]*>10000003</t>') 'and not as a second id'

    # Errors (sheet3): the failed message only, with the fault text untouched.
    $eTexts = @(Get-SheetCellTexts -Path $book.FullName -EntryName 'xl/worksheets/sheet3.xml')
    Assert-True ($eTexts -contains $script:Fault) 'the fault body survives byte for byte, untruncated'
    Assert-True ($eTexts -contains 'MQ send') 'the failure is attributed to the send'
    Assert-True (-not ($eTexts -contains 'aaa')) 'successful messages stay off the Errors sheet'

    # Summary (sheet1): environment and pass/fail counts.
    $sTexts = @(Get-SheetCellTexts -Path $book.FullName -EntryName 'xl/worksheets/sheet1.xml')
    foreach ($want in @('Queue manager', 'Channel', 'Test cases passed', 'Test cases failed', 'Result', 'Status changed after MODIFY')) {
        Assert-True ($sTexts -contains $want) "Summary reports '$want'"
    }
    Assert-True ($sTexts -contains 'FAIL') 'a run with a failed case is not summarised as a pass'

    # Per-status breakdown: a single total would hide WHICH status is failing,
    # which is the first thing you want from a matrix run.
    Assert-True ($sTexts -contains 'Per status') 'Summary carries a per-status breakdown'
    Assert-True ($sTexts -contains 'TENDERED') 'TENDERED row present'
    Assert-True ($sTexts -contains 'OPEN') 'OPEN row present'
    Assert-True ($sTexts -contains '1 / 0 / 0') 'TENDERED passed one case'
    Assert-True ($sTexts -contains '0 / 1 / 0') 'OPEN failed one case'
}

It 'the environment is read from the journal, so -FromJournal still reports it' {
    # The workbook is built only from the journal; a rebuild months later must
    # still name the queue manager the run actually went to.
    Get-ChildItem -Path $repDir -Filter 'report-run-F-*.xlsx' | Remove-Item -Force
    & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-F' -ReportDir $repDir -FromJournal 6>$null
    $book = @(Get-ChildItem -Path $repDir -Filter 'report-run-F-*.xlsx')[0]
    $sTexts = @(Get-SheetCellTexts -Path $book.FullName -EntryName 'xl/worksheets/sheet1.xml')
    $cfgQm = [string](Import-HarnessConfig -Path $TestConfig).mq.queueManager
    Assert-True ($sTexts -contains $cfgQm) "queue manager $cfgQm carried through the journal"
}

It 'a run with no manifest fails collection but -FromJournal still works (recovery path)' {
    $emptyRun = Join-Path $script:OutRootA 'run-nomanifest'
    New-Item -ItemType Directory -Force -Path $emptyRun | Out-Null
    Assert-Throws { & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-nomanifest' -ReportDir $repDir 6>$null } 'no manifest.csv'
    Assert-Throws { & $pub -ConfigPath $TestConfig -OutRoot $script:OutRootA -RunId 'run-nomanifest' -ReportDir $repDir -FromJournal 6>$null } 'no report journal'
}
