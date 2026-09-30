# Field map + baseline invariants: the documented offsets are load-bearing.

$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))

It 'fieldmap has every documented offset exactly where the handoff says' {
    $expect = @{
        SHIP_NUM_A = @(2, 8);   SECOND_NUM = @(10, 8);  SHIP_NUM_B = @(18, 8)
        ORIGIN_1 = @(27, 4);    ORIGIN_2 = @(31, 4);    DESTINATION = @(40, 5)
        # Four 14-char stamps, pickup-pickup-delivery-delivery (corrected
        # 2026-09-03 from the samples: 49 and 63 share a time, 77 and 91 another).
        PICKUP_DATE_1 = @(49, 8); PICKUP_DATE_2 = @(63, 8)
        DELIVERY_DATE_1 = @(77, 8); DELIVERY_DATE_2 = @(91, 8)
        PICKUP_TIME_1 = @(57, 6); PICKUP_TIME_2 = @(71, 6)
        DELIVERY_TIME_1 = @(85, 6); DELIVERY_TIME_2 = @(99, 6)
        NON_ALC_FLAG = @(126, 1); DATE_197 = @(197, 8)
        # Added 2026-09-06 from the owner sheet: the pull-date stamp's HHMMSS, and
        # the two bytes the second-destination (Load Sequence) MODIFYs move.
        TIME_205 = @(205, 6); FLAG_129 = @(129, 1); LOAD_SEQ_130 = @(130, 3)
    }
    foreach ($k in $expect.Keys) {
        Assert-True $fm.ContainsKey($k) "field $k missing"
        Assert-Equal $expect[$k][0] $fm[$k].Offset "$k offset"
        Assert-Equal $expect[$k][1] $fm[$k].Length "$k length"
    }
}

It 'PDCN slots start at 242 with stride 31 and 139-layout internals' {
    foreach ($n in 1..4) {
        $slotOff = 242 + (($n - 1) * 31)
        Assert-Equal $slotOff $fm["PDCN${n}_SLOT"].Offset "slot $n offset"
        Assert-Equal 31 $fm["PDCN${n}_SLOT"].Length "slot $n length"
        # 139(3) + code(4) + seq(5) = 12 before units; decimal follows units;
        # pieces are the decimal's first 3 chars; 141 trails.
        Assert-Equal ($slotOff + 12) $fm["PDCN${n}_UNITS"].Offset "units $n"
        Assert-Equal 6  $fm["PDCN${n}_UNITS"].Length "units $n len"
        Assert-Equal ($slotOff + 18) $fm["PDCN${n}_DECIMAL"].Offset "decimal $n"
        Assert-Equal 10 $fm["PDCN${n}_DECIMAL"].Length "decimal $n len"
        Assert-Equal ($slotOff + 18) $fm["PDCN${n}_PIECES"].Offset "pieces $n"
        Assert-Equal 3  $fm["PDCN${n}_PIECES"].Length "pieces $n len"
        Assert-Equal ($slotOff + 28) $fm["PDCN${n}_END"].Offset "end $n"
    }
}

It 'every field Quick-Test can name exists in the map' {
    foreach ($k in @('SAME_DAY_BEER_FLAG','SHIP_MODE_1','SHIP_MODE_2','COMMODITY_TEXT',
                     'COMMODITY_CODE','NUM_111','STATUS_122','CODE_217','STATUS_TEXT_226')) {
        Assert-True $fm.ContainsKey($k) "field $k missing"
    }
}

It 'no field extends past the record end' {
    foreach ($k in $fm.Keys) {
        $f = $fm[$k]
        Assert-True (($f.Offset - 1 + $f.Length) -le $baseline.Length) "$k overruns the record"
    }
}

It 'baseline is 3341 chars with no trailing newline and no BOM' {
    Assert-Equal 3341 $baseline.Length 'length'
    $issues = Test-PayloadFileBytes -Path (Join-Path $RepoRoot 'templates/record-baseline.txt')
    Assert-Equal 0 $issues.Count "byte issues: $($issues -join '; ')"
}

It 'baseline ship numbers and origins are internally consistent' {
    Assert-Equal (Get-RecordField $baseline $fm 'SHIP_NUM_A') (Get-RecordField $baseline $fm 'SHIP_NUM_B') 'ship pair'
    Assert-Equal (Get-RecordField $baseline $fm 'ORIGIN_1') (Get-RecordField $baseline $fm 'ORIGIN_2') 'origin pair'
}

It 'baseline dates sit at their offsets with HHMMSS preserved after them' {
    foreach ($n in @('PICKUP_DATE_1','DELIVERY_DATE_1','PICKUP_DATE_2','DELIVERY_DATE_2','DATE_197')) {
        Assert-Match (Get-RecordField $baseline $fm $n) '^\d{8}$' $n
        # the 6 chars after each date field are the HHMMSS of its timestamp
        $f = $fm[$n]
        Assert-Match ($baseline.Substring($f.Offset - 1 + 8, 6)) '^\d{6}$' "$n HHMMSS"
    }
}

It 'baseline PDCN slot 1 is a coherent 139 slot (units x10, pieces = integer part)' {
    # Assert the SHAPE, not specific values. This used to pin units to 024000
    # and pieces to 020, which were the synthetic baseline's numbers - a real
    # imported baseline carries whatever that shipment actually weighed, so
    # value assertions here fail on exactly the baseline we want people to use.
    # The real invariants are the segment framing and pieces = the decimal's
    # integer part.
    Assert-Equal '139' (Get-RecordField $baseline $fm 'PDCN1_TYPE') 'type'
    Assert-Equal '141' (Get-RecordField $baseline $fm 'PDCN1_END') 'trailer'
    $units   = Get-RecordField $baseline $fm 'PDCN1_UNITS'
    $decimal = Get-RecordField $baseline $fm 'PDCN1_DECIMAL'
    $pieces  = Get-RecordField $baseline $fm 'PDCN1_PIECES'
    Assert-Match $units '^\d{6}$' 'units are 6 digits (the x10 encoding)'
    Assert-Match $decimal '^\d{3}\.\d{6}$' 'decimal'
    Assert-Equal $decimal.Substring(0, 3) $pieces 'pieces must be the decimal''s integer part'
}

It 'envelope template carries exactly the four tokens and no trailing newline' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/envelope.xml'))
    foreach ($tok in @('{{SENDER_ID}}','{{DESTINATION_ID}}','{{ACTION}}','{{DATA}}')) {
        Assert-True ($t.IndexOf($tok) -ge 0) "missing $tok"
    }
    Assert-True ($t.TrimEnd("`r","`n").IndexOf("`n") -lt 0) 'template must be one line'
}

It 'config ADD action is six characters - ADD plus three spaces' {
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    Assert-Equal 'ADD   ' ([string]$cfg.envelope.actionAdd) 'actionAdd'
    Assert-Equal 6 ([string]$cfg.envelope.actionAdd).Length 'width'
    Assert-Equal 'MODIFY' ([string]$cfg.envelope.actionModify) 'actionModify'
}
