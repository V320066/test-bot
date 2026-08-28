# Quick-Test.ps1 generation side, end to end with -NoSend (the send path
# shares the same MqPut contract the batch sender already proves).

$qt = Join-Path $RepoRoot 'Quick-Test.ps1'
$fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
$baseline = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))

# Every Quick-Test run in this file allocates from a SANDBOX watermark, never
# the repo's real state/next_id.txt. Before -StateDir existed the suite burned
# ids off the live watermark on every run and pushed it thousands of ids up the
# band, and the absorb test below then failed on the second run of the day.
$script:QuickState = Join-Path $TestTmp 'quick-state'
New-Item -ItemType Directory -Force -Path $script:QuickState | Out-Null

function Invoke-Quick {
    param([string]$OutName, [hashtable]$Params = @{})
    $outDir = Join-Path $TestTmp "quick-$OutName"
    & $qt -NoSend -NoCheck -ConfigPath $TestConfig -OutDir $outDir -StateDir $script:QuickState @Params 6>$null
    $stamp = @(Get-ChildItem -Path $outDir -Directory | Sort-Object Name)
    return $stamp[$stamp.Count - 1].FullName
}

function Get-QuickRecord {
    param([string]$Dir, [string]$Pattern)
    $f = @(Get-ChildItem -Path $Dir -Filter $Pattern)
    Assert-Equal 1 $f.Count "expected one $Pattern in $Dir"
    return (Get-PayloadRecord -PayloadText ([System.IO.File]::ReadAllText($f[0].FullName)))
}

It 'default run writes a clean ADD + MODIFY pair with future dates and PDCN defaults' {
    $dir = Invoke-Quick 'default'
    $files = @(Get-ChildItem -Path $dir -Filter '*.xml')
    Assert-Equal 2 $files.Count 'ADD + MODIFY'
    foreach ($f in $files) { Assert-Equal 0 (@(Test-PayloadFileBytes -Path $f.FullName)).Count "bytes of $($f.Name)" }

    $add = Get-QuickRecord $dir '*_ADD.xml'
    Assert-Equal 3341 $add.Length
    $pickup = (Get-Date).Date.AddDays(7).ToString('yyyyMMdd')
    $delivery = (Get-Date).Date.AddDays(9).ToString('yyyyMMdd')
    Assert-Equal $pickup (Get-RecordField $add $fm 'PICKUP_DATE_1') 'auto pickup +7'
    Assert-Equal $pickup (Get-RecordField $add $fm 'PICKUP_DATE_2') 'both pickup slots'
    Assert-Equal $delivery (Get-RecordField $add $fm 'DELIVERY_DATE_1') 'auto delivery +9'
    Assert-Equal $delivery (Get-RecordField $add $fm 'DELIVERY_DATE_2') 'both delivery slots'
    Assert-Equal $baseline.Substring(56, 6) $add.Substring(56, 6) 'HHMMSS preserved'
    Assert-Equal $pickup (Get-RecordField $add $fm 'DATE_197') 'DATE_197 tracks pickup (build-3 behaviour)'
    Assert-Equal '024000' (Get-RecordField $add $fm 'PDCN1_UNITS') 'default 2400 units x10'
    Assert-Equal '020' (Get-RecordField $add $fm 'PDCN1_PIECES') 'default 20 pieces'
    # ship number stamped identically in both slots, and the padded ADD action survived
    Assert-Equal (Get-RecordField $add $fm 'SHIP_NUM_A') (Get-RecordField $add $fm 'SHIP_NUM_B')
    $addFile = @(Get-ChildItem -Path $dir -Filter '*_ADD.xml')[0]
    Assert-True (([System.IO.File]::ReadAllText($addFile.FullName)).IndexOf('<Action>ADD   </Action>') -ge 0) 'six-char ADD'
}

It '-MessageDate deterministically overrides the automatic DATE_197 stamp' {
    $dir = Invoke-Quick 'msgdate' @{ MessageDate = (Get-Date).Date.AddDays(20).ToString('yyyyMMdd') }
    $add = Get-QuickRecord $dir '*_ADD.xml'
    Assert-Equal ((Get-Date).Date.AddDays(20).ToString('yyyyMMdd')) (Get-RecordField $add $fm 'DATE_197')
    Assert-Equal ((Get-Date).Date.AddDays(7).ToString('yyyyMMdd')) (Get-RecordField $add $fm 'PICKUP_DATE_1') 'pickup unaffected'
}

