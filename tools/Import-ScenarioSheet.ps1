<#
    Import-ScenarioSheet.ps1

    Turns the owner's filled-in scenarios-template.xlsx into scenarios.csv
    rows, the way the sheet's "how to fill" tab promises. Two data sheets:
    "FILL IN HERE" (the same-destination cases, one ADD/MODIFY[/MODIFY2] per
    row) and "DESTINATIONS" (the different-destination cases, one ADD then 2
    to 5 MODIFYs per row, modify_payload .. modify5_payload). Both go into
    ONE scenarios.csv, numbered on from each other; each row's description
    is prefixed with its sheet's group ("same destination - ...").

      - each message is diffed against the one before it (the ADD against
        templates/record-baseline.txt); the differing fields become the
        row's fields / modify_fields / modify2_fields .. modify5_fields
      - shipment ids are dropped (the harness stamps fresh ones per case)
      - a byte that differs OUTSIDE every fieldmap.csv field is an ERROR for
        that row (reported with the offset) - the field map needs an entry,
        and guessing would corrupt a payload
      - a row whose add_payload is a MODIFY and whose modify_payload is blank
        becomes a MODIFY-only scenario (action_sequence=MODIFY)
      - the modify payload columns are filled left to right: a blank
        modify3_payload with a filled modify4_payload fails the row

    DATES ARE NOT COPIED FROM THE SHEET. Owner rule 2026-09-06:
      - every ADD picks up TODAY and delivers TODAY+7 (both stamps of each pair)
      - a PULL DATE row (test_name/what_changes says "pull") moves ONLY the
        two pickup DATES +2 days on its MODIFY; the pickup times and both
        delivery stamps stay exactly as the ADD sent them (owner, 2026-09-06:
        "change the first dates and only that"; -PullDatePickupTime sets a
        time as well if one is ever wanted)
      - a DATE AND TIME row (says "date", not "pull") moves BOTH pairs +2 days
        on its MODIFY and sets the times (-DateChange*Time)
      - every other row keeps its ADD dates on every message, whatever the
        sheet's MODIFY carried (S07 / Load Sequence date moves are dropped)
        - EXCEPT on a -SheetDateOffsets sheet (default: DESTINATIONS,
        2026-09-22). There each MODIFY keeps the sheet's DAY OFFSETS from
        its ADD, per date field: the owner's two-stop exports give the
        second stop a delivery one day after the first stop's (S39's third
        stop five days), and real traffic does the same
        (add_2_destination_02: stop 2 delivers the day after stop 1). The
        harness had flattened every stop to the same delivery date, and the
        second stop then never attached to a tendered load. So a stop-2
        message delivers TODAY+7+1, a stop-1 message TODAY+7, and a pull /
        date-and-time row's policy lands on the message(s) where the SHEET
        moves the pickup pair (S31 / S32: MODIFY2 and MODIFY3, the stop-1
        change and the stop-2 change), not on the first MODIFY.
      - DATE_197 (the pull date) is never emitted for an ADD: the generator
        derives it from PICKUP_DATE_1. On a PULL DATE row's MODIFY it is
        PINNED to the ADD's value (DATE_197={{TODAY}}): every real pull-date
        MODIFY in payloads/raw (PULL_DATE_03/04, Pulldate_02, PULL_DATE_multi_02)
        moves the pickup pair and leaves 197 exactly where the ADD put it,
        and so does the owner's sheet - only the harness was moving it
        (2026-09-14). Date-and-time rows still let it follow the pickup.
    The stamp TIMES of the ADD are copied from the sheet like any other field.

    TWO-STOP ROWS - BY DEFAULT THE NORMAL FLOW (owner, 2026-09-15): the
    second-stop message is an ordinary MODIFY, sent in the MODIFY phase
    AFTER the status push, with the Action the sheet cell carries (MODIFY).
    The date policy applies to the first MODIFY, as on every other row.
    Two switches turn the 2026-09-14 experiment back on - both OFF because
    the run that tried them (run-20260915-032955) failed 36 cases:
      - -StopAddAction ADD: a MODIFY that introduces a NEW stop (its
        LOAD_SEQ_130 was not in any earlier message of the row) is emitted in
        stop_add_actions so the generator stamps envelope Action ADD, which
        is how the raw export add_2_destination_02_ADD_45674561 shows real
        traffic adding a destination. Default MODIFY = the sheet's action.
      - -SetupWithAdd: the LEADING stop-adds of a row - as long as at least
        one MODIFY is left for the test - become SETUP messages
        (setup_actions) sent with the ADD, BEFORE the status push, and the
        date policy moves to the first non-setup MODIFY. ON since
        2026-09-24 (owner). With it, -SetupAllOn names rows whose EVERY
        MODIFY is setup (ADD, stop 2, gap, stop 3, push, no MODIFY phase) -
        it held '*LOAD*SEQUENCE*' from 2026-09-24 to 2026-09-30 (S27, then
        S39 alone) and is EMPTY since 2026-09-30 evening: the owner moved
        the DD load-sequence row back to the normal flow ("send add then do
        operational status change then send all the modify in modify stage
        together with other modify"). -NormalFlowOn (default
        '*LOAD*SEQUENCE*') is how: a row whose test_name matches is the
        normal flow BY NAME, on any sheet - no setup message, the sheet's
        Action - exactly as a -NormalFlowSheets row is (but without the
        replace rule). The sender sends any setups in rounds by kind with
        timing.setupGapSeconds between. LIVE RESULT 2026-09-15: a
        second ADD-action message right behind the first drops the load to
        OPEN (300) instead of PLANNED, so every DD case at PLANNED /
        TENDERED / TENDER_ACCEPTED failed (36 of 135), and the pushes that
        worked on the run before (run-20260914-020139: every DD case
        reached its status) stopped working. The stop-attach problem that
        motivated it (a second stop sent after the push to OPEN / TENDERED /
        TENDER_ACCEPTED does not attach) is back to being an open finding.
      - ORIGIN-CHANGE rows (test_name / what_changes says "origin"): the
        owner asked for a different destination on every one of them, because
        the sheet's origin x destination combination "causes issues"
        (errors.csv, 2026-09-14). -OriginTestDestinations maps a destination
        to its replacement on every message of such a row; the default swaps
        21200 -> 30500 and the DD pair 10275 / 10261 -> 30500 / 21200 (the
        config.domain known-good list). @{} disables it.

    LANE RULES (owner, 2026-09-30): "for s22 and s23 test cases related to
    PDRY we need to make sure the origin is BLDV and destination is 21200
    always because it needs that particular combination only". -LaneRules
    maps a test_name wildcard to field values forced onto EVERY message of
    the row (ADD and each MODIFY), whatever the sheet says; the default is
    '*PDRY*' -> ORIGIN_1 / ORIGIN_2 BLDV, CODE_217 BV (the two-letter origin
    code the owner's BLDV exports carry), DESTINATION 21200. Applied to the
    records before the diffs, so the ADD's fields carry them and no MODIFY
    diff undoes them. A NOTE in the report says so. @{} disables it.

    NORMAL-FLOW SHEETS (owner, 2026-09-29): a row on a -NormalFlowSheets
    sheet (default 'Sheet1') is ALWAYS the normal flow - ADD, status push,
    then its MODIFY(s) in the MODIFY phase - whatever -SetupWithAdd,
    -SetupAllOn and -StopAddAction say. A normal-flow row whose test_name
    matches a row on an EARLIER sheet REPLACES that row - same id, same
    position in the CSV, the earlier row dropped (owner: "dont create a new
    load sequence, replace the 40 with the 27"). That is how the owner's
    new 'Load Sequence' pair (ADD, then ONE MODIFY that adds destination
    51245 as stop 2) became S27_LOAD_SEQUENCE and runs "first send add then
    change operational status and then send modify" instead of the
    all-setup shape the FILL IN HERE row had. A replacement keeps the
    replaced row's statuses (and description body) unless its own cells say
    otherwise - the PDRY rows stay at TENDERED / TENDER_ACCEPTED (owner,
    2026-09-29: "i dont want pdry in open and planned"). A new name on the
    sheet is a new row, numbered on after DESTINATIONS. Group 'normal
    flow'; dates follow the FILL IN HERE rules (ADD dates kept, no sheet
    offsets).
    -NormalFlowSheets @() leaves such sheets out.

    The record is extracted with a regex, never an XML parser - the whitespace
    inside <Data> is data. Nothing here touches MQ or a database.

    Examples
      .\tools\Import-ScenarioSheet.ps1                       # report only, writes nothing
      .\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force   # the shipped shape since 2026-09-24
      .\tools\Import-ScenarioSheet.ps1 -SheetPath .\other.xlsx -OutPath .\out\scen.csv
      .\tools\Import-ScenarioSheet.ps1 -SheetName DESTINATIONS   # one sheet only
      .\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -NormalFlowSheets @() -OutPath scenarios.csv -Force   # without the Sheet1 rows
#>
[CmdletBinding()]
param(
    [string]   $SheetPath  = '',
    # Blank = 'FILL IN HERE' plus 'DESTINATIONS' when the workbook has one,
    # plus every -NormalFlowSheets sheet it has. An explicit list is read in
    # that order and every name must exist.
    [string[]] $SheetName  = @(),
    # The group each sheet's rows belong to, prefixed to the description.
    [hashtable] $SheetGroups = @{ 'FILL IN HERE' = 'same destination'; 'DESTINATIONS' = 'different destination'; 'Sheet1' = 'normal flow'; 'Modify Nonssm' = 'modify non-SSM' },
    # Sheets whose rows are always the normal flow - ADD, push, then the
    # MODIFY(s) - untouched by -SetupWithAdd / -SetupAllOn / -StopAddAction
    # (owner, 2026-09-29: the Sheet1 'Load Sequence' pair). Read when the
    # workbook has them. @() = none.
    [string[]] $NormalFlowSheets = @('Sheet1'),
    # MESSAGE FAMILIES (owner, 2026-10-06: "i wanna add another set of
    # regression testing - modifynonssm, i have put payloads in
    # scenario-template in modifynonssm sheet"). -SheetFamily names the
    # family every row of a sheet belongs to (config.families; a sheet not
    # listed is SSM); -FamilyByName overrides it by test_name wildcard - the
    # 'Modify Nonssm' sheet is WRS except its '*WMS*' row. A non-SSM row is
    # diffed against ITS family's baseline with ITS field map, keeps the
    # sheet's day offsets from the ADD's earliest date (TODAY+n, in the
    # field's own date pattern), runs the status matrix like an SSM row
    # (pushed up from addLandsAt since 2026-10-08 - a statusPush=false
    # family would run at that one status only), and none of the SSM-only rules (origin
    # destinations, lane rules, stop-adds, setup, the pull / date policy)
    # apply to it. A family whose baseline file is missing gets it from the
    # sheet's FIRST ADD of that family (written with the registry, -OutPath).
    # Such a sheet is never in the default sheet list: it is its own registry
    # (-SheetName 'Modify Nonssm' -OutPath scenarios-nonssm.csv).
    [hashtable] $SheetFamily = @{ 'Modify Nonssm' = 'WRS' },
    [hashtable] $FamilyByName = @{ '*WMS*' = 'WMS' },
    [string] $OutPath    = '',
    [string] $Queue      = 'WM',
    [int]    $StartNumber = 1,
    # The owner's date policy (2026-09-06). Days are relative to TODAY.
    [int]    $AddPickupDay   = 0,
    [int]    $AddDeliveryDay = 7,
    [int]    $ModifyShiftDays = 2,
    [string] $PullDatePickupTime     = '',     # blank = leave the pickup times alone
    [string] $DateChangePickupTime   = '120000',
    [string] $DateChangeDeliveryTime1 = '060000',
    [string] $DateChangeDeliveryTime2 = '060100',
    # Sheets whose MODIFYs keep the sheet's day offsets from the ADD per
    # date field (the two-stop exports: stop 2 delivers a day after stop 1)
    # instead of the ADD's dates. See the header. @() = none.
    [string[]] $SheetDateOffsets = @('DESTINATIONS'),
    # Envelope Action for a message that introduces a new stop: MODIFY (the
    # sheet cell as pasted - the default, the normal flow) or ADD (what the
    # raw exports show real traffic doing; tried 2026-09-14, see the notes).
    [ValidateSet('ADD', 'MODIFY')]
    [string] $StopAddAction = 'MODIFY',
    # Send the leading stop-add(s) of a two-stop row with the ADD, before the
    # status push (setup_actions). OFF by default: live, the second ADD
    # dropped the load to OPEN and 36 cases failed (2026-09-15).
    [switch] $SetupWithAdd,
    # With -SetupWithAdd: rows whose test_name matches one of these wildcards
    # send EVERY MODIFY as setup - ADD, stop 2, (gap), stop 3, then the push,
    # no MODIFY phase (owner, 2026-09-24: "for dd_load sequence we need to
    # send all modify before operational status changes"). '*LOAD*SEQUENCE*'
    # until 2026-09-30 evening; @() (none) since - see -NormalFlowOn.
    [string[]] $SetupAllOn = @(),
    # Rows whose test_name matches one of these wildcards are the NORMAL FLOW
    # by name, whatever sheet they sit on and whatever -SetupWithAdd /
    # -SetupAllOn / -StopAddAction say: ADD, status push, then every MODIFY
    # in the MODIFY phase with the sheet's Action (owner, 2026-09-30 evening,
    # the DD load-sequence row S39: "send add then do operational status
    # change then send all the modify in modify stage after operational
    # change phase together with other modify"). @() = none.
    [string[]] $NormalFlowOn = @('*LOAD*SEQUENCE*'),
    # destination -> replacement, applied to every message of an origin-change
    # row (owner, 2026-09-14). @{} turns it off.
    [hashtable] $OriginTestDestinations = @{ '21200' = '30500'; '10275' = '30500'; '10261' = '21200' },
    # test_name wildcard -> field values forced onto EVERY message of the row
    # (owner, 2026-09-30: the PDRY rows need origin BLDV and destination
    # 21200 "always"). CODE_217 is the origin's two-letter code (BLDV = BV).
    [hashtable] $LaneRules = @{ '*PDRY*' = @{ ORIGIN_1 = 'BLDV'; ORIGIN_2 = 'BLDV'; CODE_217 = 'BV'; DESTINATION = '21200' } },
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'lib/Harness.Common.ps1')

if ($SheetPath -eq '') { $SheetPath = Join-Path $root 'scenarios-template.xlsx' }
if (-not (Test-Path $SheetPath)) { throw "sheet not found: $SheetPath" }
$fieldMapPath = Join-Path $root 'fieldmap.csv'
$baselinePath = Join-Path $root 'templates/record-baseline.txt'
if (-not (Test-Path $baselinePath)) { throw "baseline not found: $baselinePath (run tools/New-SyntheticBaseline.ps1 or Import-Sample.ps1)" }
foreach ($t in @($PullDatePickupTime, $DateChangePickupTime, $DateChangeDeliveryTime1, $DateChangeDeliveryTime2)) {
    if ($t -ne '' -and $t -notmatch '^([01]\d|2[0-3])[0-5]\d[0-5]\d$') { throw "'$t' is not a valid HHMMSS time" }
}
if ($null -eq $OriginTestDestinations) { $OriginTestDestinations = @{} }
if ($null -eq $LaneRules) { $LaneRules = @{} }
foreach ($k in @($LaneRules.Keys)) {
    if (-not ("$k".Trim()) -or -not ($LaneRules[$k] -is [hashtable]) -or $LaneRules[$k].Count -eq 0) {
        throw "-LaneRules maps a test_name wildcard to a hashtable of field values - got '$k' -> '$($LaneRules[$k])'"
    }
}
foreach ($k in @($OriginTestDestinations.Keys)) {
    if ("$k" -notmatch '^\d{5}$' -or "$($OriginTestDestinations[$k])" -notmatch '^\d{5}$') {
        throw "-OriginTestDestinations maps 5-digit destinations to 5-digit destinations - got '$k' -> '$($OriginTestDestinations[$k])'"
    }
}

$fieldMap = Import-HarnessFieldMap -Path $fieldMapPath
$fieldRows = @(Import-Csv -Path $fieldMapPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_.field) })
$baseline = [System.IO.File]::ReadAllText($baselinePath)
$harnessConfig = Import-HarnessConfig -Path (Join-Path $root 'config.json')
if ($null -eq $SheetFamily) { $SheetFamily = @{} }
if ($null -eq $FamilyByName) { $FamilyByName = @{} }
foreach ($k in @($SheetFamily.Keys) + @($FamilyByName.Values)) {
    $fnm = ''
    if ($SheetFamily.ContainsKey($k)) { $fnm = [string]$SheetFamily[$k] } else { $fnm = [string]$k }
    [void](Get-HarnessFamily -Config $harnessConfig -Name $fnm -HarnessRoot $root)   # unknown family = refused here
}

