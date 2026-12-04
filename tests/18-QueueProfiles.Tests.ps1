# QUEUE PROFILES (owner, 2026-10-13: "make it easier to change queues
# properties between wm and asb as they get interchanged a lot - make sure
# all properties are properly interchanged"). The route behind
# PCS.WM.I2.PAYLOAD (label WM) and PCS.WM.I2.PAYLOAD_ASB (label ASB) is
# swapped on the queue manager from time to time, so the queue that feeds
# the Azure TMS changes while the names - and the labels - do not. Every
# by-queue rule is therefore keyed by a PROFILE name (AZURE_TMS) and ONE
# line, routing.queueProfiles, says which queue carries it. These tests pin
# the indirection, the shipped config's shape (never WHICH queue carries the
# profile - that is the thing that flips) and the swap tool.

. (Join-Path $RepoRoot 'lib/StatusApi.Common.ps1')

$tool = Join-Path $RepoRoot 'tools/Swap-WmAsbQueues.ps1'
$dir18 = Join-Path $TestTmp 'profiles-18'
$null = New-Item -ItemType Directory -Force -Path $dir18

function New-ProfileCfg {
    # A synthetic config: two queues, one profile, every by-queue map keyed
    # by the profile; the LA queue carries nothing.
    param([string]$Carrier = 'Q.ONE', [hashtable]$Extra = @{})
    $json = @'
{
  "mq": { "queue": "Q.LA" },
  "routing": {
    "bothQueues": ["Q.LA", "Q.ONE"],
    "queueLabels": { "_comment": "x", "Q.LA": "LA", "Q.ONE": "WM", "Q.TWO": "ASB" },
    "queueProfiles": { "_comment": "x", "CARRIER": "PROF" }
  },
  "database": { "type": "oracle", "host": "pcs", "port": 1521, "serviceName": "ORAT", "user": "PCS_RO", "byQueue": { "_comment": "x" } },
  "loadDatabase": { "type": "oracle", "host": "tms", "port": 1521, "sid": "ABIQATM", "serviceName": "", "user": "SUPPORT", "credentialTarget": "TMS_LOAD_DB",
    "byQueue": { "_comment": "x", "PROF": { "type": "sqlserver", "host": "az", "port": 1433, "databaseName": "azdb", "user": "ro", "credentialTarget": "AZ_DB" } } },
  "statusApi": { "baseUrl": "https://soap.example/TransportationManager2", "environment": "TS1", "credentialTarget": "TMS_STATUS_API", "pushGapSeconds": 5,
    "byQueue": { "_comment": "x", "PROF": { "baseUrl": "https://apim.example/v1", "environment": "APIM", "credentialTarget": "APIM_KEY", "protocol": "json", "pushGapSeconds": 2,
      "json": { "subscriptionKeyHeader": "Ocp-Apim-Subscription-Key", "templates": { "returnToOpen": [ { "a": "{{loadId}}" } ], "tender": { "a": "{{loadId}}" }, "tenderAccept": { "a": "{{carrierId}}" }, "setLoadToPlanned": [ { "a": "{{loadId}}" } ] } } } } },
  "timing": { "addSettleMinimumByQueue": { "_comment": "x", "PROF": 140 }, "modifySettleMinimumByQueue": { "PROF": 140 }, "afterLastModifySettleByQueue": { "PROF": 150 } }
}
'@
    $cfg = $json.Replace('"CARRIER": "PROF"', ('"{0}": "PROF"' -f $Carrier)) | ConvertFrom-Json
    return $cfg
}

