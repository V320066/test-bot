# tools/Import-ScenarioSheet.ps1: the owner's scenarios-template.xlsx is the
# SOURCE of scenarios.csv. Two guarantees:
#   A) the shipped registry is exactly what the tool derives from the sheet
#      (so a hand edit to scenarios.csv that the sheet does not carry fails)
#   B) a payload pair that differs OUTSIDE every fieldmap field is refused with
#      the offset, never silently absorbed
# The sheet is gitignored (real payloads), so A self-skips on clones without it.

$tool = Join-Path $RepoRoot 'tools/Import-ScenarioSheet.ps1'
$sheet = Join-Path $RepoRoot 'scenarios-template.xlsx'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))
$tpl = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))

if (Test-Path $sheet) {
    # The owner usually has the workbook open in Excel, which locks it against
    # OpenRead but not against a copy - read the copy (2026-09-24).
    $sheetCopy = Join-Path $TestTmp 'scenarios-template.xlsx'
    Copy-Item -Path $sheet -Destination $sheetCopy -Force
    $sheet = $sheetCopy
    It 'the shipped scenarios.csv is byte-for-byte what the tool derives from the owner sheet' {
        $out = Join-Path $TestTmp 'sheet-derived.csv'
        # -SetupWithAdd since 2026-09-24 (owner): on the two-stop DESTINATIONS
        # rows the second-stop MODIFY goes out in the setup round BEFORE the
        # status push - a stop sent after the push to TENDERED / TENDER_ACCEPTED
        # never attached (TODO.md 2026-09-22). FILL IN HERE rows are untouched.
        & $tool -SheetPath $sheet -OutPath $out -SetupWithAdd 6>$null
        $expected = [System.IO.File]::ReadAllText($out)
        $shipped = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scenarios.csv'))
        Assert-Equal $expected $shipped 'scenarios.csv must be regenerated from the sheet, not hand-edited'
    }

    It 'the sheet rows carry the shapes the registry relies on' {
        $all = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv') -FieldMap $fm)
        # Two sheets since 2026-09-07: FILL IN HERE (same destination, 27 rows)
        # then DESTINATIONS (different destination), numbered on from S28.
        $rows = @($all | Where-Object { $_.Description -like 'same destination - *' })
        # 27 on 2026-09-06; 26 since 2026-09-29 - the FILL IN HERE Load
        # Sequence row was REPLACED by the Sheet1 row of the same name.
        # 25 since the PDRY Swap PDCN(DRY>>Refer) row was replaced the same way (later on 2026-09-29),
        # 24 since its mirror replaced PDRY Swap PDCN(Refer>>DRY) too.
        Assert-Equal 24 $rows.Count '24 same-destination rows (FILL IN HERE; Load Sequence and both PDRY swaps now come from Sheet1)'
        $ids = @($rows | ForEach-Object { $_.ScenarioId })
        Assert-Equal 'S01_NON_ALC' $ids[0] 'ids are numbered in sheet order from the test_name'
        $dest = @($all | Where-Object { $_.Description -like 'different destination - *' })
        # Third sheet since 2026-09-29: Sheet1, the NORMAL-FLOW group (owner:
        # "first send add then change operational status and then send
        # modify") - ADD, push, MODIFY(s), never a setup message whatever the
        # import switches say. A row named like an earlier row replaces it
        # (same id); a new name is numbered on after DESTINATIONS.
        $normal = @($all | Where-Object { $_.Description -like 'normal flow*' })
        Assert-Equal $all.Count ($rows.Count + $dest.Count + $normal.Count) 'every row belongs to one of the three groups'
        foreach ($d in $dest) {
            Assert-True ($d.ActionSequence[0] -eq 'ADD' -and $d.ActionSequence.Count -ge 3) "$($d.ScenarioId): a destination row is one ADD then at least two MODIFYs"
        }
        Assert-True ($normal.Count -ge 1) 'the Sheet1 Load Sequence row is in the registry (2026-09-29)'
        foreach ($n in $normal) {
            Assert-True ($n.ActionSequence[0] -eq 'ADD' -and $n.ActionSequence.Count -ge 2) "$($n.ScenarioId): a normal-flow row is one ADD then at least one MODIFY"
            Assert-Equal '' ($n.SetupActions -join ';') "$($n.ScenarioId): a normal-flow row never has a setup message - the MODIFY follows the push"
        }
        # The Sheet1 row is named 'Load Sequence' like the FILL IN HERE row,
        # so it REPLACES it (owner: "dont create a new load sequence,
        # replace the 40 with the 27") - same id S27, same position, and
        # the shape is ADD, push, one MODIFY adding stop 2.
        $s27 = @($normal | Where-Object { $_.ScenarioId -eq 'S27_LOAD_SEQUENCE' })
        Assert-Equal 1 $s27.Count 'the Sheet1 row IS S27_LOAD_SEQUENCE (it replaced the FILL IN HERE row)'
        Assert-Equal 0 @($all | Where-Object { $_.ScenarioId -like '*LOAD_SEQUENCE' -and $_.ScenarioId -ne 'S27_LOAD_SEQUENCE' }).Count 'no second Load Sequence row (no S40)'
        Assert-Equal 'S27_LOAD_SEQUENCE' $all[26].ScenarioId 'S27 keeps its position in the CSV'
        Assert-Match $s27[0].Description 'replaces the ''FILL IN HERE'' row' 'the description says where it came from'
        Assert-Equal 'ADD;MODIFY' ($s27[0].ActionSequence -join ';') 'S27: one ADD, one MODIFY (the second destination), sent after the push'
        Assert-Match (Get-RowValue $s27[0].Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' 'S27: the MODIFY adds stop 2'
        # The owner's second Sheet1 pair (later on 2026-09-29): the PDRY
        # dry -> reefer swap, replacing the FILL IN HERE row in place. Its
        # statuses cell is '.', so it KEEPS the replaced row's TENDERED +
        # TENDER_ACCEPTED (owner: "i dont want pdry in open and planned").
        $s23 = @($normal | Where-Object { $_.ScenarioId -eq 'S23_PDRY_SWAP_PDCN_DRY_REFER' })
        Assert-Equal 1 $s23.Count 'the PDRY Swap DRY>>Refer row comes from Sheet1 and is still S23'
        Assert-Equal 'S23_PDRY_SWAP_PDCN_DRY_REFER' $all[22].ScenarioId 'S23 keeps its position in the CSV'
        Assert-Equal 'ADD;MODIFY;MODIFY2' ($s23[0].ActionSequence -join ';') 'S23: ADD, the swap MODIFY, the MODIFY2 that empties the extra leg'
        Assert-Equal 'TENDERED;TENDER_ACCEPTED' ($s23[0].ApplicableStatuses -join ';') 'S23 stays a Tendered / Tender Accepted test, inherited from the replaced row'
        Assert-Equal 9 @($all | Where-Object { ($_.ApplicableStatuses -join ';') -eq 'TENDERED;TENDER_ACCEPTED' }).Count 'still nine PDRY/RDRY two-status rows across the registry'
        # S22 (owner, 2026-09-29: "is it possible to replicate this ... both
        # tendered and tender accepted, just tell how and then go"): a
        # SYNTHETIC mirror of the S23 pair - reefer-leg ADD, MODIFY to dry
        # with two legs, MODIFY2 empties the reefer leg - on Sheet1 under the
        # S22 test_name, so it replaced S22 in place, same two statuses.
        $s22 = @($normal | Where-Object { $_.ScenarioId -eq 'S22_PDRY_SWAP_PDCN_REFER_DRY' })
        Assert-Equal 1 $s22.Count 'the PDRY Swap Refer>>DRY row comes from Sheet1 and is still S22'
        Assert-Equal 'S22_PDRY_SWAP_PDCN_REFER_DRY' $all[21].ScenarioId 'S22 keeps its position in the CSV'
        Assert-Equal 'ADD;MODIFY;MODIFY2' ($s22[0].ActionSequence -join ';')
        Assert-Equal 'TENDERED;TENDER_ACCEPTED' ($s22[0].ApplicableStatuses -join ';') 'S22 stays a Tendered / Tender Accepted test'
        Assert-Match $s22[0].Description 'SYNTHETIC mirror' 'the description says the pair is synthetic, not a real export'
        Assert-Match (Get-RowValue $s22[0].Row0 'fields') '(^|;)COMMODITY_CODE=R(;|$)' 'S22: the ADD is reefer'
        Assert-Match (Get-RowValue $s22[0].Row0 'modify_fields') '(^|;)COMMODITY_CODE=D(;|$)' 'S22: the MODIFY swaps to dry'
        Assert-Match (Get-RowValue $s22[0].Row0 'modify2_fields') '^PDCN2_SLOT=' 'S22: MODIFY2 only empties the second leg'
        Assert-Match (Get-RowValue $s23[0].Row0 'modify_fields') '(^|;)COMMODITY_CODE=R(;|$)' 'S23: the MODIFY swaps the commodity to reefer'
        $modOnly = @($rows | Where-Object { ($_.ActionSequence -join ';') -eq 'MODIFY' })
        Assert-Equal 1 $modOnly.Count 'one MODIFY-only row (ADD using MODIFY)'
        Assert-Equal 'PLANNED' ($modOnly[0].ApplicableStatuses -join ';')
        $twoStatus = @($rows | Where-Object { ($_.ApplicableStatuses -join ';') -eq 'TENDERED;TENDER_ACCEPTED' })
        Assert-Equal 7 $twoStatus.Count 'the PDRY/RDRY rows still on FILL IN HERE run at Tendered and Tender Accepted only (S22 and S23 moved to Sheet1 on 2026-09-29, same statuses)'
        $mod2 = @($rows | Where-Object { $_.ActionSequence -contains 'MODIFY2' })
        Assert-Equal 4 $mod2.Count 'the four non-PDRY swap rows on FILL IN HERE carry a MODIFY2 (Load Sequence lost its MODIFY2; S22 and S23 moved to Sheet1 on 2026-09-29)'
        $invalid = @($all | Where-Object { $_.AllowInvalidDates })
        Assert-Equal 0 $invalid.Count 'the date policy never needs allow_invalid_dates'
        foreach ($r in $all) {
            $spec = Get-RowValue $r.Row0 'fields'
            Assert-True ($spec -notmatch 'DATE_197=') "$($r.ScenarioId): DATE_197 is derived, never copied from the sheet"
            Assert-Match $spec 'PICKUP_DATE_1=\{\{TODAY\}\};PICKUP_DATE_2=\{\{TODAY\}\};DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\}' "$($r.ScenarioId): every ADD picks up TODAY and delivers TODAY+7 (owner rule 2026-09-06)"
            Assert-True ($spec -notmatch 'SHIP_NUM_') "$($r.ScenarioId): shipment ids are stamped, not copied"
            $kind = 'none'
            # Mirrors the tool's Get-DateKind on the names the sheets use:
            # "Pull Date" rows, then "Pickup Delivery" / "Date and time" rows.
            if ($r.ScenarioId -match 'PULL') { $kind = 'pull' } elseif ($r.ScenarioId -match 'PICK|DATE') { $kind = 'datetime' }
            # (normal-flow rows follow the same-destination date rules: ADD dates kept)
            $isDd = ($r.Description -like 'different destination - *')
            if (-not $isDd) {
                # Same-destination rows: the date policy sits on the (only)
                # first MODIFY and the pairs are the whole MODIFY; no other
                # message moves a date.
                $mod = Get-RowValue $r.Row0 'modify_fields'
                switch ($kind) {
                    'pull'     { Assert-Match $mod '^PICKUP_DATE_1=\{\{TODAY\+2\}\};PICKUP_DATE_2=\{\{TODAY\+2\}\};DATE_197=\{\{TODAY\}\}$' "$($r.ScenarioId): pull-date MODIFY = the two pickup dates +2 with the pull date pinned at the ADD's, times and delivery untouched" }
                    'datetime' { Assert-Match $mod '^PICKUP_DATE_1=\{\{TODAY\+2\}\};PICKUP_DATE_2=\{\{TODAY\+2\}\};PICKUP_TIME_1=120000;PICKUP_TIME_2=120000;DELIVERY_DATE_1=\{\{TODAY\+9\}\};DELIVERY_DATE_2=\{\{TODAY\+9\}\};DELIVERY_TIME_1=060000;DELIVERY_TIME_2=060100$' "$($r.ScenarioId): date-and-time MODIFY = both pairs +2 with the set times" }
                    default    { Assert-True ($mod -notmatch '_DATE_') "$($r.ScenarioId): a non-date row never moves a date (S07 / S27 sheet moves dropped)" }
                }
                foreach ($n in 2..5) {
                    Assert-True ((Get-RowValue $r.Row0 "modify${n}_fields") -notmatch '_DATE_') "$($r.ScenarioId): only the first MODIFY ever moves a date (modify${n}_fields)"
                }
            } else {
                # DESTINATIONS rows keep the sheet's day offsets (2026-09-22):
                # the stop-2 message delivers a day after stop 1 (TODAY+8)
                # with the ADD's pickup; a message going back to stop 1
                # delivers TODAY+7 again; only the date tests move a pickup,
                # and they do it where the sheet does - the stop-1 change
                # (MODIFY2) and the stop-2 change (MODIFY3).
                $m1 = Get-RowValue $r.Row0 'modify_fields'
                Assert-Match $m1 '(^|;)LOAD_SEQ_130=002(;|$)' "$($r.ScenarioId): the first MODIFY carries stop 2"
                Assert-Match $m1 '(^|;)DELIVERY_DATE_1=\{\{TODAY\+8\}\};DELIVERY_DATE_2=\{\{TODAY\+8\}\}(;|$)' "$($r.ScenarioId): stop 2 delivers the day after stop 1, as the sheet has it"
                Assert-True ($m1 -notmatch 'PICKUP_DATE_') "$($r.ScenarioId): the stop-2 message keeps the ADD's pickup"
                foreach ($n in 2..5) {
                    $v = Get-RowValue $r.Row0 "modify${n}_fields"
                    if (-not $v) { continue }
                    # (on the date-and-time row the policy owns that message's delivery: TODAY+9)
                    if ($kind -ne 'datetime' -and $v -match '(^|;)LOAD_SEQ_130=001(;|$)') { Assert-Match $v '(^|;)DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\}(;|$)' "$($r.ScenarioId) modify${n}: back on stop 1 the delivery is TODAY+7 again" }
                    if ($kind -eq 'none') { Assert-True ($v -notmatch 'PICKUP_DATE_') "$($r.ScenarioId) modify${n}: a non-date row never moves a pickup" }
                }
                $m2 = Get-RowValue $r.Row0 'modify2_fields'
                $m3 = Get-RowValue $r.Row0 'modify3_fields'
                switch ($kind) {
                    'pull' {
                        Assert-Match $m2 '^PICKUP_DATE_1=\{\{TODAY\+2\}\};PICKUP_DATE_2=\{\{TODAY\+2\}\};DATE_197=\{\{TODAY\}\}(;|$)' "$($r.ScenarioId): the pull-date policy is on the stop-1 change (MODIFY2), where the sheet moves the pickup"
                        Assert-Match $m3 '(^|;)DELIVERY_DATE_1=\{\{TODAY\+8\}\}' "$($r.ScenarioId): the stop-2 change keeps stop 2's later delivery"
                        Assert-True ($m3 -notmatch 'PICKUP_DATE_') "$($r.ScenarioId): MODIFY3 inherits the moved pickup from MODIFY2 (the specs stack)"
                    }
                    'datetime' {
                        Assert-Match $m2 '^PICKUP_DATE_1=\{\{TODAY\+2\}\};PICKUP_DATE_2=\{\{TODAY\+2\}\};PICKUP_TIME_1=120000;PICKUP_TIME_2=120000;DELIVERY_DATE_1=\{\{TODAY\+9\}\};DELIVERY_DATE_2=\{\{TODAY\+9\}\};DELIVERY_TIME_1=060000;DELIVERY_TIME_2=060100(;|$)' "$($r.ScenarioId): the date-and-time policy is on the stop-1 change (MODIFY2)"
                        Assert-True ($m3 -notmatch '_DATE_') "$($r.ScenarioId): MODIFY3 inherits the moved pairs"
                    }
                }
            }
            # 2026-09-24 (owner): on the DESTINATIONS rows the second stop
            # goes out in the SETUP round before the status push (a stop
            # sent after the push to TENDERED / TENDER_ACCEPTED never
            # attached - TODO.md 2026-09-22). Still the sheet's Action: no
            # stop-add (the 2026-09-14 Action ADD dropped the loads to OPEN).
            # The load-sequence rows sent EVERY MODIFY as setup from
            # 2026-09-24 evening (-SetupAllOn) - S27 until the owner moved it
            # to Sheet1 on 2026-09-29, S39 until 2026-09-30 evening ("send
            # add then do operational status change then send all the modify
            # in modify stage ... together with other modify"). Both are the
            # NORMAL flow now: S27 by sheet, S39 by name (-NormalFlowOn,
            # default '*LOAD*SEQUENCE*') - ADD, push, then the MODIFY(s).
            # Other FILL IN HERE rows stay the normal flow as ever.
            $isNormal = ($r.Description -like 'normal flow*') -or ($r.ScenarioId -like '*LOAD*SEQUENCE*')
            if ($isNormal) {
                Assert-Equal '' ($r.SetupActions -join ';') "$($r.ScenarioId): a normal-flow row has no setup message"
                if ($r.ScenarioId -eq 'S39_DD_LOAD_STOP_SEQUENCE') {
                    Assert-Equal 'ADD;MODIFY;MODIFY2' ($r.ActionSequence -join ';') 'S39: ADD, stop 2, stop 3 - both MODIFYs in the MODIFY phase'
                    Assert-Match (Get-RowValue $r.Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' 'S39: the MODIFY is stop 2'
                    Assert-Match (Get-RowValue $r.Row0 'modify2_fields') '(^|;)LOAD_SEQ_130=003(;|$)' 'S39: MODIFY2 is stop 3'
                }
            } elseif ($isDd) {
                Assert-Equal 'MODIFY' ($r.SetupActions -join ';') "$($r.ScenarioId): the stop-2 MODIFY is setup (-SetupWithAdd)"
                Assert-Match (Get-RowValue $r.Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' "$($r.ScenarioId): the first MODIFY carries stop 2"
            } else {
                Assert-Equal '' ($r.SetupActions -join ';') "$($r.ScenarioId): no setup message outside the DD rows"
            }
            Assert-Equal '' ($r.StopAddActions -join ';') "$($r.ScenarioId): no stop-add - the sheet's Action"
        }
        # The origin-change rows carry the owner's replacement destinations
        # (2026-09-14): 21200 -> 30500 on S04 (the baseline's own
        # destination, so no DESTINATION pair on the ADD), 10275 / 10261 ->
        # 30500 / 21200 on S30.
        $s04 = @($all | Where-Object { $_.ScenarioId -eq 'S04_ORIGIN' })[0]
        Assert-True ((Get-RowValue $s04.Row0 'fields') -notmatch 'DESTINATION=21200') 'S04 no longer targets 21200'
        $s30 = @($all | Where-Object { $_.ScenarioId -eq 'S30_DD_ORIGIN' })[0]
        Assert-True ((Get-RowValue $s30.Row0 'fields') -notmatch 'DESTINATION=') 'S30 stop 1 is the baseline destination (30500)'
        Assert-Match (Get-RowValue $s30.Row0 'modify_fields') '(^|;)DESTINATION=21200(;|$)' 'S30 stop 2 -> 21200'
        Assert-Match (Get-RowValue $s30.Row0 'modify2_fields') '(^|;)DESTINATION=30500(;|$)' 'S30 stop 1 change -> 30500'
        $s28 = @($all | Where-Object { $_.ScenarioId -eq 'S28_DD_ALCHOHOL_CHANGE' })[0]
        Assert-Match (Get-RowValue $s28.Row0 'modify_fields') '(^|;)DESTINATION=10261(;|$)' 'a non-origin DD row keeps the sheet destinations'
    }
}

# ---- B: refusal on an unexplained byte (no sheet needed) -------------------
# Build a one-row workbook in the sandbox: the minimum .xlsx Excel would
# write (workbook, rels, one sheet with inline strings, content types).
function New-TestWorkbook {
    # -ModTexts: the MODIFY payloads in order (modify_payload, modify2 ...);
    # an empty string leaves that cell blank, which is how a gap is probed.
    param([string]$Path, [string]$AddText, [string]$ModText, [string]$TestName = 'Probe row', [string[]]$ModTexts = @(),
          # The sheet's name decides the group prefix and (2026-09-22)
          # whether the sheet's day offsets are kept: DESTINATIONS keeps them.
          [string]$SheetName = 'FILL IN HERE', [string]$WhatChanges = 'destination',
          # A second one-row sheet (2026-09-29, the normal-flow replace rule):
          # @{ Name; TestName; AddText; ModTexts; WhatChanges }.
          [hashtable]$SecondSheet = $null)
    if ($ModTexts.Count -eq 0) { $ModTexts = @($ModText) }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path $Path) { Remove-Item $Path -Force }
    $zip = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $esc = { param($s) [System.Security.SecurityElement]::Escape($s) }
        $sheetTag = '<sheet name="' + (& $esc $SheetName) + '" sheetId="1" r:id="rId1"/>'
        $relTag = '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        $ctTag = '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        if ($SecondSheet) {
            $sheetTag += '<sheet name="' + (& $esc ([string]$SecondSheet.Name)) + '" sheetId="2" r:id="rId2"/>'
            $relTag += '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>'
            $ctTag += '<Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        }
        $parts = @{
            '[Content_Types].xml' = '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>' + $ctTag + '</Types>'
            '_rels/.rels' = '<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
            'xl/workbook.xml' = '<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>' + $sheetTag + '</sheets></workbook>'
            'xl/_rels/workbook.xml.rels' = '<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' + $relTag + '</Relationships>'
        }
        # The DESTINATIONS layout (2026-09-07): modify_payload .. modify5_payload in E..I.
        $buildSheet = {
            param([string]$tn, [string]$wc, [string]$addText, [string[]]$modTexts, [string]$statusText = 'Tendered , Tender Accepted')
            $modCells = ''
            for ($k = 0; $k -lt $modTexts.Count -and $k -lt 5; $k++) {
                if ($modTexts[$k] -eq '') { continue }
                $modCells += '<c r="' + [char]([int][char]'E' + $k) + '2" t="inlineStr"><is><t>' + (& $esc $modTexts[$k]) + '</t></is></c>'
            }
            return ('<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>' +
                '<row r="1"><c r="A1" t="inlineStr"><is><t>test_name</t></is></c><c r="B1" t="inlineStr"><is><t>Single or multi PDCNS</t></is></c><c r="C1" t="inlineStr"><is><t>what_changes</t></is></c><c r="D1" t="inlineStr"><is><t>add_payload</t></is></c><c r="E1" t="inlineStr"><is><t>modify_payload</t></is></c><c r="F1" t="inlineStr"><is><t>modify2_payload (optional)</t></is></c><c r="G1" t="inlineStr"><is><t>modify3_payload (optional)</t></is></c><c r="H1" t="inlineStr"><is><t>modify4_payload (optional)</t></is></c><c r="I1" t="inlineStr"><is><t>modify5_payload (optional)</t></is></c><c r="J1" t="inlineStr"><is><t>statuses (optional)</t></is></c><c r="K1" t="inlineStr"><is><t>notes</t></is></c></row>' +
                '<row r="2"><c r="A2" t="inlineStr"><is><t>' + (& $esc $tn) + '</t></is></c><c r="B2" t="inlineStr"><is><t>Multi</t></is></c><c r="C2" t="inlineStr"><is><t>' + (& $esc $wc) + '</t></is></c>' +
                '<c r="D2" t="inlineStr"><is><t>' + (& $esc $addText) + '</t></is></c>' + $modCells +
                '<c r="J2" t="inlineStr"><is><t>' + (& $esc $statusText) + '</t></is></c></row>' +
                '</sheetData></worksheet>')
        }
        $parts['xl/worksheets/sheet1.xml'] = (& $buildSheet $TestName $WhatChanges $AddText $ModTexts)
        if ($SecondSheet) {
            $wc2 = 'destination'; if ($SecondSheet.ContainsKey('WhatChanges')) { $wc2 = [string]$SecondSheet.WhatChanges }
            $st2 = 'Tendered , Tender Accepted'; if ($SecondSheet.ContainsKey('Statuses')) { $st2 = [string]$SecondSheet.Statuses }
            $parts['xl/worksheets/sheet2.xml'] = (& $buildSheet ([string]$SecondSheet.TestName) $wc2 ([string]$SecondSheet.AddText) @($SecondSheet.ModTexts) $st2)
        }
        foreach ($name in $parts.Keys) {
            $entry = $zip.CreateEntry($name)
            $w = New-Object System.IO.StreamWriter($entry.Open(), (New-Object System.Text.UTF8Encoding($false)))
            try { $w.Write([string]$parts[$name]) } finally { $w.Dispose() }
        }
    } finally { $zip.Dispose() }
}

function New-SheetPayload {
    param([string]$Action, [string]$Record)
    return (New-EnvelopeXml -Template $tpl -SenderId 'SSM' -DestinationId 'ITM' -Action $Action -Record $Record)
}

It 'a synthetic one-row workbook converts to a row whose fields are the diff, dates by policy, statuses parsed' {
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '21200'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'PICKUP_DATE_1' -Value '20260901'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'PICKUP_DATE_2' -Value '20260901'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DELIVERY_DATE_1' -Value '20260905'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DELIVERY_DATE_2' -Value '20260905'
    $modRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DESTINATION' -Value '30500'
    # The sheet's MODIFY also moves the pickup - a non-date row, so that is dropped.
    $modRec = Set-RecordField -Record $modRec -FieldMap $fm -Name 'PICKUP_DATE_1' -Value '20261001'
    $wb = Join-Path $TestTmp 'probe.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $modRec)
    $out = Join-Path $TestTmp 'probe.csv'
    & $tool -SheetPath $wb -OutPath $out -StartNumber 40 6>$null
    $rows = @(Import-HarnessScenarios -Path $out -FieldMap $fm)
    Assert-Equal 1 $rows.Count
    Assert-Equal 'S40_PROBE_ROW' $rows[0].ScenarioId 'id from the test_name, numbered from -StartNumber'
    Assert-Equal 'TENDERED;TENDER_ACCEPTED' ($rows[0].ApplicableStatuses -join ';') 'statuses parsed from the sheet wording'
    $fields = Get-RowValue $rows[0].Row0 'fields'
    Assert-Match $fields 'PICKUP_DATE_1=\{\{TODAY\}\};PICKUP_DATE_2=\{\{TODAY\}\};DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\}' 'dates by policy, not from the sheet'
    Assert-Match $fields '(^|;)DESTINATION=21200($|;)' 'the ADD differs from the baseline in the destination'
    Assert-True ($fields -notmatch 'SHIP_NUM_|DATE_197') 'ids and the derived pull date are never copied'
    Assert-Equal 'DESTINATION=30500' (Get-RowValue $rows[0].Row0 'modify_fields') 'the MODIFY diff is exactly the destination - the sheet date move is dropped'
}

It 'a row named as a pull-date or date-and-time test gets the policy MODIFY, and -ModifyShiftDays is honoured' {
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'PICKUP_DATE_1' -Value '20260901'
    $wb = Join-Path $TestTmp 'probe-pull.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $addRec) -TestName 'My Pull Date case'
    $out = Join-Path $TestTmp 'probe-pull.csv'
    & $tool -SheetPath $wb -OutPath $out -ModifyShiftDays 3 6>$null
    $rows = @(Import-HarnessScenarios -Path $out -FieldMap $fm)
    # DATE_197 is pinned at the ADD's value on a pull-date MODIFY: that is
    # what every real pull-date MODIFY in payloads/raw does (2026-09-14).
    Assert-Equal 'PICKUP_DATE_1={{TODAY+3}};PICKUP_DATE_2={{TODAY+3}};DATE_197={{TODAY}}' (Get-RowValue $rows[0].Row0 'modify_fields') 'pull-date MODIFY from the policy alone, times untouched, pull date pinned'
    & $tool -SheetPath $wb -OutPath $out -Force -PullDatePickupTime 110000 6>$null
    $rows = @(Import-HarnessScenarios -Path $out -FieldMap $fm)
    Assert-Equal 'PICKUP_DATE_1={{TODAY+2}};PICKUP_DATE_2={{TODAY+2}};PICKUP_TIME_1=110000;PICKUP_TIME_2=110000;DATE_197={{TODAY}}' (Get-RowValue $rows[0].Row0 'modify_fields') '-PullDatePickupTime opts a time change back in'
}

It 'a two-stop row is plain MODIFYs by default; -StopAddAction ADD / -SetupWithAdd give the 2026-09-14 shape; the origin rows get replacement destinations' {
    # ADD stop 1 (seq 001), MODIFY stop 2 (seq 002), MODIFY2 stop 1 changed,
    # MODIFY3 stop 2 changed: the owner's two-stop shape.
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '10275'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'LOAD_SEQ_130' -Value '001'
    $stop2  = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DESTINATION' -Value '10261'
    $stop2  = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'LOAD_SEQ_130' -Value '002'
    # Flip the flag relative to the baseline (real data - never assume Y).
    $flip = 'N'; if ((Get-RecordField $baseline $fm 'NON_ALC_FLAG') -eq 'N') { $flip = 'Y' }
    $stop1b = Set-RecordField -Record $addRec -FieldMap $fm -Name 'NON_ALC_FLAG' -Value $flip
    $stop2b = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'NON_ALC_FLAG' -Value $flip
    $wb = Join-Path $TestTmp 'probe-stops.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'DD Alc flag' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2b))
    $out = Join-Path $TestTmp 'probe-stops.csv'
    # Defaults = the normal flow (owner, 2026-09-15): the stop-2 MODIFY is
    # an ordinary MODIFY after the push, Action MODIFY as the sheet says.
    & $tool -SheetPath $wb -OutPath $out -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' ($r.ActionSequence -join ';')
    Assert-Equal '' ($r.SetupActions -join ';') 'no setup message by default'
    Assert-Equal '' ($r.StopAddActions -join ';') 'no stop-add by default - the sheet''s Action stands'
    Assert-Match (Get-RowValue $r.Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' 'the first MODIFY carries stop 2'
    $m2 = Get-RowValue $r.Row0 'modify2_fields'
    Assert-Match $m2 ('(^|;)NON_ALC_FLAG=' + $flip + '(;|$)') 'MODIFY2 carries the change'
    Assert-Match $m2 '(^|;)DESTINATION=10275(;|$)' 'MODIFY2 is the diff from the message before it (back to stop 1)'
    Assert-Match $m2 '(^|;)LOAD_SEQ_130=001(;|$)'

    # The 2026-09-14 shape is still one switch away: -SetupWithAdd makes
    # the leading stop-add a SETUP message (sent with the ADD, before the
    # push), -StopAddAction ADD stamps Action ADD on every stop-add.
    & $tool -SheetPath $wb -OutPath $out -Force -SetupWithAdd -StopAddAction ADD -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-Equal 'MODIFY' ($r.SetupActions -join ';') '-SetupWithAdd: the stop-2 message is setup'
    Assert-Equal 'MODIFY' ($r.StopAddActions -join ';') '-StopAddAction ADD: and goes out as an ADD, like the raw export add_2_destination_02'
    Assert-Match (Get-RowValue $r.Row0 'modify2_fields') '(^|;)DESTINATION=10275(;|$)' 'the diffs are unchanged by the switches'
    # Each switch on its own.
    & $tool -SheetPath $wb -OutPath $out -Force -SetupWithAdd -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-Equal 'MODIFY' ($r.SetupActions -join ';') 'setup does not depend on the action'
    Assert-Equal '' ($r.StopAddActions -join ';') 'default action MODIFY: no stop-add'
    & $tool -SheetPath $wb -OutPath $out -Force -StopAddAction ADD -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-Equal '' ($r.SetupActions -join ';') 'no setup without -SetupWithAdd'
    Assert-Equal 'MODIFY' ($r.StopAddActions -join ';') 'but the stop-add is an ADD on the wire'

    # A row whose ONLY MODIFY adds the stop keeps it as the test even with
    # -SetupWithAdd (nothing would be left to send after the push otherwise).
    $wb2 = Join-Path $TestTmp 'probe-onestop.xlsx'
    New-TestWorkbook -Path $wb2 -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'Add second destination' -ModText (New-SheetPayload 'MODIFY' $stop2)
    $out2 = Join-Path $TestTmp 'probe-onestop.csv'
    & $tool -SheetPath $wb2 -OutPath $out2 -SetupWithAdd -StopAddAction ADD -OriginTestDestinations @{} 6>$null
    $r2 = @(Import-HarnessScenarios -Path $out2 -FieldMap $fm)[0]
    Assert-Equal '' ($r2.SetupActions -join ';') 'no setup when the stop-add is the test'
    Assert-Equal 'MODIFY' ($r2.StopAddActions -join ';') 'but still an ADD on the wire'

    # A load-sequence row by NAME (owner, 2026-09-30 evening: -NormalFlowOn,
    # default '*LOAD*SEQUENCE*') is the normal flow whatever the switches
    # say - ADD, push, then every MODIFY in the MODIFY phase, no setup, the
    # sheet's Action. The 2026-09-24 all-setup shape is one switch away:
    # -NormalFlowOn @() -SetupAllOn '*LOAD*SEQUENCE*' (with -SetupWithAdd).
    $wb4 = Join-Path $TestTmp 'probe-loadseq.xlsx'
    New-TestWorkbook -Path $wb4 -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'DD Load Stop Sequence' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2b))
    $out4 = Join-Path $TestTmp 'probe-loadseq.csv'
    $log4 = (& $tool -SheetPath $wb4 -OutPath $out4 -SetupWithAdd -OriginTestDestinations @{} 6>&1 | Out-String)
    $r4 = @(Import-HarnessScenarios -Path $out4 -FieldMap $fm)[0]
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' ($r4.ActionSequence -join ';') 'a load-sequence row by name: ADD then three MODIFYs'
    Assert-Equal '' ($r4.SetupActions -join ';') 'no setup message - the normal flow by name, even with -SetupWithAdd'
    Assert-Equal '' ($r4.StopAddActions -join ';') 'still the sheet''s Action'
    Assert-Match $log4 'normal-flow row by name \(-NormalFlowOn\)' 'the report says why the switch did not apply'
    & $tool -SheetPath $wb4 -OutPath $out4 -Force -SetupWithAdd -NormalFlowOn @() -SetupAllOn '*LOAD*SEQUENCE*' -OriginTestDestinations @{} 6>$null
    $r4 = @(Import-HarnessScenarios -Path $out4 -FieldMap $fm)[0]
    Assert-Equal 'MODIFY;MODIFY2;MODIFY3' ($r4.SetupActions -join ';') '-NormalFlowOn @() -SetupAllOn ''*LOAD*SEQUENCE*'': the 2026-09-24 all-setup shape'
    & $tool -SheetPath $wb4 -OutPath $out4 -Force -SetupWithAdd -NormalFlowOn @() -OriginTestDestinations @{} 6>$null
    $r4 = @(Import-HarnessScenarios -Path $out4 -FieldMap $fm)[0]
    Assert-Equal 'MODIFY' ($r4.SetupActions -join ';') '-NormalFlowOn @() alone: an ordinary two-stop row, the leading stop-add is setup'
    & $tool -SheetPath $wb4 -OutPath $out4 -Force -OriginTestDestinations @{} 6>$null
    $r4 = @(Import-HarnessScenarios -Path $out4 -FieldMap $fm)[0]
    Assert-Equal '' ($r4.SetupActions -join ';') 'no -SetupWithAdd: no setup either way'

    # A NORMAL-FLOW sheet (owner, 2026-09-29: Sheet1 - "first send add then
    # change operational status and then send modify"): the same
    # load-sequence row pasted there is ADD, push, MODIFY(s) - no setup, no
    # stop-add - whatever the switches say. Read by default when the
    # workbook has it; -NormalFlowSheets @() makes it an ordinary sheet.
    $wb5 = Join-Path $TestTmp 'probe-normalflow.xlsx'
    New-TestWorkbook -Path $wb5 -SheetName 'Sheet1' -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'Load Sequence' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2b))
    $out5 = Join-Path $TestTmp 'probe-normalflow.csv'
    $log5 = @(& $tool -SheetPath $wb5 -SheetName Sheet1 -OutPath $out5 -SetupWithAdd -StopAddAction ADD -OriginTestDestinations @{} 6>&1) -join "`n"
    $r5 = @(Import-HarnessScenarios -Path $out5 -FieldMap $fm)[0]
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' ($r5.ActionSequence -join ';') 'the chain is intact'
    Assert-Equal '' ($r5.SetupActions -join ';') 'Sheet1: no setup message even for a load-sequence name under -SetupWithAdd'
    Assert-Equal '' ($r5.StopAddActions -join ';') 'Sheet1: the sheet''s Action even under -StopAddAction ADD'
    Assert-Match $r5.Description '^normal flow' 'the group names the flow'
    Assert-Match $log5 'normal-flow sheet: ADD, status push, then the MODIFY' 'the report says the switches were set aside'
    Assert-Match (Get-RowValue $r5.Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' 'the first MODIFY still carries stop 2'
    & $tool -SheetPath $wb5 -SheetName Sheet1 -OutPath $out5 -Force -SetupWithAdd -NormalFlowSheets @() -OriginTestDestinations @{} 6>$null
    $r5 = @(Import-HarnessScenarios -Path $out5 -FieldMap $fm)[0]
    Assert-Equal '' ($r5.SetupActions -join ';') '-NormalFlowSheets @(): Sheet1 is an ordinary sheet, but a load-sequence NAME is still the normal flow (-NormalFlowOn, 2026-09-30 evening)'
    & $tool -SheetPath $wb5 -SheetName Sheet1 -OutPath $out5 -Force -SetupWithAdd -NormalFlowSheets @() -NormalFlowOn @() -SetupAllOn '*LOAD*SEQUENCE*' -OriginTestDestinations @{} 6>$null
    $r5 = @(Import-HarnessScenarios -Path $out5 -FieldMap $fm)[0]
    Assert-Equal 'MODIFY;MODIFY2;MODIFY3' ($r5.SetupActions -join ';') '-NormalFlowSheets @() -NormalFlowOn @() -SetupAllOn: an ordinary sheet and the 2026-09-24 all-setup rule'

    # THE REPLACE RULE (owner, 2026-09-29: "dont create a new load sequence,
    # replace the 40 with the 27"): a Sheet1 row named like a row on an
    # earlier sheet takes that row's id and position; the earlier row is
    # dropped. A different name is a new row, numbered on. Outside a
    # normal-flow sheet a repeated name is still an error.
    $wb6 = Join-Path $TestTmp 'probe-replace.xlsx'
    New-TestWorkbook -Path $wb6 -SheetName 'FILL IN HERE' -TestName 'Load Sequence' -AddText (New-SheetPayload 'ADD   ' $addRec) `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2)) `
        -SecondSheet @{ Name = 'Sheet1'; TestName = 'load sequence'; AddText = (New-SheetPayload 'ADD   ' $stop1b); ModTexts = @((New-SheetPayload 'MODIFY' $stop2b)); Statuses = '.' }
    $out6 = Join-Path $TestTmp 'probe-replace.csv'
    $log6 = @(& $tool -SheetPath $wb6 -OutPath $out6 -StartNumber 27 -SetupWithAdd -OriginTestDestinations @{} 6>&1) -join "`n"
    $r6 = @(Import-HarnessScenarios -Path $out6 -FieldMap $fm)
    Assert-Equal 1 $r6.Count 'one row: the Sheet1 row replaced the FILL IN HERE row instead of adding a second one'
    Assert-Equal 'S27_LOAD_SEQUENCE' $r6[0].ScenarioId 'same id (the slug match is case-insensitive, like every slug)'
    Assert-Equal 'ADD;MODIFY' ($r6[0].ActionSequence -join ';') 'the replacement''s own chain: ADD then one MODIFY'
    Assert-Equal '' ($r6[0].SetupActions -join ';') 'and the normal flow - no setup, even under -SetupWithAdd with a load-sequence name'
    Assert-Match $r6[0].Description '^normal flow.*replaces the ''FILL IN HERE'' row' 'the description records the replacement'
    Assert-Match (Get-RowValue $r6[0].Row0 'modify_fields') '(^|;)LOAD_SEQ_130=002(;|$)' 'the MODIFY is the Sheet1 one (stop 2)'
    Assert-Match $log6 'replaces S27_LOAD_SEQUENCE from sheet ''FILL IN HERE''' 'the report says so'
    # A replacement keeps the replaced row's statuses when its own cell is
    # '.' or blank (owner, 2026-09-29: "i dont want pdry in open and
    # planned"), and its description body when Sheet1 has no what_changes.
    Assert-Equal 'TENDERED;TENDER_ACCEPTED' ($r6[0].ApplicableStatuses -join ';') 'statuses inherited from the replaced row (the Sheet1 cell was ".")'
    Assert-Match $log6 'statuses kept from the replaced row' 'and the report says so'
    Assert-Match $r6[0].Description 'Multi PDCN - destination' 'the description body is inherited too'
    Assert-Match $log6 "'FILL IN HERE' \(0\) \+ 'Sheet1' \(1\)" 'the per-sheet counts move with the row'
    # A different name on Sheet1 is simply a new row after the others.
    New-TestWorkbook -Path $wb6 -SheetName 'FILL IN HERE' -TestName 'Load Sequence' -AddText (New-SheetPayload 'ADD   ' $addRec) `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2)) `
        -SecondSheet @{ Name = 'Sheet1'; TestName = 'Second stop plain'; AddText = (New-SheetPayload 'ADD   ' $stop1b); ModTexts = @((New-SheetPayload 'MODIFY' $stop2b)) }
    & $tool -SheetPath $wb6 -OutPath $out6 -Force -StartNumber 27 -SetupWithAdd -OriginTestDestinations @{} 6>$null
    $r6 = @(Import-HarnessScenarios -Path $out6 -FieldMap $fm)
    Assert-Equal 'S27_LOAD_SEQUENCE;S28_SECOND_STOP_PLAIN' (@($r6 | ForEach-Object { $_.ScenarioId }) -join ';') 'a new name is a new row, numbered on'
    Assert-Equal '' ($r6[0].SetupActions -join ';') 'a FILL IN HERE load-sequence row is the normal flow by name (-NormalFlowOn) when nothing replaces it (all-setup until 2026-09-30 evening)'
    # The same name twice on ordinary sheets is still refused.
    New-TestWorkbook -Path $wb6 -SheetName 'FILL IN HERE' -TestName 'Load Sequence' -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $stop2) `
        -SecondSheet @{ Name = 'DESTINATIONS'; TestName = 'Load Sequence'; AddText = (New-SheetPayload 'ADD   ' $addRec); ModTexts = @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b)) }
    $threw = ''
    try { & $tool -SheetPath $wb6 -OutPath $out6 -Force -StartNumber 27 -OriginTestDestinations @{} 6>$null } catch { $threw = $_.Exception.Message }
    Assert-Match $threw 'repeats' 'a repeated test_name outside a normal-flow sheet is an error'

    # An origin-change row gets the replacement destinations on EVERY message.
    $wb3 = Join-Path $TestTmp 'probe-origin.xlsx'
    $orig2 = Set-RecordField -Record $stop1b -FieldMap $fm -Name 'ORIGIN_1' -Value 'STL'
    $orig2 = Set-RecordField -Record $orig2 -FieldMap $fm -Name 'ORIGIN_2' -Value 'STL'
    New-TestWorkbook -Path $wb3 -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'DD Origin' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $orig2))
    $out3 = Join-Path $TestTmp 'probe-origin.csv'
    & $tool -SheetPath $wb3 -OutPath $out3 -OriginTestDestinations @{ '10275' = '40920'; '10261' = '13733' } 6>$null
    $r3 = @(Import-HarnessScenarios -Path $out3 -FieldMap $fm)[0]
    Assert-Match (Get-RowValue $r3.Row0 'fields') '(^|;)DESTINATION=40920(;|$)' 'the ADD destination is replaced'
    Assert-Match (Get-RowValue $r3.Row0 'modify_fields') '(^|;)DESTINATION=13733(;|$)' 'the stop-2 destination is replaced'
    Assert-Match (Get-RowValue $r3.Row0 'modify2_fields') '(^|;)DESTINATION=40920(;|$)' 'and the change message goes back to the replaced stop-1 destination'
    Assert-Match (Get-RowValue $r3.Row0 'modify2_fields') 'ORIGIN_1=STL' 'the origin change itself is untouched'
}

It 'a DESTINATIONS sheet keeps the sheet''s day offsets per message; the pull policy lands where the sheet moves the pickup; FILL IN HERE still drops them' {
    # The owner's two-stop shape with its dates: ADD stop 1 delivers D,
    # MODIFY (stop 2) delivers D+1, MODIFY2 (stop 1 change) back to D,
    # MODIFY3 (stop 2 change) D+1 again.
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '10275'
    $addRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'LOAD_SEQ_130' -Value '001'
    $d1 = ConvertFrom-HarnessDate -Value (Get-RecordField $addRec $fm 'DELIVERY_DATE_1')
    $p1 = ConvertFrom-HarnessDate -Value (Get-RecordField $addRec $fm 'PICKUP_DATE_1')
    function Shift([string]$Rec, [int]$Pick, [int]$Deliv) {
        $r = $Rec
        foreach ($n in @('PICKUP_DATE_1', 'PICKUP_DATE_2')) { $r = Set-RecordField -Record $r -FieldMap $fm -Name $n -Value (ConvertTo-HarnessDate -Date $p1.AddDays($Pick)) }
        foreach ($n in @('DELIVERY_DATE_1', 'DELIVERY_DATE_2')) { $r = Set-RecordField -Record $r -FieldMap $fm -Name $n -Value (ConvertTo-HarnessDate -Date $d1.AddDays($Deliv)) }
        return $r
    }
    $stop2  = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DESTINATION' -Value '10261'
    $stop2  = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'LOAD_SEQ_130' -Value '002'
    $stop2  = Shift $stop2 0 1
    $flip = 'N'; if ((Get-RecordField $baseline $fm 'NON_ALC_FLAG') -eq 'N') { $flip = 'Y' }
    $stop1b = Set-RecordField -Record $addRec -FieldMap $fm -Name 'NON_ALC_FLAG' -Value $flip
    $stop2b = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'NON_ALC_FLAG' -Value $flip
    $wb = Join-Path $TestTmp 'probe-offsets.xlsx'
    New-TestWorkbook -Path $wb -SheetName 'DESTINATIONS' -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'DD Alc flag' -WhatChanges 'alcohol flag' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2b))
    $out = Join-Path $TestTmp 'probe-offsets.csv'
    $log = @(& $tool -SheetPath $wb -SheetName DESTINATIONS -OutPath $out -OriginTestDestinations @{} 6>&1) -join "`n"
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-Match (Get-RowValue $r.Row0 'fields') 'DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\}' 'the ADD is by policy'
    $m1 = Get-RowValue $r.Row0 'modify_fields'
    Assert-Match $m1 '^DELIVERY_DATE_1=\{\{TODAY\+8\}\};DELIVERY_DATE_2=\{\{TODAY\+8\}\};' 'stop 2: the sheet''s +1 day on the delivery, on top of the policy'
    Assert-True ($m1 -notmatch 'PICKUP_DATE_') 'stop 2: pickup offset 0, nothing emitted'
    Assert-Match (Get-RowValue $r.Row0 'modify2_fields') '^DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\};' 'back to stop 1: the offset changes back to 0, so TODAY+7 is emitted again (the specs stack)'
    Assert-Match (Get-RowValue $r.Row0 'modify3_fields') '^DELIVERY_DATE_1=\{\{TODAY\+8\}\};DELIVERY_DATE_2=\{\{TODAY\+8\}\};' 'stop 2 again: +1'
    Assert-Match $log 'MODIFY: sheet day offsets kept \(DELIVERY_DATE_1 \+1, DELIVERY_DATE_2 \+1 from the ADD\)' 'the report says what was kept'
    Assert-True (-not $r.AllowInvalidDates) 'delivery after pickup throughout'

    # A pull-date row: the sheet moves the pickup on the stop-1 change and
    # the stop-2 change, so the policy lands THERE, not on the first MODIFY.
    $stop1p = Shift $stop1b 5 0
    $stop2p = Shift $stop2b 5 1
    $wbP = Join-Path $TestTmp 'probe-offsets-pull.xlsx'
    New-TestWorkbook -Path $wbP -SheetName 'DESTINATIONS' -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'DD PULL DATE' -WhatChanges 'pull date' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1p), (New-SheetPayload 'MODIFY' $stop2p))
    $outP = Join-Path $TestTmp 'probe-offsets-pull.csv'
    & $tool -SheetPath $wbP -SheetName DESTINATIONS -OutPath $outP -OriginTestDestinations @{} 6>$null
    $rp = @(Import-HarnessScenarios -Path $outP -FieldMap $fm)[0]
    Assert-Match (Get-RowValue $rp.Row0 'modify_fields') '^DELIVERY_DATE_1=\{\{TODAY\+8\}\};DELIVERY_DATE_2=\{\{TODAY\+8\}\};' 'the stop-2 message is not the date test: offsets only'
    Assert-True ((Get-RowValue $rp.Row0 'modify_fields') -notmatch 'PICKUP_DATE_|DATE_197') 'no policy on it'
    Assert-Match (Get-RowValue $rp.Row0 'modify2_fields') '^PICKUP_DATE_1=\{\{TODAY\+2\}\};PICKUP_DATE_2=\{\{TODAY\+2\}\};DATE_197=\{\{TODAY\}\};DELIVERY_DATE_1=\{\{TODAY\+7\}\};DELIVERY_DATE_2=\{\{TODAY\+7\}\};' 'the pull policy on the stop-1 change (pickup +2, pull date pinned), delivery back to stop 1''s'
    $m3p = Get-RowValue $rp.Row0 'modify3_fields'
    Assert-Match $m3p '^DELIVERY_DATE_1=\{\{TODAY\+8\}\};DELIVERY_DATE_2=\{\{TODAY\+8\}\};' 'the stop-2 change: stop 2''s delivery again'
    Assert-True ($m3p -notmatch 'PICKUP_DATE_') 'the pickup stays where MODIFY2 put it (unchanged offset, nothing emitted)'

    # The same two-stop row on FILL IN HERE: the 2026-09-06 rule, offsets dropped.
    $wbF = Join-Path $TestTmp 'probe-offsets-fill.xlsx'
    New-TestWorkbook -Path $wbF -SheetName 'FILL IN HERE' -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'Alc flag two stops' -WhatChanges 'alcohol flag' `
        -ModTexts @((New-SheetPayload 'MODIFY' $stop2), (New-SheetPayload 'MODIFY' $stop1b), (New-SheetPayload 'MODIFY' $stop2b))
    $outF = Join-Path $TestTmp 'probe-offsets-fill.csv'
    $logF = @(& $tool -SheetPath $wbF -OutPath $outF -OriginTestDestinations @{} 6>&1) -join "`n"
    $rf = @(Import-HarnessScenarios -Path $outF -FieldMap $fm)[0]
    foreach ($c in @('modify_fields', 'modify2_fields', 'modify3_fields')) { Assert-True ((Get-RowValue $rf.Row0 $c) -notmatch '_DATE_') "FILL IN HERE $c keeps the ADD dates" }
    Assert-Match $logF 'moves pickup/delivery dates but this is not a date test case - dates kept' 'and says so'
    # And -SheetDateOffsets @() turns it off for DESTINATIONS too.
    & $tool -SheetPath $wb -SheetName DESTINATIONS -OutPath $out -Force -OriginTestDestinations @{} -SheetDateOffsets @() 6>$null
    $r0 = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-True ((Get-RowValue $r0.Row0 'modify_fields') -notmatch '_DATE_') '-SheetDateOffsets @(): flattened as before'
}