It '-Modify* switches touch only the MODIFY message' {
    # Derive both ends from the baseline rather than hard-coding STL/FCL: the
    # baseline is whatever real sample got imported, and if the target origin
    # happened to equal it this test would pass while proving nothing.
    $baseOrigin = Get-RecordField $baseline $fm 'ORIGIN_1'
    $target = 'STL'
    if ($baseOrigin.Trim() -eq 'STL') { $target = 'FCL' }
    $dir = Invoke-Quick 'modorigin' @{ ModifyOrigin = $target }
    $add = Get-QuickRecord $dir '*_ADD.xml'
    $mod = Get-QuickRecord $dir '*_MODIFY.xml'
    Assert-Equal $baseOrigin (Get-RecordField $add $fm 'ORIGIN_1') 'ADD keeps baseline origin'
    Assert-Equal $target.PadRight(4) (Get-RecordField $mod $fm 'ORIGIN_1') 'MODIFY origin changed'
    Assert-Equal $target.PadRight(4) (Get-RecordField $mod $fm 'ORIGIN_2') 'both origin slots'
}

It 'plain switches hit both messages (-NonAlc N)' {
    $dir = Invoke-Quick 'nonalc' @{ NonAlc = 'N' }
    Assert-Equal 'N' (Get-RecordField (Get-QuickRecord $dir '*_ADD.xml') $fm 'NON_ALC_FLAG')
    Assert-Equal 'N' (Get-RecordField (Get-QuickRecord $dir '*_MODIFY.xml') $fm 'NON_ALC_FLAG')
}

It 'units are scaled x10 and pieces zero-padded (-Pdcn1Units 1960 -Pdcn1Pieces 20)' {
    $dir = Invoke-Quick 'units' @{ Pdcn1Units = '1960'; Pdcn1Pieces = '20' }
    $add = Get-QuickRecord $dir '*_ADD.xml'
    Assert-Equal '019600' (Get-RecordField $add $fm 'PDCN1_UNITS')
    Assert-Equal '020' (Get-RecordField $add $fm 'PDCN1_PIECES')
}

It '-ModifyShipmentId builds the never-added pair (ids differ, each internally consistent)' {
    $dir = Invoke-Quick 'nevadd' @{ ShipmentId = '90009001'; ModifyShipmentId = '90009002' }
    $add = Get-QuickRecord $dir '90009001_ADD.xml'
    $mod = Get-QuickRecord $dir '90009002_MODIFY.xml'
    Assert-Equal '90009001' (Get-RecordField $add $fm 'SHIP_NUM_A')
    Assert-Equal '90009002' (Get-RecordField $mod $fm 'SHIP_NUM_A')
    Assert-Equal '90009002' (Get-RecordField $mod $fm 'SHIP_NUM_B') 'both slots carry the modify id'
}

It '-Raw writes any mapped field literally on both messages' {
    $dir = Invoke-Quick 'raw' @{ Raw = 'CODE_217=ZZ;SECOND_NUM=00001234' }
    $add = Get-QuickRecord $dir '*_ADD.xml'
    Assert-Equal 'ZZ' (Get-RecordField $add $fm 'CODE_217')
    Assert-Equal '00001234' (Get-RecordField $add $fm 'SECOND_NUM')
}

It 'a past pickup date throws unless -AllowInvalidDates' {
    Assert-Throws { Invoke-Quick 'baddate' @{ PickupDate = '20200101' } } 'not in the future'
    $dir = Invoke-Quick 'baddate-ok' @{ PickupDate = '20200101'; AllowInvalidDates = $true }
    Assert-Equal '20200101' (Get-RecordField (Get-QuickRecord $dir '*_ADD.xml') $fm 'PICKUP_DATE_1')
}

It 'an unknown -Raw field fails instead of silently skipping (guardrail 4)' {
    Assert-Throws { Invoke-Quick 'rawbad' @{ Raw = 'NOT_A_FIELD=1' } } 'not in fieldmap'
}

