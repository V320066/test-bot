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
    # ChangesAfterAdd / ChangesAfterModify since 2026-09-30 (owner: "add rows
    # in the result doc of what changed").
    Assert-Equal 'TestCase,TestName,ShipmentId,LoadId,StatusAfterAdd,StatusChange,StatusAfterChange,CarrierAfterAdd,ServiceAfterAdd,LegsAfterAdd,ChangesAfterAdd,StatusAfterModify,CarrierAfterModify,ServiceAfterModify,LegsAfterModify,ChangesAfterModify,PassFail,Notes' ($reg -join ',') 'the owner''s columns, PassFail and Notes still last'
    Assert-True ($HarnessStatusResultColumns -contains 'Changes') 'status-results has Changes'
    Assert-True ($HarnessAfterModifyColumns -contains 'Changes') 'status-after-modify has Changes'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Equal 3 ([regex]::Matches($t, 'Read-LoadFacts -ShipmentNumber')).Count 'once after the push, once after the MODIFYs - and once at the stop before the push (the check list, 2026-10-30)'
    Assert-Match $t 'CarrierAfterAdd = \$facts\.Carrier' 'after the push -> the regression CSV'
    Assert-Match $t 'LegsAfterModify = \$facts\.Legs' 'after the MODIFYs -> the regression CSV'
    Assert-Match $t 'FactsReader = \$readers\.FactsReader' 'the readers come from the same New-LoadDbReaders set'
    $p = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Publish-RunReport.ps1'))
    Assert-Match $p "'Carrier / Service after ADD', 'Legs after ADD', 'Changes after ADD',\s*'Carrier / Service after MODIFY', 'Legs after MODIFY', 'Changes after MODIFY'" 'and into the Results sheet, with the Changes columns beside the legs'
    Assert-Match $t 'ChangesAfterAdd = \$changes' 'the after-push Changes cell -> the regression CSV'
    Assert-Match $t 'ChangesAfterModify = \$changes' 'the after-MODIFY Changes cell -> the regression CSV'
    # (since 2026-10-06 through the row's FAMILY reader set - Get-FamilyReaders - so a WRS / WMS case reads its own key)
    Assert-Equal 2 ([regex]::Matches($t, '-LegDetailsReader \$frLegDetails')).Count 'both facts reads pass the leg details reader'
    Assert-Equal 2 ([regex]::Matches($t, '\$fr = Get-FamilyReaders \$[Rr]ow\s+\$frFacts = \$null; \$frLegs = \$null; \$frLegDetails = \$null')).Count 'both taken from the row''s family reader set'
}