# ---------------------------------------------------------------- xlsx reading
# A .xlsx is a zip of XML parts. Cell text lives either in the shared-string
# table (t="s"), inline (t="inlineStr"), or as a formula result (t="str").
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Read-ZipEntryText {
    param($Zip, [string]$Name)
    $entry = $Zip.GetEntry($Name)
    if ($null -eq $entry) { return $null }
    $reader = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function ConvertTo-ColumnIndex {
    # "A" -> 0, "D" -> 3, "AA" -> 26
    param([string]$Ref)
    $letters = ($Ref -replace '\d', '').ToUpper()
    $n = 0
    foreach ($ch in $letters.ToCharArray()) { $n = $n * 26 + ([int]$ch - [int][char]'A' + 1) }
    return $n - 1
}

function Get-XlsxSheetNames {
    param([string]$Path)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        [xml]$wb = Read-ZipEntryText $zip 'xl/workbook.xml'
        return @($wb.workbook.sheets.sheet | ForEach-Object { [string]$_.name })
    } finally { $zip.Dispose() }
}

function Read-XlsxSheet {
    # Returns an array of rows; each row is an array of cell strings indexed
    # by column (missing cells are '').
    param([string]$Path, [string]$Name)
    $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
    try {
        [xml]$wb = Read-ZipEntryText $zip 'xl/workbook.xml'
        [xml]$rels = Read-ZipEntryText $zip 'xl/_rels/workbook.xml.rels'
        $rid = $null
        foreach ($s in $wb.workbook.sheets.sheet) {
            if ($s.name -eq $Name) { $rid = $s.GetAttribute('id', 'http://schemas.openxmlformats.org/officeDocument/2006/relationships') }
        }
        if (-not $rid) {
            $names = @($wb.workbook.sheets.sheet | ForEach-Object { $_.name }) -join ', '
            throw "sheet '$Name' not found in $Path (sheets: $names)"
        }
        $target = $null
        foreach ($r in $rels.Relationships.Relationship) { if ($r.Id -eq $rid) { $target = $r.Target } }
        if (-not $target) { throw "no relationship for sheet '$Name'" }
        if ($target.StartsWith('/')) { $target = $target.Substring(1) } else { $target = 'xl/' + $target }

        $strings = @()
        $ssText = Read-ZipEntryText $zip 'xl/sharedStrings.xml'
        if ($ssText) {
            [xml]$ss = $ssText
            foreach ($si in $ss.sst.si) { $strings += [string]$si.InnerText }
        }

        [xml]$sheet = Read-ZipEntryText $zip $target
        $rows = @()
        foreach ($row in $sheet.worksheet.sheetData.row) {
            $cells = @{}
            $max = -1
            foreach ($c in @($row.c)) {
                if ($null -eq $c) { continue }
                $idx = ConvertTo-ColumnIndex ([string]$c.r)
                $t = ''
                if ($c.HasAttribute('t')) { $t = [string]$c.t }
                $v = ''
                if ($t -eq 's') {
                    $v = $strings[[int]$c.v]
                } elseif ($t -eq 'inlineStr') {
                    $v = [string]$c.is.InnerText
                } else {
                    $vNode = $c.SelectSingleNode('*[local-name()="v"]')
                    if ($null -ne $vNode) { $v = [string]$vNode.InnerText }
                }
                $cells[$idx] = $v
                if ($idx -gt $max) { $max = $idx }
            }
            $arr = @()
            for ($i = 0; $i -le $max; $i++) {
                if ($cells.ContainsKey($i)) { $arr += [string]$cells[$i] } else { $arr += '' }
            }
            $rows += ,$arr
        }
        return ,$rows
    } finally { $zip.Dispose() }
}