It 'Get-QueueProfile / Get-QueueRuleKeys / Find-QueueRuleEntry: a queue looks up its profile first, then its own name; no profiles block = by name only' {
    $cfg = New-ProfileCfg -Carrier 'Q.ONE'
    Assert-Equal 'PROF' (Get-QueueProfile -Config $cfg -Queue 'Q.ONE') 'the carrier'
    Assert-Equal 'PROF' (Get-QueueProfile -Config $cfg -Queue 'q.one') 'case-insensitive'
    Assert-Equal '' (Get-QueueProfile -Config $cfg -Queue 'Q.TWO') 'the other queue: none'
    Assert-Equal '' (Get-QueueProfile -Config $cfg -Queue '') 'no queue: none'
    Assert-Equal 'PROF,Q.ONE' ((Get-QueueRuleKeys -Config $cfg -Queue 'Q.ONE') -join ',') 'profile first, then the name'
    Assert-Equal 'Q.TWO' ((Get-QueueRuleKeys -Config $cfg -Queue 'Q.TWO') -join ',') 'no profile: the name alone'
    Assert-Equal 0 @(Get-QueueRuleKeys -Config $cfg -Queue '').Count
    $map = $cfg.loadDatabase.byQueue
    Assert-Equal 'PROF' ([string](Find-QueueRuleEntry -Config $cfg -Map $map -Queue 'Q.ONE').Name) 'the carrier finds the profile entry'
    Assert-True ($null -eq (Find-QueueRuleEntry -Config $cfg -Map $map -Queue 'Q.TWO')) 'the other finds nothing'
    Assert-True ($null -eq (Find-QueueRuleEntry -Config $cfg -Map $null -Queue 'Q.ONE')) 'no map, nothing'
    # An entry keyed by a queue NAME still works (the shape before 2026-10-13), and the profile wins when both exist.
    $map | Add-Member -NotePropertyName 'Q.TWO' -NotePropertyValue ([pscustomobject]@{ type = 'mysql'; host = 'my'; databaseName = 'd'; user = 'u' })
    Assert-Equal 'Q.TWO' ([string](Find-QueueRuleEntry -Config $cfg -Map $map -Queue 'q.two').Name) 'by name, case-insensitive'
    $map | Add-Member -NotePropertyName 'Q.ONE' -NotePropertyValue ([pscustomobject]@{ type = 'mysql'; host = 'my'; databaseName = 'd'; user = 'u' })
    Assert-Equal 'PROF' ([string](Find-QueueRuleEntry -Config $cfg -Map $map -Queue 'Q.ONE').Name) 'the profile is the explicit assignment and wins'
    # Which queues an entry name applies to - what the UI's startup log prints per queue.
    Assert-Equal 'Q.ONE' ((Get-QueuesForRuleKey -Config $cfg -Key 'PROF') -join ',') 'the profile -> its carrier'
    Assert-Equal 'Q.TWO' ((Get-QueuesForRuleKey -Config $cfg -Key 'Q.TWO') -join ',') 'a queue name -> itself'
    Assert-Equal 'Q.NOT.LISTED' ((Get-QueuesForRuleKey -Config $cfg -Key 'Q.NOT.LISTED') -join ',') 'a dotted name outside the labels -> itself'
    Assert-Equal 0 @(Get-QueuesForRuleKey -Config $cfg -Key 'NOBODY').Count 'an unassigned profile -> nobody'
    # No routing.queueProfiles at all: everything resolves by name, as before.
    $plain = New-ProfileCfg
    $plain.routing.PSObject.Properties.Remove('queueProfiles')
    Assert-Equal '' (Get-QueueProfile -Config $plain -Queue 'Q.ONE')
    Assert-Equal 'Q.ONE' ((Get-QueueRuleKeys -Config $plain -Queue 'Q.ONE') -join ',')
    $noRouting = [pscustomobject]@{ timing = [pscustomobject]@{ x = 1 } }
    Assert-Equal 'Q.ONE' ((Get-QueueRuleKeys -Config $noRouting -Queue 'Q.ONE') -join ',') 'no routing block: the name alone, no error'
}

