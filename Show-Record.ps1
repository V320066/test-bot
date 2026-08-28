<#
    Show-Record.ps1

    Field-map verification and offset ruler for a record. Use it after
    importing a real sample to confirm every fieldmap.csv offset lands where
    it should - especially the rows marked UNVERIFIED.

    Shows every mapped field with its current value (spaces rendered as
    middle dots so a padding mistake is visible), then runs the cross-field
    checks: the shipment number and origin pairs must match, dates must be
    YYYYMMDD, populated 139-layout PDCN slots must be internally coherent.

    Examples
      .\Show-Record.ps1                                  # the baseline
      .\Show-Record.ps1 -PayloadPath out\run-x\001_...xml # record inside a payload
      .\Show-Record.ps1 -Ruler                           # offset ruler dump
      .\Show-Record.ps1 -Field ORIGIN_1,ORIGIN_2,DESTINATION
#>
[CmdletBinding()]
param(
    [string]   $RecordPath   = '',
    [string]   $PayloadPath  = '',
    [string]   $FieldMapPath = '',
    [string]   $TemplatesDir = '',
    [string[]] $Field        = @(),
    [switch]   $Ruler,
    [ValidateRange(1, 1000)]
    [int]      $RulerWidth   = 100,
    [switch]   $PassThru        # emit the issues list (for tests/scripting)
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so these paths default HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $FieldMapPath) { $FieldMapPath = Join-Path $PSScriptRoot 'fieldmap.csv' }
if (-not $TemplatesDir) { $TemplatesDir = Join-Path $PSScriptRoot 'templates' }
. (Join-Path $PSScriptRoot 'lib/Harness.Common.ps1')

$fieldMap = Import-HarnessFieldMap -Path $FieldMapPath

$record = ''
$source = ''
if ($PayloadPath) {
    if (-not (Test-Path $PayloadPath)) { throw "payload not found: $PayloadPath" }
    $record = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText($PayloadPath))
    $source = $PayloadPath
} else {
    if (-not $RecordPath) { $RecordPath = Join-Path $TemplatesDir 'record-baseline.txt' }
    if (-not (Test-Path $RecordPath)) { throw "record not found: $RecordPath" }
    $record = [System.IO.File]::ReadAllText($RecordPath)
    $source = $RecordPath
}

function Show-Value {
    param([string]$Value)
    return ($Value.Replace(' ', [char]0x00B7))   # middle dot for spaces
}

Write-Host ''
Write-Host "Show-Record  $source" -ForegroundColor White
Write-Host "  length: $($record.Length) chars" -ForegroundColor DarkGray
Write-Host ''

# ---------------------------------------------------------------- field table
$names = @($fieldMap.Keys | Sort-Object { $fieldMap[$_].Offset }, { $_ })
if ($Field.Count -gt 0) {
    $wanted = @{}
    foreach ($f in $Field) { $wanted[$f.Trim()] = $true }
    $names = @($names | Where-Object { $wanted.ContainsKey($_) })
}

Write-Host ("  {0,-20} {1,5} {2,4}  {3}" -f 'FIELD', 'OFF', 'LEN', 'VALUE (spaces shown as dots)') -ForegroundColor White
foreach ($n in $names) {
    $f = $fieldMap[$n]
    if (($f.Offset - 1 + $f.Length) -gt $record.Length) {
        Write-Host ("  {0,-20} {1,5} {2,4}  <past end of record>" -f $n, $f.Offset, $f.Length) -ForegroundColor Red
        continue
    }
    $v = $record.Substring($f.Offset - 1, $f.Length)
    Write-Host ("  {0,-20} {1,5} {2,4}  [{3}]" -f $n, $f.Offset, $f.Length, (Show-Value $v)) -ForegroundColor Gray
}

# ---------------------------------------------------------------- cross-checks
$issues = @()
function Get-F {
    # $null when the field lies past the end of a short/truncated record -
    # each check reports that as an issue instead of crashing mid-report.
    param([string]$Name)
    $f = $fieldMap[$Name]
    if (($f.Offset - 1 + $f.Length) -gt $record.Length) { return $null }
    return $record.Substring($f.Offset - 1, $f.Length)
}