It '-BothQueues generates a separate shipment per side' {
    $dir = Invoke-Quick 'both' @{ BothQueues = $true }
    $files = @(Get-ChildItem -Path $dir -Filter '*_ADD.xml')
    Assert-Equal 2 $files.Count 'two ADDs'
    $ids = @($files | ForEach-Object { $_.Name -replace '_ADD\.xml$', '' } | Sort-Object -Unique)
    Assert-Equal 2 $ids.Count 'distinct ids per side'
}

It 'auto ids come from the shared batch watermark, burned before use' {
    $wmPath = Join-Path $script:QuickState 'next_id.txt'
    $dir1 = Invoke-Quick 'wm1'
    Assert-True (Test-Path $wmPath) 'shared watermark exists'
    $after1 = [int]((Get-Content $wmPath -Raw).Trim())
    $dir2 = Invoke-Quick 'wm2'
    $after2 = [int]((Get-Content $wmPath -Raw).Trim())
    Assert-Equal ($after1 + 1) $after2 'one id burned per shipment'
    Assert-True (-not (Test-Path (Join-Path $script:QuickState 'quick-next-id.txt'))) 'legacy watermark retired'
    $id1 = @(Get-ChildItem $dir1 -Filter '*_ADD.xml')[0].Name -replace '_ADD\.xml$', ''
    $id2 = @(Get-ChildItem $dir2 -Filter '*_ADD.xml')[0].Name -replace '_ADD\.xml$', ''
    Assert-True ($id1 -ne $id2) 'no id reuse between runs'
}

It 'Quick-Test and the batch harness share one watermark, so ids never collide' {
    # The whole reason -StateDir defaults to the real state/ folder: point both
    # tools at the same dir and the second one must not re-hand the first's id.
    $shared = Join-Path $TestTmp 'shared-state'
    New-Item -ItemType Directory -Force -Path $shared | Out-Null
    $dir = & $qt -NoSend -NoCheck -ConfigPath $TestConfig -OutDir (Join-Path $TestTmp 'quick-shared') -StateDir $shared 6>$null
    $quickId = @(Get-ChildItem (@(Get-ChildItem -Path (Join-Path $TestTmp 'quick-shared') -Directory | Sort-Object Name))[-1].FullName -Filter '*_ADD.xml')[0].Name -replace '_ADD\.xml$', ''
    $batchIds = @(Reserve-ShipmentIds -Config (Import-HarnessConfig -Path $TestConfig) -StateDir $shared -Count 3)
    Assert-True ($batchIds -notcontains $quickId) "batch re-handed Quick-Test's id $quickId"
}

It 'a legacy quick-next-id.txt ahead of the shared watermark is absorbed (higher wins)' {
    $wmPath = Join-Path $script:QuickState 'next_id.txt'
    $legacy = Join-Path $script:QuickState 'quick-next-id.txt'
    Set-Content -Path $legacy -Value '95000123' -Encoding ASCII
    $dir = Invoke-Quick 'wm3'
    $id = @(Get-ChildItem $dir -Filter '*_ADD.xml')[0].Name -replace '_ADD\.xml$', ''
    Assert-Equal '95000123' $id 'absorbed legacy value used'
    Assert-Equal '95000124' ((Get-Content $wmPath -Raw).Trim()) 'watermark advanced past it'
    Assert-True (-not (Test-Path $legacy)) 'legacy file removed'
}

It '-Count 0 fails fast instead of limping into an empty send' {
    Assert-Throws { Invoke-Quick 'count0' @{ Count = 0 } } 'Nothing to generate'
}

It '-CheckOnly with no driver prints the chunked SQL for SQL Developer' {
    # Derive table/column/prefix from config rather than hard-coding SHPM_T -
    # the real table turned out to be COMM_DTL and the id carries a leading
    # zero, so a literal assertion here just breaks when config tells the truth.
    $cfg    = Import-HarnessConfig -Path $TestConfig
    $table  = [string]$cfg.database.shipmentTable
    $column = [string]$cfg.database.legacyIdColumn
    $prefix = Get-LegacyIdPrefix -Config $cfg
    $out = (& $qt -CheckOnly -ShipmentId 12345678 -ConfigPath $TestConfig 6>&1) -join "`n"
    Assert-Match $out ("SELECT $column FROM $table") 'offline SQL printed'
    Assert-Match $out "'${prefix}12345678'" 'id quoted, with the legacyIdPrefix applied'
}
