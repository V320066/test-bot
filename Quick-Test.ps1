<#
    Quick-Test.ps1        [build 4 - reviewed build 3]

    Generate one shipment's ADD + MODIFY, send them, and check the database - in one
    go, on demand. Separate from the batch harness; nothing here touches
    Generate-Payloads / Send-Payloads / Verify-Ids. Deliberately self-contained
    (no lib/ dependency) so it can be copied to the AVD alone.

    Every field defaults to whatever the baseline record already contains, so you
    only name the ones you want to change.

    Changes from build 3 (all fixes, no behaviour redesign):
      - $script:DbPassword is initialised (Set-StrictMode made the first
        Invoke-DbCheck call throw on the uninitialised variable)
      - -MessageDate now deterministically wins over the automatic
        PickupDate->DATE_197 stamp (hashtable key order made it a coin toss)
      - date validation no longer throws a confusing error when only one of
        pickup/delivery is supplied alongside -KeepBaselineDates
      - refuses to send if mq.queueManager looks like Production (*PR*)
      - the offline SQL printout chunks IN lists at 900 (Oracle caps at 1000)
      - unresolved {{TOKEN}}s in the rendered payload now fail instead of
        being sent
      - optional -DbPassword for non-interactive runs
      - auto ids now come from the SAME watermark as the batch harness
        (state/next_id.txt) so the two tools can never hand out the same
        shipment id; an old state/quick-next-id.txt is absorbed then retired
      - field edits apply in insertion order ([ordered]) so overlapping
        fields (PDCN slot vs its sub-fields) behave identically on 5.1 and 7
      - dates format/parse with InvariantCulture (a non-Gregorian default
        calendar would otherwise silently write wrong-year bytes)
      - the record baselines are read as STRICT UTF-8 and refused if they
        contain a newline
      - java classes dir comes from transportPaths.javaClassDir like the
        batch harness, not a hardcoded path

    Examples
    --------
      # one shipment, auto id, default values, 5s between ADD and MODIFY
      .\Quick-Test.ps1

      # pick the id and change a couple of fields on the MODIFY
      .\Quick-Test.ps1 -ShipmentId 90001234 -ModifyOrigin STL -ModifyDest STL

      # origin, destination, dates
      .\Quick-Test.ps1 -Origin CRTV -Destination 30500 `
                       -PickupDate 20260901 -DeliveryDate 20260903

      # alcoholic shipment (the non-alc flag off)
      .\Quick-Test.ps1 -NonAlc N

      # change weight on PDCN leg 1 between the ADD and the MODIFY
      .\Quick-Test.ps1 -AddPdcn1Units 24000 -AddPdcn1Pieces 20 `
                       -ModifyPdcn1Units 25000 -ModifyPdcn1Pieces 20

      # tight ordering - modify one second behind the add
      .\Quick-Test.ps1 -DelaySeconds 1

      # five shipments back to back
      .\Quick-Test.ps1 -Count 5

      # generate only, send nothing
      .\Quick-Test.ps1 -NoSend

      # just ask the database about ids you already sent
      .\Quick-Test.ps1 -CheckOnly -ShipmentId 90001234,90001235

    Anything set with -Add* applies to the ADD message, -Modify* to the MODIFY.
    A plain -Origin style switch applies to BOTH.
#>

