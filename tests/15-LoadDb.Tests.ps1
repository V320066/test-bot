# The TMS load database: config, the DbQuery line protocol, and the reader
# scriptblocks that feed the status API. Nothing here opens a socket or starts
# a JVM - Invoke-DbQuery's -Invoker seam replays canned protocol output.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

function New-LoadCfg {
    # A config with a loadDatabase section shaped by $Mutate. Starts from the
    # shipped config.json so the real block is what gets exercised.
    param([scriptblock]$Mutate)
    $cfg = Get-Content -Path (Join-Path $RepoRoot 'config.json') -Raw | ConvertFrom-Json
    if ($Mutate) { & $Mutate $cfg }
    return $cfg
}

function New-FakeQuery {
    # An -Invoker that returns canned protocol lines and records every call.
    param([string[]]$Lines)
    $state = [pscustomobject]@{ Calls = @() }
    $inv = {
        param($Url, $User, $Sql, $Binds)
        $state.Calls += [pscustomobject]@{ Url = $Url; User = $User; Sql = $Sql; Binds = @($Binds) }
        return $Lines
    }.GetNewClosure()
    return [pscustomobject]@{ Invoker = $inv; State = $state }
}

# ---------------------------------------------------------------- settings
It 'the shipped config points loadDatabase at the TMS instance by SID, with explicit join queries' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    Assert-True ($null -ne $s) 'section present'
    Assert-Equal 'SUPPORT' $s.User
    Assert-Equal 'jdbc:oracle:thin:@64.26.227.46:1521:ABIQATM' $s.JdbcUrl 'SID form: host:port:SID, no // and no /'
    Assert-Equal 'TMS_LOAD_DB' $s.CredentialTarget 'its own credential name, distinct from TMS_DB'
    Assert-True $s.SchemaKnown 'the three queries are filled in'
    Assert-Match $s.LoadIdSql 'SHPM_T' 'join starts at the shipment table'
    Assert-Match $s.LoadIdSql 'LD_LEG_DETL_T'
    Assert-Match $s.StatusSql 'LD_LEG_T'
    Assert-Match $s.StatusSql 'CUR_OPTLSTAT_ID'
    Assert-Match $s.CarrierSql 'CARR_CD'
    Assert-True ($s.LoadIdSql -notmatch 'ELMT_T') 'ELMT_T multiplies rows and is not joined'
}

It 'the shipped load queries each carry exactly one bind and are SELECT-only' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    foreach ($q in @($s.LoadIdSql, $s.StatusSql, $s.CarrierSql)) {
        Assert-Equal 1 ([regex]::Matches($q, '\?')).Count "one bind: $q"
        Assert-Match $q '^\s*SELECT\s' 'read-only'
        Assert-True ($q -notmatch ';') 'no statement terminator - DbQuery would refuse it'
    }
}

It 'the driver and JRE fall back to the PCS database settings when blank' {
    $cfg = New-LoadCfg -Mutate { param($c) $c.database.oracleJdbcJar = 'X:\ojdbc.jar'; $c.database.javaExe = 'X:\java.exe' }
    $s = Get-LoadDbSettings -Config $cfg
    Assert-Equal 'X:\ojdbc.jar' $s.OracleJdbcJar
    Assert-Equal 'X:\java.exe' $s.JavaExe
    $cfg2 = New-LoadCfg -Mutate { param($c) $c.loadDatabase.oracleJdbcJar = 'Y:\other.jar' }
    Assert-Equal 'Y:\other.jar' (Get-LoadDbSettings -Config $cfg2).OracleJdbcJar 'an explicit value wins'
}

It 'no loadDatabase section, or a blank host, means "not configured" - $null, not an error' {
    $none = New-LoadCfg -Mutate { param($c) $c.PSObject.Properties.Remove('loadDatabase') }
    Assert-True ($null -eq (Get-LoadDbSettings -Config $none)) 'absent section'
    $blank = New-LoadCfg -Mutate { param($c) $c.loadDatabase.host = '' }
    Assert-True ($null -eq (Get-LoadDbSettings -Config $blank)) 'blank host'
    Assert-True ($null -eq (New-LoadDbReaders -Config $none -QueryInvoker { })) 'readers are $null too'
}

It 'a service name builds the // form and SID-plus-service is refused' {
    $svc = New-LoadCfg -Mutate { param($c) $c.loadDatabase.sid = ''; $c.loadDatabase.serviceName = 'ABIQATM.example' }
    Assert-Equal 'jdbc:oracle:thin:@//64.26.227.46:1521/ABIQATM.example' (Get-LoadDbSettings -Config $svc).JdbcUrl
    $both = New-LoadCfg -Mutate { param($c) $c.loadDatabase.serviceName = 'X' }
    Assert-Throws { Get-LoadDbSettings -Config $both } 'EITHER sid OR serviceName'
    $neither = New-LoadCfg -Mutate { param($c) $c.loadDatabase.sid = '' }
    Assert-Throws { Get-LoadDbSettings -Config $neither } 'needs a sid or a serviceName'
}

It 'the single-object shortcut builds the three queries from object and column names' {
    $cfg = New-LoadCfg -Mutate { param($c)
        $c.loadDatabase.queries.loadIdSql = ''; $c.loadDatabase.queries.statusSql = ''; $c.loadDatabase.queries.carrierSql = ''
        $c.loadDatabase.loadObject = 'TMS.LD_LEG_V'; $c.loadDatabase.shipmentColumn = 'SHPM_NUM'
    }
    $s = Get-LoadDbSettings -Config $cfg
    Assert-Equal 'SELECT LD_LEG_ID FROM TMS.LD_LEG_V WHERE SHPM_NUM = ?' $s.LoadIdSql
    Assert-Equal 'SELECT CUR_OPTLSTAT_ID FROM TMS.LD_LEG_V WHERE SHPM_NUM = ?' $s.StatusSql
    Assert-Equal 'SELECT CARR_CD FROM TMS.LD_LEG_V WHERE LD_LEG_ID = ?' $s.CarrierSql
    Assert-True $s.SchemaKnown
}