# ---------------------------------------------------------------- helpers
function Get-Cell {
    param($Row, [int]$Index)
    if ($Index -lt 0 -or $Index -ge $Row.Count) { return '' }
    return [string]$Row[$Index]
}

function ConvertTo-Ascii {
    # CSV values stay ASCII: curly quotes become straight ones, anything else
    # non-ASCII becomes '?', line breaks become spaces.
    param([AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { return '' }
    # [char] codes on purpose: PowerShell 5.1 reads a BOM-less .ps1 as ANSI, so a
    # literal curly quote in this source would not survive.
    $t = $Text -replace ('[' + [char]0x2018 + [char]0x2019 + ']'), "'" -replace ('[' + [char]0x201C + [char]0x201D + ']'), '"' -replace '[\r\n\t]+', ' '
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    return $t.Trim()
}

function ConvertTo-ScenarioSlug {
    param([string]$Name)
    $s = (ConvertTo-Ascii $Name).ToUpper()
    $s = [regex]::Replace($s, '[^A-Z0-9]+', '_').Trim('_')
    if ($s -eq '') { throw "test_name '$Name' leaves nothing usable for a scenario id" }
    return $s
}

function ConvertTo-StatusList {
    # "Tendered , Tender Accepted" -> "TENDERED;TENDER_ACCEPTED". '.' or blank
    # means every settable status (the harness default).
    param([string]$Text)
    $t = (ConvertTo-Ascii $Text)
    if ($t -eq '' -or $t -eq '.') { return '' }
    $known = @(Get-HarnessOperationalStatuses)
    $out = @()
    foreach ($tok in ($t -split '[;,/]')) {
        $k = ([regex]::Replace($tok.ToUpper(), '[^A-Z]', ''))
        if ($k -eq '') { continue }
        $hit = $null
        foreach ($s in $known) { if (($s -replace '_', '') -eq $k) { $hit = $s } }
        if (-not $hit) { throw "statuses column: '$tok' is not one of $($known -join '/')" }
        if ($out -notcontains $hit) { $out += $hit }
    }
    return ($out -join ';')
}

function Get-DateKind {
    # Which date behaviour a row gets, from what the owner called it:
    # 'pull' (pull-date test), 'datetime' (date and time change), or 'none'.
    param([string]$TestName, [string]$WhatChanges)
    $t = ($TestName + ' ' + $WhatChanges)
    if ($t -match '(?i)pull') { return 'pull' }
    if ($t -match '(?i)date') { return 'datetime' }
    return 'none'
}

function Test-OriginChangeRow {
    # An origin-change test, by what the owner called it.
    param([string]$TestName, [string]$WhatChanges)
    return (($TestName + ' ' + $WhatChanges) -match '(?i)origin')
}

function ConvertTo-CsvCell {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -match '[,"\r\n]' -or $Value -ne $Value.Trim()) { return '"' + $Value.Replace('"', '""') + '"' }
    return $Value
}

function Get-FieldValue {
    param([string]$Record, [string]$Name)
    return Get-RecordField -Record $Record -FieldMap $fieldMap -Name $Name
}

function ConvertTo-SpecValue {
    # The value as it goes into the CSV: right-justified fields keep their
    # full width (leading zeros are harmless and readable), left-justified
    # fields lose only the trailing pad the field map will put back.
    param([string]$Name, [string]$Raw)
    $f = $fieldMap[$Name]
    if ($f.Justify -eq 'R') { return $Raw }
    return $Raw.TrimEnd([char]$f.Pad)
}

function Get-DayToken {
    param([int]$Days)
    if ($Days -eq 0) { return '{{TODAY}}' }
    if ($Days -gt 0) { return ('{{TODAY+' + $Days + '}}') }
    return ('{{TODAY' + $Days + '}}')
}

# Fields compared whole. PDCN sub-fields are skipped in favour of the slot
# (a non-139 leg does not follow the 139 sub-layout); STATUS_TEXT_226 is a
# known overlap; the shipment numbers are stamped by the harness; DATE_197 is
# derived; the four dates come from the policy, never the sheet.
$dateFields = @('PICKUP_DATE_1', 'PICKUP_DATE_2', 'DELIVERY_DATE_1', 'DELIVERY_DATE_2')
$timeFields = @('PICKUP_TIME_1', 'PICKUP_TIME_2', 'DELIVERY_TIME_1', 'DELIVERY_TIME_2')
$skipFields = @('SHIP_NUM_A', 'SHIP_NUM_B', 'DATE_197', 'STATUS_TEXT_226') + $dateFields
$compareFields = @()
foreach ($fr in $fieldRows) {
    $n = $fr.field.Trim()
    if ($skipFields -contains $n) { continue }
    if ($n -match '^PDCN\d_(TYPE|CODE|SEQ|UNITS|DECIMAL|PIECES|END)$') { continue }
    $compareFields += $n
}

# Every offset some field accounts for (1-based). A diff anywhere else is
# unexplained and fails the row.
$covered = New-Object bool[] ($baseline.Length + 2)
foreach ($fr in $fieldRows) {
    if ($fr.field.Trim() -eq 'STATUS_TEXT_226') { continue }
    for ($k = [int]$fr.offset; $k -lt ([int]$fr.offset + [int]$fr.length); $k++) { if ($k -le $baseline.Length) { $covered[$k] = $true } }
}

function Get-UnmappedOffsets {
    param([string]$A, [string]$B)
    $out = @()
    $n = [Math]::Min($A.Length, $B.Length)
    for ($i = 0; $i -lt $n; $i++) {
        if ($A[$i] -cne $B[$i] -and -not $covered[$i + 1]) { $out += ($i + 1) }
    }
    return $out
}
# The SSM set, kept so Use-FamilyContext can put it back after a non-SSM row.
$ssmFieldMap = $fieldMap; $ssmFieldRows = $fieldRows; $ssmBaseline = $baseline
$ssmCompareFields = $compareFields; $ssmCovered = $covered

function Get-ChangedFields {
    # FIELD=value pairs for every compare field where $To differs from $From,
    # minus any names in -Exclude (fields the date policy owns on that message).
    param([string]$From, [string]$To, [string[]]$Exclude = @())
    $pairs = @()
    foreach ($n in $compareFields) {
        if ($Exclude -contains $n) { continue }
        $a = Get-FieldValue $From $n
        $b = Get-FieldValue $To $n
        if ($a -cne $b) { $pairs += ($n + '=' + (ConvertTo-SpecValue $n $b)) }
    }
    return $pairs
}

function Test-SheetMovesDates {
    param([string]$From, [string]$To)
    foreach ($n in $dateFields) { if ((Get-FieldValue $From $n) -cne (Get-FieldValue $To $n)) { return $true } }
    return $false
}

function Get-MessageParts {
    # The row's current family decides where the record is (<Data>, or the
    # whole message), which field is the shipment id, and what the action is
    # (the <Action>, or the family's action field - WMS SMTStatus NEW /
    # MODIFIED, read back as ADD / MODIFY).
    param([string]$Text, [string]$What)
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Trim().Length -le 1) { return $null }
    $fam = $script:curFamily
    $rec = Get-FamilyPayloadRecord -Family $fam -PayloadText $Text
    if ($null -eq $rec -or $rec -eq '') { throw "$What has no <Data>...</Data>" }
    if ($script:curBaseline -eq '') {
        # No baseline for this family yet: the sheet's first ADD becomes it
        # (recorded for the write below, used for every row from here on).
        if ($What -ne 'add_payload') { throw "family $($fam.Name) has no baseline yet and the first message seen is a $What, not an ADD" }
        Set-FamilyBaseline -Name $fam.Name -Record $rec
    }
    if ($rec.Length -ne $baseline.Length) { throw "$What record is $($rec.Length) chars, baseline is $($baseline.Length)" }
    $act = ''
    if ($fam.ActionField) {
        $v = (Get-FieldValue $rec $fam.ActionField.Field).Trim()
        if ($v -ceq [string]$fam.ActionField.Add) { $act = 'ADD' } elseif ($v -ceq [string]$fam.ActionField.Modify) { $act = 'MODIFY' } else { $act = $v }
    } else {
        try { $act = [string](Get-PayloadAction -PayloadText $Text) } catch { $act = '' }
    }
    $idField = [string]@($fam.IdFields)[0]
    return [pscustomobject]@{ Record = $rec; Action = $act.Trim().ToUpper(); ShipId = (Get-FieldValue $rec $idField).Trim() }
}