It 'the leg details reader returns the whole SHPM_T rows of the shipment, filtered and ordered like the legs reader' {
    $cfg = New-LoadCfg
    $s = Get-LoadDbSettings -Config $cfg
    Assert-Match $s.LegDetailsSql '^SELECT A\.SHPM_NUM, ' 'SHPM_NUM first - it is the filter and the L1 / L2 order'
    foreach ($c in @('FRM_SHPG_LOC_CD', 'TO_SHPG_LOC_CD', 'FRM_PKUP_DTT', 'TO_PKUP_DTT', 'FRM_DLVY_DTT', 'TO_DLVY_DTT', 'CDTY_CD', 'BS_WGT', 'TOT_PCE', 'RFRC_NUM3')) {
        Assert-Match $s.LegDetailsSql $c "legDetailsSql carries $c"
    }
    Assert-Equal 1 ([regex]::Matches($s.LegDetailsSql, '\?')).Count 'one bind'
    Assert-Equal 7 @($s.ChangeFacts).Count 'seven change groups shipped'
    Assert-Equal 'alc,origin,dest,pickup,delivery,commodity,weight' (@($s.ChangeFacts | ForEach-Object { $_.Label }) -join ',')
    foreach ($g in $s.ChangeFacts) {
        foreach ($col in @($g.LegColumns)) { Assert-Match $s.LegDetailsSql $col "group $($g.Label): column $col is in legDetailsSql" }
    }
    $f = New-FakeQuery -Lines @("COLS`tSHPM_NUM`tFRM_SHPG_LOC_CD`tTO_SHPG_LOC_CD`tRFRC_NUM3",
                                 "ROW`tS95002510_2_1`tLA`t21200`tN", "ROW`tS95002510_1_1`tLA`t30500`tN", "ROW`tS950025101_1_1`tX`tY`tZ", "END`t3")
    $rd = New-LoadDbReaders -Config $cfg -QueryInvoker $f.Invoker
    Assert-True ($null -ne $rd.LegDetailsReader) 'a leg details reader is built from legDetailsSql'
    $rows = @(& $rd.LegDetailsReader '95002510')
    Assert-Equal 2 $rows.Count 'the longer number is filtered away'
    Assert-Equal 'S95002510_1_1,S95002510_2_1' (@($rows | ForEach-Object { $_.SHPM_NUM }) -join ',') 'ordered by leg'
    Assert-Equal '30500' $rows[0].TO_SHPG_LOC_CD 'whole rows, by column name'
    Assert-Equal 'S95002510_%' ($f.State.Calls[0].Binds -join ',') 'bound with legsKeyFormat'
    $off = New-LoadCfg -Mutate { param($c) $c.loadDatabase.queries.PSObject.Properties.Remove('legDetailsSql') }
    Assert-True ($null -eq (New-LoadDbReaders -Config $off -QueryInvoker $f.Invoker).LegDetailsReader) 'no query, no reader'
    $x = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '1' -LegDetailsReader $rd.LegDetailsReader
    Assert-Equal 2 @($x.LegDetails).Count 'Read-LoadFacts carries the detail rows'
    $boom = { param($n) throw 'ORA-00942' }
    $y = Read-LoadFacts -ShipmentNumber '95002510' -SystemLoadId '1' -LegDetailsReader $boom
    Assert-Match $y.Error 'leg details read failed for shipment 95002510: ORA-00942' 'a failed read is a note, never a throw'
    Assert-Equal 0 @($y.LegDetails).Count
}