It 'with neither queries nor object the schema is unknown and New-LoadDbReaders says what to run' {
    $cfg = New-LoadCfg -Mutate { param($c)
        $c.loadDatabase.queries.loadIdSql = ''; $c.loadDatabase.queries.statusSql = ''; $c.loadDatabase.queries.carrierSql = ''
    }
    $s = Get-LoadDbSettings -Config $cfg
    Assert-True (-not $s.SchemaKnown)
    Assert-Throws { New-LoadDbReaders -Config $cfg -QueryInvoker { } } 'Probe-LoadDb'
}

It 'object and column names are checked to look like identifiers - they land in SQL text' {
    $bad = New-LoadCfg -Mutate { param($c) $c.loadDatabase.carrierColumn = 'CARR_CD; DROP TABLE X' }
    Assert-Throws { Get-LoadDbSettings -Config $bad } 'not a plain Oracle column identifier'
    $badObj = New-LoadCfg -Mutate { param($c) $c.loadDatabase.loadObject = 'A.B.C' }
    Assert-Throws { Get-LoadDbSettings -Config $badObj } 'OWNER.TABLE'
    $twoBinds = New-LoadCfg -Mutate { param($c) $c.loadDatabase.queries.statusSql = 'SELECT 1 FROM DUAL WHERE ? = ?' }
    Assert-Throws { Get-LoadDbSettings -Config $twoBinds } "exactly one '\?' bind"
}

It 'the shipment key is the configured template with the 8 digits inside it' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    Assert-Equal 'S10450003_1_1' (ConvertTo-LoadDbShipmentKey -Settings $s -ShipmentNumber '10450003') 'S + digits + _1_1, no underscore after the S'
    Assert-Equal 'S10450003_1_1' (ConvertTo-LoadDbShipmentKey -Settings $s -ShipmentNumber ' 10450003 ') 'trimmed'
    $bare = New-LoadCfg -Mutate { param($c) $c.loadDatabase.shipmentKeyFormat = '{SHIPMENT_ID}' }
    Assert-Equal '10450003' (ConvertTo-LoadDbShipmentKey -Settings (Get-LoadDbSettings -Config $bare) -ShipmentNumber '10450003')
    $noToken = New-LoadCfg -Mutate { param($c) $c.loadDatabase.shipmentKeyFormat = 'S_1_1' }
    Assert-Throws { Get-LoadDbSettings -Config $noToken } 'SHIPMENT_ID'
}

# ---------------------------------------------------------------- protocol
It 'ConvertFrom-DbQueryOutput parses COLS/ROW/END, unescapes values and keeps NULL as $null' {
    $lines = @(
        "COLS`tLD_LEG_ID`tCARR_CD`tNOTE",
        "ROW`t23354896`tWENL`ta\tb\\c\r\nd",
        "ROW`t23354897`t\N`t   spaced   ",
        "END`t2")
    $r = ConvertFrom-DbQueryOutput -Lines $lines
    Assert-Equal 2 $r.RowCount
    Assert-Equal 'LD_LEG_ID,CARR_CD,NOTE' ($r.Columns -join ',')
    Assert-Equal '23354896' $r.Rows[0].LD_LEG_ID
    Assert-Equal "a`tb\c`r`nd" $r.Rows[0].NOTE 'tab, backslash, CR and LF all round-trip'
    Assert-True ($null -eq $r.Rows[1].CARR_CD) 'SQL NULL is $null, not the string \N'
    Assert-Equal '   spaced   ' $r.Rows[1].NOTE 'whitespace is data - nothing trimmed'
    Assert-True (-not $r.Truncated)
}

It 'output with no END line is refused as torn - a silent zero rows would wait out the poll' {
    Assert-Throws { ConvertFrom-DbQueryOutput -Lines @("COLS`tX", "ROW`t1") } 'no END line'
    Assert-Throws { ConvertFrom-DbQueryOutput -Lines @("ROW`t1", "END`t1") } 'ROW before COLS'
    Assert-Throws { ConvertFrom-DbQueryOutput -Lines @("Picked up JAVA_TOOL_OPTIONS", "END`t0") } 'no COLS line'
    Assert-Throws { ConvertFrom-DbQueryOutput -Lines @("COLS`tX", "ROW`t1", "END`t2") } 'inconsistent'
}

It 'an empty result is COLS then END 0, and TRUNCATED is surfaced' {
    $r = ConvertFrom-DbQueryOutput -Lines @("COLS`tN", "END`t0")
    Assert-Equal 0 $r.RowCount
    Assert-Equal 0 @($r.Rows).Count
    $t = ConvertFrom-DbQueryOutput -Lines @("COLS`tN", "ROW`t1", "TRUNCATED`t5000", "END`t1")
    Assert-True $t.Truncated
}

It 'Invoke-DbQuery hands the invoker the url, user, sql and binds - and never the password' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    $f = New-FakeQuery -Lines @("COLS`tLD_LEG_ID", "ROW`t23354896", "END`t1")
    $r = Invoke-DbQuery -Settings $s -Sql $s.LoadIdSql -Binds @('S10450003_1_1') -Password 'secret' -Invoker $f.Invoker
    Assert-Equal 1 $r.RowCount
    Assert-Equal 1 $f.State.Calls.Count
    Assert-Equal $s.JdbcUrl $f.State.Calls[0].Url
    Assert-Equal 'SUPPORT' $f.State.Calls[0].User
    Assert-Equal 'S10450003_1_1' ($f.State.Calls[0].Binds -join ',')
    Assert-True (($f.State.Calls[0] | ConvertTo-Json -Compress) -notmatch 'secret') 'the password is not in what the transport sees'
}

# ---------------------------------------------------------------- readers
It 'the readers bind the templated key, not the bare number, and return the first column' {
    $cfg = New-LoadCfg
    $f = New-FakeQuery -Lines @("COLS`tLD_LEG_ID", "ROW`t23354896", "END`t1")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    Assert-True ($null -ne $rd)
    $ids = @(& $rd.LoadIdReader '10450003')
    Assert-Equal '23354896' ($ids -join ',')
    Assert-Equal 'S10450003_1_1' ($f.State.Calls[0].Binds -join ',') 'templated key bound'
    Assert-Match $f.State.Calls[0].Sql 'SHPM_T' 'the load-id query'
    Assert-Match $rd.Description 'SUPPORT@jdbc:oracle:thin:@64.26.227.46:1521:ABIQATM'
}

