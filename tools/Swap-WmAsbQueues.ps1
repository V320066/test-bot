<#
    Swap-WmAsbQueues.ps1 - move the Azure rule set (profile AZURE_TMS) between
    the WM and ASB queues with one command.

    Owner, 2026-10-12 / 2026-10-13: "someone changed the asb and wm queue and
    interchanged them" ... "make it easier to change queues properties between
    wm and asb as they get interchanged a lot - make sure all properties are
    properly interchanged". The route behind PCS.WM.I2.PAYLOAD (label WM) and
    PCS.WM.I2.PAYLOAD_ASB (label ASB) is swapped on the queue manager from time
    to time, so the queue that feeds the Azure TMS changes while the queue
    NAMES - and so the labels in the Queue box - do not.

    Since 2026-10-13 every rule the harness keys by queue is keyed by a PROFILE
    name instead (config.json: loadDatabase.byQueue.AZURE_TMS, statusApi
    .byQueue.AZURE_TMS, timing.addSettleByQueue / addSettleMinimumByQueue /
    modifySettleMinimumByQueue / afterLastModifySettleByQueue.AZURE_TMS), and ONE line says which queue
    carries the profile:

        "routing": { "queueProfiles": { "PCS.WM.I2.PAYLOAD_ASB": "AZURE_TMS" } }

    This script edits exactly that line and nothing else in the file (bytes
    outside it are untouched: CRLF, no BOM, every comment), then shows what
    each queue resolves to. The Azure SQL TMS, the APIM JSON status API with
    its 2 s push gap and the 95 / 100 / 100 s waits all follow the profile,
    so "all properties" move together by construction - there is no second
    place to forget.

    Usage:
        powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1               # toggle: WM <-> ASB
        powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1 -Queue ASB    # put AZURE_TMS on the ASB queue (idempotent)
        powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1 -Queue WM     # put it on the WM queue
        powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1 -Show         # change nothing, print where it is
        ... -WhatIf                                                           # show the edit, write nothing

    -Queue takes a label (WM / ASB) or a full queue name from routing.queueLabels.
    The tests pin only that exactly one of the two WM-side queues carries the
    profile and that everything follows it - never WHICH one - so a swap breaks
    no test. Verify-Ids / Probe-LoadDb -Queue on a run from BEFORE a swap
    resolve its manifest's queue name against the rules as they stand NOW, so
    check an old run with the profile where it was when the run was sent.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string] $Queue = '',
    [string] $Profile = 'AZURE_TMS',
    [switch] $Show,
    [string] $ConfigPath = ''
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is EMPTY while parameters are bound under `powershell.exe -File`,
# so paths default to '' above and are resolved here.
$repoRoot = Split-Path $PSScriptRoot -Parent
if ($ConfigPath -eq '') { $ConfigPath = Join-Path $repoRoot 'config.json' }
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath).Path
. (Join-Path $repoRoot 'lib/Harness.Common.ps1')
. (Join-Path $repoRoot 'lib/StatusApi.Common.ps1')

$text = [System.IO.File]::ReadAllText($ConfigPath)
$cfg = $text | ConvertFrom-Json
$nl = "`n"
if ($text.IndexOf("`r`n") -ge 0) { $nl = "`r`n" }

# The two WM-side queues, by LABEL from routing.queueLabels - never hard-coded.
function Get-LabelQueue([string]$label) {
    foreach ($p in $cfg.routing.queueLabels.PSObject.Properties) {
        if ($p.Name -notlike '_*' -and ([string]$p.Value) -eq $label) { return [string]$p.Name }
    }
    throw "config routing.queueLabels has no queue labelled '$label'"
}
$wmQueue  = Get-LabelQueue 'WM'
$asbQueue = Get-LabelQueue 'ASB'
$pair = @($wmQueue, $asbQueue)

# Where the profile is now (among the pair; a profile on any other queue is reported and left alone).
$carriers = @(Get-QueuesForRuleKey -Config $cfg -Key $Profile | Where-Object { $pair -contains $_ })
if ($carriers.Count -gt 1) { throw "profile $Profile is on BOTH $($carriers -join ' and ') in routing.queueProfiles - fix config.json by hand, one queue carries a profile" }
$current = ''
if ($carriers.Count -eq 1) { $current = [string]$carriers[0] }