if ($fieldMap.ContainsKey('SHIP_NUM_A') -and $fieldMap.ContainsKey('SHIP_NUM_B')) {
    $a = Get-F 'SHIP_NUM_A'; $b = Get-F 'SHIP_NUM_B'
    if ($null -eq $a -or $null -eq $b) { $issues += 'record too short for the shipment number fields' }
    elseif ($a -cne $b) { $issues += "SHIP_NUM_A [$a] != SHIP_NUM_B [$b] - they must always match" }
}
if ($fieldMap.ContainsKey('ORIGIN_1') -and $fieldMap.ContainsKey('ORIGIN_2')) {
    $a = Get-F 'ORIGIN_1'; $b = Get-F 'ORIGIN_2'
    if ($null -eq $a -or $null -eq $b) { $issues += 'record too short for the origin fields' }
    elseif ($a -cne $b) { $issues += "ORIGIN_1 [$a] != ORIGIN_2 [$b] - they must always match" }
}
foreach ($n in @('PICKUP_DATE_1','DELIVERY_DATE_1','PICKUP_DATE_2','DELIVERY_DATE_2','DATE_197')) {
    if (-not $fieldMap.ContainsKey($n)) { continue }
    $v = Get-F $n
    if ($null -eq $v) { $issues += "$n extends past the end of this $($record.Length)-char record"; continue }
    if ($v -notmatch '^\d{8}$') { $issues += "$n [$v] is not YYYYMMDD" }
    else {
        try { [void][datetime]::ParseExact($v, 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture) }
        catch { $issues += "$n [$v] does not parse as a date" }
    }
}
foreach ($slot in 1..4) {
    $slotName = "PDCN${slot}_SLOT"
    if (-not $fieldMap.ContainsKey($slotName)) { continue }
    $v = Get-F $slotName
    if ($null -eq $v) { $issues += "$slotName extends past the end of this $($record.Length)-char record"; continue }
    if ($v.Trim().Length -eq 0) { continue }   # empty slot - leg count varies
    $type = Get-F "PDCN${slot}_TYPE"
    if ($type -cne '139') {
        Write-Host "  note: PDCN$slot segment type is [$type] - internal layout unverified for non-139 slots" -ForegroundColor Yellow
        continue
    }
    $units = Get-F "PDCN${slot}_UNITS"
    $dec   = Get-F "PDCN${slot}_DECIMAL"
    $end   = Get-F "PDCN${slot}_END"
    if ($units -notmatch '^\d{6}$') { $issues += "PDCN${slot}_UNITS [$units] is not 6 digits" }
    if ($dec -notmatch '^\d{3}\.\d{6}$') { $issues += "PDCN${slot}_DECIMAL [$dec] is not ddd.dddddd" }
    if ($end -cne '141') { $issues += "PDCN${slot}_END [$end] is not 141" }
}

Write-Host ''
if ($issues.Count -eq 0) {
    Write-Host '  cross-checks: all OK' -ForegroundColor Green
} else {
    foreach ($i in $issues) { Write-Host "  ISSUE: $i" -ForegroundColor Red }
}

# ---------------------------------------------------------------- ruler
if ($Ruler) {
    Write-Host ''
    Write-Host '  Offset ruler (1-based):' -ForegroundColor White
    for ($start = 0; $start -lt $record.Length; $start += $RulerWidth) {
        $len = [Math]::Min($RulerWidth, $record.Length - $start)
        $chunk = $record.Substring($start, $len)
        $tens = ''
        $units = ''
        for ($i = 0; $i -lt $len; $i++) {
            $off = $start + $i + 1
            $tens += [string]([int][Math]::Floor(($off % 100) / 10))
            $units += [string]($off % 10)
        }
        Write-Host ("  {0,6}  {1}" -f ($start + 1), $tens) -ForegroundColor DarkGray
        Write-Host ("  {0,6}  {1}" -f '', $units) -ForegroundColor DarkGray
        Write-Host ("  {0,6}  {1}" -f '', (Show-Value $chunk)) -ForegroundColor Gray
    }
}

Write-Host ''
if ($PassThru) { return $issues }