# ---------------------------------------------------------------- family contexts (2026-10-06)
# The helpers above read $fieldMap / $baseline / $compareFields / $covered /
# $fieldRows from the script scope; a row of another family swaps them for
# that family's (Use-FamilyContext) before it is processed and the SSM set
# comes back after it. Each family's context is built once.
$ssmFamily = Get-HarnessFamily -Config $harnessConfig -Name 'SSM' -HarnessRoot $root
$script:curFamily = $ssmFamily
$script:curBaseline = $baseline
$familyContexts = @{}
$familyBaselinesToWrite = @{}      # family name -> @{ Path; Record } when the file was missing
function New-CompareFields { param($Rows, $Family)
    # Fields compared whole, minus the ones the harness stamps (ids, the
    # action field) and the date fields (the relative-date policy owns them).
    $skip = @($Family.IdFields)
    if ($Family.ActionField) { $skip += [string]$Family.ActionField.Field }
    $out = @()
    foreach ($fr in $Rows) {
        $n = $fr.field.Trim()
        if ($skip -contains $n) { continue }
        if ($fr.PSObject.Properties['kind'] -and ([string]$fr.kind).Trim() -match '^(?i)date:') { continue }
        $out += $n
    }
    return $out
}
function New-CoveredOffsets { param($Rows, [int]$Length)
    $cov = New-Object bool[] ($Length + 2)
    foreach ($fr in $Rows) {
        for ($k = [int]$fr.offset; $k -lt ([int]$fr.offset + [int]$fr.length); $k++) { if ($k -le $Length) { $cov[$k] = $true } }
    }
    return $cov
}
function Get-FamilyContext { param([string]$Name)
    if ($familyContexts.ContainsKey($Name)) { return $familyContexts[$Name] }
    $fam = Get-HarnessFamily -Config $harnessConfig -Name $Name -HarnessRoot $root
    $rows = @(Import-Csv -Path $fam.FieldMapPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_.field) })
    $map = Import-HarnessFieldMap -Path $fam.FieldMapPath
    $rec = ''
    if (Test-Path $fam.BaselinePath) {
        $rec = [System.IO.File]::ReadAllText($fam.BaselinePath, (New-Object System.Text.UTF8Encoding($false, $true)))
    }
    $dates = @(); $dateFormats = @{}
    foreach ($n in @($map.Keys | Sort-Object { $map[$_].Offset })) { if ($map[$n].DateFormat) { $dates += $n; $dateFormats[$n] = [string]$map[$n].DateFormat } }
    $ctx = @{ Family = $fam; FieldMap = $map; FieldRows = $rows; Baseline = $rec; CompareFields = @(New-CompareFields $rows $fam)
              Covered = $null; DateFields = $dates; DateFormats = $dateFormats }
    if ($rec -ne '') { $ctx.Covered = New-CoveredOffsets $rows $rec.Length }
    $familyContexts[$Name] = $ctx
    return $ctx
}
function Set-FamilyBaseline { param([string]$Name, [string]$Record)
    $ctx = Get-FamilyContext $Name
    $ctx.Baseline = $Record
    $ctx.Covered = New-CoveredOffsets $ctx.FieldRows $Record.Length
    $familyBaselinesToWrite[$Name] = @{ Path = [string]$ctx.Family.BaselinePath; Record = $Record }
    $script:baseline = $Record
    $script:curBaseline = $Record
    $script:covered = $ctx.Covered
}
function Use-FamilyContext { param([string]$Name)
    if ($Name -eq 'SSM') {
        $script:curFamily = $ssmFamily; $script:curBaseline = $ssmBaseline
        $script:fieldMap = $ssmFieldMap; $script:fieldRows = $ssmFieldRows; $script:baseline = $ssmBaseline
        $script:compareFields = $ssmCompareFields; $script:covered = $ssmCovered
        return $ssmFamily
    }
    $ctx = Get-FamilyContext $Name
    $script:curFamily = $ctx.Family; $script:curBaseline = $ctx.Baseline
    $script:fieldMap = $ctx.FieldMap; $script:fieldRows = $ctx.FieldRows; $script:baseline = $ctx.Baseline
    $script:compareFields = $ctx.CompareFields; $script:covered = $ctx.Covered
    return $ctx.Family
}
function Get-RowFamilyName { param([string]$Sheet, [string]$TestName)
    $n = 'SSM'
    if ($SheetFamily.ContainsKey($Sheet)) { $n = [string]$SheetFamily[$Sheet] }
    foreach ($pat in @($FamilyByName.Keys | Sort-Object)) {
        if ("$pat" -and $TestName -like $pat) { $n = [string]$FamilyByName[$pat] }
    }
    return $n
}
function Get-RelativeDatePairs {
    # FIELD={{TODAY+n|pattern}} for every date field of the family whose
    # value in $To differs from $From (or every one, with no $From - the
    # ADD), n being whole days from the ADD's EARLIEST date. The sheet's day
    # structure survives (pickup-latest the day after pickup-earliest, the
    # month-later pickup change ...) and the row never goes stale.
    param([string]$To, [string]$From, [datetime]$Anchor, $Ctx)
    $pairs = @(); $negative = @()
    foreach ($n in @($Ctx.DateFields)) {
        $fmt = [string]$Ctx.DateFormats[$n]
        $v = Get-FieldValue $To $n
        if ($From -ne '' -and (Get-FieldValue $From $n) -ceq $v) { continue }
        $d = ConvertFrom-HarnessDate -Value $v -Label $n -Format $fmt
        $days = [int][Math]::Round(($d - $Anchor).TotalDays)
        if ($days -lt 0) { $negative += $n }
        $tok = Get-DayToken $days
        if ($fmt -ne (Get-HarnessDateFormat)) { $tok = $tok.Substring(0, $tok.Length - 2) + '|' + $fmt + '}}' }
        $pairs += ($n + '=' + $tok)
    }
    return [pscustomobject]@{ Pairs = $pairs; Negative = $negative }
}
function Get-RecordAnchorDate { param([string]$Record, $Ctx)
    $min = $null
    foreach ($n in @($Ctx.DateFields)) {
        $d = ConvertFrom-HarnessDate -Value (Get-FieldValue $Record $n) -Label $n -Format ([string]$Ctx.DateFormats[$n])
        if ($null -eq $min -or $d -lt $min) { $min = $d }
    }
    return $min
}

# ---------------------------------------------------------------- read the sheets
# Which sheets: an explicit -SheetName list, else FILL IN HERE plus
# DESTINATIONS when the workbook has one (the second sheet arrived 2026-09-07).
$bookSheets = @(Get-XlsxSheetNames -Path $SheetPath)
$sheetNames = @($SheetName | Where-Object { $_ -ne '' })
if ($sheetNames.Count -eq 0) {
    $sheetNames = @('FILL IN HERE')
    if ($bookSheets -contains 'DESTINATIONS') { $sheetNames += 'DESTINATIONS' }
    # then every normal-flow sheet the workbook has (Sheet1 since 2026-09-29)
    foreach ($nf in @($NormalFlowSheets)) {
        if ($nf -and $bookSheets -contains $nf -and $sheetNames -notcontains $nf) { $sheetNames += $nf }
    }
}
foreach ($n in $sheetNames) {
    if ($bookSheets -notcontains $n) { throw "sheet '$n' not found in $SheetPath (sheets: $($bookSheets -join ', '))" }
}