It 'a destination chain of three MODIFYs becomes modify_fields, modify2_fields and modify3_fields, each the diff from the message before' {
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'DESTINATION' -Value '21200'
    $m1 = Set-RecordField -Record $addRec -FieldMap $fm -Name 'DESTINATION' -Value '40920'
    $m2 = Set-RecordField -Record $m1 -FieldMap $fm -Name 'DESTINATION' -Value '30500'
    $m3 = Set-RecordField -Record $m2 -FieldMap $fm -Name 'ORIGIN_1' -Value 'STL'
    $m3 = Set-RecordField -Record $m3 -FieldMap $fm -Name 'ORIGIN_2' -Value 'STL'
    $wb = Join-Path $TestTmp 'probe-chain.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'Dest chain' `
        -ModTexts @((New-SheetPayload 'MODIFY' $m1), (New-SheetPayload 'MODIFY' $m2), (New-SheetPayload 'MODIFY' $m3))
    $out = Join-Path $TestTmp 'probe-chain.csv'
    & $tool -SheetPath $wb -OutPath $out -SheetGroups @{ 'FILL IN HERE' = 'different destination' } 6>$null
    $rows = @(Import-HarnessScenarios -Path $out -FieldMap $fm)
    Assert-Equal 1 $rows.Count
    Assert-Equal 'ADD;MODIFY;MODIFY2;MODIFY3' ($rows[0].ActionSequence -join ';') 'three MODIFYs derive MODIFY, MODIFY2, MODIFY3'
    Assert-Equal 'DESTINATION=40920' (Get-RowValue $rows[0].Row0 'modify_fields')
    Assert-Equal 'DESTINATION=30500' (Get-RowValue $rows[0].Row0 'modify2_fields') 'MODIFY2 is the diff from MODIFY, not from the ADD'
    Assert-Equal 'ORIGIN_1=STL;ORIGIN_2=STL' (Get-RowValue $rows[0].Row0 'modify3_fields') 'MODIFY3 is the diff from MODIFY2'
    Assert-Equal '' (Get-RowValue $rows[0].Row0 'modify4_fields') 'unused columns stay blank'
    Assert-Match $rows[0].Description '^different destination - ' 'the sheet group prefixes the description'

    # A gap - modify2_payload blank, modify3_payload filled - is refused.
    $gap = Join-Path $TestTmp 'probe-gap.xlsx'
    New-TestWorkbook -Path $gap -AddText (New-SheetPayload 'ADD   ' $addRec) -TestName 'Gap row' `
        -ModTexts @((New-SheetPayload 'MODIFY' $m1), '', (New-SheetPayload 'MODIFY' $m3))
    Assert-Throws { & $tool -SheetPath $gap -OutPath (Join-Path $TestTmp 'probe-gap.csv') 6>$null } 'modify2_payload is blank'
}

It 'a byte that differs outside every fieldmap field is refused with its offset' {
    # Offset 128 is inside the PTNNYNNN block but mapped to no field.
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'PICKUP_DATE_1' -Value '20260901'
    $chars = $addRec.ToCharArray(); $chars[127] = 'Z'; $modRec = -join $chars
    $wb = Join-Path $TestTmp 'probe-bad.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $modRec)
    Assert-Throws { & $tool -SheetPath $wb -OutPath (Join-Path $TestTmp 'probe-bad.csv') 6>$null } 'offset\(s\) 128'
    Assert-True (-not (Test-Path (Join-Path $TestTmp 'probe-bad.csv'))) 'nothing written on a refusal'
}

# ---------------------------------------------------------------- lane rules (owner, 2026-09-30)
It 'the PDRY rows are always origin BLDV (code BV) to destination 21200 - the shipped registry and the -LaneRules default' {
    # Owner, 2026-09-30: "for s22 and s23 test cases related to PDRY we need
    # to make sure the origin is BLDV and destination is 21200 always because
    # it needs that particular combination only". Every other PDRY row on
    # FILL IN HERE already had it from the sheet; the Sheet1 pair (S23) and
    # its synthetic mirror (S22) sat on the baseline origin FCL. The rule
    # forces the four fields on every message of a '*PDRY*' row.
    $all = @(Import-HarnessScenarios -Path (Join-Path $RepoRoot 'scenarios.csv') -FieldMap $fm)
    $pdry = @($all | Where-Object { $_.ScenarioId -like '*PDRY*' -or $_.Name -like '*PDRY*' })
    Assert-Equal 7 $pdry.Count 'seven PDRY rows (S17, S19, S21-S25)'
    foreach ($r in $pdry) {
        $spec = Get-RowValue $r.Row0 'fields'
        Assert-Match $spec '(^|;)ORIGIN_1=BLDV;ORIGIN_2=BLDV(;|$)' "$($r.ScenarioId): origin BLDV on the ADD"
        Assert-Match $spec '(^|;)DESTINATION=21200(;|$)' "$($r.ScenarioId): destination 21200 on the ADD"
        Assert-Match $spec '(^|;)CODE_217=BV(;|$)' "$($r.ScenarioId): the BLDV origin code"
        foreach ($n in @('modify_fields', 'modify2_fields', 'modify3_fields', 'modify4_fields', 'modify5_fields')) {
            $v = Get-RowValue $r.Row0 $n
            Assert-True ($v -notmatch 'ORIGIN_|DESTINATION=|CODE_217=') "$($r.ScenarioId) ${n}: no MODIFY moves the lane"
        }
    }
    foreach ($id in @('S22_PDRY_SWAP_PDCN_REFER_DRY', 'S23_PDRY_SWAP_PDCN_DRY_REFER')) {
        Assert-Equal 1 @($pdry | Where-Object { $_.ScenarioId -eq $id }).Count "$id is one of them"
    }
    # The tool's default rule and the switch to turn it off, on a synthetic
    # workbook whose row is named for PDRY and whose records sit on the
    # baseline lane (FCL -> 30500).
    $addRec = Set-RecordField -Record $baseline -FieldMap $fm -Name 'SHIP_MODE_1' -Value 'P'
    $modRec = Set-RecordField -Record $addRec -FieldMap $fm -Name 'NON_ALC_FLAG' -Value 'Y'
    $wb = Join-Path $TestTmp 'probe-lane.xlsx'
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $modRec) -TestName 'PDRY probe lane'
    $out = Join-Path $TestTmp 'probe-lane.csv'
    & $tool -SheetPath $wb -OutPath $out -Force -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    $spec = Get-RowValue $r.Row0 'fields'
    Assert-Match $spec '(^|;)ORIGIN_1=BLDV;ORIGIN_2=BLDV(;|$)' 'default -LaneRules: BLDV forced on a PDRY-named row'
    Assert-Match $spec '(^|;)DESTINATION=21200(;|$)' 'and 21200'
    Assert-Match $spec '(^|;)CODE_217=BV(;|$)' 'and the BV code'
    Assert-True ((Get-RowValue $r.Row0 'modify_fields') -notmatch 'ORIGIN_|DESTINATION|CODE_217') 'the MODIFY diff carries no lane fields - the rule sits on every message'
    Assert-Match (Get-RowValue $r.Row0 'modify_fields') '(^|;)NON_ALC_FLAG=Y(;|$)' 'the row''s own change is intact'
    & $tool -SheetPath $wb -OutPath $out -Force -OriginTestDestinations @{} -LaneRules @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-True ((Get-RowValue $r.Row0 'fields') -notmatch 'ORIGIN_|DESTINATION|CODE_217') '-LaneRules @{}: the sheet''s own lane (baseline) stands'
    # A row not named for PDRY is untouched by the default.
    New-TestWorkbook -Path $wb -AddText (New-SheetPayload 'ADD   ' $addRec) -ModText (New-SheetPayload 'MODIFY' $modRec) -TestName 'Plain probe'
    & $tool -SheetPath $wb -OutPath $out -Force -OriginTestDestinations @{} 6>$null
    $r = @(Import-HarnessScenarios -Path $out -FieldMap $fm)[0]
    Assert-True ((Get-RowValue $r.Row0 'fields') -notmatch 'ORIGIN_|DESTINATION|CODE_217') 'a non-PDRY row keeps its lane'
    # The tool's help and the report say so.
    $t = [System.IO.File]::ReadAllText($tool)
    Assert-Match $t "\[hashtable\] \`$LaneRules = @\{ '\*PDRY\*' = @\{ ORIGIN_1 = 'BLDV'; ORIGIN_2 = 'BLDV'; CODE_217 = 'BV'; DESTINATION = '21200' \} \}" 'the default rule is the PDRY lane'
    Assert-Match $t 'lane rule ''\$pat''' 'a NOTE in the report names the rule'
}
# ---------------------------------------------------------------- the non-SSM registry (owner, 2026-10-06)
# The 'Modify Nonssm' sheet is its OWN registry (scenarios-nonssm.csv): four
# WRS rows and one WMS row, each diffed against its family's baseline with
# its family's field map, dates kept relative to the ADD's earliest date,
# one status (OPEN, where the ADD lands). Self-skips on a clone without the
# sheet, like the SSM check above.
if (Test-Path (Join-Path $RepoRoot 'scenarios-template.xlsx')) {
    It 'the shipped scenarios-nonssm.csv is byte-for-byte what the tool derives from the Modify Nonssm sheet' {
        $sheetCopy = Join-Path $TestTmp 'scenarios-template-nonssm.xlsx'
        Copy-Item -Path (Join-Path $RepoRoot 'scenarios-template.xlsx') -Destination $sheetCopy -Force
        $out = Join-Path $TestTmp 'sheet-derived-nonssm.csv'
        & $tool -SheetPath $sheetCopy -SheetName 'Modify Nonssm' -OutPath $out -Force 6>$null
        $expected = [System.IO.File]::ReadAllText($out)
        $shipped = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scenarios-nonssm.csv'))
        Assert-Equal $expected $shipped 'scenarios-nonssm.csv must be regenerated from the sheet, not hand-edited'
        Assert-Match $expected ',family\r\n' 'the family column'
        Assert-Equal 4 ([regex]::Matches($expected, ',WRS\r\n')).Count 'four WRS rows'
        Assert-Equal 1 ([regex]::Matches($expected, ',WMS\r\n')).Count 'one WMS row'
        Assert-True ($expected -notmatch '\r\n[^\r\n]*,WM,(PLANNED|TENDERED|TENDER_ACCEPTED)') 'every non-SSM row runs at OPEN alone'
    }

    It 'the SSM registry is untouched by the family work: the default sheets never include Modify Nonssm, and the SSM rows carry a blank family' {
        $shipped = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scenarios.csv'))
        Assert-Match $shipped ',expected_status,family\r\n' 'the header gained the column'
        Assert-True ($shipped -notmatch ',(WRS|WMS)\r\n') 'no non-SSM row in the SSM registry'
        Assert-True ($shipped -notmatch 'modify non-SSM') 'the Modify Nonssm sheet is not read by the default sheet list'
    }
}
