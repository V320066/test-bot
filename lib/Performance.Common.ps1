# lib/Performance.Common.ps1 - performance runs on EXISTING shipments, and the
# EDI flows (owner, 2026-10-14: "i want to change the way performance testing
# no sending adds - i want to do to existing shipments the modify and modify
# non ssm and for adds send adds ... task 2 is adding 3 more to performance
# testing that is edi which i have added in scenarios-template sheet under
# edi sheet with which operational status with in transit meaning 335 and
# what has to be changed so take existing shipments change those field that
# is usually shipment number and carrier code and then send them").
#
# Dot-source AFTER lib/Harness.Common.ps1 (the kinds, the ADD cut, the
# performance wait and the xlsx reader live there). Nothing here sends.
#
# THE SHAPE. A performance run is N cases of one kind:
#   ADD kinds      ADD SSM / ADD non-SSM: N new shipments cut from the
#                  registry (Harness.Common New-PerformanceRegistry), sent as
#                  ADDs, each verified in the database at its landing status.
#   MODIFY kinds   MODIFY SSM / MODIFY non-SSM: NO ADD. N shipments the
#                  harness created earlier (out\<run>\manifest.csv) that EXIST
#                  in the database the chosen queue feeds, with a load, at the
#                  kind's status (config.performance.kinds.<kind>.status: SSM
#                  PLANNED, non-SSM OPEN). Each gets ONE MODIFY: its creating
#                  scenario's `fields` (so the record matches what TMS holds)
#                  plus the modify_fields of a chosen MODIFY scenario, cycled
#                  over the shipments - all eligible ones by default, or the
#                  ones ticked in the window (tick only S01 to make every
#                  MODIFY a non-alc change). Built as a registry of MODIFY-only
#                  rows with modify_ship_id, so Generate-Payloads, Test-Payload
#                  and Send-Payloads run exactly as for any run.
#   EDI kinds      One kind per row of scenarios-edi.csv (the owner's EDI sheet,
#                  tools\Import-EdiSheet.ps1): N shipments found in the
#                  database at the flow's status (IN_TRANSIT 335 for the 214s,
#                  TENDERED for the 990), ANY shipment with an SSM-shaped key,
#                  harness-made or not. The flow's payload is the template; the
#                  elements the sheet lists are replaced with the shipment's
#                  number (Number, OrderNum) and its load's carrier (ScacCd,
#                  EquipmentOwnerCd, AppSenderId) - config.performance.edi
#                  .elementSources says which element takes which - and
#                  nothing else in the message changes. Test-Payload proves it
#                  (Test-EdiPayload). Sent in the MODIFY phase through the gate.
#   TU kinds       One kind per enabled row of scenarios-tu.csv (the owner's TU
#                  sheet, tools\Import-TuSheet.ps1; owner, 2026-10-21: "picked,
#                  download and closed ... on already existing shipments but
#                  dont send add and scaled also dont send ... tender update -
#                  we did tender updates before"): SSM status messages (Action
#                  TNRDUP / PICKED / DOWNLD / CLOSED) to N shipments the
#                  HARNESS created that exist in the queue's database at the
#                  row's status. The row's payload is the template; the
#                  change_fields column says WHERE in its <Data> record the
#                  shipment number, the carrier and the date stamps sit
#                  (1-based offset:length, as fieldmap.csv counts), and nothing
#                  else moves: the number is the shipment's, the carrier the
#                  load's own CARR_CD (never defaulted), the stamps shifted
#                  together so the earliest lands date_days after today ("the
#                  dates can be 1 week later"). Test-Payload proves it
#                  (Test-TuPayload). Sent in the MODIFY phase through the gate.
#
# The MODIFY, EDI and TU kinds send nothing in the ADD phase: the ADD phase
# of such a run is "find the shipments, build, verify, report", and the gate
# opens on that report; Send MODIFY sends. That is the owner's "i want to
# check db and then do it".

# ---------------------------------------------------------------- status map
function Get-HarnessStatusIdMap {
    # id -> name from config.statusApi.statusIdMap (the confirmed map:
    # 300 OPEN, 305 PLANNED, 310 TENDERED, 320 TENDER_ACCEPTED, 335
    # IN_TRANSIT, ...). An empty table when the config has none.
    param([Parameter(Mandatory = $true)]$Config)
    $out = @{}
    $sa = $Config.PSObject.Properties['statusApi']
    if (-not ($sa -and $sa.Value -and $sa.Value.PSObject.Properties['statusIdMap'])) { return $out }
    foreach ($p in $sa.Value.statusIdMap.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }
        $name = ''
        if ($p.Value -and $p.Value.PSObject.Properties['name']) { $name = [string]$p.Value.name }
        if ($name) { $out[[string]$p.Name] = $name.Trim().ToUpper() }
    }
    return $out
}

function Resolve-HarnessStatus {
    # 'Intransit - 335', '335', 'IN_TRANSIT', 'Tendered' -> @{ Id = 335;
    # Name = 'IN_TRANSIT' } through the confirmed map; anything else is
    # refused by name.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $Text)
    $map = Get-HarnessStatusIdMap -Config $Config
    $t = $Text.Trim()
    $m = [regex]::Match($t, '\b(\d{3})\b')
    if ($m.Success -and $map.ContainsKey($m.Groups[1].Value)) {
        return [pscustomobject]@{ Id = [int]$m.Groups[1].Value; Name = $map[$m.Groups[1].Value] }
    }
    $norm = [regex]::Replace($t.ToUpper(), '[^A-Z]', '')
    foreach ($id in $map.Keys) {
        if ([regex]::Replace($map[$id], '[^A-Z]', '') -eq $norm) { return [pscustomobject]@{ Id = [int]$id; Name = $map[$id] } }
    }
    throw "'$Text' is not an operational status - one of $(@($map.Keys | Sort-Object | ForEach-Object { '{0} {1}' -f $_, $map[$_] }) -join ', ')"
}

# ---------------------------------------------------------------- config
function Get-PerformanceConfig {
    # config.performance, or $null.
    param([Parameter(Mandatory = $true)]$Config)
    $p = $Config.PSObject.Properties['performance']
    if ($p -and $p.Value) { return $p.Value }
    return $null
}

function Get-PerformanceKindStatus {
    # The status a kind's shipments must be at: config.performance.kinds
    # .<Kind>.status for the MODIFY kinds (SSM PLANNED, non-SSM OPEN), the
    # EDI row's own status for an EDI kind, the family's landing status
    # otherwise. Returned as the status NAME.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$KindInfo)
    if ($KindInfo.PSObject.Properties['Status'] -and "$($KindInfo.Status)" -ne '') { return [string]$KindInfo.Status }
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['kinds'] -and $perf.kinds) {
        $kp = $perf.kinds.PSObject.Properties[[string]$KindInfo.Kind]
        if ($kp -and $kp.Value -and $kp.Value.PSObject.Properties['status'] -and "$($kp.Value.status)" -ne '') {
            return (Resolve-HarnessStatus -Config $Config -Text ([string]$kp.Value.status)).Name
        }
    }
    return ''
}

function Get-PerformanceShipmentSource {
    # WHERE a MODIFY / TU kind finds its shipments: 'harness' (the default -
    # shipments the harness ADDed, out\*\manifest.csv, that exist in the
    # queue's database at the kind's status) or 'database' (ANY shipment the
    # queue's database holds at that status with an SSM-shaped key, newest
    # first - the EDI kinds' pool; owner, 2026-10-27 on TU_CLOSED: "for
    # closed its checking only the harness sent add, check db and find any
    # tender accepted shipments"). config.performance.kinds.<Kind>
    # .shipmentSource, else config.performance.shipmentSource, else harness.
    # An EDI kind is always 'database'.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$KindInfo)
    if ($KindInfo.PSObject.Properties['Edi'] -and $KindInfo.Edi) { return 'database' }
    $text = ''
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf) {
        if ($perf.PSObject.Properties['shipmentSource'] -and "$($perf.shipmentSource)".Trim() -ne '') { $text = [string]$perf.shipmentSource }
        if ($perf.PSObject.Properties['kinds'] -and $perf.kinds) {
            $kp = $perf.kinds.PSObject.Properties[[string]$KindInfo.Kind]
            if ($kp -and $kp.Value -and $kp.Value.PSObject.Properties['shipmentSource'] -and "$($kp.Value.shipmentSource)".Trim() -ne '') { $text = [string]$kp.Value.shipmentSource }
        }
    }
    $text = $text.Trim().ToLower()
    if ($text -eq '') { return 'harness' }
    if ($text -ne 'harness' -and $text -ne 'database') { throw "config.performance shipmentSource for $($KindInfo.Kind) must be 'harness' or 'database' - got '$text'" }
    return $text
}

function Get-PerformanceShipmentKeyPattern {
    # The key shape a database pool accepts (group 1 = the 8-digit shipment
    # number): config.performance.edi.shipmentKeyPattern, else the SSM key.
    param([Parameter(Mandatory = $true)]$Config)
    $pattern = '^S(\d{8})_1_1$'
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['edi'] -and $perf.edi -and $perf.edi.PSObject.Properties['shipmentKeyPattern'] -and "$($perf.edi.shipmentKeyPattern)" -ne '') { $pattern = [string]$perf.edi.shipmentKeyPattern }
    return $pattern
}

function Get-PerformanceRegistryKey {
    # Which registries.<key> an EDI kind cuts from.
    return 'edi'
}

# ---------------------------------------------------------------- the EDI registry
function Import-EdiScenarios {
    <#
        scenarios-edi.csv (tools\Import-EdiSheet.ps1 from the owner's EDI
        sheet): one row per flow - scenario_id, enabled, name, status (the
        operational status the shipment must be at), action (the PCSHeader
        Action, EDI214 / EDI990), change_elements (the ; list of element
        names the sheet says change), payload (the template message).
        Validated row by row like the scenario registry: a bad file fails
        before anything is built.
    #>
    param([Parameter(Mandatory = $true)][string] $Path, $Config, [switch] $IncludeDisabled)
    if (-not (Test-Path $Path)) { throw "EDI registry not found: $Path" }
    $out = @(); $seen = @{}; $rowNum = 0
    foreach ($r in @(Import-Csv -Path $Path)) {
        $rowNum++
        $sid = (Get-RowValue $r 'scenario_id').Trim()
        if ($sid -eq '') { continue }
        $at = "scenarios-edi.csv row $rowNum scenario '$sid'"
        if ($seen.ContainsKey($sid)) { throw "$at : duplicate scenario_id" }
        $seen[$sid] = $true
        try { $enabled = ConvertTo-HarnessBool -Text (Get-RowValue $r 'enabled') -Default $true } catch { throw "$at : enabled - $($_.Exception.Message)" }
        $payload = [string](Get-RowValue $r 'payload')
        if ([string]::IsNullOrWhiteSpace($payload)) { throw "$at : payload is empty" }
        $payload = $payload.TrimEnd("`r", "`n", ' ', "`t")
        if ($payload.IndexOf('<Data>') -ge 0) { throw "$at : an EDI payload is a whole XML message, not a <Data> record" }
        try { $null = [xml]$payload } catch { throw "$at : payload is not well-formed XML - $($_.Exception.Message)" }
        $action = (Get-RowValue $r 'action').Trim()
        $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
        if (-not $am.Success) { throw "$at : payload has no <Action>" }
        if ($action -eq '') { $action = $am.Groups[1].Value.Trim() }
        if ($action -cne $am.Groups[1].Value.Trim()) { throw "$at : action column '$action' but the payload's <Action> is '$($am.Groups[1].Value)'" }
        $statusText = (Get-RowValue $r 'status').Trim()
        if ($statusText -eq '') { throw "$at : status is blank - the operational status the shipment must be at" }
        $st = $null
        if ($Config) { $st = Resolve-HarnessStatus -Config $Config -Text $statusText }
        $els = @()
        foreach ($tok in ((Get-RowValue $r 'change_elements') -split '[;,]')) {
            $e = $tok.Trim().Trim('<', '>', '/')
            if ($e -eq '') { continue }
            if ($e -notmatch '^[A-Za-z_][A-Za-z0-9_.-]*$') { throw "$at : change_elements names '$tok', which is not an element name" }
            if ($els -contains $e) { continue }
            if ([regex]::Matches($payload, "<$e>[^<]+</$e>").Count -eq 0) { throw "$at : change_elements names <$e>, but the payload has no <$e> with a value" }
            $els += $e
        }
        if ($els.Count -eq 0) { throw "$at : change_elements is empty - which elements take the shipment's number and carrier?" }
        $statusName = $statusText.ToUpper(); $statusId = 0
        if ($st) { $statusName = $st.Name; $statusId = $st.Id }
        # kind (since 2026-10-28): the performance kind this row belongs to.
        # Several rows SHARE one (owner: "combine edi 214 both edi a and edi
        # aa and for edi 990 combine edi 990 a and edi 990 d ... sending
        # them equally") - a run of that kind deals its N shipments over the
        # rows in turn. Blank (an older registry) = its own kind, EDI_<id>.
        $kindName = (Get-RowValue $r 'kind').Trim().ToUpper()
        if ($kindName -eq '') { $kindName = $sid; if ($kindName -notlike 'EDI*') { $kindName = 'EDI_' + $kindName } }
        if ($kindName -notmatch '^[A-Z][A-Z0-9_]*$') { throw "$at : kind '$kindName' is not a kind name (letters, digits, underscores)" }
        $obj = [pscustomobject]@{
            Row = $rowNum; ScenarioId = $sid; Enabled = $enabled; Name = (Get-RowValue $r 'name').Trim()
            Status = $statusName; StatusId = $statusId; Action = $action; ChangeElements = @($els); Payload = $payload; Kind = $kindName; Row0 = $r
        }
        if ($enabled -or $IncludeDisabled) { $out += $obj }
    }
    return @($out)
}

function Get-EdiRegistryPath {
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = 'scenarios-edi.csv'
    $rp = $Config.PSObject.Properties['registries']
    if ($rp -and $rp.Value) {
        $ep = $rp.Value.PSObject.Properties['edi']
        if ($ep -and "$($ep.Value)".Trim() -ne '') { $path = "$($ep.Value)".Trim() }
    }
    if ($HarnessRoot) { $path = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $path }
    return $path
}

function Group-EdiRowsByKind {
    <#
        The EDI rows grouped by their kind (registry column kind, 2026-10-28;
        owner: "combine edi 214 both edi a and edi aa and for edi 990 combine
        edi 990 a and edi 990 d ... payloads are different check that and
        changes remains the same like shipment number and carrier"): an
        ordered map kind -> rows, in registry order. A kind is refused by
        name when its rows name different statuses (one pool of shipments
        serves the kind), different Actions (one kind is one EDI flow), or
        when two of its rows carry the SAME payload byte for byte (the
        point of combining them is that the messages differ; a duplicate
        would send one message twice). Each row keeps its OWN change
        elements - the 214 AA stamps the order number too, the 214 A does
        not; what they take from the shipment (number, carrier) is the
        element map's business, not the kind's.
    #>
    param([object[]] $Rows = @())
    $groups = [ordered]@{}
    foreach ($row in @($Rows)) {
        if (-not $groups.Contains($row.Kind)) { $groups[$row.Kind] = @() }
        $groups[$row.Kind] += $row
    }
    foreach ($kname in @($groups.Keys)) {
        $rows = @($groups[$kname])
        $ids = @($rows | ForEach-Object { $_.ScenarioId }) -join ', '
        $statuses = @($rows | ForEach-Object { $_.Status } | Sort-Object -Unique)
        if ($statuses.Count -gt 1) { throw "EDI kind $kname : its rows ($ids) name different statuses ($($statuses -join ', ')) - one kind, one status" }
        $actions = @($rows | ForEach-Object { $_.Action } | Sort-Object -Unique)
        if ($actions.Count -gt 1) { throw "EDI kind $kname : its rows ($ids) carry different Actions ($($actions -join ', ')) - one kind, one EDI flow" }
        for ($i = 0; $i -lt $rows.Count; $i++) {
            for ($j = $i + 1; $j -lt $rows.Count; $j++) {
                if ($rows[$i].Payload -ceq $rows[$j].Payload) { throw "EDI kind $kname : rows $($rows[$i].ScenarioId) and $($rows[$j].ScenarioId) carry the SAME payload byte for byte - the rows of a kind are different messages (check the sheet)" }
            }
        }
    }
    return $groups
}

function Get-EdiPerformanceKinds {
    # One performance kind per KIND of the EDI registry (its kind column;
    # since 2026-10-28 several rows share one - EDI_214 = EDI 214 A + EDI214
    # AA, EDI_990 = EDI 990 D + EDI 990 A; before that one kind per row):
    # MsgType MODIFY (one message to an existing shipment, sent in the
    # MODIFY phase), RegistryKey edi, Status the rows' (they agree, or the
    # kind is refused by name - Group-EdiRowsByKind). The kind carries Rows
    # (all of them) and Edi / Flow (the first, for callers that read one); a
    # run of the kind deals its N shipments over the rows in turn, so each
    # row sends an equal share and the messages alternate. Empty when the
    # registry is missing - the UI then simply has no EDI kinds.
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = Get-EdiRegistryPath -Config $Config -HarnessRoot $HarnessRoot
    if (-not (Test-Path $path)) { return @() }
    $groups = Group-EdiRowsByKind -Rows @(Import-EdiScenarios -Path $path -Config $Config)
    $out = @()
    foreach ($kname in @($groups.Keys)) {
        $rows = @($groups[$kname])
        $first = $rows[0]
        $label = $first.Name
        if ($rows.Count -gt 1) { $label = ConvertTo-TuKindLabel -Kind $kname }
        $takes = @()
        foreach ($row in $rows) { foreach ($e in $row.ChangeElements) { if ($takes -notcontains "<$e>") { $takes += "<$e>" } } }
        $shape = 'the flow''s payload'
        if ($rows.Count -gt 1) { $shape = ('{0} payloads ({1}) dealt in turn, an equal share each' -f $rows.Count, (@($rows | ForEach-Object { $_.Name }) -join ' / ')) }
        $out += [pscustomobject]@{
            Kind = $kname; Label = $label; MsgType = 'MODIFY'; RegistryKey = 'edi'
            Description = ('N {0} messages to shipments found in the database at {1}; {2}; {3} taken from each shipment; no ADD' -f $first.Action, $first.Status, $shape, ($takes -join ' '))
            Status = $first.Status; StatusId = $first.StatusId; Edi = $first; Flow = $first; Rows = $rows
        }
    }
    return @($out)
}

function Get-AllPerformanceKinds {
    # The four built-in kinds plus one per EDI flow, one per TU row (or
    # shared kind) and one per Budex kind (2026-11-03).
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    return @(@(Get-PerformanceKinds) + @(Get-EdiPerformanceKinds -Config $Config -HarnessRoot $HarnessRoot) + @(Get-TuPerformanceKinds -Config $Config -HarnessRoot $HarnessRoot) + @(Get-BudexPerformanceKinds -Config $Config -HarnessRoot $HarnessRoot))
}

function Test-PerformanceKindIsFlow {
    # An EDI or TU kind is ONE flow (its row is the kind): no registry rows
    # to tick, no MODIFY scenario to apply. The UI asks this to make the
    # list page read-only.
    param($KindInfo)
    return [bool]($KindInfo -and $KindInfo.PSObject.Properties['Flow'] -and $KindInfo.Flow)
}

function Get-AnyPerformanceKind {
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $Kind, [string] $HarnessRoot = '')
    $k = $Kind.Trim().ToUpper().Replace('-', '').Replace(' ', '_')
    foreach ($entry in (Get-AllPerformanceKinds -Config $Config -HarnessRoot $HarnessRoot)) {
        if ($entry.Kind -eq $k -or ([string]$entry.Label).ToUpper().Replace('-', '').Replace(' ', '_') -eq $k) { return $entry }
    }
    throw "unknown performance kind '$Kind' - one of $(@(Get-AllPerformanceKinds -Config $Config -HarnessRoot $HarnessRoot | ForEach-Object { $_.Kind }) -join ', ')"
}