It 'the status reader returns the raw CUR_OPTLSTAT_ID, blank for no rows, and refuses ambiguity' {
    $cfg = New-LoadCfg
    $one = New-FakeQuery -Lines @("COLS`tCUR_OPTLSTAT_ID", "ROW`t310", "END`t1")
    Assert-Equal '310' (& (New-LoadDbReaders -Config $cfg -QueryInvoker $one.Invoker).StatusReader '10450003')
    $none = New-FakeQuery -Lines @("COLS`tCUR_OPTLSTAT_ID", "END`t0")
    Assert-Equal '' ([string](& (New-LoadDbReaders -Config $cfg -QueryInvoker $none.Invoker).StatusReader '10450003'))
    $two = New-FakeQuery -Lines @("COLS`tCUR_OPTLSTAT_ID", "ROW`t305", "ROW`t310", "END`t2")
    Assert-Throws { & (New-LoadDbReaders -Config $cfg -QueryInvoker $two.Invoker).StatusReader '10450003' } 'ambiguous'
}

It 'a raw status id from the reader is decoded through the confirmed map by the poll' {
    $cfg = New-LoadCfg
    $set = Get-StatusApiSettings -Config $cfg
    $f = New-FakeQuery -Lines @("COLS`tCUR_OPTLSTAT_ID", "ROW`t310", "END`t1")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    $v = Wait-ShipmentStatus -ShipmentNumber '10450003' -TargetStatus 'TENDERED' -Settings $set `
            -StatusReader $rd.StatusReader -Sleeper { param($s) } -WaitingStatuses @('PLANNED')
    Assert-True $v.Ok
    Assert-Equal 'TENDERED' $v.Reached
}

It 'the carrier reader is keyed by LOAD id and is absent when no carrier query exists' {
    $cfg = New-LoadCfg
    $f = New-FakeQuery -Lines @("COLS`tCARR_CD", "ROW`tWENL", "END`t1")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    Assert-Equal 'WENL' (& $rd.CarrierReader '23354896')
    Assert-Equal '23354896' ($f.State.Calls[0].Binds -join ',') 'bound by load id, not shipment'
    Assert-Match $f.State.Calls[0].Sql 'LD_LEG_T'
    $noCarr = New-LoadCfg -Mutate { param($c) $c.loadDatabase.queries.carrierSql = ''; $c.loadDatabase.carrierColumn = '' }
    Assert-True ($null -eq (New-LoadDbReaders -Config $noCarr -QueryInvoker $f.Invoker).CarrierReader) 'no carrier reader'
}

It 'the load-id lookup polls for the load to appear when given settings, and gives up at the verify timeout' {
    # The ADD is asynchronous (MQ -> PCS -> Logic App -> TMS). A single read
    # right after the ADD would call every slow-but-fine ADD a failure.
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    $set.VerifyTimeoutSeconds = 100; $set.PollIntervalSeconds = 5
    $calls = [pscustomobject]@{ N = 0 }
    $late = { param($Ship) $calls.N++; if ($calls.N -lt 3) { return @() } return @('23354896') }.GetNewClosure()
    $slept = [pscustomobject]@{ Total = 0 }
    $sleeper = { param($s) $slept.Total += $s }.GetNewClosure()
    Assert-Equal '23354896' (Get-SystemLoadId -ShipmentNumber '10450003' -LoadIdReader $late -Settings $set -Sleeper $sleeper)
    Assert-Equal 3 $calls.N 'kept asking'
    Assert-Equal 10 $slept.Total 'two waits of the poll interval'

    # Never appears: the failure names the wait and still says "ADD", not "API".
    $never = { param($Ship) return @() }
    $script:fake = 0
    $set2 = Get-StatusApiSettings -Config (New-LoadCfg)
    $set2.VerifyTimeoutSeconds = 0
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10450003' -LoadIdReader $never -Settings $set2 -Sleeper $sleeper } 'the ADD did not process'
    # Without settings it is a single read, as the older tests assume.
    Assert-Throws { Get-SystemLoadId -ShipmentNumber '10450003' -LoadIdReader $never } 'the ADD did not process'
}