It 'a case gets ONLY the change groups its own payloads change, and the Changes cell reads them from the leg rows' {
    $cfg = New-LoadCfg
    $groups = (Get-LoadDbSettings -Config $cfg).ChangeFacts
    $fm = Import-HarnessFieldMap -Path (Join-Path $RepoRoot 'fieldmap.csv')
    $base = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'templates/record-baseline.txt'))
    # Non-alc flip: the flag is the only difference -> the alc group alone.
    $flip = 'N'; if ((Get-RecordField $base $fm 'NON_ALC_FLAG') -eq 'N') { $flip = 'Y' }
    $mod = Set-RecordField -Record $base -FieldMap $fm -Name 'NON_ALC_FLAG' -Value $flip
    Assert-Equal 'alc' (@(Get-CaseChangeGroups -Records @($base, $mod) -FieldMap $fm -ChangeFacts $groups) -join ',') 'only the group whose field changed'
    # A two-stop chain: stop 2 (dest + seq) then an origin change -> dest and origin, in config order.
    $stop2 = Set-RecordField -Record $base -FieldMap $fm -Name 'LOAD_SEQ_130' -Value '002'
    $stop2 = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'DESTINATION' -Value '21200'
    $newOrigin = 'STL '; if ((Get-RecordField $base $fm 'ORIGIN_1').Trim() -eq 'STL') { $newOrigin = 'FCL ' }   # real baseline: never assume its origin
    $orig  = Set-RecordField -Record $stop2 -FieldMap $fm -Name 'ORIGIN_1' -Value $newOrigin
    Assert-Equal 'origin,dest' (@(Get-CaseChangeGroups -Records @($base, $stop2, $orig) -FieldMap $fm -ChangeFacts $groups) -join ',') 'consecutive messages compared, config order kept'
    Assert-Equal 0 @(Get-CaseChangeGroups -Records @($base) -FieldMap $fm -ChangeFacts $groups).Count 'one message and no baseline: nothing to compare'
    Assert-Equal 'alc' (@(Get-CaseChangeGroups -Records @($mod) -FieldMap $fm -ChangeFacts $groups -Baseline $base) -join ',') 'a MODIFY-only case compares with the baseline'
    Assert-Equal 0 @(Get-CaseChangeGroups -Records @($base, $base) -FieldMap $fm -ChangeFacts $groups).Count 'identical messages change nothing'

    # The cell: two legs -> L1 / L2 prefixes; date pairs joined with ..;
    # the commodity group adds the load's service; a NULL reads '-'.
    $leg1 = [pscustomobject]@{ SHPM_NUM = 'S95003925_1_1'; FRM_SHPG_LOC_CD = 'STL'; TO_SHPG_LOC_CD = '30500'; FRM_PKUP_DTT = '2026-09-29 09:00:00'; TO_PKUP_DTT = '2026-09-30 09:00:00'; CDTY_CD = 'DRY'; RFRC_NUM3 = 'N'; BS_WGT = '29064'; TOT_PCE = '1211' }
    $leg2 = [pscustomobject]@{ SHPM_NUM = 'S95003925_2_1'; FRM_SHPG_LOC_CD = 'STL'; TO_SHPG_LOC_CD = '21200'; FRM_PKUP_DTT = '2026-09-29 09:00:00'; TO_PKUP_DTT = '2026-09-30 09:00:00'; CDTY_CD = 'DRY'; RFRC_NUM3 = $null; BS_WGT = '29064'; TOT_PCE = '1211' }
    $facts = [pscustomobject]@{ Carrier = 'WENL'; Service = 'T-DRY'; Stops = '3'; Legs = '2'; LegRows = @(); LegDetails = @($leg1, $leg2); Error = '' }
    Assert-Equal 'origin=L1:STL L2:STL, dest=L1:30500 L2:21200' (Format-ChangeFacts -Facts $facts -Groups @('dest', 'origin') -ChangeFacts $groups) 'two legs, config order, the groups asked for and no other'
    Assert-Equal 'pickup=L1:2026-09-29 09:00:00..2026-09-30 09:00:00 L2:2026-09-29 09:00:00..2026-09-30 09:00:00' (Format-ChangeFacts -Facts $facts -Groups @('pickup') -ChangeFacts $groups) 'a window is from..to'
    Assert-Equal 'commodity=L1:DRY L2:DRY service T-DRY' (Format-ChangeFacts -Facts $facts -Groups @('commodity') -ChangeFacts $groups) 'the commodity group carries the service the load was rated to'
    Assert-Equal 'alc=L1:N L2:-' (Format-ChangeFacts -Facts $facts -Groups @('alc') -ChangeFacts $groups) 'a NULL reads -'
    $one = [pscustomobject]@{ Carrier = ''; Service = ''; Stops = ''; Legs = '1'; LegRows = @(); LegDetails = @($leg1); Error = '' }
    Assert-Equal 'alc=N, weight=29064..1211' (Format-ChangeFacts -Facts $one -Groups @('weight', 'alc') -ChangeFacts $groups) 'one leg: no prefix; weight and pieces'
    Assert-Equal '' (Format-ChangeFacts -Facts $one -Groups @() -ChangeFacts $groups) 'no groups, no cell'
    Assert-Equal '' (Format-ChangeFacts -Facts $null -Groups @('alc') -ChangeFacts $groups) 'no facts, no cell'
    $noRows = [pscustomobject]@{ Carrier = ''; Service = ''; Stops = ''; Legs = ''; LegRows = @(); LegDetails = @(); Error = '' }
    Assert-Equal 'alc=-' (Format-ChangeFacts -Facts $noRows -Groups @('alc') -ChangeFacts $groups) 'no leg rows read: the group shows - rather than vanishing'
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
    # Since 2026-10-30 the basis is $settleSetups / $settleAdds: this process's messages, or - in the push stage after the pre-push stop - the run's from runlog.csv.
    Assert-Match $t "\`$settleFor = \`$settleSetups\.Count; \`$settleWhat = 'setup message\(s\)'" 'the wait before the pushes follows the setup round when there was one'
    Assert-Match $t '\$settleAdds = @\(\$addsSentNow\); \$settleSetups = @\(\$setupsSentNow\)' 'what this process sent, first'
    # 2026-09-30: the single-test 60 s must NOT shorten the wait after a
    # setup round - five DD single tests pushed a minute after the stop
    # message and found one leg. The override is guarded by "no setup sent".
    Assert-Match $t 'if \(\$settleSetups\.Count -eq 0\) \{\s*\$oneCase = Get-SingleTestSettleSeconds' 'the single-test settle applies only when no setup message went out; after a setup round the four minutes stand'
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
    # (the verb is {3}: "pushed to" for an SSM case, "verified at" for a never-pushed family - 2026-10-06)
    Assert-Match $t '\{3\} \{1\}: FAILED[\s\S]{0,400}\$script:pushFailed\+\+' 'a failed push increments pushFailed, not failed'
    Assert-True ($t -notmatch '\{3\} \{1\}: FAILED[\s\S]{0,400}\$script:failed\+\+') 'and never the message counter'
    Assert-Match $t "\`$verb = 'pushed to'\s+if \(-not \(Test-RowPushed \`$Row\)\) \{ \`$verb = 'verified at' \}" 'the verb follows the family'
    Assert-Match $t 'if \(\$script:failed -gt 0\) \{ throw' 'the run still throws for failed MESSAGES'
    Assert-Match $t 'Status pushes: \{0\} failed' 'and says how many pushes failed'
    # The skipped-MODIFY path still counts as a failed message (tests above).
    Assert-Match $t 'SKIPPED - required status not reached[\s\S]{0,200}\$script:failed\+\+' 'a skipped MODIFY is a failed case'
}