It 'Resolve-HarnessConfigForQueue follows the profile: the carrier gets the TMS, the status API and the stamps; the other queue the original object; a template through a profile is ignored' {
    $cfg = New-ProfileCfg -Carrier 'Q.ONE'
    $r = Resolve-HarnessConfigForQueue -Config $cfg -Queue 'Q.ONE'
    Assert-True (-not [object]::ReferenceEquals($cfg, $r)) 'a copy'
    Assert-Equal 'Q.ONE' ([string]$r._resolvedForQueue) 'stamped with the QUEUE'
    Assert-Equal 'PROF' ([string]$r._resolvedProfile) 'and the profile'
    Assert-Equal 'sqlserver' (Get-DbType $r.loadDatabase)
    Assert-Equal 'jdbc:sqlserver://az:1433;databaseName=azdb' (Get-DbJdbcUrl -Section $r.loadDatabase)
    Assert-Equal '' ([string]$r.loadDatabase.sid) 'the Oracle SID blanked'
    Assert-Equal 'json' ([string]$r.statusApi.protocol)
    Assert-Equal 2 ([int](Get-StatusApiSettings -Config $r).PushGapSeconds) 'the profile''s push gap'
    Assert-True ([object]::ReferenceEquals($cfg.database, $r.database)) 'the message log: untouched'
    Assert-Equal 'Q.ONE' ([string](Resolve-HarnessConfigForQueue -Config $cfg -Queue 'q.one')._resolvedForQueue) 'case-insensitive, stamped as routing.queueLabels spells it'
    Assert-True ([object]::ReferenceEquals($cfg, (Resolve-HarnessConfigForQueue -Config $cfg -Queue 'Q.TWO'))) 'the other queue: the original'
    Assert-True ([object]::ReferenceEquals($cfg, (Resolve-HarnessConfigForQueue -Config $cfg -Queue 'Q.LA'))) 'LA: the original'
    Assert-True (Test-QueueSectionOverride -Config $cfg -Queue 'Q.ONE' -Section 'statusApi')
    Assert-True (-not (Test-QueueSectionOverride -Config $cfg -Queue 'Q.TWO' -Section 'statusApi'))
    $notes = @(Get-QueueDbNotes -Config $cfg -Queue 'Q.ONE')
    Assert-Equal 2 $notes.Count
    Assert-Match $notes[0] '^loadDatabase: Q\.ONE -> sqlserver ro@az:1433/azdb \(config\.loadDatabase\.byQueue\.PROF - routing\.queueProfiles\)$' 'the note names the profile'
    Assert-Match $notes[1] '^statusApi: Q\.ONE -> https://apim\.example/v1 \(config\.statusApi\.byQueue\.PROF - routing\.queueProfiles\)$'
    # Move the profile to the other queue: everything follows, nothing else to change.
    $moved = New-ProfileCfg -Carrier 'Q.TWO'
    Assert-True ([object]::ReferenceEquals($moved, (Resolve-HarnessConfigForQueue -Config $moved -Queue 'Q.ONE'))) 'Q.ONE now plain'
    $r2 = Resolve-HarnessConfigForQueue -Config $moved -Queue 'Q.TWO'
    Assert-Equal 'sqlserver' (Get-DbType $r2.loadDatabase) 'Q.TWO now has the TMS'
    Assert-Equal 'json' (Get-StatusApiSettings -Config $r2).Protocol 'and the JSON API'
    Assert-Equal 'Q.TWO' ([string]$r2._resolvedForQueue)
    # A template (blank host / baseUrl) reached through a profile is still a template.
    $tpl = New-ProfileCfg -Carrier 'Q.ONE'
    $tpl.loadDatabase.byQueue.PROF.host = ''
    $tpl.statusApi.byQueue.PROF.baseUrl = ' '
    Assert-True ([object]::ReferenceEquals($tpl, (Resolve-HarnessConfigForQueue -Config $tpl -Queue 'Q.ONE'))) 'blank = template = ignored'
}

It 'the timing floors follow the profile too: Get-QueueSettleFloor finds a profile-keyed entry for the carrier and nothing for the other queue' {
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor', 'Get-AddSettleFloor', 'Get-ModifySettleFloor') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}"); Assert-True $m.Success "$name exists"; Invoke-Expression $m.Value
    }
    $floorFn = [regex]::Match($t, "(?ms)^function Get-QueueSettleFloor \{.*?^\}").Value
    Assert-Match $floorFn 'Find-QueueRuleEntry -Config \$cfg -Map \$map -Queue' 'the floor lookup goes through the shared profile-aware lookup'
    $cfg = New-ProfileCfg -Carrier 'Q.ONE'
    $f = Get-AddSettleFloor -Queues @('Q.ONE')
    Assert-Equal 140 ([int]$f.Seconds) 'the carrier: the profile''s 140'
    Assert-Equal 'Q.ONE' $f.Queue 'named by QUEUE, which is what the console line says'
    Assert-Equal 140 ([int](Get-AddSettleFloor -Queues @('q.one')).Seconds) 'case-insensitive'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @('Q.TWO')).Seconds) 'the other queue: none'
    Assert-Equal 140 ([int](Get-ModifySettleFloor -Queues @('Q.TWO', 'Q.ONE')).Seconds) 'a mixed run: the largest'
    Assert-Equal 150 ([int](Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @('Q.ONE')).Seconds)
    $cfg = New-ProfileCfg -Carrier 'Q.TWO'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @('Q.ONE')).Seconds) 'moved: Q.ONE loses it'
    Assert-Equal 140 ([int](Get-AddSettleFloor -Queues @('Q.TWO')).Seconds) 'and Q.TWO has it'
    $cfg = [pscustomobject]@{ timing = [pscustomobject]@{ addSettleSeconds = 120 } }
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @('Q.ONE')).Seconds) 'no map, no routing: nothing, no error'
}

