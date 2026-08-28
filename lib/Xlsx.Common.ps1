# Xlsx.Common.ps1 - a real .xlsx writer with no Excel, no modules, PS 5.1.
#
# An .xlsx file is a zip of OpenXML parts. System.IO.Compression ships with the
# .NET Framework on the AVD, so the workbook is built directly: content types,
# rels, workbook, styles, one sheet XML per sheet. Strings are written as
# INLINE strings (no sharedStrings part), numbers as native numeric cells.
#
# Why not Excel COM: the dev box (Mac, PS7) has no Excel so the suite could
# never test a COM writer, and COM leaves EXCEL.EXE alive for ~10s after
# Quit() (measured 2026-08-27), which on a locked-down AVD is a real orphan
# risk. This route produces byte-identical output everywhere. Verified to open
# in real Excel 16 via COM on the AVD, 2026-08-28.
#
# Sheet spec (one hashtable per sheet, in workbook order):
#   @{ Name = 'Messages'; Header = @('Col1', 'Col2'); Rows = @( @(v1, v2), ... )
#      AutoFilter = $true }
# Header cells are bold with a frozen top row. Column widths are derived from
# content (capped), a cheap stand-in for COM's AutoFit. AutoFilter puts Excel's
# filter dropdowns on the header row.
#
# A cell can carry a colour by passing a hashtable instead of a bare value:
#   New-XlsxCell -Value 'FAIL' -Style 'fail'
# Styles are named, not raw ids, so the sheet builders never hard-code the
# stylesheet's indices: 'pass' (green), 'fail' (red), 'warn' (amber),
# 'header' (bold), 'default'.

# No Set-StrictMode here: like Harness.Common.ps1, the lib leaves scope policy
# to the script that dot-sources it (Run-Tests deliberately runs without it).

function Get-XlsxColumnName {
    # 1 -> A, 26 -> Z, 27 -> AA ...
    param([int]$Index)
    if ($Index -lt 1) { throw "column index must be >= 1, got $Index" }
    $name = ''
    $i = $Index
    while ($i -gt 0) {
        $r = ($i - 1) % 26
        $name = [string][char](65 + $r) + $name
        $i = [int][Math]::Floor(($i - 1) / 26)
    }
    return $name
}