[CmdletBinding()]
param(
    # ---- what to send -----------------------------------------------------
    [string[]] $ShipmentId,          # omit to allocate automatically
    [int]      $Count = 1,
    [int]      $DelaySeconds = 5,    # gap between ADD and MODIFY
    [string]   $Queue,               # default: config mq.queue
    [switch]   $BothQueues,          # send to LA and WM, separate id each

    # ---- domain fields, applied to both messages --------------------------
    [ValidateSet('STL','FCL','OHCO','CRTV','')]
    [string] $Origin = '',          # written to BOTH origin slots, padded to 4
    [ValidateSet('30500','21200','40920','13733','')]
    [string] $Destination = '',     # 5-digit numeric
    [string] $PickupDate,           # YYYYMMDD - written to occurrences 1 and 3
    [string] $DeliveryDate,         # YYYYMMDD - written to occurrences 2 and 4
    [ValidateSet('Y','N','')]
    [string] $NonAlc = '',          # Y = non-alcoholic, N = alcoholic
    [ValidateSet('Y','N','S','')]
    [string] $SameDayBeer = '',     # flag immediately after NonAlc
    [ValidateSet('T','R','')]
    [string] $ShippingMode = '',    # T or R - written to both slots
    [string] $Commodity,            # DRY / REEFER / DRYDRAFT
    [string] $Pdcn1Units = '2400', [string] $Pdcn1Pieces = '20',
    [string] $Pdcn2Units, [string] $Pdcn2Pieces,
    [string] $Pdcn3Units, [string] $Pdcn3Pieces,
    [string] $Pdcn4Units, [string] $Pdcn4Pieces,
    [string] $MessageDate,          # YYYYMMDD at offset 197 - see note below
    [string] $SecondNum, [string] $Num111, [string] $Status122,
    [string] $Code217, [string] $StatusText226,

    # Deliberately give the MODIFY a DIFFERENT shipment number from the ADD, to
    # test a modify against a shipment that was never created. Several of the real
    # sample pairs do exactly this.
    [string] $ModifyShipmentId,

    # Iterate every origin x destination in config.domain. One shipment each.
    [switch] $Matrix,

    # The business rule: every date must be in the future, and delivery must be
    # later than pickup. Enforced by default. Some historical samples violate it -
    # that is sample noise, not the rule. -AllowInvalidDates downgrades the checks
    # to warnings, for deliberately building a bad-date scenario.
    [switch] $AllowInvalidDates,

    # Leave the baseline's own dates alone. NOT the default: the baseline dates
    # are in the past, which most downstream checks will reject.
    [switch] $KeepBaselineDates,
    # How far ahead to place auto dates when none are given.
    [int] $PickupInDays = 7,
    [int] $DeliveryAfterPickupDays = 2,

    # ---- ADD-only overrides ----------------------------------------------
    [string] $AddOrigin, [string] $AddDestination, [string] $AddNonAlc,
    [string] $AddPickupDate, [string] $AddDeliveryDate,
    [string] $AddPdcn1Units, [string] $AddPdcn1Pieces,

    # ---- MODIFY-only overrides -------------------------------------------
    [string] $ModifyOrigin, [string] $ModifyDestination, [string] $ModifyNonAlc,
    [string] $ModifyPickupDate, [string] $ModifyDeliveryDate,
    [string] $ModifyPdcn1Units, [string] $ModifyPdcn1Pieces,

    # ---- free-form, for anything not named above --------------------------
    # e.g. -AddRaw "NUMERIC_40=12345;CODE_217=ZZ"
    [string] $Raw, [string] $AddRaw, [string] $ModifyRaw,

    # ---- behaviour --------------------------------------------------------
    [switch] $NoSend,
    [switch] $NoCheck,
    [switch] $CheckOnly,
    [int]    $CheckAfterSeconds = 60,    # 60 s after the MODIFY before the check (owner, 2026-09-29: "wait 60 secs in single tests after each stage"; 90 from 2026-09-24 evening); the regression run keeps its 240 s waits
    [string] $DbPassword,            # skip the prompt (automation)

    [string] $ConfigPath = '',
    [string] $OutDir     = '',

    # Where the shared id watermark lives. Defaults to the real state/ folder,
    # which is the point - Quick-Test and Generate-Payloads must draw from the
    # SAME watermark so they can never hand out the same shipment id. Override
    # it only to sandbox a run (the test suite does, so a suite run no longer
    # burns real ids off the live watermark).
    [string] $StateDir   = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'out/quick' }
if (-not $StateDir) { $StateDir = Join-Path $PSScriptRoot 'state' }

# Script-scope state referenced before first assignment - StrictMode requires
# these to exist.
$script:JavaCp = $null
$script:DbPassword = $null
if ($DbPassword) { $script:DbPassword = $DbPassword }