# ---------------------------------------------------------------- all-setup cases get a status after MODIFY (2026-09-30)
It 'an all-setup case (every MODIFY sent before the push) joins the status-after-MODIFY read instead of being skipped' {
    # Every regression CSV up to run-20260930-060408 had BLANK after-MODIFY
    # columns for S39_DD_LOAD_STOP_SEQUENCE (setup_actions=MODIFY;MODIFY2):
    # the case closes in the ADD phase, nothing put it in $closedNow, and no
    # read was ever scheduled (owner: "the last modify sent are related to
    # dd_load sequence whose operational status is not getting observed").
    # Not a wait-time matter - so the fix schedules the read, and changes
    # no wait. (Later on 2026-09-30 the owner moved S39 to the normal flow,
    # so no shipped row is all-setup any more; the read stays for any row
    # that is - -NormalFlowOn @() -SetupAllOn brings the shape back.)
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'function Get-AllSetupClosers' 'the closing setup row of every case with setups and no MODIFY phase'
    Assert-Match $t '\$manifestSelected = \$manifest' 'found on the -Only-narrowed manifest, BEFORE -MsgTypes narrows it to one phase'
    Assert-Match $t '\$allSetupClosers = @\(Get-AllSetupClosers -Rows \$manifestSelected\)' 'computed once per run'
    # only in a MODIFY phase (no -MsgTypes, or a MODIFY kind in it) - never in the ADD-only phase before the UI's gate
    Assert-Match $t '\$runsModifyPhase = \(@\(\$wantTypes\.Keys \| Where-Object \{ \$_ -ne ''ADD'' \}\)\)\.Count -gt 0' 'the ADD-only phase does not read them'
    Assert-Match $t 'if \(\$runsModifyPhase -and \$allSetupClosers\.Count -gt 0\) \{[\s\S]{0,900}\} else \{[\s\S]{0,400}return' 'a MODIFY phase with nothing to send still runs for them instead of returning'
    Assert-Match $t '\$wantsStatus = @\(@\(\$manifest\) \+ @\(\$allSetupClosers\)' 'the readers are built for them too'
    # gated exactly like a MODIFY: only a case whose push verified is read
    Assert-Match $t '\$closedInModifyPhase = \$closedNow\.Count' 'remembers how many closed in the MODIFY phase proper'
    Assert-Match $t '\$pushedOk = \$pushOutcome\.ContainsKey\(\$k\) -and \(Get-RowValue \$pushOutcome\[\$k\] ''Ok''\) -eq ''True''' 'status-results.csv re-read, so pushes made in THIS process count'
    Assert-Match $t 'if \(\$statusBlocked\.ContainsKey\(\$sideKey\) -or -not \$pushedOk\) \{ \$leftOut\+\+; continue \}' 'a failed or missing push keeps the case out'
    Assert-Match $t '\$closedNow \+= \$row; \$joined\+\+' 'the rest join $closedNow and go through the same read (status, facts, Changes, CSVs)'
    # no wait when nothing was sent in the MODIFY phase: their messages went out before the push
    Assert-Match $t 'if \(\$closedInModifyPhase -eq 0\) \{[\s\S]{0,200}\$settle = 0' 'no after-last-MODIFY settle for a run of all-setup cases alone'
    # the waits themselves are untouched by this
    Assert-Equal 100 ([int]$script:Cfg.timing.afterLastModifySettleSeconds) 'afterLastModifySettleSeconds as shipped (100 since 2026-10-15; 260 before)'
    Assert-Equal 240 ([int]$script:Cfg.timing.setupSettleSeconds) 'setupSettleSeconds unchanged'
}

