<#
    Test-Payload.ps1

    PROVES each generated payload differs from the baseline only at intended
    offsets, rather than trusting the generator code. Run it between
    Generate-Payloads and Send-Payloads - Send-Payloads refuses to run
    without the proof this script writes. NEVER weaken it.

    Per payload it asserts:
      - raw bytes: no UTF-8 BOM, no trailing newline
      - the envelope carries the right Action for its MsgType
        ('ADD   ' six chars space-padded / 'MODIFY') and the configured
        SenderID / DestinationID
      - the record (extracted by REGEX from raw text, never an XML parser)
        has exactly the baseline's length
      - every byte that differs from the baseline falls inside a field named
        in the manifest's AppliedFields column
      - the shipment number fields carry the manifest's LegacyShipNum

    Writes out/<RunId>/verify-payloads.csv with a SHA-256 per payload;
    Send-Payloads re-hashes every file against it before sending, so a
    payload cannot change between proof and send.

    Examples
      .\Test-Payload.ps1                      # latest run under out/
      .\Test-Payload.ps1 -RunId run-20260730-101500
#>
[CmdletBinding()]
param(
    [string] $ConfigPath   = '',
    [string] $FieldMapPath = '',
    [string] $TemplatesDir = '',
    [string] $OutRoot      = '',
    [string] $RunId        = '',
    [string] $RunDir       = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $FieldMapPath) { $FieldMapPath = Join-Path $PSScriptRoot 'fieldmap.csv' }
