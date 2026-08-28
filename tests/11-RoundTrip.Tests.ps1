# Round-trip guarantees:
#   A) every raw real payload under payloads/raw/ (gitignored real data, so
#      this part self-skips on clones without it) survives
#      extract -> re-emit BYTE-FOR-BYTE, proving Get-PayloadRecord and the
#      envelope template reproduce real traffic exactly
#   B) every scenarios.csv scenario, generated to disk and read back, differs
#      from the baseline ONLY inside its applied fields once the shipment
#      numbers and timestamps are masked
# Shape-only assertions: expected lengths derive from the baseline, never from
# hardcoded values (the baseline is real data and will change again).

$gen = Join-Path $RepoRoot 'Generate-Payloads.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))
$tpl = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))
$rawDir = Join-Path $RepoRoot 'payloads/raw'

# ---- A: raw payload round-trip --------------------------------------------
# The raw splits carry no <?xml?> declaration (Split-Samples writes the bare
# envelope) while generated payloads do, so the comparison starts at
# <LegacyData. Verified 2026-08-27: all 75 splits round-trip byte-for-byte.
if (Test-Path $rawDir) {
    It 'every raw payload record has exactly the baseline length' {
        $files = @(Get-ChildItem -Path $rawDir -Filter '*.xml')
        Assert-True ($files.Count -gt 0) 'raw payloads present'
        foreach ($f in $files) {
            $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText($f.FullName))
            Assert-Equal $baseline.Length $rec.Length "record length of $($f.Name)"
        }
    }

    It 'every raw payload re-emits byte-for-byte through the envelope template' {
        foreach ($f in @(Get-ChildItem -Path $rawDir -Filter '*.xml')) {
            $txt = [System.IO.File]::ReadAllText($f.FullName)
            $rec = Get-PayloadRecord -PayloadText $txt
            $act = Get-PayloadAction -PayloadText $txt
            $sender = [regex]::Match($txt, '<SenderID>(.*?)</SenderID>').Groups[1].Value
            $dest   = [regex]::Match($txt, '<DestinationID>(.*?)</DestinationID>').Groups[1].Value
            $re = New-EnvelopeXml -Template $tpl -SenderId $sender -DestinationId $dest -Action $act -Record $rec
            $body = $re.Substring($re.IndexOf('<LegacyData'))
            Assert-True ($body -ceq $txt) "round-trip of $($f.Name) is not byte-identical"
        }
    }
} else {
    Write-Host '    (payloads/raw not present on this clone - raw round-trip skipped)' -ForegroundColor DarkGray
}

# ---- B: scenario round-trip against the baseline, masked ------------------
$outRootRT = Join-Path $TestTmp 'out-rt'
$stateRT   = Join-Path $TestTmp 'state-rt'
$runDirRT  = Join-Path $outRootRT 'run-RT'
# The mask: shipment numbers and every timestamp field. AppliedFields usually
# covers these already (fieldDefaults stamps the ship numbers); masking them
# explicitly is what makes this a round-trip check rather than a repeat of
# Test-Payload's proof.
$maskFields = @('SHIP_NUM_A', 'SHIP_NUM_B',
                'PICKUP_DATE_1', 'PICKUP_DATE_2', 'DELIVERY_DATE_1', 'DELIVERY_DATE_2', 'DATE_197')

It 'every scenario round-trips from disk: only applied fields + mask differ from baseline' {
    & $gen -ConfigPath $TestConfig -OutRoot $outRootRT -StateDir $stateRT -RunId 'run-RT' 6>$null
    $m = Get-RunManifest $runDirRT
    Assert-True ($m.Count -gt 0) 'manifest rows'
    foreach ($row in $m) {
        $p = Join-Path $runDirRT $row.File
        Assert-Equal 0 (@(Test-PayloadFileBytes -Path $p)).Count "clean bytes: $($row.File)"
        $rec = Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText($p))
        $allowed = @($row.AppliedFields -split ';') + $maskFields
        $c = Compare-RecordToBaseline -Record $rec -Baseline $baseline -FieldMap $fm -AllowedFields $allowed
        Assert-True $c.LengthOk "length invariant: $($row.File)"
        Assert-Equal 0 $c.Violations.Count "unexplained bytes in $($row.File): $($c.Violations -join ' | ')"
    }
}

It 'the mask is not vacuous: a byte flipped outside mask and applied fields is caught' {
    # index 209 (1-based offset 210) sits between DATE_197 (ends 204) and
    # CODE_217 - inside no masked field. Splice, never -replace (repo rule).
    $ch = 'X'
    if ($baseline[209] -eq 'X') { $ch = 'Y' }
    $mutated = $baseline.Substring(0, 209) + $ch + $baseline.Substring(210)
    $c = Compare-RecordToBaseline -Record $mutated -Baseline $baseline -FieldMap $fm -AllowedFields $maskFields
    Assert-True ($c.Violations.Count -gt 0) 'off-mask flip must be a violation'
}
