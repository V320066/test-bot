<#
    Harness.Common.ps1 - shared engine for the batch harness.

    Dot-sourced by Generate-Payloads.ps1, Test-Payload.ps1, Send-Payloads.ps1,
    Verify-Ids.ps1, New-ShipmentIds.ps1, Import-Sample.ps1 and Show-Record.ps1.
    Quick-Test.ps1 is deliberately self-contained and does NOT use this file.

    Everything here must stay PowerShell 5.1 compatible: no ternary, no ??,
    no 3-argument Join-Path, no -AsHashtable. File writes that produce payload
    bytes go through UTF8Encoding($false) - never -Encoding UTF8 (5.1 adds a
    BOM, and a BOM corrupts the payload).
#>

# Session-only cache for the interactively-prompted DB password (StrictMode
# requires it to exist before first read). In memory only - never on disk.
$script:HarnessDbPasswords = $null   # credentialTarget -> password typed this process (Get-DbPassword)

# ---------------------------------------------------------------- file run log
# One line per MQ put (with the returned message id) and per DB query, under
# config logging.dir (default 'logs', gitignored). Payload bodies are truncated
# to logging.payloadTruncateLength. Credentials are NEVER logged.
function Get-HarnessLogSetting {
    param($Config, [string]$Name, $Default)
    if ($Config) {
        $lp = $Config.PSObject.Properties['logging']
        if ($lp -and $lp.Value) {
            $p = $lp.Value.PSObject.Properties[$Name]
            if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
        }
    }
    return $Default
}