# The MODIFY kinds the harness can send, in order, with their sheet column
# and CSV column: MODIFY/modify_payload/modify_fields, MODIFY2/modify2_payload/
# modify2_fields, ... The sheet columns are matched by prefix, so
# "modify2_payload (optional)" works.
$modKinds = @()
foreach ($mt in @(Get-HarnessModifyMsgTypes)) {
    $suffix = ''
    if ($mt -ne 'MODIFY') { $suffix = $mt.Substring('MODIFY'.Length) }
    $modKinds += [pscustomobject]@{ MsgType = $mt; SheetCol = ('modify{0}_payload' -f $suffix); CsvCol = (Get-HarnessModifyFieldColumn $mt) }
}

$csvHeader = 'scenario_id,enabled,name,description,queue,applicable_statuses,action_sequence,setup_actions,stop_add_actions,fields,add_fields,' +
             (@($modKinds | ForEach-Object { $_.CsvCol }) -join ',') + ',modify_ship_id,delay_seconds,allow_invalid_dates,expected_status,family'
$lines = @($csvHeader)
$report = @()
$errors = @()
$number = $StartNumber
$seenIds = @{}
$slugSeen = @{}          # test_name slug -> @{ Sid; Index (into $lines); Sheet; Statuses; DescBody } - for the normal-flow replace rule
$perSheetCount = @{}

# The ADD's four stamps, by policy.
$addDatePairs = @(
    ('PICKUP_DATE_1=' + (Get-DayToken $AddPickupDay)), ('PICKUP_DATE_2=' + (Get-DayToken $AddPickupDay)),
    ('DELIVERY_DATE_1=' + (Get-DayToken $AddDeliveryDay)), ('DELIVERY_DATE_2=' + (Get-DayToken $AddDeliveryDay)))