if (-not $TemplatesDir) { $TemplatesDir = Join-Path $PSScriptRoot 'templates' }
if (-not $OutRoot) { $OutRoot = Join-Path $PSScriptRoot 'out' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')
. (Join-Path $PSScriptRoot 'lib/Performance.Common.ps1')   # Test-EdiPayload / Test-TuPayload: an EDI or TU message is proved against its template (2026-10-14 / 2026-10-21)

$cfg       = Import-HarnessConfig -Path $ConfigPath
$fieldMap  = Import-HarnessFieldMap -Path $FieldMapPath
$baselines = Read-BaselineRecords -TemplatesDir $TemplatesDir -Config $cfg
$dir       = Resolve-RunDir -OutRoot $OutRoot -RunId $RunId -RunDir $RunDir

# MESSAGE FAMILIES (2026-10-06): a manifest row's Family column names its
# shape; the proof uses THAT family's envelope, field map, baseline and id
# fields. SSM (blank) is the map / baseline loaded above, as always. The
# WMS family has no PCSHeader: its record is the whole message and its
# action is the SMTStatus attribute, checked against the message kind.
$familyByName = @{}
$assetsByFamily = @{}
function Get-FamilyInfo { param([string]$Name)
    $n = $Name; if (-not $n) { $n = 'SSM' }
    if (-not $familyByName.ContainsKey($n)) { $familyByName[$n] = Get-HarnessFamily -Config $cfg -Name $n -HarnessRoot $PSScriptRoot }
    return $familyByName[$n]
}
function Get-FamilyAssets { param([string]$Name)
    $fam = Get-FamilyInfo $Name
    if (-not $assetsByFamily.ContainsKey($fam.Name)) {
        if ($fam.IsDefault) { $assetsByFamily[$fam.Name] = [pscustomobject]@{ Family = $fam; FieldMap = $fieldMap; Baselines = $baselines; Template = '' } }
        else { $assetsByFamily[$fam.Name] = Get-HarnessFamilyAssets -Family $fam -Config $cfg }
    }
    return $assetsByFamily[$fam.Name]
}

$manifestPath = Join-Path $dir 'manifest.csv'
if (-not (Test-Path $manifestPath)) { throw "no manifest.csv in $dir - run Generate-Payloads.ps1 first" }
$manifest = @(Import-Csv -Path $manifestPath)
if ($manifest.Count -eq 0) { throw "manifest is empty: $manifestPath" }

Write-Host ''
Write-Host "Test-Payload  $dir  ($($manifest.Count) payloads)" -ForegroundColor White
Write-Host ''

$results = @()
$failCount = 0

foreach ($row in $manifest) {
    $file = [string]$row.File
    $path = Join-Path $dir $file
    $problems = @()
    $diffCount = -1
    $recLen = -1
    $sha = ''

    if (-not (Test-Path $path)) {
        $problems += 'payload file missing'
    } else {
        $sha = (Get-FileHash -Path $path -Algorithm SHA256).Hash

        # Raw byte discipline first - a BOM or trailing newline corrupts the payload.
        $problems += @(Test-PayloadFileBytes -Path $path)

        $text = [System.IO.File]::ReadAllText($path)

        # An EDI message (manifest PayloadKind EDI, 2026-10-14): no fixed-
        # width record to compare, so the proof is Test-EdiPayload - byte-
        # identical to the flow's template (templates-edi\ in the run folder)
        # outside the listed elements, each of those carrying the shipment's
        # number or carrier, and well-formed XML. Every other row takes the
        # family / record path below, untouched.
        $payloadKind = (Get-RowValue $row 'PayloadKind').Trim().ToUpper()
        if ($payloadKind -eq 'EDI') {
            $tplRel = (Get-RowValue $row 'Template').Trim()
            $tpl = ''
            if ($tplRel) { $tpl = Join-Path $dir $tplRel }
            if (-not $tplRel -or -not (Test-Path $tpl)) { $problems += "EDI template missing: $tplRel" }
            else {
                $allowed = @(([string]$row.AppliedFields).Split(';') | Where-Object { $_ })
                $problems += @(Test-EdiPayload -PayloadText $text -TemplateText ([System.IO.File]::ReadAllText($tpl)) -Elements $allowed `
                                 -ShipmentNumber ([string]$row.LegacyShipNum) -Carrier (Get-RowValue $row 'Carrier') -Config $cfg)
                $diffCount = $allowed.Count
                $recLen = $text.Length
            }
        } elseif ($payloadKind -eq 'TU') {
            # A TU status message (PayloadKind TU, 2026-10-21): an SSM
            # LegacyData message proved against ITS OWN template
            # (templates-tu\ in the run folder), not the baseline - the
            # envelope byte-identical, the record byte-identical outside the
            # change fields the manifest names (AppliedFields: <kind>@
            # <offset>:<length>), the shipment number and the load's carrier
            # in theirs, the date stamps shifted together and not past.
            $tplRel = (Get-RowValue $row 'Template').Trim()
            $tpl = ''
            if ($tplRel) { $tpl = Join-Path $dir $tplRel }
            if (-not $tplRel -or -not (Test-Path $tpl)) { $problems += "TU template missing: $tplRel" }
            else {
                $tuFields = @()
                try { $tuFields = @(ConvertFrom-TuChangeFields -Text ([string]$row.AppliedFields) -At 'manifest AppliedFields') } catch { $problems += $_.Exception.Message }
                $dateDays = 0
                $dd = (Get-RowValue $row 'DateDays').Trim()
                if ($dd -match '^\d+$') { $dateDays = [int]$dd }
                # The row's family (2026-10-27, the Delete WRS / WMS rows):
                # where its record is (inside <Data>, or the whole WMS
                # message), how wide its shipment number is, and the load
                # values the manifest says were written (AppliedValues:
                # kind=value;...) for the value kinds to be proved against.
                $tuFamily = $null
                try { $tuFamily = Get-FamilyInfo (Get-RowFamily $row) } catch { $problems += "family: $($_.Exception.Message)" }
                $tuRecordIs = 'data'; $tuIdWidth = 8
                if ($tuFamily) { $tuRecordIs = [string]$tuFamily.RecordIs; $tuIdWidth = [int]$tuFamily.IdWidth }
                $tuValues = @{}
                foreach ($tok in ((Get-RowValue $row 'AppliedValues') -split ';')) {
                    $kv = $tok.Split('=', 2)
                    if ($kv.Count -eq 2 -and $kv[0].Trim() -ne '') { $tuValues[$kv[0].Trim()] = $kv[1].Trim() }
                }
                if ($problems.Count -eq 0) {
                    $problems += @(Test-TuPayload -PayloadText $text -TemplateText ([System.IO.File]::ReadAllText($tpl)) -Fields $tuFields `
                                     -ShipmentNumber ([string]$row.LegacyShipNum) -Carrier (Get-RowValue $row 'Carrier') -DateDays $dateDays `
                                     -RecordIs $tuRecordIs -IdWidth $tuIdWidth -LoadValues $tuValues)
                }
                $diffCount = $tuFields.Count
                if ($tuRecordIs -eq 'payload') { $recLen = $text.Length }
                else { try { $recLen = (Get-PayloadRecord -PayloadText $text).Length } catch { $recLen = -1 } }
            }
        } elseif ($payloadKind -eq 'BUDEX') {
            # A BudX message (PayloadKind BUDEX, 2026-11-03): a whole
            # BudXRequest proved against ITS OWN template (templates-budex\
            # in the run folder) - byte-identical outside the changes the
            # manifest names (AppliedFields: Param:<Name> / <Element>), each
            # of those carrying what the run recorded: the manifest's own
            # LegacyShipNum / Carrier / SystemLoadId for the identity
            # sources, AppliedValues for the status text, the dates and the
            # location (Get-BudexExpectedValues) - and well-formed XML.
            $tplRel = (Get-RowValue $row 'Template').Trim()
            $tpl = ''
            if ($tplRel) { $tpl = Join-Path $dir $tplRel }
            if (-not $tplRel -or -not (Test-Path $tpl)) { $problems += "Budex template missing: $tplRel" }
            else {
                $bxChanges = @()
                try { $bxChanges = @(ConvertFrom-BudexChangeTokens -Text ([string]$row.AppliedFields) -At 'manifest AppliedFields') } catch { $problems += $_.Exception.Message }
                $bxExpected = @{}
                if ($problems.Count -eq 0) {
                    $ev = Get-BudexExpectedValues -Config $cfg -Changes $bxChanges -Row $row
                    $problems += @($ev.Problems); $bxExpected = $ev.Expected
                }
                if ($problems.Count -eq 0) {
                    $problems += @(Test-BudexPayload -PayloadText $text -TemplateText ([System.IO.File]::ReadAllText($tpl)) -Changes $bxChanges -Expected $bxExpected)
                }
                $diffCount = $bxChanges.Count
                $recLen = $text.Length
            }
        } else {
        $family = $null; $assets = $null
        try { $family = Get-FamilyInfo (Get-RowFamily $row); $assets = Get-FamilyAssets $family.Name }
        catch { $problems += "family: $($_.Exception.Message)" }

        # Envelope checks. The manifest's EnvelopeAction says which Action the
        # message must carry: ADD for an ADD, and ADD for a stop-add MODIFY
        # kind (stop_add_actions, 2026-09-14); MODIFY otherwise. A manifest
        # without the column (older runs) falls back to the message kind.
        $envAction = (Get-RowValue $row 'EnvelopeAction').Trim().ToUpper()
        if ($envAction -eq '') { if ($row.MsgType -eq 'ADD') { $envAction = 'ADD' } else { $envAction = 'MODIFY' } }
        if ($family -and $family.RecordIs -eq 'data') {
            $expectedAction = [string]$family.ActionModify
            if ($envAction -eq 'ADD') { $expectedAction = [string]$family.ActionAdd }
            $action = ''
            try { $action = Get-PayloadAction -PayloadText $text } catch { $problems += $_.Exception.Message }
            if ($action -cne $expectedAction) {
                $problems += "Action is [$action] but $($row.MsgType) requires [$expectedAction] (ADD must keep its three trailing spaces)"
            }
            if ($text.IndexOf("<SenderID>$($family.SenderId)</SenderID>") -lt 0) { $problems += 'SenderID missing or wrong' }
            if ($text.IndexOf("<DestinationID>$($family.DestinationId)</DestinationID>") -lt 0) { $problems += 'DestinationID missing or wrong' }
        } elseif ($family) {
            # A 'payload' family (WMS) has no PCSHeader at all - a stray one
            # would mean the wrong template was used.
            if ($text.IndexOf('<PCSHeader>') -ge 0 -or $text.IndexOf('<Data>') -ge 0) { $problems += "family $($family.Name) is the whole message - a PCSHeader / <Data> envelope must not be around it" }
        }

        # The record itself.
        $record = $null
        if ($assets) {
            try { $record = Get-FamilyPayloadRecord -Family $family -PayloadText $text } catch { $problems += $_.Exception.Message }
        }
        if ($null -ne $record) {
            $recLen = $record.Length
            $famMap = $assets.FieldMap
            $baseline = $assets.Baselines.Modify
            if ($row.MsgType -eq 'ADD') { $baseline = $assets.Baselines.Add }

            $allowed = @(([string]$row.AppliedFields).Split(';') | Where-Object { $_ })
            $cmp = Compare-RecordToBaseline -Record $record -Baseline $baseline -FieldMap $famMap -AllowedFields $allowed
            if (-not $cmp.LengthOk) { $problems += $cmp.Violations }
            else {
                $diffCount = $cmp.DiffCount
                $problems += @($cmp.Violations)

                # The shipment number must be what the manifest says, in every
                # slot the family keeps it in (SHIP_NUM_A / SHIP_NUM_B on the
                # SSM record, SHIP_NUM on WRS, RMR_KEY on WMS - padded to the
                # field, so the comparison is on the trimmed value).
                foreach ($fn in @($family.IdFields)) {
                    $v = Get-RecordField -Record $record -FieldMap $famMap -Name $fn
                    if ($v.Trim() -cne ([string]$row.LegacyShipNum).Trim()) {
                        $problems += "$fn is [$v] but manifest says [$($row.LegacyShipNum)]"
                    }
                }
                # A family whose action is a FIELD (the WMS SMTStatus: NEW on
                # the ADD, MODIFIED on a MODIFY) is checked here, the way the
                # <Action> is checked above for the envelope families.
                if ($family.ActionField) {
                    $want = [string]$family.ActionField.Modify
                    if ($envAction -eq 'ADD') { $want = [string]$family.ActionField.Add }
                    $v = Get-RecordField -Record $record -FieldMap $famMap -Name $family.ActionField.Field
                    if ($v.Trim() -cne $want) { $problems += "$($family.ActionField.Field) is [$v] but $($row.MsgType) requires [$want]" }
                }
            }
        }
        }   # end of the family / record path
    }

    $ok = ($problems.Count -eq 0)
    if (-not $ok) { $failCount++ }
    $results += [pscustomobject]@{
        File          = $file
        ScenarioId    = [string]$row.ScenarioId
        MsgType       = [string]$row.MsgType
        LegacyShipNum = [string]$row.LegacyShipNum
        RecordLength  = $recLen
        DiffCount     = $diffCount
        Sha256        = $sha
        Result        = $(if ($ok) { 'PASS' } else { 'FAIL' })
        Detail        = ($problems -join ' | ')
    }
    if ($ok) {
        Write-Host ("  PASS  {0}  ({1} byte(s) differ from baseline, all intended)" -f $file, $diffCount) -ForegroundColor Green
    } else {
        Write-Host ("  FAIL  {0}" -f $file) -ForegroundColor Red
        foreach ($pr in $problems) { Write-Host "        $pr" -ForegroundColor Red }
    }
}

# Orphan payloads (files in the run dir the manifest does not know) would never
# be sent, but their presence usually means a manifest/run mismatch - say so.
$known = @{}
foreach ($row in $manifest) { $known[[string]$row.File] = $true }
foreach ($f in @(Get-ChildItem -Path $dir -Filter '*.xml' -File)) {
    if (-not $known.ContainsKey($f.Name)) {
        Write-Host "  note: $($f.Name) is in the run dir but not in the manifest (will not be sent)" -ForegroundColor Yellow
    }
}

$proofPath = Join-Path $dir 'verify-payloads.csv'
$results | Export-Csv -Path $proofPath -NoTypeInformation -Encoding ASCII

Write-Host ''
if ($failCount -gt 0) {
    Write-Host "$failCount of $($results.Count) payloads FAILED - proof written to $proofPath" -ForegroundColor Red
    throw "Test-Payload: $failCount payload(s) failed verification. Do not send this run."
}
Write-Host "All $($results.Count) payloads verified - proof written to $proofPath" -ForegroundColor Green
Write-Host "Next:  .\Send-Payloads.ps1 -RunId $(Split-Path $dir -Leaf)" -ForegroundColor White
Write-Host ''