It 'the shipped config: the labels are the queue manager''s names, exactly one WM-side queue carries AZURE_TMS, every Azure rule is keyed by it, and the whole set follows the carrier' {
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    # Labels never move: WM is the plain queue, ASB the _ASB one, as the queue manager names them.
    Assert-Equal 'WM'  ([string]$cfg.routing.queueLabels.'PCS.WM.I2.PAYLOAD') 'WM = PCS.WM.I2.PAYLOAD'
    Assert-Equal 'ASB' ([string]$cfg.routing.queueLabels.'PCS.WM.I2.PAYLOAD_ASB') 'ASB = PCS.WM.I2.PAYLOAD_ASB'
    Assert-Equal 'LA'  ([string]$cfg.routing.queueLabels.'PCS.LA.I2.PAYLOAD')
    Assert-Equal 'PCS.LA.I2.PAYLOAD,PCS.WM.I2.PAYLOAD' (@($cfg.routing.bothQueues) -join ',') 'BOTH is still the LA + WM pair'
    Assert-True ($null -eq $cfg.routing.PSObject.Properties['_queueSwapNote']) 'the 2026-10-12 name-swap note is gone - names are never swapped any more'
    $pair = Get-AzureQueuePair
    Assert-True ($pair.Azure -eq $pair.Wm -or $pair.Azure -eq $pair.Asb) 'exactly one of the pair carries AZURE_TMS (Get-AzureQueuePair throws otherwise)'
    Assert-Equal 'AZURE_TMS' (Get-QueueProfile -Config $cfg -Queue $pair.Azure)
    Assert-Equal '' (Get-QueueProfile -Config $cfg -Queue $pair.Other) 'the other carries nothing'
    Assert-Equal '' (Get-QueueProfile -Config $cfg -Queue 'PCS.LA.I2.PAYLOAD') 'LA carries nothing'
    # Every Azure rule is keyed by the profile and NONE by a WM-side queue name - a second key would be a second place to forget.
    $maps = @(
        @{ Name = 'loadDatabase.byQueue';                 Map = $cfg.loadDatabase.byQueue },
        @{ Name = 'statusApi.byQueue';                    Map = $cfg.statusApi.byQueue },
        @{ Name = 'timing.addSettleMinimumByQueue';       Map = $cfg.timing.addSettleMinimumByQueue },
        @{ Name = 'timing.modifySettleMinimumByQueue';    Map = $cfg.timing.modifySettleMinimumByQueue },
        @{ Name = 'timing.afterLastModifySettleByQueue';  Map = $cfg.timing.afterLastModifySettleByQueue })
    foreach ($m in $maps) {
        Assert-True ([bool]$m.Map.PSObject.Properties['AZURE_TMS']) "$($m.Name) has an AZURE_TMS entry"
        foreach ($q in $pair.Wm, $pair.Asb, 'PCS.LA.I2.PAYLOAD') { Assert-True ($null -eq $m.Map.PSObject.Properties[$q]) "$($m.Name) is not keyed by the queue name $q" }
    }
    Assert-True ($null -eq $cfg.database.byQueue.PSObject.Properties['AZURE_TMS']) 'no Azure message log is known - database.byQueue carries no AZURE_TMS entry'
    # The carrier gets the whole set; the other queue the shipped Oracle / TS1 SOAP sections.
    $az = Resolve-HarnessConfigForQueue -Config $cfg -Queue $pair.Azure
    Assert-Equal 'sqlserver' (Get-DbType $az.loadDatabase) 'the Azure SQL TMS'
    Assert-Equal 'bg18ts2tmdb' ([string]$az.loadDatabase.databaseName)
    Assert-Equal 'TMS_WM_DB' ([string]$az.loadDatabase.credentialTarget)
    $azApi = Get-StatusApiSettings -Config $az
    Assert-Equal 'json' $azApi.Protocol 'the APIM JSON API'
    Assert-Equal 'APIM-NONPROD' $azApi.Environment
    Assert-Equal 'TMS_APIM_KEY' $azApi.CredentialTarget
    Assert-Equal 2 ([int]$azApi.PushGapSeconds) 'its 2 s push gap'
    foreach ($n in 'returnToOpen', 'tender', 'tenderAccept', 'setLoadToPlanned') { Assert-True ([bool]$azApi.JsonTemplates.PSObject.Properties[$n]) "template $n" }
    $ot = Resolve-HarnessConfigForQueue -Config $cfg -Queue $pair.Other
    Assert-True ([object]::ReferenceEquals($cfg, $ot)) 'the other WM-side queue: the original config'
    Assert-Equal 'oracle' (Get-DbType $ot.loadDatabase) 'Oracle ABIQATM'
    Assert-Equal 'ABIQATM' ([string]$ot.loadDatabase.sid)
    $otApi = Get-StatusApiSettings -Config $ot
    Assert-Equal 'soap' $otApi.Protocol 'TS1 SOAP'
    Assert-Equal 5 ([int]$otApi.PushGapSeconds) 'the shipped 5 s'
    # The waits: 95 / 100 / 100 on the carrier (the ADD one 95 since 2026-11-05, the MODIFY ones 100 since 2026-10-15), nothing on the other.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor', 'Get-AddSettleFloor', 'Get-ModifySettleFloor') {
        $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}"); Invoke-Expression $m.Value
    }
    Assert-Equal 95 ([int](Get-AddSettleFloor -Queues @($pair.Azure)).Seconds) 'after the ADDs'
    Assert-Equal 100 ([int](Get-ModifySettleFloor -Queues @($pair.Azure)).Seconds) 'after a MODIFY'
    Assert-Equal 100 ([int](Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @($pair.Azure)).Seconds) 'after the last MODIFY'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @($pair.Other)).Seconds) 'the other: ordinary waits'
    Assert-Equal 0 ([int](Get-ModifySettleFloor -Queues @($pair.Other)).Seconds)
    Assert-Equal 0 ([int](Get-QueueSettleFloor -Key 'afterLastModifySettleByQueue' -Queues @($pair.Other)).Seconds)
}