foreach ($curSheet in $sheetNames) {
$rows = Read-XlsxSheet -Path $SheetPath -Name $curSheet
$perSheetCount[$curSheet] = 0
if ($rows.Count -lt 2) {
    # A header-only sheet (DESTINATIONS before the owner fills it) is not an
    # error on its own; "no scenario rows found" below covers the empty case.
    $report += ("--- sheet '{0}': no data rows" -f $curSheet)
    continue
}
$header = $rows[0]
$col = @{}
$wanted = @{
    test_name = 'test_name'; single = 'pdcn'; what_changes = 'what_changes'; add_payload = 'add_payload'
    statuses = 'statuses'; notes = 'notes'
}
foreach ($mk in $modKinds) { $wanted[$mk.SheetCol] = $mk.SheetCol }
# The owner's 'Modify Nonssm' sheet (2026-10-06) heads its columns Test
# Case / ADD / Modify / Notes rather than test_name / add_payload /
# modify_payload / notes: whole-header aliases, matched before the prefixes.
$headerAliases = @{ 'test case' = 'test_name'; 'test name' = 'test_name'; 'add' = 'add_payload'; 'modify' = 'modify_payload'; 'notes' = 'notes'; 'note' = 'notes' }
for ($i = 0; $i -lt $header.Count; $i++) {
    $h = ([string]$header[$i]).Trim().ToLower()
    if ($headerAliases.ContainsKey($h) -and -not $col.ContainsKey($headerAliases[$h])) { $col[$headerAliases[$h]] = $i; continue }
    foreach ($k in $wanted.Keys) {
        if ($h.StartsWith($k) -and -not $col.ContainsKey($k)) { $col[$k] = $i }
    }
    if ($h -match 'single or multi' -and -not $col.ContainsKey('single')) { $col['single'] = $i }
}
foreach ($k in @('test_name', 'add_payload', 'modify_payload')) {
    if (-not $col.ContainsKey($k)) { throw "sheet '$curSheet' has no '$k' column (header row: $($header -join ' | '))" }
}
$group = ''
if ($SheetGroups -and $SheetGroups.ContainsKey($curSheet)) { $group = ConvertTo-Ascii ([string]$SheetGroups[$curSheet]) }
$report +=("--- sheet '{0}'{1}" -f $curSheet, $(if ($group) { " ($group)" } else { '' }))

for ($r = 1; $r -lt $rows.Count; $r++) {
    $row = $rows[$r]
    $sheetRow = $r + 1
    $testName = (ConvertTo-Ascii (Get-Cell $row $col['test_name']))
    if ($testName -eq '') { continue }
    $at = "sheet '$curSheet' row $sheetRow '$testName'"
    try {
        $whatChanges = ''; $notes = ''; $single = ''; $statusText = ''
        if ($col.ContainsKey('what_changes')) { $whatChanges = ConvertTo-Ascii (Get-Cell $row $col['what_changes']) }
        if ($col.ContainsKey('notes'))        { $notes = ConvertTo-Ascii (Get-Cell $row $col['notes']) }
        if ($col.ContainsKey('single'))       { $single = ConvertTo-Ascii (Get-Cell $row $col['single']) }
        if ($col.ContainsKey('statuses'))     { $statusText = Get-Cell $row $col['statuses'] }
        if ($notes -eq '.') { $notes = '' }

        # The row's message family (2026-10-06): the sheet's, or by name.
        $rowFamily = Use-FamilyContext (Get-RowFamilyName -Sheet $curSheet -TestName $testName)
        $isSsmRow = [bool]$rowFamily.IsDefault
        $familyCtx = $null
        if (-not $isSsmRow) { $familyCtx = Get-FamilyContext $rowFamily.Name }

        $add = Get-MessageParts (Get-Cell $row $col['add_payload']) 'add_payload'
        if ($null -eq $add) { throw 'add_payload is empty' }

        # The MODIFY chain, left to right. A blank followed by a filled column
        # is a gap - refused rather than closed up, because a row pasted one
        # column off would otherwise silently lose a MODIFY.
        $mods = @()          # parsed messages, in send order
        $firstBlank = ''
        foreach ($mk in $modKinds) {
            $part = $null
            if ($col.ContainsKey($mk.SheetCol)) { $part = Get-MessageParts (Get-Cell $row $col[$mk.SheetCol]) $mk.SheetCol }
            if ($null -eq $part) { if ($firstBlank -eq '') { $firstBlank = $mk.SheetCol }; continue }
            if ($firstBlank -ne '') { throw "$($mk.SheetCol) given but $firstBlank is blank - fill the modify columns left to right" }
            $mods += $part
        }

        $warnings = @()
        $sequence = ''
        if ($mods.Count -eq 0) {
            if ($add.Action -ne 'MODIFY') { throw "modify_payload is empty and add_payload is not a MODIFY (Action '$($add.Action)')" }
            $sequence = 'MODIFY'
        } else {
            if ($add.Action -ne 'ADD') { $warnings += "add_payload carries Action '$($add.Action)', expected ADD" }
            for ($k = 0; $k -lt $mods.Count; $k++) {
                if ($mods[$k].Action -ne 'MODIFY') { $warnings += "$($modKinds[$k].SheetCol) carries Action '$($mods[$k].Action)', expected MODIFY" }
            }
            if ($mods[0].ShipId -ne $add.ShipId) { $warnings += "ADD is shipment $($add.ShipId) but MODIFY is $($mods[0].ShipId) - fine, ids are stamped per case, but check the pair is intended" }
        }

        # Origin-change rows get the owner's replacement destination on every
        # message (2026-09-14). Done on the records themselves, before the
        # diffs, so the ADD's fields and every MODIFY's diff follow.
        $destSwaps = @()
        if ($isSsmRow -and $OriginTestDestinations.Count -gt 0 -and (Test-OriginChangeRow -TestName $testName -WhatChanges $whatChanges)) {
            $all = @($add) + @($mods)
            foreach ($part in $all) {
                $d = (Get-FieldValue $part.Record 'DESTINATION')
                if ($OriginTestDestinations.ContainsKey($d)) {
                    $to = [string]$OriginTestDestinations[$d]
                    $part.Record = Set-RecordField -Record $part.Record -FieldMap $fieldMap -Name 'DESTINATION' -Value $to
                    $swap = "$d->$to"
                    if ($destSwaps -notcontains $swap) { $destSwaps += $swap }
                }
            }
            if ($destSwaps.Count -gt 0) { $warnings += "origin-change row: destination replaced ($($destSwaps -join ', ')) - owner request 2026-09-14 (-OriginTestDestinations)" }
        }

        # Lane rules (owner, 2026-09-30): a row whose test_name matches gets
        # the named fields forced on EVERY message - the ADD and each MODIFY
        # - before the diffs, so the ADD's fields carry them and no MODIFY
        # diff undoes them. The PDRY rows: origin BLDV (code BV), destination
        # 21200 - "that particular combination only".
        foreach ($pat in @($LaneRules.Keys | Sort-Object)) {
            if (-not $isSsmRow) { break }
            if (-not ("$pat" -and $testName -like $pat)) { continue }
            $rule = $LaneRules[$pat]
            $forced = @()
            foreach ($fname in @($rule.Keys | Sort-Object)) {
                $fval = [string]$rule[$fname]
                foreach ($part in (@($add) + @($mods))) {
                    $part.Record = Set-RecordField -Record $part.Record -FieldMap $fieldMap -Name $fname -Value $fval
                }
                $forced += "$fname=$fval"
            }
            $warnings += "lane rule '$pat': $($forced -join ', ') forced on every message - owner request 2026-09-30 (-LaneRules)"
        }

        # Stop-adds and setup messages (two-stop rows). A MODIFY whose
        # LOAD_SEQ_130 is new to the row introduces a stop; the leading ones
        # are setup as long as a test MODIFY remains after them. Both are
        # OFF unless asked for (-StopAddAction ADD / -SetupWithAdd): the
        # normal flow keeps every second-stop message in the MODIFY phase
        # with the sheet's Action (owner, 2026-09-15).
        $stopAddKinds = @()
        $setupCount = 0
        if ($isSsmRow -and $mods.Count -gt 0) {
            $seqSeen = @((Get-FieldValue $add.Record 'LOAD_SEQ_130'))
            $leading = $true
            for ($k = 0; $k -lt $mods.Count; $k++) {
                $sq = (Get-FieldValue $mods[$k].Record 'LOAD_SEQ_130')
                $isNew = ($seqSeen -notcontains $sq)
                if ($isNew) { $stopAddKinds += $modKinds[$k].MsgType; $seqSeen += $sq }
                if ($leading -and $isNew -and $k -lt ($mods.Count - 1)) { $setupCount++ } else { $leading = $false }
            }
        }
        if (-not $SetupWithAdd -or -not $isSsmRow) { $setupCount = 0 }
        elseif ($mods.Count -gt 0) {
            # -SetupAllOn (2026-09-24): the load-sequence rows send every
            # MODIFY before the push - the whole chain is setup, the push is
            # the test. S27 adds its second destination LAST, S39 adds a
            # third stop; neither has a MODIFY that is not a stop.
            foreach ($pat in @($SetupAllOn)) {
                if ($pat -and $testName -like $pat) { $setupCount = $mods.Count; break }
            }
        }
        # A normal-flow sheet (owner, 2026-09-29): ADD, push, then the
        # MODIFY(s) - no setup message and the sheet's Action, whatever the
        # switches say. $isNormalFlow (the SHEET) also drives the replace
        # rule below; a row that is normal flow BY NAME (-NormalFlowOn,
        # owner 2026-09-30 evening - the DD load-sequence row) gets the same
        # flow and nothing else.
        $isNormalFlow = (@($NormalFlowSheets) -contains $curSheet)
        $normalByName = $false
        foreach ($pat in @($NormalFlowOn)) {
            if ($pat -and $testName -like $pat) { $normalByName = $true; break }
        }
        if ($isNormalFlow -or $normalByName) {
            if ($setupCount -gt 0 -or ($StopAddAction -eq 'ADD' -and $stopAddKinds.Count -gt 0)) {
                $why = 'normal-flow sheet'
                if (-not $isNormalFlow) { $why = 'normal-flow row by name (-NormalFlowOn)' }
                $warnings += "${why}: ADD, status push, then the MODIFY(s) - the setup / stop-add switches do not apply here"
            }
            $setupCount = 0
            $stopAddKinds = @()
        }
        $setupKinds = @()
        for ($k = 0; $k -lt $setupCount; $k++) { $setupKinds += $modKinds[$k].MsgType }
        if ($StopAddAction -ne 'ADD') { $stopAddKinds = @() }

        # Unexplained bytes fail the row: the ADD against the baseline, each
        # MODIFY against the message before it.
        $un = @(Get-UnmappedOffsets $baseline $add.Record)
        if ($un.Count) { throw "add_payload differs from the baseline OUTSIDE every fieldmap field at offset(s) $($un -join ',') - add a fieldmap.csv entry first" }
        $prevRec = $add.Record; $prevName = 'add_payload'
        for ($k = 0; $k -lt $mods.Count; $k++) {
            $un = @(Get-UnmappedOffsets $prevRec $mods[$k].Record)
            if ($un.Count) { throw "$($modKinds[$k].SheetCol) differs from $prevName OUTSIDE every fieldmap field at offset(s) $($un -join ',') - add a fieldmap.csv entry first" }
            $prevRec = $mods[$k].Record; $prevName = $modKinds[$k].SheetCol
        }

        # The date policy for this row: it applies to the first MODIFY of the
        # TEST - the first non-setup one. A setup message keeps the ADD's dates.
        $policyAt = $setupCount
        $kind = Get-DateKind -TestName $testName -WhatChanges $whatChanges
        $effDays = @()
        $keepOffsets = $false
        $shared = @(); $modSpecs = @()
        $allowInvalid = ''
        if (-not $isSsmRow) {
          # A NON-SSM ROW (2026-10-06): the sheet's dates, relative to the
          # ADD's earliest date (TODAY), kept per message; every other field
          # as the diff has it. No origin / lane / stop / pull policy.
          $kind = 'relative'
          $anchor = Get-RecordAnchorDate -Record $add.Record -Ctx $familyCtx
          $rd = Get-RelativeDatePairs -To $add.Record -From '' -Anchor $anchor -Ctx $familyCtx
          $shared = @($rd.Pairs) + @(Get-ChangedFields $baseline $add.Record)
          $negatives = @($rd.Negative)
          foreach ($mk in $modKinds) { $modSpecs += , @() }
          for ($k = 0; $k -lt $mods.Count; $k++) {
              $prevRecK = $add.Record; $prevNameK = 'ADD'
              if ($k -gt 0) { $prevRecK = $mods[$k - 1].Record; $prevNameK = $modKinds[$k - 1].MsgType }
              $rdk = Get-RelativeDatePairs -To $mods[$k].Record -From $prevRecK -Anchor $anchor -Ctx $familyCtx
              $negatives += @($rdk.Negative)
              $modSpecs[$k] = @($rdk.Pairs) + @(Get-ChangedFields $prevRecK $mods[$k].Record)
              if ($modSpecs[$k].Count -eq 0) { $warnings += "the $($modKinds[$k].MsgType) is byte-identical to the $prevNameK apart from ids - nothing changes" }
              if ($rdk.Pairs.Count -gt 0) { $warnings += "$($modKinds[$k].MsgType): sheet dates kept relative to the ADD's earliest date ($(@($rdk.Pairs | ForEach-Object { $_.Split('=')[0] }) -join ', '))" }
          }
          if ($negatives.Count -gt 0) {
              $allowInvalid = 'Y'
              $warnings += "a sheet date lands BEFORE the ADD's earliest date ($(@($negatives | Sort-Object -Unique) -join ', ')) - row marked allow_invalid_dates=Y"
          }
          if ($rowFamily.StatusPush) { $warnings += "family $($rowFamily.Name): the ADD lands at $($rowFamily.AddLandsAt) and the case is pushed up from there - the status matrix, as for an SSM row" }
          else { $warnings += "family $($rowFamily.Name): the ADD lands at $($rowFamily.AddLandsAt) and is never pushed - the case runs at that one status" }
          if ($familyBaselinesToWrite.ContainsKey($rowFamily.Name) -and [object]::ReferenceEquals($familyBaselinesToWrite[$rowFamily.Name].Record, $add.Record)) {
              $warnings += "family $($rowFamily.Name) had no baseline ($($rowFamily.BaselinePath)) - this row's ADD record becomes it (written with -OutPath)"
          }
        } else {
        $policyPairs = @()      # what the MODIFY gets from the policy
        $policyOwns  = @()      # fields the sheet diff must not also emit on the MODIFY
        switch ($kind) {
            'pull' {
                $policyPairs = @(('PICKUP_DATE_1=' + (Get-DayToken ($AddPickupDay + $ModifyShiftDays))),
                                 ('PICKUP_DATE_2=' + (Get-DayToken ($AddPickupDay + $ModifyShiftDays))))
                if ($PullDatePickupTime -ne '') {
                    $policyPairs += @(('PICKUP_TIME_1=' + $PullDatePickupTime), ('PICKUP_TIME_2=' + $PullDatePickupTime))
                    $policyOwns = @('PICKUP_TIME_1', 'PICKUP_TIME_2')
                }
                # The pull date itself stays where the ADD put it - that is
                # what every real pull-date MODIFY does (see the header).
                $policyPairs += ('DATE_197=' + (Get-DayToken $AddPickupDay))
            }
            'datetime' {
                $policyPairs = @(('PICKUP_DATE_1=' + (Get-DayToken ($AddPickupDay + $ModifyShiftDays))),
                                 ('PICKUP_DATE_2=' + (Get-DayToken ($AddPickupDay + $ModifyShiftDays))),
                                 ('PICKUP_TIME_1=' + $DateChangePickupTime), ('PICKUP_TIME_2=' + $DateChangePickupTime),
                                 ('DELIVERY_DATE_1=' + (Get-DayToken ($AddDeliveryDay + $ModifyShiftDays))),
                                 ('DELIVERY_DATE_2=' + (Get-DayToken ($AddDeliveryDay + $ModifyShiftDays))),
                                 ('DELIVERY_TIME_1=' + $DateChangeDeliveryTime1), ('DELIVERY_TIME_2=' + $DateChangeDeliveryTime2))
                $policyOwns = @($timeFields)
            }
        }
        # Day offsets from the ADD, per date field, as the sheet has them.
        # KEPT on a -SheetDateOffsets sheet (2026-09-22): the owner's
        # two-stop exports give stop 2 a delivery one day after stop 1's,
        # and so does real traffic; flattened to one date, the second stop
        # never attached to a tendered load. Each message's date is then the
        # ADD's policy date plus that message's sheet offset, emitted only
        # where the offset changes from the message before (the specs
        # stack). The pull / date-and-time policy lands on every message
        # where the sheet moves the PICKUP pair, instead of on the first
        # MODIFY - on the two-stop rows that is the stop-1 change and the
        # stop-2 change, as the sheet has it.
        $keepOffsets = ($SheetDateOffsets -contains $curSheet)
        $pickupFields = @('PICKUP_DATE_1', 'PICKUP_DATE_2')
        $policyDay = @{ PICKUP_DATE_1 = $AddPickupDay; PICKUP_DATE_2 = $AddPickupDay; DELIVERY_DATE_1 = $AddDeliveryDay; DELIVERY_DATE_2 = $AddDeliveryDay }
        $offsets = @()          # per MODIFY: date field -> whole days from the ADD's sheet date
        if ($keepOffsets) {
            $addDays = @{}
            foreach ($n in $dateFields) { $addDays[$n] = ConvertFrom-HarnessDate -Value (Get-FieldValue $add.Record $n) -Label "add_payload $n" }
            for ($k = 0; $k -lt $mods.Count; $k++) {
                $o = @{}
                foreach ($n in $dateFields) {
                    $d = ConvertFrom-HarnessDate -Value (Get-FieldValue $mods[$k].Record $n) -Label "$($modKinds[$k].SheetCol) $n"
                    $o[$n] = [int][Math]::Round(($d - $addDays[$n]).TotalDays)
                }
                $offsets += $o
            }
        } else {
            for ($k = 0; $k -lt $mods.Count; $k++) {
                $prevRecK = $add.Record; if ($k -gt 0) { $prevRecK = $mods[$k - 1].Record }
                if (-not (Test-SheetMovesDates $prevRecK $mods[$k].Record)) { continue }
                if ($k -eq $policyAt) {
                    if ($kind -eq 'none') { $warnings += "the sheet's $($modKinds[$k].MsgType) moves pickup/delivery dates but this is not a date test case - dates kept at the ADD's (owner rule 2026-09-06)" }
                } elseif ($k -lt $policyAt) {
                    $warnings += "the sheet's $($modKinds[$k].MsgType) (a setup message) moves pickup/delivery dates - kept at the ADD's"
                } else {
                    $warnings += "the sheet's $($modKinds[$k].MsgType) moves pickup/delivery dates - only the first test MODIFY ($($modKinds[$policyAt].MsgType)) ever moves dates, kept as that one's"
                }
            }
        }

        $shared  = @($addDatePairs) + @(Get-ChangedFields $baseline $add.Record)
        $modSpecs = @()          # one FIELD=VALUE list per MODIFY kind, in order
        foreach ($mk in $modKinds) { $modSpecs += , @() }
        $effDays = @()           # offset sheets: per message, field -> the day it lands on (for the date-rule check)
        for ($k = 0; $k -lt $mods.Count; $k++) {
            $prevRecK = $add.Record; $prevNameK = 'ADD'
            if ($k -gt 0) { $prevRecK = $mods[$k - 1].Record; $prevNameK = $modKinds[$k - 1].MsgType }
            if ($keepOffsets) {
                $prevOff = @{}
                foreach ($n in $dateFields) { $prevOff[$n] = 0 }
                if ($k -gt 0) { $prevOff = $offsets[$k - 1] }
                $cur = $offsets[$k]
                $movesPickup = $false
                foreach ($n in $pickupFields) { if ($cur[$n] -ne $prevOff[$n]) { $movesPickup = $true } }
                $pairs = @(); $owns = @(); $done = @{}
                $eff = @{}
                foreach ($n in $dateFields) { $eff[$n] = $policyDay[$n] + $cur[$n] }
                if ($kind -ne 'none' -and $movesPickup) {
                    $pairs = @($policyPairs); $owns = @($policyOwns)
                    foreach ($p in $policyPairs) { $done[$p.Split('=')[0]] = $true }
                    foreach ($n in $pickupFields) { $eff[$n] = $AddPickupDay + $ModifyShiftDays }
                    if ($kind -eq 'datetime') { foreach ($n in @('DELIVERY_DATE_1', 'DELIVERY_DATE_2')) { $eff[$n] = $AddDeliveryDay + $ModifyShiftDays } }
                    $warnings += "$($modKinds[$k].MsgType): the sheet moves the pickup pair here, so the $kind policy applies to this message"
                }
                $kept = @()
                foreach ($n in $dateFields) {
                    if ($done.ContainsKey($n)) { continue }
                    if ($cur[$n] -ne $prevOff[$n]) {
                        $pairs += ($n + '=' + (Get-DayToken ($policyDay[$n] + $cur[$n])))
                        $kept += ('{0} {1:+0;-0;0}' -f $n, $cur[$n])
                    }
                }
                if ($kept.Count) { $warnings += "$($modKinds[$k].MsgType): sheet day offsets kept ($($kept -join ', ') from the ADD)" }
                $modSpecs[$k] = @($pairs) + @(Get-ChangedFields $prevRecK $mods[$k].Record -Exclude $owns)
                $effDays += $eff
            } elseif ($k -eq $policyAt) {
                $modSpecs[$k] = @($policyPairs) + @(Get-ChangedFields $prevRecK $mods[$k].Record -Exclude $policyOwns)
            } else {
                $modSpecs[$k] = @(Get-ChangedFields $prevRecK $mods[$k].Record)
            }
            if ($modSpecs[$k].Count -eq 0) { $warnings += "the $($modKinds[$k].MsgType) is byte-identical to the $prevNameK apart from ids/dates - nothing changes" }
        }

        # The policy never puts a delivery before a pickup with the shipped
        # defaults; an override that does is marked so the date rule warns
        # rather than fails, and the report says so.
        $allowInvalid = ''
        $modPickupDay = $AddPickupDay; $modDeliveryDay = $AddDeliveryDay
        if ($kind -eq 'pull') { $modPickupDay += $ModifyShiftDays }
        if ($kind -eq 'datetime') { $modPickupDay += $ModifyShiftDays; $modDeliveryDay += $ModifyShiftDays }
        if ($AddDeliveryDay -lt $AddPickupDay -or (-not $keepOffsets -and $modDeliveryDay -lt $modPickupDay)) {
            $allowInvalid = 'Y'
            $warnings += 'the date policy puts a delivery before a pickup - row marked allow_invalid_dates=Y'
        }
        foreach ($eff in $effDays) {
            if ($eff['DELIVERY_DATE_1'] -lt $eff['PICKUP_DATE_1'] -or $eff['DELIVERY_DATE_2'] -lt $eff['PICKUP_DATE_2']) {
                if ($allowInvalid -ne 'Y') { $warnings += 'a kept sheet offset puts a delivery before a pickup - row marked allow_invalid_dates=Y' }
                $allowInvalid = 'Y'
            }
        }
        }   # end of the SSM-only date policy

        # A normal-flow row named like an EARLIER row REPLACES it (owner,
        # 2026-09-29: "dont create a new load sequence, replace the 40 with
        # the 27") - same id, same position in the CSV; the earlier sheet's
        # row is dropped. Anywhere else a repeated test_name is an error.
        $slug = ConvertTo-ScenarioSlug $testName
        $replaces = $null
        if ($isNormalFlow -and $slugSeen.ContainsKey($slug)) { $replaces = $slugSeen[$slug] }
        if ($null -ne $replaces) {
            $sid = [string]$replaces.Sid
            $lineIndex = [int]$replaces.Index
            $perSheetCount[[string]$replaces.Sheet]--
            $warnings += "replaces $sid from sheet '$($replaces.Sheet)' (same test_name) - same id and position, the earlier row is dropped"
        } else {
            $sid = ('S{0:d2}_{1}' -f $number, $slug)
            if ($seenIds.ContainsKey($sid)) { throw "scenario id '$sid' repeats (test_name must be unique)" }
            if ($slugSeen.ContainsKey($slug)) { throw "test_name '$testName' repeats (already $($slugSeen[$slug].Sid) on sheet '$($slugSeen[$slug].Sheet)') - only a normal-flow sheet may replace an earlier row" }
            $seenIds[$sid] = $true
            $lineIndex = $lines.Count
            $number++
        }
        $perSheetCount[$curSheet]++

        # A replacement keeps the replaced row's STATUSES unless its own cell
        # names some (owner, 2026-09-29: "i dont want pdry in open and
        # planned" - the Sheet1 cell was '.', which on a fresh row means all
        # four). Same for the description body when the sheet has no
        # what_changes column: the test is the same test with new payloads.
        $statuses = ConvertTo-StatusList $statusText
        if (-not $isSsmRow -and -not $rowFamily.StatusPush) {
            # A never-pushed family: one status - where its ADD lands. A
            # statuses cell naming anything else would be refused by the
            # loader; say so. A pushed family (WRS / WMS since 2026-10-08)
            # keeps the sheet's cell like an SSM row: blank = all four.
            if ($statuses -ne '' -and $statuses -ne [string]$rowFamily.AddLandsAt) { $warnings += "statuses cell '$statuses' ignored - a $($rowFamily.Name) case runs at $($rowFamily.AddLandsAt) only" }
            $statuses = [string]$rowFamily.AddLandsAt
        }
        $desc = $whatChanges
        if ($single -ne '') { $desc = $single + ' PDCN - ' + $desc }
        if ($notes -ne '') { if ($desc -ne '') { $desc = $desc + ' - ' + $notes } else { $desc = $notes } }
        if ($null -ne $replaces) {
            if ($statuses -eq '' -and [string]$replaces.Statuses -ne '') {
                $statuses = [string]$replaces.Statuses
                $warnings += "statuses kept from the replaced row ($statuses) - the sheet cell is blank / '.'"
            }
            if ($desc -eq '' -and [string]$replaces.DescBody -ne '') { $desc = [string]$replaces.DescBody }
        }
        $slugSeen[$slug] = @{ Sid = $sid; Index = $lineIndex; Sheet = $curSheet; Statuses = $statuses; DescBody = $desc }
        if ($group -ne '') { if ($desc -ne '') { $desc = $group + ' - ' + $desc } else { $desc = $group } }
        if ($null -ne $replaces) { $desc = $desc + " - replaces the '$($replaces.Sheet)' row" }

        $familyCell = ''
        if (-not $isSsmRow) { $familyCell = [string]$rowFamily.Name }
        $cells = @($sid, 'Y', $testName, $desc, $Queue, $statuses, $sequence, ($setupKinds -join ';'), ($stopAddKinds -join ';'), ($shared -join ';'), '')
        foreach ($spec in $modSpecs) { $cells += ($spec -join ';') }
        $cells += @('', '', $allowInvalid, '', $familyCell)
        $line = (@($cells | ForEach-Object { ConvertTo-CsvCell $_ }) -join ',')
        if ($lineIndex -lt $lines.Count) { $lines[$lineIndex] = $line } else { $lines += $line }

        $seqLabel = $sequence
        if ($seqLabel -eq '') { $seqLabel = (@('ADD') + @($modKinds[0..($mods.Count - 1)] | ForEach-Object { $_.MsgType })) -join ';' }
        $stLabel = $statuses
        if ($stLabel -eq '') { $stLabel = 'all four' }
        $modFieldNames = @($modSpecs[0] | ForEach-Object { $_.Split('=')[0] })
        $famLabel = ''
        if (-not $isSsmRow) { $famLabel = ' [' + $rowFamily.Name + ']' }
        $report += ('{0,-42} {1,-32} {2,-26} dates: {3,-8} modify: {4}{5}' -f $sid, $seqLabel, $stLabel, $kind, ($modFieldNames -join ','), $famLabel)
        for ($k = 1; $k -lt $mods.Count; $k++) {
            $report += ('{0,-42} {1}: {2}' -f '', $modKinds[$k].MsgType.ToLower(), (@($modSpecs[$k] | ForEach-Object { $_.Split('=')[0] }) -join ','))
        }
        if ($setupKinds.Count -gt 0 -or $stopAddKinds.Count -gt 0) {
            $report += ('{0,-42} setup (sent with the ADD, before the status push): {1}   stop-add (Action ADD): {2}   date policy on: {3}' -f '',
                $(if ($setupKinds.Count) { $setupKinds -join ',' } else { '-' }), $(if ($stopAddKinds.Count) { $stopAddKinds -join ',' } else { '-' }),
                $(if ($mods.Count -gt 0 -and $policyAt -lt $mods.Count) { $modKinds[$policyAt].MsgType } elseif ($mods.Count -gt 0) { 'none - every MODIFY is setup, the push is the test' } else { '-' }))
        }
        foreach ($w in $warnings) { $report += ('{0,-42} NOTE: {1}' -f '', $w) }
    } catch {
        $errors += "$at : $($_.Exception.Message)"
        $report += ('{0,-42} ERROR: {1}' -f $testName, $_.Exception.Message)
    } finally {
        [void](Use-FamilyContext 'SSM')
    }
}
}