function Show-State([string]$heading) {
    Write-Host $heading -ForegroundColor White
    foreach ($p in $cfg.routing.queueLabels.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }
        $q = [string]$p.Name
        $prof = Get-QueueProfile -Config $cfg -Queue $q
        $r = Resolve-HarnessConfigForQueue -Config $cfg -Queue $q
        $db = Format-DbTarget $r.loadDatabase
        $api = ('{0} [{1}]' -f [string]$r.statusApi.environment, (Get-StatusApiSettings -Config $r).Protocol)
        $tag = ''
        if ($prof) { $tag = ('[{0}]' -f $prof) }
        Write-Host ('  {0,-4} {1,-24} {2,-12} TMS {3}  status API {4}' -f [string]$p.Value, $q, $tag, $db, $api)
    }
}

if ($Show) {
    Show-State 'Queue profiles (config routing.queueProfiles):'
    return
}

# The target: -Queue (label or name) or the other side of the pair.
$target = ''
if ($Queue -ne '') {
    $target = [string](@(Get-QueueTargets -Config $cfg -QueueColumn $Queue))[0]
    if ($pair -notcontains $target) { throw "-Queue '$Queue' resolves to $target, which is neither the WM queue ($wmQueue) nor the ASB queue ($asbQueue)" }
} else {
    if ($current -eq $wmQueue) { $target = $asbQueue }
    elseif ($current -eq $asbQueue) { $target = $wmQueue }
    else { throw "profile $Profile is on neither $wmQueue nor $asbQueue - say where it goes: -Queue WM or -Queue ASB" }
}

if ($target -eq $current) {
    Write-Host ("Nothing to do: profile {0} is already on {1} ({2})." -f $Profile, (Get-QueueLabel -Config $cfg -QueueName $target), $target) -ForegroundColor Green
    Show-State 'Queue profiles (config routing.queueProfiles):'
    return
}
$targetProfile = Get-QueueProfile -Config $cfg -Queue $target
if ($targetProfile -and $targetProfile -ne $Profile) { throw "$target already carries profile $targetProfile - fix config.json by hand" }

# The edit: the queueProfiles block's entry line for the profile, key replaced.
$block = [regex]::Match($text, '(?s)"queueProfiles"\s*:\s*\{(?<body>.*?)\r?\n[ \t]*\}')
if (-not $block.Success) { throw 'config.json has no routing.queueProfiles block to edit' }
$body = $block.Groups['body']
$entry = $null
# (\r? before $: on a CRLF file a line that is not the block's last ends ",\r" and (?m)$ sits before the \n - 2026-11-03, when a second AZURE_TMS line (the Budex SCI queue) followed the carrier's.)
foreach ($m in [regex]::Matches($body.Value, '(?m)^[ \t]*"(?<q>[^"]+)"[ \t]*:[ \t]*"(?<p>[^"]*)"[ \t]*,?[ \t]*\r?$')) {
    if ($m.Groups['q'].Value -like '_*') { continue }
    if ($m.Groups['p'].Value -eq $Profile -and $m.Groups['q'].Value -eq $current) { $entry = $m; break }
}
$new = ''
if ($entry) {
    $q = $entry.Groups['q']
    $abs = $body.Index + $q.Index
    $new = $text.Substring(0, $abs) + $target + $text.Substring($abs + $q.Length)
} else {
    # The profile is on neither queue (the line was deleted): add it at the end of the block.
    $endOfBody = $body.Index + $body.Length
    $line = $nl + '      "' + $target + '": "' + $Profile + '"'
    $prefix = $text.Substring(0, $endOfBody).TrimEnd()
    if (-not $prefix.EndsWith('{') -and -not $prefix.EndsWith(',')) { $prefix += ',' }
    $new = $prefix + $line + $text.Substring($endOfBody)
}

# Prove the result is still JSON and says what we meant before anything is written.
$check = $new | ConvertFrom-Json
$after = @(Get-QueuesForRuleKey -Config $check -Key $Profile | Where-Object { $pair -contains $_ })
if ($after.Count -ne 1 -or $after[0] -ne $target) { throw "the edit did not land: $Profile would be on '$($after -join ',')' - config.json is untouched" }

$fromText = '(nowhere)'
if ($current) { $fromText = ('{0} ({1})' -f (Get-QueueLabel -Config $cfg -QueueName $current), $current) }
$what = ('move profile {0} from {1} to {2} ({3})' -f $Profile, $fromText, (Get-QueueLabel -Config $cfg -QueueName $target), $target)
if ($PSCmdlet.ShouldProcess($ConfigPath, $what)) {
    [System.IO.File]::WriteAllText($ConfigPath, $new, (New-Object System.Text.UTF8Encoding($false)))
    $cfg = $check
    Write-Host ("Done: {0}." -f $what) -ForegroundColor Green
    Show-State 'Queue profiles now (config routing.queueProfiles):'
} else {
    Write-Host ("Would {0}." -f $what)
}