# ---------------------------------------------------------------- EDI payloads
function Get-EdiElementSource {
    # Which shipment fact an element takes: config.performance.edi
    # .elementSources (Number / OrderNum -> shipmentNumber; ScacCd /
    # EquipmentOwnerCd / AppSenderId -> carrier). Unmapped = refused by name.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $Element)
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['edi'] -and $perf.edi -and $perf.edi.PSObject.Properties['elementSources'] -and $perf.edi.elementSources) {
        $p = $perf.edi.elementSources.PSObject.Properties[$Element]
        if ($p -and "$($p.Value)" -ne '') { return ([string]$p.Value).Trim() }
    }
    throw "config.performance.edi.elementSources does not say what <$Element> takes (shipmentNumber or carrier)"
}

function Get-EdiElementValue {
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $Element, [string] $ShipmentNumber = '', [string] $Carrier = '')
    $src = Get-EdiElementSource -Config $Config -Element $Element
    switch ($src.ToLower()) {
        'shipmentnumber' { if ($ShipmentNumber -eq '') { throw "<$Element> takes the shipment number, which is blank" }; return $ShipmentNumber }
        'carrier'        { if ($Carrier -eq '') { throw "<$Element> takes the carrier code, which is blank - the load has none" }; return $Carrier }
        default          { throw "config.performance.edi.elementSources.$Element is '$src' - shipmentNumber or carrier" }
    }
}

function New-EdiPayload {
    <#
        The flow's template with every listed element's VALUE replaced by
        the shipment's (number or carrier, per elementSources) - every
        occurrence that has a value; an empty element (<ScacCd/> under
        HaulCarrier) stays empty, and an element the template never carries
        with a value is refused by name. Pure text replacement: no XML
        parser rewrites the message. Returns Text and Applied (the names).
    #>
    param([Parameter(Mandatory = $true)][string] $Template, [Parameter(Mandatory = $true)][string[]] $Elements,
          [string] $ShipmentNumber = '', [string] $Carrier = '', [Parameter(Mandatory = $true)]$Config)
    $text = $Template
    $applied = @()
    foreach ($e in $Elements) {
        $value = Get-EdiElementValue -Config $Config -Element $e -ShipmentNumber $ShipmentNumber -Carrier $Carrier
        $pattern = "(<$e>)([^<]+)(</$e>)"
        $hits = [regex]::Matches($text, $pattern).Count
        if ($hits -eq 0) { throw "the template has no <$e> with a value to replace" }
        $v = $value.Replace('$', '$$')
        $text = [regex]::Replace($text, $pattern, ('${1}' + $v + '${3}'))
        $applied += $e
    }
    return [pscustomobject]@{ Text = $text; Applied = @($applied) }
}

function Test-EdiPayload {
    <#
        Test-Payload's proof for an EDI message: well-formed XML, byte-
        identical to the template outside the listed elements, and every
        listed element carrying the shipment's value. Returns the problems
        (empty = pass). Never weakened: a byte that moved anywhere else
        fails the payload.
    #>
    param([Parameter(Mandatory = $true)][string] $PayloadText, [Parameter(Mandatory = $true)][string] $TemplateText,
          [Parameter(Mandatory = $true)][string[]] $Elements, [string] $ShipmentNumber = '', [string] $Carrier = '',
          [Parameter(Mandatory = $true)]$Config)
    $problems = @()
    try { $null = [xml]$PayloadText } catch { $problems += "not well-formed XML: $($_.Exception.Message)" }
    $a = $PayloadText; $b = $TemplateText
    foreach ($e in $Elements) {
        $pattern = "(<$e>)[^<]+(</$e>)"
        $a = [regex]::Replace($a, $pattern, '${1}${2}')
        $b = [regex]::Replace($b, $pattern, '${1}${2}')
    }
    if ($a -cne $b) {
        $i = 0; while ($i -lt $a.Length -and $i -lt $b.Length -and $a[$i] -ceq $b[$i]) { $i++ }
        $problems += "differs from the EDI template outside the allowed element(s) $(@($Elements | ForEach-Object { "<$_>" }) -join ' ') - first difference at offset $i"
    }
    foreach ($e in $Elements) {
        $want = ''
        try { $want = Get-EdiElementValue -Config $Config -Element $e -ShipmentNumber $ShipmentNumber -Carrier $Carrier } catch { $problems += $_.Exception.Message; continue }
        $ms = [regex]::Matches($PayloadText, "<$e>([^<]+)</$e>")
        if ($ms.Count -eq 0) { $problems += "<$e> has no value in the payload"; continue }
        foreach ($m in $ms) { if ($m.Groups[1].Value -cne $want) { $problems += "<$e> is [$($m.Groups[1].Value)] but the shipment says [$want]" } }
    }
    return @($problems)
}

# ---------------------------------------------------------------- existing shipments: the database side
function Get-ExistingShipmentSql {
    # The one query that says, for a list of keys, which exist with a load
    # and at what status: config.performance.existingSql, else the shipped
    # join. '?' marks are expanded to the chunk's size.
    param([Parameter(Mandatory = $true)]$Config, [int] $Marks)
    $sql = 'SELECT A.SHPM_NUM, C.LD_LEG_ID, C.CUR_OPTLSTAT_ID, C.CARR_CD FROM SHPM_T A JOIN LD_LEG_DETL_T B ON B.SHPM_ID = A.SHPM_ID JOIN LD_LEG_T C ON C.LD_LEG_ID = B.LD_LEG_ID WHERE A.SHPM_NUM IN ({MARKS})'
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['existingSql'] -and "$($perf.existingSql)".Trim() -ne '') { $sql = [string]$perf.existingSql }
    $markList = @(1..$Marks | ForEach-Object { '?' }) -join ', '
    return $sql.Replace('{MARKS}', $markList)
}