# ---------------------------------------------------------------- the manual-step banner at the gate (owner, 2026-09-30)
It 'Send-Payloads prints the manual-step banner at the end of the ADD phase - where the UI stops - for every matching case' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    Assert-Match $t 'Get-ManualSteps -Config \$cfg -Cases \$gateCases' 'the config rule against the run''s ADD cases'
    Assert-Match $t 'if \(-not \$cancelled -and -not \$DryRun -and -not \$script:stoppedBeforePush -and \$adds\.Count -gt 0\) \{[\s\S]{0,1600}Get-ManualSteps -Config \$cfg -Cases \$gateCases -Stage ''afterStatusPush''' 'after the pushes, only when ADDs went out (single test and matrix alike), never in a dry run, never when this process stopped before the push (2026-10-30)'
    Assert-Match $t '\$loadIds\[\[string\]\$sr\.LegacyShipNum\] = \$id' 'load ids from status-results.csv, this process''s pushes included'
    Assert-Match $t 'Format-ManualStepBanner -Steps \$manual\)\) \{ Write-Host \$line -ForegroundColor Yellow -BackgroundColor DarkRed \}' 'highlighted: yellow on dark red'
    # and it comes BEFORE the MODIFY phase
    Assert-True ($t.IndexOf('Get-ManualSteps -Config $cfg') -lt $t.IndexOf('# ================================================================ MODIFY phase')) 'printed at the end of the ADD phase'
}

# ---------------------------------------------------------------- a mysql load section (2026-09-30)
It 'Get-LoadDbSettings accepts a mysql section (databaseName, port 3306, its own jar) and names the env var after the credential target' {
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    Assert-Equal 'oracle' $s.Type 'the shipped TMS load database is Oracle'
    Assert-Equal 'TMS_LOAD_DB_PASSWORD' $s.EnvVar 'the env var is <credentialTarget>_PASSWORD - unchanged for the shipped target'
    $cfg = New-LoadCfg -Mutate { param($c)
        $c.loadDatabase.type = 'mysql'; $c.loadDatabase.sid = ''; $c.loadDatabase.serviceName = ''
        $c.loadDatabase | Add-Member -NotePropertyName databaseName -NotePropertyValue 'tms_wm' -Force
        $c.loadDatabase.port = 3306; $c.loadDatabase.credentialTarget = 'TMS_WM_LOAD_DB'
        $c.loadDatabase | Add-Member -NotePropertyName jdbcJar -NotePropertyValue 'X:\mysql-connector-j.jar' -Force }
    $m = Get-LoadDbSettings -Config $cfg
    Assert-Equal 'mysql' $m.Type
    Assert-Equal 'jdbc:mysql://64.26.227.46:3306/tms_wm' $m.JdbcUrl 'a MySQL URL'
    Assert-Equal 'X:\mysql-connector-j.jar' $m.OracleJdbcJar 'its own driver (the property keeps its historical name)'
    Assert-Equal 'TMS_WM_LOAD_DB_PASSWORD' $m.EnvVar
    $noJar = New-LoadCfg -Mutate { param($c)
        $c.loadDatabase.type = 'mysql'; $c.loadDatabase.sid = ''
        $c.loadDatabase | Add-Member -NotePropertyName databaseName -NotePropertyValue 'tms_wm' -Force }
    Assert-Equal '' (Get-LoadDbSettings -Config $noJar).OracleJdbcJar 'a mysql section does NOT borrow the PCS section''s Oracle driver'
    $noName = New-LoadCfg -Mutate { param($c) $c.loadDatabase.type = 'mysql'; $c.loadDatabase.sid = '' }
    Assert-Throws { Get-LoadDbSettings -Config $noName } 'databaseName'
}