function ConvertTo-XlsxXmlText {
    # Element text. & < > escaped; XML-1.0-invalid control chars dropped
    # (journal metadata should never contain them, but a corrupt value must
    # not produce a workbook Excel refuses to open).
    #
    # CR becomes &#13; rather than a literal byte: every XML parser normalises
    # a literal CRLF in element text to a bare LF, so a Windows-newline error
    # message written raw comes back subtly altered. This harness treats
    # whitespace as data, and a verbatim fault body is exactly the text we
    # promise not to touch - so encode it and let it survive intact.
    param([AllowEmptyString()][string]$Text)
    $t = $Text.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
    $t = [regex]::Replace($t, '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    return $t.Replace("`r", '&#13;')
}

function ConvertTo-XlsxXmlAttribute {
    param([AllowEmptyString()][string]$Text)
    return (ConvertTo-XlsxXmlText -Text $Text).Replace('"', '&quot;')
}

function Get-XlsxSafeSheetName {
    # Excel: max 31 chars, no [ ] : * ? / \ and not empty.
    param([string]$Name)
    $n = [regex]::Replace([string]$Name, '[\[\]:*?/\\]', '_')
    if ($n.Length -gt 31) { $n = $n.Substring(0, 31) }
    if ([string]::IsNullOrWhiteSpace($n)) { $n = 'Sheet' }
    return $n
}

# Named styles -> cellXfs indices in the stylesheet written by New-XlsxWorkbook.
# Keep the two in step: index 0 is Excel's implicit default and 1 is the bold
# header both this map and ConvertTo-XlsxSheetXml rely on.
$script:XlsxStyleIds = @{
    'default' = 0
    'header'  = 1
    'pass'    = 2
    'fail'    = 3
    'warn'    = 4
}

function Get-XlsxStyleId {
    param([string]$Style)
    if ([string]::IsNullOrWhiteSpace($Style)) { return 0 }
    $k = $Style.ToLower()
    if (-not $script:XlsxStyleIds.ContainsKey($k)) {
        throw "unknown cell style '$Style' - expected one of $((@($script:XlsxStyleIds.Keys) | Sort-Object) -join ', ')"
    }
    return [int]$script:XlsxStyleIds[$k]
}

function New-XlsxCell {
    # A value plus a named style, for a row that wants one coloured cell.
    param([AllowNull()]$Value, [string]$Style = 'default')
    $null = Get-XlsxStyleId -Style $Style   # fail at build time, not in Excel
    return @{ Value = $Value; Style = $Style }
}

function Resolve-XlsxCell {
    # Unwrap a styled cell into its value and style id. Anything else is a
    # plain value at style 0.
    param($Cell)
    if ($Cell -is [hashtable] -and $Cell.ContainsKey('Value')) {
        $style = 'default'
        if ($Cell.ContainsKey('Style') -and $Cell['Style']) { $style = [string]$Cell['Style'] }
        return @{ Value = $Cell['Value']; StyleId = (Get-XlsxStyleId -Style $style) }
    }
    return @{ Value = $Cell; StyleId = 0 }
}

function ConvertTo-XlsxCellXml {
    # One <c> element. Numeric .NET types become numeric cells; everything
    # else is an inline string. Null/empty writes nothing (blank cell).
    param([string]$Ref, $Value, [int]$StyleId = 0)
    if ($Value -is [hashtable] -and $Value.ContainsKey('Value')) {
        $r = Resolve-XlsxCell -Cell $Value
        $Value = $r.Value
        if ($StyleId -eq 0) { $StyleId = [int]$r.StyleId }
    }
    if ($null -eq $Value) { return '' }
    # A styled but empty cell still needs a <c> so the fill actually paints.
    if ($StyleId -gt 0 -and ($Value -is [string]) -and $Value.Length -eq 0) {
        return ('<c r="{0}" s="{1}"/>' -f $Ref, $StyleId)
    }
    $s = ''
    if ($StyleId -gt 0) { $s = " s=`"$StyleId`"" }
    $isNumber = ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or
                ($Value -is [decimal]) -or ($Value -is [int16]) -or ($Value -is [byte])
    if ($isNumber) {
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        return ('<c r="{0}"{1}><v>{2}</v></c>' -f $Ref, $s, [string]::Format($inv, '{0}', $Value))
    }
    $text = [string]$Value
    if ($text.Length -eq 0) { return '' }
    # xml:space="preserve": the harness's whole worldview is that whitespace
    # is data - a report must not let Excel trim it either.
    return ('<c r="{0}"{1} t="inlineStr"><is><t xml:space="preserve">{2}</t></is></c>' -f $Ref, $s, (ConvertTo-XlsxCellText -Value $text))
}

function ConvertTo-XlsxCellText {
    param([string]$Value)
    return (ConvertTo-XlsxXmlText -Text $Value)
}

function ConvertTo-XlsxSheetXml {
    # Full worksheet part: frozen header row, derived column widths, data,
    # and optionally Excel's filter dropdowns on the header.
    param([string[]]$Header, [object[]]$Rows, [switch]$AutoFilter)

    # Normalise rows once. The guard is the PS 5.1 comma trap:
    #   Rows = @(, @(a,b), @(c,d))
    # makes the FIRST element a one-element array WRAPPING its row (unary
    # comma binds before the list comma), which would silently render three
    # cells as one. A cell value is never legitimately an array, so unwrap.
    $normRows = @()
    foreach ($r in $Rows) {
        $cells = @($r)
        if ($cells.Count -eq 1 -and $cells[0] -is [array]) { $cells = @($cells[0]) }
        $normRows += , $cells
    }
    $Rows = $normRows

    $colCount = $Header.Count
    foreach ($r in $Rows) { if (@($r).Count -gt $colCount) { $colCount = @($r).Count } }
    if ($colCount -lt 1) { $colCount = 1 }

    # Column widths from content length: min 8, cap 60, +2 padding.
    $widths = New-Object int[] $colCount
    for ($i = 0; $i -lt $Header.Count; $i++) { $widths[$i] = ([string]$Header[$i]).Length }
    foreach ($r in $Rows) {
        $cells = @($r)
        for ($i = 0; $i -lt $cells.Count; $i++) {
            # Measure the styled cell's VALUE, not the hashtable's ToString().
            $len = ([string](Resolve-XlsxCell -Cell $cells[$i]).Value).Length
            if ($len -gt $widths[$i]) { $widths[$i] = $len }
        }
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    [void]$sb.Append('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">')
    [void]$sb.Append('<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>')
    [void]$sb.Append('<cols>')
    for ($i = 0; $i -lt $colCount; $i++) {
        $w = $widths[$i] + 2
        if ($w -lt 8) { $w = 8 }
        if ($w -gt 60) { $w = 60 }
        [void]$sb.AppendFormat('<col min="{0}" max="{0}" width="{1}" customWidth="1"/>', ($i + 1), $w)
    }
    [void]$sb.Append('</cols><sheetData>')

    [void]$sb.Append('<row r="1">')
    for ($i = 0; $i -lt $Header.Count; $i++) {
        $ref = (Get-XlsxColumnName -Index ($i + 1)) + '1'
        [void]$sb.Append((ConvertTo-XlsxCellXml -Ref $ref -Value ([string]$Header[$i]) -StyleId 1))
    }
    [void]$sb.Append('</row>')

    $rowNum = 1
    foreach ($r in $Rows) {
        $rowNum++
        [void]$sb.AppendFormat('<row r="{0}">', $rowNum)
        $cells = @($r)
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $ref = (Get-XlsxColumnName -Index ($i + 1)) + [string]$rowNum
            [void]$sb.Append((ConvertTo-XlsxCellXml -Ref $ref -Value $cells[$i]))
        }
        [void]$sb.Append('</row>')
    }
    [void]$sb.Append('</sheetData>')
    # Schema order matters: autoFilter must follow sheetData, not precede it,
    # or Excel refuses the file outright.
    if ($AutoFilter -and $Header.Count -gt 0) {
        $lastCol = Get-XlsxColumnName -Index $Header.Count
        [void]$sb.AppendFormat('<autoFilter ref="A1:{0}{1}"/>', $lastCol, $rowNum)
    }
    [void]$sb.Append('</worksheet>')
    return $sb.ToString()
}

function New-XlsxWorkbook {
    # Writes a complete .xlsx at $Path from an ordered list of sheet specs.
    # Atomic-ish: builds to $Path.tmp and moves into place, so a crash never
    # leaves a half-written .xlsx behind.
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [Parameter(Mandatory = $true)][object[]] $Sheets
    )
    if (@($Sheets).Count -lt 1) { throw 'New-XlsxWorkbook needs at least one sheet' }

    Add-Type -AssemblyName System.IO.Compression | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null

    # Sanitise + de-duplicate sheet names up front.
    $names = @()
    foreach ($sheet in $Sheets) {
        $n = Get-XlsxSafeSheetName -Name ([string]$sheet.Name)
        if ($names -contains $n) { throw "duplicate sheet name after sanitising: '$n'" }
        $names += $n
    }

    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmpPath = $Path + '.tmp'
    if (Test-Path $tmpPath) { Remove-Item -Path $tmpPath -Force }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $fs = [System.IO.File]::Open($tmpPath, [System.IO.FileMode]::Create)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            $writeEntry = {
                param([string]$EntryName, [string]$Content)
                $entry = $zip.CreateEntry($EntryName)
                $sw = New-Object System.IO.StreamWriter($entry.Open(), $utf8)
                try { $sw.Write($Content) } finally { $sw.Dispose() }
            }

            $ct = New-Object System.Text.StringBuilder
            [void]$ct.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
            [void]$ct.Append('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">')
            [void]$ct.Append('<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>')
            [void]$ct.Append('<Default Extension="xml" ContentType="application/xml"/>')
            [void]$ct.Append('<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>')
            for ($i = 1; $i -le $names.Count; $i++) {
                [void]$ct.AppendFormat('<Override PartName="/xl/worksheets/sheet{0}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>', $i)
            }
            [void]$ct.Append('<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>')
            [void]$ct.Append('</Types>')
            & $writeEntry '[Content_Types].xml' $ct.ToString()

            & $writeEntry '_rels/.rels' ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
                '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
                '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>' +
                '</Relationships>')

            $wb = New-Object System.Text.StringBuilder
            [void]$wb.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
            [void]$wb.Append('<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>')
            for ($i = 1; $i -le $names.Count; $i++) {
                [void]$wb.AppendFormat('<sheet name="{0}" sheetId="{1}" r:id="rId{1}"/>', (ConvertTo-XlsxXmlAttribute -Text $names[$i - 1]), $i)
            }
            [void]$wb.Append('</sheets></workbook>')
            & $writeEntry 'xl/workbook.xml' $wb.ToString()

            $rels = New-Object System.Text.StringBuilder
            [void]$rels.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
            [void]$rels.Append('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">')
            for ($i = 1; $i -le $names.Count; $i++) {
                [void]$rels.AppendFormat('<Relationship Id="rId{0}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet{0}.xml"/>', $i)
            }
            [void]$rels.AppendFormat('<Relationship Id="rId{0}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>', ($names.Count + 1))
            [void]$rels.Append('</Relationships>')
            & $writeEntry 'xl/_rels/workbook.xml.rels' $rels.ToString()

            # Stylesheet. Fill indices 0 and 1 are reserved by Excel (none and
            # gray125) - a real fill MUST start at index 2 or every colour in
            # the workbook lands one slot off. The cellXfs order is the
            # contract $script:XlsxStyleIds names: 0 default, 1 header (bold),
            # 2 pass, 3 fail, 4 warn. The three status colours are Excel's own
            # Good/Bad/Neutral pairs, so they read correctly in either theme.
            & $writeEntry 'xl/styles.xml' ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
                '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">' +
                '<fonts count="5">' +
                    '<font><sz val="11"/><name val="Calibri"/></font>' +
                    '<font><b/><sz val="11"/><name val="Calibri"/></font>' +
                    '<font><color rgb="FF006100"/><sz val="11"/><name val="Calibri"/></font>' +
                    '<font><color rgb="FF9C0006"/><sz val="11"/><name val="Calibri"/></font>' +
                    '<font><color rgb="FF9C6500"/><sz val="11"/><name val="Calibri"/></font>' +
                '</fonts>' +
                '<fills count="5">' +
                    '<fill><patternFill patternType="none"/></fill>' +
                    '<fill><patternFill patternType="gray125"/></fill>' +
                    '<fill><patternFill patternType="solid"><fgColor rgb="FFC6EFCE"/><bgColor indexed="64"/></patternFill></fill>' +
                    '<fill><patternFill patternType="solid"><fgColor rgb="FFFFC7CE"/><bgColor indexed="64"/></patternFill></fill>' +
                    '<fill><patternFill patternType="solid"><fgColor rgb="FFFFEB9C"/><bgColor indexed="64"/></patternFill></fill>' +
                '</fills>' +
                '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>' +
                '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>' +
                '<cellXfs count="5">' +
                    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>' +
                    '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>' +
                    '<xf numFmtId="0" fontId="2" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>' +
                    '<xf numFmtId="0" fontId="3" fillId="3" borderId="0" xfId="0" applyFont="1" applyFill="1"/>' +
                    '<xf numFmtId="0" fontId="4" fillId="4" borderId="0" xfId="0" applyFont="1" applyFill="1"/>' +
                '</cellXfs>' +
                '</styleSheet>')

            for ($i = 0; $i -lt @($Sheets).Count; $i++) {
                $sheet = @($Sheets)[$i]
                $header = @()
                if ($sheet.Header) { $header = @($sheet.Header | ForEach-Object { [string]$_ }) }
                $rows = @()
                if ($sheet.Rows) { $rows = @($sheet.Rows) }
                # Tolerate a hashtable or a PSCustomObject sheet spec, as the
                # Name/Header/Rows accessors above already do.
                $filter = $false
                if ($sheet -is [hashtable]) {
                    if ($sheet.ContainsKey('AutoFilter')) { $filter = [bool]$sheet['AutoFilter'] }
                } elseif ($sheet.PSObject.Properties['AutoFilter']) {
                    $filter = [bool]$sheet.AutoFilter
                }
                & $writeEntry ('xl/worksheets/sheet{0}.xml' -f ($i + 1)) (ConvertTo-XlsxSheetXml -Header $header -Rows $rows -AutoFilter:$filter)
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }

    Move-Item -Path $tmpPath -Destination $Path -Force
    return $Path
}