# Native programs write to stderr routinely; with ErrorActionPreference = Stop
# PowerShell turns that into a terminating error. Route every external call here.
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments, [string]$StdIn)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $prevConsoleIn = $null
    try {
        if ($PSBoundParameters.ContainsKey('StdIn')) {
            # 5.1 encodes pipeline input to native programs with $OutputEncoding
            # (default ASCII). DbCheck reads stdin as UTF-8 - match it.
            $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
            # And .NET builds the child's stdin StreamWriter from
            # [Console]::InputEncoding with AutoFlush on, so it writes that
            # encoding's PREAMBLE before our payload. Here that is UTF-8 WITH
            # BOM, which prefixed the Oracle password with U+FEFF and produced
            # ORA-01017 for a correct password. Use a preamble-free UTF-8.
            try {
                $prevConsoleIn = [Console]::InputEncoding
                [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
            } catch {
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

$cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json

# =============================================================== run log
# Self-contained copies of the lib's logging helpers (this script must stay
# copyable on its own). One line per MQ put (with the returned message id) and
# per DB query, under config logging.dir. Credentials are NEVER logged.
function Get-QtLogSetting {
    param([string]$Name, $Default)
    $lp = $cfg.PSObject.Properties['logging']
    if ($lp -and $lp.Value) {
        $p = $lp.Value.PSObject.Properties[$Name]
        if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { return $p.Value }
    }
    return $Default
}

function Get-QtTruncated {
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    # One log entry = one line: flatten any newlines in the logged text.
    $Text = $Text.Replace("`r", ' ').Replace("`n", ' ')
    $max = [int](Get-QtLogSetting -Name 'payloadTruncateLength' -Default 200)
    if ($max -le 0) { return "[body omitted - $($Text.Length) chars]" }
    if ($Text.Length -gt $max) { return ($Text.Substring(0, $max) + "...[truncated, $($Text.Length) chars total]") }
    return $Text
}

function Write-QtLog {
    # Logging must never break a send - failures degrade to a warning.
    param([string]$Message)
    try {
        $dir = [string](Get-QtLogSetting -Name 'dir' -Default 'logs')
        if (-not [System.IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $PSScriptRoot $dir }
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $path = Join-Path $dir ('harness-' + [datetime]::UtcNow.ToString('yyyyMMdd') + '.log')
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $stamp = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        [System.IO.File]::AppendAllText($path, ($stamp + '  ' + $Message + [Environment]::NewLine), $utf8)
    } catch {
        Write-Host "  warning: could not write run log: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Get-QtCredManPassword {
    # Windows Credential Manager lookup (generic credential, as created by
    # cmdkey /generic:<target> /user:<user> /pass). $null when absent or the
    # API is unavailable (Mac dev box) - the caller falls through to a prompt.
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

Write-Host ''
Write-Host 'Quick-Test  [build 4 - generate -> send -> check]' -ForegroundColor White
Write-Host ''

# =============================================================== field map
$fieldMap = @{}
foreach ($f in Import-Csv -Path (Join-Path $PSScriptRoot 'fieldmap.csv')) {
    if ([string]::IsNullOrWhiteSpace($f.field)) { continue }
    if ([int]$f.length -le 0) { continue }
    $padRaw = if ($f.PSObject.Properties.Name -contains 'pad') { [string]$f.pad } else { ' ' }
    $fieldMap[$f.field.Trim()] = @{
        Offset  = [int]$f.offset
        Length  = [int]$f.length
        Justify = $(if ($f.justify) { $f.justify.Trim().ToUpper() } else { 'L' })
        Pad     = $(if ($padRaw.Length -ge 1) { $padRaw[0] } else { ' ' })
    }
}

function Set-Field {
    param([string]$Record, [string]$Name, [string]$Value)
    if (-not $fieldMap.ContainsKey($Name)) { throw "Field '$Name' is not in fieldmap.csv." }
    $f   = $fieldMap[$Name]
    $off = $f.Offset - 1
    if ($Value.Length -gt $f.Length) {
        throw "Value '$Value' is $($Value.Length) chars but $Name is $($f.Length)."
    }
    $padded = if ($f.Justify -eq 'R') { $Value.PadLeft($f.Length, $f.Pad) }
              else                    { $Value.PadRight($f.Length, $f.Pad) }
    return $Record.Substring(0, $off) + $padded + $Record.Substring($off + $f.Length)
}

function Add-Overrides {
    param([System.Collections.IDictionary]$Target, [string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    foreach ($pair in $Text.Split(';')) {
        if ([string]::IsNullOrWhiteSpace($pair)) { continue }
        $eq = $pair.IndexOf('=')
        if ($eq -lt 1) { throw "Malformed override '$pair' (expected FIELD=VALUE)" }
        $Target[$pair.Substring(0, $eq).Trim()] = $pair.Substring($eq + 1)
    }
}

# ---- dates -------------------------------------------------------------
# Pickup lands on occurrences 1 and 3, delivery on 2 and 4. Each of those fields
# covers only the YYYYMMDD portion of its 14-char timestamp, so the HHMMSS in the
# baseline is preserved untouched.
function Write-DateIssue {
    param([string]$Message)
    if (-not $AllowInvalidDates) {
        throw "$Message  (use -AllowInvalidDates if this is deliberate)"
    }
    Write-Host "  warning: $Message" -ForegroundColor Yellow
}

# InvariantCulture throughout: with a non-Gregorian default calendar the
# culture-sensitive form would silently write wrong-year bytes into the record.
$Invariant = [System.Globalization.CultureInfo]::InvariantCulture

function Test-FutureDate {
    param([string]$Value, [string]$Label)
    if ($Value -notmatch '^\d{8}$') { throw "$Label must be YYYYMMDD, got '$Value'." }
    $d = [datetime]::ParseExact($Value, 'yyyyMMdd', $Invariant)
    if ($d -le (Get-Date).Date) {
        Write-DateIssue "$Label ($Value) is not in the future."
    }
    return $d
}

if (-not $KeepBaselineDates) {
    if (-not $PickupDate)   { $PickupDate   = (Get-Date).Date.AddDays($PickupInDays).ToString('yyyyMMdd', $Invariant) }
    if (-not $DeliveryDate) {
        $p = [datetime]::ParseExact($PickupDate, 'yyyyMMdd', $Invariant)
        $DeliveryDate = $p.AddDays($DeliveryAfterPickupDays).ToString('yyyyMMdd', $Invariant)
    }
}
if ($PickupDate -or $DeliveryDate) {
    $pd = $null; $dd = $null
    if ($PickupDate)   { $pd = Test-FutureDate -Value $PickupDate   -Label 'PickupDate' }
    if ($DeliveryDate) { $dd = Test-FutureDate -Value $DeliveryDate -Label 'DeliveryDate' }
    if ($pd -and $dd) {
        if ($dd -lt $pd) { Write-DateIssue "DeliveryDate ($DeliveryDate) is before PickupDate ($PickupDate)." }
        if ($dd -eq $pd) { Write-DateIssue "DeliveryDate equals PickupDate ($PickupDate) - delivery should be later." }
    }
    Write-Host "Dates: pickup $PickupDate  delivery $DeliveryDate" -ForegroundColor DarkGray
}

# PDCN units are stored x10 in a 6-digit field: 2400 units -> "024000". Pieces are
# the 3-digit integer part before the decimal: 20 -> "020". Confirmed against all
# 29 sample payloads (019600/020 = 1960 units, 018940/022 = 1894, 001000/001 = 100).
# Use -Raw "PDCN1_UNITS=024000" to write a field literally instead.
function Format-Units {
    param([string]$Value)
    if ($Value -notmatch '^\d+(\.\d+)?$') { throw "Units '$Value' must be numeric." }
    $scaled = [long][math]::Round([double]$Value * 10)
    if ($scaled -gt 999999) { throw "Units '$Value' does not fit the 6-digit field." }
    return $scaled.ToString('000000')
}
function Format-Pieces {
    param([string]$Value)
    if ($Value -notmatch '^\d+$') { throw "Pieces '$Value' must be a whole number." }
    if ([int]$Value -gt 999) { throw "Pieces '$Value' does not fit the 3-digit field." }
    return ([int]$Value).ToString('000')
}
foreach ($n in 1..4) {
    foreach ($prefix in @('', 'Add', 'Modify')) {
        foreach ($kind in @('Units','Pieces')) {
            $name = "$prefix" + "Pdcn$n$kind"
            $val  = Get-Variable -Name $name -ValueOnly -ErrorAction SilentlyContinue
            if ($val) {
                $formatted = if ($kind -eq 'Units') { Format-Units $val } else { Format-Pieces $val }
                Set-Variable -Name $name -Value $formatted
            }
        }
    }
}

# Named parameter -> field name(s). A value may map to more than one field:
# the origin appears twice and must match, pickup and delivery each appear twice.
$common = @{
    Origin       = @('ORIGIN_1','ORIGIN_2')
    Destination  = @('DESTINATION')
    PickupDate   = @('PICKUP_DATE_1','PICKUP_DATE_2','DATE_197')
    DeliveryDate = @('DELIVERY_DATE_1','DELIVERY_DATE_2')
    NonAlc       = @('NON_ALC_FLAG')
    SameDayBeer  = @('SAME_DAY_BEER_FLAG')
    ShippingMode = @('SHIP_MODE_1')
    Pdcn1Units   = @('PDCN1_UNITS');  Pdcn1Pieces = @('PDCN1_PIECES')
    Pdcn2Units   = @('PDCN2_UNITS');  Pdcn2Pieces = @('PDCN2_PIECES')
    Pdcn3Units   = @('PDCN3_UNITS');  Pdcn3Pieces = @('PDCN3_PIECES')
    Pdcn4Units   = @('PDCN4_UNITS');  Pdcn4Pieces = @('PDCN4_PIECES')
    SecondNum    = @('SECOND_NUM');   Num111      = @('NUM_111')
    Status122    = @('STATUS_122');   Code217     = @('CODE_217')
    StatusText226= @('STATUS_TEXT_226')
}
$perType = @{
    Origin       = @('ORIGIN_1','ORIGIN_2')
    Destination  = @('DESTINATION')
    NonAlc       = @('NON_ALC_FLAG')
    PickupDate   = @('PICKUP_DATE_1','PICKUP_DATE_2')
    DeliveryDate = @('DELIVERY_DATE_1','DELIVERY_DATE_2')
    Pdcn1Units   = @('PDCN1_UNITS');  Pdcn1Pieces = @('PDCN1_PIECES')
}

# [ordered]: fields apply in insertion order (last write wins), so overlapping
# fields - a PDCN slot vs its sub-fields - behave identically on 5.1 and 7.
# Plain hashtable enumeration order differs between the two engines.
$addFields = [ordered]@{}
$modFields = [ordered]@{}
foreach ($k in $common.Keys) {
    $v = Get-Variable -Name $k -ValueOnly -ErrorAction SilentlyContinue
    if ($v) { foreach ($f in $common[$k]) { $addFields[$f] = $v; $modFields[$f] = $v } }
}
foreach ($k in $perType.Keys) {
    $a = Get-Variable -Name "Add$k"    -ValueOnly -ErrorAction SilentlyContinue
    $m = Get-Variable -Name "Modify$k" -ValueOnly -ErrorAction SilentlyContinue
    if ($a) { foreach ($f in $perType[$k]) { $addFields[$f] = $a } }
    if ($m) { foreach ($f in $perType[$k]) { $modFields[$f] = $m } }
}
# DATE_197 looks like a message/transaction date; by default it tracks the
# pickup date (set above via the PickupDate mapping), and an explicit
# -MessageDate always wins. This assignment is AFTER the loops on purpose -
# hashtable key order is not deterministic, so the override must not depend
# on it. See TODO.md: DATE_197's true rule is still an open question.
if ($MessageDate) { $addFields['DATE_197'] = $MessageDate; $modFields['DATE_197'] = $MessageDate }
# ShippingMode and Commodity each occupy two fields of different widths, so they
# are expanded here rather than through the one-value-many-fields table above.
foreach ($set in @(@{F=$addFields; M=$ShippingMode}, @{F=$modFields; M=$ShippingMode})) {
    if ($set.M) { $set.F['SHIP_MODE_2'] = "$($set.M)$($set.M)" }
}
if ($Commodity) {
    foreach ($f in @($addFields, $modFields)) {
        $f['COMMODITY_TEXT'] = $Commodity
        $f['COMMODITY_CODE'] = $Commodity.Substring(0,1)
    }
}

Add-Overrides -Target $addFields -Text $Raw
Add-Overrides -Target $modFields -Text $Raw
Add-Overrides -Target $addFields -Text $AddRaw
Add-Overrides -Target $modFields -Text $ModifyRaw

# =============================================================== shipment ids
function Get-AutoId {
    # Shares the batch harness's watermark (state/next_id.txt) so Quick-Test
    # and Generate-Payloads can never hand out the same shipment id. The
    # pre-build-4 state/quick-next-id.txt is absorbed (higher value wins) and
    # retired. The watermark is advanced BEFORE the id is used - ids are
    # burned at allocation, never recycled.
    $statePath  = Join-Path $StateDir 'next_id.txt'
    $legacyPath = Join-Path $StateDir 'quick-next-id.txt'
    New-Item -ItemType Directory -Force -Path (Split-Path $statePath) | Out-Null
    $n = [int]$cfg.idAllocation.start
    if (Test-Path $statePath) {
        # Interpolation guards the zero-byte-file case (Get-Content -Raw
        # yields AutomationNull there, which even a [string] cast preserves).
        $raw = "$(Get-Content $statePath -Raw)".Trim()
        if ($raw -match '^\d+$') { $n = [int]$raw }
        else { throw "watermark file $statePath is corrupt or empty ('$raw') - fix or delete it" }
    }
    if (Test-Path $legacyPath) {
        $raw = "$(Get-Content $legacyPath -Raw)".Trim()
        if ($raw -match '^\d+$' -and [int]$raw -gt $n) { $n = [int]$raw }
        Remove-Item -Path $legacyPath -Force
    }
    if ($n -gt [int]$cfg.idAllocation.max) { throw 'id watermark exceeded idAllocation.max' }
    Set-Content -Path $statePath -Value ($n + 1) -Encoding ASCII
    return $n.ToString('00000000')
}

$targets = @()
if ($BothQueues) { $targets = @($cfg.routing.bothQueues) }
elseif ($Queue)  { $targets = @($Queue) }
else             { $targets = @([string]$cfg.mq.queue) }

$plan = @()
if ($Matrix) {
    $origins = @($cfg.domain.origins)
    $dests   = @($cfg.domain.destinations)
    Write-Host "Matrix: $($origins.Count) origin(s) x $($dests.Count) destination(s) = $($origins.Count * $dests.Count) shipments" -ForegroundColor Cyan
    foreach ($o in $origins) {
        foreach ($d in $dests) {
            foreach ($t in $targets) {
                $plan += [pscustomobject]@{ Id = (Get-AutoId); Queue = $t; Origin = $o; Destination = $d }
            }
        }
    }
}
elseif ($ShipmentId) {
    foreach ($id in $ShipmentId) {
        foreach ($t in $targets) { $plan += [pscustomobject]@{ Id = $id; Queue = $t; Origin = $null; Destination = $null } }
    }
} else {
    for ($i = 0; $i -lt $Count; $i++) {
        foreach ($t in $targets) { $plan += [pscustomobject]@{ Id = (Get-AutoId); Queue = $t; Origin = $null; Destination = $null } }
    }
}
if ($plan.Count -eq 0) { throw 'Nothing to generate - check -Count / -ShipmentId.' }

# =============================================================== database
# Class dir shared with the batch harness - from config, resolved against the
# script folder when relative (default 'java/classes').
function Get-ClassDir {
    $d = [string]$cfg.transportPaths.javaClassDir
    if (-not $d) { $d = 'java/classes' }
    if ([System.IO.Path]::IsPathRooted($d)) { return $d }
    return (Join-Path $PSScriptRoot $d)
}

function Invoke-DbCheck {
    param([string[]]$Ids)

    $Ids = @($Ids | ForEach-Object { "$_" } | Where-Object { $_ })
    if ($Ids.Count -eq 0) { Write-Host 'No ids to check.' -ForegroundColor Yellow; return }

    $db = $cfg.database
    $table  = if ($db.schema) { "$($db.schema).$($db.shipmentTable)" } else { [string]$db.shipmentTable }
    $column = [string]$db.legacyIdColumn
    $url    = "jdbc:oracle:thin:@//$($db.host):$($db.port)/$($db.serviceName)"

    # COMM_DTL.MSG_ID stores the shipment number with a leading zero, so look
    # up prefix + id. Absent/blank in older configs = ids used verbatim.
    $prefix = ''
    $pp = $db.PSObject.Properties['legacyIdPrefix']
    if ($pp -and $null -ne $pp.Value) { $prefix = [string]$pp.Value }
    $lookupIds = @($Ids | ForEach-Object { "$prefix$_" })

    Write-Host ''
    Write-Host "Checking $table.$column for $($Ids.Count) id(s)" -ForegroundColor Cyan

    $jdbcJar = [string]$db.oracleJdbcJar
    if (-not $jdbcJar -or -not (Test-Path $jdbcJar)) {
        Write-Host ''
        Write-Host 'No Oracle JDBC jar configured, so here is the query to run in SQL Developer:' -ForegroundColor Yellow
        Write-Host ''
        # Oracle caps IN lists at 1000 expressions - chunk at 900 and OR the groups.
        $groups = @()
        for ($ci = 0; $ci -lt $lookupIds.Count; $ci += 900) {
            $ce = [Math]::Min($ci + 900, $lookupIds.Count) - 1
            $groups += "$column IN (" + ((@($lookupIds[$ci..$ce]) | ForEach-Object { "'$_'" }) -join ', ') + ")"
        }
        Write-Host "  SELECT $column FROM $table WHERE $($groups -join ' OR ');" -ForegroundColor White
        Write-QtLog ("DB QUERY (offline SQL emitted) table=$table column=$column idCount=$($lookupIds.Count) sql=" + (Get-QtTruncated -Text "SELECT $column FROM $table WHERE $($groups -join ' OR ');"))
        Write-Host ''
        Write-Host 'Set database.oracleJdbcJar in config.json to run it from here instead.' -ForegroundColor DarkGray
        Write-Host 'SQL Developer ships one - look for ojdbc*.jar under its install folder.' -ForegroundColor DarkGray
        return
    }

    $javaExe  = [string]$cfg.transportPaths.javaExe
    if ($db.javaExe) { $javaExe = [string]$db.javaExe }   # ojdbc8+ needs a newer JRE
    $classDir = Get-ClassDir
    if (-not (Test-Path (Join-Path $classDir 'DbCheck.class'))) {
        throw "DbCheck.class missing from $classDir - run .\Install-DbCheck.ps1"
    }

    # Password resolution, in this order: 1) TMS_DB_PASSWORD environment
    # variable, 2) Windows Credential Manager (database.credentialTarget,
    # default TMS_DB), 3) interactive prompt cached for this session only.
    # Never written to disk, never logged. -DbPassword bypasses the chain.
    if (-not $script:DbPassword) {
        $envPw = [Environment]::GetEnvironmentVariable('TMS_DB_PASSWORD')
        if ($envPw) { $script:DbPassword = $envPw }
    }
    if (-not $script:DbPassword) {
        $target = 'TMS_DB'
        $tp = $db.PSObject.Properties['credentialTarget']
        if ($tp -and $tp.Value) { $target = [string]$tp.Value }
        $script:DbPassword = Get-QtCredManPassword -Target $target
    }
    if (-not $script:DbPassword) {
        $sec = Read-Host "Oracle password for $($db.user)" -AsSecureString
        $b   = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        $script:DbPassword = [Runtime.InteropServices.Marshal]::PtrToStringAuto($b)
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
    }

    $cp = @($jdbcJar, $classDir) -join [IO.Path]::PathSeparator
    # Run log: every DB query. The password travels via stdin and is
    # deliberately absent from this line.
    Write-QtLog ("DB QUERY url=$url user=$($db.user) table=$table column=$column idCount=$($lookupIds.Count) ids=" + (Get-QtTruncated -Text ($lookupIds -join ',')))
    $r = Invoke-Native -Exe $javaExe -StdIn $script:DbPassword `
            -Arguments (@('-cp', $cp, 'DbCheck', $url, [string]$db.user, $table, $column) + $lookupIds)

    $qtFound = 0; $qtMissing = 0
    foreach ($line in $r.Output) {
        if ($line -like 'FOUND*') { $qtFound++ } elseif ($line -like 'MISSING*') { $qtMissing++ }
        $colour = if ($line -like 'FOUND*') { 'Green' } elseif ($line -like 'MISSING*') { 'Yellow' } else { 'Gray' }
        Write-Host "  $line" -ForegroundColor $colour
    }
    if ($r.ExitCode -ne 0) {
        Write-QtLog ("DB QUERY FAIL exit=$($r.ExitCode) detail=" + (Get-QtTruncated -Text ($r.Output -join ' ')))
    } else {
        Write-QtLog ("DB QUERY OK table=$table found=$qtFound missing=$qtMissing")
    }
}

if ($CheckOnly) {
    if (-not $ShipmentId) { throw '-CheckOnly needs -ShipmentId.' }
    Invoke-DbCheck -Ids @($ShipmentId)
    Write-Host ''
    return
}

# =============================================================== generate
# Strict UTF-8: a mis-encoded baseline must fail loudly, never silently decode
# with replacement characters.
$strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
$baseModify = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'templates/record-baseline.txt'), $strictUtf8)
$baseAddPath = Join-Path $PSScriptRoot 'templates/record-baseline-add.txt'
$baseAdd = if (Test-Path $baseAddPath) { [System.IO.File]::ReadAllText($baseAddPath, $strictUtf8) } else { $baseModify }
# A newline anywhere in a baseline would silently become part of every record.
if ($baseModify -match '[\r\n]' -or $baseAdd -match '[\r\n]') {
    throw 'A record baseline contains a newline - the record must be one line with no trailing newline. Re-import it with Import-Sample.ps1.'
}

$envelope = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'templates/envelope.xml')).TrimEnd("`r","`n")
$stamp    = Get-Date -Format 'yyyyMMdd-HHmmss'
$runDir   = Join-Path $OutDir $stamp
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

function New-Payload {
    param([string]$Baseline, [System.Collections.IDictionary]$Fields, [string]$Id, [string]$Action)

    $rec = $Baseline
    # The 8-digit shipment number appears twice and the two must match.
    $rec = Set-Field -Record $rec -Name 'SHIP_NUM_A' -Value $Id
    $rec = Set-Field -Record $rec -Name 'SHIP_NUM_B' -Value $Id
    foreach ($k in $Fields.Keys) { $rec = Set-Field -Record $rec -Name $k -Value ([string]$Fields[$k]) }

    if ($rec.Length -ne $Baseline.Length) {
        throw "Record length changed from $($Baseline.Length) to $($rec.Length) - an edit altered the record width."
    }

    $esc = $rec.Replace('&','&amp;').Replace('<','&lt;').Replace('>','&gt;')
    $xml = $envelope.
        Replace('{{SENDER_ID}}',      [string]$cfg.envelope.senderId).
        Replace('{{DESTINATION_ID}}', [string]$cfg.envelope.destinationId).
        Replace('{{ACTION}}',         $Action).
        Replace('{{DATA}}',           $esc)
    # Guardrail: nothing unresolved may survive into a sent payload.
    $left = [regex]::Match($xml, '\{\{[^{}]*\}\}')
    if ($left.Success) { throw "Unresolved token $($left.Value) in rendered payload." }
    return $xml
}

# =============================================================== send
function Send-One {
    param([string]$PayloadPath, [string]$QueueName)

    # Never target a *PR* or *BPR101 queue manager - those are Production.
    if ([string]$cfg.mq.queueManager -like '*PR*') {
        throw "Queue manager '$($cfg.mq.queueManager)' looks like PRODUCTION (*PR*). Refusing to send."
    }

    if (-not $script:JavaCp) {
        $mqRoot = [string]$cfg.transportPaths.mqRoot
        $jars = @(Get-ChildItem $mqRoot -Recurse -Filter '*.jar' -EA SilentlyContinue |
                  Where-Object { $_.FullName -like '*com.ibm.mq*' } |
                  Select-Object -ExpandProperty FullName)
        if ($cfg.transportPaths.extraJars) { $jars += @($cfg.transportPaths.extraJars | Where-Object { $_ }) }
        $classDir = Get-ClassDir
        if (-not (Test-Path (Join-Path $classDir 'MqPut.class'))) {
            throw "MqPut.class missing from $classDir - run java\Bootstrap-AVD.ps1 first."
        }
        $script:JavaCp = (@($jars) + @($classDir)) -join [IO.Path]::PathSeparator
    }

    $user = if ($cfg.mq.user) { [string]$cfg.mq.user } else { '-' }
    $r = Invoke-Native -Exe ([string]$cfg.transportPaths.javaExe) -Arguments @(
            '-cp', $script:JavaCp, 'MqPut',
            [string]$cfg.mq.queueManager, [string]$cfg.mq.host, [string]$cfg.mq.port,
            [string]$cfg.mq.channel, [string]$cfg.mq.characterSet, $user,
            $QueueName, $PayloadPath)

    $text = ($r.Output -join ' ')
    # Run log: every put, with the returned message id and a truncated body.
    $bodyLog = ''
    try {
        $bodyLog = Get-QtTruncated -Text ([System.IO.File]::ReadAllText($PayloadPath, (New-Object System.Text.UTF8Encoding($false))))
    } catch { $bodyLog = "[unreadable: $($_.Exception.Message)]" }
    if ($r.ExitCode -ne 0) {
        Write-QtLog ("MQ PUT FAIL qmgr=$($cfg.mq.queueManager) queue=$QueueName file=$PayloadPath error=$text body=$bodyLog")
        throw "put failed: $text"
    }
    $m = [regex]::Match($text, 'OK\s+([0-9a-fA-F]+)')
    $msgId = $(if ($m.Success) { $m.Groups[1].Value } else { '' })
    Write-QtLog ("MQ PUT OK qmgr=$($cfg.mq.queueManager) queue=$QueueName msgid=$msgId file=$PayloadPath body=$bodyLog")
    return $msgId
}

$sentIds = @()
$n = 0
foreach ($item in $plan) {
    $n++
    $id = $item.Id
    $label = "[{0}/{1}] shipment {2}" -f $n, $plan.Count, $id
    if ($item.Origin)      { $label += " origin $($item.Origin)" }
    if ($item.Destination) { $label += " dest $($item.Destination)" }
    Write-Host "$label -> $($item.Queue)" -ForegroundColor White

    # Matrix mode sets origin and destination per shipment; merge them in without
    # disturbing whatever the caller specified. [ordered] preserves apply order.
    $addF = [ordered]@{}; foreach ($k in $addFields.Keys) { $addF[$k] = $addFields[$k] }
    $modF = [ordered]@{}; foreach ($k in $modFields.Keys) { $modF[$k] = $modFields[$k] }
    if ($item.Origin) {
        foreach ($f in @('ORIGIN_1','ORIGIN_2')) { $addF[$f] = $item.Origin; $modF[$f] = $item.Origin }
    }
    if ($item.Destination) { $addF['DESTINATION'] = $item.Destination; $modF['DESTINATION'] = $item.Destination }

    # A MODIFY may deliberately carry a different shipment number from its ADD -
    # that is the "modify a shipment that was never created" scenario.
    $modId = if ($ModifyShipmentId) { $ModifyShipmentId } else { $id }

    $addXml = New-Payload -Baseline $baseAdd    -Fields $addF -Id $id     -Action ([string]$cfg.envelope.actionAdd)
    $modXml = New-Payload -Baseline $baseModify -Fields $modF -Id $modId  -Action ([string]$cfg.envelope.actionModify)

    $addPath = Join-Path $runDir "$id`_ADD.xml"
    $modPath = Join-Path $runDir "$modId`_MODIFY.xml"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($addPath, $addXml, $utf8)
    [System.IO.File]::WriteAllText($modPath, $modXml, $utf8)
    Write-Host "        generated $(Split-Path $addPath -Leaf), $(Split-Path $modPath -Leaf)" -ForegroundColor DarkGray

    if ($NoSend) { $sentIds += $id; continue }

    $msgId = Send-One -PayloadPath $addPath -QueueName $item.Queue
    Write-Host "        ADD    sent  msgid $msgId" -ForegroundColor Green

    if ($DelaySeconds -gt 0) {
        Write-Host "        waiting $DelaySeconds s..." -ForegroundColor DarkGray
        Start-Sleep -Seconds $DelaySeconds
    }

    $msgId = Send-One -PayloadPath $modPath -QueueName $item.Queue
    Write-Host "        MODIFY sent  msgid $msgId" -ForegroundColor Green

    $sentIds += $id
    if ($modId -ne $id) { $sentIds += $modId }
}

Write-Host ''
Write-Host "Payloads: $runDir" -ForegroundColor Cyan

if ($NoSend) {
    Write-Host 'Generated only - nothing sent.' -ForegroundColor Yellow
    Write-Host ''
    return
}

# =============================================================== check
if (-not $NoCheck) {
    if ($CheckAfterSeconds -gt 0) {
        Write-Host ''
        Write-Host "Waiting $CheckAfterSeconds s for downstream processing..." -ForegroundColor DarkGray
        Start-Sleep -Seconds $CheckAfterSeconds
    }
    Invoke-DbCheck -Ids ($sentIds | Select-Object -Unique)
}

Write-Host ''
if ($sentIds.Count -gt 0) {
    Write-Host 'Re-check any id later with:' -ForegroundColor DarkGray
    Write-Host "  .\Quick-Test.ps1 -CheckOnly -ShipmentId $($sentIds[0])" -ForegroundColor DarkGray
}
Write-Host ''