It 'a status reader that throws mid-poll fails the verification with the error verbatim, not the run' {
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    $boom = { param($Ship) throw 'DbQuery failed (exit 2): ORA-01017: invalid username/password; logon denied' }
    $v = Wait-ShipmentStatus -ShipmentNumber '10450003' -TargetStatus 'TENDERED' -Settings $set `
            -StatusReader $boom -Sleeper { param($s) } -WaitingStatuses @('PLANNED')
    Assert-True (-not $v.Ok)
    Assert-Equal 'UNVERIFIED' $v.Reached
    Assert-Match $v.Error 'ORA-01017' 'the whole diagnostic survives'
    Assert-Match $v.Error '10450003'
}

It 'the readers work when the libraries live in a SCRIPT scope, not the global one (the UI / & launch case)' {
    # The first live run failed with "ConvertTo-LoadDbShipmentKey is not
    # recognized": the readers were closures, and a closure cannot see
    # functions dot-sourced into a script's own scope. `powershell -File`
    # hides that by putting the libraries in the global scope, which is why
    # every other test here passed. A fresh runspace with the libraries
    # dot-sourced inside a scriptblock reproduces the real launch shape.
    $lib1 = Join-Path $RepoRoot 'lib/Harness.Common.ps1'
    $lib2 = Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'
    $cfgPath = Join-Path $RepoRoot 'config.json'
    $code = @"
& {
    . '$lib1'
    . '$lib2'
    `$cfg = Import-HarnessConfig -Path '$cfgPath'
    `$fake = { param(`$Url, `$User, `$Sql, `$Binds) return @("COLS`tCUR_OPTLSTAT_ID", "ROW`t310", "END`t1") }
    `$rd = New-LoadDbReaders -Config `$cfg -QueryInvoker `$fake
    `$set = Get-StatusApiSettings -Config `$cfg
    `$v = Wait-ShipmentStatus -ShipmentNumber '10450003' -TargetStatus 'TENDERED' -Settings `$set -StatusReader `$rd.StatusReader -Sleeper { param(`$s) } -WaitingStatuses @('PLANNED')
    "reached=`$(`$v.Reached) ok=`$(`$v.Ok) err=`$(`$v.Error)"
    "loadid=`$((& `$rd.LoadIdReader '10450003') -join ',')"
}
"@
    $ps = [powershell]::Create()
    try {
        [void]$ps.AddScript($code)
        $out = @($ps.Invoke() | ForEach-Object { [string]$_ })
        $errs = @($ps.Streams.Error | ForEach-Object { [string]$_ })
        Assert-Equal '' ($errs -join ' | ') 'no errors in the isolated runspace'
        Assert-Match ($out -join "`n") 'reached=TENDERED ok=True' 'the status reader resolved its library calls'
        Assert-Match ($out -join "`n") 'loadid=310' 'the load-id reader too (fake returns the same row)'
    } finally { $ps.Dispose() }
}

# ---------------------------------------------------------------- two-phase gate
It 'the MODIFY phase skips shipments whose status push failed in the ADD phase, read from status-results.csv' {
    # The UI (and -MsgTypes ADD / -MsgTypes MODIFY -Resume) runs the two
    # phases in separate processes. The second one must learn about failed
    # pushes from disk, or it sends a MODIFY against a shipment in the wrong
    # state - which reads as a real test result.
    $gen  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
    $send = Join-Path $RepoRoot 'Send-Payloads.ps1'
    $outRoot = Join-Path $TestTmp 'out15'
    $state   = Join-Path $TestTmp 'state15'
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot -StateDir $state -RunId 'run-gate' -Only @('S01_NON_ALC', 'S04_ORIGIN') -Statuses @('TENDERED') 6>$null
    $manifest = @(Import-Csv -Path (Join-Path $outRoot 'run-gate/manifest.csv'))
    $s01 = @($manifest | Where-Object { $_.ScenarioId -eq 'S01_NON_ALC' -and $_.MsgType -eq 'ADD' })[0]

    # The ADD phase recorded one failed push (S01) and one success (S03).
    $cols = $HarnessStatusResultColumns
    $srPath = Join-Path $outRoot 'run-gate/status-results.csv'
    Add-CsvRow -Path $srPath -Columns $cols -Row @{
        TimestampUtc = Get-UtcTimestamp; RunId = 'run-gate'; ScenarioId = 'S01_NON_ALC'; TestCaseId = 'S01_NON_ALC@TENDERED'
        Status = 'TENDERED'; QueueLabel = $s01.QueueLabel; LegacyShipNum = $s01.LegacyShipNum; SystemLoadId = '1'
        RequiredStatus = 'TENDERED'; StatusReached = 'TENDER_REJECTED'; Ok = 'False'; ElapsedMs = '1'
        Error = 'shipment was TENDER REJECTED' }
    Add-CsvRow -Path $srPath -Columns $cols -Row @{
        TimestampUtc = Get-UtcTimestamp; RunId = 'run-gate'; ScenarioId = 'S04_ORIGIN'; TestCaseId = 'S04_ORIGIN@TENDERED'
        Status = 'TENDERED'; QueueLabel = $s01.QueueLabel; LegacyShipNum = '0'; SystemLoadId = '2'
        RequiredStatus = 'TENDERED'; StatusReached = 'TENDERED'; Ok = 'True'; ElapsedMs = '1'; Error = '' }

    # A skipped MODIFY is a FAILED case, so the runner exits non-zero by
    # design - collect its output line by line and expect the throw.
    $lines = @(); $thrown = ''
    try {
        & $send -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-gate' -MsgTypes @(Get-HarnessModifyMsgTypes) -DryRun 6>&1 |
            ForEach-Object { $lines += [string]$_ }
    } catch { $thrown = $_.Exception.Message }
    $out = $lines -join "`n"
    Assert-Match $thrown '1 message\(s\) failed' 'the skip is reported as a failed case, not swallowed'
    Assert-Match $out '1 test case\(s\) failed their status push earlier in this run'
    Assert-Match $out 'MODIFY\s+S01_NON_ALC.*SKIPPED - required status not reached' 'the failed case is skipped'
    Assert-True ($out -notmatch 'MODIFY\s+S04_ORIGIN.*SKIPPED') 'the passing case is not'
}

# ---------------------------------------------------------------- after the MODIFY
It 'Wait-StatusChangeAfterModify reports a move off the pushed status as soon as it sees it' {
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    $set.AfterModifyObserveSeconds = 120; $set.PollIntervalSeconds = 5
    $n = [pscustomobject]@{ I = 0 }
    $reader = { param($Ship) $n.I++; if ($n.I -lt 3) { return '310' } return '305' }.GetNewClosure()
    $r = Wait-StatusChangeAfterModify -ShipmentNumber '10450003' -RequiredStatus 'TENDERED' -Settings $set -StatusReader $reader -Sleeper { param($s) }
    Assert-True $r.Ok 'the read worked'
    Assert-True $r.Changed 'and the status moved'
    Assert-Equal 'PLANNED' $r.Observed 'decoded through the map, named not numbered'
    Assert-Equal 3 $r.Polls
}

It 'Wait-StatusChangeAfterModify reports "held" when nothing moves within the window, and NOT FOUND for a missing load' {
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    $set.AfterModifyObserveSeconds = 10; $set.PollIntervalSeconds = 5
    $held = Wait-StatusChangeAfterModify -ShipmentNumber '10450003' -RequiredStatus 'TENDERED' -Settings $set -StatusReader { param($Ship) '310' } -Sleeper { param($s) }
    Assert-True ($held.Ok -and -not $held.Changed)
    Assert-Equal 'TENDERED' $held.Observed
    $gone = Wait-StatusChangeAfterModify -ShipmentNumber '10450003' -RequiredStatus 'TENDERED' -Settings $set -StatusReader { param($Ship) '' } -Sleeper { param($s) }
    Assert-True $gone.Changed
    Assert-Equal 'NOT FOUND' $gone.Observed 'a never-added shipment reads as NOT FOUND, not as blank'
    $boom = Wait-StatusChangeAfterModify -ShipmentNumber '10450003' -RequiredStatus 'TENDERED' -Settings $set -StatusReader { param($Ship) throw 'ORA-12170: TNS:Connect timeout' } -Sleeper { param($s) }
    Assert-True (-not $boom.Ok)
    Assert-Match $boom.Error 'ORA-12170' 'read errors survive verbatim'
    $none = Wait-StatusChangeAfterModify -ShipmentNumber '10450003' -RequiredStatus 'TENDERED' -Settings $set
    Assert-Equal 'UNVERIFIED' $none.Observed
}

It 'Send-Payloads is batched: all ADDs, one settle wait, all pushes; all MODIFYs, one settle wait, one read per case' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'Get-SettleSeconds' 'one settle wait per batch, from config.timing'
    Assert-Match $t 'addSettleSeconds' 'single-ADD wait'
    Assert-Match $t 'batchSettleSeconds' 'multi-ADD wait'
    Assert-True ($t -notmatch 'Start-Sleep -Seconds \$delay') 'no per-message DelayAfterSeconds wait any more - that is what made it slow'
    Assert-Match $t 'status-after-modify\.csv' 'its own file - the push outcomes in status-results.csv gate the MODIFY and must not be mixed with observations'
    Assert-Match $t '\$row\.MsgType -eq \$lastType' 'only after the closing message of the case'
    Assert-Match $t 'Update-RegressionCsv' 'the owner''s CSV is written after the ADD phase and updated after the MODIFY phase'
    Assert-Match $t 'StatusAfterAdd' 'status after ADD is read and recorded before the push'
    Assert-Equal 'StatusAfterModify' $HarnessAfterModifyColumns[9]
}

# ---------------------------------------------------------------- what TMS made of the load (2026-09-22)
It 'the facts and legs queries are read from config, each with one bind, and legsSql needs its key format' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    Assert-Match $s.LoadFactsSql '^SELECT C\.CARR_CD, C\.SRVC_CD, C\.NUM_STOP FROM LD_LEG_T C WHERE C\.LD_LEG_ID = \?$' 'carrier, service, stops - in that order, by load id'
    Assert-Match $s.LegsSql '^SELECT A\.SHPM_NUM FROM SHPM_T A WHERE A\.SHPM_NUM LIKE \?$' 'the shipment rows, by LIKE'
    Assert-Equal 'S{SHIPMENT_ID}_%' $s.LegsKeyFormat
    $two = New-LoadCfg -Mutate { param($c) $c.loadDatabase.queries.loadFactsSql = 'SELECT 1 FROM DUAL WHERE ? = ?' }
    Assert-Throws { Get-LoadDbSettings -Config $two } "exactly one '\?' bind"
    $noFmt = New-LoadCfg -Mutate { param($c) $c.loadDatabase.legsKeyFormat = '' }
    Assert-Throws { Get-LoadDbSettings -Config $noFmt } 'legsKeyFormat'
    $badFmt = New-LoadCfg -Mutate { param($c) $c.loadDatabase.legsKeyFormat = 'S_%' }
    Assert-Throws { Get-LoadDbSettings -Config $badFmt } 'SHIPMENT_ID'
    $off = New-LoadCfg -Mutate { param($c) $c.loadDatabase.queries.loadFactsSql = ''; $c.loadDatabase.queries.legsSql = '' }
    $rd = New-LoadDbReaders -Config $off -QueryInvoker (New-FakeQuery -Lines @("COLS`tX", "END`t0")).Invoker
    Assert-True ($null -eq $rd.FactsReader) 'no facts query, no facts reader'
    Assert-True ($null -eq $rd.LegsReader) 'no legs query, no legs reader'
}

It 'the facts reader returns carrier / service / stops by column POSITION, null for no row, and refuses ambiguity' {
    $cfg = New-LoadCfg
    $f = New-FakeQuery -Lines @("COLS`tCARR_CD`tSRVC_CD`tNUM_STOP", "ROW`tSSM_DONOTUSE`tT-SSM`t2", "END`t1")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    $r = & $rd.FactsReader '23360333'
    Assert-Equal 'SSM_DONOTUSE' $r.Carrier
    Assert-Equal 'T-SSM' $r.Service 'SRVC_CD is what TMS shows as the service id'
    Assert-Equal '2' $r.Stops
    Assert-Equal '23360333' ($f.State.Calls[0].Binds -join ',') 'bound by load id'
    $nullCarrier = New-FakeQuery -Lines @("COLS`tCARR_CD`tSRVC_CD`tNUM_STOP", "ROW`t\N`tP-DRY`t3", "END`t1")
    $r2 = & (New-LoadDbReaders -Config $cfg -QueryInvoker $nullCarrier.Invoker).FactsReader '23360334'
    Assert-Equal '' $r2.Carrier 'a NULL carrier (the load was un-rated) reads blank'
    Assert-Equal 'P-DRY' $r2.Service
    $none = New-FakeQuery -Lines @("COLS`tCARR_CD`tSRVC_CD`tNUM_STOP", "END`t0")
    Assert-True ($null -eq (& (New-LoadDbReaders -Config $cfg -QueryInvoker $none.Invoker).FactsReader '1')) 'no row, no facts'
    $twoRows = New-FakeQuery -Lines @("COLS`tCARR_CD`tSRVC_CD`tNUM_STOP", "ROW`tA`tB`t1", "ROW`tC`tD`t2", "END`t2")
    Assert-Throws { & (New-LoadDbReaders -Config $cfg -QueryInvoker $twoRows.Invoker).FactsReader '1' } 'ambiguous'
}

It 'the legs reader binds the LIKE key and keeps only this shipment''s S<digits>_n_m rows, sorted' {
    $cfg = New-LoadCfg
    # The LIKE catches a longer number and a stray row; only the two real legs survive.
    $f = New-FakeQuery -Lines @("COLS`tSHPM_NUM", "ROW`tS95002510_2_1", "ROW`tS95002510_1_1", "ROW`tS950025101_1_1", "ROW`tS95002510_X", "END`t4")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    $legs = @(& $rd.LegsReader '95002510')
    Assert-Equal 'S95002510_1_1,S95002510_2_1' ($legs -join ',')
    Assert-Equal 'S95002510_%' ($f.State.Calls[0].Binds -join ',') 'legsKeyFormat with the digits inside, bound - never interpolated'
    Assert-Match $f.State.Calls[0].Sql 'SHPM_T'
}

It 'Read-LoadFacts records every fact as a string, blanks what it cannot read, and never throws' {
    $cfg = New-LoadCfg
    $factsQ = New-FakeQuery -Lines @("COLS`tCARR_CD`tSRVC_CD`tNUM_STOP", "ROW`tWENL`tT-DRY`t3", "END`t1")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $factsQ.Invoker
    # The same fake answers both queries here, so the legs read sees the facts
    # row and filters it away: legs = 0, which is still a read, not a blank.
    $x = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '23360927' -FactsReader $rd.FactsReader -LegsReader $rd.LegsReader
    Assert-Equal 'WENL' $x.Carrier
    Assert-Equal 'T-DRY' $x.Service
    Assert-Equal '3' $x.Stops
    Assert-Equal '0' $x.Legs
    Assert-Equal '' $x.Error
    Assert-Equal 'WENL T-DRY, 0 leg(s), 3 stop(s)' (Format-LoadFacts $x)

    $blank = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '23360927'
    Assert-Equal '' $blank.Carrier; Assert-Equal '' $blank.Legs; Assert-Equal '' $blank.Error
    Assert-Equal '' (Format-LoadFacts $blank) 'nothing read, nothing printed'
    $noLoad = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '' -FactsReader $rd.FactsReader -LegsReader $rd.LegsReader
    Assert-Equal '' $noLoad.Carrier 'no load id, no facts read'
    Assert-Equal 0 ($factsQ.State.Calls | Where-Object { $_.Binds -contains '' }).Count 'nothing bound blank'

    $boom = { param($Id) throw 'ORA-00942: table or view does not exist' }
    $failed = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '23360927' -FactsReader $boom -LegsReader $rd.LegsReader
    Assert-Match $failed.Error 'load facts read failed for load 23360927: ORA-00942' 'recorded, verbatim'
    Assert-Equal '0' $failed.Legs 'the other read still happened'
}

It 'the four facts ride on status-results.csv, status-after-modify.csv and the regression CSV, read in both phases' {
    foreach ($c in @('CarrierCode', 'ServiceCode', 'Stops', 'Legs')) {
        Assert-True ($HarnessStatusResultColumns -contains $c) "status-results has $c"
        Assert-True ($HarnessAfterModifyColumns -contains $c) "status-after-modify has $c"
    }
    $reg = $HarnessRegressionCsvColumns
    Assert-Equal 'TestCase,TestName,ShipmentId,LoadId,StatusAfterAdd,StatusChange,StatusAfterChange,CarrierAfterAdd,ServiceAfterAdd,LegsAfterAdd,StatusAfterModify,CarrierAfterModify,ServiceAfterModify,LegsAfterModify,PassFail,Notes' ($reg -join ',') 'the owner''s columns, PassFail and Notes still last'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Equal 2 ([regex]::Matches($t, 'Read-LoadFacts -ShipmentNumber')).Count 'once after the push, once after the MODIFYs'
    Assert-Match $t 'CarrierAfterAdd = \$facts\.Carrier' 'after the push -> the regression CSV'
    Assert-Match $t 'LegsAfterModify = \$facts\.Legs' 'after the MODIFYs -> the regression CSV'
    Assert-Match $t 'FactsReader = \$readers\.FactsReader' 'the readers come from the same New-LoadDbReaders set'
    $p = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Publish-RunReport.ps1'))
    Assert-Match $p "'Carrier / Service after ADD', 'Legs after ADD', 'Carrier / Service after MODIFY', 'Legs after MODIFY'" 'and into the Results sheet'
}

It 'the setup round is sent AFTER the ADD settle wait and gets its own settle before the pushes' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    $iAdds = $t.IndexOf('foreach ($row in $adds) {')
    $iWait = $t.IndexOf('before the setup messages')
    $iSetups = $t.IndexOf('foreach ($setupRound in $setupRounds) {')
    Assert-True ($iAdds -gt 0 -and $iWait -gt $iAdds -and $iSetups -gt $iWait) 'ADDs, then the wait, then the setup rounds'
    # Since 2026-09-24 the setups go out in rounds by kind (MODIFY, gap,
    # MODIFY2 ...) with timing.setupGapSeconds between rounds.
    Assert-Match $t 'before sending \$\(\$setupRound\.Kind\)' 'a wait between setup rounds'
    Assert-True ($t -notmatch 'foreach \(\$row in \$addPhase\)') 'the ADD phase no longer interleaves setups with ADDs'
    Assert-Match $t "\`$settleFor = \`$setupsSentNow\.Count; \`$settleWhat = 'setup message\(s\)'" 'the wait before the pushes follows the setup round when there was one'
    # 2026-09-30: the single-test 60 s must NOT shorten the wait after a
    # setup round - five DD single tests pushed a minute after the stop
    # message and found one leg. The override is guarded by "no setup sent".
    Assert-Match $t 'if \(\$setupsSentNow\.Count -eq 0\) \{\s*\$oneCase = Get-SingleTestSettleSeconds' 'the single-test settle applies only when no setup message went out; after a setup round the four minutes stand'
}

# ---------------------------------------------------------------- pre-flight on the TMS side
It 'Get-LoadDbShipmentPresence asks SHPM_T for the templated keys in one IN-list query and maps hits back to bare ids' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    $f = New-FakeQuery -Lines @("COLS`tSHPM_NUM", "ROW`tS10000002_1_1", "END`t1")
    $p = Get-LoadDbShipmentPresence -Settings $s -ShipmentNumbers @('10000001', '10000002', '10000003') -Password 'x' -Invoker $f.Invoker
    Assert-Equal 1 $f.State.Calls.Count 'one query for the whole batch'
    Assert-Match $f.State.Calls[0].Sql '^SELECT SHPM_NUM FROM SHPM_T WHERE SHPM_NUM IN \(\?, \?, \?\)$' 'binds, never interpolated values'
    Assert-Equal 'S10000001_1_1,S10000002_1_1,S10000003_1_1' ($f.State.Calls[0].Binds -join ',') 'templated keys'
    Assert-True (-not $p['10000001']) 'absent'
    Assert-True $p['10000002'] 'the one TMS already has'
    Assert-True (-not $p['10000003'])
}

It 'a real ADD send refuses to run without a passing PreFlight for this run (guardrail 13)' {
    $gen  = Join-Path $RepoRoot 'Generate-Payloads.ps1'
    $tp   = Join-Path $RepoRoot 'Test-Payload.ps1'
    $send = Join-Path $RepoRoot 'Send-Payloads.ps1'
    $outRoot = Join-Path $TestTmp 'out15pf'
    & $gen -ConfigPath $TestConfig -OutRoot $outRoot -StateDir (Join-Path $TestTmp 'state15pf') -RunId 'run-pf' -Only @('S01_NON_ALC') -Statuses @('TENDERED') 6>$null
    & $tp -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-pf' 6>$null
    # No preflight results at all: refused, naming the command to run.
    Assert-Throws { & $send -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-pf' -MsgTypes @('ADD') 6>$null } 'Verify-Ids.ps1 -Mode PreFlight'
    # A recorded FAILURE: refused too.
    $pf = Join-Path $outRoot 'run-pf/verify-preflight-results.csv'
    $m = @(Import-Csv -Path (Join-Path $outRoot 'run-pf/manifest.csv'))
    $id = [string]$m[0].LegacyShipNum
    Set-Content -Path $pf -Encoding ASCII -Value @('"Id","Role","State","Expected","Ok"', "`"$id`",`"ADD`",`"FOUND`",`"absent`",`"False`"")
    Assert-Throws { & $send -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-pf' -MsgTypes @('ADD') 6>$null } 'recorded 1 failure'
    # Results that do not cover this run's id: refused.
    Set-Content -Path $pf -Encoding ASCII -Value @('"Id","Role","State","Expected","Ok"', '"10000000","ADD","MISSING","absent","True"')
    Assert-Throws { & $send -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-pf' -MsgTypes @('ADD') 6>$null } 'do not cover ADD id'
    # The MODIFY phase and -DryRun are not gated on it.
    $out = @(& $send -ConfigPath $TestConfig -OutRoot $outRoot -RunId 'run-pf' -MsgTypes @('ADD') -DryRun 6>&1) -join "`n"
    Assert-Match $out 'would send' 'dry run walks regardless'
    # The UI runs PreFlight in its ADD phase and never uses the override.
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $ui '-Mode PreFlight' 'the UI pre-flights before Send ADD'
    Assert-True ($ui -notmatch 'SkipIdCheck') 'and never bypasses the gate'
}

# ---------------------------------------------------------------- regression CSV
It 'the regression CSV is created after the ADD phase and updated in place after the MODIFY phase, keeping the owner''s PassFail' {
    $p = Join-Path $TestTmp 'results15/20260903-170000.csv'
    # ADD phase: two cases.
    [void](Update-RegressionCsv -Path $p -Rows @(
        @{ TestCase = 'S01_NON_ALC@TENDERED'; TestName = 'Baseline repeat'; ShipmentId = '10000001'; LoadId = '23300001'
           StatusAfterAdd = 'PLANNED'; StatusChange = 'TENDERED'; StatusAfterChange = 'TENDERED'; Notes = '' },
        @{ TestCase = 'S04_ORIGIN@OPEN'; TestName = 'Origin change'; ShipmentId = '10000002'; LoadId = ''
           StatusAfterAdd = 'PLANNED'; StatusChange = 'OPEN'; StatusAfterChange = 'FAILED'; Notes = 'push: not defined' }))
    $rows = @(Import-Csv -Path $p)
    Assert-Equal 2 $rows.Count
    Assert-Equal ($HarnessRegressionCsvColumns -join ',') (@($rows[0].PSObject.Properties.Name) -join ',') 'the owner''s column set, in order'
    Assert-Equal '' $rows[0].StatusAfterModify 'not known yet'
    Assert-Equal '' $rows[0].PassFail 'the owner''s column starts blank'

    # The owner types a verdict between the phases.
    $edited = @(Import-Csv -Path $p)
    $edited[0].PassFail = 'PASS'
    $edited | Export-Csv -Path $p -NoTypeInformation -Encoding ASCII

    # MODIFY phase: the status after the MODIFY lands, and a never-added case appears.
    [void](Update-RegressionCsv -Path $p -Rows @(
        @{ TestCase = 'S01_NON_ALC@TENDERED'; StatusAfterModify = 'PLANNED'; Notes = '' },
        @{ TestCase = 'S07_NEVER_ADDED@TENDERED'; TestName = 'Never-added MODIFY'; ShipmentId = '10000009'; StatusChange = 'TENDERED'; StatusAfterModify = 'NOT FOUND' }))
    $after = @(Import-Csv -Path $p)
    Assert-Equal 3 $after.Count 'the new case was appended'
    $s01 = @($after | Where-Object { $_.TestCase -eq 'S01_NON_ALC@TENDERED' })[0]
    Assert-Equal 'PLANNED' $s01.StatusAfterModify
    Assert-Equal 'PASS' $s01.PassFail 'the owner''s verdict survives the update'
    Assert-Equal '23300001' $s01.LoadId 'earlier columns untouched'
    Assert-Equal 'TENDERED' $s01.StatusAfterChange
    $s07 = @($after | Where-Object { $_.TestCase -eq 'S07_NEVER_ADDED@TENDERED' })[0]
    Assert-Equal 'NOT FOUND' $s07.StatusAfterModify
    Assert-Equal '' $s07.StatusAfterAdd 'a never-added case has no ADD, so nothing is invented for it'
}

It 'the regression CSV path is dated, lives under reporting.regressionCsvDir, and is remembered per run for the MODIFY phase' {
    $cfg = New-LoadCfg -Mutate { param($c) $c.reporting.regressionCsvDir = 'results15b' }
    $runDir = Join-Path $TestTmp 'run15b'
    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    Assert-Equal '' (Get-RegressionCsvPath -Config $cfg -HarnessRoot $TestTmp -RunDir $runDir) 'nothing yet, and nothing created without -CreateIfMissing'
    $p1 = Get-RegressionCsvPath -Config $cfg -HarnessRoot $TestTmp -RunDir $runDir -CreateIfMissing
    Assert-Match $p1 'results15b[\\/]\d{8}-\d{6}\.csv$' 'named by date and time'
    $p2 = Get-RegressionCsvPath -Config $cfg -HarnessRoot $TestTmp -RunDir $runDir
    Assert-Equal $p1 $p2 'the second phase finds the same file'
    Assert-True (Test-Path (Join-Path $runDir 'regression-csv.path')) 'remembered in the run directory'
}

# ---------------------------------------------------------------- return to open
It 'the return-to-open element and OperationName come from config, and the shipped value is the one TS1 accepts' {
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    Assert-Equal 'processLoadReturnToOpen' $set.ReturnToOpenOperationName 'lower-case p - ProcessLoadReturnToOpen is "not defined" on TS1 (2026-09-03)'
    Assert-Equal 'processLoadReturnToOpen' $set.ReturnToOpenElement
    $env1 = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '1' -SystemPlanId '9999' `
                -ReturnToOpenElement $set.ReturnToOpenElement -ReturnToOpenOperationName $set.ReturnToOpenOperationName
    Assert-Match $env1 '<ns0:processLoadReturnToOpen xmlns:ns0="http://www\.i2\.com/cis">'
    Assert-Match $env1 '<ns0:OperationName>processLoadReturnToOpen</ns0:OperationName>'
    Assert-Match $env1 '</ns0:processLoadReturnToOpen>'
    Assert-Match $env1 '<ns0:SystemPlanID>9999</ns0:SystemPlanID>' 'the plan id constant is still sent'
    # Defaults keep the old spelling so the historical tests still describe what was sent before.
    $env0 = New-StatusApiEnvelope -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '1' -SystemPlanId '9999'
    Assert-Match $env0 '<ns0:OperationName>ProcessLoadReturnToOpen</ns0:OperationName>'
}

It 'Invoke-StatusApiOperation sends the configured return-to-open name' {
    $set = Get-StatusApiSettings -Config (New-LoadCfg)
    $seen = [pscustomobject]@{ Body = '' }
    $inv = { param($Url, $Body, $T) $seen.Body = $Body; return [pscustomobject]@{ StatusCode = 200; Body = '<ok/>'; Transport = '' } }.GetNewClosure()
    $null = Invoke-StatusApiOperation -Operation 'ProcessLoadReturnToOpen' -SystemLoadId '1' -Settings $set -HttpInvoker $inv
    Assert-Match $seen.Body '<ns0:OperationName>processLoadReturnToOpen</ns0:OperationName>'
    # -cnotmatch: the two spellings differ only by case, and -notmatch ignores case.
    Assert-True ($seen.Body -cnotmatch 'ProcessLoadReturnToOpen') 'the rejected spelling is gone from the wire'
}

# ---------------------------------------------------------------- wiring
It 'both status entry points build the load database readers rather than re-implementing a lookup' {
    foreach ($f in @('Set-ShipmentStatus.ps1', 'Send-Payloads.ps1')) {
        $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot $f))
        Assert-Match $t 'New-LoadDbReaders' "$f builds the readers"
        Assert-Match $t '-StatusReader\s+\$statusReader' "$f passes the status reader to Set-ShipmentStatus"
        Assert-Match $t 'LoadDbPassword' "$f accepts a one-off load db password"
    }
}

It 'the probe exists, is read-only by construction and defaults its paths in the body' {
    $p = Join-Path $RepoRoot 'tools/Probe-LoadDb.ps1'
    Assert-True (Test-Path $p) 'tools/Probe-LoadDb.ps1'
    $t = [System.IO.File]::ReadAllText($p)
    Assert-Match $t 'Invoke-DbQuery' 'goes through the SELECT-only tool'
    Assert-True ($t -notmatch '(?i)\b(INSERT|UPDATE|DELETE|MERGE|DROP|ALTER|TRUNCATE)\s+(INTO|FROM|TABLE|SET)\b') 'no write statements anywhere in it'
}

It 'Resolve-DbQueryProgram prefers an installed class and falls back to source-launching DbQuery.java' {
    $cfg = New-LoadCfg -Mutate { param($c) $c.transportPaths.javaClassDir = 'java/classes-does-not-exist' }
    $p = Resolve-DbQueryProgram -Config $cfg -HarnessRoot $RepoRoot -OracleJdbcJar 'X:\ojdbc.jar'
    Assert-Equal 'source' $p.Mode 'no class dir -> source'
    Assert-Match $p.Target 'DbQuery\.java$'
    Assert-Equal 'X:\ojdbc.jar' $p.Classpath 'source launch needs only the driver on the classpath'
    $dir = Join-Path $TestTmp 'dbq-classes'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $dir 'DbQuery.class'), [byte[]](0xCA, 0xFE, 0xBA, 0xBE))
    $cfg2 = New-LoadCfg -Mutate { param($c) $c.transportPaths.javaClassDir = $dir }
    $p2 = Resolve-DbQueryProgram -Config $cfg2 -HarnessRoot $RepoRoot -OracleJdbcJar 'X:\ojdbc.jar'
    Assert-Equal 'class' $p2.Mode
    Assert-Equal 'DbQuery' $p2.Target
    Assert-Match $p2.Classpath 'dbq-classes'
}

# ---------------------------------------------------------------- a failed push must not close the gate
It 'a failed status push in the ADD phase is reported but does not throw - the ADDs went out and the UI gate must open' {
    # Live run 2026-09-07: four auto-accept lanes failed their push, the ADD
    # phase threw "4 message(s) failed", the UI never set AddDone, no interim
    # report was written and 83 good cases sat behind a gate that never
    # opened. Push failures are counted apart from message failures; the
    # MODIFY phase is where they surface as skipped (failed) cases.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t '\$script:pushFailed\+\+' 'push failures have their own counter'
    Assert-Match $t 'pushed to \{1\}: FAILED[\s\S]{0,400}\$script:pushFailed\+\+' 'a failed push increments pushFailed, not failed'
    Assert-True ($t -notmatch 'pushed to \{1\}: FAILED[\s\S]{0,400}\$script:failed\+\+') 'and never the message counter'
    Assert-Match $t 'if \(\$script:failed -gt 0\) \{ throw' 'the run still throws for failed MESSAGES'
    Assert-Match $t 'Status pushes: \{0\} failed' 'and says how many pushes failed'
    # The skipped-MODIFY path still counts as a failed message (tests above).
    Assert-Match $t 'SKIPPED - required status not reached[\s\S]{0,200}\$script:failed\+\+' 'a skipped MODIFY is a failed case'
}