It 'tools/Swap-WmAsbQueues.ps1 moves AZURE_TMS between WM and ASB by editing the one routing.queueProfiles line: toggle, -Queue, -Show, -WhatIf; twice = byte-identical' {
    $src = Join-Path $RepoRoot 'config.json'
    $copy = Join-Path $dir18 'config-swap.json'
    Copy-Item -LiteralPath $src -Destination $copy -Force
    $before = [System.IO.File]::ReadAllBytes($copy)
    $pair = Get-AzureQueuePair
    # -Show and -WhatIf write nothing.
    $shown = @(& $tool -Show -ConfigPath $copy 6>&1 | ForEach-Object { "$_" })
    Assert-True (($shown -join "`n") -match ('\[AZURE_TMS\]')) '-Show names the carrier'
    Assert-True (($shown -join "`n") -match 'sqlserver' -and ($shown -join "`n") -match 'APIM-NONPROD \[json\]') 'and what it resolves to'
    $null = & $tool -ConfigPath $copy -WhatIf 6>&1
    Assert-True ([System.Linq.Enumerable]::SequenceEqual($before, [System.IO.File]::ReadAllBytes($copy))) '-WhatIf: untouched'
    # Toggle: the other queue now carries the profile, and ONLY the one line changed.
    $null = & $tool -ConfigPath $copy 6>&1
    $after = [System.IO.File]::ReadAllText($copy)
    $cfgA = $after | ConvertFrom-Json
    Assert-Equal 'AZURE_TMS' (Get-QueueProfile -Config $cfgA -Queue $pair.Other) 'moved to the other WM-side queue'
    Assert-Equal '' (Get-QueueProfile -Config $cfgA -Queue $pair.Azure) 'and off the first'
    $origLines = [System.IO.File]::ReadAllText($src) -split "`r?`n"
    $newLines = $after -split "`r?`n"
    Assert-Equal $origLines.Count $newLines.Count 'same line count'
    $changed = @(0..($origLines.Count - 1) | Where-Object { $origLines[$_] -cne $newLines[$_] })
    Assert-Equal 1 $changed.Count 'exactly ONE line differs'
    Assert-Match $origLines[$changed[0]] ('^\s*"' + [regex]::Escape($pair.Azure) + '": "AZURE_TMS",?\s*$') 'the queueProfiles line, before'
    Assert-Match $newLines[$changed[0]] ('^\s*"' + [regex]::Escape($pair.Other) + '": "AZURE_TMS",?\s*$') 'and after'
    Assert-True ($after.IndexOf("`r`n") -ge 0 -eq ([System.IO.File]::ReadAllText($src).IndexOf("`r`n") -ge 0)) 'line endings kept'
    Assert-True (-not (([System.IO.File]::ReadAllBytes($copy))[0] -eq 0xEF)) 'no BOM'
    # The labels did not move - the swap is of PROPERTIES, never of names.
    Assert-Equal ([string]$cfgA.routing.queueLabels.'PCS.WM.I2.PAYLOAD') 'WM'
    Assert-Equal ([string]$cfgA.routing.queueLabels.'PCS.WM.I2.PAYLOAD_ASB') 'ASB'
    # Everything follows: the TMS, the status API, the push gap, the waits.
    $r = Resolve-HarnessConfigForQueue -Config $cfgA -Queue $pair.Other
    Assert-Equal 'sqlserver' (Get-DbType $r.loadDatabase)
    Assert-Equal 'json' (Get-StatusApiSettings -Config $r).Protocol
    Assert-Equal 2 ([int](Get-StatusApiSettings -Config $r).PushGapSeconds)
    Assert-True ([object]::ReferenceEquals($cfgA, (Resolve-HarnessConfigForQueue -Config $cfgA -Queue $pair.Azure))) 'the first queue is plain now'
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'Send-Payloads.ps1'))
    foreach ($name in 'Get-QueueSettleFloor', 'Get-AddSettleFloor') { $m = [regex]::Match($t, "(?ms)^function $name \{.*?^\}"); Invoke-Expression $m.Value }
    $cfg = $cfgA
    Assert-Equal 95 ([int](Get-AddSettleFloor -Queues @($pair.Other)).Seconds) 'the waits moved too'
    Assert-Equal 0 ([int](Get-AddSettleFloor -Queues @($pair.Azure)).Seconds)
    # -Queue is explicit and idempotent; a label or a full name.
    $out = @(& $tool -ConfigPath $copy -Queue (Get-QueueLabel -Config $cfgA -QueueName $pair.Other) 6>&1 | ForEach-Object { "$_" })
    Assert-Match ($out -join "`n") '^Nothing to do' 'already there'
    $null = & $tool -ConfigPath $copy -Queue $pair.Azure 6>&1
    Assert-True ([System.Linq.Enumerable]::SequenceEqual($before, [System.IO.File]::ReadAllBytes($copy))) '-Queue <the original carrier>: byte-identical to the shipped file'
    $null = & $tool -ConfigPath $copy 6>&1
    $null = & $tool -ConfigPath $copy 6>&1
    Assert-True ([System.Linq.Enumerable]::SequenceEqual($before, [System.IO.File]::ReadAllBytes($copy))) 'toggle twice: byte-identical'
    Assert-Throws { & $tool -ConfigPath $copy -Queue LA 6>&1 | Out-Null } 'neither the WM queue' 'LA is not a WM-side queue'
    Assert-Throws { & $tool -ConfigPath $copy -Queue XX 6>&1 | Out-Null } 'Unknown queue' 'a typo fails'
    # The line deleted by hand: -Queue puts it back; a bare toggle cannot guess and says so.
    $gone = [regex]::Replace([System.IO.File]::ReadAllText($copy), '(?m)^[ \t]*"' + [regex]::Escape($pair.Azure) + '": "AZURE_TMS",?[ \t]*\r?\n', '')
    $gone = [regex]::Replace($gone, '(?s)("queueProfiles"\s*:\s*\{.*?),(\s*\})', '$1$2')   # the comma the deleted line left behind - ConvertFrom-Json rejects a trailing one
    [System.IO.File]::WriteAllText($copy, $gone, (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal '' (Get-QueueProfile -Config ($gone | ConvertFrom-Json) -Queue $pair.Azure) 'gone'
    Assert-Throws { & $tool -ConfigPath $copy 6>&1 | Out-Null } 'on neither' 'a toggle with nothing to toggle'
    $null = & $tool -ConfigPath $copy -Queue $pair.Azure 6>&1
    $back = [System.IO.File]::ReadAllText($copy) | ConvertFrom-Json
    Assert-Equal 'AZURE_TMS' (Get-QueueProfile -Config $back -Queue $pair.Azure) 'put back'
    Assert-Equal '' (Get-QueueProfile -Config $back -Queue $pair.Other)
    # The tool's param block carries no $PSScriptRoot default (the -File rule).
    $toolText = [System.IO.File]::ReadAllText($tool)
    Assert-True ($toolText -notmatch '(?s)param\s*\([^)]*PSScriptRoot') 'paths default to '''' and resolve in the body'
}

It 'the UI shows the profile next to the queue it is on and checks the JSON secret per QUEUE, not per entry name; the swap stays a config edit the UI only reports' {
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $ui 'Profile = \(Get-QueueProfile -Config \$cfg -Queue \(\[string\]\$p\.Name\)\)' 'each Queue box choice carries its profile'
    Assert-Match $ui 'if \(\$c\.Profile\) \{ \$row \+= \(''  \[\{0\}\]'' -f \$c\.Profile\) \}' 'and the row reads "ASB  PCS.WM.I2.PAYLOAD_ASB  [AZURE_TMS]"'
    Assert-Match $ui 'Write-UiLog "Profiles    : ' 'the startup log says where the profile is'
    Assert-Match $ui 'foreach \(\$qn in @\(Get-QueuesForRuleKey -Config \$cfg -Key \$qe\.Name\)\) \{' 'the status API secret check walks the QUEUES an entry applies to'
    Assert-True ($ui.IndexOf('Swap-WmAsbQueues.ps1 -') -lt 0 -and $ui.IndexOf('& $swap') -lt 0) 'the UI never runs the swap itself - config is edited by the tool, by the operator'
}

It 'Test-StatusApiOperationAvailable / Get-QueuesWithStatusApiOperation: setLoadToPlanned is the JSON template, or the SOAP operation config names (2026-11-02) - with the SOAP name blank only the queue carrying AZURE_TMS can walk a load up from OPEN, with it set every queue can; every queue can tender' {
    # run-20261013-144723: the WRS walk starts with setLoadToPlanned; the
    # SOAP-side queue could not make that call and 3 of 4 cases failed by
    # name. Since 2026-11-02 the SOAP side makes it once config.statusApi
    # .operations.setLoadToPlanned names the operation (blank until probed).
    $cfg = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $pair = Get-AzureQueuePair
    # Since 2026-11-03 a queue OUTSIDE the pair may carry AZURE_TMS too (the Budex SCI queue): it can plan a load as the carrier can, and it never moves.
    $extra = @(Get-QueuesForRuleKey -Config $cfg -Key 'AZURE_TMS' | Where-Object { $_ -ne $pair.Wm -and $_ -ne $pair.Asb })
    $allQueues = (@($cfg.routing.queueLabels.PSObject.Properties | Where-Object { $_.Name -notlike '_*' } | ForEach-Object { [string]$_.Name }) -join ',')
    $soap = Get-StatusApiSettings -Config $cfg
    Assert-Equal 'soap' $soap.Protocol
    foreach ($op in 'processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen') { Assert-True (Test-StatusApiOperationAvailable -Settings $soap -Operation $op) "SOAP has $op" }
    Assert-True ([bool]$cfg.statusApi.operations.PSObject.Properties['setLoadToPlanned']) 'the config entry exists'
    if ("$($soap.SetLoadToPlannedOperationName)".Trim() -eq '') {
        Assert-True (-not (Test-StatusApiOperationAvailable -Settings $soap -Operation 'setLoadToPlanned')) 'SOAP has no setLoadToPlanned while the name is blank'
        Assert-Equal ((@($pair.Azure) + $extra) -join ',') ((Get-QueuesWithStatusApiOperation -Config $cfg -Operation 'setLoadToPlanned') -join ',') 'exactly the queues carrying the profile'
    } else {
        Assert-True (Test-StatusApiOperationAvailable -Settings $soap -Operation 'setLoadToPlanned') 'SOAP has setLoadToPlanned under the probed name'
        Assert-Equal $allQueues ((Get-QueuesWithStatusApiOperation -Config $cfg -Operation 'setLoadToPlanned') -join ',') 'every queue can plan a load'
    }
    # Both states, whatever config.json says today: the name blank, and the name set.
    $blank = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json'); $blank.statusApi.operations.setLoadToPlanned.operationName = ''
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings (Get-StatusApiSettings -Config $blank) -Operation 'setLoadToPlanned')) 'blank name: SOAP cannot plan'
    Assert-Equal ((@($pair.Azure) + $extra) -join ',') ((Get-QueuesWithStatusApiOperation -Config $blank -Operation 'setLoadToPlanned') -join ',') 'blank name: only the Azure-fed queues'
    $named = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json'); $named.statusApi.operations.setLoadToPlanned.operationName = 'processSetLoadToPlanned'
    Assert-True (Test-StatusApiOperationAvailable -Settings (Get-StatusApiSettings -Config $named) -Operation 'setLoadToPlanned') 'named: SOAP can plan'
    Assert-Equal $allQueues ((Get-QueuesWithStatusApiOperation -Config $named -Operation 'setLoadToPlanned') -join ',') 'named: every queue, so the UI never moves the Queue box and Generate / Send refuse nothing'
    $soap = Get-StatusApiSettings -Config $blank
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings $soap -Operation 'nonsense')) 'nor an unknown operation'
    $json = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config $cfg -Queue $pair.Azure)
    Assert-Equal 'json' $json.Protocol
    foreach ($op in 'processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen', 'setLoadToPlanned') { Assert-True (Test-StatusApiOperationAvailable -Settings $json -Operation $op) "JSON has $op (template)" }
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings $json -Operation 'nonsense')) 'an unmapped operation: no'
    # (a settings object shares its templates with the config it came from - a separate import for the mutation)
    $noTpl = Get-StatusApiSettings -Config (Resolve-HarnessConfigForQueue -Config (Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')) -Queue $pair.Azure)
    $noTpl.JsonTemplates.PSObject.Properties.Remove('setLoadToPlanned')
    Assert-True (-not (Test-StatusApiOperationAvailable -Settings $noTpl -Operation 'setLoadToPlanned')) 'a json section without the template cannot either'
    Assert-Equal $allQueues ((Get-QueuesWithStatusApiOperation -Config $cfg -Operation 'processTender') -join ',') 'every queue can tender'
    Assert-Equal 0 @(Get-QueuesWithStatusApiOperation -Config $cfg -Operation 'nonsense').Count
    # And it follows the profile: moved, the other queue is the one (with the SOAP name blank).
    $moved = Import-HarnessConfig -Path (Join-Path $RepoRoot 'config.json')
    $moved.statusApi.operations.setLoadToPlanned.operationName = ''
    $moved.routing.queueProfiles.PSObject.Properties.Remove($pair.Azure)
    $moved.routing.queueProfiles | Add-Member -NotePropertyName $pair.Other -NotePropertyValue 'AZURE_TMS'
    Assert-Equal ((@($pair.Other) + $extra) -join ',') ((Get-QueuesWithStatusApiOperation -Config $moved -Operation 'setLoadToPlanned') -join ',') 'moved with the profile (the SCI queue stays)'
    # The lib's SOAP refusal and this check read the same list: the three built-in envelopes, plus the configured planning operation.
    $t = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'lib/StatusApi.Common.ps1'))
    Assert-Match $t "\`$script:StatusApiSoapOperations = @\('processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen'\)" 'one list'
    Assert-Match $t 'if \(\(Get-StatusApiSoapOperations -Settings \$Settings\) -notcontains \$Operation\) \{' 'used by the refusal'
    Assert-Match $t 'foreach \(\$op in \(Get-StatusApiSoapOperations -Settings \$Settings\)\) \{ if \(\$op -eq \$Operation\) \{ return \$true \} \}' 'and by the availability check'
    Assert-Equal 1 ([regex]::Matches($t, "@\('processTender', 'processTenderAccept', 'ProcessLoadReturnToOpen'\)")).Count 'and nowhere duplicated'
    # The UI's Modify Non-SSM mode points the Queue box at a queue that can make the call.
    $ui = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ui/Start-Harness.ps1'))
    Assert-Match $ui "\`$able = @\(Get-QueuesWithStatusApiOperation -Config \`$cfg -Operation 'setLoadToPlanned'\)\s+if \(\`$able\.Count -gt 0 -and \`$able -notcontains \`$cur\) \{" 'asked of the same lib function, only when the current choice cannot'
    Assert-Match $ui 'Write-UiLog "Queue box   : switched to ' 'and says so in the log'
    Assert-True ($ui.IndexOf("Get-QueuesWithStatusApiOperation -Config `$cfg -Operation 'setLoadToPlanned'") -gt $ui.IndexOf('$modeChanged = {')) 'inside the mode handler'
}
