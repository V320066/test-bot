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
$script:HarnessDbPassword = $null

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
        [System.IO.File]::AppendAllText($path, ((Get-UtcTimestamp) + '  ' + $Message + [Environment]::NewLine), $utf8)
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
function Import-HarnessConfig {
    param([string]$Path)
    if (-not (Test-Path $Path)) { throw "config not found: $Path" }
    return (Get-Content -Path $Path -Raw | ConvertFrom-Json)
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
        $map[$name] = @{
            Offset  = [int]$f.offset
            Length  = [int]$f.length
            Justify = $justify
            Pad     = $pad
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
    $result = [regex]::Replace($result, '\{\{TODAY([+-]\d+)?\}\}', {
        param($m)
        $days = 0
        if ($m.Groups[1].Success) { $days = [int]$m.Groups[1].Value }
        # InvariantCulture: a non-Gregorian default calendar (ar-SA, th-TH)
        # would otherwise silently write wrong-year bytes into the record.
        (Get-Date).Date.AddDays($days).ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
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
# Business rule: every pickup/delivery date in the future, delivery later than
# pickup. Only the YYYYMMDD portion of the 14-char timestamp is ever written.
# Malformed dates always THROW; rule violations come back as issue strings so
# the caller can throw or warn (-AllowInvalidDates / allow_invalid_dates=Y).
function Test-HarnessDateRule {
    param([hashtable]$Fields)   # resolved fieldName -> value
    $issues = @()
    $dateNames = @('PICKUP_DATE_1','PICKUP_DATE_2','DELIVERY_DATE_1','DELIVERY_DATE_2')
    $parsed = @{}
    foreach ($n in $dateNames) {
        if (-not $Fields.ContainsKey($n)) { continue }
        $v = [string]$Fields[$n]
        if ($v -notmatch '^\d{8}$') { throw "$n must be YYYYMMDD, got '$v'." }
        $d = [datetime]::ParseExact($v, 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
        $parsed[$n] = $d
        if ($d -le (Get-Date).Date) { $issues += "$n ($v) is not in the future." }
    }
    foreach ($pair in @(@('PICKUP_DATE_1','DELIVERY_DATE_1'), @('PICKUP_DATE_2','DELIVERY_DATE_2'))) {
        $p = $pair[0]; $dl = $pair[1]
        if ($parsed.ContainsKey($p) -and $parsed.ContainsKey($dl)) {
            if ($parsed[$dl] -lt $parsed[$p]) { $issues += "$dl ($($Fields[$dl])) is before $p ($($Fields[$p]))." }
            elseif ($parsed[$dl] -eq $parsed[$p]) { $issues += "$dl equals $p ($($Fields[$p])) - delivery should be later." }
        }
    }
    return $issues
}

# ---------------------------------------------------------------- queues
function Get-QueueTargets {
    # Resolve a scenarios.csv queue column value to one or more queue names.
    # '' -> config default; 'BOTH' -> both sides; a label (LA/WM) -> that queue;
    # something containing a dot -> taken as a literal queue name.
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
    $jar = [string]$Config.database.oracleJdbcJar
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
    $jar = [string]$db.oracleJdbcJar
    if (-not (Test-Path $jar)) { throw "database.oracleJdbcJar not found: $jar" }
    $javaExe = [string]$Config.transportPaths.javaExe
    if ($db.javaExe) { $javaExe = [string]$db.javaExe }   # ojdbc8+ needs Java 8+
    $classDir = Resolve-HarnessPath -HarnessRoot $HarnessRoot -Path ([string]$Config.transportPaths.javaClassDir)
    if (-not (Test-Path (Join-Path $classDir 'DbCheck.class'))) {
        throw "DbCheck.class missing from $classDir - run .\Install-DbCheck.ps1"
    }
    $url = "jdbc:oracle:thin:@//$($db.host):$($db.port)/$($db.serviceName)"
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
    param($Config, [string]$StateDir, [int]$Count)
    if ($Count -le 0) { return @() }
    if (-not (Test-Path $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }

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

function Add-RunLogEntry {
    # Appends one row immediately (that is what makes -Resume possible after a
    # mid-run failure). UTF-8 without BOM.
    param([string]$Path, [hashtable]$Row)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    if (-not (Test-Path $Path)) {
        [System.IO.File]::AppendAllText($Path, (($HarnessRunLogColumns -join ',') + [Environment]::NewLine), $utf8)
    }
    $vals = @()
    foreach ($c in $HarnessRunLogColumns) {
        $v = ''
        if ($Row.ContainsKey($c)) { $v = [string]$Row[$c] }
        $vals += (ConvertTo-CsvField -Value $v)
    }
    [System.IO.File]::AppendAllText($Path, (($vals -join ',') + [Environment]::NewLine), $utf8)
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
    param($Config)
    $envPw = [Environment]::GetEnvironmentVariable('TMS_DB_PASSWORD')
    if ($envPw) { return $envPw }
    $target = 'TMS_DB'
    if ($Config) {
        $p = $Config.database.PSObject.Properties['credentialTarget']
        if ($p -and $p.Value) { $target = [string]$p.Value }
    }
    $credPw = Get-CredManPassword -Target $target
    if ($credPw) { return $credPw }
    if ($null -eq $script:HarnessDbPassword) {
        $script:HarnessDbPassword = Get-DbPasswordInteractive -User ([string]$Config.database.user)
    }
    return $script:HarnessDbPassword
}
