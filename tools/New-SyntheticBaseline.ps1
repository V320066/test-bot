<#
    New-SyntheticBaseline.ps1

    Builds a SYNTHETIC templates/record-baseline.txt that is structurally
    consistent with fieldmap.csv: 3341 characters, every verified field at its
    documented offset, two populated 139-layout PDCN slots, slots 3+ empty.

    THIS IS NOT A REAL RECORD. It exists so the harness and its tests run
    end to end before a real sample is available. Before sending anything at
    a real queue, replace it by running:

        .\Import-Sample.ps1 -SamplePath <a real MODIFY payload .xml>

    which extracts the record from a real payload byte-for-byte.

    The synthetic values deliberately reuse shapes from the sample notes:
    shipment 48375093 (the unchanged-baseline sample), origin STL, destination
    30500, units 2400 (-> 024000), pieces 20 (-> 020).
#>
[CmdletBinding()]
param(
    [string] $OutPath = '',
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`
# (PS 5.1), so this path defaults HERE rather than in the param block. A path
# passed in explicitly is left exactly as given.
if (-not $OutPath) { $OutPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'templates/record-baseline.txt' }

if ((Test-Path $OutPath) -and -not $Force) {
    throw "$OutPath already exists. Use -Force to overwrite it (you will LOSE a real imported baseline if one is there)."
}

$TOTAL = 3341

# Start from all spaces, then place fields. 0-based StringBuilder; fieldmap
# offsets are 1-based, so field at offset N lands at index N-1.
$sb = New-Object System.Text.StringBuilder
[void]$sb.Append(' ' * $TOTAL)

function Put {
    param([int]$Offset1Based, [string]$Value)
    $i = $Offset1Based - 1
    for ($k = 0; $k -lt $Value.Length; $k++) {
        [void]$sb.Remove($i + $k, 1).Insert($i + $k, $Value[$k])
    }
}

Put 1   '1'                     # record-type byte (synthetic filler)
Put 2   '48375093'              # SHIP_NUM_A
Put 10  '00463998'              # SECOND_NUM (meaning unknown; any 8 digits)
Put 18  '48375093'              # SHIP_NUM_B - must match SHIP_NUM_A
Put 27  'STL '                  # ORIGIN_1
Put 31  'STL '                  # ORIGIN_2
Put 40  '30500'                 # DESTINATION
# Four back-to-back 14-char timestamps: date fields cover only the YYYYMMDD.
Put 49  '20260608063000'        # PICKUP_DATE_1 + HHMMSS
Put 63  '20260610063000'        # DELIVERY_DATE_1 + HHMMSS
Put 77  '20260608063000'        # PICKUP_DATE_2 + HHMMSS
Put 91  '20260610063000'        # DELIVERY_DATE_2 + HHMMSS
Put 111 '00000001'              # NUM_111 (unverified field - synthetic value)
Put 122 'PTNNYNNN'              # STATUS_122 block; Y at 126 is NON_ALC_FLAG
Put 134 'TT'                    # SHIP_MODE_2 (unverified)
Put 138 'DRY     '              # COMMODITY_TEXT (unverified)
Put 146 'D'                     # COMMODITY_CODE (unverified)
Put 197 '20260601063000'        # DATE_197 + HHMMSS
Put 217 'AB'                    # CODE_217 (unverified)
Put 226 'INTRANSIT '            # STATUS_TEXT_226 (unverified)

# PDCN slots: 139 + 4-char code + 5-char seq + 6-digit units(x10) + 10-char
# decimal (pieces = integer part) + 141 = 31 chars. Slots 1 and 2 populated,
# 3..99 left empty (spaces) - leg count varies in the real samples.
Put 242 ('139' + 'BEER' + '00001' + '024000' + '020.000000' + '141')
Put 273 ('139' + 'BEER' + '00002' + '019600' + '020.000000' + '141')

$record = $sb.ToString()
if ($record.Length -ne $TOTAL) { throw "internal error: built $($record.Length) chars, wanted $TOTAL" }

$dir = Split-Path $OutPath -Parent
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

# UTF-8, no BOM, no trailing newline - same write discipline as the generators.
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($OutPath, $record, $utf8)

Write-Host "Wrote synthetic baseline: $OutPath ($($record.Length) chars)"
Write-Host 'REPLACE with a real record via Import-Sample.ps1 before hitting a real queue.'