Write-Host ''
Write-Host ("{0}: {1} scenario row(s) from sheet(s) {2}, {3} error(s)" -f $SheetPath, $seenIds.Count,
    (@($sheetNames | ForEach-Object { "'{0}' ({1})" -f $_, $perSheetCount[$_] }) -join ' + '), $errors.Count) -ForegroundColor White
$addPickupLabel = ''
if ($AddPickupDay -ne 0) { $addPickupLabel = "+$AddPickupDay" }
$pullTimeLabel = ' (times untouched)'
if ($PullDatePickupTime -ne '') { $pullTimeLabel = " at $PullDatePickupTime" }
Write-Host ("Date policy: ADD picks up TODAY{0} / delivers TODAY+{1}; pull-date rows move the two pickup dates +{2}{3}; date-and-time rows move both pairs +{2} at {4} / {5}-{6}; other rows keep the ADD dates." -f
    $addPickupLabel, $AddDeliveryDay, $ModifyShiftDays, $pullTimeLabel, $DateChangePickupTime, $DateChangeDeliveryTime1, $DateChangeDeliveryTime2) -ForegroundColor Cyan
if (@($SheetDateOffsets).Count -gt 0) {
    Write-Host ("Sheet day offsets kept on: {0} - each MODIFY's dates are the ADD's policy dates plus the offset the sheet gives that message (stop 2 delivers a day after stop 1); the pull / date-and-time policy lands where the sheet moves the pickup pair." -f (($SheetDateOffsets | ForEach-Object { "'$_'" }) -join ', ')) -ForegroundColor Cyan
}
foreach ($line in $report) {
    $colour = 'Gray'
    if ($line -match ' ERROR: ') { $colour = 'Red' } elseif ($line -match ' NOTE: ') { $colour = 'Yellow' }
    Write-Host $line -ForegroundColor $colour
}