# ---------------------------------------------------------------- SQL Server through .NET SqlClient (2026-09-30)
It 'a sqlserver load section needs no driver jar or JVM: settings, connection string, bind translation, protocol lines and server lifecycle' {
    # The WM route's TMS (owner, 2026-09-30: Azure SQL, SQL Server
    # authentication). Settings: type, DatabaseName, an identifier URL, no jar.
    $cfg = New-LoadCfg
    $r = Resolve-HarnessConfigForQueue -Config $cfg -Queue (Get-AzureQueuePair).Azure   # whichever WM-side queue carries AZURE_TMS today (2026-10-13)
    $w = Get-LoadDbSettings -Config $r
    Assert-Equal 'sqlserver' $w.Type
    Assert-Equal 'bg18ts2tmdb' $w.DatabaseName
    Assert-Equal 1433 ([int]$w.Port)
    Assert-Equal 'jdbc:sqlserver://otldgx8t2ubgijn8f437kd9x.database.windows.net:1433;databaseName=bg18ts2tmdb' $w.JdbcUrl
    Assert-Equal 'TMS_WM_DB' $w.CredentialTarget
    Assert-Equal 'TMS_WM_DB_PASSWORD' $w.EnvVar
    Assert-Equal '' $w.OracleJdbcJar 'a sqlserver section borrows no Oracle jar'
    Assert-True (Test-DbQueryAvailable -Config $r -HarnessRoot $RepoRoot -Settings $w) 'available without any jar or JRE - SqlClient is in .NET'
    Assert-Equal ([string]$cfg.loadDatabase.queries.loadIdSql) $w.LoadIdSql 'queries inherited'
    Assert-True $w.SchemaKnown
    # The connection string: encrypted, read-only intent, SQL auth, the password inside (so never logged).
    $cs = Get-SqlClientConnectionString -Settings $w -Password 'pw!'
    $b = New-Object System.Data.SqlClient.SqlConnectionStringBuilder $cs
    Assert-Equal 'tcp:otldgx8t2ubgijn8f437kd9x.database.windows.net,1433' $b.DataSource
    Assert-Equal 'bg18ts2tmdb' $b.InitialCatalog
    Assert-Equal 'hu_ro_tmuser' $b.UserID
    Assert-Equal 'pw!' $b.Password
    Assert-True $b.Encrypt 'encrypted - Azure requires it'
    Assert-True (-not $b.TrustServerCertificate) 'and the certificate is checked'
    Assert-Equal 'ReadOnly' ([string]$b.ApplicationIntent)
    Assert-True (-not $b.IntegratedSecurity) 'SQL Server authentication, not Windows'
    # '?' binds become @p0, @p1 ... in order.
    $p = ConvertTo-SqlServerParameterSql -Sql 'SELECT X FROM T WHERE A = ? AND B IN (?, ?)'
    Assert-Equal 'SELECT X FROM T WHERE A = @p0 AND B IN (@p1, @p2)' $p.Sql
    Assert-Equal 3 $p.Count
    Assert-Equal 0 (ConvertTo-SqlServerParameterSql -Sql 'SELECT 1').Count
    # An IDataReader becomes DbQuery's wire protocol, parsed by the same parser.
    $dt = New-Object System.Data.DataTable
    [void]$dt.Columns.Add('SHPM_NUM', [string]); [void]$dt.Columns.Add('LD_LEG_ID', [decimal]); [void]$dt.Columns.Add('WHEN', [datetime]); [void]$dt.Columns.Add('NOTE', [string])
    [void]$dt.Rows.Add('S95004336_1_1', [decimal]23707009, [datetime]'2026-09-30 08:01:00', "a`ttab\and\back")
    $row2 = $dt.NewRow(); $row2['SHPM_NUM'] = 'S1_2_1'; $row2['LD_LEG_ID'] = [DBNull]::Value; $row2['WHEN'] = [DBNull]::Value; $row2['NOTE'] = [DBNull]::Value; $dt.Rows.Add($row2)
    $rd = $dt.CreateDataReader()
    $lines = @(ConvertTo-DbQueryLines -Reader $rd)
    $rd.Close()
    Assert-Equal "COLS`tSHPM_NUM`tLD_LEG_ID`tWHEN`tNOTE" $lines[0]
    Assert-Equal "ROW`tS95004336_1_1`t23707009`t2026-09-30 08:01:00`ta\ttab\\and\\back" $lines[1] 'invariant number, date as yyyy-MM-dd HH:mm:ss, DbQuery escaping'
    Assert-Equal "ROW`tS1_2_1`t\N`t\N`t\N" $lines[2] 'NULL is \N'
    Assert-Equal "END`t2" $lines[3]
    $parsed = ConvertFrom-DbQueryOutput -Lines $lines
    Assert-Equal 2 $parsed.RowCount
    Assert-Equal '23707009' ([string]$parsed.Rows[0].LD_LEG_ID)
    Assert-Equal "a`ttab\and\back" ([string]$parsed.Rows[0].NOTE) 'round-trips through the parser'
    Assert-True ($null -eq $parsed.Rows[1].LD_LEG_ID) 'NULL round-trips to $null'
    Assert-True (-not $parsed.Truncated)
    # The cap: TRUNCATED past MaxRows, END counts what was emitted.
    $dt2 = New-Object System.Data.DataTable; [void]$dt2.Columns.Add('N', [int]); 1..5 | ForEach-Object { [void]$dt2.Rows.Add($_) }
    $rd2 = $dt2.CreateDataReader(); $l2 = @(ConvertTo-DbQueryLines -Reader $rd2 -MaxRows 3); $rd2.Close()
    Assert-Equal "TRUNCATED`t3" $l2[4]
    Assert-Equal "END`t3" $l2[5]
    Assert-True (ConvertFrom-DbQueryOutput -Lines $l2).Truncated
    # A closed sqlserver "server" is dead; stopping one twice is safe.
    $fake = [pscustomobject]@{ Type = 'sqlserver'; Connection = $null; Process = $null; JdbcUrl = 'x'; User = 'u'; Queries = 0; Closed = $false }
    Assert-True (-not (Test-DbQueryServerAlive $fake)) 'no connection = not alive'
    Stop-DbQueryServer -Server $fake
    Assert-True $fake.Closed
    Stop-DbQueryServer -Server $fake
    Assert-Throws { Invoke-DbQueryServerRequest -Server $fake -Sql 'SELECT 1' } 'is closed'
    # The one-shot and server paths in Invoke-DbQuery branch on the engine before touching any jar.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/Harness.Common.ps1'))
    Assert-Match $t "\} elseif \(\(Get-SettingsDbType \`$Settings\) -eq 'sqlserver'\) \{" 'Invoke-DbQuery: the SqlClient one-shot'
    Assert-Match $t "if \(\(Get-SettingsDbType \`$Settings\) -eq 'sqlserver'\) \{\s+# SqlClient: the " 'Start-DbQueryServer: one connection for the run'
    Assert-True ($t.IndexOf("Get-SettingsDbType `$Settings) -eq 'sqlserver'") -lt $t.IndexOf('load database: oracleJdbcJar not found')) 'engine checked before any jar check'
    Assert-Match $t "if \(\`$Server\.PSObject\.Properties\['Type'\] -and \`$Server\.Type -eq 'sqlserver'\) \{\s+if \(-not \(Test-DbQueryServerAlive \`$Server\)\)" 'Invoke-DbQueryServerRequest dispatches to SqlClient'
}
It 'the leg readers keep the rows a family''s legsRowPattern names: WRS W<id>_<n> and WMS R14<id> count, the SSM _<n>_<m> default is unchanged (run-20261008-212802: Legs 0, Changes blank on every non-SSM case)' {
    # The shipped section: the SSM shape, and a bad regex is refused up front.
    $s = Get-LoadDbSettings -Config (New-LoadCfg)
    Assert-Equal '^\d+_\d+$' $s.LegsRowPattern 'config.json loadDatabase.legsRowPattern = the SSM shape'
    Assert-Equal '^\d+_\d+$' (Get-LoadDbSettings -Config (New-LoadCfg -Mutate { param($c) $c.loadDatabase.PSObject.Properties.Remove('legsRowPattern') })).LegsRowPattern 'absent = the same default'
    Assert-Throws { Get-LoadDbSettings -Config (New-LoadCfg -Mutate { param($c) $c.loadDatabase.legsRowPattern = '^(\d+$' }) } 'legsRowPattern is not a valid regex'
    Assert-Throws { Get-HarnessFamily -Config (New-LoadCfg -Mutate { param($c) $c.families.WRS.loadDatabase.legsRowPattern = '[' }) -Name 'WRS' } 'config.families.WRS.loadDatabase.legsRowPattern is not a valid regex'
    # The row test itself.
    Assert-True (Test-LoadDbLegRow -Settings $s -ShipmentNum 'S95002510_1_1' -Prefix 'S95002510_') 'an SSM leg'
    Assert-True (-not (Test-LoadDbLegRow -Settings $s -ShipmentNum 'S950025101_1_1' -Prefix 'S95002510_')) 'a longer number is not a leg of the shorter'
    Assert-True (-not (Test-LoadDbLegRow -Settings $s -ShipmentNum 'W28000053_1' -Prefix 'W28000053_')) 'a WRS row under the SSM pattern: dropped - the 2026-10-08 blank'
    Assert-True (Test-LoadDbLegRow -Settings ([pscustomobject]@{ Other = 1 }) -ShipmentNum 'S1_1_1' -Prefix 'S1_') 'settings without the field fall back to the SSM shape'
    # WRS through the real family resolution: W28000053_1 counts, W280000531_1 does not, and the LIKE key is the family's.
    $wrsCfg = Resolve-HarnessConfigForFamily -Config (New-LoadCfg) -Family 'WRS'
    Assert-Equal '^\d+$' (Get-LoadDbSettings -Config $wrsCfg).LegsRowPattern 'the family''s pattern reaches the settings'
    $f = New-FakeQuery -Lines @("COLS`tSHPM_NUM", "ROW`tW28000053_1", "ROW`tW280000531_1", "ROW`tW28000053_1_1", "ROW`tW28000053_2", "END`t4")
    $rd = New-LoadDbReaders -Config $wrsCfg -QueryInvoker $f.Invoker
    $legs = @(& $rd.LegsReader '28000053')
    Assert-Equal 'W28000053_1,W28000053_2' ($legs -join ',') 'the WRS legs, and only them'
    Assert-Equal 'W28000053_%' ($f.State.Calls[0].Binds -join ',') 'bound with the WRS legs key'
    $f2 = New-FakeQuery -Lines @("COLS`tSHPM_NUM`tFRM_SHPG_LOC_CD`tTO_SHPG_LOC_CD`tRFRC_NUM3", "ROW`tW28000053_1`t71429`tSTL`tY", "ROW`tW280000531_1`tX`tY`tZ", "END`t2")
    $rd2 = New-LoadDbReaders -Config $wrsCfg -QueryInvoker $f2.Invoker
    $rows = @(& $rd2.LegDetailsReader '28000053')
    Assert-Equal 1 $rows.Count 'the leg details row survives too'
    Assert-Equal 'W28000053_1' $rows[0].SHPM_NUM
    Assert-Equal 'Y' $rows[0].RFRC_NUM3 'so the alc Changes cell has a value to show'
    # WMS: the row IS the key; a second leg as _<n> is allowed; a longer RMR key is not.
    $wmsCfg = Resolve-HarnessConfigForFamily -Config (New-LoadCfg) -Family 'WMS'
    Assert-Equal '^(_\d+)?$' (Get-LoadDbSettings -Config $wmsCfg).LegsRowPattern
    $f3 = New-FakeQuery -Lines @("COLS`tSHPM_NUM", "ROW`tR14639829", "ROW`tR146398291", "ROW`tR14639829_2", "END`t3")
    $rd3 = New-LoadDbReaders -Config $wmsCfg -QueryInvoker $f3.Invoker
    Assert-Equal 'R14639829,R14639829_2' (@(& $rd3.LegsReader '639829') -join ',')
    Assert-Equal 'R14639829%' ($f3.State.Calls[0].Binds -join ',')
    # And the SSM reader is exactly what it was.
    $f4 = New-FakeQuery -Lines @("COLS`tSHPM_NUM", "ROW`tS95002510_2_1", "ROW`tS95002510_1_1", "ROW`tS950025101_1_1", "ROW`tS95002510_X", "END`t4")
    Assert-Equal 'S95002510_1_1,S95002510_2_1' (@(& (New-LoadDbReaders -Config (New-LoadCfg) -QueryInvoker $f4.Invoker).LegsReader '95002510') -join ',')
}