function Get-ExistingShipmentsFromDb {
    <#
        For the shipment numbers given: which exist in THIS load database
        with a load, at which status, with which carrier. Returns a table
        shipment number -> { ShipmentNumber, Key, LoadId, StatusId,
        StatusName, Carrier }; a number absent from the table does not exist
        (or has no load). Keys through the family's shipmentKeyFormat
        ($Settings). Chunked like Get-LoadDbShipmentPresence.
    #>
    param([Parameter(Mandatory = $true)]$Settings, [string[]] $ShipmentNumbers = @(), [Parameter(Mandatory = $true)]$Config,
          [string] $HarnessRoot = '', [string] $Password = '', [scriptblock] $Invoker, $Server)
    $found = @{}
    $ids = @($ShipmentNumbers | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' } | Sort-Object -Unique)
    if ($ids.Count -eq 0) { return $found }
    $names = Get-HarnessStatusIdMap -Config $Config
    $keyToId = @{}
    for ($i = 0; $i -lt $ids.Count; $i += 500) {
        $end = [Math]::Min($i + 500, $ids.Count) - 1
        $chunk = @($ids[$i..$end])
        $keys = @()
        foreach ($id in $chunk) { $k = ConvertTo-LoadDbShipmentKey -Settings $Settings -ShipmentNumber $id; $keys += $k; $keyToId[$k] = $id }
        $sql = Get-ExistingShipmentSql -Config $Config -Marks $keys.Count
        $res = Invoke-DbQuery -Settings $Settings -Sql $sql -Binds $keys -Password $Password -Config $Config -HarnessRoot $HarnessRoot -Invoker $Invoker -Server $Server
        foreach ($row in @($res.Rows)) {
            $k = [string](Get-RowValue $row 'SHPM_NUM')
            if (-not $keyToId.ContainsKey($k)) { continue }
            $id = $keyToId[$k]
            if ($found.ContainsKey($id)) { continue }     # several legs: the first row stands
            $sid = "$(Get-RowValue $row 'CUR_OPTLSTAT_ID')".Trim()
            if ($sid -match '^(\d+)(\.0+)?$') { $sid = $Matches[1] }
            $sname = ''
            if ($names.ContainsKey($sid)) { $sname = $names[$sid] }
            $found[$id] = [pscustomobject]@{
                ShipmentNumber = $id; Key = $k; LoadId = "$(Get-RowValue $row 'LD_LEG_ID')".Trim()
                StatusId = $sid; StatusName = $sname; Carrier = "$(Get-RowValue $row 'CARR_CD')".Trim()
            }
        }
    }
    return $found
}

function Get-ShipmentKeyShape {
    # The two faces of a family's TMS key format (loadDatabase
    # .shipmentKeyFormat: S{SHIPMENT_ID}_1_1, W{SHIPMENT_ID}_1,
    # R14{SHIPMENT_ID}) for a pool query: the SQL LIKE that filters the
    # shape in the database (one '_' per id digit, the literal underscores
    # escaped) and the regex whose group 1 is the id (New-PerformanceRun's
    # key pattern). -IdWidth is the family's (8 for SSM / WRS, 6 for WMS).
    param([Parameter(Mandatory = $true)][string] $KeyFormat, [int] $IdWidth = 8)
    if ($KeyFormat.IndexOf('{SHIPMENT_ID}') -lt 0) { throw "shipment key format '$KeyFormat' has no {SHIPMENT_ID}" }
    if ($IdWidth -lt 1) { throw "an id width of $IdWidth" }
    $parts = $KeyFormat.Split(@('{SHIPMENT_ID}'), [System.StringSplitOptions]::None)
    $like = @($parts | ForEach-Object { $_.Replace('\', '\\').Replace('_', '\_').Replace('%', '\%') }) -join ('_' * $IdWidth)
    $pattern = '^' + (@($parts | ForEach-Object { [regex]::Escape($_) }) -join ('(\d{' + $IdWidth + '})')) + '$'
    return [pscustomobject]@{ Like = $like; Pattern = $pattern; KeyFormat = $KeyFormat; IdWidth = $IdWidth }
}

function Get-DbShipmentPoolSql {
    # Newest shipments at a status, by engine: config.performance.edi
    # .poolSql.<type> (one bind, the status id; {LIMIT} the row limit;
    # {CARRIER} where the carrier filter goes, if the statement wants one),
    # else the shipped statements. -RequireCarrier $true (the default, the
    # EDI kinds) keeps only loads WITH a carrier; $false (a TU kind that
    # writes no carrier) takes any load at the status.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$Settings, [bool] $RequireCarrier = $true, [string] $KeyLike = '',
          [string[]] $ExtraColumns = @())
    $type = 'oracle'
    if ($Settings.PSObject.Properties['Type'] -and "$($Settings.Type)" -ne '') { $type = ([string]$Settings.Type).ToLower() }
    $carrier = ''
    if ($RequireCarrier) { $carrier = ' AND C.CARR_CD IS NOT NULL' }
    # -KeyLike: the key shape the pool accepts (Get-ShipmentKeyShape of the
    # family's format; a configured statement takes it as {KEYLIKE}). The
    # default is the SSM key, S<8 digits>_1_1.
    if ($KeyLike -eq '') { $KeyLike = (Get-ShipmentKeyShape -KeyFormat 'S{SHIPMENT_ID}_1_1' -IdWidth 8).Like }
    # -ExtraColumns (2026-11-03, the Budex GetAvailable request: the load's
    # start / end dates): more LD_LEG_T columns the pool reads off the load
    # row, NAMES the code validates (never data), appended to the shipped
    # select list; a configured statement places them with {EXTRA}.
    $extra = ''
    foreach ($col in @($ExtraColumns | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' })) {
        if ($col -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "'$col' is not a column name" }
        $extra += ', C.' + $col
    }
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['edi'] -and $perf.edi -and $perf.edi.PSObject.Properties['poolSql'] -and $perf.edi.poolSql) {
        $p = $perf.edi.poolSql.PSObject.Properties[$type]
        if ($p -and "$($p.Value)".Trim() -ne '') { return ([string]$p.Value).Replace('{CARRIER}', $carrier.Trim()).Replace('{KEYLIKE}', $KeyLike).Replace('{EXTRA}', $extra) }
    }
    # The row limit is a number the code computes, never data, so it goes
    # into the text as {LIMIT} - SQL Server's TOP will not take a string
    # bind; the status id is the one bind.
    # Only SSM-shaped keys (S<8 digits>_1_1): the newest loads in transit are
    # EDI / numeric keys the flows cannot name, so the shape is filtered in
    # the database, not after the fact.
    if ($type -eq 'sqlserver') {
        return 'SELECT TOP ({LIMIT}) A.SHPM_NUM, C.LD_LEG_ID, C.CUR_OPTLSTAT_ID, C.CARR_CD, A.FRM_SHPG_LOC_CD, A.TO_SHPG_LOC_CD' + $extra + ' FROM SHPM_T A JOIN LD_LEG_DETL_T B ON B.SHPM_ID = A.SHPM_ID JOIN LD_LEG_T C ON C.LD_LEG_ID = B.LD_LEG_ID WHERE C.CUR_OPTLSTAT_ID = ?' + $carrier + " AND A.SHPM_NUM LIKE '" + $KeyLike + "' ESCAPE '\' ORDER BY A.SHPM_ID DESC"
    }
    return 'SELECT * FROM (SELECT A.SHPM_NUM, C.LD_LEG_ID, C.CUR_OPTLSTAT_ID, C.CARR_CD, A.FRM_SHPG_LOC_CD, A.TO_SHPG_LOC_CD' + $extra + ' FROM SHPM_T A JOIN LD_LEG_DETL_T B ON B.SHPM_ID = A.SHPM_ID JOIN LD_LEG_T C ON C.LD_LEG_ID = B.LD_LEG_ID WHERE C.CUR_OPTLSTAT_ID = ?' + $carrier + " AND A.SHPM_NUM LIKE '" + $KeyLike + "' ESCAPE '\' ORDER BY A.SHPM_ID DESC) WHERE ROWNUM <= {LIMIT}"
}

function Get-DbShipmentPool {
    <#
        N shipments in THIS load database at $StatusId, newest first, whose
        key matches $KeyPattern (group 1 = the 8-digit shipment number;
        default the SSM key S<8 digits>_1_1). Any shipment - harness-made or
        real. -RequireCarrier $true (the default): only loads with a carrier,
        filtered in the database and again here; $false: any load at the
        status (a TU kind that writes no carrier). Fewer than N found =
        refused by name.
    #>
    param([Parameter(Mandatory = $true)]$Settings, [Parameter(Mandatory = $true)][int] $StatusId, [Parameter(Mandatory = $true)][int] $Count,
          [string] $KeyPattern = '^S(\d{8})_1_1$', [Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '', [string] $Password = '',
          [scriptblock] $Invoker, $Server, [bool] $RequireCarrier = $true, [string] $KeyLike = '', [switch] $AllowFewer, [string[]] $ExtraColumns = @())
    if ($Count -lt 1) { throw "a pool needs at least one shipment - got $Count" }
    $limit = [Math]::Max(50, $Count * 5)
    $sql = (Get-DbShipmentPoolSql -Config $Config -Settings $Settings -RequireCarrier $RequireCarrier -KeyLike $KeyLike -ExtraColumns $ExtraColumns).Replace('{LIMIT}', [string]$limit)
    # The load values a TU value kind may write (brewery, destination,
    # origin): each with a source column (config.performance.tu
    # .valueSources) is read off the row into a property named by the kind.
    $valueCols = @{}
    foreach ($vk in @(Get-TuValueKinds)) { $src = Get-TuValueSource -Config $Config -Kind $vk; if ($src -ne '') { $valueCols[$vk] = $src } }
    $binds = @([string]$StatusId)
    $res = Invoke-DbQuery -Settings $Settings -Sql $sql -Binds $binds -Password $Password -Config $Config -HarnessRoot $HarnessRoot -Invoker $Invoker -Server $Server
    $names = Get-HarnessStatusIdMap -Config $Config
    $out = @(); $seen = @{}
    foreach ($row in @($res.Rows)) {
        $k = "$(Get-RowValue $row 'SHPM_NUM')".Trim()
        $m = [regex]::Match($k, $KeyPattern)
        if (-not $m.Success) { continue }
        $num = $m.Groups[1].Value
        if ($seen.ContainsKey($num)) { continue }
        $carrier = "$(Get-RowValue $row 'CARR_CD')".Trim()
        if ($RequireCarrier -and $carrier -eq '') { continue }
        $seen[$num] = $true
        $sid = "$(Get-RowValue $row 'CUR_OPTLSTAT_ID')".Trim(); if ($sid -match '^(\d+)(\.0+)?$') { $sid = $Matches[1] }
        $sname = ''; if ($names.ContainsKey($sid)) { $sname = $names[$sid] }
        $o = [pscustomobject]@{ ShipmentNumber = $num; Key = $k; LoadId = "$(Get-RowValue $row 'LD_LEG_ID')".Trim(); StatusId = $sid; StatusName = $sname; Carrier = $carrier }
        foreach ($vk in @(Get-TuValueKinds)) {
            $val = ''
            if ($valueCols.ContainsKey($vk)) { $val = "$(Get-RowValue $row $valueCols[$vk])".Trim() }
            $o | Add-Member -NotePropertyName (Get-TuValuePropertyName $vk) -NotePropertyValue $val
        }
        # -ExtraColumns: each read off the row into a property of its own name (the load's STRD_DTT / END_DTT for the Budex request).
        foreach ($col in @($ExtraColumns | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' })) {
            if (-not $o.PSObject.Properties[$col]) { $o | Add-Member -NotePropertyName $col -NotePropertyValue ("$(Get-RowValue $row $col)".Trim()) }
        }
        $out += $o
        if ($out.Count -ge $Count) { break }
    }
    if ($out.Count -lt $Count -and -not $AllowFewer) {
        $withCarrier = ''
        if ($RequireCarrier) { $withCarrier = ' with a carrier' }
        throw "only $($out.Count) shipment(s) at status $StatusId$withCarrier and a key shaped $KeyPattern in $($Settings.User)@$($Settings.JdbcUrl) (asked $Count from the newest $limit rows)"
    }
    return @($out)
}

function Get-TuValuePropertyName {
    # The shipment-row property a value kind is carried in: Brewery,
    # Destination, Origin.
    param([Parameter(Mandatory = $true)][string] $Kind)
    return ($Kind.Substring(0, 1).ToUpper() + $Kind.Substring(1))
}

function Get-DbShipmentPoolSpread {
    <#
        N shipments SPREAD EQUALLY over several statuses (owner, 2026-10-27,
        the Delete rows: "take from any operational status try to keep
        eqal within all"): one pool per status (Get-DbShipmentPool, newest
        first, fewer allowed), then one from each status in turn until N
        are taken - a status that runs dry is skipped and the others fill
        the gap. Fewer than N in all = refused by name with the count per
        status. Returns the rows (each with StatusId / StatusName) and
        ByStatus (status name -> taken).
    #>
    param([Parameter(Mandatory = $true)]$Settings, [Parameter(Mandatory = $true)][int[]] $StatusIds, [Parameter(Mandatory = $true)][int] $Count,
          [string] $KeyPattern = '^S(\d{8})_1_1$', [string] $KeyLike = '', [bool] $RequireCarrier = $false, [Parameter(Mandatory = $true)]$Config,
          [string] $HarnessRoot = '', [string] $Password = '', [scriptblock] $Invoker, $Server, [string[]] $ExtraColumns = @())
    if ($Count -lt 1) { throw "a pool needs at least one shipment - got $Count" }
    if (@($StatusIds).Count -eq 0) { throw 'no statuses to spread over' }
    $names = Get-HarnessStatusIdMap -Config $Config
    $pools = [ordered]@{}
    foreach ($sid in @($StatusIds | Select-Object -Unique)) {
        $pools[[string]$sid] = New-Object System.Collections.ArrayList
        foreach ($r in @(Get-DbShipmentPool -Settings $Settings -StatusId $sid -Count $Count -KeyPattern $KeyPattern -KeyLike $KeyLike -RequireCarrier $RequireCarrier `
                             -Config $Config -HarnessRoot $HarnessRoot -Password $Password -Invoker $Invoker -Server $Server -AllowFewer -ExtraColumns $ExtraColumns)) { [void]$pools[[string]$sid].Add($r) }
    }
    $taken = @(); $byStatus = [ordered]@{}
    $seen = @{}
    while ($taken.Count -lt $Count) {
        $progress = $false
        foreach ($sid in @($pools.Keys)) {
            if ($taken.Count -ge $Count) { break }
            $list = $pools[$sid]
            while ($list.Count -gt 0) {
                $r = $list[0]; $list.RemoveAt(0)
                if ($seen.ContainsKey($r.ShipmentNumber)) { continue }
                $seen[$r.ShipmentNumber] = $true
                $taken += $r; $progress = $true
                $sn = $r.StatusName; if (-not $sn) { $sn = "status $sid" }
                if (-not $byStatus.Contains($sn)) { $byStatus[$sn] = 0 }
                $byStatus[$sn]++
                break
            }
        }
        if (-not $progress) { break }
    }
    if ($taken.Count -lt $Count) {
        $have = @($byStatus.Keys | ForEach-Object { '{0} {1}' -f $byStatus[$_], $_ }) -join ', '
        $asked = @($StatusIds | ForEach-Object { $n = [string]$_; if ($names.ContainsKey($n)) { $names[$n] } else { "status $n" } }) -join ' / '
        throw "only $($taken.Count) shipment(s) with a key shaped $KeyPattern at $asked$(if ($RequireCarrier) { ' with a carrier' }) in $($Settings.User)@$($Settings.JdbcUrl) (asked $Count; found $have)"
    }
    return [pscustomobject]@{ Taken = @($taken); ByStatus = $byStatus }
}

# ---------------------------------------------------------------- existing shipments: the harness side
function Get-HarnessCreatedShipments {
    <#
        Every shipment the harness ADDed, newest run first: out\<run>\
        manifest.csv ADD rows of the wanted families, one entry per shipment
        number (the newest run wins), each with the `fields` spec of the
        scenario that created it - from a registry copy in the run folder
        (scenarios-*.csv, a performance run) or the shipped registry for
        the family (config.registries) - resolved AS OF the run's day, so a
        {{TODAY}} the ADD carried stays the date the ADD carried. Fields is
        $null when the creating scenario can no longer be found; such a
        shipment is reported, never used.
    #>
    param([Parameter(Mandatory = $true)][string] $OutRoot, [string[]] $Families = @('SSM'), [Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $out = @(); $seen = @{}
    if (-not (Test-Path $OutRoot)) { return @() }
    $wantFam = @($Families | ForEach-Object { "$_".Trim().ToUpper() })
    $shipped = @{}
    foreach ($key in 'regression', 'modifyNonSsm') {
        $path = ''
        $rp = $Config.PSObject.Properties['registries']
        if ($rp -and $rp.Value -and $rp.Value.PSObject.Properties[$key] -and "$($rp.Value.$key)".Trim() -ne '') { $path = "$($rp.Value.$key)".Trim() }
        elseif ($key -eq 'regression') { $path = 'scenarios.csv' } else { $path = 'scenarios-nonssm.csv' }
        if ($HarnessRoot) { $path = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $path }
        if (Test-Path $path) { foreach ($r in @(Import-Csv -Path $path)) { $sid = (Get-RowValue $r 'scenario_id').Trim(); if ($sid -and -not $shipped.ContainsKey($sid)) { $shipped[$sid] = $r } } }
    }
    $dirs = @(Get-ChildItem -Path $OutRoot -Directory | Sort-Object Name -Descending)
    foreach ($d in $dirs) {
        $mp = Join-Path $d.FullName 'manifest.csv'
        if (-not (Test-Path $mp)) { continue }
        $rows = @()
        try { $rows = @(Import-Csv -Path $mp) } catch { continue }
        $local = @{}
        foreach ($csv in @(Get-ChildItem -Path $d.FullName -Filter 'scenarios*.csv' -File)) {
            try { foreach ($r in @(Import-Csv -Path $csv.FullName)) { $sid = (Get-RowValue $r 'scenario_id').Trim(); if ($sid -and -not $local.ContainsKey($sid)) { $local[$sid] = $r } } } catch { }
        }
        $runDay = $null
        $dm = [regex]::Match($d.Name, '(\d{8})')
        if ($dm.Success) { try { $runDay = [datetime]::ParseExact($dm.Groups[1].Value, 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture) } catch { $runDay = $null } }
        if (-not $runDay) { $runDay = $d.LastWriteTime.Date }
        foreach ($m in $rows) {
            if ([string]$m.MsgType -ne 'ADD') { continue }
            $fam = (Get-RowValue $m 'Family').Trim().ToUpper(); if ($fam -eq '') { $fam = 'SSM' }
            if ($wantFam -notcontains $fam) { continue }
            $ship = [string]$m.LegacyShipNum
            if ($ship -eq '' -or $seen.ContainsKey($ship)) { continue }
            $seen[$ship] = $true
            $sid = [string]$m.ScenarioId
            $reg = $null
            if ($local.ContainsKey($sid)) { $reg = $local[$sid] } elseif ($shipped.ContainsKey($sid)) { $reg = $shipped[$sid] }
            $fields = $null; $famCol = ''; $queueCol = ''
            if ($reg) {
                $fields = Resolve-FieldSpecAsOf -Text (Get-RowValue $reg 'fields') -Date $runDay -Config $Config
                $famCol = (Get-RowValue $reg 'family').Trim(); $queueCol = (Get-RowValue $reg 'queue').Trim()
            }
            $out += [pscustomobject]@{
                ShipmentNumber = $ship; Family = $fam; FamilyColumn = $famCol; ScenarioId = $sid; Name = (Get-RowValue $m 'Name')
                RunId = $d.Name; RunDay = $runDay; Queue = [string]$m.Queue; QueueColumn = $queueCol; Fields = $fields; Registry = $reg
            }
        }
    }
    return @($out)
}

function Resolve-FieldSpecAsOf {
    # A `fields` spec with its {{TODAY+n}} tokens resolved for $Date (the
    # day the ADD went out), every other token left alone: the MODIFY to an
    # older shipment then carries the dates its ADD carried, not today's.
    # Same date rule as Resolve-HarnessTokens (real date arithmetic, the
    # record's pattern or the |pattern suffix).
    param([AllowEmptyString()][string] $Text, [Parameter(Mandatory = $true)][datetime] $Date, $Config)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $day = $Date.Date
    return [regex]::Replace($Text, '\{\{TODAY([+-]\d+)?(?:\|([A-Za-z]{8}))?\}\}', {
        param($m)
        $days = 0; if ($m.Groups[1].Success) { $days = [int]$m.Groups[1].Value }
        $fmt = ''; if ($m.Groups[2].Success) { $fmt = $m.Groups[2].Value }
        ConvertTo-HarnessDate -Date ($day.AddDays($days)) -Format $fmt
    })
}

function Select-ExistingShipments {
    <#
        Which of the harness-created shipments can take a MODIFY of this
        kind: in the database ($DbRows from Get-ExistingShipmentsFromDb), with a
        load, at $Status, with a creating scenario on file. Newest first,
        the first $Count taken. Returns Taken and the counts of why the
        rest were not (so the message can say "only 11 at PLANNED").
        -AnyCreator: a TU kind repeats nothing of the creating scenario, so
        a shipment whose creator is no longer on file still qualifies.
        -RequireCarrier: a kind that writes the load's carrier into the
        message skips a load without one (counted), never defaults it.
    #>
    param([object[]] $Created = @(), [Parameter(Mandatory = $true)][hashtable] $DbRows, [Parameter(Mandatory = $true)][string] $Status, [Parameter(Mandatory = $true)][int] $Count,
          [switch] $AnyCreator, [switch] $RequireCarrier)
    $taken = @(); $why = [ordered]@{ 'not in the database (or no load)' = 0; 'at another status' = 0; 'creating scenario not on file' = 0; 'no carrier on the load' = 0 }
    $byStatus = @{}
    foreach ($c in @($Created)) {
        if (-not $DbRows.ContainsKey($c.ShipmentNumber)) { $why['not in the database (or no load)']++; continue }
        $row = $DbRows[$c.ShipmentNumber]
        if ($row.LoadId -eq '') { $why['not in the database (or no load)']++; continue }
        if ($row.StatusName -cne $Status.ToUpper()) {
            $why['at another status']++
            $sn = $row.StatusName; if (-not $sn) { $sn = "status $($row.StatusId)" }
            if (-not $byStatus.ContainsKey($sn)) { $byStatus[$sn] = 0 }
            $byStatus[$sn]++
            continue
        }
        if (-not $AnyCreator -and $null -eq $c.Fields) { $why['creating scenario not on file']++; continue }
        if ($RequireCarrier -and "$($row.Carrier)".Trim() -eq '') { $why['no carrier on the load']++; continue }
        if ($taken.Count -lt $Count) {
            $taken += [pscustomobject]@{
                ShipmentNumber = $c.ShipmentNumber; Family = $c.Family; FamilyColumn = $c.FamilyColumn; ScenarioId = $c.ScenarioId; Name = $c.Name
                RunId = $c.RunId; Fields = $c.Fields; LoadId = $row.LoadId; StatusName = $row.StatusName; Carrier = $row.Carrier
            }
        }
    }
    return [pscustomobject]@{ Taken = @($taken); Why = $why; ByStatus = $byStatus; Candidates = @($Created).Count }
}

function New-ExistingShipmentRegistry {
    <#
        The registry of MODIFY-only rows for $Existing (Select-
        ExistingShipments' Taken): row i = the creating scenario's `fields`
        (so the record is the one TMS holds), action_sequence MODIFY,
        modify_ship_id = the shipment, modify_fields = the i-th of
        $ModifyScenarios (cycled; loaded registry rows), applicable_statuses
        = $Status, family = the creator's. Written with $Columns (the
        registry's header) in the usual CSV shape; loaded back before it is
        returned.
    #>
    param([object[]] $Existing = @(), [object[]] $ModifyScenarios = @(), [Parameter(Mandatory = $true)][string] $Status,
          [Parameter(Mandatory = $true)][string] $OutPath, [string[]] $Columns = @(), $Config, [hashtable] $FieldMap, [hashtable] $FieldMaps,
          [string] $Suffix = 'X', [switch] $Force)
    if (@($Existing).Count -eq 0) { throw 'no existing shipments to write' }
    if (@($ModifyScenarios).Count -eq 0) { throw 'no MODIFY scenario to apply - tick at least one' }
    if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }
    if ($Columns.Count -eq 0) {
        $Columns = @('scenario_id', 'enabled', 'name', 'description', 'queue', 'applicable_statuses', 'action_sequence', 'setup_actions', 'stop_add_actions', 'fields', 'add_fields') +
                   @(Get-HarnessModifyMsgTypes | ForEach-Object { Get-HarnessModifyFieldColumn $_ }) + @('modify_ship_id', 'delay_seconds', 'allow_invalid_dates', 'expected_status', 'family')
    }
    foreach ($need in @('scenario_id', 'name', 'applicable_statuses', 'action_sequence', 'setup_actions', 'stop_add_actions', 'fields', 'modify_fields', 'modify_ship_id', 'family')) {
        if ($Columns -notcontains $need) { $Columns += $need }
    }
    $modCols = @(Get-HarnessModifyMsgTypes | ForEach-Object { Get-HarnessModifyFieldColumn $_ })
    $width = [Math]::Max(3, ([string]@($Existing).Count).Length)
    $lines = @((@($Columns | ForEach-Object { ConvertTo-HarnessCsvCell $_ }) -join ','))
    $made = @()
    for ($i = 0; $i -lt @($Existing).Count; $i++) {
        $e = $Existing[$i]
        $mod = $ModifyScenarios[$i % @($ModifyScenarios).Count]
        $cells = @{}
        foreach ($c in $Columns) { $cells[$c] = '' }
        $cells['scenario_id'] = ('{0}_{1}{2}' -f $e.ScenarioId, $Suffix, ([string]($i + 1)).PadLeft($width, '0'))
        $cells['enabled'] = 'Y'
        $cells['name'] = ('{0} on {1}' -f $mod.Name, $e.ShipmentNumber)
        $cells['description'] = ('{0} applied to existing shipment {1} (created by {2} in {3}, load {4}, {5})' -f $mod.ScenarioId, $e.ShipmentNumber, $e.ScenarioId, $e.RunId, $e.LoadId, $e.StatusName)
        $cells['applicable_statuses'] = $Status.ToUpper()
        $cells['action_sequence'] = 'MODIFY'
        $cells['fields'] = [string]$e.Fields
        $cells['modify_fields'] = [string](Get-RowValue $mod.Row0 'modify_fields')
        foreach ($mc in $modCols) { if ($mc -ne 'modify_fields') { $cells[$mc] = '' } }
        $cells['modify_ship_id'] = [string]$e.ShipmentNumber
        $cells['family'] = [string]$e.FamilyColumn
        $cells['allow_invalid_dates'] = 'Y'   # an older shipment's dates may be in the past: TMS holds them, the MODIFY repeats them
        $lines += (@($Columns | ForEach-Object { ConvertTo-HarnessCsvCell ([string]$cells[$_]) }) -join ',')
        $made += [pscustomobject]@{ ScenarioId = $cells['scenario_id']; ShipmentNumber = $e.ShipmentNumber; Modify = $mod.ScenarioId; Creator = $e.ScenarioId; LoadId = $e.LoadId; Status = $e.StatusName; Carrier = $e.Carrier; Family = $e.Family }
    }
    $dir = Split-Path -Parent $OutPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($OutPath, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $back = @(Import-HarnessScenarios -Path $OutPath -FieldMap $FieldMap -FieldMaps $FieldMaps -Config $Config)
    if ($back.Count -ne @($Existing).Count) { throw "wrote $(@($Existing).Count) row(s) to $OutPath but $($back.Count) load back" }
    return [pscustomobject]@{ Path = $OutPath; Count = $back.Count; Rows = @($made) }
}

# ---------------------------------------------------------------- EDI run files
function Write-EdiRunFiles {
    <#
        An EDI performance run's files: one payload per shipment (its
        row's template with the listed elements replaced - the kind's rows
        dealt in turn), each row's template in the run folder
        (templates-edi\<row>.xml - what Test-Payload compares the row's
        messages against), and manifest.csv in the shape every
        other run has: MsgType MODIFY (one message to an existing shipment,
        sent in the MODIFY phase), Phase MODIFY, EnvelopeAction the flow's
        Action, PayloadKind EDI, Template the file, AppliedFields the
        elements, RunKind PERFORMANCE. Nothing is sent here.
    #>
    param([Parameter(Mandatory = $true)]$Config, $Edi, [object[]] $Rows = @(), [object[]] $Shipments = @(), [Parameter(Mandatory = $true)][string] $RunDir,
          [Parameter(Mandatory = $true)][string] $RunId, [Parameter(Mandatory = $true)][string] $Queue, [string] $QueueLabel = '', [switch] $Append)
    # Since 2026-10-28 a kind may have SEVERAL rows (-Rows; EDI_214 = EDI 214
    # A + EDI214 AA, EDI_990 = EDI 990 D + EDI 990 A - owner: "combine ...
    # sending them equally"): the shipments are DEALT over the rows in turn
    # (the first to the first row, the second to the second, ...), so every
    # row gets an equal share (the first rows one more when N does not
    # divide) and the messages alternate in the send order; each message is
    # built from ITS row's template and change elements and proved against
    # that template (manifest Template, one file per row under
    # templates-edi\). -Edi alone is the one-row case, as before. -Append
    # adds to a run that already has a manifest, continuing the sequence.
    if (@($Rows).Count -eq 0) { if ($null -eq $Edi) { throw 'Write-EdiRunFiles: -Edi or -Rows' }; $Rows = @($Edi) }
    if (@($Shipments).Count -eq 0) { throw 'no shipments for the EDI run' }
    $mpath = Join-Path $RunDir 'manifest.csv'
    $seq = 0
    if (Test-Path $mpath) {
        if (-not $Append) { throw "run '$RunId' already has a manifest under $RunDir" }
        foreach ($m in @(Import-Csv -Path $mpath)) { $n = 0; if ([int]::TryParse([string]$m.Seq, [ref]$n) -and $n -gt $seq) { $seq = $n } }
    }
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $tdir = Join-Path $RunDir 'templates-edi'
    New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $tfiles = @{}; $perRow = [ordered]@{}
    foreach ($row in $Rows) {
        $tf = 'templates-edi\' + $row.ScenarioId + '.xml'
        Write-PayloadFile -Path (Join-Path $RunDir $tf) -Content $row.Payload
        $tfiles[$row.ScenarioId] = $tf
        $perRow[$row.ScenarioId] = 0
    }
    $manifest = @(); $dealt = 0
    foreach ($s in $Shipments) {
        $seq++
        $Edi = $Rows[$dealt % $Rows.Count]; $dealt++
        $perRow[$Edi.ScenarioId]++
        $tfile = $tfiles[$Edi.ScenarioId]
        $built = New-EdiPayload -Template $Edi.Payload -Elements $Edi.ChangeElements -ShipmentNumber $s.ShipmentNumber -Carrier $s.Carrier -Config $Config
        $sid = ('{0}_E{1}' -f $Edi.ScenarioId, ([string]$seq).PadLeft(3, '0'))
        $file = ('{0:d3}_{1}_{2}_{3}_{4}_{5}.xml' -f $seq, $sid, $Edi.Status, $QueueLabel, $s.ShipmentNumber, $Edi.Action)
        Write-PayloadFile -Path (Join-Path $RunDir $file) -Content $built.Text
        $manifest += [pscustomobject]@{
            RunId = $RunId; Seq = $seq; ScenarioId = $sid; TestCaseId = (Get-TestCaseId -ScenarioId $sid -Status $Edi.Status); Status = $Edi.Status
            Name = $Edi.Name; Description = ('{0} to existing shipment {1} (load {2}, carrier {3}, {4})' -f $Edi.Action, $s.ShipmentNumber, $s.LoadId, $s.Carrier, $Edi.Status)
            Queue = $Queue; QueueLabel = $QueueLabel; MsgType = 'MODIFY'; LegacyShipNum = $s.ShipmentNumber; File = $file
            AppliedFields = ($built.Applied -join ';'); DelayAfterSeconds = 0; ExpectedStatus = ''; RequiredStatus = $Edi.Status
            ActionSequence = 'MODIFY'; Phase = 'MODIFY'; EnvelopeAction = $Edi.Action; Family = ''; RunKind = (Get-HarnessRunKindPerformance)
            PayloadKind = 'EDI'; Template = $tfile; Carrier = $s.Carrier; SystemLoadId = $s.LoadId
        }
    }
    if ($Append -and (Test-Path $mpath)) {
        # Export-Csv -Append refuses a row whose columns differ from the file's; every EDI row has the same shape.
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII -Append
    } else {
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII
    }
    # Template: the one file of a one-row kind (as before); Templates and
    # PerRow (row -> messages dealt to it) for every kind.
    $one = ''; if ($Rows.Count -eq 1) { $one = $tfiles[$Rows[0].ScenarioId] }
    return [pscustomobject]@{ Manifest = @($manifest); Template = $one; Templates = @($Rows | ForEach-Object { $tfiles[$_.ScenarioId] }); PerRow = $perRow; Count = $manifest.Count }
}

# ---------------------------------------------------------------- the TU registry: status messages to existing shipments
# (owner, 2026-10-21: "in scenarios template - in TU sheet some payloads and
# what to change ... this is for performance testing - picked, download and
# closed ... on already existing shipments but dont send add and scaled
# also dont send and also tender update - we did tender updates before").
# A TU row is an SSM LegacyData message whose <Data> record is the TEMPLATE
# and whose change_fields say where the shipment number, the carrier and
# the date stamps sit: '<kind>@<offset>:<length>' tokens, offsets 1-based
# as fieldmap.csv counts them. Nothing outside those fields ever changes.

function Get-TuRegistryPath {
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = 'scenarios-tu.csv'
    $rp = $Config.PSObject.Properties['registries']
    if ($rp -and $rp.Value) {
        $ep = $rp.Value.PSObject.Properties['tu']
        if ($ep -and "$($ep.Value)".Trim() -ne '') { $path = "$($ep.Value)".Trim() }
    }
    if ($HarnessRoot) { $path = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $path }
    return $path
}

function Get-TuFieldKinds { return @('shipmentNumber', 'carrier', 'date') + (Get-TuValueKinds) }

function Get-TuValueKinds {
    # The change-field kinds that take a VALUE OF THE LOAD as TMS holds it
    # (2026-10-27, the Delete WMS row: "change shipment id which here is RMR
    # KeY and origin and destination"): config.performance.tu.valueSources
    # names the SHPM_T column each is read from (brewery FRM_SHPG_LOC_CD,
    # destination TO_SHPG_LOC_CD); a kind the notes name that has no source
    # there (origin - TMS holds no such column) is reported at import and
    # the template's value stays.
    return @('brewery', 'destination', 'origin')
}

function Get-TuValueSource {
    # The SHPM_T column a value kind is read from, '' when none is configured.
    param($Config, [Parameter(Mandatory = $true)][string] $Kind)
    $tu = $null
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['tu'] -and $perf.tu) { $tu = $perf.tu }
    if ($tu -and $tu.PSObject.Properties['valueSources'] -and $tu.valueSources) {
        $p = $tu.valueSources.PSObject.Properties[$Kind]
        if ($p -and "$($p.Value)".Trim() -ne '') { return "$($p.Value)".Trim() }
    }
    return ''
}

function ConvertFrom-TuChangeFields {
    # 'shipmentNumber@2:8;shipmentNumber@18:8;carrier@118:4;date@49:14' ->
    # objects { Kind, Offset (1-based), Length, Spec }. A shipment number
    # field is 6 to 8 wide (the family's id width - 8 for SSM / WRS, the
    # WMS RMRKey 6 digits in a 7-wide attribute), a date field a 14-char
    # stamp; overlaps are refused. The value kinds (brewery, destination,
    # origin) take the load's value, padded to the field.
    param([AllowEmptyString()][string] $Text, [string] $At = 'change_fields')
    $out = @()
    $kinds = @(Get-TuFieldKinds)
    foreach ($tok in ("$Text" -split '[;,]')) {
        $t = $tok.Trim()
        if ($t -eq '') { continue }
        $m = [regex]::Match($t, '^([A-Za-z]+)@(\d+):(\d+)$')
        if (-not $m.Success -or $kinds -cnotcontains $m.Groups[1].Value) { throw "$At : '$t' is not <$($kinds -join '|')>@<offset>:<length>" }
        $kind = $m.Groups[1].Value; $off = [int]$m.Groups[2].Value; $len = [int]$m.Groups[3].Value
        if ($off -lt 1 -or $len -lt 1) { throw "$At : '$t' - offsets start at 1 and a field has a length" }
        if ($kind -eq 'shipmentNumber' -and ($len -lt 6 -or $len -gt 8)) { throw "$At : '$t' - a shipment number field is 6 to 8 wide (the family's id width)" }
        if ($kind -eq 'date' -and $len -ne 14) { throw "$At : '$t' - a date field is a 14-char yyyyMMddHHmmss stamp" }
        foreach ($o in $out) {
            if ($off -lt ($o.Offset + $o.Length) -and $o.Offset -lt ($off + $len)) { throw "$At : '$t' overlaps '$($o.Spec)'" }
        }
        $out += [pscustomobject]@{ Kind = $kind; Offset = $off; Length = $len; Spec = ('{0}@{1}:{2}' -f $kind, $off, $len) }
    }
    return @($out)
}

function ConvertTo-TuChangeFieldSpec {
    param([object[]] $Fields = @())
    return (@($Fields | ForEach-Object { $_.Spec }) -join ';')
}

function Test-TuDateStamp {
    # A 14-char yyyyMMddHHmmss stamp whose date parses in the record's
    # ordering (ConvertFrom-HarnessDate) and whose time is a real time.
    param([AllowEmptyString()][string] $Value)
    if ("$Value" -notmatch '^\d{14}$') { return $false }
    try { $null = ConvertFrom-HarnessDate -Value $Value.Substring(0, 8) } catch { return $false }
    return ($Value.Substring(8) -match '^([01]\d|2[0-3])[0-5]\d[0-5]\d$')
}

function ConvertFrom-TuNotes {
    <#
        The sheet's free-text notes column, read for the three things it may
        say: "the dates can be 1 week later" (DateDays 7; "N day(s) later"
        too), the operational status the shipment should be at (any status
        name of the confirmed map found in the text, longest first), and
        the values to replace - a 4-letter carrier code ("CARRIER ID that is
        MUWQ") and an 8-digit shipment number ("the shipment id is ...
        45471186"). Names and numbers, never positions: the positions come
        from the record (Find-TuChangeFields).
    #>
    param([AllowEmptyString()][string] $Notes, $Config)
    $text = "$Notes"
    $days = 0
    $m = [regex]::Match($text, '(\d+)\s*(week|day)s?\s+later', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($m.Success) { $days = [int]$m.Groups[1].Value; if ($m.Groups[2].Value.ToLower() -eq 'week') { $days = $days * 7 } }
    $status = ''
    $statusNames = @()
    if ($Config) {
        $map = Get-HarnessStatusIdMap -Config $Config
        $statusNames = @($map.Values | Sort-Object -Unique)
        $norm = [regex]::Replace($text.ToUpper(), '[^A-Z]', '')
        foreach ($n in @($statusNames | Sort-Object { $_.Length } -Descending)) {
            if ($norm.IndexOf([regex]::Replace($n, '[^A-Z]', '')) -ge 0) { $status = $n; break }
        }
    }
    # "take from any operational status" / "keep all operational status
    # equal" (the Delete rows, 2026-10-27): the shipments come from EVERY
    # status, spread equally - status ANY.
    if ($text -match '(?i)(any|all)\s+operational\s+status|operational\s+status\s+equal') { $status = 'ANY' }
    $carriers = @(); $numbers = @()
    foreach ($tok in ($text -split '[^A-Za-z0-9]+')) {
        if ($tok -cmatch '^[A-Z]{4}$' -and $statusNames -notcontains $tok -and $carriers -notcontains $tok) { $carriers += $tok }
        elseif ($tok -match '^\d{8}$' -and $numbers -notcontains $tok) { $numbers += $tok }
    }
    # The load values the notes name (origin / destination / brewery code) -
    # the value kinds; positions come from the family's field map.
    $values = @()
    foreach ($k in @(Get-TuValueKinds)) {
        $word = $k; if ($k -eq 'brewery') { $word = 'brewery\s*code|brewery' }
        if ($text -match ('(?i)\b(' + $word + ')')) { $values += $k }
    }
    return [pscustomobject]@{ DateDays = $days; Status = $status; Carriers = @($carriers); Numbers = @($numbers); Values = @($values) }
}

function Find-TuChangeFields {
    <#
        WHERE a TU template's record names the shipment, the carrier and
        its date stamps - the import tool's detection, pinned by tests.
          shipment number: the SSM record shape (fieldmap SHIP_NUM_A =
            SHIP_NUM_B, 8 digits, as every SSM ADD / MODIFY carries it)
            or, failing that, the record's first space-delimited token when
            it is 8 digits (the TNRDUP shape: the number IS the first
            field). Every occurrence of it in the record is a field. A
            number the notes name that is not this one fails the row.
          carrier: each 4-letter code the notes name (ConvertFrom-TuNotes)
            that the record carries - every occurrence. None named = no
            carrier field: the message keeps the carrier the sheet carries.
          dates (-Dates, i.e. the notes ask for them): every 14-char stamp
            in the record that is a real date and time (Test-TuDateStamp),
            scanned left to right as '20' + 12 digits.
        Returns { ShipmentNumber, Fields }.
    #>
    param([Parameter(Mandatory = $true)][string] $Record, [hashtable] $FieldMap, [string[]] $Carriers = @(), [string[]] $Numbers = @(), [switch] $Dates)
    $num = ''
    if ($FieldMap -and $FieldMap.ContainsKey('SHIP_NUM_A') -and $FieldMap.ContainsKey('SHIP_NUM_B')) {
        $fa = $FieldMap['SHIP_NUM_A']; $fb = $FieldMap['SHIP_NUM_B']
        $need = [Math]::Max($fa.Offset + $fa.Length, $fb.Offset + $fb.Length) - 1
        if ($Record.Length -ge $need) {
            $a = Get-RecordField -Record $Record -FieldMap $FieldMap -Name 'SHIP_NUM_A'
            $b = Get-RecordField -Record $Record -FieldMap $FieldMap -Name 'SHIP_NUM_B'
            if ($a -match '^\d{8}$' -and $a -ceq $b) { $num = $a }
        }
    }
    if ($num -eq '') {
        $first = ($Record -split ' ')[0]
        if ($first -match '^\d{8}$') { $num = $first }
    }
    if ($num -eq '') { throw 'cannot find the shipment number in the record: neither the SSM shape (SHIP_NUM_A = SHIP_NUM_B) nor an 8-digit first field' }
    foreach ($n in @($Numbers)) { if ($n -ne $num) { throw "the notes name shipment $n but the record's number is $num" } }
    $fields = @()
    foreach ($m in [regex]::Matches($Record, [regex]::Escape($num))) {
        $fields += [pscustomobject]@{ Kind = 'shipmentNumber'; Offset = $m.Index + 1; Length = 8; Spec = ('shipmentNumber@{0}:8' -f ($m.Index + 1)) }
    }
    foreach ($c in @($Carriers)) {
        $hits = [regex]::Matches($Record, [regex]::Escape($c))
        if ($hits.Count -eq 0) { throw "the notes name carrier $c but the record does not carry it" }
        foreach ($m in $hits) {
            $fields += [pscustomobject]@{ Kind = 'carrier'; Offset = $m.Index + 1; Length = $c.Length; Spec = ('carrier@{0}:{1}' -f ($m.Index + 1), $c.Length) }
        }
    }
    if ($Dates) {
        foreach ($m in [regex]::Matches($Record, '20\d{12}')) {
            if (-not (Test-TuDateStamp -Value $m.Value)) { continue }
            $fields += [pscustomobject]@{ Kind = 'date'; Offset = $m.Index + 1; Length = 14; Spec = ('date@{0}:14' -f ($m.Index + 1)) }
        }
        if (@($fields | Where-Object { $_.Kind -eq 'date' }).Count -eq 0) { throw 'the notes move the dates but the record carries no 14-char date stamp' }
    }
    $fields = @($fields | Sort-Object Offset)
    # Re-parse the spec so the overlap rule applies to what was found.
    $null = ConvertFrom-TuChangeFields -Text (ConvertTo-TuChangeFieldSpec -Fields $fields) -At 'detected fields'
    return [pscustomobject]@{ ShipmentNumber = $num; Fields = $fields }
}

function Find-FamilyTuChangeFields {
    <#
        WHERE a NON-SSM family's template names the shipment and the load
        values the notes ask for (2026-10-27, the Delete WRS / Delete WMS
        rows) - from the family's FIELD MAP, never by scanning:
          shipment number: every idFields entry of the family (WRS SHIP_NUM
            at 1, 8 wide; WMS RMR_KEY at 637, 7 wide - 6 digits and a
            space), the template's digits (the family's id width) agreeing
            across them.
          values ($Values, the notes' words): config.performance.tu
            .valueFields maps each kind to the field-map names it writes
            (brewery -> BREWERY_CODE and BREWERY_CODE_CTL, destination ->
            DESTINATION, origin -> ORIGIN); a kind with no source column
            (Get-TuValueSource) is SKIPPED and named in Skipped - the
            template keeps its value.
          dates (-Dates): as Find-TuChangeFields, 14-char stamps.
        Returns { ShipmentNumber, Fields, Skipped }.
    #>
    param([Parameter(Mandatory = $true)]$Family, [Parameter(Mandatory = $true)][string] $Record, [Parameter(Mandatory = $true)][hashtable] $FieldMap,
          [string[]] $Values = @(), [switch] $Dates, $Config)
    $fields = @(); $num = ''; $skipped = @()
    foreach ($idf in @($Family.IdFields)) {
        if (-not $FieldMap.ContainsKey($idf)) { throw "family $($Family.Name): idFields names '$idf', which is not in its field map" }
        $f = $FieldMap[$idf]
        $v = (Get-RecordField -Record $Record -FieldMap $FieldMap -Name $idf).Trim()
        if ($v -notmatch ('^\d{' + $Family.IdWidth + '}$')) { throw "$idf holds [$v], not a $($Family.IdWidth)-digit $($Family.Name) shipment number" }
        if ($num -eq '') { $num = $v } elseif ($v -ne $num) { throw "$idf holds [$v] but another id field holds [$num]" }
        $fields += [pscustomobject]@{ Kind = 'shipmentNumber'; Offset = $f.Offset; Length = $f.Length; Spec = ('shipmentNumber@{0}:{1}' -f $f.Offset, $f.Length) }
    }
    if ($num -eq '') { throw "family $($Family.Name) names no idFields - where is the shipment number?" }
    $valueFields = $null
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['tu'] -and $perf.tu -and $perf.tu.PSObject.Properties['valueFields'] -and $perf.tu.valueFields) { $valueFields = $perf.tu.valueFields }
    foreach ($k in @($Values | Sort-Object -Unique)) {
        if ((Get-TuValueKinds) -cnotcontains $k) { throw "'$k' is not a value kind ($((Get-TuValueKinds) -join ', '))" }
        if ((Get-TuValueSource -Config $Config -Kind $k) -eq '') { $skipped += "$k (no SHPM_T column names it - config.performance.tu.valueSources; the template's value stays)"; continue }
        $names = @()
        if ($valueFields) { $p = $valueFields.PSObject.Properties[$k]; if ($p -and $p.Value) { $names = @($p.Value | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' }) } }
        $hit = 0
        foreach ($n in $names) {
            if (-not $FieldMap.ContainsKey($n)) { continue }
            $f = $FieldMap[$n]
            $fields += [pscustomobject]@{ Kind = $k; Offset = $f.Offset; Length = $f.Length; Spec = ('{0}@{1}:{2}' -f $k, $f.Offset, $f.Length) }
            $hit++
        }
        if ($hit -eq 0) { throw "the notes name the $k but config.performance.tu.valueFields.$k names no field of the $($Family.Name) field map ($($names -join ', '))" }
    }
    if ($Dates) {
        foreach ($m in [regex]::Matches($Record, '20\d{12}')) {
            if (-not (Test-TuDateStamp -Value $m.Value)) { continue }
            $fields += [pscustomobject]@{ Kind = 'date'; Offset = $m.Index + 1; Length = 14; Spec = ('date@{0}:14' -f ($m.Index + 1)) }
        }
        if (@($fields | Where-Object { $_.Kind -eq 'date' }).Count -eq 0) { throw 'the notes move the dates but the record carries no 14-char date stamp' }
    }
    $fields = @($fields | Sort-Object Offset)
    $null = ConvertFrom-TuChangeFields -Text (ConvertTo-TuChangeFieldSpec -Fields $fields) -At 'detected fields'
    return [pscustomobject]@{ ShipmentNumber = $num; Fields = $fields; Skipped = @($skipped) }
}

function Get-TuFamilyForPayload {
    # Which family a TU template belongs to, from the message itself: a
    # <SenderID> that a configured family's envelope names (WRS), a message
    # without <Data> that a 'payload' family owns (the WMS RMRLoadDetails
    # XML), else SSM. Never by the row's name.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $PayloadText, [string] $HarnessRoot = '')
    $sender = ''
    $sm = [regex]::Match($PayloadText, '<SenderID>([^<]*)</SenderID>')
    if ($sm.Success) { $sender = $sm.Groups[1].Value.Trim() }
    $hasData = ($PayloadText.IndexOf('<Data>') -ge 0)
    foreach ($n in @(Get-HarnessFamilyNames -Config $Config)) {
        $fam = Get-HarnessFamily -Config $Config -Name $n -HarnessRoot $HarnessRoot
        if ($fam.IsDefault) { continue }
        if ($fam.RecordIs -eq 'payload' -and -not $hasData) { return $fam }
        if ($fam.RecordIs -eq 'data' -and $sender -ne '' -and $sender -ceq [string]$fam.SenderId) { return $fam }
    }
    return (Get-HarnessFamily -Config $Config -Name '' -HarnessRoot $HarnessRoot)
}

function Import-TuScenarios {
    <#
        scenarios-tu.csv (tools\Import-TuSheet.ps1 from the owner's TU
        sheet): one row per message - scenario_id, enabled, name, status
        (the operational status the shipment must be at), action (the
        PCSHeader Action: TNRDUP / PICKED / DOWNLD / CLOSED), change_fields
        (the ; list of <kind>@<offset>:<length> fields of the record that
        take the shipment's values), date_days (how many days after today
        the earliest date stamp lands; blank = the stamps stay as the sheet
        has them), payload (the template message). Validated row by row
        like the scenario registry: a bad file fails before anything is
        built. A disabled row (Scaled: "scaled also dont send") is kept in
        the file and never becomes a kind.
    #>
    param([Parameter(Mandatory = $true)][string] $Path, $Config, [switch] $IncludeDisabled, [string] $HarnessRoot = '')
    if (-not (Test-Path $Path)) { throw "TU registry not found: $Path" }
    $out = @(); $seen = @{}; $rowNum = 0
    $famCache = @{}; $mapCache = @{}
    foreach ($r in @(Import-Csv -Path $Path)) {
        $rowNum++
        $sid = (Get-RowValue $r 'scenario_id').Trim()
        if ($sid -eq '') { continue }
        $at = "scenarios-tu.csv row $rowNum scenario '$sid'"
        if ($seen.ContainsKey($sid)) { throw "$at : duplicate scenario_id" }
        $seen[$sid] = $true
        try { $enabled = ConvertTo-HarnessBool -Text (Get-RowValue $r 'enabled') -Default $true } catch { throw "$at : enabled - $($_.Exception.Message)" }
        $payload = [string](Get-RowValue $r 'payload')
        if ([string]::IsNullOrWhiteSpace($payload)) { throw "$at : payload is empty" }
        $payload = $payload.TrimEnd("`r", "`n", ' ', "`t")
        # The row's FAMILY (column family, blank = SSM; 2026-10-27, the
        # Delete WRS / Delete WMS rows): its record extraction (inside <Data>,
        # or the whole message for the WMS XML), its id width and how the
        # message names its action (<Action>, or the WMS SMTStatus attribute).
        $famName = (Get-RowValue $r 'family').Trim()
        $fam = $null
        if ($Config) {
            if (-not $famCache.ContainsKey($famName)) { try { $famCache[$famName] = Get-HarnessFamily -Config $Config -Name $famName -HarnessRoot $HarnessRoot } catch { throw "$at : family - $($_.Exception.Message)" } }
            $fam = $famCache[$famName]
        }
        $recordIs = 'data'; $idWidth = 8; $familyName = 'SSM'
        if ($fam) { $recordIs = [string]$fam.RecordIs; $idWidth = [int]$fam.IdWidth; $familyName = [string]$fam.Name }
        $record = ''
        $action = (Get-RowValue $r 'action').Trim()
        if ($recordIs -eq 'payload') {
            $record = $payload
            if (-not $fam.ActionField) { throw "$at : family $familyName has no <Action> and names no actionField - what says what the message does?" }
            if (-not $mapCache.ContainsKey($familyName)) { $mapCache[$familyName] = Import-HarnessFieldMap -Path ([string]$fam.FieldMapPath) }
            $inRecord = ''
            $af = $mapCache[$familyName][[string]$fam.ActionField.Field]
            if (-not $af) { throw "$at : family $familyName's actionField $($fam.ActionField.Field) is not in its field map" }
            if ($record.Length -lt $af.Offset + $af.Length - 1) { throw "$at : the message is $($record.Length) chars, shorter than family $familyName's $($fam.ActionField.Field) field at $($af.Offset) - not a $familyName message" }
            $inRecord = (Get-RecordField -Record $record -FieldMap $mapCache[$familyName] -Name ([string]$fam.ActionField.Field)).Trim()
            if ($action -eq '') { $action = $inRecord }
            if ($action -cne $inRecord) { throw "$at : action column '$action' but the payload's $($fam.ActionField.Field) is '$inRecord'" }
        } else {
            if ($payload.IndexOf('<Data>') -lt 0) { throw "$at : a TU payload is a LegacyData message with a <Data> record" }
            try { $record = Get-PayloadRecord -PayloadText $payload } catch { throw "$at : $($_.Exception.Message)" }
            $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
            if (-not $am.Success) { throw "$at : payload has no <Action>" }
            if ($action -eq '') { $action = $am.Groups[1].Value.Trim() }
            if ($action -cne $am.Groups[1].Value.Trim()) { throw "$at : action column '$action' but the payload's <Action> is '$($am.Groups[1].Value)'" }
            if ($fam -and -not $fam.IsDefault -and "$($fam.SenderId)" -ne '') {
                $sm = [regex]::Match($payload, '<SenderID>([^<]*)</SenderID>')
                if (-not $sm.Success -or $sm.Groups[1].Value.Trim() -cne [string]$fam.SenderId) { throw "$at : family $familyName sends as $($fam.SenderId) but the payload's SenderID is '$(if ($sm.Success) { $sm.Groups[1].Value } else { '' })'" }
            }
        }
        # status: the operational status the shipments must be at, or ANY
        # (the Delete rows: "take from any operational status try to keep
        # equal within all") - every status config.performance.tu
        # .anyStatuses lists, spread equally.
        $statusText = (Get-RowValue $r 'status').Trim()
        if ($statusText -eq '') { throw "$at : status is blank - the operational status the shipment must be at (or ANY)" }
        $st = $null
        if ($Config -and $statusText.ToUpper() -ne 'ANY') { $st = Resolve-HarnessStatus -Config $Config -Text $statusText }
        # expect: blank = the status is read after the message as for any
        # case; 'absent' = the shipment must be GONE from the database
        # afterwards (a DELETE / CANCELLED message - owner, 2026-10-27:
        # "this payload will cause it to get deleted and shipment wont exist").
        $expectText = (Get-RowValue $r 'expect').Trim().ToLower()
        if ($expectText -ne '' -and $expectText -ne 'absent') { throw "$at : expect is '$expectText' - blank (status read) or absent (the shipment must be gone)" }
        $expectAbsent = ($expectText -eq 'absent')
        # kind: the performance kind this row belongs to; blank = its own
        # (TU_<scenario_id>); several rows may share one ("put delete wrs and
        # delete wms in same bracket or test as delete Non ssm").
        $kindName = (Get-RowValue $r 'kind').Trim().ToUpper()
        if ($kindName -eq '') { $kindName = 'TU_' + $sid }
        if ($kindName -notmatch '^[A-Z][A-Z0-9_]*$') { throw "$at : kind '$kindName' is not a kind name (letters, digits, underscores)" }
        $fields = @(ConvertFrom-TuChangeFields -Text (Get-RowValue $r 'change_fields') -At "$at : change_fields")
        if (@($fields | Where-Object { $_.Kind -eq 'shipmentNumber' }).Count -eq 0) { throw "$at : change_fields names no shipmentNumber field - where does the shipment's number go?" }
        $dateDays = 0
        $dd = (Get-RowValue $r 'date_days').Trim()
        if ($dd -ne '') {
            if ($dd -notmatch '^\d+$') { throw "$at : date_days '$dd' is not a whole number of days" }
            $dateDays = [int]$dd
        }
        $dateFields = @($fields | Where-Object { $_.Kind -eq 'date' })
        if ($dateDays -gt 0 -and $dateFields.Count -eq 0) { throw "$at : date_days is $dateDays but change_fields names no date field" }
        if ($dateDays -eq 0 -and $dateFields.Count -gt 0) { throw "$at : change_fields names date fields but date_days is blank - how far ahead do the dates go?" }
        $tplNum = ''
        foreach ($f in $fields) {
            if ($f.Offset + $f.Length - 1 -gt $record.Length) { throw "$at : $($f.Spec) is beyond the record ($($record.Length) chars)" }
            $v = $record.Substring($f.Offset - 1, $f.Length)
            switch ($f.Kind) {
                'shipmentNumber' {
                    if ($f.Length -lt $idWidth) { throw "$at : $($f.Spec) is $($f.Length) wide but a $familyName shipment number is $idWidth digits" }
                    if ($v.Trim() -notmatch ('^\d{' + $idWidth + '}$')) { throw "$at : $($f.Spec) holds [$v], not a $idWidth-digit shipment number" }
                    if ($tplNum -eq '') { $tplNum = $v.Trim() } elseif ($v.Trim() -ne $tplNum) { throw "$at : $($f.Spec) holds [$v] but another shipment number field holds [$tplNum]" }
                }
                'date' { if (-not (Test-TuDateStamp -Value $v)) { throw "$at : $($f.Spec) holds [$v], not a yyyyMMddHHmmss stamp" } }
                'carrier' { if ($v.Trim() -eq '') { throw "$at : $($f.Spec) is blank in the template" } }
                default {
                    # A value kind: the load's value goes here; it must have a source column.
                    if ((Get-TuValueSource -Config $Config -Kind $f.Kind) -eq '') { throw "$at : $($f.Spec) takes the load's $($f.Kind) but config.performance.tu.valueSources names no SHPM_T column for it" }
                }
            }
        }
        $statusName = $statusText.ToUpper(); $statusId = 0
        if ($st) { $statusName = $st.Name; $statusId = $st.Id }
        $obj = [pscustomobject]@{
            Row = $rowNum; ScenarioId = $sid; Enabled = $enabled; Name = (Get-RowValue $r 'name').Trim()
            Status = $statusName; StatusId = $statusId; Action = $action; ChangeFields = @($fields); DateDays = $dateDays
            TemplateShipmentNumber = $tplNum; Payload = $payload; Row0 = $r
            Family = $familyName; RecordIs = $recordIs; IdWidth = $idWidth; Kind = $kindName; ExpectAbsent = $expectAbsent
        }
        if ($enabled -or $IncludeDisabled) { $out += $obj }
    }
    return @($out)
}

function Test-TuNeedsCarrier {
    param([Parameter(Mandatory = $true)]$Tu)
    return (@($Tu.ChangeFields | Where-Object { $_.Kind -eq 'carrier' }).Count -gt 0)
}

function Get-TuPerformanceKinds {
    # One performance kind per ENABLED TU row: Kind TU_<scenario_id>,
    # Label 'TU <name>', MsgType MODIFY (one message to an existing
    # shipment, sent in the MODIFY phase), RegistryKey tu, Status the
    # row's. Empty when the registry is missing - the UI then simply has
    # no TU kinds.
    # Since 2026-10-27 several rows may SHARE a kind (the registry's kind
    # column: Delete WRS + Delete WMS = DELETE_NONSSM - owner: "put delete
    # wrs and delete wms in same bracket or test as delete Non ssm"): the
    # kind carries Rows (all of them, each with its family) and Tu / Flow
    # (the first, for callers that read one). Every row of a kind shares
    # its status and its expectation.
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = Get-TuRegistryPath -Config $Config -HarnessRoot $HarnessRoot
    if (-not (Test-Path $path)) { return @() }
    $groups = [ordered]@{}
    foreach ($row in @(Import-TuScenarios -Path $path -Config $Config -HarnessRoot $HarnessRoot)) {
        if (-not $groups.Contains($row.Kind)) { $groups[$row.Kind] = @() }
        $groups[$row.Kind] += $row
    }
    $out = @()
    foreach ($kname in @($groups.Keys)) {
        $rows = @($groups[$kname])
        $first = $rows[0]
        $statuses = @($rows | ForEach-Object { $_.Status } | Sort-Object -Unique)
        if ($statuses.Count -gt 1) { throw "TU kind $kname : its rows ($(@($rows | ForEach-Object { $_.ScenarioId }) -join ', ')) name different statuses ($($statuses -join ', ')) - one kind, one status" }
        $expects = @($rows | ForEach-Object { [string]$_.ExpectAbsent } | Sort-Object -Unique)
        if ($expects.Count -gt 1) { throw "TU kind $kname : its rows disagree on expect (absent or not) - one kind, one expectation" }
        $families = @($rows | ForEach-Object { $_.Family } | Sort-Object -Unique)
        $takes = @('the shipment number')
        if (@($rows | Where-Object { Test-TuNeedsCarrier $_ }).Count -gt 0) { $takes += "the load's carrier" }
        foreach ($vk in @(Get-TuValueKinds)) {
            if (@($rows | ForEach-Object { $_.ChangeFields } | Where-Object { $_.Kind -eq $vk }).Count -gt 0) { $takes += "the load's $vk" }
        }
        $days = @($rows | ForEach-Object { $_.DateDays } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
        if ($days.Count -gt 0) { $takes += ('the dates from {0} days ahead' -f ($days -join ' / ')) }
        $label = 'TU ' + $first.Name
        if ($rows.Count -gt 1 -or $kname -ne ('TU_' + $first.ScenarioId)) { $label = ConvertTo-TuKindLabel -Kind $kname }
        $kind = [pscustomobject]@{
            Kind = $kname; Label = $label; MsgType = 'MODIFY'; RegistryKey = 'tu'
            Description = ''; Source = 'harness'
            Status = $first.Status; StatusId = $first.StatusId; Tu = $first; Flow = $first
            Rows = $rows; Families = $families; ExpectAbsent = [bool]$first.ExpectAbsent
        }
        # Where the shipments come from (config, per kind): harness-made ones
        # or ANY the database holds at the status (TU_CLOSED since 2026-10-27).
        # A kind at ANY status, or one whose shipments must be gone afterwards,
        # is always drawn from the database - a harness-made list is one
        # status's and would be read back as "deleted" where the key differs.
        $kind.Source = Get-PerformanceShipmentSource -Config $Config -KindInfo $kind
        if ($kind.Status -eq 'ANY' -or $kind.ExpectAbsent) { $kind.Source = 'database' }
        $whose = 'harness-made shipments that exist in the database'
        if ($kind.Source -eq 'database') { $whose = 'ANY shipments the database holds' }
        $where = "at $($first.Status)"
        if ($first.Status -eq 'ANY') { $where = 'at every operational status (config.performance.tu.anyStatuses), spread equally' }
        $actions = @($rows | ForEach-Object { '{0} ({1})' -f $_.Action, $_.Family }) -join ' / '
        if ($rows.Count -eq 1) { $actions = $first.Action }
        $after = ''
        if ($kind.ExpectAbsent) { $after = '; afterwards each shipment must be GONE from the database' }
        $kind.Description = ('N {0} messages to {1} {2}; {3} put in{4}; no ADD' -f $actions, $whose, $where, ($takes -join ', '), $after)
        $out += $kind
    }
    return @($out)
}

function ConvertTo-TuKindLabel {
    # DELETE_NONSSM -> 'Delete Non-SSM', DELETE_SSM -> 'Delete SSM'.
    param([Parameter(Mandatory = $true)][string] $Kind)
    $words = @()
    foreach ($w in ($Kind -split '_')) {
        if ($w -eq '') { continue }
        switch ($w.ToUpper()) {
            'NONSSM' { $words += 'Non-SSM' }
            'SSM'    { $words += 'SSM' }
            'WRS'    { $words += 'WRS' }
            'WMS'    { $words += 'WMS' }
            'EDI'    { $words += 'EDI' }
            'TU'     { $words += 'TU' }
            default  { $words += ($w.Substring(0, 1).ToUpper() + $w.Substring(1).ToLower()) }
        }
    }
    return ($words -join ' ')
}

function Get-TuAnyStatusIds {
    # The statuses a kind at ANY spreads over: config.performance.tu
    # .anyStatuses (names or ids), default the four the harness drives
    # (OPEN, PLANNED, TENDERED, TENDER_ACCEPTED). Returned as ids, in order.
    param([Parameter(Mandatory = $true)]$Config)
    $names = @('OPEN', 'PLANNED', 'TENDERED', 'TENDER_ACCEPTED')
    $perf = Get-PerformanceConfig -Config $Config
    if ($perf -and $perf.PSObject.Properties['tu'] -and $perf.tu -and $perf.tu.PSObject.Properties['anyStatuses'] -and $perf.tu.anyStatuses) {
        $cfgNames = @($perf.tu.anyStatuses | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' })
        if ($cfgNames.Count -gt 0) { $names = $cfgNames }
    }
    $ids = @()
    foreach ($n in $names) { $ids += [int](Resolve-HarnessStatus -Config $Config -Text $n).Id }
    return @($ids)
}

function New-TuPayload {
    <#
        The row's template with its change fields written for one
        shipment: shipmentNumber fields take the 8-digit number, carrier
        fields the load's carrier (space-padded to the field, refused when
        blank or too wide - never defaulted, never cut), date fields the
        template's stamps shifted together so the EARLIEST lands $DateDays
        after $Today (each keeps its own time of day and its distance from
        the others). Everything else in the message - the envelope and
        every other byte of the record - is the template's. Returns Text,
        Record, Applied (the specs), Values and DeltaDays.
    #>
    param([Parameter(Mandatory = $true)][string] $Template, [object[]] $Fields = @(), [string] $ShipmentNumber = '', [string] $Carrier = '',
          [int] $DateDays = 0, [datetime] $Today = [datetime]::Today, [string] $RecordIs = 'data', [int] $IdWidth = 8, [hashtable] $LoadValues = @{})
    # -RecordIs payload (the WMS family, 2026-10-27): the whole message is
    # the record, written back as is - no envelope, no XML escaping of the
    # record (the fields are attribute values). -IdWidth: the family's
    # shipment number width (8; WMS 6). -LoadValues: kind -> the load's
    # value for the value kinds (brewery, destination, origin).
    $prefix = ''; $suffix = ''; $record = ''
    if ($RecordIs -eq 'payload') {
        $record = $Template
    } else {
        $m = [regex]::Match($Template, '<Data>(.*?)</Data>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        if (-not $m.Success) { throw 'the TU template has no <Data>...</Data> record' }
        $record = Get-PayloadRecord -PayloadText $Template
        $prefix = $Template.Substring(0, $m.Index + '<Data>'.Length)
        $suffix = $Template.Substring($m.Index + $m.Length - '</Data>'.Length)
    }
    $values = @{}
    $dateFields = @($Fields | Where-Object { $_.Kind -eq 'date' })
    $delta = 0
    if ($dateFields.Count -gt 0) {
        $earliest = $null
        foreach ($f in $dateFields) {
            $v = $record.Substring($f.Offset - 1, $f.Length)
            if (-not (Test-TuDateStamp -Value $v)) { throw "$($f.Spec) holds [$v] in the template, not a yyyyMMddHHmmss stamp" }
            $d = ConvertFrom-HarnessDate -Value $v.Substring(0, 8) -Label $f.Spec
            if ($null -eq $earliest -or $d -lt $earliest) { $earliest = $d }
        }
        $delta = [int](($Today.Date.AddDays($DateDays)) - $earliest.Date).TotalDays
    }
    $applied = @()
    foreach ($f in @($Fields)) {
        if ($f.Offset + $f.Length - 1 -gt $record.Length) { throw "$($f.Spec) is beyond the record ($($record.Length) chars)" }
        $old = $record.Substring($f.Offset - 1, $f.Length)
        $new = ''
        switch ($f.Kind) {
            'shipmentNumber' {
                if ($ShipmentNumber -notmatch ('^\d{' + $IdWidth + '}$')) { throw "$($f.Spec) takes a $IdWidth-digit shipment number, got '$ShipmentNumber'" }
                if ($ShipmentNumber.Length -gt $f.Length) { throw "$($f.Spec) is $($f.Length) wide but the shipment number is '$ShipmentNumber'" }
                $new = $ShipmentNumber.PadRight($f.Length)
            }
            'carrier' {
                $c = "$Carrier".Trim()
                if ($c -eq '') { throw "$($f.Spec) takes the carrier code, which is blank - the load has none" }
                if ($c.Length -gt $f.Length) { throw "$($f.Spec) is $($f.Length) wide but the carrier is '$c'" }
                $new = $c.PadRight($f.Length)
            }
            'date' {
                $d = ConvertFrom-HarnessDate -Value $old.Substring(0, 8) -Label $f.Spec
                $new = (ConvertTo-HarnessDate -Date $d.AddDays($delta)) + $old.Substring(8)
            }
            default {
                # A value kind: the load's own value, as TMS holds it - never defaulted.
                $v = ''
                if ($LoadValues.ContainsKey($f.Kind)) { $v = "$($LoadValues[$f.Kind])".Trim() }
                if ($v -eq '') { throw "$($f.Spec) takes the load's $($f.Kind), which is blank - TMS holds none for this shipment" }
                if ($v.Length -gt $f.Length) { throw "$($f.Spec) is $($f.Length) wide but the load's $($f.Kind) is '$v'" }
                $new = $v.PadRight($f.Length)
            }
        }
        if ($new.Length -ne $f.Length) { throw "$($f.Spec): the value [$new] is not $($f.Length) wide" }
        $record = $record.Substring(0, $f.Offset - 1) + $new + $record.Substring($f.Offset - 1 + $f.Length)
        $values[$f.Spec] = $new
        $applied += $f.Spec
    }
    $text = ''
    if ($RecordIs -eq 'payload') { $text = $record } else { $text = $prefix + (ConvertTo-XmlEscapedRecord -Record $record) + $suffix }
    return [pscustomobject]@{ Text = $text; Record = $record; Applied = @($applied); Values = $values; DeltaDays = $delta }
}

function Test-TuPayload {
    <#
        Test-Payload's proof for a TU message: the envelope byte-identical
        to the template's, the record the template's length and byte-
        identical outside the change fields, every shipment number field
        the shipment's, every carrier field the load's carrier, every date
        field a real stamp keeping the template's time of day and shifted
        by ONE common number of days, the earliest not in the past. Returns
        the problems (empty = pass). Never weakened: a byte that moved
        anywhere else fails the payload.
    #>
    param([Parameter(Mandatory = $true)][string] $PayloadText, [Parameter(Mandatory = $true)][string] $TemplateText,
          [object[]] $Fields = @(), [string] $ShipmentNumber = '', [string] $Carrier = '', [int] $DateDays = 0, [datetime] $Today = [datetime]::Today,
          [string] $RecordIs = 'data', [int] $IdWidth = 8, [hashtable] $LoadValues = @{})
    $problems = @()
    $rec = ''; $tpl = ''
    if ($RecordIs -eq 'payload') {
        # The WMS family: the whole message is the record - no envelope to compare.
        $rec = $PayloadText; $tpl = $TemplateText
    } else {
        $pm = [regex]::Match($PayloadText, '<Data>(.*?)</Data>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        $tm = [regex]::Match($TemplateText, '<Data>(.*?)</Data>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        if (-not $pm.Success) { return @('the payload has no <Data>...</Data> record') }
        if (-not $tm.Success) { return @('the TU template has no <Data>...</Data> record') }
        if ($PayloadText.Substring(0, $pm.Index) -cne $TemplateText.Substring(0, $tm.Index)) { $problems += 'the envelope before <Data> differs from the TU template' }
        if ($PayloadText.Substring($pm.Index + $pm.Length) -cne $TemplateText.Substring($tm.Index + $tm.Length)) { $problems += 'the message after </Data> differs from the TU template' }
        try { $rec = Get-PayloadRecord -PayloadText $PayloadText } catch { return @($problems + $_.Exception.Message) }
        try { $tpl = Get-PayloadRecord -PayloadText $TemplateText } catch { return @($problems + $_.Exception.Message) }
    }
    if ($rec.Length -ne $tpl.Length) { return @($problems + "record is $($rec.Length) chars, the TU template's is $($tpl.Length)") }
    $allowed = New-Object bool[] $tpl.Length
    foreach ($f in @($Fields)) {
        if ($f.Offset + $f.Length - 1 -gt $tpl.Length) { $problems += "$($f.Spec) is beyond the record"; continue }
        for ($i = $f.Offset - 1; $i -lt $f.Offset - 1 + $f.Length; $i++) { $allowed[$i] = $true }
    }
    for ($i = 0; $i -lt $tpl.Length; $i++) {
        if ($rec[$i] -cne $tpl[$i] -and -not $allowed[$i]) {
            $problems += "differs from the TU template outside the change fields - first difference at record offset $($i + 1) (1-based)"
            break
        }
    }
    $delta = $null; $earliest = $null
    foreach ($f in @($Fields)) {
        if ($f.Offset + $f.Length - 1 -gt $tpl.Length) { continue }
        $v = $rec.Substring($f.Offset - 1, $f.Length)
        $t = $tpl.Substring($f.Offset - 1, $f.Length)
        switch ($f.Kind) {
            'shipmentNumber' {
                if ($ShipmentNumber -notmatch ('^\d{' + $IdWidth + '}$')) { $problems += "the shipment number [$ShipmentNumber] is not $IdWidth digits" }
                elseif ($v -cne $ShipmentNumber.PadRight($f.Length)) { $problems += "$($f.Spec) is [$v] but the shipment is [$ShipmentNumber]" }
            }
            'carrier' {
                if ("$Carrier".Trim() -eq '') { $problems += "$($f.Spec) takes the carrier code, which is blank - the load has none" }
                elseif ($v.Trim() -cne "$Carrier".Trim()) { $problems += "$($f.Spec) is [$v] but the load's carrier is [$Carrier]" }
            }
            { (Get-TuValueKinds) -ccontains $_ } {
                $want = ''
                if ($LoadValues.ContainsKey($f.Kind)) { $want = "$($LoadValues[$f.Kind])".Trim() }
                if ($want -eq '') { $problems += "$($f.Spec) takes the load's $($f.Kind), which is blank" }
                elseif ($v -cne $want.PadRight($f.Length)) { $problems += "$($f.Spec) is [$v] but the load's $($f.Kind) is [$want]" }
            }
            'date' {
                if (-not (Test-TuDateStamp -Value $v)) { $problems += "$($f.Spec) is [$v], not a yyyyMMddHHmmss stamp"; continue }
                if ($v.Substring(8) -cne $t.Substring(8)) { $problems += "$($f.Spec) time is [$($v.Substring(8))] but the template's is [$($t.Substring(8))]" }
                $dv = ConvertFrom-HarnessDate -Value $v.Substring(0, 8) -Label $f.Spec
                $dt = ConvertFrom-HarnessDate -Value $t.Substring(0, 8) -Label $f.Spec
                $days = [int]($dv.Date - $dt.Date).TotalDays
                if ($null -eq $delta) { $delta = $days } elseif ($days -ne $delta) { $problems += "$($f.Spec) is $days day(s) from the template but another date field is $delta - the stamps must move together" }
                if ($null -eq $earliest -or $dv -lt $earliest) { $earliest = $dv }
            }
        }
    }
    if ($DateDays -gt 0 -and $null -eq $delta) { $problems += "date_days is $DateDays but the row names no date field" }
    if ($null -ne $earliest -and $earliest.Date -lt $Today.Date) { $problems += "the earliest date stamp $(ConvertTo-HarnessDate -Date $earliest) is in the past" }
    return @($problems)
}

function Write-TuRunFiles {
    <#
        A TU performance run's files: one payload per shipment (the row's
        template with its change fields written), the template itself in
        the run folder (templates-tu\<row>.xml - what Test-Payload compares
        against), and manifest.csv in the shape every other run has:
        MsgType MODIFY (one message to an existing shipment, sent in the
        MODIFY phase), Phase MODIFY, EnvelopeAction the row's Action,
        PayloadKind TU, Template the file, AppliedFields the change-field
        specs, DateDays, Carrier, RunKind PERFORMANCE. Nothing is sent here.
    #>
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$Tu, [object[]] $Shipments = @(), [Parameter(Mandatory = $true)][string] $RunDir,
          [Parameter(Mandatory = $true)][string] $RunId, [Parameter(Mandatory = $true)][string] $Queue, [string] $QueueLabel = '', [datetime] $Today = [datetime]::Today,
          [switch] $Append)
    # Since 2026-10-27: -Append adds a second row's messages to a run that
    # already has a manifest (a kind of several rows - DELETE_NONSSM = Delete
    # WRS + Delete WMS), continuing the sequence. The manifest's Family is
    # the row's (blank for SSM) so the sender and Verify-Ids key the shipment
    # the family's way; a row whose shipments must be GONE afterwards
    # (expect absent) sets ExpectedStatus ABSENT, which Send-Payloads reads
    # after the settle and Verify-Ids PostRun enforces; a row at ANY status
    # records each shipment's own status as the case's. The load values a
    # value kind writes come off the shipment row (Brewery / Destination /
    # Origin, from Get-DbShipmentPool) and are recorded in AppliedValues
    # for Test-Payload to prove.
    if (@($Shipments).Count -eq 0) { throw 'no shipments for the TU run' }
    $mpath = Join-Path $RunDir 'manifest.csv'
    $seq = 0
    if (Test-Path $mpath) {
        if (-not $Append) { throw "run '$RunId' already has a manifest under $RunDir" }
        foreach ($m in @(Import-Csv -Path $mpath)) { $n = 0; if ([int]::TryParse([string]$m.Seq, [ref]$n) -and $n -gt $seq) { $seq = $n } }
    }
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $tdir = Join-Path $RunDir 'templates-tu'
    New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $tfile = 'templates-tu\' + $Tu.ScenarioId + '.xml'
    Write-PayloadFile -Path (Join-Path $RunDir $tfile) -Content $Tu.Payload
    $recordIs = 'data'; if ($Tu.PSObject.Properties['RecordIs'] -and "$($Tu.RecordIs)" -ne '') { $recordIs = [string]$Tu.RecordIs }
    $idWidth = 8; if ($Tu.PSObject.Properties['IdWidth'] -and [int]$Tu.IdWidth -gt 0) { $idWidth = [int]$Tu.IdWidth }
    $family = ''; if ($Tu.PSObject.Properties['Family'] -and "$($Tu.Family)" -ne '' -and "$($Tu.Family)" -ne 'SSM') { $family = [string]$Tu.Family }
    $expectAbsent = $false; if ($Tu.PSObject.Properties['ExpectAbsent']) { $expectAbsent = [bool]$Tu.ExpectAbsent }
    $expected = ''; if ($expectAbsent) { $expected = 'ABSENT' }
    $manifest = @()
    foreach ($s in $Shipments) {
        $seq++
        $carrier = ''
        if ($s.PSObject.Properties['Carrier']) { $carrier = "$($s.Carrier)".Trim() }
        $loadValues = @{}; $valueNotes = @()
        foreach ($vk in @(Get-TuValueKinds)) {
            $pn = Get-TuValuePropertyName $vk
            if ($s.PSObject.Properties[$pn]) { $loadValues[$vk] = "$($s.$pn)".Trim() }
        }
        foreach ($f in @($Tu.ChangeFields | Where-Object { (Get-TuValueKinds) -ccontains $_.Kind })) {
            $v = ''; if ($loadValues.ContainsKey($f.Kind)) { $v = $loadValues[$f.Kind] }
            $valueNotes += ('{0}={1}' -f $f.Kind, $v)
        }
        $built = New-TuPayload -Template $Tu.Payload -Fields $Tu.ChangeFields -ShipmentNumber $s.ShipmentNumber -Carrier $carrier -DateDays $Tu.DateDays -Today $Today `
                     -RecordIs $recordIs -IdWidth $idWidth -LoadValues $loadValues
        $status = [string]$Tu.Status
        if ($status -eq 'ANY') { $status = "$($s.StatusName)"; if ($status -eq '') { $status = "STATUS_$($s.StatusId)" } }
        $sid = ('{0}_T{1}' -f $Tu.ScenarioId, ([string]$seq).PadLeft(3, '0'))
        $file = ('{0:d3}_{1}_{2}_{3}_{4}_{5}.xml' -f $seq, $sid, $status, $QueueLabel, $s.ShipmentNumber, $Tu.Action)
        Write-PayloadFile -Path (Join-Path $RunDir $file) -Content $built.Text
        $desc = ('{0} to existing shipment {1} (load {2}, carrier {3}, {4})' -f $Tu.Action, $s.ShipmentNumber, $s.LoadId, $carrier, $status)
        if ($expectAbsent) { $desc += ' - the shipment must be gone afterwards' }
        $manifest += [pscustomobject]@{
            RunId = $RunId; Seq = $seq; ScenarioId = $sid; TestCaseId = (Get-TestCaseId -ScenarioId $sid -Status $status); Status = $status
            Name = $Tu.Name; Description = $desc
            Queue = $Queue; QueueLabel = $QueueLabel; MsgType = 'MODIFY'; LegacyShipNum = $s.ShipmentNumber; File = $file
            AppliedFields = ($built.Applied -join ';'); DelayAfterSeconds = 0; ExpectedStatus = $expected; RequiredStatus = $status
            ActionSequence = 'MODIFY'; Phase = 'MODIFY'; EnvelopeAction = $Tu.Action; Family = $family; RunKind = (Get-HarnessRunKindPerformance)
            PayloadKind = 'TU'; Template = $tfile; DateDays = $Tu.DateDays; Carrier = $carrier; SystemLoadId = $s.LoadId
            AppliedValues = ($valueNotes -join ';')
        }
    }
    if ($Append -and (Test-Path $mpath)) {
        # Export-Csv -Append refuses a row whose columns differ from the file's; every TU row has the same shape.
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII -Append
    } else {
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII
    }
    return [pscustomobject]@{ Manifest = @($manifest); Template = $tfile; Count = $manifest.Count }
}

# ---------------------------------------------------------------- the Budex registry: BudXRequest messages
# (owner, 2026-11-03: "I have added payloads in scenario template in budex
# sheet i have added all payloads and have given what has to be changed for
# performance testing. combine accept and decilne togther for performance
# testing and TSPUpd, SET, ShipTSP, ArrivalTSPUpd these named as budex -
# other and make sure you have to combine together and keep them equally,
# sent so we have four new performance testing: 1. Accept/Decline
# 2. BudexOther 3. GetAvailable 4. GetLocDetail").
# A Budex row is a whole <BudXRequest> XML (SenderID BUD): a REQUEST whose
# <Request> carries <Param Name=".." Value=".."/> entries (GetAvailable,
# GetLocDetail), or a CARRIER UPDATE whose <UpdateValue> carries the load's
# <ID> and the carrier's <Scac> (Accept, Decline, ArrivalTSPUpd, SET,
# TSPUpd, ShipTSP - Action CarrierUpdate, the <Response> says which). The
# row's payload is the TEMPLATE; its change_elements name the parts that
# take a value - 'Param:<Name>' for a Param's Value attribute, '<Element>'
# for an element's text - and config.performance.budex.paramSources /
# elementSources say WHICH value each takes (Get-BudexSourceKinds): the
# shipment's number, the load's carrier / id / status text / start and end
# dates, or one of the locations list. Nothing else in the message moves;
# Test-Payload proves it (Test-BudexPayload). A kind whose rows take a
# shipment value draws ONE pool spread equally over the rows' statuses and
# deals it over the rows in turn (the EDI shape); a kind whose rows take
# only a location (GetLocDetail) touches no shipment and no database - N
# messages cycling over the locations, each used equally.

function Get-BudexRegistryPath {
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = 'scenarios-budex.csv'
    $rp = $Config.PSObject.Properties['registries']
    if ($rp -and $rp.Value) {
        $ep = $rp.Value.PSObject.Properties['budex']
        if ($ep -and "$($ep.Value)".Trim() -ne '') { $path = "$($ep.Value)".Trim() }
    }
    if ($HarnessRoot) { $path = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $path }
    return $path
}

function Get-BudexConfig {
    # config.performance.budex, or $null.
    param($Config)
    $perf = $null
    if ($Config) { $perf = Get-PerformanceConfig -Config $Config }
    if ($perf -and $perf.PSObject.Properties['budex'] -and $perf.budex) { return $perf.budex }
    return $null
}

function Get-BudexSourceKinds {
    # What a changed part of a BudX message may take: shipmentNumber (the 8
    # digits of SHPM_NUM), carrier (the load's CARR_CD), loadId (LD_LEG_ID),
    # loadStatus (the status as the request spells it - budex.statusText),
    # loadStartDate / loadEndDate (the load's own dates - budex.loadDates),
    # location (one of budex.locations, used equally in turn). Every source
    # but location comes from a shipment the database holds.
    return @('shipmentNumber', 'carrier', 'loadId', 'loadStatus', 'loadStartDate', 'loadEndDate', 'location')
}

function Get-BudexQueue {
    # The queue every Budex kind goes to (owner, 2026-11-03: "for these 4
    # new performance testing there is a new queue - only for these 4 thats
    # PCS.WM.SCI.PAYLOAD"): config.performance.budex.queue, a label or a
    # name, resolved to the one queue NAME through routing.queueLabels; ''
    # when unset (then the kinds go wherever the caller says, like any
    # other kind). A value that resolves to several queues is refused.
    param($Config)
    $b = Get-BudexConfig -Config $Config
    if (-not ($b -and $b.PSObject.Properties['queue'] -and "$($b.queue)".Trim() -ne '')) { return '' }
    $targets = @(Get-QueueTargets -Config $Config -QueueColumn ("$($b.queue)".Trim()))
    if ($targets.Count -ne 1) { throw "config.performance.budex.queue '$($b.queue)' resolves to $($targets.Count) queue(s) - one queue carries the Budex kinds" }
    return [string]$targets[0]
}

function Get-BudexLocations {
    # config.performance.budex.locations (GRAN, LA, STL, OHCO, FCL, BLDV),
    # trimmed, blanks dropped; empty when none are configured.
    param($Config)
    $b = Get-BudexConfig -Config $Config
    if (-not ($b -and $b.PSObject.Properties['locations'] -and $b.locations)) { return @() }
    return @($b.locations | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' })
}

function Get-BudexStatusText {
    # The text a BudX request carries for an operational status
    # (config.performance.budex.statusText: TENDERED -> Tendered,
    # IN_TRANSIT -> In Transit, TENDER_ACCEPTED -> Accepted); refused by name
    # when the map has no entry - never guessed.
    param($Config, [Parameter(Mandatory = $true)][string] $StatusName)
    $b = Get-BudexConfig -Config $Config
    $n = $StatusName.Trim().ToUpper()
    if ($b -and $b.PSObject.Properties['statusText'] -and $b.statusText) {
        $p = $b.statusText.PSObject.Properties[$n]
        if ($p -and "$($p.Value)".Trim() -ne '') { return "$($p.Value)".Trim() }
    }
    throw "config.performance.budex.statusText names no request text for $n"
}

function Get-BudexLoadDates {
    # Where the load's start / end dates come from: config.performance.budex
    # .loadDates.start / .end, each { column: an LD_LEG_T column read off the
    # pool row; time: the HHMMSS the yyyyMMddHHmmss value ends with }.
    # Defaults STRD_DTT 000000 / END_DTT 235959 (probed 2026-11-03).
    param($Config)
    $out = [ordered]@{
        'loadStartDate' = [pscustomobject]@{ Column = 'STRD_DTT'; Time = '000000' }
        'loadEndDate'   = [pscustomobject]@{ Column = 'END_DTT';  Time = '235959' }
    }
    $b = Get-BudexConfig -Config $Config
    if ($b -and $b.PSObject.Properties['loadDates'] -and $b.loadDates) {
        foreach ($pair in @(@('start', 'loadStartDate'), @('end', 'loadEndDate'))) {
            $p = $b.loadDates.PSObject.Properties[$pair[0]]
            if (-not ($p -and $p.Value)) { continue }
            $col = ''; $time = ''
            if ($p.Value.PSObject.Properties['column']) { $col = "$($p.Value.column)".Trim() }
            if ($p.Value.PSObject.Properties['time']) { $time = "$($p.Value.time)".Trim() }
            if ($col -ne '') { $out[$pair[1]].Column = $col }
            if ($time -ne '') { $out[$pair[1]].Time = $time }
        }
    }
    foreach ($k in @($out.Keys)) {
        if ($out[$k].Column -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "config.performance.budex.loadDates: '$($out[$k].Column)' is not a column name" }
        if ($out[$k].Time -notmatch '^([01]\d|2[0-3])[0-5]\d[0-5]\d$') { throw "config.performance.budex.loadDates: '$($out[$k].Time)' is not an HHMMSS time" }
    }
    return $out
}

function Get-BudexLoadDateColumns {
    # The LD_LEG_T columns a Budex pool must read (Get-DbShipmentPool -ExtraColumns).
    param($Config)
    $d = Get-BudexLoadDates -Config $Config
    return @($d.Keys | ForEach-Object { $d[$_].Column } | Select-Object -Unique)
}

function ConvertFrom-BudexChangeTokens {
    # 'Param:ShipmentNumber;Param:SCAC;ID;Scac' -> objects { Token, IsParam,
    # Name }: 'Param:<Name>' is a <Param Name="<Name>" Value=".."/> entry's
    # Value, a bare name an element's text. Names are XML names; a repeat is
    # dropped; nothing else is accepted.
    param([AllowEmptyString()][string] $Text, [string] $At = 'change_elements')
    $out = @(); $seen = @{}
    foreach ($tok in ("$Text" -split '[;,]')) {
        $t = $tok.Trim()
        if ($t -eq '') { continue }
        $isParam = $false; $name = $t
        if ($t -match '^(?i)param:(.+)$') { $isParam = $true; $name = $Matches[1].Trim() }
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_.-]*$') { throw "$At : '$t' is not 'Param:<Name>' or an element name" }
        $token = $name; if ($isParam) { $token = 'Param:' + $name }
        if ($seen.ContainsKey($token)) { continue }
        $seen[$token] = $true
        $out += [pscustomobject]@{ Token = $token; IsParam = $isParam; Name = $name }
    }
    return @($out)
}

function ConvertTo-BudexChangeSpec {
    param([object[]] $Changes = @())
    return (@($Changes | ForEach-Object { $_.Token }) -join ';')
}

function Get-BudexChangePattern {
    # The regex that finds a change in a BudX message, three groups: what
    # comes before the value, the value, what comes after. A Param is
    # <Param Name="X" Value="..."/> (the Value attribute, any content but a
    # quote, a self-closing tag); an element is <X>...</X> (any content but
    # a tag).
    param([Parameter(Mandatory = $true)]$Change)
    $n = [regex]::Escape($Change.Name)
    if ($Change.IsParam) { return ('(<Param Name="' + $n + '" Value=")([^"]*)("\s*/>)') }
    return ('(<' + $n + '>)([^<]*)(</' + $n + '>)')
}

function Get-BudexChangeSource {
    # Which value a change takes: config.performance.budex.paramSources
    # .<Name> for a Param, elementSources.<Name> for an element - one of
    # Get-BudexSourceKinds. Unmapped or unknown = refused by name.
    param($Config, [Parameter(Mandatory = $true)]$Change)
    $b = Get-BudexConfig -Config $Config
    $mapName = 'elementSources'; if ($Change.IsParam) { $mapName = 'paramSources' }
    $src = ''
    if ($b -and $b.PSObject.Properties[$mapName] -and $b.$mapName) {
        $p = $b.$mapName.PSObject.Properties[$Change.Name]
        if ($p -and "$($p.Value)".Trim() -ne '') { $src = "$($p.Value)".Trim() }
    }
    if ($src -eq '') { throw "config.performance.budex.$mapName does not say what $($Change.Token) takes ($((Get-BudexSourceKinds) -join ' / '))" }
    $known = @(Get-BudexSourceKinds)
    foreach ($k in $known) { if ($k -ieq $src) { return $k } }
    throw "config.performance.budex.$mapName.$($Change.Name) is '$src' - one of $($known -join ', ')"
}

function Test-BudexChangesNeedShipment {
    # Does any change take a value of a shipment / its load (everything but
    # a location)? Such a kind draws its N from the database.
    param($Config, [object[]] $Changes = @())
    foreach ($c in @($Changes)) { if ((Get-BudexChangeSource -Config $Config -Change $c) -ne 'location') { return $true } }
    return $false
}

function Test-BudexChangesNeedLocation {
    param($Config, [object[]] $Changes = @())
    foreach ($c in @($Changes)) { if ((Get-BudexChangeSource -Config $Config -Change $c) -eq 'location') { return $true } }
    return $false
}

function Import-BudexScenarios {
    <#
        scenarios-budex.csv (tools\Import-BudexSheet.ps1 from the owner's
        Budex sheet): one row per message - scenario_id, enabled, name, kind
        (the performance kind the row belongs to; several rows share one:
        Accept + Decline = BUDEX_ACCEPT_DECLINE, the four other carrier
        updates = BUDEX_OTHER; blank = BUDEX_<scenario_id>), action (the
        PCSHeader Action: GetAvailable / GetLocDetail / CarrierUpdate),
        statuses (the ; list of operational statuses the shipments are drawn
        from, spread equally - blank for a row that takes no shipment),
        change_elements (the ; list of 'Param:<Name>' / '<Element>' parts
        that take a value), payload (the template message). Validated row by
        row like the other registries: a bad file fails before anything is
        built. With -Config every change must have a source in
        config.performance.budex and the statuses must be real ones.
    #>
    param([Parameter(Mandatory = $true)][string] $Path, $Config, [switch] $IncludeDisabled)
    if (-not (Test-Path $Path)) { throw "Budex registry not found: $Path" }
    $out = @(); $seen = @{}; $rowNum = 0
    foreach ($r in @(Import-Csv -Path $Path)) {
        $rowNum++
        $sid = (Get-RowValue $r 'scenario_id').Trim()
        if ($sid -eq '') { continue }
        $at = "scenarios-budex.csv row $rowNum scenario '$sid'"
        if ($seen.ContainsKey($sid)) { throw "$at : duplicate scenario_id" }
        $seen[$sid] = $true
        try { $enabled = ConvertTo-HarnessBool -Text (Get-RowValue $r 'enabled') -Default $true } catch { throw "$at : enabled - $($_.Exception.Message)" }
        $payload = [string](Get-RowValue $r 'payload')
        if ([string]::IsNullOrWhiteSpace($payload)) { throw "$at : payload is empty" }
        $payload = $payload.TrimEnd("`r", "`n", ' ', "`t")
        if ($payload.IndexOf('<Data>') -ge 0) { throw "$at : a Budex payload is a whole BudXRequest message, not a <Data> record" }
        if ($payload.IndexOf('<BudXRequest') -lt 0) { throw "$at : the payload is not a <BudXRequest> message" }
        try { $null = [xml]$payload } catch { throw "$at : payload is not well-formed XML - $($_.Exception.Message)" }
        $action = (Get-RowValue $r 'action').Trim()
        $am = [regex]::Match($payload, '<Action>([^<]*)</Action>')
        if (-not $am.Success) { throw "$at : payload has no <Action>" }
        if ($action -eq '') { $action = $am.Groups[1].Value.Trim() }
        if ($action -cne $am.Groups[1].Value.Trim()) { throw "$at : action column '$action' but the payload's <Action> is '$($am.Groups[1].Value)'" }
        $changes = @(ConvertFrom-BudexChangeTokens -Text (Get-RowValue $r 'change_elements') -At "$at : change_elements")
        if ($changes.Count -eq 0) { throw "$at : change_elements is empty - which parts of the message take a value?" }
        foreach ($c in $changes) {
            if ([regex]::Matches($payload, (Get-BudexChangePattern -Change $c)).Count -eq 0) {
                if ($c.IsParam) { throw "$at : change_elements names $($c.Token), but the payload has no <Param Name=`"$($c.Name)`" Value=`"..`"/>" }
                throw "$at : change_elements names <$($c.Name)>, but the payload has no <$($c.Name)>..</$($c.Name)>"
            }
            if ($Config) { $null = Get-BudexChangeSource -Config $Config -Change $c }
        }
        $needsShipment = $true; $needsLocation = $false
        if ($Config) {
            $needsShipment = Test-BudexChangesNeedShipment -Config $Config -Changes $changes
            $needsLocation = Test-BudexChangesNeedLocation -Config $Config -Changes $changes
        }
        $statusNames = @(); $statusIds = @()
        foreach ($tok in ((Get-RowValue $r 'statuses') -split '[;,/]')) {
            $t = $tok.Trim()
            if ($t -eq '') { continue }
            $name = $t.ToUpper(); $id = 0
            if ($Config) { $st = Resolve-HarnessStatus -Config $Config -Text $t; $name = $st.Name; $id = $st.Id }
            if ($statusNames -contains $name) { continue }
            $statusNames += $name; $statusIds += $id
        }
        if ($Config) {
            if ($needsShipment -and $statusNames.Count -eq 0) { throw "$at : statuses is blank - the row takes a shipment's value, so which statuses are its shipments drawn from?" }
            if (-not $needsShipment -and $statusNames.Count -gt 0) { throw "$at : statuses names $($statusNames -join ' / ') but the row takes no shipment value - it has no status" }
        }
        $kindName = (Get-RowValue $r 'kind').Trim().ToUpper()
        if ($kindName -eq '') { $kindName = 'BUDEX_' + $sid }
        if ($kindName -notmatch '^[A-Z][A-Z0-9_]*$') { throw "$at : kind '$kindName' is not a kind name (letters, digits, underscores)" }
        $obj = [pscustomobject]@{
            Row = $rowNum; ScenarioId = $sid; Enabled = $enabled; Name = (Get-RowValue $r 'name').Trim()
            Kind = $kindName; Action = $action; Statuses = @($statusNames); StatusIds = @($statusIds)
            Changes = @($changes); Payload = $payload; NeedsShipment = $needsShipment; NeedsLocation = $needsLocation; Row0 = $r
        }
        if ($enabled -or $IncludeDisabled) { $out += $obj }
    }
    return @($out)
}

function Group-BudexRowsByKind {
    <#
        The Budex rows grouped by kind (registry order): an ordered map kind
        -> rows. A kind is refused by name when its rows draw from different
        statuses (one pool serves the kind), when some take a shipment and
        some do not, or when two rows carry the SAME payload byte for byte
        (the point of combining is that the messages differ - owner: "make
        sure you have to combine together and keep them equally"). Each row
        keeps its own changes.
    #>
    param([object[]] $Rows = @())
    $groups = [ordered]@{}
    foreach ($row in @($Rows)) {
        if (-not $groups.Contains($row.Kind)) { $groups[$row.Kind] = @() }
        $groups[$row.Kind] += $row
    }
    foreach ($kname in @($groups.Keys)) {
        $rows = @($groups[$kname])
        $ids = @($rows | ForEach-Object { $_.ScenarioId }) -join ', '
        $needs = @($rows | ForEach-Object { [string]$_.NeedsShipment } | Sort-Object -Unique)
        if ($needs.Count -gt 1) { throw "Budex kind $kname : some of its rows ($ids) take a shipment and some do not - one kind, one source" }
        $statusSets = @($rows | ForEach-Object { @($_.Statuses) -join '/' } | Sort-Object -Unique)
        if ($statusSets.Count -gt 1) { throw "Budex kind $kname : its rows ($ids) draw from different statuses ($($statusSets -join ' vs ')) - one kind, one pool" }
        for ($i = 0; $i -lt $rows.Count; $i++) {
            for ($j = $i + 1; $j -lt $rows.Count; $j++) {
                if ($rows[$i].Payload -ceq $rows[$j].Payload) { throw "Budex kind $kname : rows $($rows[$i].ScenarioId) and $($rows[$j].ScenarioId) carry the SAME payload byte for byte - the rows of a kind are different messages (check the sheet)" }
            }
        }
    }
    return $groups
}

function ConvertTo-BudexKindLabel {
    # BUDEX_ACCEPT_DECLINE -> 'Budex Accept/Decline', BUDEX_OTHER -> 'Budex
    # Other', BUDEX_GETAVAILABLE -> 'Budex GetAvailable' (a one-row kind
    # takes its row's name).
    param([Parameter(Mandatory = $true)][string] $Kind, [string] $RowName = '')
    $rest = $Kind
    if ($rest -like 'BUDEX_*') { $rest = $rest.Substring(6) }
    if ($RowName -ne '') { return 'Budex ' + $RowName }
    if ($rest -eq 'ACCEPT_DECLINE') { return 'Budex Accept/Decline' }
    return 'Budex ' + (ConvertTo-TuKindLabel -Kind $rest)
}

function Get-BudexPerformanceKinds {
    # One performance kind per KIND of the Budex registry (2026-11-03): the
    # four the owner named - BUDEX_ACCEPT_DECLINE (Accept + Decline),
    # BUDEX_OTHER (ArrivalTSPUpd + SET + TSPUpd + ShipTSP),
    # BUDEX_GETAVAILABLE, BUDEX_GETLOCDETAIL. MsgType MODIFY (one message
    # per shipment / location, sent in the MODIFY phase), RegistryKey budex,
    # Status the rows' statuses joined (blank for a kind that takes no
    # shipment), Rows (all), Budex / Flow (the first), NeedsShipment,
    # Source 'database' (a pool spread over the statuses, dealt over the
    # rows) or 'locations' (the configured list, cycled). Target is the
    # one-line "to what" the UI shows. Empty when the registry is missing.
    param([Parameter(Mandatory = $true)]$Config, [string] $HarnessRoot = '')
    $path = Get-BudexRegistryPath -Config $Config -HarnessRoot $HarnessRoot
    if (-not (Test-Path $path)) { return @() }
    $groups = Group-BudexRowsByKind -Rows @(Import-BudexScenarios -Path $path -Config $Config)
    $queue = Get-BudexQueue -Config $Config
    $queueLabel = ''; if ($queue) { $queueLabel = Get-QueueLabel -Config $Config -QueueName $queue }
    $out = @()
    foreach ($kname in @($groups.Keys)) {
        $rows = @($groups[$kname])
        $first = $rows[0]
        # The label: a kind of one row that is its own kind (named after the
        # row or its Action) reads as the row - 'Budex GetAvailable'; a NAMED
        # kind (Accept/Decline, Other) keeps its name even when only one of
        # its rows is enabled.
        $label = ConvertTo-BudexKindLabel -Kind $kname
        $auto = @(('BUDEX_' + $first.ScenarioId), ('BUDEX_' + [regex]::Replace($first.Action.ToUpper(), '[^A-Z0-9]+', '_').Trim('_')))
        if ($rows.Count -eq 1 -and $auto -contains $kname) { $label = ConvertTo-BudexKindLabel -Kind $kname -RowName $first.Name }
        $takes = @()
        foreach ($row in $rows) {
            foreach ($c in $row.Changes) {
                $src = Get-BudexChangeSource -Config $Config -Change $c
                $t = ('{0} = {1}' -f $c.Token, $src)
                if ($takes -notcontains $t) { $takes += $t }
            }
        }
        $status = @($first.Statuses) -join ' / '
        $source = 'database'; $target = ''
        if ($first.NeedsShipment) {
            $target = "shipments the database holds at $status with a carrier, spread equally"
        } else {
            $source = 'locations'
            $locs = @(Get-BudexLocations -Config $Config)
            $target = ('the {0} locations ({1}) in turn, each used equally - no shipment, no database' -f $locs.Count, ($locs -join ', '))
        }
        $shape = "the row's payload"
        if ($rows.Count -gt 1) { $shape = ('{0} payloads ({1}) dealt in turn, an equal share each' -f $rows.Count, (@($rows | ForEach-Object { $_.Name }) -join ' / ')) }
        $actions = @($rows | ForEach-Object { $_.Action } | Sort-Object -Unique) -join ' / '
        $onQueue = ''; if ($queue) { $onQueue = (' on {0} = {1} only' -f $queueLabel, $queue) }
        $out += [pscustomobject]@{
            Kind = $kname; Label = $label; MsgType = 'MODIFY'; RegistryKey = 'budex'
            Description = ('N {0} (BudX) messages to {1}; {2}; {3} put in; no ADD{4}' -f $actions, $target, $shape, ($takes -join ', '), $onQueue)
            Status = $status; StatusIds = @($first.StatusIds); Budex = $first; Flow = $first; Rows = $rows
            NeedsShipment = [bool]$first.NeedsShipment; Source = $source; Target = $target
            Queue = $queue; QueueLabel = $queueLabel
        }
    }
    return @($out)
}

# ---------------------------------------------------------------- Budex payloads
function ConvertTo-BudexXmlText {
    param([AllowEmptyString()][string] $Text)
    return "$Text".Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
}

function ConvertTo-BudexXmlAttribute {
    param([AllowEmptyString()][string] $Text)
    return (ConvertTo-BudexXmlText -Text $Text).Replace('"', '&quot;')
}

function ConvertFrom-BudexDbDate {
    # A date-time as the load database hands it back through the DbQuery /
    # SqlClient protocol ('2026-11-02 08:00:00', with or without fractions,
    # or a bare date), as [datetime]; refused by name otherwise.
    param([Parameter(Mandatory = $true)][string] $Value, [string] $Label = 'date')
    $v = $Value.Trim()
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $formats = @('yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd HH:mm:ss.fffffff', 'yyyy-MM-dd HH:mm:ss.ffffff', 'yyyy-MM-dd HH:mm:ss.fffff', 'yyyy-MM-dd HH:mm:ss.ffff', 'yyyy-MM-dd HH:mm:ss.fff', 'yyyy-MM-dd HH:mm:ss.ff', 'yyyy-MM-dd HH:mm:ss.f', 'yyyy-MM-dd', "yyyy-MM-dd'T'HH:mm:ss", 'yyyyMMddHHmmss', 'yyyyMMdd')
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($v, [string[]]$formats, $inv, [System.Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    if ([datetime]::TryParse($v, $inv, [System.Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    throw "$Label : '$Value' is not a date-time the harness can read"
}

function Get-BudexShipmentValues {
    <#
        The values a shipment row (Get-DbShipmentPool / -Spread, with the
        Budex date columns) offers a BudX message, by source kind:
        shipmentNumber, carrier, loadId, loadStatus (the request's text for
        the load's status - budex.statusText), loadStartDate / loadEndDate
        (the load's STRD_DTT / END_DTT date as yyyyMMdd + the configured
        HHMMSS). Returns Values (source -> value, '' when unavailable) and
        Why (source -> why it is blank), so a message that needs a blank one
        is refused by name with the reason - never defaulted.
    #>
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$Shipment)
    $v = @{}; $why = @{}
    $v['shipmentNumber'] = "$($Shipment.ShipmentNumber)".Trim()
    if ($v['shipmentNumber'] -eq '') { $why['shipmentNumber'] = 'the shipment row has no number' }
    $v['carrier'] = ''; if ($Shipment.PSObject.Properties['Carrier']) { $v['carrier'] = "$($Shipment.Carrier)".Trim() }
    if ($v['carrier'] -eq '') { $why['carrier'] = 'the load has no carrier' }
    $v['loadId'] = ''; if ($Shipment.PSObject.Properties['LoadId']) { $v['loadId'] = "$($Shipment.LoadId)".Trim() }
    if ($v['loadId'] -eq '') { $why['loadId'] = 'the shipment has no load' }
    $v['loadStatus'] = ''
    $sname = ''; if ($Shipment.PSObject.Properties['StatusName']) { $sname = "$($Shipment.StatusName)".Trim() }
    if ($sname -eq '') { $why['loadStatus'] = 'the shipment row carries no status name' }
    else { try { $v['loadStatus'] = Get-BudexStatusText -Config $Config -StatusName $sname } catch { $why['loadStatus'] = $_.Exception.Message } }
    $dates = Get-BudexLoadDates -Config $Config
    foreach ($k in @($dates.Keys)) {
        $v[$k] = ''
        $col = $dates[$k].Column
        if (-not $Shipment.PSObject.Properties[$col]) { $why[$k] = "the shipment row carries no $col column (the pool was read without it)"; continue }
        $raw = "$($Shipment.$col)".Trim()
        if ($raw -eq '') { $why[$k] = "the load's $col is blank"; continue }
        try { $v[$k] = (ConvertTo-HarnessDate -Date (ConvertFrom-BudexDbDate -Value $raw -Label $col)) + $dates[$k].Time } catch { $why[$k] = $_.Exception.Message }
    }
    $v['location'] = ''; $why['location'] = 'a shipment offers no location - the locations list does'
    return [pscustomobject]@{ Values = $v; Why = $why }
}

function New-BudexPayload {
    <#
        The row's template with every listed change written: a Param's
        Value attribute or an element's text, every occurrence, XML-escaped;
        the value is $Values[<source of the change>] (Get-BudexChangeSource).
        A blank value is refused by name with $Why's reason (never
        defaulted); a change the template does not carry is refused. Pure
        text replacement - no XML parser rewrites the message. Returns Text,
        Applied (the tokens) and Written (token -> the value written).
    #>
    param([Parameter(Mandatory = $true)][string] $Template, [object[]] $Changes = @(), [hashtable] $Values = @{}, [hashtable] $Why = @{},
          [Parameter(Mandatory = $true)]$Config)
    $text = $Template
    $applied = @(); $written = [ordered]@{}
    foreach ($c in @($Changes)) {
        $src = Get-BudexChangeSource -Config $Config -Change $c
        $value = ''; if ($Values.ContainsKey($src)) { $value = "$($Values[$src])" }
        if ($value.Trim() -eq '') {
            $reason = ''; if ($Why.ContainsKey($src)) { $reason = ' - ' + [string]$Why[$src] }
            throw "$($c.Token) takes the $src, which is blank$reason"
        }
        $pattern = Get-BudexChangePattern -Change $c
        if ([regex]::Matches($text, $pattern).Count -eq 0) { throw "the template has no $($c.Token) to write" }
        $esc = ''
        if ($c.IsParam) { $esc = ConvertTo-BudexXmlAttribute -Text $value } else { $esc = ConvertTo-BudexXmlText -Text $value }
        $text = [regex]::Replace($text, $pattern, ('${1}' + $esc.Replace('$', '$$') + '${3}'))
        $applied += $c.Token
        $written[$c.Token] = $value
    }
    return [pscustomobject]@{ Text = $text; Applied = @($applied); Written = $written }
}

function Get-BudexExpectedValues {
    <#
        What a manifest row says each change must carry, for the proof: a
        change whose source is the shipment number / the carrier / the load
        id takes the manifest's own LegacyShipNum / Carrier / SystemLoadId
        columns (the identity the run recorded); every other source
        (loadStatus, the dates, location) takes the manifest's AppliedValues
        (token=value;...). A value the manifest lacks is a problem by name.
        Returns Expected (token -> value) and Problems.
    #>
    param([Parameter(Mandatory = $true)]$Config, [object[]] $Changes = @(), [Parameter(Mandatory = $true)]$Row)
    $expected = @{}; $problems = @()
    $applied = @{}
    foreach ($tok in ((Get-RowValue $Row 'AppliedValues') -split ';')) {
        $kv = $tok.Split('=', 2)
        if ($kv.Count -eq 2 -and $kv[0].Trim() -ne '') { $applied[$kv[0].Trim()] = $kv[1].Trim() }
    }
    foreach ($c in @($Changes)) {
        $src = ''
        try { $src = Get-BudexChangeSource -Config $Config -Change $c } catch { $problems += $_.Exception.Message; continue }
        $want = ''
        switch ($src) {
            'shipmentNumber' { $want = "$(Get-RowValue $Row 'LegacyShipNum')".Trim(); if ($want -eq '') { $problems += "$($c.Token) takes the shipment number but the manifest row has none" } }
            'carrier'        { $want = "$(Get-RowValue $Row 'Carrier')".Trim(); if ($want -eq '') { $problems += "$($c.Token) takes the carrier but the manifest row names none" } }
            'loadId'         { $want = "$(Get-RowValue $Row 'SystemLoadId')".Trim(); if ($want -eq '') { $problems += "$($c.Token) takes the load id but the manifest row names none" } }
            default          { if ($applied.ContainsKey($c.Token)) { $want = [string]$applied[$c.Token] } else { $problems += "$($c.Token) takes the $src but the manifest's AppliedValues does not record it" } }
        }
        if ($want -ne '') { $expected[$c.Token] = $want }
    }
    return [pscustomobject]@{ Expected = $expected; Problems = @($problems) }
}

function Test-BudexPayload {
    <#
        Test-Payload's proof for a BudX message: well-formed XML, byte-
        identical to the template outside the listed changes, and every
        listed change carrying its expected value (XML-escaped as written)
        at every occurrence. Returns the problems (empty = pass). Never
        weakened: a byte that moved anywhere else fails the payload.
    #>
    param([Parameter(Mandatory = $true)][string] $PayloadText, [Parameter(Mandatory = $true)][string] $TemplateText,
          [object[]] $Changes = @(), [hashtable] $Expected = @{})
    $problems = @()
    try { $null = [xml]$PayloadText } catch { $problems += "not well-formed XML: $($_.Exception.Message)" }
    $a = $PayloadText; $b = $TemplateText
    foreach ($c in @($Changes)) {
        $pattern = Get-BudexChangePattern -Change $c
        $a = [regex]::Replace($a, $pattern, '${1}${3}')
        $b = [regex]::Replace($b, $pattern, '${1}${3}')
    }
    if ($a -cne $b) {
        $i = 0; while ($i -lt $a.Length -and $i -lt $b.Length -and $a[$i] -ceq $b[$i]) { $i++ }
        $problems += "differs from the Budex template outside the allowed change(s) $(@($Changes | ForEach-Object { $_.Token }) -join ' ') - first difference at offset $i"
    }
    foreach ($c in @($Changes)) {
        if (-not $Expected.ContainsKey($c.Token)) { $problems += "$($c.Token): no expected value to prove"; continue }
        $want = ''
        if ($c.IsParam) { $want = ConvertTo-BudexXmlAttribute -Text ([string]$Expected[$c.Token]) } else { $want = ConvertTo-BudexXmlText -Text ([string]$Expected[$c.Token]) }
        $ms = [regex]::Matches($PayloadText, (Get-BudexChangePattern -Change $c))
        if ($ms.Count -eq 0) { $problems += "$($c.Token) is not in the payload"; continue }
        foreach ($m in $ms) { if ($m.Groups[2].Value -cne $want) { $problems += "$($c.Token) is [$($m.Groups[2].Value)] but the run says [$want]" } }
    }
    return @($problems)
}

# ---------------------------------------------------------------- Budex run files
function Write-BudexRunFiles {
    <#
        A Budex performance run's files: one message per shipment (the
        kind's rows dealt in turn, each message from ITS row's template -
        the EDI shape) or, for a kind that takes no shipment, -Count
        messages cycling over -Locations (each location used equally, the
        rows dealt in turn as well); each row's template under
        templates-budex\; manifest.csv in the shape every other run has:
        MsgType MODIFY, Phase MODIFY, EnvelopeAction the row's Action,
        PayloadKind BUDEX, Template the file, AppliedFields the change
        tokens, AppliedValues (token=value for the values that are not the
        row's own identity columns), Carrier, SystemLoadId, RunKind
        PERFORMANCE; a message to no shipment carries a blank LegacyShipNum
        and a blank Status - nothing to read afterwards. Nothing is sent
        here.
    #>
    param([Parameter(Mandatory = $true)]$Config, [object[]] $Rows = @(), [object[]] $Shipments = @(), [string[]] $Locations = @(), [int] $Count = 0,
          [Parameter(Mandatory = $true)][string] $RunDir, [Parameter(Mandatory = $true)][string] $RunId, [Parameter(Mandatory = $true)][string] $Queue,
          [string] $QueueLabel = '', [switch] $Append)
    if (@($Rows).Count -eq 0) { throw 'Write-BudexRunFiles: no rows' }
    $needsShipment = [bool]$Rows[0].NeedsShipment
    if ($needsShipment -and @($Shipments).Count -eq 0) { throw 'no shipments for the Budex run' }
    if (-not $needsShipment) {
        if (@($Locations).Count -eq 0) { throw 'no locations for the Budex run (config.performance.budex.locations)' }
        if ($Count -lt 1) { throw 'a Budex run to the locations needs -Count' }
    }
    $mpath = Join-Path $RunDir 'manifest.csv'
    $seq = 0
    if (Test-Path $mpath) {
        if (-not $Append) { throw "run '$RunId' already has a manifest under $RunDir" }
        foreach ($m in @(Import-Csv -Path $mpath)) { $n = 0; if ([int]::TryParse([string]$m.Seq, [ref]$n) -and $n -gt $seq) { $seq = $n } }
    }
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $tdir = Join-Path $RunDir 'templates-budex'
    New-Item -ItemType Directory -Force -Path $tdir | Out-Null
    $tfiles = @{}; $perRow = [ordered]@{}
    foreach ($row in $Rows) {
        $tf = 'templates-budex\' + $row.ScenarioId + '.xml'
        Write-PayloadFile -Path (Join-Path $RunDir $tf) -Content $row.Payload
        $tfiles[$row.ScenarioId] = $tf
        $perRow[$row.ScenarioId] = 0
    }
    $identity = @('shipmentNumber', 'carrier', 'loadId')
    $total = @($Shipments).Count; if (-not $needsShipment) { $total = $Count }
    $manifest = @(); $perLocation = [ordered]@{}
    for ($i = 0; $i -lt $total; $i++) {
        $seq++
        $row = $Rows[$i % $Rows.Count]
        $perRow[$row.ScenarioId]++
        $values = @{}; $why = @{}
        $ship = ''; $carrier = ''; $loadId = ''; $status = ''; $location = ''
        if ($needsShipment) {
            $s = $Shipments[$i]
            $sv = Get-BudexShipmentValues -Config $Config -Shipment $s
            $values = $sv.Values; $why = $sv.Why
            $ship = $values['shipmentNumber']; $carrier = $values['carrier']; $loadId = $values['loadId']
            if ($s.PSObject.Properties['StatusName']) { $status = "$($s.StatusName)".Trim() }
            if ($status -eq '' -and $s.PSObject.Properties['StatusId'] -and "$($s.StatusId)" -ne '') { $status = "STATUS_$($s.StatusId)" }
        } else {
            $location = [string]$Locations[$i % @($Locations).Count]
            $values = @{ 'location' = $location }
            if (-not $perLocation.Contains($location)) { $perLocation[$location] = 0 }
            $perLocation[$location]++
        }
        $built = New-BudexPayload -Template $row.Payload -Changes $row.Changes -Values $values -Why $why -Config $Config
        $valueNotes = @()
        foreach ($c in @($row.Changes)) {
            $src = Get-BudexChangeSource -Config $Config -Change $c
            if ($identity -contains $src) { continue }
            $valueNotes += ('{0}={1}' -f $c.Token, [string]$built.Written[$c.Token])
        }
        $sid = ('{0}_B{1}' -f $row.ScenarioId, ([string]$seq).PadLeft(3, '0'))
        $fileStatus = $status; if ($fileStatus -eq '') { $fileStatus = 'NONE' }
        $fileWho = $ship; if ($fileWho -eq '') { $fileWho = $location }
        $file = ('{0:d3}_{1}_{2}_{3}_{4}_{5}.xml' -f $seq, $sid, $fileStatus, $QueueLabel, $fileWho, $row.Action)
        Write-PayloadFile -Path (Join-Path $RunDir $file) -Content $built.Text
        $desc = ''
        if ($needsShipment) { $desc = ('{0} ({1}) to existing shipment {2} (load {3}, carrier {4}, {5})' -f $row.Action, $row.Name, $ship, $loadId, $carrier, $status) }
        else { $desc = ('{0} ({1}) for location {2} - no shipment' -f $row.Action, $row.Name, $location) }
        $manifest += [pscustomobject]@{
            RunId = $RunId; Seq = $seq; ScenarioId = $sid; TestCaseId = (Get-TestCaseId -ScenarioId $sid -Status $status); Status = $status
            Name = $row.Name; Description = $desc
            Queue = $Queue; QueueLabel = $QueueLabel; MsgType = 'MODIFY'; LegacyShipNum = $ship; File = $file
            AppliedFields = ($built.Applied -join ';'); DelayAfterSeconds = 0; ExpectedStatus = ''; RequiredStatus = $status
            ActionSequence = 'MODIFY'; Phase = 'MODIFY'; EnvelopeAction = $row.Action; Family = ''; RunKind = (Get-HarnessRunKindPerformance)
            PayloadKind = 'BUDEX'; Template = $tfiles[$row.ScenarioId]; Carrier = $carrier; SystemLoadId = $loadId
            AppliedValues = ($valueNotes -join ';'); Location = $location
        }
    }
    if ($Append -and (Test-Path $mpath)) {
        # Export-Csv -Append refuses a row whose columns differ from the file's; every Budex row has the same shape.
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII -Append
    } else {
        $manifest | Export-Csv -Path $mpath -NoTypeInformation -Encoding ASCII
    }
    $one = ''; if ($Rows.Count -eq 1) { $one = $tfiles[$Rows[0].ScenarioId] }
    return [pscustomobject]@{ Manifest = @($manifest); Template = $one; Templates = @($Rows | ForEach-Object { $tfiles[$_.ScenarioId] }); PerRow = $perRow; PerLocation = $perLocation; Count = $manifest.Count }
}