if ($errors.Count) {
    throw ("{0} row(s) could not be converted:`n  {1}" -f $errors.Count, ($errors -join "`n  "))
}
if ($seenIds.Count -eq 0) { throw 'no scenario rows found' }

if ($OutPath -eq '') {
    Write-Host ''
    Write-Host 'No -OutPath given: nothing written. Re-run with -OutPath scenarios.csv [-Force] to write the registry.' -ForegroundColor Cyan
    if ($familyBaselinesToWrite.Count -gt 0) {
        Write-Host ("Family baseline(s) not written either ({0}) - they are written with the registry." -f (@($familyBaselinesToWrite.Keys | Sort-Object) -join ', ')) -ForegroundColor Cyan
    }
    return
}
if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }
$text = ($lines -join "`r`n") + "`r`n"
[System.IO.File]::WriteAllText($OutPath, $text, (New-Object System.Text.UTF8Encoding($false)))

# A family that had no baseline file gets the sheet's first ADD record of
# that family - byte for byte, UTF-8 no BOM, no trailing newline, like every
# baseline (data, gitignored). Never overwrites one that exists.
foreach ($fn in @($familyBaselinesToWrite.Keys | Sort-Object)) {
    $bw = $familyBaselinesToWrite[$fn]
    if (Test-Path $bw.Path) { continue }
    $bdir = Split-Path $bw.Path -Parent
    if ($bdir -and -not (Test-Path $bdir)) { New-Item -ItemType Directory -Force -Path $bdir | Out-Null }
    Write-PayloadFile -Path $bw.Path -Content ([string]$bw.Record)
    Write-Host ("Wrote the {0} family baseline from the sheet's first {0} ADD: {1} ({2} chars)" -f $fn, $bw.Path, ([string]$bw.Record).Length) -ForegroundColor Green
}

# Prove the file loads exactly the way the generator will read it - each
# family's rows against that family's field map.
$mapsByFamily = @{ 'SSM' = $fieldMap }
foreach ($fn in @($familyContexts.Keys)) { $mapsByFamily[$fn] = $familyContexts[$fn].FieldMap }
$loaded = @(Import-HarnessScenarios -Path $OutPath -FieldMap $fieldMap -FieldMaps $mapsByFamily -Config $harnessConfig -IncludeDisabled)
Write-Host ''
Write-Host ("Wrote {0}: {1} row(s), all validated by the scenario loader." -f $OutPath, $loaded.Count) -ForegroundColor Green