function Get-LogTruncated {
    # Truncate a payload body (or any long text) for a log line.
    param($Config, [AllowEmptyString()][AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    # One log entry = one line: flatten any newlines in the logged text.
    $Text = $Text.Replace("`r", ' ').Replace("`n", ' ')
    $max = [int](Get-HarnessLogSetting -Config $Config -Name 'payloadTruncateLength' -Default 200)
    if ($max -le 0) { return "[body omitted - $($Text.Length) chars]" }
    if ($Text.Length -gt $max) { return ($Text.Substring(0, $max) + "...[truncated, $($Text.Length) chars total]") }
    return $Text
}

function Write-HarnessLog {
    # Appends one UTC-stamped line to logs/harness-YYYYMMDD.log. Logging must
    # never break a send, so failures degrade to a console warning.
    param($Config, [string]$Message)
    try {
        $dir = [string](Get-HarnessLogSetting -Config $Config -Name 'dir' -Default 'logs')
        if (-not [System.IO.Path]::IsPathRooted($dir)) {
            # $PSScriptRoot here is lib/; the harness root is its parent.
            $dir = Join-Path (Split-Path $PSScriptRoot -Parent) $dir
        }
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $path = Join-Path $dir ('harness-' + [datetime]::UtcNow.ToString('yyyyMMdd') + '.log')
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $text = (Get-UtcTimestamp) + '  ' + $Message + [Environment]::NewLine
        # Parallel status pushes (2026-09-14) append from several runspaces
        # at once; a collision is an IOException on the open, so retry
        # briefly rather than drop the line.
        $attempt = 0
        while ($true) {
            try { [System.IO.File]::AppendAllText($path, $text, $utf8); break }
            catch [System.IO.IOException] {
                $attempt++
                if ($attempt -ge 20) { throw }
                Start-Sleep -Milliseconds 25
            }
        }
    } catch {
        Write-Host "  warning: could not write run log: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------- native calls
# Native programs write to stderr routinely; with $ErrorActionPreference='Stop'
# PowerShell turns that into a terminating error (java -version writes its
# banner to stderr on SUCCESS). Every external call must go through here.
function Invoke-NativeCommand {
    param(
        [string]   $Exe,
        [string[]] $Arguments,
        [string]   $StdIn
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $prevConsoleIn = $null
    try {
        if ($PSBoundParameters.ContainsKey('StdIn')) {
            # PowerShell encodes pipeline input to a native program with
            # $OutputEncoding, which defaults to ASCII on 5.1 and would mangle
            # any non-ASCII character (e.g. in the Oracle password). DbCheck
            # reads its stdin as UTF-8, so match it. The assignment is local to
            # this call's dynamic scope.
            $OutputEncoding = New-Object System.Text.UTF8Encoding($false)

            # ...and that is NOT enough on its own. .NET builds the child
            # process's stdin StreamWriter from [Console]::InputEncoding with
            # AutoFlush on, so it emits that encoding's PREAMBLE the moment the
            # writer is created - before our payload. On this AVD
            # [Console]::InputEncoding is UTF-8 *with BOM* (codepage 65001,
            # preamble EF BB BF), so DbCheck's readLine() returned U+FEFF
            # followed by the password, and Oracle answered ORA-01017 for a
            # credential that was completely correct. Swap in a preamble-free
            # UTF-8 for the duration of the call. Verified with a stdin echo:
            # with the BOM a 6-character password arrives as 7 characters.
            try {
                $prevConsoleIn = [Console]::InputEncoding
                [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
            } catch {
                # Some hosts have no console attached and throw. Nothing to undo.
                $prevConsoleIn = $null
            }
            $out = $StdIn | & $Exe @Arguments 2>&1 | ForEach-Object { $_.ToString() }
        } else {
            $out = & $Exe @Arguments 2>&1 | ForEach-Object { $_.ToString() }
        }
        return [pscustomobject]@{ Output = @($out); ExitCode = $LASTEXITCODE }
    }
    finally {
        $ErrorActionPreference = $prev
        if ($null -ne $prevConsoleIn) {
            try { [Console]::InputEncoding = $prevConsoleIn } catch { }
        }
    }
}

# ---------------------------------------------------------------- config / map
# ---------------------------------------------------------------- record dates
# THE RECORD'S DATES ARE YYYYMMDD - year, month, day. Settled by the system
# under test on 2026-09-03: prompt.md said year-day-month, the harness briefly
# wrote it, and the Logic App failed with "In function 'addHours', the value
# provided for date time string '2026-14-09T06:00:00' was not valid" - it had
# read our '20261409' as month 14. Every date the harness writes or parses
# goes through these two functions and this one format string (overridable
# from config.record.dateFormat, but only on evidence like that). Arithmetic
# is done on [datetime] objects (AddDays) and formatted back - never on the
# digits.
$script:HarnessDateFormat = 'yyyyMMdd'

function Get-HarnessDateFormat { return $script:HarnessDateFormat }

function Test-HarnessDatePattern {
    # An 8-char date pattern made of yyyy, dd and MM (the record's yyyyMMdd,
    # the WMS message's ddMMyyyy, 2026-10-06). Anything else is refused: a
    # pattern typo would write wrong-year bytes into every payload.
    param([AllowEmptyString()][string]$Pattern)
    if ($null -eq $Pattern) { return $false }
    if ($Pattern.Length -ne 8) { return $false }
    if ($Pattern -notmatch 'yyyy' -or $Pattern -notmatch 'dd' -or $Pattern -notmatch 'MM') { return $false }
    return $true
}

function ConvertTo-HarnessDate {
    # [datetime] -> the record's 8-char date. InvariantCulture so a non-
    # Gregorian default calendar cannot write wrong-year bytes. -Format names
    # another 8-char pattern (a field of a non-SSM family, 2026-10-06); blank
    # = the record's (config.record.dateFormat).
    param([Parameter(Mandatory = $true)][datetime]$Date, [string]$Format = '')
    $f = $script:HarnessDateFormat
    if ($Format) {
        if (-not (Test-HarnessDatePattern $Format)) { throw "date pattern '$Format' must be an 8-character pattern made of yyyy, dd and MM" }
        $f = $Format
    }
    return $Date.ToString($f, [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-HarnessDate {
    # The record's 8-char date -> [datetime]. Throws on anything that is not
    # a real date in the record's ordering (so '20261225' - month 25 - throws).
    # -Format as for ConvertTo-HarnessDate.
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value, [string]$Label = 'date', [string]$Format = '')
    $f = $script:HarnessDateFormat
    if ($Format) {
        if (-not (Test-HarnessDatePattern $Format)) { throw "date pattern '$Format' must be an 8-character pattern made of yyyy, dd and MM" }
        $f = $Format
    }
    if ($Value -notmatch '^\d{8}$') { throw "$Label must be $($f.ToUpper()) (year, day, month), got '$Value'." }
    try {
        return [datetime]::ParseExact($Value, $f, [System.Globalization.CultureInfo]::InvariantCulture)
    } catch {
        throw "$Label '$Value' is not a valid $($f.ToUpper()) date (year, day, month)."
    }
}

function Import-HarnessConfig {
    param([string]$Path)
    if (-not (Test-Path $Path)) { throw "config not found: $Path" }
    $cfg = (Get-Content -Path $Path -Raw | ConvertFrom-Json)
    # record.dateFormat lets the ordering be stated in config next to the
    # other record facts. It must still be an 8-char year/day/month pattern.
    $rp = $cfg.PSObject.Properties['record']
    if ($rp -and $rp.Value -and $rp.Value.PSObject.Properties['dateFormat'] -and $rp.Value.dateFormat) {
        $f = [string]$rp.Value.dateFormat
        if ($f.Length -ne 8 -or $f -notmatch 'yyyy' -or $f -notmatch 'dd' -or $f -notmatch 'MM') {
            throw "config.record.dateFormat '$f' must be an 8-character pattern made of yyyy, dd and MM"
        }
        $script:HarnessDateFormat = $f
    }
    return $cfg
}

function Resolve-HarnessPath {
    # Resolve a possibly-relative path against the harness root folder.
    param([string]$HarnessRoot, [string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    return (Join-Path $HarnessRoot $Path)
}

function Import-HarnessFieldMap {
    param([string]$Path)
    if (-not (Test-Path $Path)) { throw "fieldmap not found: $Path" }
    $map = @{}
    foreach ($f in Import-Csv -Path $Path) {
        if ([string]::IsNullOrWhiteSpace($f.field)) { continue }
        if ([int]$f.length -le 0) { continue }
        $padRaw = ''
        if ($f.PSObject.Properties['pad']) { $padRaw = [string]$f.pad }
        $justify = 'L'
        if ($f.PSObject.Properties['justify'] -and $f.justify) { $justify = $f.justify.Trim().ToUpper() }
        $pad = ' '
        if ($padRaw.Length -ge 1) { $pad = $padRaw[0] }
        $name = $f.field.Trim()
        if ($map.ContainsKey($name)) { throw "duplicate field '$name' in $Path" }
        # kind (optional, 2026-10-06): 'date:<8-char pattern>' marks a date
        # field and names its pattern (yyyyMMdd on the SSM / WRS records,
        # ddMMyyyy on the WMS message) - what the import tool turns into
        # TODAY+n tokens on a non-SSM row. Blank = an ordinary field.
        $kind = ''
        if ($f.PSObject.Properties['kind'] -and $f.kind) { $kind = ([string]$f.kind).Trim() }
        $dateFormat = ''
        if ($kind -match '^(?i)date:(.+)$') {
            $dateFormat = $Matches[1].Trim()
            if (-not (Test-HarnessDatePattern $dateFormat)) { throw "field '$name' in ${Path}: kind '$kind' must be date:<8-char pattern of yyyy, dd and MM>" }
            if ([int]$f.length -ne 8) { throw "field '$name' in ${Path}: a date field must be 8 wide, not $($f.length)" }
        } elseif ($kind -ne '') {
            throw "field '$name' in ${Path}: unknown kind '$kind' (blank or date:<pattern>)"
        }
        $map[$name] = @{
            Offset     = [int]$f.offset
            Length     = [int]$f.length
            Justify    = $justify
            Pad        = $pad
            Kind       = $kind
            DateFormat = $dateFormat
        }
    }
    if ($map.Count -eq 0) { throw "fieldmap $Path contains no fields" }
    return $map
}

# ---------------------------------------------------------------- record edits
# Editing a field means writing bytes at an offset. Values are padded to
# exactly the field length; too-long values THROW rather than truncate.
function Set-RecordField {
    param(
        [string]    $Record,
        [hashtable] $FieldMap,
        [string]    $Name,
        [AllowEmptyString()][string] $Value
    )
    if (-not $FieldMap.ContainsKey($Name)) { throw "Field '$Name' is not in fieldmap.csv." }
    $f   = $FieldMap[$Name]
    $off = $f.Offset - 1
    if (($off + $f.Length) -gt $Record.Length) {
        throw "Field '$Name' (offset $($f.Offset), length $($f.Length)) extends past the end of the $($Record.Length)-char record."
    }
    if ($Value.Length -gt $f.Length) {
        throw "Value '$Value' is $($Value.Length) chars but field $Name is only $($f.Length)."
    }
    $padded = ''
    if ($f.Justify -eq 'R') { $padded = $Value.PadLeft($f.Length, $f.Pad) }
    else                    { $padded = $Value.PadRight($f.Length, $f.Pad) }
    return $Record.Substring(0, $off) + $padded + $Record.Substring($off + $f.Length)
}

function Get-RecordField {
    param([string]$Record, [hashtable]$FieldMap, [string]$Name)
    if (-not $FieldMap.ContainsKey($Name)) { throw "Field '$Name' is not in fieldmap.csv." }
    $f = $FieldMap[$Name]
    return $Record.Substring($f.Offset - 1, $f.Length)
}

# ---------------------------------------------------------------- tokens
# Supported tokens in scenario/default values:
#   {{SHIPMENT_ID}} {{SCENARIO_ID}} {{TODAY}} {{TODAY+n}} {{TODAY-n}}
# Anything else left in {{...}} form FAILS the run (guardrail 3).
function Resolve-HarnessTokens {
    param([AllowEmptyString()][string]$Text, [hashtable]$TokenMap)
    if ($null -eq $Text -or $Text.Length -eq 0) { return $Text }
    $result = $Text
    if ($TokenMap) {
        foreach ($k in $TokenMap.Keys) {
            $result = $result.Replace('{{' + $k + '}}', [string]$TokenMap[$k])
        }
    }
    # {{TODAY+n|ddMMyyyy}} (2026-10-06): the same date in another 8-char
    # pattern - the WMS message's fields are day-month-year. Without the
    # suffix the record's pattern applies, exactly as before.
    $result = [regex]::Replace($result, '\{\{TODAY([+-]\d+)?(?:\|([A-Za-z]{8}))?\}\}', {
        param($m)
        $days = 0
        if ($m.Groups[1].Success) { $days = [int]$m.Groups[1].Value }
        $fmt = ''
        if ($m.Groups[2].Success) { $fmt = $m.Groups[2].Value }
        # Real date arithmetic (month/year rollover), then the record's
        # configured ordering. Never string math on the digits.
        ConvertTo-HarnessDate -Date ((Get-Date).Date.AddDays($days)) -Format $fmt
    })
    $leftover = [regex]::Matches($result, '\{\{[^{}]*\}\}')
    if ($leftover.Count -gt 0) {
        $names = @($leftover | ForEach-Object { $_.Value }) -join ', '
        throw "Unresolved token(s) $names in value '$Text'."
    }
    return $result
}

# ---------------------------------------------------------------- field specs
# Parse "FIELD=VALUE;FIELD=VALUE" (scenarios.csv columns, -Raw style strings)
# into an ordered list of pairs. The value is everything after the FIRST '='
# and is NOT trimmed - padding is the field map's job, but a deliberate value
# is preserved exactly.
function ConvertFrom-FieldSpec {
    param([AllowEmptyString()][string]$Text)
    $pairs = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return $pairs }
    foreach ($seg in $Text.Split(';')) {
        if ([string]::IsNullOrWhiteSpace($seg)) { continue }
        $eq = $seg.IndexOf('=')
        if ($eq -lt 1) { throw "Malformed field override '$seg' (expected FIELD=VALUE)" }
        $pairs += [pscustomobject]@{
            Field = $seg.Substring(0, $eq).Trim()
            Value = $seg.Substring($eq + 1)
        }
    }
    return $pairs
}

# ---------------------------------------------------------------- scenarios
# The four operational statuses a scenario may require. Order is the transition
# map's, not alphabetical: PLANNED is where a shipment lands after its ADD.
$script:HarnessOperationalStatuses = @('PLANNED', 'OPEN', 'TENDERED', 'TENDER_ACCEPTED')
# A case is one ADD followed by up to five MODIFYs (owner, 2026-09-07: the
# destination scenarios need 2 to 5). MODIFYn stacks on MODIFY(n-1)'s edits;
# its fields live in modifyN_fields (modify_fields for the first).
$script:HarnessMaxModify           = 5
$script:HarnessMsgTypes            = @('ADD', 'MODIFY') + @(2..$script:HarnessMaxModify | ForEach-Object { "MODIFY$_" })

function Get-HarnessOperationalStatuses { return @($script:HarnessOperationalStatuses) }
function Get-HarnessMsgTypes            { return @($script:HarnessMsgTypes) }
function Get-HarnessModifyMsgTypes      { return @($script:HarnessMsgTypes | Where-Object { $_ -ne 'ADD' }) }
function Get-HarnessModifyFieldColumn {
    # The scenarios.csv column that carries a MODIFY message's own edits:
    # MODIFY -> modify_fields, MODIFY2 -> modify2_fields, ... MODIFY5.
    param([Parameter(Mandatory = $true)][string]$MsgType)
    $t = $MsgType.Trim().ToUpper()
    if ($t -eq 'MODIFY') { return 'modify_fields' }
    if ($t -match '^MODIFY([2-9])$' -and [int]$Matches[1] -le $script:HarnessMaxModify) { return ('modify{0}_fields' -f $Matches[1]) }
    throw "'$MsgType' is not a MODIFY message type"
}

function Get-TestCaseId {
    # A test case is one scenario at one operational status, so neither half
    # identifies it alone: S03_ORIGIN_CHANGE@TENDERED. The scenario id is
    # reused rather than a second numeric id being introduced - one id per
    # row, nothing to keep in sync.
    param([string]$ScenarioId, [string]$Status)
    $s = ([string]$Status).Trim().ToUpper()
    if (-not $s) { return $ScenarioId }
    return ('{0}@{1}' -f $ScenarioId, $s)
}

function ConvertTo-HarnessBool {
    # A yes/no CSV cell. Blank takes $Default so an omitted column keeps the
    # old behaviour of every file written before the column existed.
    param([AllowEmptyString()][string]$Text, [bool]$Default = $true)
    $t = ([string]$Text).Trim()
    if ($t -eq '') { return $Default }
    switch ($t.ToUpper()) {
        'Y'     { return $true }
        'YES'   { return $true }
        'TRUE'  { return $true }
        '1'     { return $true }
        'N'     { return $false }
        'NO'    { return $false }
        'FALSE' { return $false }
        '0'     { return $false }
    }
    throw "expected a yes/no value (Y/N), got '$Text'"
}

function Import-HarnessScenarios {
    <#
        The scenario registry loader. Reads scenarios.csv and validates EVERY
        row before returning any of them, so a bad file fails while zero
        shipment ids have been burned (ids are consumed at allocation time and
        never recycled). Every message names the CSV row it came from.

        Validated here: duplicate ids, enabled, queue, required_status,
        action_sequence, modify_ship_id, delay_seconds, allow_invalid_dates,
        expected_status, and - when a -FieldMap is supplied - every field name
        in every mutation column plus the width of its resolved value.

        Mutation values are stored UNPADDED in the CSV on purpose: Excel and
        Import-Csv both eat trailing whitespace, so a padded value would be
        silently corrupted on the way in. The field map pads at build time.

        Returns one PSCustomObject per row in file order, disabled rows
        dropped unless -IncludeDisabled. `Row` carries the CSV row number so
        callers can point a user at the line.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [hashtable] $FieldMap,
        $Config,
        [switch] $IncludeDisabled,
        # Field maps BY FAMILY (family name -> map, 2026-10-06): a row of a
        # non-SSM family (the `family` column) is validated against its own
        # map. -FieldMap stays the SSM map; a family with no map here is not
        # width-checked on load (the generator checks it when it builds).
        [hashtable] $FieldMaps
    )
    if (-not (Test-Path $Path)) { throw "scenario file not found: $Path" }

    $statuses  = Get-HarnessOperationalStatuses
    $msgTypes  = Get-HarnessMsgTypes
    $modTypes  = @(Get-HarnessModifyMsgTypes)
    $specCols  = @('fields', 'add_fields') + @($modTypes | ForEach-Object { Get-HarnessModifyFieldColumn $_ })
    $out       = @()
    $seen      = @{}
    $rowNum    = 0
    $familyNames = @(Get-HarnessFamilyNames -Config $Config)
    $familyCache = @{}

    foreach ($r in @(Import-Csv -Path $Path)) {
        $rowNum++
        $sid = (Get-RowValue $r 'scenario_id').Trim()
        # Row N of the data is line N+1 of the file - the header is line 1.
        $at = "scenarios.csv row $rowNum (line $($rowNum + 1))"
        # Excel leaves trailing all-blank rows behind; they are not an error.
        if ($sid -eq '') { continue }
        if ($seen.ContainsKey($sid)) { throw "$at : duplicate scenario_id '$sid' (first seen at row $($seen[$sid]))" }
        $seen[$sid] = $rowNum
        $at = "$at scenario '$sid'"

        # family (2026-10-06): which message shape the row's payloads have.
        # Blank = SSM, the shipped registry. Anything else must be a
        # config.families entry (when a config is given to check against),
        # and decides the statuses below: a family that is never pushed
        # (statusPush false) runs at the one status its ADD lands on; a
        # pushed one (SSM, and WRS / WMS since 2026-10-08) runs the matrix.
        $familyCol = (Get-RowValue $r 'family').Trim()
        $familyName = $script:HarnessDefaultFamily
        $family = $null
        if ($familyCol -ne '') {
            $hit = @($familyNames | Where-Object { $_ -ieq $familyCol })
            if ($hit.Count -eq 0 -and $Config) { throw "$at : family '$familyCol' is not SSM or a config.families entry ($($familyNames -join ', '))" }
            if ($hit.Count -gt 0) { $familyName = [string]$hit[0] } else { $familyName = $familyCol }
        }
        if ($Config) {
            if (-not $familyCache.ContainsKey($familyName)) { $familyCache[$familyName] = Get-HarnessFamily -Config $Config -Name $familyName }
            $family = $familyCache[$familyName]
        }

        try { $enabled = ConvertTo-HarnessBool -Text (Get-RowValue $r 'enabled') -Default $true }
        catch { throw "$at : enabled - $($_.Exception.Message)" }
        try { $allowInvalidDates = ConvertTo-HarnessBool -Text (Get-RowValue $r 'allow_invalid_dates') -Default $false }
        catch { throw "$at : allow_invalid_dates - $($_.Exception.Message)" }

        # queue: blank falls back to the config default; anything else must
        # resolve to real queue names now rather than mid-run.
        $queueCol = (Get-RowValue $r 'queue').Trim()
        if ($Config) {
            try { $null = @(Get-QueueTargets -Config $Config -QueueColumn $queueCol) }
            catch { throw "$at : queue - $($_.Exception.Message)" }
        }

        # applicable_statuses: which settable operational statuses this
        # scenario runs against. EVERY scenario runs against EVERY settable
        # status by default - a full regression is the matrix of scenarios x
        # statuses - so blank means all four. A scenario that only makes sense
        # at one status lists just that one.
        #
        # It replaces the old single-valued required_status, which encoded the
        # wrong model (one status per scenario). required_status is still read
        # as a one-element list so an older CSV keeps working.
        $applicable = @()
        $appRaw = (Get-RowValue $r 'applicable_statuses').Trim()
        $legacyRaw = (Get-RowValue $r 'required_status').Trim()
        if ($appRaw -eq '' -and $legacyRaw -ne '') { $appRaw = $legacyRaw }
        # A family that is never pushed (statusPush false: the ADD itself
        # lands the load somewhere and nothing moves it) has exactly one
        # status - where its ADD lands. Blank means that one; naming any
        # other is a mistake, not a matrix. WRS / WMS were such families
        # until 2026-10-08; now they are pushed from OPEN and blank means
        # all four, as for SSM.
        $noPush = ($family -and -not $family.StatusPush)
        if ($appRaw -eq '') {
            if ($noPush) { $applicable = @([string]$family.AddLandsAt) }
            else { $applicable = @($statuses) }
        } else {
            foreach ($tok in ($appRaw -split '[;,]')) {
                $t = $tok.Trim().ToUpper()
                if ($t -eq '') { continue }
                if ($statuses -notcontains $t) {
                    throw "$at : applicable_statuses must be a ; list of $($statuses -join '/') - got '$tok'"
                }
                if ($noPush -and $t -ne [string]$family.AddLandsAt) {
                    throw "$at : family $($family.Name) lands at $($family.AddLandsAt) after its ADD and is never pushed, so applicable_statuses must be $($family.AddLandsAt) or blank - got '$tok'"
                }
                if ($applicable -contains $t) { throw "$at : applicable_statuses repeats '$t'" }
                $applicable += $t
            }
            if ($applicable.Count -eq 0) { throw "$at : applicable_statuses is set but names no statuses" }
        }

        $expected = (Get-RowValue $r 'expected_status').Trim().ToUpper()
        if ($expected -ne '' -and $expected -ne 'PRESENT' -and $expected -ne 'ABSENT') {
            throw "$at : expected_status must be blank, PRESENT, or ABSENT - got '$expected'"
        }

        $idWidth = 8
        if ($family) { $idWidth = [int]$family.IdWidth }
        $modifyShipId = (Get-RowValue $r 'modify_ship_id').Trim()
        if ($modifyShipId -ne '' -and $modifyShipId -cne 'NEW' -and $modifyShipId -notmatch "^\d{$idWidth}$") {
            throw "$at : modify_ship_id must be blank, NEW, or $idWidth digits - got '$modifyShipId'"
        }

        $delayCol = (Get-RowValue $r 'delay_seconds').Trim()
        if ($delayCol -ne '' -and $delayCol -notmatch '^\d+$') {
            throw "$at : delay_seconds must be a whole number of seconds - got '$delayCol'"
        }

        # action_sequence: blank derives the historical plan (ADD, MODIFY, then
        # MODIFY2..MODIFY5 for each populated modifyN_fields). An explicit
        # value wins, which is what lets an ADD-only or MODIFY-only scenario
        # ship as a row rather than a code change.
        #
        # The extra MODIFYs stack, so their columns must be filled left to
        # right: modify4_fields with a blank modify3_fields is a gap, and a gap
        # is almost certainly a row pasted one column off - refused, never
        # closed up silently.
        $extraMods = @()          # MODIFY2.. whose column is populated, in order
        $prevBlank = ''
        foreach ($mt in $modTypes) {
            if ($mt -eq 'MODIFY') { continue }
            $colName = Get-HarnessModifyFieldColumn $mt
            if ([string]::IsNullOrWhiteSpace((Get-RowValue $r $colName))) {
                if ($prevBlank -eq '') { $prevBlank = $colName }
                continue
            }
            if ($prevBlank -ne '') {
                throw "$at : $colName is populated but $prevBlank is blank - the MODIFYs stack, so fill the columns left to right without a gap"
            }
            $extraMods += $mt
        }
        $seqCol    = (Get-RowValue $r 'action_sequence').Trim()
        $sequence  = @()
        if ($seqCol -eq '') {
            $sequence = @('ADD', 'MODIFY') + $extraMods
        } else {
            foreach ($tok in ($seqCol -split '[;,]')) {
                $t = $tok.Trim().ToUpper()
                if ($t -eq '') { continue }
                if ($msgTypes -notcontains $t) {
                    throw "$at : action_sequence must be a ; list of $($msgTypes -join '/') - got '$tok'"
                }
                if ($sequence -contains $t) { throw "$at : action_sequence repeats '$t'" }
                $sequence += $t
            }
            if ($sequence.Count -eq 0) { throw "$at : action_sequence is set but names no actions" }
            foreach ($mt in $extraMods) {
                if ($sequence -notcontains $mt) {
                    throw "$at : $(Get-HarnessModifyFieldColumn $mt) is populated but action_sequence ($seqCol) omits $mt - that MODIFY would be silently dropped"
                }
            }
        }

        # setup_actions / stop_add_actions (2026-09-14, from the two-stop rows).
        #
        #   setup_actions     MODIFY kinds that are part of CREATING the
        #                     shipment, not part of the test: they go out in
        #                     the ADD phase, right after the ADD and BEFORE
        #                     the status push. Real traffic adds a second
        #                     destination as its own message straight after
        #                     the first (payloads/raw add_2_destination_02),
        #                     and the first live matrix on the DD rows showed
        #                     a stop attached AFTER the load was pushed to
        #                     OPEN / TENDERED never lands. They must be the
        #                     LEADING MODIFY kinds of action_sequence; since
        #                     2026-09-24 they may be ALL of them (no MODIFY phase).
        #   stop_add_actions  MODIFY kinds whose envelope Action is ADD rather
        #                     than MODIFY - the message that introduces a new
        #                     stop (LOAD_SEQ_130). That is how real traffic
        #                     does it; the sheet cells say MODIFY, the raw
        #                     exports say ADD. The message keeps its MODIFY
        #                     kind everywhere else (columns, manifest, report).
        # Both blank = the pre-2026-09-14 behaviour, so older CSVs are intact.
        $modKindsInSeq = @($sequence | Where-Object { $_ -ne 'ADD' })
        $listCols = @{ setup_actions = @(); stop_add_actions = @() }
        foreach ($lc in @('setup_actions', 'stop_add_actions')) {
            $raw = (Get-RowValue $r $lc).Trim()
            if ($raw -eq '') { continue }
            $lst = @()
            foreach ($tok in ($raw -split '[;,]')) {
                $t = $tok.Trim().ToUpper()
                if ($t -eq '') { continue }
                if ($modTypes -notcontains $t) { throw "$at : $lc must be a ; list of $($modTypes -join '/') - got '$tok'" }
                if ($sequence -notcontains $t) { throw "$at : $lc names $t, which is not in this row's action sequence ($($sequence -join ';'))" }
                if ($lst -contains $t) { throw "$at : $lc repeats '$t'" }
                $lst += $t
            }
            $listCols[$lc] = $lst
        }
        $setupActions = @($listCols['setup_actions'])
        if ($setupActions.Count -gt 0) {
            if ($sequence[0] -ne 'ADD') { throw "$at : setup_actions needs an ADD first in action_sequence - a setup message finishes creating the shipment the ADD started" }
            for ($k = 0; $k -lt $setupActions.Count; $k++) {
                if ($modKindsInSeq.Count -le $k -or $modKindsInSeq[$k] -ne $setupActions[$k]) {
                    throw "$at : setup_actions ($($setupActions -join ';')) must be the LEADING MODIFY kinds of action_sequence ($($sequence -join ';')), in order - setup messages go out right after the ADD"
                }
            }
            # Every MODIFY of the row MAY be setup (2026-09-24, owner - the
            # load-sequence rows: ADD, stop 2, stop 3, THEN the push): such a
            # case has no MODIFY phase; the push and what TMS made of the load
            # after it are its result.
        }

        # Field names and value widths. Doing it here means an unknown field or
        # an over-long value fails on load, with the row, instead of part-way
        # through generation with ids already burned.
        # The row's own family's map: -FieldMaps[family] when given, else
        # -FieldMap for the SSM family; a non-SSM row with no map of its own
        # is not width-checked here (the generator will, when it builds).
        $rowMap = $null
        if ($FieldMaps -and $FieldMaps.ContainsKey($familyName)) { $rowMap = $FieldMaps[$familyName] }
        elseif ($FieldMap -and $familyName -ieq $script:HarnessDefaultFamily) { $rowMap = $FieldMap }
        $mapLabel = 'fieldmap.csv'
        if ($family -and -not $family.IsDefault) { $mapLabel = "the $($family.Name) field map" }
        if ($rowMap) {
            $tokenMap = @{ SHIPMENT_ID = ('0' * $idWidth); SCENARIO_ID = $sid }
            foreach ($col in $specCols) {
                $spec = Get-RowValue $r $col
                if ([string]::IsNullOrWhiteSpace($spec)) { continue }
                $pairs = @()
                try { $pairs = @(ConvertFrom-FieldSpec -Text $spec) }
                catch { throw "$at : $col - $($_.Exception.Message)" }
                foreach ($pair in $pairs) {
                    if (-not $rowMap.ContainsKey($pair.Field)) {
                        throw "$at : $col names field '$($pair.Field)', which is not in $mapLabel"
                    }
                    $resolved = ''
                    try { $resolved = Resolve-HarnessTokens -Text ([string]$pair.Value) -TokenMap $tokenMap }
                    catch { throw "$at : $col - $($_.Exception.Message)" }
                    $width = $rowMap[$pair.Field].Length
                    if ($resolved.Length -gt $width) {
                        throw "$at : $col sets $($pair.Field)='$resolved' ($($resolved.Length) chars) but the field is only $width wide"
                    }
                }
            }
        }

        if ((-not $enabled) -and (-not $IncludeDisabled)) { continue }

        $out += [pscustomobject]@{
            Row               = $rowNum
            ScenarioId        = $sid
            Enabled           = $enabled
            Name              = (Get-RowValue $r 'name').Trim()
            Description       = (Get-RowValue $r 'description')
            Family            = $familyName
            Queue             = $queueCol
            ApplicableStatuses = $applicable
            ActionSequence    = $sequence
            SetupActions      = $setupActions
            StopAddActions    = @($listCols['stop_add_actions'])
            ExpectedStatus    = $expected
            ModifyShipId      = $modifyShipId
            DelaySeconds      = $delayCol
            AllowInvalidDates = $allowInvalidDates
            Row0              = $r        # the raw CSV row, for the mutation columns
        }
    }

    if ($out.Count -eq 0) { throw "no enabled scenarios in $Path" }
    return $out
}

# ---------------------------------------------------------------- XML handling
# The record travels inside <Data>...</Data>. Escaping is the minimal XML set;
# extraction is a REGEX against raw text, never an XML parser - parsers may
# normalise whitespace and line endings in element text, and the whitespace
# between fields is data.
function ConvertTo-XmlEscapedRecord {
    param([string]$Record)
    return $Record.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
}

function ConvertFrom-XmlEscapedRecord {
    param([string]$Text)
    return $Text.Replace('&lt;', '<').Replace('&gt;', '>').Replace('&amp;', '&')
}

function Get-PayloadRecord {
    param([string]$PayloadText)
    $m = [regex]::Match($PayloadText, '<Data>(.*?)</Data>',
            [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $m.Success) { throw 'Payload has no <Data>...</Data> element.' }
    # The unescape reverses only &amp; &lt; &gt; - the set the real producers
    # use. Any OTHER entity would survive as literal text and shift every
    # fixed-width offset after it: fail loudly instead of installing a
    # byte-wrong record.
    $raw = $m.Groups[1].Value
    $bad = [regex]::Match($raw, '&(?!amp;|lt;|gt;)#?\w+;')
    if ($bad.Success) {
        throw "Data contains XML entity '$($bad.Value)' this harness does not decode - the record cannot be reproduced byte-for-byte. Check the sample's producer before extending the escaping."
    }
    return (ConvertFrom-XmlEscapedRecord -Text $raw)
}

function Get-PayloadAction {
    param([string]$PayloadText)
    $m = [regex]::Match($PayloadText, '<Action>(.*?)</Action>',
            [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $m.Success) { throw 'Payload has no <Action>...</Action> element.' }
    return $m.Groups[1].Value
}

function New-EnvelopeXml {
    param(
        [string]$Template,     # raw template text
        [string]$SenderId,
        [string]$DestinationId,
        [string]$Action,       # 'ADD   ' (six chars) or 'MODIFY' - never trimmed
        [string]$Record
    )
    $t = $Template.TrimEnd("`r", "`n")
    $t = $t.Replace('{{SENDER_ID}}', $SenderId)
    $t = $t.Replace('{{DESTINATION_ID}}', $DestinationId)
    $t = $t.Replace('{{ACTION}}', $Action)
    # Guardrail 3: nothing unresolved may remain (checked BEFORE the record goes
    # in, so record content can never false-positive).
    $leftover = [regex]::Matches($t, '\{\{(?!DATA\}\})[^{}]*\}\}')
    if ($leftover.Count -gt 0) {
        $names = @($leftover | ForEach-Object { $_.Value }) -join ', '
        throw "Envelope template has unresolved token(s): $names"
    }
    if ($t.IndexOf('{{DATA}}') -lt 0) { throw 'Envelope template is missing {{DATA}}.' }
    return $t.Replace('{{DATA}}', (ConvertTo-XmlEscapedRecord -Record $Record))
}

# ---------------------------------------------------------------- file writes
# UTF-8, no BOM, no trailing newline. Both halves matter: 5.1's -Encoding UTF8
# writes a BOM, and any editor-style trailing newline changes the payload.
function Write-PayloadFile {
    param([string]$Path, [string]$Content)
    if ($Content -match "[`r`n]$") { throw "refusing to write $Path - content ends with a newline" }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Test-PayloadFileBytes {
    # Returns a list of problems with the raw bytes of a payload file
    # (BOM present / trailing newline). Empty list = clean.
    param([string]$Path)
    $issues = @()
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $issues += 'file starts with a UTF-8 BOM'
    }
    if ($bytes.Length -ge 1) {
        $last = $bytes[$bytes.Length - 1]
        if ($last -eq 0x0A -or $last -eq 0x0D) { $issues += 'file ends with a newline' }
    }
    return $issues
}

# ---------------------------------------------------------------- baselines
function Read-BaselineRecords {
    # Returns @{ Modify = <record>; Add = <record> }. ADD falls back to the
    # shared baseline unless templates/record-baseline-add.txt exists.
    param([string]$TemplatesDir, $Config)
    $modPath = Join-Path $TemplatesDir 'record-baseline.txt'
    if (-not (Test-Path $modPath)) { throw "baseline not found: $modPath (run Import-Sample.ps1)" }
    # Strict UTF-8: a mis-encoded baseline must fail loudly, never silently
    # decode with U+FFFD replacement characters.
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $modify = [System.IO.File]::ReadAllText($modPath, $strictUtf8)
    $addPath = Join-Path $TemplatesDir 'record-baseline-add.txt'
    $add = $modify
    if (Test-Path $addPath) { $add = [System.IO.File]::ReadAllText($addPath, $strictUtf8) }
    # The record is a single fixed-width line. A newline ANYWHERE in a baseline
    # (an editor's parting gift) would silently become part of every record.
    if ($modify -match '[\r\n]') { throw "$modPath contains a newline - the record must be a single line with no trailing newline. Re-import with Import-Sample.ps1." }
    if ($add -match '[\r\n]')    { throw "$addPath contains a newline - the record must be a single line with no trailing newline. Re-import with Import-Sample.ps1." }
    if ($Config -and $Config.record.enforceLength -and [int]$Config.record.expectedLength -gt 0) {
        $want = [int]$Config.record.expectedLength
        if ($modify.Length -ne $want) { throw "record-baseline.txt is $($modify.Length) chars but config.record.expectedLength is $want" }
        if ($add.Length -ne $want)    { throw "record-baseline-add.txt is $($add.Length) chars but config.record.expectedLength is $want" }
    }
    return @{ Modify = $modify; Add = $add }
}

# ---------------------------------------------------------------- comparison
# The proof at the heart of Test-Payload.ps1: a generated record may differ
# from the baseline ONLY inside fields the scenario intended to change.
function Compare-RecordToBaseline {
    param(
        [string]    $Record,
        [string]    $Baseline,
        [hashtable] $FieldMap,
        [string[]]  $AllowedFields
    )
    if ($Record.Length -ne $Baseline.Length) {
        return [pscustomobject]@{
            LengthOk   = $false
            DiffCount  = -1
            Violations = @("record length $($Record.Length) != baseline length $($Baseline.Length)")
        }
    }
    $allowed = New-Object bool[] $Baseline.Length
    foreach ($name in $AllowedFields) {
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        if (-not $FieldMap.ContainsKey($name)) { throw "AppliedFields names unknown field '$name'" }
        $f = $FieldMap[$name]
        for ($i = $f.Offset - 1; $i -lt ($f.Offset - 1 + $f.Length); $i++) {
            if ($i -ge 0 -and $i -lt $allowed.Length) { $allowed[$i] = $true }
        }
    }
    $rc = $Record.ToCharArray()
    $bc = $Baseline.ToCharArray()
    $diffCount = 0
    $violations = @()
    for ($i = 0; $i -lt $bc.Length; $i++) {
        if ($rc[$i] -cne $bc[$i]) {
            $diffCount++
            if (-not $allowed[$i]) {
                if ($violations.Count -lt 25) {
                    $violations += ("offset {0}: baseline [{1}] -> record [{2}] outside any intended field" -f ($i + 1), $bc[$i], $rc[$i])
                }
            }
        }
    }
    return [pscustomobject]@{
        LengthOk   = $true
        DiffCount  = $diffCount
        Violations = $violations
    }
}

# ---------------------------------------------------------------- date rule
# Business rule: no pickup/delivery date in the past (today is allowed - the
# owner's scenarios pick up TODAY, 2026-09-03), delivery later than pickup.
# The YYYYMMDD and the HHMMSS of each 14-char stamp are separate fields; a
# time field must be a valid HHMMSS. Malformed values always THROW; rule
# violations come back as issue strings so the caller can throw or warn
# (-AllowInvalidDates / allow_invalid_dates=Y).
function Test-HarnessDateRule {
    param([hashtable]$Fields)   # resolved fieldName -> value
    $issues = @()
    $dateNames = @('PICKUP_DATE_1','PICKUP_DATE_2','DELIVERY_DATE_1','DELIVERY_DATE_2')
    $timeNames = @('PICKUP_TIME_1','PICKUP_TIME_2','DELIVERY_TIME_1','DELIVERY_TIME_2')
    $parsed = @{}
    foreach ($n in $dateNames) {
        if (-not $Fields.ContainsKey($n)) { continue }
        $v = [string]$Fields[$n]
        $d = ConvertFrom-HarnessDate -Value $v -Label $n      # YYYYMMDD; throws on a malformed value
        $parsed[$n] = $d
        if ($d -lt (Get-Date).Date) { $issues += "$n ($v) is in the past." }
    }
    foreach ($n in $timeNames) {
        if (-not $Fields.ContainsKey($n)) { continue }
        $v = [string]$Fields[$n]
        if ($v -notmatch '^([01]\d|2[0-3])[0-5]\d[0-5]\d$') { throw "$n must be a valid HHMMSS, got '$v'." }
    }
    foreach ($pair in @(@('PICKUP_DATE_1','DELIVERY_DATE_1'), @('PICKUP_DATE_2','DELIVERY_DATE_2'))) {
        $p = $pair[0]; $dl = $pair[1]
        if ($parsed.ContainsKey($p) -and $parsed.ContainsKey($dl)) {
            # Delivery BEFORE pickup is the violation. Same-day delivery is real
            # traffic: 11 of the 75 raw export records and 9 of the 27 owner-sheet
            # payloads (2026-09-06) pick up and deliver on one date.
            if ($parsed[$dl] -lt $parsed[$p]) { $issues += "$dl ($($Fields[$dl])) is before $p ($($Fields[$p]))." }
        }
    }
    return $issues
}

# ---------------------------------------------------------------- queues
function Get-QueueTargets {
    # Resolve a scenarios.csv queue column value to one or more queue names.
    # '' -> config default; 'BOTH' -> the LA + WM pair (routing.bothQueues);
    # a label from routing.queueLabels (LA/WM/ASB) -> that queue; something
    # containing a dot -> taken as a literal queue name.
    param($Config, [AllowEmptyString()][string]$QueueColumn)
    $q = ''
    if ($QueueColumn) { $q = $QueueColumn.Trim() }
    if ($q -eq '')          { return @([string]$Config.mq.queue) }
    if ($q -ceq 'BOTH' -or $q -eq 'both') { return @($Config.routing.bothQueues | ForEach-Object { [string]$_ }) }
    foreach ($p in $Config.routing.queueLabels.PSObject.Properties) {
        if ($p.Name -notlike '_*' -and ([string]$p.Value) -eq $q) { return @($p.Name) }
    }
    if ($q.IndexOf('.') -ge 0) { return @($q) }
    throw "Unknown queue '$q' in scenarios.csv - use blank, BOTH, a label from routing.queueLabels, or a full queue name."
}

function Get-QueueLabel {
    param($Config, [string]$QueueName)
    $p = $Config.routing.queueLabels.PSObject.Properties[$QueueName]
    if ($p) { return [string]$p.Value }
    return $QueueName
}

# ---------------------------------------------------------------- queue profiles (2026-10-13)
# The WM and ASB queue names "get interchanged a lot" on the queue manager
# (owner): the route behind PCS.WM.I2.PAYLOAD and PCS.WM.I2.PAYLOAD_ASB is
# swapped, so the queue that feeds the Azure TMS (SQL Server bg18ts2tmdb,
# the APIM JSON status API, its own waits and push gap) changes, while the
# LABELS do not: WM is always PCS.WM.I2.PAYLOAD and ASB always
# PCS.WM.I2.PAYLOAD_ASB, as the queue manager names them. So every rule the
# harness keys "by queue" - loadDatabase.byQueue, statusApi.byQueue,
# database.byQueue and the three timing.*ByQueue maps - may be keyed by a
# PROFILE name instead of a queue name, and routing.queueProfiles (queue
# NAME -> profile NAME) says which queue carries which profile. Moving a
# profile from one queue to the other is ONE config line
# (tools/Swap-WmAsbQueues.ps1 does exactly that); nothing else in the file
# and nothing in the code changes. A queue not listed there is looked up
# by its own name only, so an entry keyed by a queue name still works.
function Get-QueueProfile {
    # The profile name routing.queueProfiles assigns to $Queue (exact,
    # case-insensitive), or '' when none.
    param([Parameter(Mandatory = $true)]$Config, [string]$Queue)
    if (-not $Queue) { return '' }
    $rp = $Config.PSObject.Properties['routing']
    if (-not ($rp -and $rp.Value)) { return '' }
    $pp = $rp.Value.PSObject.Properties['queueProfiles']
    if (-not ($pp -and $pp.Value)) { return '' }
    foreach ($p in $pp.Value.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }
        if ([string]$p.Name -ne $Queue) { continue }
        $v = ''
        if ($null -ne $p.Value) { $v = ([string]$p.Value).Trim() }
        return $v
    }
    return ''
}

function Get-QueueRuleKeys {
    # The names under which a by-queue map may hold $Queue's entry, most
    # specific first: its profile (routing.queueProfiles), then the queue
    # name itself. Every by-queue lookup goes through this.
    param([Parameter(Mandatory = $true)]$Config, [string]$Queue)
    $keys = @()
    if (-not $Queue) { return $keys }
    $prof = Get-QueueProfile -Config $Config -Queue $Queue
    if ($prof -and $prof -ne $Queue) { $keys += $prof }
    $keys += $Queue
    return @($keys)
}

function Find-QueueRuleEntry {
    # The property of $Map (a by-queue map: entries keyed by profile or
    # queue name, '_'-prefixed notes skipped) that applies to $Queue, or
    # $null. Profile first, then the queue name; case-insensitive.
    param([Parameter(Mandatory = $true)]$Config, $Map, [string]$Queue)
    if ($null -eq $Map -or -not $Queue) { return $null }
    foreach ($k in (Get-QueueRuleKeys -Config $Config -Queue $Queue)) {
        foreach ($p in $Map.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ([string]$p.Name -eq $k) { return $p }
        }
    }
    return $null
}

function Get-QueuesForRuleKey {
    # The queue names (routing.queueLabels) that a by-queue entry named
    # $Key applies to: every queue whose profile is $Key, plus $Key itself
    # when it is a queue name. Used to say "entry X -> queue Y" in logs.
    param([Parameter(Mandatory = $true)]$Config, [string]$Key)
    $out = @()
    if (-not $Key) { return $out }
    $rp = $Config.PSObject.Properties['routing']
    if ($rp -and $rp.Value -and $rp.Value.PSObject.Properties['queueLabels']) {
        foreach ($q in $rp.Value.queueLabels.PSObject.Properties) {
            if ($q.Name -like '_*') { continue }
            if ((Get-QueueRuleKeys -Config $Config -Queue ([string]$q.Name)) -contains $Key) { $out += [string]$q.Name }
        }
    }
    if ($out.Count -eq 0 -and $Key.IndexOf('.') -ge 0) { $out += $Key }
    return @($out)
}

# ---------------------------------------------------------------- message families (2026-10-06)
# A FAMILY is one message shape: the envelope (or none), the field map, the
# baseline record, where the shipment id sits and how wide it is, the id band
# it is allocated from, how the TMS side keys the shipment, and where an ADD
# lands. The shipped registry is the SSM family - everything the harness did
# before today, read from the config keys it always had (envelope, fieldmap.csv,
# templates/record-baseline.txt, idAllocation, loadDatabase.shipmentKeyFormat).
# The owner's "Modify Nonssm" sheet (2026-10-06: "modify non ssm is different
# workflow") brought two more, named in config.families:
#   WRS  trade-return records - SenderID WRS, a 194-char <Data> record whose
#        8-digit shipment number (starting with 2) is the FIRST field, stored
#        in SHPM_T as W<8 digits>_1; the ADD lands at OPEN (300), no push.
#   WMS  an RMRLoadDetails XML (no PCSHeader, no <Data>): the whole message
#        is the record, its fixed-width attributes are the fields, the 6-digit
#        RMRKey is the shipment number, stored as R14<6 digits> (BLDV's
#        prefix); SMTStatus NEW / MODIFIED is the action; lands at OPEN.
# A scenarios.csv row names its family in the `family` column (blank = SSM).
$script:HarnessDefaultFamily = 'SSM'
if (-not (Test-Path 'variable:script:HarnessFamilyAssets')) { $script:HarnessFamilyAssets = @{} }

function Get-HarnessFamilyNames {
    # SSM first, then every configured family in config order.
    param($Config)
    $names = @($script:HarnessDefaultFamily)
    if ($Config -and $Config.PSObject.Properties['families'] -and $Config.families) {
        foreach ($p in $Config.families.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ($names -notcontains $p.Name) { $names += [string]$p.Name }
        }
    }
    return $names
}

function Get-HarnessFamily {
    <#
        One family, resolved: every path absolute (against -HarnessRoot, blank
        = relative paths as written), every default filled in. Throws on an
        unknown name or a half-configured entry. The SSM family is built from
        the shipped keys so nothing about the existing registry moves.

        Fields: Name, IsDefault, Description, SenderId, DestinationId,
        ActionAdd, ActionModify, RecordIs ('data' = inside <Data>, 'payload'
        = the whole message), TemplatePath (the envelope; '' for payload),
        FieldMapPath, BaselinePath, IdFields, IdWidth, IdStart, IdMax,
        IdStateFile, UsesIdPool, ActionField ($null, or Field/Add/Modify -
        the attribute that says NEW / MODIFIED when there is no <Action>),
        AddLandsAt, StatusPush, ShipmentKeyFormat, LegsKeyFormat ('' =
        the section's), DerivedFields.
    #>
    param($Config, [string]$Name = '', [string]$HarnessRoot = '')
    $n = ([string]$Name).Trim()
    if ($n -eq '') { $n = $script:HarnessDefaultFamily }
    function Get-FamProp { param($Obj, [string]$Key, $Default)
        if (-not $Obj) { return $Default }
        $pp = $Obj.PSObject.Properties[$Key]
        if ($pp -and $null -ne $pp.Value -and "$($pp.Value)" -ne '') { return $pp.Value }
        return $Default
    }
    function Resolve-FamPath { param([string]$Path)
        if (-not $Path) { return '' }
        if (-not $HarnessRoot) { return $Path }
        return (Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $Path)
    }
    $ld = $null
    if ($Config -and $Config.PSObject.Properties['loadDatabase']) { $ld = $Config.loadDatabase }
    if ($n -ieq $script:HarnessDefaultFamily) {
        $env = $null
        if ($Config -and $Config.PSObject.Properties['envelope']) { $env = $Config.envelope }
        $ia = $null
        if ($Config -and $Config.PSObject.Properties['idAllocation']) { $ia = $Config.idAllocation }
        $derived = $null
        if ($Config -and $Config.PSObject.Properties['record'] -and $Config.record -and $Config.record.PSObject.Properties['derivedFields']) { $derived = $Config.record.derivedFields }
        return [pscustomobject]@{
            Name = $script:HarnessDefaultFamily; IsDefault = $true
            Description = 'SSM legacy records (the shipped registry)'
            SenderId = [string](Get-FamProp $env 'senderId' 'SSM'); DestinationId = [string](Get-FamProp $env 'destinationId' 'ITM')
            ActionAdd = [string](Get-FamProp $env 'actionAdd' 'ADD   '); ActionModify = [string](Get-FamProp $env 'actionModify' 'MODIFY')
            RecordIs = 'data'
            TemplatePath = (Resolve-FamPath 'templates/envelope.xml')
            FieldMapPath = (Resolve-FamPath 'fieldmap.csv')
            BaselinePath = (Resolve-FamPath 'templates/record-baseline.txt')
            IdFields = @('SHIP_NUM_A', 'SHIP_NUM_B'); IdWidth = 8
            IdStart = [int](Get-FamProp $ia 'start' 0); IdMax = [int](Get-FamProp $ia 'max' 99999999)
            IdStateFile = 'next_id.txt'; UsesIdPool = $true
            ActionField = $null
            AddLandsAt = 'PLANNED'; StatusPush = $true
            ShipmentKeyFormat = [string](Get-FamProp $ld 'shipmentKeyFormat' '{SHIPMENT_ID}')
            LegsKeyFormat = [string](Get-FamProp $ld 'legsKeyFormat' '')
            LegsRowPattern = [string](Get-FamProp $ld 'legsRowPattern' '')
            CarrierCode = ''
            DerivedFields = $derived
        }
    }
    $entry = $null
    if ($Config -and $Config.PSObject.Properties['families'] -and $Config.families) {
        foreach ($p in $Config.families.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ([string]$p.Name -ieq $n) { $entry = $p.Value; $n = [string]$p.Name }
        }
    }
    if (-not $entry) { throw "unknown message family '$Name' - config.families names $(@(Get-HarnessFamilyNames -Config $Config) -join ', ')" }
    $env = Get-FamProp $entry 'envelope' $null
    $recordIs = ([string](Get-FamProp $entry 'recordIs' 'data')).Trim().ToLower()
    if ($recordIs -notin @('data', 'payload')) { throw "config.families.${n}.recordIs must be data or payload - got '$recordIs'" }
    $fieldMap = [string](Get-FamProp $entry 'fieldMap' '')
    if (-not $fieldMap) { throw "config.families.${n}.fieldMap is required (the family's fieldmap CSV)" }
    $baseline = [string](Get-FamProp $entry 'baseline' '')
    if (-not $baseline) { throw "config.families.${n}.baseline is required (the family's baseline record file)" }
    $template = ''
    if ($recordIs -eq 'data') { $template = [string](Get-FamProp $env 'template' 'templates/envelope.xml') }
    $idFields = @()
    $ifp = $entry.PSObject.Properties['idFields']
    if ($ifp -and $ifp.Value) { $idFields = @($ifp.Value | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
    if ($idFields.Count -eq 0) { throw "config.families.${n}.idFields must name the field(s) that carry the shipment number" }
    $ia = Get-FamProp $entry 'idAllocation' $null
    if (-not $ia) { throw "config.families.${n}.idAllocation (start, max, width, stateFile) is required" }
    $width = [int](Get-FamProp $ia 'width' 8)
    if ($width -lt 1 -or $width -gt 12) { throw "config.families.${n}.idAllocation.width must be 1..12 - got $width" }
    $start = [int](Get-FamProp $ia 'start' 0); $max = [int](Get-FamProp $ia 'max' 0)
    if ($start -le 0 -or $max -lt $start) { throw "config.families.${n}.idAllocation needs start > 0 and max >= start - got start $start max $max" }
    if (([string]$max).Length -gt $width) { throw "config.families.${n}.idAllocation.max ($max) does not fit the id width ($width)" }
    $stateFile = [string](Get-FamProp $ia 'stateFile' ("next_id_{0}.txt" -f $n.ToLower()))
    if ($stateFile -eq 'next_id.txt') { throw "config.families.${n}.idAllocation.stateFile must not be next_id.txt - that is the SSM watermark" }
    $af = Get-FamProp $entry 'actionField' $null
    $actionField = $null
    if ($af) {
        $actionField = [pscustomobject]@{ Field = [string](Get-FamProp $af 'field' ''); Add = [string](Get-FamProp $af 'add' ''); Modify = [string](Get-FamProp $af 'modify' '') }
        if (-not $actionField.Field -or -not $actionField.Add -or -not $actionField.Modify) { throw "config.families.${n}.actionField needs field, add and modify" }
    }
    $lands = ([string](Get-FamProp $entry 'addLandsAt' 'PLANNED')).Trim().ToUpper()
    if ((Get-HarnessOperationalStatuses) -notcontains $lands) { throw "config.families.${n}.addLandsAt must be one of $((Get-HarnessOperationalStatuses) -join '/') - got '$lands'" }
    $push = $true
    $pp = $entry.PSObject.Properties['statusPush']
    if ($pp -and $null -ne $pp.Value) { $push = [bool]$pp.Value }
    $fld = Get-FamProp $entry 'loadDatabase' $null
    $keyFmt = [string](Get-FamProp $fld 'shipmentKeyFormat' (Get-FamProp $ld 'shipmentKeyFormat' '{SHIPMENT_ID}'))
    if ($keyFmt -notmatch '\{SHIPMENT_ID\}') { throw "config.families.${n}.loadDatabase.shipmentKeyFormat must contain {SHIPMENT_ID} - got '$keyFmt'" }
    $legsFmt = [string](Get-FamProp $fld 'legsKeyFormat' (Get-FamProp $ld 'legsKeyFormat' ''))
    if ($legsFmt -and $legsFmt -notmatch '\{SHIPMENT_ID\}') { throw "config.families.${n}.loadDatabase.legsKeyFormat must contain {SHIPMENT_ID} - got '$legsFmt'" }
    # legsRowPattern (2026-10-08): the regex a SHPM_NUM's suffix after the
    # legs key's prefix must match to count as one of this shipment's legs.
    # Blank = the section's (the SSM _<n>_<m> shape) - which is why WRS
    # (W<id>_<n>) and WMS (R14<id>) need their own: without one every row
    # of theirs was dropped, Legs read 0 and the Changes cells stayed blank.
    $legsRowPattern = [string](Get-FamProp $fld 'legsRowPattern' (Get-FamProp $ld 'legsRowPattern' ''))
    if ($legsRowPattern) {
        try { [void](New-Object System.Text.RegularExpressions.Regex $legsRowPattern) }
        catch { throw "config.families.${n}.loadDatabase.legsRowPattern is not a valid regex - got '$legsRowPattern': $($_.Exception.Message)" }
    }
    # statusApi.carrierCode (2026-10-08, owner: "when pushing status for
    # wms you need to give carrier code for wms as NFIL"): a STATED carrier
    # for this family's pushes - Set-ShipmentStatus -CarrierCode, so the
    # accept carries it instead of reading the load's CARR_CD. Blank (the
    # default, SSM and WRS) keeps the read-from-the-load rule.
    $fsa = Get-FamProp $entry 'statusApi' $null
    $carrier = ([string](Get-FamProp $fsa 'carrierCode' '')).Trim().ToUpper()
    if ($carrier -and $carrier -notmatch '^[A-Z0-9]{2,10}$') { throw "config.families.${n}.statusApi.carrierCode must be a 2-10 character carrier code - got '$carrier'" }
    return [pscustomobject]@{
        Name = $n; IsDefault = $false
        Description = [string](Get-FamProp $entry 'description' '')
        SenderId = [string](Get-FamProp $env 'senderId' ''); DestinationId = [string](Get-FamProp $env 'destinationId' '')
        ActionAdd = [string](Get-FamProp $env 'actionAdd' 'ADD   '); ActionModify = [string](Get-FamProp $env 'actionModify' 'MODIFY')
        RecordIs = $recordIs
        TemplatePath = (Resolve-FamPath $template)
        FieldMapPath = (Resolve-FamPath $fieldMap)
        BaselinePath = (Resolve-FamPath $baseline)
        IdFields = $idFields; IdWidth = $width
        IdStart = $start; IdMax = $max
        IdStateFile = $stateFile; UsesIdPool = $false
        ActionField = $actionField
        AddLandsAt = $lands; StatusPush = $push
        ShipmentKeyFormat = $keyFmt
        LegsKeyFormat = $legsFmt
        LegsRowPattern = $legsRowPattern
        CarrierCode = $carrier
        DerivedFields = (Get-FamProp $entry 'derivedFields' $null)
    }
}

function Get-HarnessFamilyAssets {
    <#
        A family's field map, baseline record(s) and envelope template, read
        once per path and cached for the process. -FieldMapPath / -BaselinePath
        / -TemplatePath override the family's own (the generator's -FieldMapPath
        and -TemplatesDir for the SSM family). Baselines: { Add; Modify } -
        the SSM family keeps its optional separate ADD baseline
        (Read-BaselineRecords); a configured family has one record for both.
    #>
    param([Parameter(Mandatory = $true)] $Family, [string]$FieldMapPath = '', [string]$BaselinePath = '', [string]$TemplatePath = '', $Config)
    $fmPath = $FieldMapPath; if (-not $fmPath) { $fmPath = [string]$Family.FieldMapPath }
    $blPath = $BaselinePath; if (-not $blPath) { $blPath = [string]$Family.BaselinePath }
    $tpPath = $TemplatePath; if (-not $tpPath) { $tpPath = [string]$Family.TemplatePath }
    $key = '{0}|{1}|{2}|{3}' -f $Family.Name, $fmPath, $blPath, $tpPath
    if ($script:HarnessFamilyAssets.ContainsKey($key)) { return $script:HarnessFamilyAssets[$key] }
    $fieldMap = Import-HarnessFieldMap -Path $fmPath
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $baselines = $null
    if ($Family.IsDefault -and (Split-Path $blPath -Leaf) -eq 'record-baseline.txt') {
        $baselines = Read-BaselineRecords -TemplatesDir (Split-Path $blPath -Parent) -Config $Config
    } else {
        if (-not (Test-Path $blPath)) { throw "baseline for family $($Family.Name) not found: $blPath (tools\Import-ScenarioSheet.ps1 writes it from the sheet's first ADD of that family)" }
        $rec = [System.IO.File]::ReadAllText($blPath, $strictUtf8)
        if ($rec -match "[`r`n]$") { throw "baseline for family $($Family.Name) ends with a newline: $blPath - the record's bytes are the baseline, nothing may follow them" }
        $baselines = [pscustomobject]@{ Add = $rec; Modify = $rec }
    }
    $template = ''
    if ($Family.RecordIs -eq 'data') {
        if (-not (Test-Path $tpPath)) { throw "envelope template for family $($Family.Name) not found: $tpPath" }
        $template = [System.IO.File]::ReadAllText($tpPath)
    }
    foreach ($idf in @($Family.IdFields)) {
        if (-not $fieldMap.ContainsKey($idf)) { throw "family $($Family.Name): idFields names '$idf', which is not in $fmPath" }
        if ($fieldMap[$idf].Length -lt $Family.IdWidth) { throw "family $($Family.Name): id field '$idf' is $($fieldMap[$idf].Length) wide but the family's ids are $($Family.IdWidth) digits" }
    }
    if ($Family.ActionField -and -not $fieldMap.ContainsKey($Family.ActionField.Field)) { throw "family $($Family.Name): actionField names '$($Family.ActionField.Field)', which is not in $fmPath" }
    $assets = [pscustomobject]@{ Family = $Family; FieldMap = $fieldMap; Baselines = $baselines; Template = $template
                                 FieldMapPath = $fmPath; BaselinePath = $blPath; TemplatePath = $tpPath }
    $script:HarnessFamilyAssets[$key] = $assets
    return $assets
}

function Get-RowFamily {
    # The family a manifest / scenario row belongs to - its Family column,
    # SSM when there is none (every manifest written before 2026-10-06).
    param($Row)
    $f = ''
    if ($null -ne $Row) { $f = ([string](Get-RowValue $Row 'Family')).Trim() }
    if ($f -eq '') { return $script:HarnessDefaultFamily }
    return $f
}

function Resolve-HarnessConfigForFamily {
    # The config as it applies to ONE family: config.loadDatabase with the
    # family's shipmentKeyFormat / legsKeyFormat merged over the section
    # (how a WRS shipment is found: W<id>_1, not S<id>_1_1). Run it AFTER
    # Resolve-HarnessConfigForQueue - the queue picks the database, the
    # family picks the key. Returns the ORIGINAL object for the SSM family.
    param([Parameter(Mandatory = $true)]$Config, [string]$Family = '')
    $fam = Get-HarnessFamily -Config $Config -Name $Family
    if ($fam.IsDefault) { return $Config }
    $sp = $Config.PSObject.Properties['loadDatabase']
    if (-not $sp -or -not $sp.Value) { return $Config }
    $clone = $Config.PSObject.Copy()
    $sec = $sp.Value.PSObject.Copy()
    foreach ($pair in @(@('shipmentKeyFormat', $fam.ShipmentKeyFormat), @('legsKeyFormat', $fam.LegsKeyFormat), @('legsRowPattern', $fam.LegsRowPattern))) {
        $k = $pair[0]; $v = [string]$pair[1]
        if ($v -eq '') { continue }
        if ($sec.PSObject.Properties[$k]) { $sec.PSObject.Properties[$k].Value = $v }
        else { $sec | Add-Member -NotePropertyName $k -NotePropertyValue $v }
    }
    $clone.PSObject.Properties['loadDatabase'].Value = $sec
    $clone | Add-Member -NotePropertyName '_resolvedForFamily' -NotePropertyValue $fam.Name -Force
    return $clone
}

function Get-FamilyPayloadRecord {
    # The record of a payload of this family: inside <Data> for a 'data'
    # family, the whole message for a 'payload' one (the WMS XML).
    param([Parameter(Mandatory = $true)] $Family, [string]$PayloadText)
    if ($Family.RecordIs -eq 'payload') { return $PayloadText }
    return (Get-PayloadRecord -PayloadText $PayloadText)
}

function New-FamilyPayload {
    # A payload of this family around a record: the envelope with the
    # family's SenderID / DestinationID and the Action for a 'data' family;
    # the record itself, untouched, for a 'payload' one.
    param([Parameter(Mandatory = $true)] $Family, [string]$Template, [string]$Action, [string]$Record)
    if ($Family.RecordIs -eq 'payload') { return $Record }
    return (New-EnvelopeXml -Template $Template -SenderId $Family.SenderId -DestinationId $Family.DestinationId -Action $Action -Record $Record)
}

function Get-FamilyIdFieldDefaults {
    # FIELD={{SHIPMENT_ID}} for every id field of the family - what stamps
    # the shipment number on every message (the SSM family's fieldDefaults
    # SHIP_NUM_A / SHIP_NUM_B, generalised).
    param([Parameter(Mandatory = $true)] $Family)
    $pairs = @()
    foreach ($f in @($Family.IdFields)) { $pairs += [pscustomobject]@{ Field = $f; Value = '{{SHIPMENT_ID}}' } }
    return $pairs
}

function Assert-NotProdQueueManager {
    # Never target a *PR* or *BPR101 queue manager - those are Production.
    param($Config)
    $qm = [string]$Config.mq.queueManager
    if ($qm -like '*PR*') {
        throw "Queue manager '$qm' looks like PRODUCTION (*PR*). This harness only talks to the TEST tier. Refusing."
    }
}

# ---------------------------------------------------------------- MQ transport
function Get-MqClasspath {
    # Every .jar under mqRoot whose full PATH contains 'com.ibm.mq' - matching
    # on path, not filename, because connector.jar (REQUIRED - com.ibm.mq
    # references javax.resource) lives inside a directory-form plugin:
    # plugins/com.ibm.mq.runtime.thirdparty_7.5.0.../lib/connector.jar.
    param($Config, [string]$HarnessRoot)
    $mqRoot = [string]$Config.transportPaths.mqRoot
    if (-not (Test-Path $mqRoot)) { throw "transportPaths.mqRoot not found: $mqRoot" }
    $jars = @(Get-ChildItem -Path $mqRoot -Recurse -Filter '*.jar' -ErrorAction SilentlyContinue |
              Where-Object { $_.FullName -like '*com.ibm.mq*' } |
              Select-Object -ExpandProperty FullName)
    if ($jars.Count -eq 0) { throw "no com.ibm.mq jars found under $mqRoot" }
    if ($Config.transportPaths.extraJars) {
        $jars += @($Config.transportPaths.extraJars | Where-Object { $_ })
    }
    $classDir = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path ([string]$Config.transportPaths.javaClassDir)
    if (-not (Test-Path (Join-Path $classDir 'MqPut.class'))) {
        throw "MqPut.class missing from $classDir - run java\Bootstrap-AVD.ps1 first."
    }
    return ((@($jars) + @($classDir)) -join [System.IO.Path]::PathSeparator)
}

function Send-MqPayload {
    # One put. Returns the MQ message id hex string ('' if not reported).
    # Throws on a non-zero exit from MqPut.
    param($Config, [string]$Classpath, [string]$QueueName, [string]$PayloadPath)
    $user = '-'
    if ($Config.mq.user) { $user = [string]$Config.mq.user }
    $r = Invoke-NativeCommand -Exe ([string]$Config.transportPaths.javaExe) -Arguments @(
            '-cp', $Classpath, 'MqPut',
            [string]$Config.mq.queueManager, [string]$Config.mq.host, [string]$Config.mq.port,
            [string]$Config.mq.channel, [string]$Config.mq.characterSet, $user,
            $QueueName, $PayloadPath)
    $text = ($r.Output -join ' ')
    # Run log: every put, with the returned message id and a truncated body.
    $bodyLog = ''
    try {
        $bodyLog = Get-LogTruncated -Config $Config -Text ([System.IO.File]::ReadAllText($PayloadPath, (New-Object System.Text.UTF8Encoding($false))))
    } catch { $bodyLog = "[unreadable: $($_.Exception.Message)]" }
    if ($r.ExitCode -ne 0) {
        Write-HarnessLog -Config $Config -Message ("MQ PUT FAIL qmgr=$($Config.mq.queueManager) queue=$QueueName file=$PayloadPath error=$text body=$bodyLog")
        throw "MQ put failed (exit $($r.ExitCode)): $text"
    }
    $m = [regex]::Match($text, 'OK\s+([0-9a-fA-F]+)')
    $msgId = ''
    if ($m.Success) { $msgId = $m.Groups[1].Value }
    Write-HarnessLog -Config $Config -Message ("MQ PUT OK qmgr=$($Config.mq.queueManager) queue=$QueueName msgid=$msgId file=$PayloadPath body=$bodyLog")
    return $msgId
}

# ---------------------------------------------------------------- Oracle
# ---------------------------------------------------------------- databases by engine and by queue (2026-09-30)
# Two engines: Oracle (both shipped sections) and MySQL (owner, 2026-09-30:
# "when we use PCS.WM.I2.PAYLOAD ... whenever i use this queue i want to use
# this db ... its a mysql login"). A section - config.database or
# config.loadDatabase - carries `type` (oracle, the default, or mysql) and a
# `byQueue` map: queue NAME -> the keys that differ for that queue. Whoever
# knows the run's queue resolves the config through
# Resolve-HarnessConfigForQueue first; every reader below then sees a plain
# section and never needs to know. The Java side needs no change: JDBC 4
# drivers self-register from the jar on the classpath, and DbCheck /
# DbQuery only ever run generic SQL through DriverManager.
function Get-DbType {
    # oracle (default) or mysql, lower-case; anything else is refused.
    param($Db)
    $t = ''
    if ($Db) {
        $p = $Db.PSObject.Properties['type']
        if ($p -and $p.Value) { $t = ([string]$p.Value).Trim().ToLower() }
    }
    if (-not $t) { $t = 'oracle' }
    if ($t -eq 'mssql') { $t = 'sqlserver' }
    if (@('oracle', 'mysql', 'sqlserver') -notcontains $t) { throw "database type '$t' is not supported - oracle, sqlserver or mysql" }
    return $t
}

function Get-DbJdbcUrl {
    <#
        The JDBC URL for a database section (config.database,
        config.loadDatabase, or one of them with a byQueue override merged in):
            oracle, SID       jdbc:oracle:thin:@host:port:SID
            oracle, service   jdbc:oracle:thin:@//host:port/service
            mysql             jdbc:mysql://host:port/databaseName[?jdbcParams]
        Exactly one of sid / serviceName for Oracle; databaseName for MySQL
        (port 3306 when absent). jdbcParams is appended verbatim after '?'
        (e.g. useSSL=false&serverTimezone=UTC).
    #>
    param([Parameter(Mandatory = $true)]$Section)
    function Get-P([string]$n, $d) {
        $p = $Section.PSObject.Properties[$n]
        if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
        return $d
    }
    $type = Get-DbType $Section
    $hostName = [string](Get-P 'host' '')
    if (-not $hostName) { throw 'database host is empty' }
    if ($type -eq 'sqlserver') {
        # Reached through .NET SqlClient (no driver jar, no JVM); this URL
        # names the target in logs and console lines the same way as the rest.
        $port = [int](Get-P 'port' 1433)
        $name = [string](Get-P 'databaseName' '')
        if (-not $name) { throw "a sqlserver database needs databaseName for $hostName" }
        return "jdbc:sqlserver://${hostName}:${port};databaseName=${name}"
    }
    if ($type -eq 'mysql') {
        $port = [int](Get-P 'port' 3306)
        $name = [string](Get-P 'databaseName' '')
        if (-not $name) { throw "a mysql database needs databaseName (the schema the tables live in) for $hostName" }
        $url = "jdbc:mysql://${hostName}:${port}/${name}"
        $params = [string](Get-P 'jdbcParams' '')
        if ($params) { $url += '?' + $params.TrimStart('?') }
        return $url
    }
    $port = [int](Get-P 'port' 1521)
    $sid  = [string](Get-P 'sid' '')
    $svc  = [string](Get-P 'serviceName' '')
    if ($sid -and $svc) { throw "set EITHER sid OR serviceName, not both (sid='$sid', serviceName='$svc')" }
    if (-not $sid -and -not $svc) { throw "needs a sid or a serviceName for $hostName" }
    if ($sid) { return "jdbc:oracle:thin:@${hostName}:${port}:${sid}" }
    return "jdbc:oracle:thin:@//${hostName}:${port}/${svc}"
}

function Get-DbJdbcJar {
    # The driver jar of a section: `jdbcJar` (any engine - MySQL Connector/J
    # for a mysql section) first, then `oracleJdbcJar`, the historical key.
    param($Db)
    if (-not $Db) { return '' }
    foreach ($n in 'jdbcJar', 'oracleJdbcJar') {
        $p = $Db.PSObject.Properties[$n]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return ''
}

function Format-DbTarget {
    # "mysql WM_RO@host:3306/pcs_wm" - for console lines, never with a password.
    param($Db)
    if (-not $Db) { return '' }
    $type = 'oracle'; try { $type = Get-DbType $Db } catch { }
    $u = ''; $p = $Db.PSObject.Properties['user']; if ($p) { $u = [string]$p.Value }
    $url = ''; try { $url = Get-DbJdbcUrl -Section $Db } catch { $url = '(incomplete)' }
    return ('{0} {1}@{2}' -f $type, $u, ($url -replace '^jdbc:(oracle:thin:@(//)?|mysql://|sqlserver://)', '' -replace ';databaseName=', '/'))
}

function Resolve-HarnessConfigForQueue {
    <#
        The config as it applies to ONE queue. For each of config.database and
        config.loadDatabase, a `byQueue` entry whose name is the queue (exact,
        case-insensitive) and whose `host` is filled in is merged over the
        section - every non-underscore key of the entry replaces the
        section's; when the entry names a `type`, the other engine's
        addressing keys (sid / serviceName / databaseName) it does not name
        are blanked so an Oracle SID never leaks into a MySQL URL. An entry
        with a blank host is a template, not a configuration, and is
        ignored. Returns the ORIGINAL object when nothing applies, else a
        shallow copy whose overridden sections are copies too, stamped
        `_resolvedForQueue`. Callers that know the run's queue (Send-Payloads,
        Verify-Ids) call this once; everything downstream sees a plain section.
    #>
    param([Parameter(Mandatory = $true)]$Config, [string]$Queue)
    if (-not $Queue) { return $Config }
    $clone = $null
    $matchedName = $Queue   # stamped as the entry spells it, whatever case the caller used
    $matchedProfile = ''    # the profile the entry was reached through (routing.queueProfiles), if any
    foreach ($section in 'database', 'loadDatabase', 'statusApi') {
        $sp = $Config.PSObject.Properties[$section]
        if (-not $sp -or -not $sp.Value) { continue }
        $bq = $sp.Value.PSObject.Properties['byQueue']
        if (-not $bq -or -not $bq.Value) { continue }
        # The entry may be keyed by the queue's PROFILE (routing.queueProfiles,
        # 2026-10-13) or by the queue name; profile first.
        $entry = Find-QueueRuleEntry -Config $Config -Map $bq.Value -Queue $Queue
        if ($entry) {
            $ov = $entry.Value
            # configured = a host (a database) or a baseUrl (the status API); else a template
            $hp = $null
            if ($ov) {
                $hp = $ov.PSObject.Properties['host']
                if (-not ($hp -and "$($hp.Value)".Trim())) { $hp = $ov.PSObject.Properties['baseUrl'] }
            }
            if (-not ($hp -and "$($hp.Value)".Trim())) { $entry = $null }
        }
        if ($entry) {
            if ($null -eq $clone) { $clone = $Config.PSObject.Copy() }
            if ([string]$entry.Name -eq $Queue) { $matchedName = [string]$entry.Name }
            else { $matchedProfile = [string]$entry.Name }
            $sec = $sp.Value.PSObject.Copy()
            foreach ($prop in $ov.PSObject.Properties) {
                if ($prop.Name -like '_*') { continue }
                if ($sec.PSObject.Properties[$prop.Name]) { $sec.PSObject.Properties[$prop.Name].Value = $prop.Value }
                else { $sec | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value }
            }
            if ($ov.PSObject.Properties['type']) {
                foreach ($k in 'sid', 'serviceName', 'databaseName') {
                    if (-not $ov.PSObject.Properties[$k] -and $sec.PSObject.Properties[$k]) { $sec.PSObject.Properties[$k].Value = '' }
                }
            }
            $clone.PSObject.Properties[$section].Value = $sec
        }
    }
    if ($null -eq $clone) { return $Config }
    if ($matchedProfile -and $matchedName -eq $Queue) {
        # Reached through a profile: stamp the queue as routing.queueLabels spells it, whatever case the caller used.
        $rp = $Config.PSObject.Properties['routing']
        if ($rp -and $rp.Value -and $rp.Value.PSObject.Properties['queueLabels']) {
            foreach ($lq in $rp.Value.queueLabels.PSObject.Properties) { if ($lq.Name -notlike '_*' -and [string]$lq.Name -eq $Queue) { $matchedName = [string]$lq.Name } }
        }
    }
    $clone | Add-Member -NotePropertyName '_resolvedForQueue' -NotePropertyValue $matchedName -Force
    $clone | Add-Member -NotePropertyName '_resolvedProfile' -NotePropertyValue $matchedProfile -Force
    return $clone
}

function Get-QueueDbNotes {
    # One console line per section a queue overrides: "database: PCS.WM.I2.PAYLOAD -> mysql u@h:p/db (config.database.byQueue)";
    # an entry reached through a profile says so: "(config.loadDatabase.byQueue.AZURE_TMS - routing.queueProfiles)". Empty when none.
    param([Parameter(Mandatory = $true)]$Config, [string]$Queue)
    $r = Resolve-HarnessConfigForQueue -Config $Config -Queue $Queue
    if (-not $r.PSObject.Properties['_resolvedForQueue']) { return @() }
    $out = @()
    foreach ($section in 'database', 'loadDatabase', 'statusApi') {
        $before = $Config.PSObject.Properties[$section]; $after = $r.PSObject.Properties[$section]
        if ($before -and $after -and -not [object]::ReferenceEquals($before.Value, $after.Value)) {
            $target = ''
            if ($section -eq 'statusApi') { $bp = $after.Value.PSObject.Properties['baseUrl']; if ($bp) { $target = [string]$bp.Value } }
            else { $target = Format-DbTarget $after.Value }
            $via = ('config.{0}.byQueue' -f $section)
            $entry = Find-QueueRuleEntry -Config $Config -Map $before.Value.byQueue -Queue $Queue
            if ($entry -and [string]$entry.Name -ne $Queue) { $via = ('config.{0}.byQueue.{1} - routing.queueProfiles' -f $section, [string]$entry.Name) }
            $out += ('{0}: {1} -> {2} ({3})' -f $section, $Queue, $target, $via)
        }
    }
    return @($out)
}

function Test-QueueSectionOverride {
    # Does THIS section (database / loadDatabase / statusApi) change for the
    # queue? Verify-Ids groups its PCS-side ids by this for `database` and its
    # TMS-side ids by this for `loadDatabase`, so a queue whose load side
    # moved does not needlessly split the message-log check.
    param([Parameter(Mandatory = $true)]$Config, [string]$Queue, [Parameter(Mandatory = $true)][string]$Section)
    if (-not $Queue) { return $false }
    $r = Resolve-HarnessConfigForQueue -Config $Config -Queue $Queue
    if (-not $r.PSObject.Properties['_resolvedForQueue']) { return $false }
    $b = $Config.PSObject.Properties[$Section]; $a = $r.PSObject.Properties[$Section]
    if (-not $b -or -not $a) { return $false }
    return (-not [object]::ReferenceEquals($b.Value, $a.Value))
}

function Get-ManifestQueues {
    # The distinct queue names of a run's manifest rows, in first-seen order.
    param([object[]]$Rows = @())
    $seen = @{}; $out = @()
    foreach ($r in @($Rows)) { $q = [string](Get-RowValue $r 'Queue'); if ($q -and -not $seen.ContainsKey($q)) { $seen[$q] = $true; $out += $q } }
    return @($out)
}

function Get-OracleTableRef {
    param($Config)
    $db = $Config.database
    if ($db.schema) { return "$($db.schema).$($db.shipmentTable)" }
    return [string]$db.shipmentTable
}

function Get-LegacyIdPrefix {
    # COMM_DTL.MSG_ID stores the shipment number with a leading zero, so every
    # lookup value is prefix + the 8-digit id. Absent/blank in older configs,
    # in which case ids are used verbatim.
    param($Config)
    $db = $Config.database
    $p = $db.PSObject.Properties['legacyIdPrefix']
    if ($p -and $null -ne $p.Value) { return [string]$p.Value }
    return ''
}

function ConvertTo-LegacyLookupId {
    param($Config, [string]$Id)
    return ((Get-LegacyIdPrefix -Config $Config) + $Id)
}

function Get-OfflineIdSql {
    # Oracle caps IN lists at 1000 expressions - chunk at 900 and OR the groups.
    param($Config, [string[]]$Ids)
    $table  = Get-OracleTableRef -Config $Config
    $column = [string]$Config.database.legacyIdColumn
    $prefix = Get-LegacyIdPrefix -Config $Config
    $chunks = @()
    for ($i = 0; $i -lt $Ids.Count; $i += 900) {
        $end = [Math]::Min($i + 900, $Ids.Count) - 1
        $vals = @($Ids[$i..$end] | ForEach-Object { "'$prefix$_'" }) -join ', '
        $chunks += "$column IN ($vals)"
    }
    $where = $chunks -join "`n    OR "
    $sql = "SELECT $column FROM $table`nWHERE $where;"
    # Run log: offline queries are still queries - record what was emitted.
    Write-HarnessLog -Config $Config -Message ("DB QUERY (offline SQL emitted) table=$table column=$column idCount=$($Ids.Count) sql=" + (Get-LogTruncated -Config $Config -Text $sql))
    return $sql
}

function Test-DbCheckAvailable {
    # True when the JDBC path is fully wired: driver jar + DbCheck.class.
    param($Config, [string]$HarnessRoot)
    $jar = Get-DbJdbcJar $Config.database
    if (-not $jar) { return $false }
    if (-not (Test-Path $jar)) { return $false }
    $classDir = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path ([string]$Config.transportPaths.javaClassDir)
    return (Test-Path (Join-Path $classDir 'DbCheck.class'))
}

function Invoke-DbCheckJava {
    # Runs DbCheck against Oracle. Returns objects @{ Id; Found }.
    # The password travels via stdin, never the command line.
    param($Config, [string]$HarnessRoot, [string[]]$Ids, [string]$Password)
    $db = $Config.database
    $jar = Get-DbJdbcJar $db
    if (-not $jar -or -not (Test-Path $jar)) { throw "database.jdbcJar / oracleJdbcJar not found: '$jar'" }
    $javaExe = [string]$Config.transportPaths.javaExe
    if ($db.javaExe) { $javaExe = [string]$db.javaExe }   # ojdbc8+ needs Java 8+
    $classDir = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path ([string]$Config.transportPaths.javaClassDir)
    if (-not (Test-Path (Join-Path $classDir 'DbCheck.class'))) {
        throw "DbCheck.class missing from $classDir - run .\Install-DbCheck.ps1"
    }
    $url = Get-DbJdbcUrl -Section $db
    $cp  = @($jar, $classDir) -join [System.IO.Path]::PathSeparator
    $table  = Get-OracleTableRef -Config $Config
    $column = [string]$db.legacyIdColumn

    $prefix = Get-LegacyIdPrefix -Config $Config

    $results = @()
    # Chunk per PROCESS to stay well under command-line length limits;
    # DbCheck also chunks its IN lists at 900 internally.
    for ($i = 0; $i -lt $Ids.Count; $i += 800) {
        $end = [Math]::Min($i + 800, $Ids.Count) - 1
        # Query the PREFIXED form; report back the caller's bare 8-digit ids.
        $chunk = @($Ids[$i..$end] | ForEach-Object { "$prefix$_" })
        # Run log: every DB query. The password travels via stdin and is
        # deliberately absent from this line.
        Write-HarnessLog -Config $Config -Message ("DB QUERY url=$url user=$($db.user) table=$table column=$column idCount=$($chunk.Count) ids=" + (Get-LogTruncated -Config $Config -Text ($chunk -join ',')))
        $r = Invoke-NativeCommand -Exe $javaExe -StdIn $Password `
                -Arguments (@('-cp', $cp, 'DbCheck', $url, [string]$db.user, $table, $column) + $chunk)
        if ($r.ExitCode -ne 0) {
            Write-HarnessLog -Config $Config -Message ("DB QUERY FAIL exit=$($r.ExitCode) detail=" + (Get-LogTruncated -Config $Config -Text ($r.Output -join ' ')))
            throw "DbCheck failed (exit $($r.ExitCode)): $($r.Output -join ' ')"
        }
        $chunkFound = 0; $chunkMissing = 0
        foreach ($line in $r.Output) {
            $m = [regex]::Match($line, '^(FOUND|MISSING)\s+(\S+)')
            if ($m.Success) {
                $id = $m.Groups[2].Value
                if ($prefix -and $id.StartsWith($prefix)) { $id = $id.Substring($prefix.Length) }
                $isFound = ($m.Groups[1].Value -eq 'FOUND')
                if ($isFound) { $chunkFound++ } else { $chunkMissing++ }
                $results += [pscustomobject]@{ Id = $id; Found = $isFound }
            }
        }
        Write-HarnessLog -Config $Config -Message ("DB QUERY OK table=$table found=$chunkFound missing=$chunkMissing")
    }
    return $results
}

function Read-FoundIdsFromCsv {
    # Offline read-back: any 8-digit token in an exported CSV counts as a
    # found id. Tolerant of SQL Developer's various export shapes.
    # With a legacyIdPrefix in play the exported MSG_ID is the PREFIXED form
    # ('010450003'), which is 9 digits and would never match a bare 8-digit
    # pattern - so accept both and always return bare ids.
    param([string]$Path, [string]$Prefix = '')
    if (-not (Test-Path $Path)) { throw "results CSV not found: $Path" }
    $found = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        foreach ($m in [regex]::Matches($line, '\d+')) {
            $tok = $m.Value
            if ($tok.Length -eq 8) { $found[$tok] = $true; continue }
            if ($Prefix -and $tok.Length -eq ($Prefix.Length + 8) -and $tok.StartsWith($Prefix)) {
                $found[$tok.Substring($Prefix.Length)] = $true
            }
        }
    }
    return $found
}

# ---------------------------------------------------------------- run identity
function New-RunId {
    return ('run-' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
}

function Get-UtcTimestamp {
    # UTC ISO-8601, deliberately matching the Datadog CSV exports so
    # correlation is a join.
    return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Resolve-RunDir {
    # -RunDir wins; else -RunId under OutRoot; else the newest run under
    # OutRoot (with a notice, so an unattended script never guesses silently
    # without saying so).
    param([string]$OutRoot, [AllowEmptyString()][string]$RunId, [AllowEmptyString()][string]$RunDir)
    if ($RunDir) {
        if (-not (Test-Path $RunDir)) { throw "run directory not found: $RunDir" }
        return (Resolve-Path $RunDir).Path
    }
    if ($RunId) {
        $p = Join-Path $OutRoot $RunId
        if (-not (Test-Path $p)) { throw "run directory not found: $p" }
        return (Resolve-Path $p).Path
    }
    if (-not (Test-Path $OutRoot)) { throw "no runs found - $OutRoot does not exist" }
    $dirs = @(Get-ChildItem -Path $OutRoot -Directory | Sort-Object Name)
    if ($dirs.Count -eq 0) { throw "no runs found under $OutRoot" }
    $latest = $dirs[$dirs.Count - 1].FullName
    Write-Host "No -RunId given - using latest run: $latest" -ForegroundColor Yellow
    return $latest
}

# ---------------------------------------------------------------- id allocation
function Reserve-ShipmentIds {
    # Hands out COUNT 8-digit shipment ids. The single-use pool
    # (state/id-pool.txt, written by New-ShipmentIds.ps1) is consumed first;
    # the persisted watermark (state/next_id.txt) covers the rest. Both files
    # are updated BEFORE the ids are used - ids are burned at allocation time
    # and never recycled, even if the run then fails.
    param($Config, [string]$StateDir, [int]$Count,
          # A non-SSM family (2026-10-06) draws from ITS OWN band and
          # watermark file (config.families.<name>.idAllocation: start, max,
          # width, stateFile - WRS 8 digits starting with 2, WMS 6 digits),
          # never from the pool. Absent / SSM = the shipped behaviour.
          $Family)
    if ($Count -le 0) { return @() }
    if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }

    if ($Family -and -not $Family.IsDefault) {
        $wmPath = Join-Path $StateDir ([string]$Family.IdStateFile)
        $n = [int]$Family.IdStart
        if (Test-Path $wmPath) {
            $raw = "$(Get-Content -Path $wmPath -Raw)".Trim()
            if ($raw -match '^\d+$') { $n = [int]$raw }
            else { throw "watermark file $wmPath is corrupt or empty ('$raw') - fix or delete it" }
        }
        if (($n + $Count - 1) -gt [int]$Family.IdMax) {
            throw "id watermark for family $($Family.Name) would exceed its idAllocation.max ($($Family.IdMax))"
        }
        Set-Content -Path $wmPath -Value ($n + $Count) -Encoding ASCII   # burn first
        $fmt = '0' * [int]$Family.IdWidth
        $out = @()
        for ($i = 0; $i -lt $Count; $i++) { $out += ($n + $i).ToString($fmt) }
        return $out
    }

    $ids = @()
    $poolPath = Join-Path $StateDir 'id-pool.txt'
    if (Test-Path $poolPath) {
        $pool = @(Get-Content -Path $poolPath -ErrorAction SilentlyContinue |
                  ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '^\d{8}$' })
        # Pool ids must stay BELOW the watermark band [start, max] - a random
        # pool id inside the band could later be issued a second time by the
        # watermark. New-ShipmentIds draws below start; enforce it here too.
        $bandStart = [int]$Config.idAllocation.start
        $inBand = @($pool | Where-Object { [int]$_ -ge $bandStart })
        if ($inBand.Count -gt 0) {
            throw "id pool contains $($inBand.Count) id(s) at or above idAllocation.start ($bandStart), e.g. $($inBand[0]) - they could collide with watermark ids. Regenerate the pool with New-ShipmentIds.ps1."
        }
        if ($pool.Count -gt 0) {
            $take = [Math]::Min($Count, $pool.Count)
            $ids += @($pool[0..($take - 1)])
            if ($pool.Count -gt $take) {
                Set-Content -Path $poolPath -Value ($pool[$take..($pool.Count - 1)] -join [Environment]::NewLine) -Encoding ASCII
            } else {
                Set-Content -Path $poolPath -Value '' -Encoding ASCII
            }
        }
    }

    $need = $Count - $ids.Count
    if ($need -gt 0) {
        $wmPath = Join-Path $StateDir 'next_id.txt'
        $n = [int]$Config.idAllocation.start
        if (Test-Path $wmPath) {
            # Interpolation guards the zero-byte-file case: Get-Content -Raw
            # yields AutomationNull there, which even a [string] cast preserves.
            $raw = "$(Get-Content -Path $wmPath -Raw)".Trim()
            if ($raw -match '^\d+$') { $n = [int]$raw }
            else { throw "watermark file $wmPath is corrupt or empty ('$raw') - fix or delete it" }
        }
        if (($n + $need - 1) -gt [int]$Config.idAllocation.max) {
            throw "id watermark would exceed idAllocation.max ($($Config.idAllocation.max))"
        }
        Set-Content -Path $wmPath -Value ($n + $need) -Encoding ASCII   # burn first
        for ($i = 0; $i -lt $need; $i++) {
            $ids += ($n + $i).ToString('00000000')
        }
    }
    return $ids
}

# ---------------------------------------------------------------- run log
$HarnessRunLogColumns = @('TimestampUtc','RunId','ScenarioId','MsgType','Queue','LegacyShipNum','Status','MqMessageId','Error')

function ConvertTo-CsvField {
    param([AllowEmptyString()][AllowNull()][string]$Value)
    if ($null -eq $Value) { $Value = '' }
    if ($Value -match '[",\r\n]') { return '"' + $Value.Replace('"', '""') + '"' }
    return $Value
}

function Add-CsvRow {
    # Appends one row to a CSV, writing the header first if the file is new.
    # Every append is flushed before the next case starts, which is what makes
    # both -Resume and the report journal survive a mid-run crash.
    # UTF-8 without BOM.
    param([string]$Path, [string[]]$Columns, [hashtable]$Row)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    if (-not (Test-Path $Path)) {
        [System.IO.File]::AppendAllText($Path, (($Columns -join ',') + [Environment]::NewLine), $utf8)
    }
    $vals = @()
    foreach ($c in $Columns) {
        $v = ''
        if ($Row.ContainsKey($c)) { $v = [string]$Row[$c] }
        $vals += (ConvertTo-CsvField -Value $v)
    }
    [System.IO.File]::AppendAllText($Path, (($vals -join ',') + [Environment]::NewLine), $utf8)
}

function Add-RunLogEntry {
    # Appends one run-log row immediately (that is what makes -Resume possible
    # after a mid-run failure).
    param([string]$Path, [hashtable]$Row)
    Add-CsvRow -Path $Path -Columns $HarnessRunLogColumns -Row $Row
}

# status-results.csv, written per shipment by Send-Payloads and read by
# Publish-RunReport. Error holds the VERBATIM fault body - never shortened.
$HarnessStatusResultColumns = @('TimestampUtc', 'RunId', 'ScenarioId', 'TestCaseId', 'Status', 'QueueLabel',
                                'LegacyShipNum', 'SystemLoadId', 'RequiredStatus', 'StatusReached', 'Ok',
                                'ElapsedMs', 'Error',
                                # What TMS made of the load once it was at its status (2026-09-22):
                                # the carrier, the service it was rated to (SRVC_CD, the 'service
                                # id' the owner reads in TMS), NUM_STOP, and the shipment's legs
                                # (SHPM_T rows). Read, never judged; blank when not configured.
                                'CarrierCode', 'ServiceCode', 'Stops', 'Legs',
                                # 2026-09-30 (owner): what the case CHANGES, as TMS holds it - only
                                # the groups this scenario touches (alc flag, origin, destination
                                # per leg, pickup / delivery windows, commodity + service, weight),
                                # one cell, comma-separated. See config.loadDatabase.changeFacts.
                                'Changes')

# status-after-modify.csv, written per test case by Send-Payloads once the
# case's LAST MODIFY has gone out, read by Publish-RunReport. An OBSERVATION:
# StatusAfterModify is where the load ended up, Changed says whether that
# differs from the status the case had been pushed to. Ok means the read
# worked, not that the status held. Kept separate from status-results.csv so
# the push outcomes (which gate the MODIFY) stay exactly what they were.
$HarnessAfterModifyColumns = @('TimestampUtc', 'RunId', 'ScenarioId', 'TestCaseId', 'Status', 'QueueLabel',
                               'LegacyShipNum', 'LastMsgType', 'RequiredStatus', 'StatusAfterModify', 'Changed',
                               'Ok', 'ObservedMs', 'Polls', 'Error',
                               # Same four facts as status-results.csv, read after the MODIFYs:
                               # this is where 'the second leg was not created' shows as Legs=1.
                               'CarrierCode', 'ServiceCode', 'Stops', 'Legs',
                               # and the same "what changed" groups, read after the MODIFYs.
                               'Changes')

# The REGRESSION CSV the owner reviews (owner spec 2026-09-03): one file per
# run under reporting.regressionCsvDir, named by the date and time the ADD
# phase started, one row per test case. Written after the ADD phase (status
# after ADD, the status pushed, the status reached), then UPDATED IN PLACE
# after the MODIFY phase (status after MODIFY). PassFail is the owner's
# column - the harness never writes it and preserves whatever is typed there.
$HarnessRegressionCsvColumns = @('TestCase', 'TestName', 'ShipmentId', 'LoadId', 'StatusAfterAdd', 'StatusChange',
                                 'StatusAfterChange',
                                 # 2026-09-22: the carrier and service TMS rated the load to, and its
                                 # legs (SHPM_T rows, one per destination), read after the push and
                                 # again after the MODIFYs - the owner's "which service id" and "was
                                 # the second leg created" questions, answered from the database.
                                 'CarrierAfterAdd', 'ServiceAfterAdd', 'LegsAfterAdd',
                                 # 2026-09-30 (owner): "so we know in non alc test case alc will
                                 # change from N to Y, origin the origin will change ..." - the
                                 # fields this case changes, read from TMS after the push and
                                 # again after the MODIFYs, one cell each, only the groups the
                                 # scenario touches (config.loadDatabase.changeFacts).
                                 'ChangesAfterAdd',
                                 'StatusAfterModify', 'CarrierAfterModify', 'ServiceAfterModify', 'LegsAfterModify',
                                 'ChangesAfterModify',
                                 'PassFail', 'Notes')

function Write-CsvFile {
    # Rewrites a whole CSV (header + rows) in one go, UTF-8 no BOM, same
    # quoting as Add-CsvRow. Rows are hashtables or objects; missing columns
    # write blank. Builds to .tmp then moves, so a crash leaves the old file.
    param([string]$Path, [string[]]$Columns, [object[]]$Rows)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(($Columns -join ','))
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $vals = @()
        foreach ($c in $Columns) {
            $v = ''
            if ($r -is [hashtable]) { if ($r.ContainsKey($c)) { $v = [string]$r[$c] } }
            else { $v = Get-RowValue $r $c }
            $vals += (ConvertTo-CsvField -Value $v)
        }
        $lines.Add(($vals -join ','))
    }
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, (($lines -join [Environment]::NewLine) + [Environment]::NewLine), $utf8)
    if (Test-Path $Path) { Remove-Item -Path $Path -Force }
    Move-Item -Path $tmp -Destination $Path -Force
}

# ---------------------------------------------------------------- manual steps at the gate
function Get-ManualSteps {
    <#
        The steps the OPERATOR must do by hand after the status pushes and
        before the MODIFYs - config.manualSteps.afterStatusPush (owner,
        2026-09-30: the PDRY rows need the carrier set to SCDS and the
        service id to P-DRY in TMS once the operational status is in). Each
        entry has a wildcard `match` (tried against the scenario id and the
        test name) and a `step`. Returns one record per step that at least one
        of $Cases matches, with those cases; $Cases carry ScenarioId, Name,
        TestCaseId, LegacyShipNum, SystemLoadId. Empty when nothing is
        configured or nothing matches - the common run.
    #>
    param([Parameter(Mandatory = $true)]$Config, [object[]]$Cases = @(),
          # WHICH gate (2026-10-30): 'beforeStatusPush' - the stop after the
          # setup messages, while the loads are still PLANNED (owner: "pdry
          # changes can only be done in planned status and hence we need to
          # wait after setup messages") - or 'afterStatusPush', the gate
          # before Send MODIFY. Blank = every stage, for "does this case
          # need a manual step at all" questions (Test-PerformanceEligible).
          [string]$Stage = '',
          # Match on the name alone, whatever `service` an entry names - for
          # "could this ROW ever need a manual step" (Test-PerformanceEligible,
          # where no ADD record exists yet to read the token from).
          [switch]$IgnoreService)
    $out = @()
    $ms = $Config.PSObject.Properties['manualSteps']
    if (-not ($ms -and $ms.Value)) { return @() }
    $stages = @($HarnessManualStepStages)
    if ("$Stage".Trim() -ne '') {
        if ($HarnessManualStepStages -notcontains $Stage) { throw "Get-ManualSteps -Stage must be one of $($HarnessManualStepStages -join ', ') - got '$Stage'" }
        $stages = @($Stage)
    }
    foreach ($st in $stages) {
        if (-not $ms.Value.PSObject.Properties[$st]) { continue }
        foreach ($entry in @($ms.Value.$st)) {
            if ($null -eq $entry) { continue }
            $pat = (Get-RowValue $entry 'match').Trim()
            $step = (Get-RowValue $entry 'step').Trim()
            if (-not $pat -or -not $step) { continue }
            # An entry may also name the SERVICE the case's ADD record carries
            # (owner, 2026-10-30: MATU / P-REEFER / 1LARP for the reefer PDRY
            # rows, SCDS / P-DRY / 1BVDP for the dry ones, UP / R-DRY / SLDR
            # for RDRY): a wildcard over the record's service token (bytes
            # 221-230, Get-RecordServiceToken - the case's Service). A case
            # whose token is unknown never matches such an entry.
            $svc = (Get-RowValue $entry 'service').Trim()
            $hits = @()
            foreach ($c in @($Cases)) {
                if ($null -eq $c) { continue }
                if (-not ((Get-RowValue $c 'ScenarioId') -like $pat -or (Get-RowValue $c 'Name') -like $pat)) { continue }
                if ($svc -and -not $IgnoreService) {
                    $cs = (Get-RowValue $c 'Service').Trim()
                    if (-not $cs -or -not ($cs -like $svc)) { continue }
                }
                $hits += $c
            }
            if ($hits.Count -gt 0) { $out += [pscustomobject]@{ Match = $pat; Service = $svc; Step = $step; Cases = @($hits); Stage = $st } }
        }
    }
    return @($out)
}
# The two gates a manual step can sit at, in run order. The keys of
# config.manualSteps; a Get-ManualSteps record names its own in Stage.
$HarnessManualStepStages = @('beforeStatusPush', 'afterStatusPush')

function Format-ManualStepBanner {
    <#
        The gate banner for Get-ManualSteps' result, as lines: a framed,
        upper-case block naming each step and every case it applies to (test
        case, shipment id, load id). Plain text, so it reads the same in the
        console (Send-Payloads colours it) and in the UI's log pane.
    #>
    param([object[]]$Steps = @(),
          # The heading. Blank = chosen from the steps' Stage: the pre-push
          # stop's steps are headed BEFORE THE STATUS PUSH, the gate's BEFORE
          # SEND MODIFY (steps without a Stage read as the gate's).
          [string]$Title = '')
    if (@($Steps).Count -eq 0) { return @() }
    $bar = '!' * 78
    if (-not $Title) {
        $Title = '!!  MANUAL STEP BEFORE SEND MODIFY - DO THIS IN TMS NOW, THEN CONTINUE'
        $stagesSeen = @($Steps | ForEach-Object { if ($_.PSObject.Properties['Stage']) { [string]$_.Stage } } | Where-Object { $_ } | Sort-Object -Unique)
        if ($stagesSeen.Count -gt 0 -and @($stagesSeen | Where-Object { $_ -ne 'beforeStatusPush' }).Count -eq 0) {
            $Title = '!!  MANUAL STEP BEFORE THE STATUS PUSH - DO THIS IN TMS NOW (THE LOADS ARE PLANNED), THEN CONTINUE'
        }
    }
    $lines = @($bar, $Title, $bar)
    foreach ($st in @($Steps)) {
        $lines += ('!!  ' + ([string]$st.Step).ToUpperInvariant())
        foreach ($c in @($st.Cases)) {
            $load = (Get-RowValue $c 'SystemLoadId'); if (-not $load) { $load = '?' }
            $svcNote = ''
            $cs = (Get-RowValue $c 'Service').Trim()
            if ($cs) { $svcNote = "  (record service $cs)" }
            $lines += ('!!    {0,-40} ship {1}  load {2}{3}' -f (Get-RowValue $c 'TestCaseId'), (Get-RowValue $c 'LegacyShipNum'), $load, $svcNote)
        }
    }
    $lines += $bar
    return @($lines)
}

function Get-RecordServiceToken {
    <#
        The SERVICE the ADD record names - 'P-DRY', 'P-REEFER', 'R-DRY',
        'T-DRY' ... - the 10 bytes at 221-230 (1-based, like fieldmap.csv;
        2026-09-24: 216-220 is the equipment type, 221-230 the service code,
        both landing verbatim in LD_LEG_T). config.manualSteps.recordService
        { offset, length } may move it; the fieldmap's COMMODITY_CODE /
        SHIP_MODE_2 / COMMODITY_TEXT are pieces of these two tokens, so the
        token is read whole here rather than rebuilt from them. '' when the
        payload has no <Data> record (a WMS message) or is too short - never
        a throw, this only picks a manual step.
    #>
    param([Parameter(Mandatory = $true)][string]$PayloadText, $Config)
    $offset = 221; $length = 10
    if ($Config) {
        $ms = $Config.PSObject.Properties['manualSteps']
        if ($ms -and $ms.Value -and $ms.Value.PSObject.Properties['recordService'] -and $ms.Value.recordService) {
            $rs = $ms.Value.recordService
            if ($rs.PSObject.Properties['offset']) { $offset = [int]$rs.offset }
            if ($rs.PSObject.Properties['length']) { $length = [int]$rs.length }
        }
    }
    try {
        $rec = Get-PayloadRecord -PayloadText $PayloadText
        if ($offset -lt 1 -or $length -lt 1 -or $rec.Length -lt ($offset - 1 + $length)) { return '' }
        return $rec.Substring($offset - 1, $length).Trim()
    } catch { return '' }
}

function Get-ManualStepCases {
    <#
        The case records Get-ManualSteps matches on, built from a run's ADD
        manifest rows: ScenarioId, Name, TestCaseId, LegacyShipNum,
        SystemLoadId (from $LoadIds when known - status-results.csv or the
        pre-push check list), Status, QueueLabel, and Service - the service
        token of the case's ADD record, read from its payload file under
        $RunDir, so an entry with a `service` pattern can tell a reefer PDRY
        load from a dry one. Shared by Send-Payloads (both stops) and the
        UI, so the two never disagree about who gets which step.
    #>
    param([object[]]$Rows = @(), [string]$RunDir = '', $Config, [hashtable]$LoadIds = @{})
    $cases = @()
    foreach ($row in @($Rows)) {
        if ($null -eq $row) { continue }
        $required = (Get-RowValue $row 'Status')
        $tcId = (Get-RowValue $row 'TestCaseId')
        if (-not $tcId) { $tcId = Get-TestCaseId -ScenarioId ([string]$row.ScenarioId) -Status $required }
        $ship = [string](Get-RowValue $row 'LegacyShipNum')
        $load = ''; if ($LoadIds -and $LoadIds.ContainsKey($ship)) { $load = [string]$LoadIds[$ship] }
        $svc = ''
        $file = (Get-RowValue $row 'File')
        if ($file -and $RunDir) {
            $p = Join-Path $RunDir $file
            if (Test-Path $p) { try { $svc = Get-RecordServiceToken -PayloadText ([System.IO.File]::ReadAllText($p)) -Config $Config } catch { $svc = '' } }
        }
        $cases += [pscustomobject]@{ ScenarioId = [string](Get-RowValue $row 'ScenarioId'); Name = (Get-RowValue $row 'Name'); TestCaseId = $tcId
                                     LegacyShipNum = $ship; SystemLoadId = $load; Status = $required; QueueLabel = (Get-RowValue $row 'QueueLabel')
                                     Service = $svc; File = [string]$file }
    }
    return @($cases)
}

# ---------------------------------------------------------------- the stop before the status push (owner, 2026-10-30)
# A REGRESSION run that sent setup messages (the two-stop DD rows) or holds a
# case with a manual step BEFORE the push (the PDRY rows: carrier SCDS /
# service P-DRY can only be set while the load is PLANNED) STOPS after the
# setup round, before any status is touched, and waits for the owner: "after
# setup modify messages stop and then after changing operational status wait
# for the user to say go ahead". Send-Payloads writes check-before-push.csv
# (one row per case: ship id, load id, the status TMS holds, stops, legs) and
# ends; the owner checks, then the push stage is `-MsgTypes ADD -Resume`,
# which finishes whatever is left of the settle wait (counted from the last
# setup message, so the checking time counts) and pushes. The file is removed
# when the pushes start, so "it exists" means "the push is still owed" - the
# UI's first gate. A single test never stops (owner's choice); a run with
# neither setup messages nor a pre-push manual step goes straight to the push
# as before. config.prePushCheck.enabled false switches the stop off.
$HarnessPrePushCheckColumns = @('TimestampUtc', 'RunId', 'ScenarioId', 'TestCaseId', 'Status', 'QueueLabel',
                                'LegacyShipNum', 'SystemLoadId', 'StatusNow', 'Stops', 'Legs', 'SetupSent',
                                'ManualStep', 'Note')

function Get-PrePushCheckPath {
    # Where a run's check list lives; its presence = the push is owed.
    param([Parameter(Mandatory = $true)][string]$RunDir)
    return (Join-Path $RunDir 'check-before-push.csv')
}

function Test-PrePushCheckWanted {
    <#
        Does this run stop before the status push? Yes when it is a REGRESSION
        run (more than one test case) AND there is something for the owner to
        check: a setup message went out (the second stop of a DD row - TMS
        drops the load to OPEN, run-20261030-164849) or a case has a manual
        step at the beforeStatusPush stage. Never for a single test (owner:
        "in regression testing"), never when config.prePushCheck.enabled is
        false. Pure: the caller says what the run holds.
    #>
    param([Parameter(Mandatory = $true)]$Config, [bool]$IsSingleTest = $false,
          [bool]$HasSetupMessages = $false, [bool]$HasManualSteps = $false)
    $pp = $Config.PSObject.Properties['prePushCheck']
    if ($pp -and $pp.Value -and $pp.Value.PSObject.Properties['enabled'] -and -not [bool]$pp.Value.enabled) { return $false }
    if ($IsSingleTest) { return $false }
    return [bool]($HasSetupMessages -or $HasManualSteps)
}

function Get-RemainingSettleSeconds {
    <#
        How much of a $SettleSeconds wait is still owed when the thing being
        waited for happened at $LastSentUtc: the full wait when that was just
        now, nothing when it is already $SettleSeconds in the past. The
        owner's checking time at the pre-push stop counts toward the settle
        (2026-10-30: "stop at once, finish the wait after go-ahead").
    #>
    param([Parameter(Mandatory = $true)][int]$SettleSeconds, [datetime]$LastSentUtc, [datetime]$NowUtc = [datetime]::MinValue)
    if ($SettleSeconds -le 0) { return 0 }
    if ($LastSentUtc -eq [datetime]::MinValue) { return $SettleSeconds }
    if ($NowUtc -eq [datetime]::MinValue) { $NowUtc = (Get-Date).ToUniversalTime() }
    $elapsed = ($NowUtc - $LastSentUtc).TotalSeconds
    if ($elapsed -lt 0) { return $SettleSeconds }
    $left = [int][Math]::Ceiling($SettleSeconds - $elapsed)
    if ($left -lt 0) { return 0 }
    return $left
}

function Get-LastSentUtcFromRunlog {
    <#
        The latest TimestampUtc among the runlog rows (Status OK) whose
        ScenarioId|MsgType|Queue|LegacyShipNum key is in $Keys - when the
        last ADD or setup message of a run went out, read back by the push
        stage that runs in a fresh process after the stop. [datetime]::MinValue
        when none matches (nothing to count from = the full wait).
    #>
    param([object[]]$RunlogRows = @(), [hashtable]$Keys = @{})
    $last = [datetime]::MinValue
    foreach ($r in @($RunlogRows)) {
        if ($null -eq $r) { continue }
        if ([string]$r.Status -ne 'OK') { continue }
        $k = ('{0}|{1}|{2}|{3}' -f $r.ScenarioId, $r.MsgType, $r.Queue, $r.LegacyShipNum)
        if (-not $Keys.ContainsKey($k)) { continue }
        $t = [datetime]::MinValue
        try { $t = [datetime]::Parse([string]$r.TimestampUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal) } catch { continue }
        if ($t -gt $last) { $last = $t }
    }
    return $last
}

function Format-PrePushCheckLines {
    <#
        The check list as console / log lines: one per case (test case, ship
        id, load id, the status TMS holds now, stops / legs, whether a setup
        message went out, the manual step if any), then the counts by status.
        Plain text, shared by Send-Payloads and the UI's log pane.
    #>
    param([object[]]$Rows = @())
    $lines = @()
    foreach ($r in @($Rows)) {
        if ($null -eq $r) { continue }
        $load = (Get-RowValue $r 'SystemLoadId'); if (-not $load) { $load = '?' }
        $extra = @()
        if ((Get-RowValue $r 'SetupSent') -eq 'True') { $extra += 'setup sent' }
        $sl = ''
        if ((Get-RowValue $r 'Stops') -ne '' -or (Get-RowValue $r 'Legs') -ne '') { $sl = ('stops {0} legs {1}' -f (Get-RowValue $r 'Stops'), (Get-RowValue $r 'Legs')) }
        if ($sl) { $extra += $sl }
        $man = (Get-RowValue $r 'ManualStep')
        if ($man) { $extra += ('MANUAL: ' + $man) }
        $note = (Get-RowValue $r 'Note')
        if ($note) { $extra += $note }
        $lines += ('  {0,-46} ship {1}  load {2,-9} now {3,-16} wants {4,-16} {5}' -f (Get-RowValue $r 'TestCaseId'), (Get-RowValue $r 'LegacyShipNum'), $load, (Get-RowValue $r 'StatusNow'), (Get-RowValue $r 'Status'), ($extra -join '; ')).TrimEnd()
    }
    $byStatus = @{}
    foreach ($r in @($Rows)) { if ($null -eq $r) { continue }; $s = (Get-RowValue $r 'StatusNow'); if (-not $s) { $s = '?' }; if (-not $byStatus.ContainsKey($s)) { $byStatus[$s] = 0 }; $byStatus[$s]++ }
    if ($byStatus.Count -gt 0) {
        $lines += ('  now: ' + ((@($byStatus.Keys | Sort-Object) | ForEach-Object { '{0} at {1}' -f $byStatus[$_], $_ }) -join ', '))
    }
    return @($lines)
}

function Get-StatusApiSetupCaseRules {
    <#
        How a case that sent a SETUP message (a two-stop DD row) is pushed
        (owner, 2026-10-30: "DD setups are gonna lead to it being in open so
        change to planned first and then tender or tender accept and keep
        carrier code as wenl"): config.statusApi.setupCases -
          replanFromOpen      a load FOUND at OPEN before its push is walked
                              up from OPEN (setLoadToPlanned first) instead
                              of being refused as off the ladder; only where
                              the queue's status API has that operation
          fallbackCarrierCode the carrier to accept with when the re-planned
                              load has none (Set-ShipmentStatus
                              -FallbackCarrierCode); blank = none
        Read from the RESOLVED config (the run's queue merged in), so a queue
        may carry its own under statusApi.byQueue. Defaults: off, none.
    #>
    param([Parameter(Mandatory = $true)]$Config)
    $out = [pscustomobject]@{ ReplanFromOpen = $false; FallbackCarrierCode = '' }
    $sa = $Config.PSObject.Properties['statusApi']
    if (-not ($sa -and $sa.Value -and $sa.Value.PSObject.Properties['setupCases'] -and $sa.Value.setupCases)) { return $out }
    $sc = $sa.Value.setupCases
    if ($sc.PSObject.Properties['replanFromOpen']) { $out.ReplanFromOpen = [bool]$sc.replanFromOpen }
    if ($sc.PSObject.Properties['fallbackCarrierCode']) { $out.FallbackCarrierCode = ([string]$sc.fallbackCarrierCode).Trim() }
    return $out
}

function Update-RegressionCsv {
    <#
        Merge $Rows (hashtables keyed by TestCase) into the regression CSV at
        $Path. An existing row keeps every column the harness is not updating
        - PassFail above all, since the owner types it in between the two
        phases - and only the non-blank values in the incoming row are
        applied. A TestCase not yet in the file is appended. Creates the file
        (and its folder) when absent.
    #>
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][object[]]$Rows)
    $cols = $HarnessRegressionCsvColumns
    $folder = Split-Path $Path -Parent
    if ($folder -and -not (Test-Path $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }

    $existing = New-Object System.Collections.Generic.List[hashtable]
    $index = @{}
    if (Test-Path $Path) {
        foreach ($r in @(Import-Csv -Path $Path)) {
            $h = @{}
            foreach ($c in $cols) { $h[$c] = (Get-RowValue $r $c) }
            # Keep any column the owner added by hand too.
            foreach ($p in $r.PSObject.Properties) { if (-not $h.ContainsKey($p.Name)) { $h[$p.Name] = [string]$p.Value } }
            $existing.Add($h)
            $index[[string]$h['TestCase']] = $existing.Count - 1
        }
    }
    $allCols = @($cols)
    if ($existing.Count -gt 0) {
        foreach ($k in $existing[0].Keys) { if ($allCols -notcontains $k) { $allCols += $k } }
    }
    foreach ($incoming in @($Rows)) {
        if ($null -eq $incoming) { continue }
        $tc = [string]$incoming['TestCase']
        if (-not $tc) { continue }
        if ($index.ContainsKey($tc)) {
            $h = $existing[$index[$tc]]
            foreach ($k in $incoming.Keys) {
                if ($k -eq 'PassFail') { continue }                       # never overwrite the owner's verdict
                if ("$($incoming[$k])" -ne '') { $h[$k] = [string]$incoming[$k] }
            }
        } else {
            $h = @{}
            foreach ($c in $allCols) { $h[$c] = '' }
            foreach ($k in $incoming.Keys) { $h[$k] = [string]$incoming[$k] }
            $existing.Add($h)
            $index[$tc] = $existing.Count - 1
        }
    }
    Write-CsvFile -Path $Path -Columns $allCols -Rows @($existing.ToArray())
    return $Path
}

function Get-LoadDbShipmentPresence {
    <#
        Which of these 8-digit shipment numbers already exist on the TMS side?
        One read-only query per 900 ids against SHPM_T, binding the templated
        key (S<8 digits>_1_1) for each. Returns a hashtable id -> $true/$false.
        Used by Verify-Ids PreFlight: an id the harness is about to ADD must
        not already be a shipment in TMS, or the ADD would be a silent MODIFY.
    #>
    param(
        [Parameter(Mandatory = $true)] $Settings,
        [Parameter(Mandatory = $true)][string[]] $ShipmentNumbers,
        [string] $Password = '',
        $Config,
        [string] $HarnessRoot = '',
        [scriptblock] $Invoker
    )
    $present = @{}
    $ids = @($ShipmentNumbers | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' } | Sort-Object -Unique)
    foreach ($id in $ids) { $present[$id] = $false }
    if ($ids.Count -eq 0) { return $present }
    $keyToId = @{}
    for ($i = 0; $i -lt $ids.Count; $i += 900) {
        $end = [Math]::Min($i + 900, $ids.Count) - 1
        $chunk = @($ids[$i..$end])
        $keys = @()
        foreach ($id in $chunk) { $k = ConvertTo-LoadDbShipmentKey -Settings $Settings -ShipmentNumber $id; $keys += $k; $keyToId[$k] = $id }
        $marks = @($keys | ForEach-Object { '?' }) -join ', '
        $sql = "SELECT SHPM_NUM FROM SHPM_T WHERE SHPM_NUM IN ($marks)"
        $res = Invoke-DbQuery -Settings $Settings -Sql $sql -Binds $keys -Password $Password -Config $Config -HarnessRoot $HarnessRoot -Invoker $Invoker
        foreach ($row in $res.Rows) {
            $k = [string](Get-RowValue $row 'SHPM_NUM')
            if ($keyToId.ContainsKey($k)) { $present[$keyToId[$k]] = $true }
        }
    }
    return $present
}

function Get-RegressionCsvPath {
    <#
        The regression CSV for a run: the path recorded in the run directory
        if a phase already created one, else a new dated name under
        reporting.regressionCsvDir (default 'results'), recorded for the next
        phase. Local time on purpose - the owner reads the folder.
    #>
    param($Config, [string]$HarnessRoot, [string]$RunDir, [switch]$CreateIfMissing)
    $pointer = Join-Path $RunDir 'regression-csv.path'
    if (Test-Path $pointer) {
        $p = "$([System.IO.File]::ReadAllText($pointer))".Trim()
        if ($p) { return $p }
    }
    if (-not $CreateIfMissing) { return '' }
    $dirName = 'results'
    $rep = $Config.PSObject.Properties['reporting']
    if ($rep -and $rep.Value -and $rep.Value.PSObject.Properties['regressionCsvDir'] -and $rep.Value.regressionCsvDir) {
        $dirName = [string]$rep.Value.regressionCsvDir
    }
    $folder = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $dirName
    if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Force -Path $folder | Out-Null }
    $name = [datetime]::Now.ToString('yyyyMMdd-HHmmss') + '.csv'
    $path = Join-Path $folder $name
    $n = 1
    while (Test-Path $path) { $n++; $path = Join-Path $folder ([datetime]::Now.ToString('yyyyMMdd-HHmmss') + "-$n.csv") }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($pointer, $path, $utf8)
    return $path
}

# ---------------------------------------------------------------- CSV helpers
function Get-RowValue {
    # Optional-column access that survives Set-StrictMode: a scenarios.csv
    # without (say) modify2_fields simply reads as ''.
    param($Row, [string]$Name)
    $p = $Row.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { return [string]$p.Value }
    return ''
}

function Get-DbPasswordInteractive {
    # Prompt once per process; -DbPassword params bypass this for automation.
    param([string]$User)
    $sec = Read-Host "Oracle password for $User (Enter for blank)" -AsSecureString
    $b   = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($b)
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
    if ($null -eq $plain) { $plain = '' }
    return $plain
}

function Get-CredManPassword {
    # Windows Credential Manager lookup (a GENERIC credential, the kind
    # created by: cmdkey /generic:<target> /user:<user> /pass). Returns $null
    # when the credential is absent or the API is unavailable (e.g. the Mac
    # dev box) - callers fall through to the next source. Pure P/Invoke: the
    # AVD allows no external modules. The secret stays in memory only.
    param([string]$Target)
    if (-not $Target) { return $null }
    try {
        if (-not ('HarnessCredMan' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class HarnessCredMan
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CREDENTIAL
    {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredReadW(string target, uint type, uint flags, out IntPtr credPtr);

    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr cred);

    public static string GetPassword(string target)
    {
        IntPtr p;
        if (!CredReadW(target, 1 /* CRED_TYPE_GENERIC */, 0, out p)) { return null; }
        try
        {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            if (c.CredentialBlob == IntPtr.Zero || c.CredentialBlobSize == 0) { return null; }
            // cmdkey stores the secret as UTF-16LE.
            return Marshal.PtrToStringUni(c.CredentialBlob, (int)(c.CredentialBlobSize / 2));
        }
        finally { CredFree(p); }
    }
}
'@
        }
        return [HarnessCredMan]::GetPassword($Target)
    } catch {
        return $null
    }
}

function Get-DbPassword {
    # THE password resolution chain, in this order:
    #   1. TMS_DB_PASSWORD environment variable
    #   2. Windows Credential Manager (generic credential named by
    #      database.credentialTarget, default 'TMS_DB')
    #   3. Interactive prompt, cached in memory for this process only
    # The password is never written to disk and never logged. Explicit
    # -DbPassword parameters bypass this entirely (call sites check first).
    # Since 2026-09-30 a byQueue override may name its own credentialTarget
    # (the WM queue's MySQL login): the environment variable is then
    # <credentialTarget>_PASSWORD (TMS_DB -> TMS_DB_PASSWORD, as ever) and
    # the in-memory prompt cache is per target, so two logins in one
    # process are never confused.
    param($Config)
    $target = 'TMS_DB'
    if ($Config) {
        $p = $Config.database.PSObject.Properties['credentialTarget']
        if ($p -and $p.Value) { $target = [string]$p.Value }
    }
    $envPw = [Environment]::GetEnvironmentVariable("${target}_PASSWORD")
    if ($envPw) { return $envPw }
    $credPw = Get-CredManPassword -Target $target
    if ($credPw) { return $credPw }
    if ($null -eq $script:HarnessDbPasswords) { $script:HarnessDbPasswords = @{} }
    if (-not $script:HarnessDbPasswords.ContainsKey($target)) {
        $who = ''; if ($Config) { $who = [string]$Config.database.user }
        $script:HarnessDbPasswords[$target] = Get-DbPasswordInteractive -User ("$who ($target, $(Format-DbTarget $Config.database))")
    }
    return $script:HarnessDbPasswords[$target]
}

# ---------------------------------------------------------------- load database (TMS)
# config.database is the PCS integration database (ORAT): the COMM_* message
# log, reached as PCS_RO. It has never held the load data. config.loadDatabase
# is the TMS database - a DIFFERENT Oracle instance - where LD_LEG_ID
# (SystemLoadID), CUR_OPTLSTAT_ID (operational status) and the carrier live.
# Everything below is about that second connection. It is read through
# java/DbQuery.java, which returns VALUES (DbCheck only answers FOUND/MISSING).

function Get-LoadDbSettings {
    <#
        Reads and validates config.<Section> (default 'loadDatabase'). Returns
        $null when the section is absent or its host is blank - "not
        configured" is a legitimate state that callers turn into UNVERIFIED,
        never an error. A section that IS filled in but inconsistent throws.

        SID versus service name: the TMS instance is addressed by SID
        (ABIQATM), and JDBC thin spells that differently from a service name:
            SID          jdbc:oracle:thin:@host:port:SID
            service      jdbc:oracle:thin:@//host:port/service
        Exactly one of the two must be set.

        The driver jar and JRE default to the PCS database's - same ojdbc,
        same SQL Developer Java - so they need naming only when they differ.

        Object and column names end up in SQL TEXT (a bind cannot name a
        column), so they are checked to look like plain Oracle identifiers.
        The three queries are built from them, or overridden verbatim through
        config.<Section>.queries when the join turns out to need more than one
        object. Each takes exactly one '?' bind.
    #>
    param($Config, [string]$Section = 'loadDatabase')
    if (-not $Config) { return $null }
    $p = $Config.PSObject.Properties[$Section]
    if (-not $p -or -not $p.Value) { return $null }
    $s = $p.Value

    function Get-LdProp { param($Obj, [string]$Name, $Default)
        if (-not $Obj) { return $Default }
        $pp = $Obj.PSObject.Properties[$Name]
        if ($pp -and $null -ne $pp.Value -and "$($pp.Value)" -ne '') { return $pp.Value }
        return $Default
    }

    $hostName = [string](Get-LdProp $s 'host' '')
    if (-not $hostName) { return $null }
    $type = Get-DbType $s
    $port = [int](Get-LdProp $s 'port' $(if ($type -eq 'mysql') { 3306 } elseif ($type -eq 'sqlserver') { 1433 } else { 1521 }))
    $dbName = [string](Get-LdProp $s 'databaseName' '')
    $sid  = [string](Get-LdProp $s 'sid' '')
    $svc  = [string](Get-LdProp $s 'serviceName' '')
    $user = [string](Get-LdProp $s 'user' '')
    if (-not $user) { throw "config.$Section.user is empty" }
    # oracle by SID or service, mysql by databaseName (Get-DbJdbcUrl, 2026-09-30)
    try { $url = Get-DbJdbcUrl -Section $s } catch { throw "config.${Section}: $($_.Exception.Message)" }

    $jar     = Get-DbJdbcJar $s
    $javaExe = [string](Get-LdProp $s 'javaExe' '')
    $pcs = $Config.PSObject.Properties['database']
    if ($pcs -and $pcs.Value) {
        # the PCS section's driver only fits the same engine
        if (-not $jar -and (Get-DbType $pcs.Value) -eq $type) { $jar = Get-DbJdbcJar $pcs.Value }
        if (-not $javaExe) { $javaExe = [string](Get-LdProp $pcs.Value 'javaExe' '') }
    }
    $tp = $Config.PSObject.Properties['transportPaths']
    if (-not $javaExe -and $tp -and $tp.Value) { $javaExe = [string](Get-LdProp $tp.Value 'javaExe' '') }

    $obj     = [string](Get-LdProp $s 'loadObject' '')
    $shipCol = [string](Get-LdProp $s 'shipmentColumn' '')
    $fmt     = [string](Get-LdProp $s 'shipmentKeyFormat' '{SHIPMENT_ID}')
    if ($fmt -notmatch '\{SHIPMENT_ID\}') { throw "config.$Section.shipmentKeyFormat must contain {SHIPMENT_ID} - got '$fmt'" }
    $loadCol = [string](Get-LdProp $s 'loadIdColumn' 'LD_LEG_ID')
    $statCol = [string](Get-LdProp $s 'statusColumn' 'CUR_OPTLSTAT_ID')
    $carrCol = [string](Get-LdProp $s 'carrierColumn' '')

    $ident = '^[A-Za-z][A-Za-z0-9_$#]*$'
    $objIdent = '^[A-Za-z][A-Za-z0-9_$#]*(\.[A-Za-z][A-Za-z0-9_$#]*)?$'
    if ($obj -and $obj -notmatch $objIdent) { throw "config.$Section.loadObject '$obj' is not a plain OWNER.TABLE identifier" }
    foreach ($pair in @(@('shipmentColumn', $shipCol), @('loadIdColumn', $loadCol), @('statusColumn', $statCol), @('carrierColumn', $carrCol))) {
        if ($pair[1] -and $pair[1] -notmatch $ident) { throw "config.$Section.$($pair[0]) '$($pair[1])' is not a plain Oracle column identifier" }
    }

    $q = Get-LdProp $s 'queries' $null
    $loadIdSql  = [string](Get-LdProp $q 'loadIdSql' '')
    $statusSql  = [string](Get-LdProp $q 'statusSql' '')
    $carrierSql = [string](Get-LdProp $q 'carrierSql' '')
    if (-not $loadIdSql  -and $obj -and $shipCol) { $loadIdSql  = "SELECT $loadCol FROM $obj WHERE $shipCol = ?" }
    if (-not $statusSql  -and $obj -and $shipCol) { $statusSql  = "SELECT $statCol FROM $obj WHERE $shipCol = ?" }
    if (-not $carrierSql -and $obj -and $carrCol) { $carrierSql = "SELECT $carrCol FROM $obj WHERE $loadCol = ?" }
    # What TMS made of the load (2026-09-22): carrier / service / stop count
    # by load id, and the shipment's LEGS (one SHPM_T row per destination,
    # S<8 digits>_1_1, _2_1 ...) by a LIKE on legsKeyFormat. Both optional:
    # blank means the facts are not read and every consumer shows blank.
    $factsSql = [string](Get-LdProp $q 'loadFactsSql' '')
    $legsSql  = [string](Get-LdProp $q 'legsSql' '')
    $legsFmt  = [string](Get-LdProp $s 'legsKeyFormat' '')
    # The per-leg DETAILS (2026-09-30, owner: "add rows in the result doc
    # of what changed"): one SHPM_T row per leg with the columns the
    # changeFacts groups name (origin, destination, pickup / delivery
    # windows, commodity, weight, alc flag ...). Same LIKE key as legsSql.
    $legDetailsSql = [string](Get-LdProp $q 'legDetailsSql' '')
    if ($legsSql -and -not $legsFmt) { throw "config.$Section.legsKeyFormat is needed with queries.legsSql (e.g. S{SHIPMENT_ID}_%)" }
    if ($legDetailsSql -and -not $legsFmt) { throw "config.$Section.legsKeyFormat is needed with queries.legDetailsSql (e.g. S{SHIPMENT_ID}_%)" }
    if ($legsFmt -and $legsFmt -notmatch '\{SHIPMENT_ID\}') { throw "config.$Section.legsKeyFormat must contain {SHIPMENT_ID} - got '$legsFmt'" }
    # legsRowPattern: the regex a row's suffix (after the key's prefix) must
    # match to count as a leg. Default = the SSM shape _<n>_<m>.
    $legsRowPattern = [string](Get-LdProp $s 'legsRowPattern' '^\d+_\d+$')
    try { [void](New-Object System.Text.RegularExpressions.Regex $legsRowPattern) } catch { throw "config.$Section.legsRowPattern is not a valid regex - got '$legsRowPattern': $($_.Exception.Message)" }
    foreach ($pair in @(@('loadIdSql', $loadIdSql), @('statusSql', $statusSql), @('carrierSql', $carrierSql),
                        @('loadFactsSql', $factsSql), @('legsSql', $legsSql), @('legDetailsSql', $legDetailsSql))) {
        if ($pair[1] -and (([regex]::Matches($pair[1], '\?')).Count -ne 1)) {
            throw "config.$Section.queries.$($pair[0]) must contain exactly one '?' bind - got: $($pair[1])"
        }
    }
    # changeFacts: the groups of harness record fields and the TMS columns
    # that show them - what the "Changes" cells are built from. Each entry:
    # label, fields (record field names), legColumns (columns of a
    # legDetailsSql row), loadFacts (Carrier / Service / Stops of the load).
    $changeFacts = @()
    if ($s.PSObject.Properties['changeFacts'] -and $s.changeFacts) {
        foreach ($g in @($s.changeFacts)) {
            if ($null -eq $g) { continue }
            $label = [string](Get-LdProp $g 'label' '')
            if (-not $label) { throw "config.$Section.changeFacts: every group needs a label" }
            $fields = @(); if ($g.PSObject.Properties['fields']) { $fields = @($g.fields | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
            if ($fields.Count -eq 0) { throw "config.$Section.changeFacts '$label' names no fields" }
            $legCols = @(); if ($g.PSObject.Properties['legColumns']) { $legCols = @($g.legColumns | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
            $loadFacts = @(); if ($g.PSObject.Properties['loadFacts']) { $loadFacts = @($g.loadFacts | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
            foreach ($lf in $loadFacts) { if (@('Carrier', 'Service', 'Stops') -notcontains $lf) { throw "config.$Section.changeFacts '$label': loadFacts must be Carrier / Service / Stops - got '$lf'" } }
            if ($legCols.Count -eq 0 -and $loadFacts.Count -eq 0) { throw "config.$Section.changeFacts '$label' names neither legColumns nor loadFacts" }
            $changeFacts += [pscustomobject]@{ Label = $label; Fields = $fields; LegColumns = $legCols; LoadFacts = $loadFacts }
        }
    }

    return [pscustomobject]@{
        Section           = $Section
        Type              = $type
        Host              = $hostName
        Port              = $port
        Sid               = $sid
        ServiceName       = $svc
        DatabaseName      = $dbName
        User              = $user
        JdbcUrl           = $url
        CredentialTarget  = [string](Get-LdProp $s 'credentialTarget' 'TMS_LOAD_DB')
        EnvVar            = ([string](Get-LdProp $s 'credentialTarget' 'TMS_LOAD_DB') + '_PASSWORD')
        OracleJdbcJar     = $jar
        JavaExe           = $javaExe
        LoadObject        = $obj
        ShipmentColumn    = $shipCol
        ShipmentKeyFormat = $fmt
        LoadIdColumn      = $loadCol
        StatusColumn      = $statCol
        CarrierColumn     = $carrCol
        LoadIdSql         = $loadIdSql
        StatusSql         = $statusSql
        CarrierSql        = $carrierSql
        LoadFactsSql      = $factsSql
        LegsSql           = $legsSql
        LegsKeyFormat     = $legsFmt
        # Which rows the legs LIKE brings back COUNT as this shipment's legs
        # (2026-10-08): a regex on what follows the key's prefix (the part
        # before the %). The SSM shape is S<digits>_<n>_<m>, so the default
        # is ^\d+_\d+$ - what the readers always required. A family whose
        # legs are keyed differently (WRS W<id>_<n>, WMS R14<id>) sets its
        # own in config.families.<name>.loadDatabase.legsRowPattern; until
        # it did, every WRS / WMS row was dropped and Legs read 0 with the
        # Changes cells blank (run-20261008-212802).
        LegsRowPattern    = $legsRowPattern
        LegDetailsSql     = $legDetailsSql
        ChangeFacts       = $changeFacts
        # Enough is known to build the two queries every status push needs.
        SchemaKnown       = [bool]($loadIdSql -and $statusSql)
    }
}

function ConvertTo-LoadDbShipmentKey {
    # The value the TMS side stores for one of our 8-digit shipment numbers.
    # It is NOT the bare number: the owner reports the form S<8 digits>_1_1
    # (2026-09-03), so the join key is a template with the number inside it.
    param([Parameter(Mandatory = $true)] $Settings, [Parameter(Mandatory = $true)][string] $ShipmentNumber)
    return ([string]$Settings.ShipmentKeyFormat).Replace('{SHIPMENT_ID}', $ShipmentNumber.Trim())
}

function Get-LoadDbPassword {
    # Same chain as the PCS password, with its own names so the two accounts
    # can never be confused for each other:
    #   1. TMS_LOAD_DB_PASSWORD environment variable
    #   2. Windows Credential Manager generic credential named by
    #      loadDatabase.credentialTarget (default TMS_LOAD_DB):
    #        cmdkey /generic:TMS_LOAD_DB /user:SUPPORT /pass
    #   3. Interactive prompt, cached in memory for this process only
    # Never written to disk, never logged.
    param([Parameter(Mandatory = $true)] $Settings, [string] $Password = '')
    if ($Password) { return $Password }
    $envPw = [Environment]::GetEnvironmentVariable([string]$Settings.EnvVar)
    if ($envPw) { return $envPw }
    $credPw = Get-CredManPassword -Target ([string]$Settings.CredentialTarget)
    if ($credPw) { return $credPw }
    if ($null -eq $script:HarnessLoadDbPassword) {
        $script:HarnessLoadDbPassword = Get-DbPasswordInteractive -User ("$($Settings.User) on the TMS load database $($Settings.JdbcUrl)")
    }
    return $script:HarnessLoadDbPassword
}

function Test-LoadDbPasswordAvailable {
    # Resolvable WITHOUT prompting? The UI and the probe ask this.
    param([Parameter(Mandatory = $true)] $Settings)
    if ([Environment]::GetEnvironmentVariable([string]$Settings.EnvVar)) { return $true }
    if ($script:HarnessLoadDbPassword) { return $true }
    return [bool](Get-CredManPassword -Target ([string]$Settings.CredentialTarget))
}

function Resolve-DbQueryProgram {
    <#
        How to launch DbQuery on this machine. A compiled java/classes/
        DbQuery.class (installed by Install-DbQuery.ps1 after a JDK 8 build)
        is preferred; failing that the SOURCE file is launched directly, which
        works on any Java 11+ runtime that carries jdk.compiler - SQL
        Developer's bundled Java 17 does, and it is already the JRE the ojdbc11
        driver needs. That is what lets the AVD, which has no javac, run it.
    #>
    param($Config, [string]$HarnessRoot, [string]$OracleJdbcJar)
    $classDir = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path ([string]$Config.transportPaths.javaClassDir)
    $cls = Join-Path $classDir 'DbQuery.class'
    if (Test-Path $cls) {
        return [pscustomobject]@{
            Classpath = (@($OracleJdbcJar, $classDir) -join [System.IO.Path]::PathSeparator)
            Target    = 'DbQuery'
            Mode      = 'class'
        }
    }
    $src = Join-Path $HarnessRoot 'java/DbQuery.java'
    if (Test-Path $src) {
        return [pscustomobject]@{ Classpath = $OracleJdbcJar; Target = $src; Mode = 'source' }
    }
    return $null
}

# ---------------------------------------------------------------- SQL Server through .NET SqlClient (2026-09-30)
# The WM route's TMS is Azure SQL Database (owner, 2026-09-30: the
# bg18ts2tmdb login - "i am using microsoft sql server to access this -
# authentication using SQL SERVER Authentication"). PowerShell 5.1 already
# carries System.Data.SqlClient, so a `type: sqlserver` section needs no
# driver jar and no JVM: the same COLS / ROW / END protocol DbQuery speaks is
# produced here and parsed by ConvertFrom-DbQueryOutput, the "server" is one
# open SqlConnection for the run, and every reader above is unchanged.
$script:HarnessSqlClientMaxRows = 5000   # DbQuery.MAX_ROWS - same cap, same TRUNCATED line

function Get-SettingsDbType {
    # The engine of a Get-LoadDbSettings result (older callers' objects may lack Type).
    param($Settings)
    if ($Settings -and $Settings.PSObject.Properties['Type'] -and $Settings.Type) { return [string]$Settings.Type }
    return 'oracle'
}

function Get-SqlClientConnectionString {
    # Encrypted, read-only intent, SQL Server authentication. The password is
    # inside the string, which is why the string itself is never logged.
    param([Parameter(Mandatory = $true)] $Settings, [Parameter(Mandatory = $true)][string] $Password)
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $b['Data Source'] = ('tcp:{0},{1}' -f $Settings.Host, $Settings.Port)
    $b['Initial Catalog'] = [string]$Settings.DatabaseName
    $b['User ID'] = [string]$Settings.User
    $b['Password'] = $Password
    $b['Encrypt'] = $true
    $b['TrustServerCertificate'] = $false
    $b['Connect Timeout'] = 30
    $b['ApplicationIntent'] = 'ReadOnly'
    $b['Application Name'] = 'MQ regression harness (read-only)'
    return $b.ConnectionString
}

function New-SqlServerConnection {
    param([Parameter(Mandatory = $true)] $Settings, [string] $Password = '')
    $pw = Get-LoadDbPassword -Settings $Settings -Password $Password
    $c = New-Object System.Data.SqlClient.SqlConnection (Get-SqlClientConnectionString -Settings $Settings -Password $pw)
    $c.Open()
    return $c
}

function ConvertTo-SqlServerParameterSql {
    # DbQuery binds '?' by position; SqlClient wants named parameters. Each
    # '?' becomes @p0, @p1, ... in order. The shipped queries carry no '?'
    # inside a literal, so a plain left-to-right walk is exact.
    param([Parameter(Mandatory = $true)][string] $Sql)
    $sb = New-Object System.Text.StringBuilder
    $n = 0
    foreach ($ch in $Sql.ToCharArray()) {
        if ($ch -eq '?') { [void]$sb.Append('@p').Append($n); $n++ } else { [void]$sb.Append($ch) }
    }
    return [pscustomobject]@{ Sql = $sb.ToString(); Count = $n }
}

function ConvertTo-DbQueryLines {
    <#
        An open IDataReader -> the DbQuery wire protocol: COLS<TAB>labels,
        one ROW<TAB>values per row (NULL as \N, tabs / newlines / backslashes
        escaped exactly as DbQuery.escape() does, dates as yyyy-MM-dd
        HH:mm:ss, numbers invariant), TRUNCATED<TAB>max past the cap, then
        END<TAB>rows. Pure - a DataTable's reader tests it.
    #>
    param([Parameter(Mandatory = $true)] $Reader, [int] $MaxRows = $script:HarnessSqlClientMaxRows)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $n = $Reader.FieldCount
    $head = 'COLS'
    for ($i = 0; $i -lt $n; $i++) { $head += "`t" + (ConvertTo-DbQueryEscaped -Value ([string]$Reader.GetName($i))) }
    $lines = @($head)
    $rows = 0; $truncated = $false
    while ($Reader.Read()) {
        if ($rows -ge $MaxRows) { $truncated = $true; break }
        $line = 'ROW'
        for ($i = 0; $i -lt $n; $i++) {
            $v = $Reader.GetValue($i)
            $text = '\N'
            if ($null -ne $v -and -not ($v -is [System.DBNull])) {
                if ($v -is [datetime]) { $text = $v.ToString('yyyy-MM-dd HH:mm:ss', $inv) }
                elseif ($v -is [System.IFormattable]) { $text = $v.ToString($null, $inv) }
                else { $text = [string]$v }
                $text = ConvertTo-DbQueryEscaped -Value $text
            }
            $line += "`t" + $text
        }
        $lines += $line
        $rows++
    }
    if ($truncated) { $lines += "TRUNCATED`t$MaxRows" }
    $lines += "END`t$rows"
    return @($lines)
}

function Invoke-SqlServerQuery {
    # One read-only statement over an open SqlConnection, as protocol lines.
    # Binds are strings, as DbQuery's are; SQL Server converts them to the
    # column's type (an nvarchar '23707009' compares fine to a numeric id).
    param([Parameter(Mandatory = $true)] $Connection, [Parameter(Mandatory = $true)][string] $Sql, [string[]] $Binds = @())
    $binds = @($Binds | ForEach-Object { [string]$_ })
    $p = ConvertTo-SqlServerParameterSql -Sql $Sql
    if ($p.Count -ne $binds.Count) { throw "query has $($p.Count) bind marker(s) but $($binds.Count) value(s) were given" }
    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $p.Sql
        $cmd.CommandTimeout = 60
        for ($i = 0; $i -lt $binds.Count; $i++) { [void]$cmd.Parameters.AddWithValue("@p$i", $binds[$i]) }
        $rd = $cmd.ExecuteReader()
        try { return @(ConvertTo-DbQueryLines -Reader $rd) } finally { $rd.Close() }
    } finally { $cmd.Dispose() }
}

function Test-DbQueryAvailable {
    # Driver jar + JRE + (class or source): everything a live query needs
    # except the password. A sqlserver section needs none of it (SqlClient).
    param($Config, [string]$HarnessRoot, [Parameter(Mandatory = $true)] $Settings)
    if ((Get-SettingsDbType $Settings) -eq 'sqlserver') { return $true }
    if (-not $Settings.OracleJdbcJar -or -not (Test-Path $Settings.OracleJdbcJar)) { return $false }
    if (-not $Settings.JavaExe -or -not (Test-Path $Settings.JavaExe)) { return $false }
    return [bool](Resolve-DbQueryProgram -Config $Config -HarnessRoot $HarnessRoot -OracleJdbcJar $Settings.OracleJdbcJar)
}

function ConvertFrom-DbQueryEscaped {
    # Inverse of DbQuery.escape(): \\ \t \r \n; \N is SQL NULL -> $null.
    param([AllowEmptyString()][string]$Value)
    if ($Value -eq '\N') { return $null }
    if ($Value.IndexOf('\') -lt 0) { return $Value }
    # Plain if/elseif on purpose: inside a PowerShell `switch`, `continue`
    # leaves the SWITCH, not the enclosing loop, which silently corrupts
    # every escape - found by the round-trip test.
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $Value.Length) {
        $ch = [string]$Value[$i]
        if ($ch -eq '\' -and ($i + 1) -lt $Value.Length) {
            $nx = [string]$Value[$i + 1]
            $decoded = $null
            if     ($nx -eq '\') { $decoded = '\' }
            elseif ($nx -eq 't') { $decoded = "`t" }
            elseif ($nx -eq 'r') { $decoded = "`r" }
            elseif ($nx -eq 'n') { $decoded = "`n" }
            if ($null -ne $decoded) {
                [void]$sb.Append($decoded)
                $i += 2
                continue
            }
        }
        [void]$sb.Append($ch)
        $i++
    }
    return $sb.ToString()
}

function ConvertTo-DbQueryEscaped {
    # DbQuery.escape(): \ TAB CR LF -> \\ \t \r \n, so a request line stays
    # one line and a tab inside a value survives.
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { return '' }
    return $Value.Replace('\', '\\').Replace("`t", '\t').Replace("`r", '\r').Replace("`n", '\n')
}

# ---------------------------------------------------------------- DbQuery server
# One JVM per run instead of one per read (2026-09-14). The first full
# matrix spent ~2 s starting a JVM and compiling DbQuery.java for EVERY one
# of its ~700 load-database reads - 25 of 105 minutes. java/DbQuery.java's
# --serve mode keeps the process and its connection alive: the harness
# writes one request line per query and reads back the same COLS/ROW/END
# protocol as a one-shot run (ERR<TAB>msg on a failed statement, the process
# stays up). The password goes down stdin once, as before, and never on a
# command line.
function Start-DbQueryServer {
    param(
        [Parameter(Mandatory = $true)] $Settings,
        $Config,
        [string] $HarnessRoot = '',
        [string] $Password = ''
    )
    if ((Get-SettingsDbType $Settings) -eq 'sqlserver') {
        # SqlClient: the "server" is one open connection for the run.
        $conn = New-SqlServerConnection -Settings $Settings -Password $Password
        if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB SERVER started mode=sqlclient url=$($Settings.JdbcUrl) user=$($Settings.User)") }
        return [pscustomobject]@{
            Type = 'sqlserver'; Connection = $conn; Process = $null; ErrTask = $null
            JdbcUrl = [string]$Settings.JdbcUrl; User = [string]$Settings.User; Queries = 0; Closed = $false
        }
    }
    if (-not $Settings.OracleJdbcJar -or -not (Test-Path $Settings.OracleJdbcJar)) { throw "load database: oracleJdbcJar not found: '$($Settings.OracleJdbcJar)'" }
    if (-not $Settings.JavaExe -or -not (Test-Path $Settings.JavaExe)) { throw "load database: javaExe not found: '$($Settings.JavaExe)'" }
    $prog = Resolve-DbQueryProgram -Config $Config -HarnessRoot $HarnessRoot -OracleJdbcJar $Settings.OracleJdbcJar
    if (-not $prog) { throw "neither java/classes/DbQuery.class nor java/DbQuery.java found under $HarnessRoot" }
    $pw = Get-LoadDbPassword -Settings $Settings -Password $Password

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Settings.JavaExe
    $psi.Arguments = ('-cp "{0}" "{1}" "{2}" "{3}" --serve' -f $prog.Classpath, $prog.Target, $Settings.JdbcUrl, $Settings.User)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

    # The child's stdin writer is built from [Console]::InputEncoding, which
    # on this AVD is UTF-8 WITH a preamble - and the BOM would land in front
    # of the password (see Invoke-NativeCommand). Swap in a BOM-less UTF-8
    # for the start only.
    $prevIn = $null
    try { $prevIn = [Console]::InputEncoding; [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $prevIn = $null }
    $p = $null
    try {
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
    } finally {
        if ($null -ne $prevIn) { try { [Console]::InputEncoding = $prevIn } catch { } }
    }
    $p.StandardInput.AutoFlush = $true
    # stderr is drained in the background so a chatty JVM can never block on
    # a full pipe; the text is kept for the error message if it dies.
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.WriteLine($pw)

    # Anything before READY on stdout is JVM noise; READY means the
    # connection is open. EOF instead means it failed - say why, verbatim.
    while ($true) {
        $line = $p.StandardOutput.ReadLine()
        if ($null -eq $line) {
            $p.WaitForExit()
            $err = ''
            try { $err = [string]$errTask.Result } catch { }
            throw "DbQuery server did not start (exit $($p.ExitCode)) against $($Settings.User)@$($Settings.JdbcUrl): $($err.Trim())"
        }
        if ($line -eq 'READY') { break }
    }
    if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB SERVER started pid=$($p.Id) mode=$($prog.Mode) url=$($Settings.JdbcUrl) user=$($Settings.User)") }
    return [pscustomobject]@{
        Process = $p
        ErrTask = $errTask
        Mode    = $prog.Mode
        JdbcUrl = [string]$Settings.JdbcUrl
        User    = [string]$Settings.User
        Queries = 0
        Closed  = $false
    }
}

function Test-DbQueryServerAlive {
    param($Server)
    if (-not $Server) { return $false }
    if ($Server.PSObject.Properties['Type'] -and $Server.Type -eq 'sqlserver') {
        if ($Server.PSObject.Properties['Closed'] -and $Server.Closed) { return $false }
        try { return ($Server.Connection -and $Server.Connection.State -eq [System.Data.ConnectionState]::Open) } catch { return $false }
    }
    if (-not $Server.Process) { return $false }
    if ($Server.PSObject.Properties['Closed'] -and $Server.Closed) { return $false }
    try { return (-not $Server.Process.HasExited) } catch { return $false }
}

function Invoke-DbQueryServerRequest {
    # One request down the pipe, one reply back: the protocol lines up to
    # and including END. ERR throws with the message verbatim; a reply cut
    # short (the JVM died) throws too - never a silent zero rows.
    param([Parameter(Mandatory = $true)] $Server, [Parameter(Mandatory = $true)][string] $Sql, [string[]] $Binds = @())
    if ($Server.PSObject.Properties['Type'] -and $Server.Type -eq 'sqlserver') {
        if (-not (Test-DbQueryServerAlive $Server)) { throw "the SQL Server connection to $($Server.User)@$($Server.JdbcUrl) is closed" }
        $Server.Queries++
        try { return @(Invoke-SqlServerQuery -Connection $Server.Connection -Sql $Sql -Binds $Binds) }
        catch { throw ("query failed against $($Server.User)@$($Server.JdbcUrl): " + $_.Exception.Message) }
    }
    if (-not (Test-DbQueryServerAlive $Server)) { throw "DbQuery server is not running (exit $($Server.Process.ExitCode))" }
    $req = 'Q' + "`t" + (ConvertTo-DbQueryEscaped -Value $Sql)
    foreach ($b in @($Binds)) { $req += "`t" + (ConvertTo-DbQueryEscaped -Value ([string]$b)) }
    $Server.Process.StandardInput.WriteLine($req)
    $Server.Queries++
    $lines = @()
    while ($true) {
        $line = $Server.Process.StandardOutput.ReadLine()
        if ($null -eq $line) {
            $err = ''
            try { if ($Server.ErrTask.IsCompleted) { $err = [string]$Server.ErrTask.Result } } catch { }
            throw "DbQuery server closed its output mid-reply (exit $($Server.Process.ExitCode)): $($err.Trim())"
        }
        if ($line.StartsWith("ERR`t")) {
            throw ("DbQuery failed against $($Server.User)@$($Server.JdbcUrl): " + (ConvertFrom-DbQueryEscaped -Value $line.Substring(4)))
        }
        $lines += $line
        if ($line.StartsWith("END`t")) { break }
    }
    return $lines
}

function Stop-DbQueryServer {
    param($Server, $Config)
    if (-not $Server) { return }
    if ($Server.PSObject.Properties['Type'] -and $Server.Type -eq 'sqlserver') {
        try { if ($Server.Connection) { $Server.Connection.Close(); $Server.Connection.Dispose() } } catch { }
        $Server.Closed = $true
        if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB SERVER stopped mode=sqlclient queries=$($Server.Queries)") }
        return
    }
    if (-not $Server.Process) { return }
    $p = $Server.Process
    try {
        if (-not $p.HasExited) {
            try { $p.StandardInput.WriteLine('QUIT'); $p.StandardInput.Close() } catch { }
            if (-not $p.WaitForExit(5000)) { try { $p.Kill() } catch { } }
        }
        if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB SERVER stopped pid=$($p.Id) queries=$($Server.Queries)") }
    } finally {
        try { $p.Dispose() } catch { }
        $Server.Closed = $true
    }
}

function ConvertFrom-DbQueryOutput {
    <#
        Parses DbQuery's line protocol into { Columns; Rows; RowCount;
        Truncated }. Rows are objects with one property per column label.
        A missing END line means the output was torn (the JVM died, the pipe
        broke) and is refused rather than half-trusted - a status poll that
        silently saw zero rows would read as "not there yet" and wait out the
        whole timeout for nothing.
    #>
    param([string[]]$Lines)
    $cols = $null
    $rows = @()
    $count = -1
    $truncated = $false
    foreach ($raw in @($Lines)) {
        $line = [string]$raw
        if ($line.StartsWith("COLS`t") -or $line -eq 'COLS') {
            $cols = @()
            $parts = $line.Split("`t")
            for ($i = 1; $i -lt $parts.Count; $i++) { $cols += (ConvertFrom-DbQueryEscaped -Value $parts[$i]) }
            continue
        }
        if ($line.StartsWith("ROW`t") -or $line -eq 'ROW') {
            if ($null -eq $cols) { throw 'DbQuery output has a ROW before COLS - not trusting it' }
            $parts = $line.Split("`t")
            $o = New-Object PSObject
            for ($i = 0; $i -lt $cols.Count; $i++) {
                $v = $null
                if (($i + 1) -lt $parts.Count) { $v = ConvertFrom-DbQueryEscaped -Value $parts[$i + 1] }
                Add-Member -InputObject $o -MemberType NoteProperty -Name $cols[$i] -Value $v -Force
            }
            $rows += $o
            continue
        }
        if ($line.StartsWith("TRUNCATED`t")) { $truncated = $true; continue }
        if ($line.StartsWith("END`t")) { $count = [int]($line.Split("`t")[1]); continue }
        # Anything else (a JVM warning, say) is ignored here; the caller has
        # the raw output for its log.
    }
    if ($null -eq $cols) { throw "DbQuery output has no COLS line - it did not run a query. Raw output: $(($Lines -join ' | '))" }
    if ($count -lt 0) { throw "DbQuery output has no END line - it was cut off and cannot be trusted. Raw output: $(($Lines -join ' | '))" }
    if ($count -ne $rows.Count) { throw "DbQuery END says $count row(s) but $($rows.Count) were read - output is inconsistent" }
    return [pscustomobject]@{ Columns = @($cols); Rows = @($rows); RowCount = $count; Truncated = $truncated }
}

function Invoke-DbQuery {
    <#
        ONE read-only statement against the load database, returning the
        parsed rows. The password travels via stdin, never the command line,
        and is absent from every log line. -Invoker injects a fake transport
        for the tests: a scriptblock taking (url, user, sql, binds) and
        returning the raw protocol lines.

        Throws on a non-zero exit with DbQuery's stderr verbatim (an ORA-
        message is the whole diagnostic), and on torn output.
    #>
    param(
        [Parameter(Mandatory = $true)] $Settings,
        [Parameter(Mandatory = $true)][string] $Sql,
        [string[]] $Binds = @(),
        [string] $Password = '',
        $Config,
        [string] $HarnessRoot = '',
        [scriptblock] $Invoker,
        # A running DbQuery server (Start-DbQueryServer): the statement goes
        # down its pipe instead of starting a JVM. Same protocol, same parser.
        $Server
    )
    $binds = @($Binds | ForEach-Object { [string]$_ })
    $lines = $null
    if ($Invoker) {
        $lines = @(& $Invoker $Settings.JdbcUrl $Settings.User $Sql $binds)
    } elseif ($Server) {
        if ($Config) {
            Write-HarnessLog -Config $Config -Message ("LOADDB QUERY url=$($Settings.JdbcUrl) user=$($Settings.User) mode=server binds=$($binds.Count) sql=" + (Get-LogTruncated -Config $Config -Text $Sql))
        }
        try { $lines = @(Invoke-DbQueryServerRequest -Server $Server -Sql $Sql -Binds $binds) }
        catch {
            if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB QUERY FAIL mode=server detail=" + (Get-LogTruncated -Config $Config -Text $_.Exception.Message)) }
            throw
        }
    } elseif ((Get-SettingsDbType $Settings) -eq 'sqlserver') {
        # One connection for this one statement (the readers use a shared one).
        if ($Config) {
            Write-HarnessLog -Config $Config -Message ("LOADDB QUERY url=$($Settings.JdbcUrl) user=$($Settings.User) mode=sqlclient binds=$($binds.Count) sql=" + (Get-LogTruncated -Config $Config -Text $Sql))
        }
        $conn = New-SqlServerConnection -Settings $Settings -Password $Password
        try { $lines = @(Invoke-SqlServerQuery -Connection $conn -Sql $Sql -Binds $binds) }
        catch {
            if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB QUERY FAIL mode=sqlclient detail=" + (Get-LogTruncated -Config $Config -Text $_.Exception.Message)) }
            throw "query failed against $($Settings.User)@$($Settings.JdbcUrl): $($_.Exception.Message)"
        } finally { try { $conn.Close(); $conn.Dispose() } catch { } }
    } else {
        if (-not $Settings.OracleJdbcJar -or -not (Test-Path $Settings.OracleJdbcJar)) { throw "load database: oracleJdbcJar not found: '$($Settings.OracleJdbcJar)'" }
        if (-not $Settings.JavaExe -or -not (Test-Path $Settings.JavaExe)) { throw "load database: javaExe not found: '$($Settings.JavaExe)'" }
        $prog = Resolve-DbQueryProgram -Config $Config -HarnessRoot $HarnessRoot -OracleJdbcJar $Settings.OracleJdbcJar
        if (-not $prog) { throw "neither java/classes/DbQuery.class nor java/DbQuery.java found under $HarnessRoot" }
        $pw = Get-LoadDbPassword -Settings $Settings -Password $Password
        if ($Config) {
            Write-HarnessLog -Config $Config -Message ("LOADDB QUERY url=$($Settings.JdbcUrl) user=$($Settings.User) mode=$($prog.Mode) binds=$($binds.Count) sql=" + (Get-LogTruncated -Config $Config -Text $Sql))
        }
        $r = Invoke-NativeCommand -Exe $Settings.JavaExe -StdIn $pw `
                -Arguments (@('-cp', $prog.Classpath, $prog.Target, $Settings.JdbcUrl, $Settings.User, $Sql) + $binds)
        if ($r.ExitCode -ne 0) {
            $detail = ($r.Output -join ' ')
            if ($Config) { Write-HarnessLog -Config $Config -Message ("LOADDB QUERY FAIL exit=$($r.ExitCode) detail=" + (Get-LogTruncated -Config $Config -Text $detail)) }
            throw "DbQuery failed (exit $($r.ExitCode)) against $($Settings.User)@$($Settings.JdbcUrl): $detail"
        }
        $lines = @($r.Output)
    }
    $parsed = ConvertFrom-DbQueryOutput -Lines $lines
    if ($Config -and -not $Invoker) { Write-HarnessLog -Config $Config -Message ("LOADDB QUERY OK rows=$($parsed.RowCount) truncated=$($parsed.Truncated)") }
    return $parsed
}

# ============================================================== performance runs
# (owner, 2026-10-14: "create in UI for addssm, addnonssm, modifyssm and
# modifynonssm, where i can choose any one of these and it will ask for
# number of shipments and then send that many payloads for that in the
# queue i selected for performance testing following the rules i gave like
# it should exist in db and select any add or modify i have in our harness
# which only need one modify or add and the create report to check before
# the modify the fields we usually check and after modify what happened -
# after add and modify are sent wait for 120 secs").
#
# A performance run is N test cases of ONE kind, cut from a registry the
# harness already has - the SSM one (config.registries.regression) or the
# non-SSM one (config.registries.modifyNonSsm) - never a new payload shape.
# Only rows that need exactly one message per phase qualify: an ADD kind
# takes rows whose sequence starts with an ADD and that send no setup
# message (only the ADD goes out, the MODIFY columns are dropped); a
# MODIFY kind takes rows whose sequence is exactly ADD then one MODIFY, no
# setup, no stop-add. Never a row that needs the operator's hand at the
# gate (config.manualSteps), a fixed or extra shipment id, or one whose
# shipment is not meant to exist. Every case runs at its family's LANDING
# status (SSM PLANNED, WRS / WMS OPEN), so the ADD phase reads the shipment
# and its load id from the database the queue feeds and pushes nothing -
# the owner's "it should exist in db" - and the MODIFY phase goes through
# the same gate as every run. The N rows cycle the eligible ones, each copy
# renamed <scenario_id>_P001 ... so the report keeps one line per shipment.
# Send-Payloads waits timing.performanceSettleSeconds (40 since 2026-10-28,
# 120 before) after the ADDs and after the MODIFYs of such a run (manifest
# column RunKind = PERFORMANCE, stamped by Generate-Payloads -RunKind) - the
# owner's number for this run shape, replacing every other wait rule.

$script:HarnessRunKindPerformance = 'PERFORMANCE'
$script:HarnessPerformanceKinds = @(
    [pscustomobject]@{ Kind = 'ADD_SSM';       Label = 'ADD SSM';        MsgType = 'ADD';    RegistryKey = 'regression';   Description = 'N ADDs cut from the SSM registry, each shipment verified in the database at PLANNED; no MODIFY phase' }
    [pscustomobject]@{ Kind = 'ADD_NONSSM';    Label = 'ADD non-SSM';    MsgType = 'ADD';    RegistryKey = 'modifyNonSsm'; Description = 'N ADDs cut from the non-SSM registry (WRS / WMS), each verified in the database at OPEN; no MODIFY phase' }
    [pscustomobject]@{ Kind = 'MODIFY_SSM';    Label = 'MODIFY SSM';     MsgType = 'MODIFY'; RegistryKey = 'regression';   Description = 'N ADDs verified in the database at PLANNED, the gate, then N MODIFYs (SSM)' }
    [pscustomobject]@{ Kind = 'MODIFY_NONSSM'; Label = 'MODIFY non-SSM'; MsgType = 'MODIFY'; RegistryKey = 'modifyNonSsm'; Description = 'N ADDs verified in the database at OPEN, the gate, then N MODIFYs (WRS / WMS)' }
)

function Get-HarnessRunKindPerformance { return $script:HarnessRunKindPerformance }
function Get-HarnessRunKinds { return @('', $script:HarnessRunKindPerformance) }
function Get-PerformanceKinds { return @($script:HarnessPerformanceKinds) }

function Get-PerformanceKind {
    # One kind by name - 'MODIFY_SSM', 'modify ssm', 'MODIFY non-SSM' all
    # resolve; anything else is refused by name with the list.
    param([Parameter(Mandatory = $true)][string] $Kind)
    $k = $Kind.Trim().ToUpper().Replace('-', '').Replace(' ', '_')
    foreach ($entry in $script:HarnessPerformanceKinds) { if ($entry.Kind -eq $k) { return $entry } }
    throw "unknown performance kind '$Kind' - one of $(@($script:HarnessPerformanceKinds | ForEach-Object { $_.Kind }) -join ', ')"
}

function Get-PerformanceRegistryPath {
    # The registry a kind cuts from: config.registries.<RegistryKey>
    # (relative to the harness folder), the shipped file name when the
    # config has no such entry.
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string] $Kind, [string] $HarnessRoot = '')
    $k = Get-PerformanceKind -Kind $Kind
    $path = 'scenarios.csv'
    if ($k.RegistryKey -eq 'modifyNonSsm') { $path = 'scenarios-nonssm.csv' }
    $rp = $Config.PSObject.Properties['registries']
    if ($rp -and $rp.Value) {
        $ep = $rp.Value.PSObject.Properties[$k.RegistryKey]
        if ($ep -and "$($ep.Value)".Trim() -ne '') { $path = "$($ep.Value)".Trim() }
    }
    if ($HarnessRoot) { $path = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path $path }
    return $path
}

function Get-PerformanceLandingStatus {
    # Where a loaded row's ADD lands: its family's addLandsAt (SSM PLANNED,
    # WRS / WMS OPEN). That is the one status a performance case runs at.
    param([Parameter(Mandatory = $true)]$Scenario, $Config, [string] $HarnessRoot = '')
    $fam = ''
    if ($Scenario.PSObject.Properties['Family']) { $fam = [string]$Scenario.Family }
    if ($Config) { return [string](Get-HarnessFamily -Config $Config -Name $fam -HarnessRoot $HarnessRoot).AddLandsAt }
    return 'PLANNED'
}

function Test-PerformanceEligible {
    <#
        Why a loaded registry row CANNOT be a performance case of this kind
        - '' when it can. The rules are the owner's: a case needs exactly
        one ADD (an ADD kind) or exactly one ADD and one MODIFY (a MODIFY
        kind), nothing else creates or changes the shipment, it runs where
        its ADD lands, and nobody has to touch TMS by hand in between.
    #>
    param([Parameter(Mandatory = $true)]$Scenario, [Parameter(Mandatory = $true)][string] $Kind, $Config, [string] $HarnessRoot = '')
    $k = Get-PerformanceKind -Kind $Kind
    if ($Scenario.PSObject.Properties['Enabled'] -and -not $Scenario.Enabled) { return 'disabled' }
    $seq = @($Scenario.ActionSequence)
    if ($seq.Count -eq 0 -or $seq[0] -ne 'ADD') { return "its sequence ($($seq -join ';')) does not start with an ADD" }
    $setups = @()
    if ($Scenario.PSObject.Properties['SetupActions']) { $setups = @($Scenario.SetupActions) }
    if ($setups.Count -gt 0) { return "it sends a setup message ($($setups -join ';')) - more than one message creates the shipment" }
    if ($k.MsgType -eq 'MODIFY') {
        if ($seq.Count -ne 2 -or $seq[1] -ne 'MODIFY') { return "its sequence ($($seq -join ';')) is not exactly ADD then one MODIFY" }
        $stopAdds = @()
        if ($Scenario.PSObject.Properties['StopAddActions']) { $stopAdds = @($Scenario.StopAddActions) }
        if ($stopAdds.Count -gt 0) { return 'its MODIFY adds a stop (stop_add_actions)' }
    }
    $msid = ''
    if ($Scenario.PSObject.Properties['ModifyShipId']) { $msid = "$($Scenario.ModifyShipId)".Trim() }
    if ($msid -ne '') { return "modify_ship_id is '$msid' - the MODIFY would not target its own ADD" }
    $exp = ''
    if ($Scenario.PSObject.Properties['ExpectedStatus']) { $exp = "$($Scenario.ExpectedStatus)".Trim().ToUpper() }
    if ($exp -eq 'ABSENT') { return 'expected_status ABSENT - the shipment is not meant to exist' }
    $lands = Get-PerformanceLandingStatus -Scenario $Scenario -Config $Config -HarnessRoot $HarnessRoot
    $app = @()
    if ($Scenario.PSObject.Properties['ApplicableStatuses']) { $app = @($Scenario.ApplicableStatuses) }
    if ($app -notcontains $lands) { return "it does not run at $lands, where its ADD lands (applicable_statuses $($app -join ';'))" }
    if ($Config) {
        $name = ''
        if ($Scenario.PSObject.Properties['Name']) { $name = [string]$Scenario.Name }
        $case = [pscustomobject]@{ ScenarioId = [string]$Scenario.ScenarioId; Name = $name; TestCaseId = ''; LegacyShipNum = ''; SystemLoadId = '' }
        if (@(Get-ManualSteps -Config $Config -Cases @($case) -IgnoreService).Count -gt 0) { return 'it needs a manual step at the gate (config.manualSteps)' }
    }
    return ''
}

function Get-PerformanceEligibleScenarios {
    # Every loaded row with its verdict for this kind: Eligible, and the
    # Reason when it is not, plus the status it would run at. Keeps the
    # ineligible ones so a caller can say why a row is not in the run.
    param([object[]] $Scenarios = @(), [Parameter(Mandatory = $true)][string] $Kind, $Config, [string] $HarnessRoot = '')
    $out = @()
    foreach ($s in @($Scenarios)) {
        if ($null -eq $s) { continue }
        $why = Test-PerformanceEligible -Scenario $s -Kind $Kind -Config $Config -HarnessRoot $HarnessRoot
        $name = ''; $fam = ''
        if ($s.PSObject.Properties['Name']) { $name = [string]$s.Name }
        if ($s.PSObject.Properties['Family']) { $fam = [string]$s.Family }
        $out += [pscustomobject]@{
            Scenario = $s; ScenarioId = [string]$s.ScenarioId; Name = $name; Family = $fam
            LandsAt = (Get-PerformanceLandingStatus -Scenario $s -Config $Config -HarnessRoot $HarnessRoot)
            Eligible = ($why -eq ''); Reason = $why
        }
    }
    return @($out)
}

function ConvertTo-HarnessCsvCell {
    # One CSV cell, quoted only when it has to be (comma, quote, newline,
    # or leading / trailing whitespace - which Excel and Import-Csv would
    # otherwise eat). The same rule tools/Import-ScenarioSheet.ps1 writes
    # the shipped registries with.
    param([AllowEmptyString()][string] $Value)
    if ($null -eq $Value) { return '' }
    if ($Value -match '[,"\r\n]' -or $Value -ne $Value.Trim()) { return '"' + $Value.Replace('"', '""') + '"' }
    return $Value
}

function New-PerformanceRegistry {
    <#
        Cut a performance registry of $Count rows of one $Kind from
        $SourcePath and write it to $OutPath (CRLF, UTF-8 without BOM, the
        source's columns). Rows cycle the eligible source rows in registry
        order; each copy is renamed <scenario_id>_<Suffix><nnn>, pinned to
        its landing status, stripped of setup / stop-add / fixed-id columns,
        and - for an ADD kind - of every MODIFY column with action_sequence
        ADD; a MODIFY kind keeps modify_fields with ADD;MODIFY. The file is
        loaded back through Import-HarnessScenarios before it is returned,
        so a registry that would fail Generate-Payloads never reaches it.
        Returns Kind, Count, Path, Source, Eligible (ids), Excluded (with
        reasons), Rows (new id -> source, family, status) and Statuses.
    #>
    param(
        [Parameter(Mandatory = $true)][string] $SourcePath,
        [Parameter(Mandatory = $true)][string] $Kind,
        [Parameter(Mandatory = $true)][int]    $Count,
        [Parameter(Mandatory = $true)][string] $OutPath,
        $Config,
        [hashtable] $FieldMap,
        [hashtable] $FieldMaps,
        [string] $HarnessRoot = '',
        [string] $Suffix = 'P',
        # Restrict the cycled rows to these scenario ids (the rows ticked in
        # the window); blank = every eligible row. A name that is not an
        # eligible row is refused.
        [string[]] $Only = @(),
        [switch] $Force
    )
    if ($Count -lt 1) { throw "a performance run needs at least one shipment - got $Count" }
    $k = Get-PerformanceKind -Kind $Kind
    if (-not (Test-Path $SourcePath)) { throw "registry not found: $SourcePath" }
    $rows = @(Import-HarnessScenarios -Path $SourcePath -FieldMap $FieldMap -FieldMaps $FieldMaps -Config $Config)
    $checked = @(Get-PerformanceEligibleScenarios -Scenarios $rows -Kind $k.Kind -Config $Config -HarnessRoot $HarnessRoot)
    $eligible = @($checked | Where-Object { $_.Eligible })
    if ($eligible.Count -eq 0) {
        throw ("no row of $SourcePath can be a $($k.Label) performance case: " + (@($checked | ForEach-Object { '{0} ({1})' -f $_.ScenarioId, $_.Reason }) -join '; '))
    }
    $wanted = @($Only | ForEach-Object { [string]$_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($wanted.Count -gt 0) {
        foreach ($w in $wanted) {
            if (@($eligible | Where-Object { $_.ScenarioId -eq $w }).Count -eq 0) {
                $why = @($checked | Where-Object { $_.ScenarioId -eq $w } | ForEach-Object { $_.Reason })
                if ($why.Count -gt 0) { throw "-Only names $w, which cannot be a $($k.Label) performance case: $($why[0])" }
                throw "-Only names $w, which is not in $SourcePath"
            }
        }
        $eligible = @($eligible | Where-Object { $wanted -contains $_.ScenarioId })
    }
    if ((Test-Path $OutPath) -and -not $Force) { throw "$OutPath exists - pass -Force to overwrite it" }

    $columns = @($rows[0].Row0.PSObject.Properties | ForEach-Object { [string]$_.Name })
    foreach ($need in @('scenario_id', 'action_sequence', 'applicable_statuses', 'setup_actions', 'stop_add_actions', 'modify_ship_id')) {
        if ($columns -notcontains $need) { $columns += $need }
    }
    $modCols = @(Get-HarnessModifyMsgTypes | ForEach-Object { Get-HarnessModifyFieldColumn $_ })
    $firstModCol = Get-HarnessModifyFieldColumn 'MODIFY'
    $width = [Math]::Max(3, ([string]$Count).Length)
    $lines = @((@($columns | ForEach-Object { ConvertTo-HarnessCsvCell $_ }) -join ','))
    $made = @()
    for ($i = 0; $i -lt $Count; $i++) {
        $pick = $eligible[$i % $eligible.Count]
        $src = $pick.Scenario.Row0
        $cells = @{}
        foreach ($c in $columns) { $cells[$c] = (Get-RowValue $src $c) }
        $newId = ('{0}_{1}{2}' -f $pick.ScenarioId, $Suffix, ([string]($i + 1)).PadLeft($width, '0'))
        $cells['scenario_id'] = $newId
        $cells['applicable_statuses'] = [string]$pick.LandsAt
        $cells['setup_actions'] = ''
        $cells['stop_add_actions'] = ''
        $cells['modify_ship_id'] = ''
        if ($k.MsgType -eq 'ADD') {
            $cells['action_sequence'] = 'ADD'
            foreach ($mc in $modCols) { if ($cells.ContainsKey($mc)) { $cells[$mc] = '' } }
        } else {
            $cells['action_sequence'] = 'ADD;MODIFY'
            foreach ($mc in $modCols) { if ($mc -ne $firstModCol -and $cells.ContainsKey($mc)) { $cells[$mc] = '' } }
        }
        $lines += (@($columns | ForEach-Object { ConvertTo-HarnessCsvCell ([string]$cells[$_]) }) -join ',')
        $made += [pscustomobject]@{ ScenarioId = $newId; Source = $pick.ScenarioId; Name = $pick.Name; Family = $pick.Family; Status = [string]$pick.LandsAt }
    }
    $dir = Split-Path -Parent $OutPath
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($OutPath, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    $back = @(Import-HarnessScenarios -Path $OutPath -FieldMap $FieldMap -FieldMaps $FieldMaps -Config $Config)
    if ($back.Count -ne $Count) { throw "wrote $Count performance row(s) to $OutPath but $($back.Count) load back" }
    return [pscustomobject]@{
        Kind = $k; Count = $Count; Path = $OutPath; Source = $SourcePath
        Eligible = @($eligible | ForEach-Object { $_.ScenarioId })
        Excluded = @($checked | Where-Object { -not $_.Eligible } | ForEach-Object { [pscustomobject]@{ ScenarioId = $_.ScenarioId; Reason = $_.Reason } })
        Rows = @($made)
        Statuses = @($made | ForEach-Object { $_.Status } | Sort-Object -Unique)
    }
}

function Test-PerformanceManifest {
    # Is this manifest a performance run? Generate-Payloads -RunKind
    # PERFORMANCE stamps every row's RunKind column; older manifests have
    # no such column and read as an ordinary run.
    param([object[]] $Manifest = @())
    foreach ($row in @($Manifest)) {
        if ($null -eq $row) { continue }
        if ((Get-RowValue $row 'RunKind').Trim().ToUpper() -eq $script:HarnessRunKindPerformance) { return $true }
    }
    return $false
}

function Get-PerformanceSettleSeconds {
    # The ONE stage wait of a performance run - after the ADDs before the
    # status read, between MODIFY rounds and after the last MODIFY before
    # the status read: timing.performanceSettleSeconds (40 when the key is
    # absent; owner, 2026-10-28: "after sending payloads in performance
    # testing only wait 40 secs be it any performance testing at the end";
    # 120 from 2026-10-14: "after add and modify are sent wait for 120
    # secs"). -1 when the manifest is not a performance run, so the
    # ordinary rules stand. It REPLACES the single-test rule, the
    # regression floor and the per-queue / per-family rules: the owner's
    # number for this run shape.
    param([Parameter(Mandatory = $true)]$Config, [object[]] $Manifest = @())
    if (-not (Test-PerformanceManifest -Manifest $Manifest)) { return -1 }
    $v = 40
    $tp = $Config.PSObject.Properties['timing']
    if ($tp -and $tp.Value -and $tp.Value.PSObject.Properties['performanceSettleSeconds']) {
        try { $v = [int]$tp.Value.performanceSettleSeconds } catch { $v = 40 }
    }
    if ($v -lt 0) { $v = 0 }
    return $v
}

# ============================================================== xlsx reading
# The owner's scenario workbook is read without Excel: the .xlsx is a zip of
# XML parts. Moved here from tools/Import-ScenarioSheet.ps1 on 2026-10-14 so
# tools/Import-EdiSheet.ps1 reads the same way. Rows come back as arrays of
# cell strings indexed by column; missing cells are empty strings.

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

function Open-XlsxArchive {
    # The workbook as a read-only zip, opened with FileShare ReadWrite so it
    # still reads while the owner has it open in Excel (2026-10-21: the
    # import tools and the drift tests failed with "being used by another
    # process" whenever the sheet was open). Dispose closes the stream.
    param([string]$Path)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { return (New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Read)) }
    catch { $fs.Dispose(); throw }
}

function Get-XlsxSheetNames {
    param([string]$Path)
    $zip = Open-XlsxArchive -Path $Path
    try {
        [xml]$wb = Read-ZipEntryText $zip 'xl/workbook.xml'
        return @($wb.workbook.sheets.sheet | ForEach-Object { [string]$_.name })
    } finally { $zip.Dispose() }
}

function Read-XlsxSheet {
    # Returns an array of rows; each row is an array of cell strings indexed
    # by column (missing cells are '').
    param([string]$Path, [string]$Name)
    $zip = Open-XlsxArchive -Path $Path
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

