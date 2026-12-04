# TODO

## 2026-11-16 - 20 performance ADDs on WM pushed to TENDER_ACCEPTED by hand; APIM applied every call but answered none - OPEN

`run-20261116-164231` (ADD SSM performance kind, 20 ADDs on `PCS.WM.I2.PAYLOAD`,
Azure TMS). Two findings, both TMS / APIM side:

1. **Every single-stop SSM ADD landed at OPEN (300) and stayed there** - still
   OPEN with no carrier 20 minutes after the ADD. Until now an SSM ADD landed
   at PLANNED and only the two-stop DD setup loads dropped to OPEN
   (2026-10-30). Whether this is the Azure non-prod TMS of the day or a new
   steady state decides whether the ADD-side `addLandsAt` for SSM on this
   queue needs to become OPEN (and the re-plan rule widened past setup cases);
   watch the next WM run before changing anything.
2. **The APIM `transportLoadUpdates` endpoint applied every request but
   returned NO response**: `setLoadToPlanned` timed out at 60 s x 3 attempts
   (the load was PLANNED with WENL afterwards - and sent three times),
   `processTender` at 240 s x 1 (TENDERED afterwards). Normal is ~1 s for
   planning and ~250 ms for tender / accept (`logs/harness-20261030.log`,
   `-20261102.log`). An empty POST gets a 400 in 0.4 s, so the gateway is
   up; the backend's reply never comes back. The library treats HTTP 0 as a
   transient and retries WITHOUT reading the database in between, so on a day
   like this a walk resends each step up to three times and then fails the
   case although the step landed.

What was done: the owner asked for the 20 at TENDER_ACCEPTED, so a one-off
scratch driver (session scratchpad, not in the repo) walked each shipment
from the status the database held - OPEN -> setLoadToPlanned -> PLANNED ->
processTender -> TENDERED -> processTenderAccept -> TENDER_ACCEPTED - sending
each call ONCE through the library's own `New-StatusApiJsonBody` /
`Invoke-StatusApiRequest` with a 20 s client timeout and taking the
`CUR_OPTLSTAT_ID` poll as the proof of each step, carrier read from the load
after planning (WENL on 12, HJCS on 5, NAFL on 3 - never defaulted). All 20
reached TENDER_ACCEPTED; every call is in `logs/harness-20261116.log`
("one-off driver, db poll is the proof").

Open: should `Invoke-StatusApiOperation` poll the database for the step's
status before retrying a timed-out (HTTP 0) call, as the harness's own rule
("the DB poll is the proof, never the HTTP code") suggests? It would have
turned today's three planning sends into one and let `Set-ShipmentStatus`
finish the walk. Owner's call; not changed.

## 2026-11-05 - the Azure queue's wait after the ADDs: 140 -> 95, single test AND regression - DONE

Owner: "can u reduce time in single test from 140 secs to 95 secs and
regression testing". The 140 was `timing.addSettleMinimumByQueue.AZURE_TMS`,
a MINIMUM - it raised a single test's 60 to 140 but lost to the 150 s
regression floor in a matrix (the matrix waited 150, not 140). A minimum
cannot lower a floor, so the owner's number is now a per-queue VALUE:
`timing.addSettleByQueue.AZURE_TMS` 95, applied by Send-Payloads at the
ADD settle AFTER the single-test rule and the regression floor (it replaces
both) and BEFORE `addSettleMinimumByQueue` (lowered to 95 as well, so it
cannot raise it back) and the performance wait (which still replaces it).
Never after a setup round - `setupSettleSeconds` 240 stands, the stop
needs its four minutes - and not at the setup gap, where only the minimum
still applies (a single test 60 -> 95, a matrix 150 by the floor). ASB and
LA are unlisted and keep 60 (single) / 150 (matrix). The MODIFY-side
waits (100) did not move. `tests/13` pins the value, the order and that
Run-Tests zeroes it; `tests/18` the profile following the swap. No live
run yet with the new wait - watch the first WM single test and matrix for
loads not yet PLANNED at the push (the 140 came down from 400 as the
Azure ingestion's capacity was raised; 95 is below anything proved so far).

## 2026-11-03 - PERFORMANCE: the four BUDEX kinds from the Budex sheet - Accept/Decline, Budex Other, GetAvailable, GetLocDetail - DONE, first live run owed

Owner (the full brief: `briefs/2026-11-03-budex-performance.md`; it
arrived pasted OVER CLAUDE.md, which was restored from git plus the
uncommitted work): "I have added payloads in scenario template in budex
sheet i have added all payloads and have given what has to be changed for
performance testing. combine accept and decilne togther for performance
testing and TSPUpd, SET, ShipTSP, ArrivalTSPUpd these named as budex -
other and make sure you have to combine together and keep them equally,
sent so we have four new performance testing: 1. Accept/Decline
2. BudexOther 3. GetAvailable 4. GetLocDetail".

**The sheet.** `Budex`, no header: GetAvailable and GetLocDetails
(BudXRequest REQUESTS - `<Param Name=".." Value=".."/>` entries), then a
heading "Accept/Decline" over Accept and Decline, then "Other
communication" over ArrivalTSPUpd, SET, TSPUpd, ShipTSP (CARRIER
UPDATES - Action `CarrierUpdate`, `<UpdateValue>` with `<ID>` the load
id, `<Scac>` the carrier, `<Response>` naming the update). The brief
says what changes: GetLocDetail `LocationID` from GRAN / LA / STL / OHCO /
FCL / BLDV "equally used"; GetAvailable `ShipmentNumber`, `SCAC`,
`Status` ("Tendered, In Transit, Accepted"), `StartDate` / `EndDate`
("start and end date in load level same as load status"); the carrier
updates `ID` + `Scac` "available in db for tendered, in transit and
accepted load status".

**Done.** The EDI / TU shape once more: `tools\Import-BudexSheet.ps1`
writes `scenarios-budex.csv` (`scenario_id, enabled, name, kind, action,
statuses, change_elements, payload`; the headings group the rows -
`-KindOn` -> BUDEX_ACCEPT_DECLINE / BUDEX_OTHER, an ungrouped row is
BUDEX_<Action>; `-ChangesByAction` carries the brief; `-Statuses` the
three statuses on every shipment-bound row; `tests/22` pins the file
against the sheet). `config.registries.budex`, `config.performance.budex`
(locations, statusText, loadDates, paramSources, elementSources). Lib
(`lib/Performance.Common.ps1`, Budex section): `Import-BudexScenarios`,
`Group-BudexRowsByKind`, `Get-BudexPerformanceKinds` (four kinds, `Rows`,
`Target`, `Source` database / locations), `Get-BudexShipmentValues`,
`New-BudexPayload`, `Test-BudexPayload`, `Get-BudexExpectedValues`,
`Write-BudexRunFiles`; `Get-DbShipmentPool` / `-Spread` take
`-ExtraColumns` (the load's date columns ride along on the pool row).
`New-PerformanceRun`: a shipment kind = ONE pool spread equally over
TENDERED / IN_TRANSIT / TENDER_ACCEPTED with a carrier, SSM-shaped keys,
dealt over the rows in turn (`-Report` against the Azure TMS on
2026-11-03: 10 asked, 4 / 3 / 3, dates populated); the location kind
touches no database. Test-Payload BUDEX branch; Send-Payloads records
"N/A (no shipment)" for a GetLocDetail row and reads nothing; Verify-Ids
skips blank ids; the UI shows the kind's `Target`.

**Decided with the owner (2026-11-03).** StartDate / EndDate = the load's
`STRD_DTT` date + 000000 and `END_DTT` date + 235959 (the whole day, the
sheet's 20261021000000 / 20261022235959 shape; probed on LD_LEG_T, both
populated at all three statuses). The SCAC Param is the BARE carrier code
(the template had `" SFIK,"`, a list shape). Status = Tendered / In
Transit / Accepted (`budex.statusText`). The pool stays SSM-shaped so the
status after the message can be read as for every case. Everything else
in each message - Tsp (a 2024 stamp on Accept), UsrID, Seq,
DeclineReasonCD NP, DestDepartTSP - is the sheet's, untouched.

**The queue (owner, later on 2026-11-03: "for these 4 new performance
testing there is a new queue - only for these 4 thats
PCS.WM.SCI.PAYLOAD").** `routing.queueLabels` labels it `SCI`;
`routing.queueProfiles` puts it on `AZURE_TMS` (owner: it feeds the Azure
SQL TMS), a second carrier outside the WM / ASB pair that the swap tool
and `Get-AzureQueuePair` ignore by design; `config.performance.budex.queue`
locks the four kinds to it (owner: locked, not a default) - the kinds
carry `Queue`, New-PerformanceRun takes it when `-Queue` is blank and
refuses any other queue by name, the UI's Queue box moves to it. Found on
the way: the swap tool's line regex missed a queueProfiles line that is
not the block's last on a CRLF file (`,\r` before the newline) - fixed
with `\r?`; `tests/18` now expects the SCI queue beside the carrier.

**Owed - the first live run of each kind.** Questions only a live run
answers: does TMS take a CarrierUpdate from `PCS.WM.SCI.PAYLOAD` as the
owner expects; what Accept does to a TENDERED load
(expected TENDER_ACCEPTED - read, not judged) and to one already
accepted / in transit; whether the list-shaped SCAC mattered. Proved so
far: headless GetLocDetail x 7 built, proved and dry-run; `-Report` for
Accept/Decline against the WM database (read-only). Nothing sent.

## 2026-11-02 - Modify Non-SSM on the ASB (SOAP) queue: the planning step as a SOAP operation - CODE DONE, the OPERATION NAME still owed (TS1 stopped answering)

Owner: "modify non ssm for asb queue is not working use the soap calls we
use for modify and follow the same rules as wm queues in terms of carrier
id".

**What was wrong.** Nothing broken - the designed refusal. A WRS / WMS
push starts at OPEN with `setLoadToPlanned`, which existed only as the
APIM JSON template, so with the AZURE_TMS profile on WM the ASB queue
(TS1 SOAP) could not plan a load: Generate refused the run by name and
the UI's Modify Non-SSM mode moved the Queue box to WM (the 2026-10-13
design). The owner wants the SOAP path to carry the whole ladder.

**Done.** The SOAP planning step is a configured operation, exactly as
the return-to-open name is: `config.statusApi.operations.setLoadToPlanned`
(`element`, `operationName`, optional `envelope` lines with `{{element}}`
/ `{{operationName}}` / `{{loadId}}` / `{{planId}}`; the built-in body is
the LoadPlan shape - SystemLoadID + the constant SystemPlanID - that
`processLoadReturnToOpen` takes, the only plan-level operation whose
shape TS1 has accepted). `New-StatusApiEnvelope -Operation
setLoadToPlanned` renders it; `Get-StatusApiSoapOperations -Settings`
adds it to the three built-in envelopes when the name is set, and
`Test-StatusApiOperationAvailable` / `Get-QueuesWithStatusApiOperation` /
`Get-StatusApiOperationGap` / `Get-RowPushPlan` / the UI's queue switch
all read that - so with the name in config every queue can plan, nothing
is refused, the box stays where the operator put it, and the walk from
OPEN (plan, tender, accept), the carrier read AFTER the planning step,
the WMS stated NFIL, the setup-case WENL fallback are the one
`Set-ShipmentStatus` for SOAP and JSON alike (`tests/13` runs the SOAP
walk at all three statuses and the three carrier rules; `tests/18` both
config states; `tests/17` pins the refusals with the name blanked).
`Set-ShipmentStatus.ps1 -FromStatus OPEN` walks one load headless and
`-WhatIfEnvelope` prints the SOAP planning body. **The name is never
guessed** (2026-09-03): with `operationName` blank everything behaves as
on 2026-11-01, the refusal now saying what is blank and what finds it.
`tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned` carries the
candidate list (`setLoadToPlanned`, `processSetLoadToPlanned`,
`processLoadSetToPlanned`, `processLoadToPlanned`, ... with the known-bad
`ProcessLoadReturnToOpen` as the control) and the closing hint.

**Still owed - the name.** The probe could not run: two `?wsdl` fetches
(the WSDL is the authority on the shape) died with HTTP 524 at the proxy,
and from then on TS1 answered NOTHING - every probe call and even the
control name timed out at 60-240 s, from 15:45 UTC through at least
17:45 UTC with 15- and 30-minute pauses between single checks (the
owner's SSM run on ASB had 200s in ~250 ms at 15:32). The Axis front end
is up (a garbage POST gets an instant 500, with or without auth); it is
the operation dispatch behind it that hangs, so the TMS web service
needs someone on the TMS side to restart it. The owner's
`run-20261102-164244` (4 WRS rows x 4 statuses on ASB) was refused at
Generate by this gap, as designed. So `operationName` ships BLANK and
Modify Non-SSM on ASB is refused exactly as before until:

1. `powershell -NoProfile -Command "& .\tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned"`
   (when TS1 answers again; the control row must say NOT DEFINED first).
2. Put the DEFINED name into `config.statusApi.operations.setLoadToPlanned
   .operationName` (and `element` if the body element differs).
3. `.\Set-ShipmentStatus.ps1 -ShipmentNumber <a WRS id at OPEN> -TargetStatus PLANNED -FromStatus OPEN -WhatIfEnvelope`,
   then without `-WhatIfEnvelope` on one load: a schema fault names the
   element the service wants - put that body in `envelope`; the DB poll
   at 305 is the proof.
4. One Modify Non-SSM single case on ASB at TENDER_ACCEPTED, then the matrix.

Never fetch `?wsdl` while anyone is running against TS1.

## 2026-10-30 - the full WM matrix: all 33 two-stop DD cases at OPEN before the push (TMS-side); re-plan from OPEN, WENL as the fallback carrier, and a STOP after the setup messages - DONE, first live run owed

`run-20261030-164849` (134 cases, WM carrying AZURE_TMS): "Done: 141 sent,
0 skipped, 78 failed", 33 cases "never reached their required status".
Traced: the 78 are exactly the withheld MODIFY-phase messages of the 33
cases, and the 33 are the 11 two-stop DD rows (S28-S38) at PLANNED,
TENDERED and TENDER_ACCEPTED - every one found at OPEN before its push,
with 3 stops and 2 legs and a carrier (WENL on T-DRY, NAFL on T-REEFER).
Everything else passed: 86 single-stop cases, S39 (no setup message) at
all four statuses, the 12 DD cases at OPEN. So the second-stop setup
message attached the stop and TMS moved the load PLANNED -> OPEN, 33 of
33 - deterministic, where 2026-10-05 saw 5 of 12 and called it a race.

Not the harness: against `run-20261023-022215` (ASB, then the Azure-fed
queue; 33 of 33 held PLANNED with the same 3 stops / 2 legs) every DD ADD
and setup payload is byte-identical once digits are masked, the ADD-to-
setup gaps are 205-294 s there vs 210-309 s here, and the settle before
the first push 243 s vs 241 s. The difference is the week and the route
(ASB then, WM now, both into Azure) - the TMS / Logic App side. Probed
95009925 live: load 23760139 still at 300 OPEN, carrier WENL.

Owner, asked whether OPEN -> PLANNED -> TENDERED -> TENDER_ACCEPTED needs
an API call (it does - `setLoadToPlanned`, the WRS / WMS walk, proven
2026-10-08): "DD setups are gonna lead to it being in open so change to
planned first and then tender or tender accept and keep carrier code as
wenl and in regression testing for modify after sending setup messages
stop the process and ask me to check then we can go ahead and change
operational status and then send modify ... pdry changes can only be done
in planned status and hence we need to wait after setup messages". The
questions asked and answered: WENL **only when TMS left no carrier**; the
re-plan **only for cases that sent a setup message**; the stop in
**regression runs that have setup or PDRY cases** (never a single test);
the PDRY banner **at the stop, before the push**; **stop at once, finish
the settle after go-ahead**. "Only change for modify ssm" - non-SSM and
performance runs have neither reason and keep their flow.

- **Re-plan from OPEN.** `Send-Payloads` `Get-RowPushPlan` (sequential
  and worker paths): an SSM case with a SETUP row in the manifest (known
  from the WHOLE manifest, `Test-RowSetupCase`), pushed, FOUND at OPEN by
  the pre-push status read, on a status API that has `setLoadToPlanned`
  (`Test-StatusApiOperationAvailable`; a SOAP queue still refuses by name)
  starts its walk at OPEN - `Set-ShipmentStatus -FromStatus OPEN`, the
  existing ladder. `config.statusApi.setupCases` { `replanFromOpen` true,
  `fallbackCarrierCode` WENL } (`Get-StatusApiSetupCaseRules`, from the
  resolved section). `Set-ShipmentStatus -FallbackCarrierCode`: the
  load's own CARR_CD is read first and wins; the fallback is used only
  when the load has none (and only with a carrier reader - a missing
  database is still a failure), said in the Note ("carrier WENL is the
  FALLBACK the caller gave - the load had no carrier of its own at
  PLANNED"); a stated `-CarrierCode` beats both. The status found before
  the push stays in `StatusAfterAdd`; "found at OPEN after its setup
  message - re-planned from there" goes into the Notes (`Add-ReplanNote`).
  A single-stop load at OPEN: unchanged, refused by name.
- **The stop before the push.** `Invoke-PrePushStop`, called with the
  cases owed a push right after the setup round, BEFORE the settle: when
  this process sent an ADD / setup message and `Test-PrePushCheckWanted`
  (lib; `config.prePushCheck.enabled`) says a regression run with setup
  messages or a `beforeStatusPush` manual-step case, it writes
  `check-before-push.csv` (`$HarnessPrePushCheckColumns`: ship id, load
  id, StatusNow, Stops, Legs, SetupSent, ManualStep, Note - one status +
  facts read per case), prints it (`Format-PrePushCheckLines`) and the
  banner, names the next command and ends the phase (`$script:
  stoppedBeforePush`: no after-push banner, no MODIFY phase, no closers
  read; the summary says STOPPED). The push stage is `-MsgTypes ADD
  -Resume`: it sends nothing, derives the settle basis from runlog.csv
  (`$settleAdds` / `$settleSetups`, `Get-LastSentUtcFromRunlog`) and
  waits only the remainder (`Get-RemainingSettleSeconds`), removes the
  check file as the pushes begin, pushes, opens the gate. A `-Resume`
  after a cancel mid-push now also waits the remainder rather than
  nothing. Dry runs never stop (no status API).
- **Manual steps by stage.** `config.manualSteps.beforeStatusPush` (the
  PDRY step, re-worded "... (they are PLANNED now), then say go ahead")
  and `afterStatusPush` (empty); `Get-ManualSteps -Stage` (blank = both,
  records carry `Stage` - `Test-PerformanceEligible` still excludes PDRY),
  `Format-ManualStepBanner` heads itself by stage (`-Title` overrides).
- **UI.** `$sync['PushPending']` = the check file exists after the ADD
  phase; the same box and button read "I have checked the shipments after
  the setup messages" / **Push Status** (`Update-ModifyGate`); the log
  gets the list (`Show-PrePushCheck`) and the `beforeStatusPush` banner;
  Push Status runs Phase `PUSH` = `Send-Payloads -MsgTypes @('ADD')
  -Resume`; the Send MODIFY gate opens once the file is gone; no interim
  report at the first gate. The path is resolved in `Start-Work`
  (`Opts.PrePushCheckPath`) - the runspace calls no lib function.
- Tests: tests/01 (stages, banner title, `Test-PrePushCheckWanted`,
  `Get-RemainingSettleSeconds`, `Get-LastSentUtcFromRunlog`,
  `Format-PrePushCheckLines`, shipped config), tests/13 (the fallback
  walk on the fake APIM and the SOAP fake; `Get-RowPushPlan` and the stop
  pinned in the sender; shipped rules resolve on the Azure-fed queue),
  tests/14 (the first gate), tests/15 / 19 pins moved to `$settleAdds` /
  `$settleSetups`. 398 + the 9 stub failures.
- Docs: CLAUDE.md, CONTEXT.md, RUNBOOK-AVD.md, SCENARIOS.md,
  DESIGN-WALKTHROUGH.md, config comments.

**First live run - `run-20261030-190459` (135 cases, WM): the shape
works.** ADDs 14:05-14:08 UTC, setup round 14:10-14:11, the stop, the
owner's check and TMS edits, Push Status at 14:56, pushes done 15:07:
**128 of 134 passed, all 33 two-stop DD cases among them** - every one
found at OPEN, re-planned through `setLoadToPlanned`, both stops kept
(Legs 2), carrier kept (WENL / NAFL), TENDERED and TENDER_ACCEPTED held;
the Notes say "found at OPEN after its setup message - re-planned from
there". The 6 failures are the reefer PDRY rows S22, S24, S25 at
TENDERED and TENDER_ACCEPTED: their loads were set to **MATU P-REEFER**
(equipment 1LARP) at the stop and TMS refused the TENDER itself - HTTP
200, `applicationResponseStatusCode` ERROR, "Rating failed for Load" -
while the dry PDRY loads on SCDS P-DRY (1BVDP) and the RDRY loads on UP
R-DRY tendered. Probed the Azure database: MATU P-REEFER loads exist and
tender from LA / CAMO to the 0538x destinations (320: 4, 335: 7, 345:
210), but the ONLY MATU P-REEFER loads from BLDV are these six, all at
305 - **TMS has no MATU P-REEFER rate on BLDV -> 21200**. SCDS P-DRY
from BLDV has tendered hundreds of times. In every earlier run these
rows were still on the fallback SSM_DONOTUSE T-SSM (rated on any lane),
which is why they passed then. Owner's wish for the stop (evening):
"please also include R-dry test cases - and also mention what to change
to MATU, P-REEFER, 1LARP; SCDS, P-DRY, 1BVDP; UP, R-DRY, SLDR" - DONE:
`config.manualSteps.beforeStatusPush` is three entries, each with a
`service` pattern over the ADD record's service token (bytes 221-230,
`manualSteps.recordService`; lib `Get-RecordServiceToken`,
`Get-ManualStepCases` - used by Send-Payloads and the UI alike, so the
window and the console name the same steps), the step text naming
carrier, service id and equipment type; the banner shows each load's
record service. tests/01. **The rate itself is the TMS side's**: until a
MATU P-REEFER rate exists for BLDV -> 21200 those three rows will fail
rating whatever the banner says; the six loads can be re-pushed with
`-MsgTypes ADD -Resume` once their carrier / service is one TMS can rate
(cases already at their status are skipped).

**Still owed:** whether a re-planned two-stop load holds TENDERED /
TENDER_ACCEPTED through its MODIFY phase (the MODIFY phase of
`run-20261030-190459` had not run when this was written), and the owner's
answer on the MATU rate.

## 2026-10-28 - PERFORMANCE: the EDI kinds are per FLOW - EDI_214 (214 A + 214 AA), EDI_990 (990 D + 990 A), N dealt equally - DONE, first live run owed

Owner: "In scenario template excel and EDI Sheet i have added one more
payload for edi 990 - i want then togther when i do performance testing
sending them equally and same for edi 214 combine edi a and edi aa and
send them equally and payloads are different check that and changes
remains the same like shipment number and carrier id i have mentioned
all just combine edi 214 both edi a and edi aa and for edi 990 combine
edi 990 a and edi 990 d".

The sheet now has four rows: EDI 214 A, EDI214 AA, EDI 990 D, EDI 990 A.
The old single `EDI 990` row IS the D (decline: `TenderActionCode` D,
byte-identical to the new `EDI 990 D`); `EDI 990 A` is the accept - the
two differ at offset 561 only (D / A), same change elements (Number,
AppSenderId, ScacCd). The two 214s were different payloads already
(CHROBINSON / NATIONAL UserID, the AA stamps OrderNum too).

- `scenarios-edi.csv` gains a `kind` column (`tools\Import-EdiSheet.ps1`:
  the payload's Action by default - EDI214 -> `EDI_214`, EDI990 ->
  `EDI_990`; `-KindOn` name-pattern -> kind overrides; regenerated).
  `Import-EdiScenarios` reads it (blank / missing column = one kind per
  row, `EDI_<id>`, as before). `Group-EdiRowsByKind` (lib) groups the
  rows and REFUSES a kind whose rows differ in status or Action, or two
  of whose rows carry the same payload byte for byte - the tool runs it
  on the load-back, so "payloads are different" is checked at import.
- `Get-EdiPerformanceKinds`: one kind per group, `Rows` (all), `Edi` /
  `Flow` (the first), label `EDI 214` / `EDI 990` (ConvertTo-TuKindLabel).
  `Get-AnyPerformanceKind -Kind "EDI 990"` still resolves to `EDI_990`.
- `Write-EdiRunFiles -Rows` deals the shipments over the rows in turn
  (shipment i -> row i mod rows): equal shares (the first rows one more
  when N does not divide), the messages alternate in the send order, no
  shipment used twice, one template per row under `templates-edi\`, each
  manifest row's `Template` / `AppliedFields` its own row's. `-Append`
  continues a manifest (as Write-TuRunFiles). `-Edi` alone = one row.
- `New-PerformanceRun.ps1` EDI branch: ONE pool of N (`Get-DbShipmentPool`
  at the kind's status), dealt; `existing-shipments.csv` names each
  shipment's row in `Flow`; the manifest line reports the shares.
- UI: the flow kinds' list page shows one line per row of the kind
  (`Rows`; DELETE_NONSSM benefits too); hint says "dealt equally over 2
  payloads". No business logic in the window.
- Tests: `tests/20` pins the four rows, the two kinds, the deal (5 over
  2 = 3 D + 2 A, alternating, each proved against its own template, a D
  swapped for the A text fails), the refusals and the old-registry
  fallback; the UI assertions follow the new lines.

Owed: the first live EDI_990 run with both payloads (the D half declines
the tender - watch what TMS does with a declined tender at TENDERED
before sending many).

## 2026-10-28 - PERFORMANCE: the wait after the payloads is 40 s, every kind - DONE

Owner: "after sending payloads in performance testing only wait 40 secs be
it any performance testing at the end". `timing.performanceSettleSeconds`
120 -> 40 in `config.json`; `Get-PerformanceSettleSeconds` defaults to 40
when the key is absent (120 before). Nothing else moved: it is still the
ONE stage wait of a performance run (after the ADDs of an ADD kind, after
the MODIFY round of every other kind - the only wait after the payloads go
out, since a performance run has one round), applied last over the
single-test rule, the regression floors and the per-queue / per-family
waits. `tests/19` pins the new value; UI hint, Generate-Payloads and the
runbook say 40.

## 2026-10-27 - PERFORMANCE: the three DELETE rows of the TU sheet - DELETE_SSM and DELETE_NONSSM (WRS + WMS) - DONE, first live run owed

Owner: "In TU sheet of scenario-template excel again i have 3 new test
cases for performance testing with payload and reasoning of what has to
be changed and put delete wrs and delete wms in same bracket or test as
delete Non ssm, check db for existig shipments and this payload will
cause it to gt deleted and shipment wont exist - THIS IS PERFORMANCE
TESTING". The rows: Delete SSM (an SSM DELETE, "We change shipment id
and take from any operational status try to keep eqal within all"),
Delete WRS (a WRS DELETE, same note), Delete WMS (an RMRLoadDetails XML
with SMTStatus CANCELLED, "change shipment id which here is RMR KeY and
origin and destination and keep all operational status equal").

**DELETE is back in scope for PERFORMANCE runs only** (the 2026-09-03
decision stands for the regression registry: no DELETE scenario, no
`actionDelete`). These are TU-registry rows sent to EXISTING shipments
the database holds, never to a harness-made run's own cases.

**The shape.** `scenarios-tu.csv` has three new columns - `family`
(blank = SSM; the import tool reads it off the MESSAGE: SenderID WRS, no
`<Data>` = WMS; `Get-TuFamilyForPayload`), `kind` (several rows may
share one: `-KindOn` puts Delete WRS and Delete WMS in DELETE_NONSSM,
Delete SSM in DELETE_SSM; blank = TU_<id>) and `expect` (`absent` = the
shipment must be GONE afterwards, `-ExpectAbsentOn '*delete*'`). Status
`ANY` (the notes' "any / all operational status", or `-AnyStatusOn`)
draws the shipments from every status in
`config.performance.tu.anyStatuses` (OPEN / PLANNED / TENDERED /
TENDER_ACCEPTED), spread equally (`Get-DbShipmentPoolSpread`: one pool
per status, one taken from each in turn). A kind at ANY or with expect
absent is always drawn from the database (never the harness-made list).
A kind of several rows splits N over them (DELETE_NONSSM x 10 = 5 WRS +
5 WMS), each row in ITS family's key shape (`Get-ShipmentKeyShape` from
the family's `shipmentKeyFormat`: `W________\_1` / `^W(\d{8})_1$`,
`R14______` / `^R14(\d{6})$` - WMS stays on the BLDV prefix the family
is keyed by, so the read-back after the message asks for the right row;
another brewery is another family entry, as CLAUDE.md says).

**The non-SSM change fields come from the family's FIELD MAP**
(`Find-FamilyTuChangeFields`): the id fields (WRS SHIP_NUM 1:8; WMS
RMR_KEY 637:7 - six digits and a space, `IdWidth` 6) and the VALUE KINDS
the notes name - brewery (BREWERY_CODE 443:4 and BREWERY_CODE_CTL 118:4,
from `FRM_SHPG_LOC_CD`: R90364973 FRM GRAN, TO 52400, probed 2026-10-27)
and destination (DESTINATION 462:5, from `TO_SHPG_LOC_CD`) - the maps in
`config.performance.tu.valueSources` / `valueFields`. **origin has no
source**: SHPM_T holds no column with the WMS Origin attribute (the
owner's BLDV export: Origin 23100 against TO 23110), so the tool reports
"not written" and the template's Origin stays - the owner's note names
it; give it a column in `valueSources` when one is known. Value kinds in
`AppliedValues` of the manifest, proved by Test-Payload (`Test-TuPayload
-RecordIs payload -IdWidth -LoadValues`; the WMS message is compared
whole, no envelope).

**After the message** (`timing.performanceSettleSeconds`): Send-Payloads
reads the status; for a manifest row with `ExpectedStatus ABSENT` NOT
FOUND is reported as DELETED and is the pass, a shipment still there
fails by its status ("expected the shipment to be GONE after MODIFY but
it is still in TMS at PLANNED"); no facts are read for a deleted one.
Verify-Ids PostRun enforces the same (modify-only id, expected absent).
The manifest's `Family` is the row's, so the sender and Verify-Ids key
WRS / WMS shipments the family's way; `Status` is each shipment's own
status at selection (DELETE_SSM_T003@TENDERED).

**Proved so far:** the import (8 rows, the three new ones as above),
`New-PerformanceRun -Report` for both DELETE kinds against the WM
database (read-only). **Owed:** the first live run - whether TMS really
removes the SHPM_T row on an SSM / WRS DELETE and a WMS CANCELLED, or
parks it at a status (then `expect` wants that status instead, a
registry change through the tool, not code).

`tests/21` pins the key shapes, the spread, the family rows through the
loader / builder / Test-Payload, the grouped kind and the wiring.

## 2026-10-27 - PERFORMANCE: TU_CLOSED takes ANY TENDER_ACCEPTED shipment from the database - DONE, first live run owed

Owner: "for closed its checking only the harness sent add, check db and
find any tender accepted shipments ... in performance testing". The TU
kinds (2026-10-21) took only harness-made shipments (`out\*\manifest.csv`
ADDs that exist in the queue's database at the row's status), so TU
Closed was refused whenever fewer than N harness loads sat at
TENDER_ACCEPTED, while the database held plenty.

**The shape:** `config.performance.kinds.<kind>.shipmentSource` (or one
`performance.shipmentSource`), `harness` (default) / `database`; lib
`Get-PerformanceShipmentSource` (an EDI kind is always `database`),
`Get-PerformanceShipmentKeyPattern` (the EDI key shape, shared).
`New-PerformanceRun` has a third branch: a TU kind on `database` takes the
EDI kinds' pool - `Get-DbShipmentPool`, newest first, SSM-shaped keys,
`-RequireCarrier` from `Test-TuNeedsCarrier` (new switch, default on, so
the EDI kinds are untouched; the shipped SQL builds the `CARR_CD IS NOT
NULL` filter in or out, a configured `poolSql` places it with
`{CARRIER}`) - then `Write-TuRunFiles` as before; `existing-shipments.csv`
says Creator "(any - database)". A MODIFY kind on `database` is refused
by name. Only TU_CLOSED is on it; Picked / Download / Tenderupdate stay
harness-made until the owner says otherwise (one config line each).
`tests/21` pins the lookup, the carrier-optional pool, the SQL and the
wiring; CLAUDE.md's TU bullet says it.

**Owed:** the first live TU_CLOSED run from the pool - a CLOSED to a load
the harness did not make. Proved so far only with `-Report` against the
queue's database (read-only, nothing written).

## 2026-10-27 - PCS (ORAT) moved to its own host: `database.host` 172.18.206.22 - DONE

Every PreFlight today (`run-20261027-124144`, `-142046`, three attempts)
failed with `ORA-17002: I/O error: Connection reset` after a listener
REFUSE packet on `10.48.22.178:3105`, 15 ms after the TCP connect and
before any service name or password was read (a bogus service name got
the same reset); the same query had passed on 2026-10-21/22/23. Nothing
in the harness or the credential changed. The instance answers on its own
host, `172.18.206.22` (azrts212 - the SERVER_HOST it reported on
2026-08-28 and the owner's SQL Developer "TMS PCS Database Test"
connection), with the stored `TMS_DB` password: PreFlight on
`run-20261027-142046` passed, 20 ids MISSING in PCS and in the Azure
TMS. Owner: "ORAT IP 172.18.206.22 can u try this". `config.json`
`database.host` and the CONTEXT.md host row changed, nothing else.

Checked and rejected on the way: `172.18.198.46:3105` (owner: "ORAP =
172.18.198.46 this is the new DB") carries ORAP, not ORAT (ORA-12514 /
ORA-12505 for ORAT; ORAP reaches the login and refuses the stored
PCS_RO password, ORA-01017 - its own password lives in the owner's SQL
Developer "TMS PCS Database Prod" connection, `10.48.22.142`). ORAP is
the prod PCS log; the harness checks the TEST log, so it stays on ORAT.

Lesson: test a JDBC login through `Invoke-NativeCommand -StdIn`, never
`$pw | & java` - the pipe gave a false ORA-01017 on the working host.
Open question for the PCS / DBA team: was `10.48.22.178` retired?

## 2026-10-21 - PERFORMANCE: the TU sheet - tender update, picked, download, closed to EXISTING shipments (no ADD; Scaled kept out) - UNTESTED LIVE

Owner: "in scenarios template - in TU sheet some payloads and what to
change and follow usual rules, this is for performance testing - picked,
download and closed ... on already existing shipments but dont send add
and scaled also dont send and also tender update - ALSO WE DID TENDER
UPDATES BEFORE i dont remember which operational status it should be just
do that".

**The sheet.** `TU` has five rows and no header: Tenderupdate (Action
`TNRDUP`, a 132-char record, note "change shipment id and CARIIER ID
that is MUWQ"), Scaled (`SCALED`, note "the dates can be 1 week later -
the shiment should be in tender accpeted"), Picked (`PICKED`), Download
(`DOWNLD`, "the shipment id is two places after data - 45471186, the
dates can be 1 week later") and closed (`CLOSED`, "the dates can be 1
week later"). The four carrier-side records are the SSM ADD / MODIFY
shape (3341 chars, the number at 2 and 18); the tender update is its own
shape (the number IS the first field, the carrier at 118).

**What we did before.** `run-20261009-051336` (a one-off, its script
gone): TNRDUP to 10 harness loads at TENDERED and 10 at TENDER_ACCEPTED,
the number at offset 1 and the load's own carrier (WENL / NAFL) at 118,
everything else the sheet's bytes (the 20050101 stamps included); every
put OK, every load still at its status with its carrier afterwards
(`tender-updates.csv`). So "the operational status" was both. **The TU
kind takes TENDERED** - the tender is outstanding there, the 990
(tender response) kind sits there too - and the three carrier-side
events take TENDER_ACCEPTED (Scaled's own note says so; picked /
downloaded / closed follow acceptance; it is the furthest status the
harness drives to). Both are the import tool's named defaults
(`-StatusOn '*tender*up*' = TENDERED`, `-DefaultStatus
TENDER_ACCEPTED`; a note that names a status wins), not config: change
them there and regenerate.

**Done - four TU kinds, one per enabled row of `scenarios-tu.csv`
(`registries.tu`), everything else through the existing performance
path.**

- `tools\Import-TuSheet.ps1` reads the sheet (name, the first cell that
  is XML, the rest of the row as notes; the '.' column skipped) and
  writes `scenario_id, enabled, name, status, action, change_fields,
  date_days, payload`. `enabled` N on `-DisabledOn` (default `*scaled*`:
  "scaled also dont send" - the row stays in the file, never a kind).
  `change_fields` is WHERE the record names the shipment, the carrier and
  its dates, `<kind>@<offset>:<length>` 1-based as fieldmap.csv counts -
  DETECTED, never typed (`Find-TuChangeFields`): the number from the SSM
  shape (SHIP_NUM_A = SHIP_NUM_B) or the record's first field, every
  occurrence; a carrier only when the notes name a 4-letter code the
  record carries (MUWQ -> `carrier@118:4`; Picked / Download / Closed
  name none, so their records keep the sheet's carrier bytes - say
  "carrier that is ENLH" on the sheet and it becomes a field); the
  stamps (every `20` + 12 digits that is a real date and time) only when
  the notes move the dates (`ConvertFrom-TuNotes`: "1 week later" = 7).
  A note naming another 8-digit number than the record's fails the row.
  Result: TENDERUPDATE `shipmentNumber@1:8;carrier@118:4`; the others
  `shipmentNumber@2:8;shipmentNumber@18:8;date@49:14;...` with `date_days`
  7 (Download carries one stamp, at 133). Proved through the loader
  (`Import-TuScenarios`, every row validated) before writing; `tests/21`
  fails if the CSV drifts from the sheet.
- A TU run (`New-PerformanceRun -Kind TU_PICKED -Count N -Queue WM`, or
  the Performance mode's `TU Picked`): harness-made shipments
  (`Get-HarnessCreatedShipments`) that exist in the queue's database at
  the row's status (`Select-ExistingShipments -AnyCreator`, and
  `-RequireCarrier` for a row that writes the carrier - a load without
  one is skipped and counted, never defaulted), newest first; too few =
  refused by name with the counts and "run a regression whose cases are
  pushed to <status>" (an ADD alone lands at PLANNED, so TENDERED /
  TENDER_ACCEPTED shipments come from regression runs). `Write-TuRunFiles`:
  the template into `templates-tu\`, one message per shipment
  (`New-TuPayload`: the number, the carrier space-padded to its field,
  every stamp shifted by ONE delta so the earliest lands today + 7 with
  its time of day kept - the four stamps and the pull / event stamps
  keep their distances), manifest rows MsgType MODIFY / Phase MODIFY /
  `PayloadKind TU` / `Template` / `AppliedFields` = the specs / `DateDays`
  / `Carrier`, Family blank (the SSM readers read the status after). The
  gate opens on `existing-shipments.csv`; Send MODIFY sends; 120 s; the
  status, carrier, service, legs after are READ and RECORDED as for any
  case. **Test-Payload proves a TU message against its template**
  (`Test-TuPayload`: envelope byte-identical, record byte-identical
  outside the change fields, the number and carrier in theirs, the
  stamps real, their times the template's, one common delta, the
  earliest not in the past - a run built and left for a month fails
  rather than sends past dates).
- `Send-Payloads`: a row with a `PayloadKind` (EDI, TU) gets NO change
  groups - a status message changes no load field, and comparing a
  PICKED record with the baseline would have listed every group. The
  EDI rows got blank Changes by accident before (their record extraction
  threw); now by rule.
- UI: `Test-PerfKindIsEdi` became `Test-PerfKindIsFlow` over the core's
  `Test-PerformanceKindIsFlow` (a kind with a `Flow` - EDI and TU alike
  carry their row there): the list page names the row read-only, the
  work script's "Flow:" line is the kind's own Description. Nothing
  EDI-only is left in the window.
- `Read-XlsxSheet` / `Get-XlsxSheetNames` open the workbook with
  FileShare ReadWrite (`Open-XlsxArchive`): the import tools and the
  drift tests read it while the owner has it open in Excel (they failed
  with "being used by another process" until now).

**Not done / to watch on the first live run.** (1) No TU message has
been sent live by this path yet; `New-PerformanceRun -Kind TU_PICKED
-Report` is the read-only look at what the database holds. (2) Whether
TMS accepts PICKED / DOWNLD / CLOSED at TENDER_ACCEPTED, and what it
makes of a PICKED record whose carrier bytes (ENLH at 118 / 214) are the
sheet's and not the load's, is TMS's to say - recorded, never judged.
(3) The dates: "the dates can be 1 week later" is read as "earliest
stamp = today + 7"; if the owner meant the shipment's own dates, that is
a different source (the load's dates from the database) and a small
change in `New-TuPayload`. (4) `scenarios-tu.csv` holds the owner's real
records (shipments 45471186 / 45471187), like `scenarios-edi.csv` holds
real EDI messages - same policy call as the EDI registry.

## 2026-10-15 - 100 s after each MODIFY phase on WM and ASB; the MODIFY-phase waits get their own regression floor

Owner: "
in wm after each modify phase u can reduce time to 100 secs and in asb queue
".

**Done, config and one lib-side change.** The two MODIFY-phase waits - the
gap between MODIFY rounds and the settle after the last round before the
status read - are 100 s in a matrix run on either queue:

- `timing.modifyRoundGapSeconds` 150 -> 100 and
  `timing.afterLastModifySettleSeconds` 260 -> 100 (the shipped values -
  what ASB and LA take); `timing.afterLastModifySettleByQueue.AZURE_TMS`
  150 -> 100 and `timing.modifySettleMinimumByQueue.AZURE_TMS` 140 -> 100
  (the Azure profile, on WM today). The ADD-side waits are untouched:
  150 after the ADDs in a matrix (the 150 s regression floor; WM minimum
  140), 60 in a single test, 240 after a setup round, 250 after the last
  MODIFY of a WRS / WMS case (`afterLastModifySettleByFamily`), 120 in a
  performance run.
- **Why a code change:** `timing.regressionMinimumSeconds` (150, owner
  2026-09-30: "keep all timings which are less than 150 secs as 150 secs")
  was applied at all four stage waits, so 100 would have been raised back
  to 150 in every matrix run. The MODIFY-phase waits now have their own
  floor, `timing.modifyRegressionMinimumSeconds` (100):
  `Get-RegressionFloorSeconds -Key` (Send-Payloads) takes the key, falls
  back to `regressionMinimumSeconds` when the config does not carry it,
  and the round-gap and after-last sites pass the MODIFY key; the ADD
  settle and the setup gap keep the plain 150. The console line names
  `timing.modifyRegressionMinimumSeconds` when that floor is what set the
  wait. Lowering the plain floor to 100 instead would have cut the ADD
  settle and the setup gap too, which the owner did not ask for.
- What a run waits after each MODIFY phase now: matrix on WM 100 / 100
  (was 150 / 150), matrix on ASB 100 / 100 (was 150 / 260), single test on
  WM 100 / 100 (was 140 / 140), single test on ASB 60 / 60 (unchanged - no
  minimum is listed for it). Non-SSM runs still wait 250 after their last
  MODIFY (the family rule replaces the queue value and sits above every
  floor).
- Tests: tests/13 (the shipped values, the new key, the helper with
  `-Key` and its fallback, the two sites by regex, the WM minimum 100, the
  Azure profile 100 / the shipped 100), tests/15 (shipped after-last 100),
  tests/18 (the profile's 140 / 100 / 100); `tests/Run-Tests.ps1` zeroes
  the new key with the others. CLAUDE.md, CONTEXT.md, DESIGN-WALKTHROUGH
  (the waits table and its history), RUNBOOK updated.

## 2026-10-14 - routes back to normal (profile on WM); 45 SSM MODIFYs on WM CREATED 45 shipments in the (emptied) Azure TMS

Owner: "send to pcs.i2.wm.payload 45 payloads of modifyssm payloads
where the shipments ids exist" and, minutes later, "interchange the queue
and all their properties back to normal which was there last week".

**Done.** `tools\Swap-WmAsbQueues.ps1 -Queue WM` - the one-line toggle:
`routing.queueProfiles` is `"PCS.WM.I2.PAYLOAD": "AZURE_TMS"` again, so
WM resolves to the Azure SQL TMS, the APIM JSON API and the Azure waits,
and ASB to Oracle / TS1 SOAP, as before 2026-10-12. Test suite on the
swapped config: 358 passed, 9 failed - the nine `.sh` stub tests
(04 / 05 / 06) that always fail on Windows; no regression.

**Owner, later: "can u send 220 payloads now" / "sens all to
pcs.wm.i2.payload queue" / "can we stop now" - 208 of 220 SENT, then
stopped on the owner's word.** Parts 1-3 complete (55 each, 14:03-14:07
UTC), part 4 stopped after 43 (ids 95006771-95006813; the last 12,
95006814-95006825, were NOT sent - `Send-Payloads -RunId
run-20261014-nov220-p4-wm -MsgTypes MODIFY -SkipStatusPush -Resume`
finishes it if wanted). The paragraph below is how it was set up. The
220-MODIFY feed is the shape of 2026-10-06 (`out/perf-modify-20261006-
171458*.csv`) and 2026-10-08 (`run-20261008-perf220-modify`); the four
`run-20261012-214733-nov220-p1..p4` runs (55 cases each, ADDs sent to
`PCS.WM.I2.PAYLOAD_ASB` on 2026-10-12, 220 MODIFYs pending) are copied
to `out/run-20261014-nov220-p1-wm` .. `p4-wm` with ONLY the manifest's
Queue column re-pointed to `PCS.WM.I2.PAYLOAD` (and the RunId column
to the new name; payload bytes and verify-payloads.csv untouched, dry
run of p1 = 55 x MODIFY, 0 skipped). The send itself
(`Send-Payloads -RunId run-20261014-nov220-p<n>-wm -MsgTypes MODIFY
-SkipStatusPush`, four times) was refused by the session's permission
gate; the owner runs it. Expect the same as the 45 above: none of these
220 ids exist in the Azure TMS any more, so each MODIFY will create a
MODIFY-born shipment there.

**The 45 ids.** The only SSM shipment ids that EXIST anywhere are the 45
of `run-20261012-193357` (95006471-95006515, S01-S15 x PLANNED / OPEN /
TENDERED): its ADDs went to `PCS.WM.I2.PAYLOAD` on 2026-10-12 while that
queue fed Oracle, all 45 are in Oracle (`ABIQATM`, created
2026-10-12 14:35-14:36, `UPDT_USR_CD LOGICAPP_API`), and its 45 MODIFYs
had never been sent. Every other candidate is gone: the Azure non-prod
TMS (`bg18ts2tmdb`) held ZERO `S950*` shipments today - the 220 of
`run-20261008-perf220-modify` that were there on 2026-10-08 (rows=220 in
that day's log) included - so it has been refreshed since; and the ADDs
put on `PCS.WM.I2.PAYLOAD_ASB` on 2026-10-12 evening (`run-20261012-194415`,
`run-20261012-213708-nov`, the four `nov220` parts, 265 ids) are in
NEITHER database. Sent: `Send-Payloads -RunId run-20261012-193357
-MsgTypes MODIFY -Resume -SkipStatusPush` - 45 MODIFYs, one round, all
OK on `PCS.WM.I2.PAYLOAD` at 13:51:53-13:52:50 UTC (runlog).

**What TMS did with them - the proof the route is back on Azure, and a
new fact.** Within a minute the Azure TMS went from 0 to 45 `S950*`
shipments: S95006471_1_1..S95006515_1_1, created 13:51:53-13:52:52,
carrying the MODIFY values (S05 destination 30500, S06 weight 43540,
S07 98900 ...), no load row (status blank), no UPDT stamp. The 45 Oracle
rows were not touched (UPDT_DTT still 2026-10-12). So (1) the queue
manager has `PCS.WM.I2.PAYLOAD` on the Azure route again - the swap
above matches reality; (2) **a bare MODIFY on the Azure route CREATES the
shipment** (the Oracle / Logic App side was never probed for this);
(3) the "ids exist" condition the owner asked for was met in Oracle, not
in the TMS the queue feeds today - the harness cannot prove existence on
a route from a run's history, only from the database the queue feeds
NOW, and today no SSM id existed there. The 45 new Azure shipments are
MODIFY-born: no ADD, no load, no status - do not count them as test
results, and expect them to vanish at the next refresh.

**Owner, later: "the modify ... should exist in db with load id also
attached" / "send 2 modify which are there in db through wm queue - make
it origin change" - DONE PROPERLY, `run-20261014-144117`.** The normal
two-phase flow on WM: `Generate-Payloads -Only S04_ORIGIN -Statuses
PLANNED,OPEN -Queue WM` (ships 95006830 / 95006831), Test-Payload,
PreFlight (absent in PCS and Azure), ADD phase (both landed at PLANNED
in Azure with loads 23724876 / 23724877, WENL T-DRY, origin STL; the
OPEN case pushed to OPEN through APIM), MODIFY phase through the gate
(150 s after-last settle): both still at their status, TMS origin STL ->
FCL on both. Regression CSV `results/20261014-094426.csv`. Also learned:
by 14:40 UTC Azure held 253 `S9500*` shipments and ALL 253 had a load -
TMS plans the MODIFY-born rows too, later; they are still not test
results. And: `powershell -File` cannot take `-Statuses PLANNED,OPEN`
(one string) - use `powershell -Command "& .\Generate-Payloads.ps1 ..."`
for an array argument, or the UI.

**Open.** The 12 unsent part-4 MODIFYs above; otherwise nothing.

## 2026-10-14 (evening) - PERFORMANCE MODE: N shipments of one kind, verified in the database, 120 s waits, same gate

Owner: "can you create in UI for addssm, addnonssm, modifyssm and
modifynonssm, where i can choose any one of these and it will ask for
number of shipments and then send that many payloads for that in the
queue i selected for performance testing following the rules i gave like
it should exist in db and select any add or modify i have in our harness
which only need one modify or add and the create report to check before
the modify the fields we usually check and after modify what happened -
after add and modify are sent wait for 120 secs".

**Built - core first, the window only picks.**

- `lib/Harness.Common.ps1`, "performance runs": `Get-PerformanceKinds`
  (ADD_SSM / ADD_NONSSM from `registries.regression` / `modifyNonSsm`,
  MODIFY_SSM / MODIFY_NONSSM likewise; `Get-PerformanceKind` resolves any
  spelling), `Get-PerformanceRegistryPath`, `Get-PerformanceLandingStatus`
  (the family's `addLandsAt`: SSM PLANNED, WRS / WMS OPEN),
  `Test-PerformanceEligible` (the owner's "only need one modify or add":
  an ADD kind takes rows whose sequence starts with an ADD and that send
  no setup message; a MODIFY kind exactly ADD then one MODIFY, no
  stop-add; never a manual-step row, a fixed / extra id, or
  expected_status ABSENT; and the row must run at its landing status -
  every reason is a sentence), `Get-PerformanceEligibleScenarios` (every
  row with its verdict), `New-PerformanceRegistry` (N rows cycling the
  eligible ones in registry order, renamed `<id>_P001`.., pinned to the
  landing status, setup / stop-add / modify_ship_id blanked, an ADD kind
  with `action_sequence` ADD and every MODIFY column dropped, a MODIFY
  kind `ADD;MODIFY` keeping `modify_fields`; CRLF, no BOM, the source's
  header; loaded back through the loader before it is returned),
  `Test-PerformanceManifest` / `Get-PerformanceSettleSeconds` (manifest
  column `RunKind` = PERFORMANCE -> `timing.performanceSettleSeconds`,
  120 when absent; -1 for any other run). On the shipped SSM registry 18
  rows qualify for an ADD feed and 13 for a MODIFY feed (the PDRY rows
  are out - TENDERED-only and a manual step; S28-S38 send a setup
  message; S13-S16 / S39 carry a MODIFY2; S26 has no ADD); all five
  non-SSM rows qualify at OPEN.
- `tools/New-PerformanceRegistry.ps1 -Kind <k> -Count <n> [-RunId <id>]`:
  the headless cut (into `out\<RunId>\scenarios-performance.csv`), prints
  eligible / skipped rows with reasons and the generator command;
  `-Report` writes nothing.
- `Generate-Payloads -RunKind PERFORMANCE` (blank or PERFORMANCE, refused
  by name otherwise) stamps every manifest row's new `RunKind` column.
- `Send-Payloads`: a `kind : PERFORMANCE run` line, and the one wait
  applied LAST at the three stage waits (after the ADDs - never after a
  setup round, between MODIFY rounds, after the last MODIFY before the
  status read and the report), replacing the single-test rule, the
  regression floor and the per-queue / per-family rules. Every case is at
  its landing status, so the status phase reads the shipment, its load id
  and the usual facts (carrier, service, legs, changes) and calls nothing
  - the "it should exist in db" rule - and the MODIFY phase goes through
  the same gate. `config.json`: `timing.performanceSettleSeconds` 120 with
  its note.
- UI: fourth radio **Performance**; the status row becomes `Perf kind:`
  (combo from `Get-PerformanceKinds`), `shipments:` (1-999) and a hint;
  the list page shows the rows the core will cycle, read-only, all
  ticked; Run = `Run Performance`: the work script runs the tool, then
  Generate with `-ScenarioCsv out\<run>\scenarios-performance.csv
  -RunKind PERFORMANCE`, Test-Payload, PreFlight, the ADD phase, the
  report; a MODIFY kind opens the gate as every run does, an ADD kind
  logs "no MODIFY phase" and leaves it shut. The startup log has a
  `Performance :` line with the eligible count per kind. A kind whose
  registry is off (non-SSM missing) is refused at Run before any id.
- `tests/19-Performance.Tests.ps1` (9 tests: kinds, eligibility by SHAPE
  on both shipped registries, the cut registry's bytes and columns, the
  generator's column and refusal, the wait function, the sender's three
  sites by source, the tool, the UI wiring). Suite: see the line below.

**Not run live yet.** The first Performance run from the window is the
owner's; the headless chain was proved in a sandbox (tool -> Generate ->
Test-Payload -> Send -DryRun showed 5 cases at PLANNED, RunKind stamped,
"120s between rounds"). Note the 120 s is UNDER the WM queue's 140 s
after-ADD minimum and the 150 s regression floor by the owner's explicit
instruction for this run shape; if Azure needs longer, raise
`timing.performanceSettleSeconds` - one key.

**Later the same evening - two live runs, and the owner ran it from the
window.** (1) "can u send 45 modify make sure they exist" started the
ADD half (`run-20261014-152313-perf45`, 95006877-95006921, all 45 ADDs
out on WM) before "dont send adds" arrived; killed at once, no MODIFY
sent; the first two status reads had found no load after 120 + 120 s.
Those 45 landed at OPEN and were planned by TMS over the next half hour.
(2) "send 45 modify that exist already, no adds, non alc change,
operational status planned, very fast" / "i want payloads sent now dont
change code": `run-20261014-154310-nonalc45` - a MODIFY-only registry
(each of those 45 rows' own `fields` + `NON_ALC_FLAG=N`, `modify_ship_id`
= the shipment), 45 MODIFYs out 15:43:59-15:44:56, 120 s, status read:
39 OPEN / 6 PLANNED (the loads were still at OPEN when the MODIFYs went
out; a push to PLANNED was prepared and NOT run on the owner's "send
now"). The owner's own window run (`run-20261014-152158`, 45 ADD SSM
cases, 23 sent before Abort) is the first Performance run from the UI.
This is the shape the next entry makes the rule.

## 2026-10-14 (night) - PERFORMANCE: MODIFY kinds go to EXISTING shipments (no ADD); three EDI kinds from the owner's EDI sheet

Owner: "i want to change the way performance testing no sending adds - i
want to do to existing shipments the modify and modify non ssm and for
adds send adds this is task 1 and task 2 is adding 3 more to performance
testing that is edi which i have added in scenarios-template sheet under
edi sheet with which operational status with in transit meaning 335 and
what has to be changed so take existing shipments change those field
that is usually shipment number and carrier code and then send them".

**Task 1 - MODIFY SSM / MODIFY non-SSM send no ADD.** A MODIFY kind now
takes N shipments the harness created earlier (`Get-HarnessCreatedShipments`:
every `out\*\manifest.csv` ADD row of the kind's families, newest run
first, one entry per shipment, with the creating scenario's `fields` -
from the run folder's own `scenarios*.csv` or the shipped registry -
resolved AS OF the run's day by `Resolve-FieldSpecAsOf`, so an older
shipment's MODIFY repeats the dates its ADD carried) that EXIST in the
database of the chosen queue with a load at `config.performance.kinds
.<kind>.status` (SSM PLANNED - the owner's "take operational status as
planned"; non-SSM OPEN): `Get-ExistingShipmentsFromDb` (one chunked
`IN (?..)` query, keys per family, `performance.existingSql` to override),
`Select-ExistingShipments` (newest first, N taken, the rest counted: not
in the database / at another status, by status / scenario not on file;
fewer than N = refused by name with those counts and "send ADDs first
(the ADD SSM kind) or lower the count"). Each gets ONE MODIFY: the
creator's `fields` + the `modify_fields` of the MODIFY scenario(s) ticked
in the window, cycled - all MODIFY-eligible rows by default, tick S01
alone to make every message a non-alc change (`New-ExistingShipmentRegistry`:
MODIFY-only rows, `modify_ship_id`, `allow_invalid_dates` Y because an
older shipment's dates may be past; loaded back before use). Generate-
Payloads then builds them as for any registry - and **draws NO id for a
MODIFY-only row on a fixed shipment** (`Test-PlanNeedsOwnId`; the 45 ids
the afternoon's nonalc45 run burned were the last). ADD kinds are as
before (plus `-Only`: the ticked rows are the ones cycled).

**Task 2 - EDI.** `tools\Import-EdiSheet.ps1` reads the EDI sheet through
the workbook reader (moved from Import-ScenarioSheet into the lib:
`Get-XlsxSheetNames` / `Read-XlsxSheet` / `Get-Cell`) and writes
`scenarios-edi.csv` (`registries.edi`): `EDI_214_A` and `EDI214_AA`
(Action EDI214, status IN_TRANSIT = 335 through `statusApi.statusIdMap`,
`Resolve-HarnessStatus`), `EDI_990` (EDI990, TENDERED); `change_elements`
= the element NAMES the sheet's "changes required" column lists that the
payload carries with a value (the AA row's pasted `<ScacCd>WENF</ScacCd>`
names the element, the value is the row's own NFIL - names, never
values); `payload` = the message. `Import-EdiScenarios` validates every
row. One performance kind per flow (`Get-EdiPerformanceKinds`,
`Get-AllPerformanceKinds` = the four + these; `Get-AnyPerformanceKind`).
A run of an EDI kind: `Get-DbShipmentPool` - the newest N shipments in
the queue's database at the flow's status with a carrier and an
SSM-shaped key (`LIKE 'S________\_1\_1'` in the query: the newest loads
in transit are EDI / numeric keys the flow cannot name; 14,090 such at
335 in Azure tonight), ANY shipment, harness-made or real;
`New-EdiPayload` - the flow's template with each listed element's value
replaced by the shipment's number (Number, OrderNum) or its load's
carrier (ScacCd, EquipmentOwnerCd, AppSenderId) per
`config.performance.edi.elementSources`, every occurrence with a value,
empty ones (<ScacCd/> under HaulCarrier) untouched, plain text
replacement; `Write-EdiRunFiles` - the template into
`out\<run>\templates-edi\`, one message per shipment, manifest rows in
the usual shape (MsgType MODIFY / Phase MODIFY - one message to an
existing shipment, sent in the MODIFY phase; `PayloadKind` EDI,
`Template`, `AppliedFields` = the elements, `Carrier`, Family blank so
the SSM readers read the status after). **Test-Payload proves an EDI
message against its template** (`Test-EdiPayload`: well-formed XML,
byte-identical outside the listed elements, each carrying the shipment's
value; a moved byte anywhere else fails it - `tests/20`). The queue is
the one in the Queue box; which queue the EDI route actually listens on
is the owner's to know (assumption: the same WM queue).

**One entry point, `New-PerformanceRun.ps1`** (root; `-Kind -Count -Queue
[-Only] [-RunId] [-Report]`): ADD kinds cut + generate; MODIFY kinds find
existing + generate; EDI kinds pool + build. It never sends. The UI's
Performance mode calls it (kinds combo from `Get-AllPerformanceKinds`,
EDI included; the list page = rows to cycle for an ADD kind, MODIFYs to
apply for a MODIFY kind - tickable - and the one flow, read-only, for an
EDI kind); then Test-Payload; an ADD kind goes on to PreFlight and the
ADDs; **a MODIFY / EDI kind sends NOTHING in that phase - it logs the
existing shipments (`existing-shipments.csv`: ship, load, status,
carrier, creator / flow) and opens the gate; Send MODIFY sends them**
(the owner's "i want to check db and then do it"). `lib/Performance
.Common.ps1` holds it; `tests/20` pins it (fake database transport,
sandbox run folders, the sheet-drift check); `tests/19` updated for the
new entry point. Proved tonight against the real Azure database, nothing
sent: MODIFY_SSM x5 (-Only S01) found 5 harness-made shipments at PLANNED
(46 more at OPEN), built 5 MODIFYs, 0 ids drawn, Test-Payload PASS,
Send -DryRun 5 x MODIFY; EDI_214_A x3 took 31325861 / 31325860 /
31324328 (ENLH, ENLH, BVBE) at IN_TRANSIT, 3 bytes-of-elements each,
PASS, dry run 3 x 1149 bytes. **No EDI message has been sent live yet.**

**Also:** the TU sheet (one TNRDUP tender-update message) was not asked
for and is not imported.

**Owner's ASB regression run the same night, traced (`run-20261014-192926`:
S04 / S05 / S30 x 4, ASB = Oracle / TS1 SOAP today).** Clean run: 12 ADDs,
4 setup stops, 12 of 12 pushes verified (one TS1 keep-alive drop retried
OK), 20 MODIFYs. Owner: "in open in s30 only one origin leg was
changing" and "in destination change in tendered and tender accepted the
operational status change to planned instead of tendered" - both TMS
results, recorded, not harness defects: (1) the four S30 cases got
byte-identical messages (MODIFY2 = origin STL on stop 1, MODIFY3 = on
stop 2); TMS applied stop 2 at PLANNED and TENDERED before the read, at
TENDER_ACCEPTED at 19:48:29 UTC - a minute AFTER the 19:47 read, six
minutes after the message (so the report shows LA; the 260 s after-last
wait was short for that load), and at OPEN never (leg 2 still LA at
19:56). **At OPEN the origin change does not take** (owner: "origin is
not changing only in open status" - confirmed in STOP_T): the OPEN load
23718038 ended with FOUR stops, LA, 21200, STL, 30500 - TMS inserted STL
as a new pickup stop for shipment 1 and left shipment 2's pickup at LA,
and MODIFY3 (stop 2 -> STL) changed nothing on that load (its last update
is 19:40:36, the MODIFY2 moment); the PLANNED / TENDERED /
TENDER_ACCEPTED loads were rebuilt as STL, 21200, 30500. Same bytes,
same order, same spacing to all four; the harness pushed nothing in that
phase. The Oracle TMS's handling of an OPEN load, for the TS1 side to
answer. (2) a destination MODIFY at TENDERED / TENDER_ACCEPTED dropped
the load to PLANNED (305) within seconds; an origin MODIFY at
TENDER_ACCEPTED dropped it to TENDERED. The harness pushed nothing in
that phase. Whether TS1 un-tendering on a destination change is expected
is the owner's call. `pwsh` is not installed on this
machine; `tests/Run-Tests.ps1` runs under `powershell` (5.1).

## 2026-10-13 - QUEUE PROFILES: the Azure rule set moves between WM and ASB with one line; the labels never move

Owner: "i am not able to use asb queue because its failing in operational
status change - make it easier to change queues properties between wm and
asb as they get interchanged a lot - make sure all properties are properly
interchanged right now asb is not working".

**What was wrong.** The 2026-10-12 cut (below, now retired) swapped the
queue NAMES in `config.json` - labels included - so the Queue box's "WM"
sent to `PCS.WM.I2.PAYLOAD_ASB` with the Azure rules and "ASB" sent to the
plain `PCS.WM.I2.PAYLOAD` with the shipped Oracle / TS1 SOAP rules. The
owner picked ASB: `run-20261013-140152` (S02_ORIGIN_CHANGE x 4, WRS) put
its ADDs on the plain queue, found the loads in the Oracle TMS, passed OPEN
(no call) and failed PLANNED / TENDERED / TENDER_ACCEPTED by name -
"operation setLoadToPlanned has no SOAP envelope" - because the OPEN ->
PLANNED step only exists on the JSON path. Minutes earlier
`run-20261013-135001` ("WM" = `_ASB`, Azure rules) had reached PLANNED on
the same rows. So nothing about the Azure path was broken; the label was
pointing at the wrong queue.

**Done.** Labels are the queue manager's names and never move (WM =
`PCS.WM.I2.PAYLOAD`, ASB = `PCS.WM.I2.PAYLOAD_ASB`, `bothQueues` = LA + WM
again). Every by-queue rule is keyed by a PROFILE name, `AZURE_TMS`
(`loadDatabase.byQueue`, `statusApi.byQueue` with its 2 s push gap and the
four JSON templates, `timing.addSettleMinimumByQueue` 140,
`modifySettleMinimumByQueue` 140, `afterLastModifySettleByQueue` 150), and
`routing.queueProfiles` says which queue carries it - today
`"PCS.WM.I2.PAYLOAD_ASB": "AZURE_TMS"`, so **ASB in the Queue box now gets
the Azure SQL TMS, the APIM JSON API and the Azure waits, and WM the
Oracle / SOAP sections** (which is where its loads land now: the 140152
run proved it). Lib: `Get-QueueProfile`, `Get-QueueRuleKeys` (profile
first, then the queue's own name - an entry keyed by a queue name still
works), `Find-QueueRuleEntry` (used by `Resolve-HarnessConfigForQueue` and
Send-Payloads' `Get-QueueSettleFloor`), `Get-QueuesForRuleKey` (entry ->
queues, for the UI's startup lines); the resolver stamps
`_resolvedProfile` next to `_resolvedForQueue` and the console note reads
`(config.loadDatabase.byQueue.AZURE_TMS - routing.queueProfiles)`.
`tools/Swap-WmAsbQueues.ps1` rewritten: it edits exactly the one
`queueProfiles` line (toggle; `-Queue WM|ASB` explicit and idempotent;
`-Show`; `-WhatIf`), proves the result parses and lands before writing,
keeps CRLF / no BOM, and prints what each queue resolves to - a swap is a
one-line diff. The UI shows the profile in brackets on its queue
(`ASB  PCS.WM.I2.PAYLOAD_ASB  [AZURE_TMS]`), logs a `Profiles` line and
checks the APIM secret per QUEUE rather than per entry name. Tests derive
the carrier with `Get-AzureQueuePair` (Run-Tests) and pin only that
exactly one of the pair carries it (01, 13, 15, 17 updated; `tests/18`
pins the indirection, the shipped shape and the tool, including a
byte-identical toggle round trip). CLAUDE.md / CONTEXT.md / RUNBOOK
updated.

**The owner's next run went to WM, not ASB (`run-20261013-144723`,
S02 x 4, WRS), and failed the same 3 of 4 by name.** Proved against both
databases, not assumed: its shipments 28000233-36 exist in the Oracle TMS
(`ABIQATM`, key `W<id>_1`) and NOT in Azure SQL; the earlier run's
28000213-14 exist in Azure SQL and NOT in Oracle. So `PCS.WM.I2.PAYLOAD`
(WM) feeds the Oracle / TS1 SOAP route today and `PCS.WM.I2.PAYLOAD_ASB`
(ASB) feeds Azure; the harness resolved both correctly, and the SOAP
service simply has no OPEN -> PLANNED call. What was missing was a stop
BEFORE the ADDs: four ids and the 150 s settle were spent on a run that
could never pass. Done the same day: (1) **a run whose pushes need an
operation its queue's status API cannot make is refused by name** - ONE
lib question, `Get-StatusApiOperationGap` (per case: the family's
landing status, `Get-StatusTransitionPlan` to its status, each operation
against `Test-StatusApiOperationAvailable` - json = a template of that
name, soap = the three envelopes), asked by **Generate-Payloads after the
plan and BEFORE `Reserve-ShipmentIds`** (no id burned, no payload
written; the owner's third attempt, `run-20261013-152009`, was stopped by
the Send-side check but had already cost 28000241-44) and again by
**Send-Payloads before its first ADD** (ADD rows only, so a MODIFY phase
still sends the MODIFYs of the cases that passed; a manifest generated
before the queue manager flipped the routes is caught here). The message
names the queue, the operation, the cases, and the queue(s) whose status
API has it (`Get-QueuesWithStatusApiOperation`, asked of the UNRESOLVED
config): "ASB = PCS.WM.I2.PAYLOAD_ASB [AZURE_TMS] - generate the run with
-Queue ASB (the UI's Queue box), or, if the queue manager has moved that
route to WM, move the profile first: tools\Swap-WmAsbQueues.ps1 -Queue
WM". `-DryRun` untouched; OPEN-only runs generate on any queue. (2) **The
UI's Modify Non-SSM mode points the Queue box at a queue whose status API
has `setLoadToPlanned`** when the current choice has not (same lib
question; logged as "Queue box : switched to ASB = ..."; the operator can
still pick another) - only in a UI started after this change, which is
why run-20261013-152009 still went to WM. `tests/17` runs both refusals
live (SOAP-only config: "no queue has it"; the profile on ASB: names
ASB; a manifest made while WM carried the profile, sent after it moved);
`tests/18` pins the lib checks and the UI wiring.

**For the owner, today:** Modify Non-SSM needs the ASB queue (the box now
goes there by itself; a WM run stops before sending with the reason).
SSM regression on WM still works - its ADDs land at PLANNED and the SOAP
service tenders and accepts as before - but its loads are in the Oracle
TMS now, not the Azure one. If the queue manager flips the routes again:
`powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1`, read the three
lines it prints, done.

## 2026-10-12 - RETIRED 2026-10-13: the WM and ASB queue NAMES were swapped in config.json

Owner: "someone changed the asb and wm queue and interchanged them, can u
temporarily change the two queues - the db access and report generation
and all rules but temporarily so i can change back". The route behind
each MQ queue name was exchanged on the queue manager, so the queue that
now feeds the Azure implementation is `PCS.WM.I2.PAYLOAD_ASB` and
`PCS.WM.I2.PAYLOAD` is the other route (its loads land in the Oracle TMS).

The first cut exchanged the two names everywhere in `config.json`, labels
included, and marked it with `routing._queueSwapNote`; 22 tests failed by
design while swapped. It made "ASB" in the Queue box mean the plain queue
with the Oracle / SOAP rules, which is what the owner then ran into (the
entry above). Replaced by the profile mechanism above: names and labels
stay put, the rule set moves. Kept here only so the run ids from
2026-10-12 / 13 read right: `run-20261012-194415` and
`run-20261013-135001` carry QueueLabel WM but went to
`PCS.WM.I2.PAYLOAD_ASB` (their manifests say so).

## 2026-10-08 - the non-SSM families are pushed to ALL FOUR statuses, walking up from OPEN - UNTESTED LIVE

Owner: "for modify non ssm testing only open is gettingn tested fior
regression testing - i want all status". The 2026-10-06 build pinned the
WRS / WMS families to the one status their ADD lands on (`statusPush
false`, OPEN only); the owner wants the matrix there too.

**Built:**

- `lib/StatusApi.Common.ps1`: the transition map is keyed by where the
  load STARTS (`$script:StatusTransitionMapFrom`; the PLANNED entry is the
  old SSM map, byte for byte, still reachable as `$script:
  StatusTransitionMap`). `Get-StatusTransitionPlan -FromStatus` (blank =
  PLANNED). From OPEN: OPEN = no call; PLANNED = `setLoadToPlanned`;
  TENDERED = `setLoadToPlanned`, `processTender`; TENDER_ACCEPTED = those
  plus `processTenderAccept`. `Set-ShipmentStatus -FromStatus` builds the
  ladder from the start (`OPEN -> PLANNED -> TENDERED -> TENDER_ACCEPTED`),
  so a load found further up is met where it is (planning step skipped),
  one off the ladder refused by name, one past the target failed by name -
  the 2026-10-05 rules, one rung lower. The carrier is read right before
  the first tender when the walk starts with a planning step (an OPEN load
  has none - probed 2026-10-06), up front otherwise as before; no carrier
  = tender held back, the result says "set to PLANNED and nothing more was
  sent". `setLoadToPlanned` maps to the APIM `json.templates.
  setLoadToPlanned` (the brief's body, previously carried unused); on the
  SOAP path `Invoke-StatusApiOperation` returns a failed result naming the
  missing envelope - never a guessed operation name.
- `config.json`: `families.WRS/WMS.statusPush` true (`addLandsAt` OPEN
  unchanged); comments on families, registries and the planning template.
- `Send-Payloads.ps1`: `Get-RowLandsAt` / `Test-RowNeedsCall` (a call is
  owed at any status but the family's landing one - the APIM secret check
  and the byQueue fail-fast use it instead of the literal PLANNED);
  `-FromStatus (Get-RowLandsAt $row)` on the sequential push and
  `FromStatus` on each parallel work item; the header line per pushed
  family names its walk.
- Loader: unchanged code - a pushed family's blank `applicable_statuses`
  is the four, a `statusPush false` family's still its one status.
  `tools/Import-ScenarioSheet.ps1`: a pushed family keeps the sheet's
  statuses cell like an SSM row (blank = all four); **`scenarios-nonssm.csv`
  regenerated: identical apart from the now-blank statuses column**
  (diffed before replacing; 5 rows x 4 = 20 cases).
- UI: the Modify Non-SSM hint reads "pushed from there to every applicable
  status"; the Run button is `Run ADD + Push Status` in every mode.
- **The wait after the last MODIFY of a non-SSM run is 250 s** (owner,
  later on 2026-10-08: "after modify sent in non modify ssm wait for 250
  secs then genrate report"): `timing.afterLastModifySettleByFamily`
  (family -> seconds, WRS / WMS 250; `Get-FamilySettleSeconds` in
  Send-Payloads), applied after the queue's own value (WM 150, kept for
  SSM) and after the single-test rule, so it stands in a single test too;
  the floors only raise it. The status read follows the wait and the UI's
  Publish-RunReport follows the MODIFY phase as before - nothing about the
  report moved. `tests/13` pins the value and the order.
- Tests: `tests/13` (+6: the from-OPEN map, the full walk on the APIM fake
  with the carrier appearing at PLANNED, the held-back tender, meeting the
  load where it is, SSM untouched, the SOAP refusal, Send-Payloads' wiring),
  `tests/17` (pushed, blank = four, a `statusPush false` config still
  refuses a second status, the shipped registry at all four, the UI
  wording), `tests/16` (the registry against the sheet, derived the same
  way). Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md, RUNBOOK c3.

- **The Legs / Changes blanks on every non-SSM case** (owner, 2026-10-08
  evening: "do not change or update db but i can see the fields empty for
  after add and after modify in non ssm modify"; run-20261008-212802:
  Legs 0 and `alc=-` / `origin=-` / `dest=-` / `pickup=-, delivery=-` on
  all 16 WRS cases). Not the database: a read-only probe found
  `W28000053_1` with origin 71429, destination STL, RFRC_NUM3 Y, commodity
  TRADERETURN. The legs / leg-details readers kept only rows whose suffix
  after the key prefix matched the hard-coded SSM shape `^\d+_\d+$`
  (`S<id>_<n>_<m>`), so `W28000053_1` (suffix `1`) and `R90639829`
  (suffix empty) were dropped before they were counted. Now
  `loadDatabase.legsRowPattern` (section default `^\d+_\d+$`, validated
  as a regex) and `config.families.<name>.loadDatabase.legsRowPattern`
  (WRS `^\d+$`, WMS `^(_\d+)?$`), merged by `Resolve-HarnessConfigForFamily`
  with the key formats, read by `Get-LoadDbSettings` / `Get-HarnessFamily`,
  applied by `Test-LoadDbLegRow` in both readers. The probe through the
  fixed readers returns the WRS rows; nothing was written anywhere.
  `tests/15` (+1) and `tests/17` pin it. The next non-SSM run should show
  Legs 1 and the alc / origin / dest / pickup / delivery values. Still
  blank by design: a WRS weight change (the `weight` group names the SSM
  PDCN slots) and every WMS Changes cell (no group names its fields) -
  add a group in `changeFacts`, never code.

- **The WRS origin / destination names were the wrong way round** (owner,
  2026-10-08, after the legs fix: "the origin and destination
  interchnaged accedentaly when adding payloads and that means the report
  will also have wrong details"). The 2026-10-06 `fieldmap-wrs.csv`
  copied the SSM layout's names - ORIGIN_1 at 27, DESTINATION at 31,
  ORIGIN_2 at 40 - but a trade return runs customer -> brewery and the
  WM TMS stores it so: `W28000053_1` FRM_SHPG_LOC_CD 71429 (offset 31),
  TO_SHPG_LOC_CD STL (27 / 40); W28000066_1 (after the "Origin Change"
  MODIFY) FRM 40908, TO JKSV. Read-only probe, nothing written. So the
  Changes cells (origin -> FRM, dest -> TO by the changeFacts groups)
  would have read the wrong column on every WRS case. Renamed: `ORIGIN`
  (31), `DESTINATION_1` (27), `DESTINATION_2` (40), with the probe in
  the notes; `changeFacts` origin group + `ORIGIN`, dest group +
  `DESTINATION_1` / `DESTINATION_2` (config); `scenarios-nonssm.csv`
  regenerated - values identical, only the names swapped (diffed);
  `tests/17` pins the names and that the SSM ones are gone from the WRS
  map. NOT changed: the owner's row names - "Origin Change" (S02) moves
  the brewery code, i.e. the TMS DESTINATION, and "Destination Change"
  (S03) the customer code, the ORIGIN. The Changes cells now say which
  column really moved (`dest=` on S02, `origin=` on S03); the names are
  Test Case cells on the sheet, the owner's to swap (then regenerate).
  Whether the SSM-style names were wrong on the WMS map too is moot: no
  changeFacts group names a WMS field.

- **The WMS payload was replaced on the sheet** (owner, 2026-10-08
  evening: "wms payload was wrong i have added new - scenario-template").
  The new `Modify Nonssm` WMS pair is a BLDV message (RMRKey 299417,
  BreweryCode BLDV, Destination 23110, Origin 23100), same 860-char shape
  - `fieldmap-wms.csv` covers it with no unexplained byte - and its MODIFY
  moves the scheduled / ship TIME 0800 -> 0900 (the old GRAN pair moved
  the scheduled DATE a month). Done: the GRAN baseline
  (`templates/record-baseline-wms.xml`, data, gitignored) set aside and
  the tool rewrote it from the sheet's new ADD, so the S05 ADD fields are
  the dates again rather than every BLDV attribute as a diff;
  `scenarios-nonssm.csv` regenerated (only S05 changed, diffed). The TMS
  key follows the brewery: the owner's own send of the new payload sits
  as `R14299417` (FRM BLDV, TO 23110, 2026-10-08 22:28 UTC; eight R14
  rows since 2026-09-25, all BLDV -> 23110; read-only probe), so
  `config.families.WMS.loadDatabase` is `R14{SHIPMENT_ID}` /
  `R14{SHIPMENT_ID}%` now (R90 was GRAN's; the fieldmap / config notes
  carry both). The `pickup` changeFacts group now also names
  `SCHEDULED_DATE` / `SCHEDULED_TIME` / `SHIP_DATE` / `SHIP_TIME`, so the
  S05 Changes cell shows the pickup window (FRM_PKUP_DTT / TO_PKUP_DTT)
  instead of staying blank; REQUEST_DATE / REQUEST_TIME are in no group
  (whether they are the delivery window is unproven). Note the WMS row
  in TMS has `FRM_SHPG_LOC_CD` = the brewery code (BLDV) and
  `TO_SHPG_LOC_CD` = the Destination attribute (23110), not the Origin
  attribute. `tests/15` / `tests/17` pin the R14 key; the S05 pin is the
  new MODIFY. The WMS case has still not run live through the matrix.

- **WMS pushes state the carrier NFIL** (owner, 2026-10-08, right after
  the payload swap: "when pushing status for wms you need to give carrier
  code for wms as NFIL"). `config.families.WMS.statusApi.carrierCode`
  (read by `Get-HarnessFamily` as `CarrierCode`, validated 2-10
  alphanumerics; SSM / WRS '') -> `Get-RowCarrierCode` in Send-Payloads ->
  `Set-ShipmentStatus -CarrierCode` on the sequential push and on each
  parallel work item. In the walk a stated carrier is used as given: the
  load's CARR_CD is never read, the accept carries `carrierId NFIL`, and
  the result Note reads "carrier NFIL stated by the caller (not read from
  the load)" so the regression Notes show it. The tender template names
  no carrier, so the tender goes out unchanged - if the WM TMS refuses to
  tender a carrier-less WMS load, the APIM body will say so verbatim and
  the tender template would need a `carrierId` (config, and then every
  family must supply one, so a per-family template rather than the shared
  one). The "never default a carrier" rule stands: this is one family's
  stated value, the section still has no default. `tests/13` (+1) and
  `tests/17` pin it. **Live, `run-20261009-022657` (20 cases, the first
  full non-SSM matrix): all 16 WRS cases passed; the 4 WMS cases never
  reached the stated carrier - the step BEFORE it failed: `Cannot set
  load 23764981 to Planned: rating failed.` on PLANNED, TENDERED and
  TENDER_ACCEPTED alike (OPEN passed, no call).** The read-only probe
  after the run: our R14800001..08 all sit at 300 with no carrier, no
  service; the owner's own R14299418 / 19 / 20 (sent 22:35) sit at 305 /
  320 / 320 with CARR_CD NFIL, SRVC_CD BBBK-DRY, EQMT_TYP 1BVDT - so a
  BLDV WMS load CAN be planned, but only once NFIL is on it, and the
  brief's SetLoadToPlanned body carries no carrier. Open question for
  the owner: how were 299418-20 given NFIL - the TMS screen, or an API
  body (a carrier on SetLoadToPlanned / Tender)? Then either that body
  becomes the WMS family's template, or the WMS flow gets a manual step
  before the push (`-MsgTypes ADD -SkipStatusPush`, assign NFIL in TMS,
  `-MsgTypes ADD -Resume` to push - the ladder makes the re-push
  idempotent). Also seen again: S02 / S03 @TENDER_ACCEPTED (the lane
  changes) fell back to OPEN after their MODIFY, as on 212802.
  **PARKED by the owner (2026-10-09: "the wrs is working and only wms is
  not working - we will work on that later")**: WRS is accepted as
  working; the WMS planning question waits for the owner. Until then a
  non-SSM matrix run carries the three failing WMS cases (PLANNED,
  TENDERED, TENDER_ACCEPTED - OPEN passes); to leave them out, set the
  WMS row's `enabled` to N on the `Modify Nonssm` sheet and regenerate -
  never by hand in the CSV (tests/16).

**Not done / still owed:** (1) ~~the first LIVE walk from OPEN~~ - DONE
by the owner the same evening: `run-20261008-212802`, 16 WRS cases, all
four statuses reached and verified (OPEN no call; PLANNED via
`setLoadToPlanned`, which also assigned the carrier - HJCS SLPR-DRY or
WENL T-TR; TENDERED; TENDER_ACCEPTED). Two TENDER_ACCEPTED cases
(S02 / S03) fell back to OPEN after their MODIFY - read and recorded, the
TMS side's doing. An earlier run that evening (`run-20261008-212312`)
went to the ASB queue by mistake: SOAP, no `setLoadToPlanned` envelope,
refused by name as designed. (1b) The WMS row (S05) has not run live
since the matrix switch. (2) A single non-SSM
case at one status is headless only (`Generate-Payloads -ScenarioCsv
scenarios-nonssm.csv -Only <id> -Statuses <status>`); the UI's Single
test mode still reads the SSM registry. (3) `setLoadToPlanned` on a SOAP
queue would need an operation name probed with
`tools/Probe-StatusApiOperation.ps1` first; no non-SSM row targets one.

## 2026-10-06 - MESSAGE FAMILIES: the Modify Non-SSM registry (WRS + WMS), a third UI mode - UNTESTED LIVE

Owner: "i wanna add another set of regression testing - modifynonssm, i
have put payloads in scenario-template in modifynonssm sheet - the add
opens the shipments in open operational status - modify non ssm is
different workflow so please add another button for that to change test
cases page - In wms test case the RMR key is the 6 digit shipment number
and other 4 test cases after data is the shipment number starting with 2
and a 8 digit number".

The sheet `Modify Nonssm` (columns Test Case / ADD / Modify / Notes) holds
five pairs of TWO shapes the harness had never seen:

- four `WRS` records (SenderID WRS, DestinationID ITM): a 194-char `<Data>`
  record, the 8-digit number (25575671..76 - starting with 2) at offset 1
  with no leading zero, the four stamps at the SSM offsets 49/63/77/91,
  weight at 113-117, a `TTNNYNNN` flag block at 122-129 (alc flag at 126,
  as on SSM), two 14-char run stamps at 133 / 161. `fieldmap-wrs.csv`.
- one `WMS` message: `<MessageData><ControlData .../><ApplicationData>
  <RMRLoadDetails .../>` - no PCSHeader, no `<Data>`; 860 chars of
  fixed-width attributes. `RMRKey="639829 "` (6 digits + a space) is the
  shipment number; `SMTStatus` is `NEW` on the ADD and `MODIFIED` on the
  MODIFY (the action); the dates are DAY-MONTH-YEAR. `fieldmap-wms.csv`
  (offsets into the whole message).

**Probed read-only in the WM TMS (Azure SQL) before designing anything:**
the owner's own sends of exactly these payloads sit as `SHPM_T.SHPM_NUM`
`W25575671_1` .. `W25575676_1` (CRTD_DTT 2026-10-06 17:56-18:07 UTC, each
with a load, `CUR_OPTLSTAT_ID` 300 = OPEN, no carrier) and `R90639829`
(2026-10-02, 300). Every R-row's prefix follows the brewery (GRAN R90...,
BLDV R14..., JKSV R7...); the sheet's WMS export is GRAN, so the key is
`R90{SHIPMENT_ID}`, noted as GRAN-only in config. "The add opens the
shipments in open" is therefore a database fact, not an assumption.

**Built - generalised as MESSAGE FAMILIES, never special-cased:**

- `config.families` (WRS, WMS; SSM is the implicit default built from the
  shipped keys): envelope or `recordIs: payload`, `fieldMap`, `baseline`,
  `idFields`, `actionField` (WMS), `idAllocation` {start, max, width,
  stateFile}, `addLandsAt: OPEN`, `statusPush: false`, `loadDatabase`
  {shipmentKeyFormat, legsKeyFormat}. `config.registries` names the two
  registries. Lib: `Get-HarnessFamilyNames` / `Get-HarnessFamily` /
  `Get-HarnessFamilyAssets` (cached map + baseline + template) /
  `Get-RowFamily` / `Resolve-HarnessConfigForFamily` (the key, after the
  queue resolution) / `Get-FamilyPayloadRecord` / `New-FamilyPayload` /
  `Get-FamilyIdFieldDefaults`; `Reserve-ShipmentIds -Family` (own band +
  watermark, never the pool); `Import-HarnessFieldMap` reads a `kind`
  column (`date:<8-char pattern>`); `ConvertTo/From-HarnessDate -Format`;
  `{{TODAY+n|ddMMyyyy}}` tokens; the scenario loader's `family` column
  (+ `-FieldMaps` by family; a never-pushed family runs at `addLandsAt`
  only, anything else refused; `modify_ship_id` width follows the family).
- `Generate-Payloads`: per-row family assets, one id queue per family,
  the family's Action strings / id-field defaults / action field,
  `Family` column in the manifest. `Test-Payload`: per family - envelope
  checks for `data` families, "no PCSHeader" + `SMT_STATUS` per message
  kind for `payload` ones, the family's id fields. `Verify-Ids`: ids
  grouped by queue AND family, each resolved with its key (`W28000001_1`,
  `R90800001` - proved live, PreFlight on a scratch run: all absent; the
  owner's existing rows FOUND through the same path). `Send-Payloads`:
  one reader set per family (same database, the family's key, the SSM
  set's password - no second prompt), `Read-StatusName -Row`,
  `Get-FamilyReaders`, `Test-RowPushed`; a never-pushed case goes through
  `Set-ShipmentStatus -VerifyOnly` (new switch: no call, the PLANNED path
  for any target - OPEN found = pass with a note, anything else fails by
  name, MODIFY withheld), the parallel worker builds readers per family
  and passes VerifyOnly per item; the APIM secret is not demanded for a
  run of never-pushed cases; `Get-CaseChangeLabels` reads the family's
  map / baseline. The 220-MODIFY perf feed earlier today used none of this.
- `tools/Import-ScenarioSheet.ps1`: `-SheetFamily @{ 'Modify Nonssm' =
  'WRS' }`, `-FamilyByName @{ '*WMS*' = 'WMS' }`, header aliases (Test Case
  / ADD / Modify / Notes), a per-family context swapped in per row (the
  helpers keep reading `$fieldMap` / `$baseline` / `$covered` from the
  script scope), `Get-MessageParts` family-aware (record, id field, the
  action from `SMTStatus`), and for a non-SSM row: dates RELATIVE to the
  ADD's earliest date per message (`Get-RelativeDatePairs`, in the
  field's own pattern), the plain diff for everything else, no SSM rules,
  statuses = `addLandsAt`, the `family` cell. A missing family baseline is
  taken from the sheet's first ADD of that family and WRITTEN with
  `-OutPath` (`templates/record-baseline-wrs.txt` 194 chars,
  `record-baseline-wms.xml` 860 chars - gitignored data). The CSV header
  gained a trailing `family` column, so **`scenarios.csv` was regenerated
  with the standard command: byte-identical apart from that column**
  (verified).
- `scenarios-nonssm.csv`: S01_NON_ALC .. S04_PICKUP_CHANGE_WRS (WRS),
  S05_PICKUP_CHANGE_WMS (WMS), all `OPEN`. The generated payloads were
  masked-byte-compared with the sheet: WRS identical apart from ids and
  dates; WMS identical apart from RMRKey and the three dates.
- UI: a third radio **Modify Non-SSM** (off when the registry is missing,
  reason in the startup log) switches `$script:AllScenarios` to the
  non-SSM registry (loaded by the same loader with every family's map),
  the Run button reads `Run ADD + Verify OPEN`, `Start-Work -RegistryCsv`
  hands the file to Generate-Payloads; gate and scripts unchanged.
- Tests: `tests/17-Families.Tests.ps1` (families, key resolution, tokens,
  field-map kinds, loader, id bands, generator on SYNTHETIC fixtures
  `tests/fixtures/family-wrs-baseline.txt` / `family-wms-baseline.xml`,
  Test-Payload pass + three refusals, `-VerifyOnly`, dry run, UI wiring,
  the shipped registry), `tests/16` (+2: the non-SSM registry against the
  sheet, the SSM registry untouched). Docs: CLAUDE.md, SCENARIOS.md,
  RUNBOOK c3 (the commands), config notes.

**Not done / still owed:** (1) the first LIVE non-SSM run - the owner runs
live cases themselves; the proof is `status-results.csv` showing
"verified at OPEN" per case and a status after MODIFY, and PostRun finding
`W<id>_1` / `R90<id>`. (2) The WMS key prefix is GRAN's; a WMS row from
another brewery needs its own family entry. (3) The `Changes` cells for a
WMS case stay blank (no changeFacts group names its fields); WRS cases get
the origin / destination / date / alc groups by shared field names.
(4) `Quick-Test.ps1` is SSM-only, untouched. (5) Id bands 28000001+ and
800001+ are the harness's own choice (the owner's exports are 2557xxxx and
6398xx); PreFlight guards collisions either way.

## 2026-10-05 - the WM queue's status API is JSON (Azure APIM): wired as a second transport under statusApi.byQueue

Owner: "for PCS.WM.I2.PAYLOAD we were unable to change operational status
as it needed json api calls instead of soap calls which was used in
PCS.WM.I2.PAYLOAD_ASB, so only for this queue i wanted to change those api
calls". `run-20261005-183137` (12 WM cases) showed the fail-fast from
2026-09-30 doing its job: 3 PLANNED passed, the 9 that need a call were
`NOT PUSHED` ("no status API of its own"). The owner's brief (prompt.md)
gives the endpoint, the header and the four request bodies.

- `config.json statusApi.byQueue."PCS.WM.I2.PAYLOAD"`: baseUrl (the APIM
  `transportLoadUpdates` route, `%2F` kept), environment APIM-NONPROD,
  credentialTarget `TMS_APIM_KEY`, `protocol: json`,
  `json.subscriptionKeyHeader`, `json.templates` (returnToOpen, tender,
  tenderAccept, setLoadToPlanned - the brief's bodies byte for byte, with
  `{{loadId}}` / `{{planId}}` / `{{carrierId}}` placeholders).
- `lib/StatusApi.Common.ps1`: `Get-StatusApiSettings` carries `Protocol`,
  `JsonTemplates`, `SubscriptionKeyHeader` (json without templates is
  refused up front); `New-StatusApiJsonBody` + `Copy-StatusApiJsonNode` /
  `Find-StatusApiJsonPlaceholders` (structural substitution, unfilled
  placeholder = failed result, no call); `Invoke-StatusApiRequest
  -Protocol / -KeyHeader` (json: key header + application/json; soap:
  unchanged; posts `[uri]$Url` so `%2F` survives; the fake transport gets
  the protocol as a 4th argument); `Invoke-StatusApiOperation` branches on
  the settings' protocol for the body and for failure semantics
  (`Get-StatusApiJsonErrorText`: non-2xx = failure, body verbatim, 4xx not
  retried). Token resolution is per target: `Get-StatusApiCredentialTarget`,
  `Get-StatusApiEnvToken` (TMS_STATUS_API keeps TMS_STATUS_API_TOKEN; any
  other target reads `<target>_TOKEN` then the bare `<target>`, so the
  WM key is `TMS_APIM_KEY` - the same variable `tools/tms_load.py` reads),
  prompt cache per target (`$script:StatusApiTokens`).
- `Send-Payloads`: the parallel status worker now takes the run's queue
  and resolves the config (it never did - with parallelPushes 1 the
  sequential path hid it); the header line names the protocol. The
  "STATUS PUSHES WILL NOT WORK" detection is untouched and now stays quiet
  for WM because `statusApi` moves for that queue.
- `Set-ShipmentStatus.ps1 -Queue`: resolves like a run; `-WhatIfEnvelope`
  prints the JSON bodies for a json queue.
- `tools/tms_load.py`: the owner's standalone Python CLI from the brief
  (positional action, `--dry-run`, raw response verbatim, non-2xx = exit
  1). No Python on this machine, so it is UNRUN - first run it with
  `--dry-run`.
- tests/13 (+8: resolved settings, the three bodies byte-equal to the
  brief, hostile id escaped, arrays stay arrays, header/protocol choice,
  4xx/5xx/timeout semantics, the carrier rule on the JSON path, a full
  TENDER_ACCEPTED and OPEN walk against a fake APIM + fake WM DB, per-target
  secrets, the worker wiring, config refusal), tests/01 (the resolver now
  moves statusApi for WM; the template test uses a queue of its own).
  CLAUDE.md, CONTEXT.md, RUNBOOK c3.

**First WM run on the new transport (run-20261005, 12 cases) died at the
first OPEN push**, 180 s and 12 ADDs in: "The variable
'$script:StatusApiTokens' cannot be retrieved because it has not been
set" - the new per-target prompt cache was read with `$null -eq` under the
runner's StrictMode, and it was reached at all because no APIM key is
stored (the TS1 token had always been found in Credential Manager before
the prompt line, which is why the old single cache never tripped). Fixed
two ways: the cache is created / probed with `Test-Path
variable:script:StatusApiTokens`, and **Send-Payloads now resolves the
status API secret right after the settings, before the first message** -
like the database password - and STOPS with nothing sent and the `cmdkey`
command when a case needs a call and the secret is not resolvable (in the
UI's runspace there is no console to prompt on anyway). The UI's startup
log says per byQueue status API whether its own secret resolves. tests/13
pins all three.

**PROVEN LIVE, 2026-10-05 evening** (key stored in Credential Manager as
`TMS_APIM_KEY`; three loads from `run-20261005-191143`, each pushed with
`Set-ShipmentStatus.ps1 -Queue PCS.WM.I2.PAYLOAD` and verified by the
`CUR_OPTLSTAT_ID` poll in the WM database):

| case | ship | load | calls | result |
|---|---|---|---|---|
| S01_NON_ALC@OPEN | 95004776 | 23734537 | LoadReturnToOpen, HTTP 200 in 4.7 s | OPEN (300) in 5.7 s |
| S01_NON_ALC@TENDERED | 95004779 | 23734533 | Tender, HTTP 200 in 2.3 s | TENDERED (310) in 3.3 s |
| S01_NON_ALC@TENDER_ACCEPTED | 95004782 | 23734532 | Tender then TenderAccept, both HTTP 200 | TENDER_ACCEPTED (320) in 5.7 s |

So: APIM accepts `planId` 9999; `carrierId` is the `CARR_CD` value (WENL,
read from the load).

## 2026-10-05 (late) - first WM matrix on the JSON path: 121/134; auto-accept on NAFL / HJCS, five DD loads at OPEN before any push; APIM says 200 to a refusal

`run-20261005-193738` (134 cases, the first full matrix through
Send-Payloads on the APIM path): PLANNED 29/29, OPEN 29/29, TENDERED 30/38,
TENDER_ACCEPTED 33/38. Owner: "its auto tendering which should not happen
and some are going to open check those". Traced against
`status-results.csv`, the regression CSV and the harness log:

- **8 TENDERED cases landed at TENDER_ACCEPTED - every NAFL (T-REEFER, 7)
  and HJCS (DCAB-DRY, 1) load; all 21 WENL and 9 SSM_DONOTUSE loads held
  TENDERED.** Cause: the brief's tender template sends
  `autoAcceptControlCode` `AUTOACCEPTCTRL_NULL`, which leaves the carrier's
  auto-accept in force; the SOAP side has sent `AUTOACCEPTCTRL_FALSE` since
  2026-09-07 for exactly this. **Fixed in config** (the WM template now
  sends FALSE); verified that APIM accepts the value (WENL 95004797 ->
  TENDERED in 3.3 s). NOT yet verified that it HOLDS a NAFL load: both
  leftover NAFL loads at PLANNED (S34 95004821, S15 95004811 - each had a
  commodity-swap MODIFY) are refused by TMS as "not a built load" (below),
  so the next matrix's own NAFL cases at TENDERED are the proof.
- **5 TENDER_ACCEPTED cases "reached OPEN": they were at OPEN BEFORE any
  push** (`StatusAfterAdd` = OPEN; S28, S29, S32, S34, S37 @TENDER_ACCEPTED,
  loads 23734678 / 677 / 674 / 681 / 680). TMS moved them between the ADD
  and the status phase - the only thing in between is the setup message
  (second stop). All five are in the LAST ADD block, whose second stops
  went out 150-215 s after their ADDs (the setup gap is 150 s in a
  regression run and the WM 180 s ADD minimum applied only before the
  status push); every block that had had 4-5 minutes held PLANNED. Not
  every load in that block dropped (6 of 12 held), so it is a race on the
  TMS side, but the timing fits. **Two fixes:** the WM
  `timing.addSettleMinimumByQueue` floor now applies to the wait before
  the setup round too (applied last, only raising: 150 -> 180 on WM), and
  `Set-ShipmentStatus` now fails BY NAME, with nothing sent, a load found
  OFF the walk's ladder before any call ("already at OPEN before any call
  - not on the PLANNED -> TENDERED -> TENDER_ACCEPTED ladder ... Nothing
  sent") instead of tendering it and reporting "reached OPEN instead of
  TENDERED" (verified live on 95004920). Re-planning an OPEN load (the
  brief's `setLoadToPlanned` body is in config) is the owner's call, not
  something a push does on its own.
- **APIM answers HTTP 200 to a refusal.** Probing the NAFL fix: HTTP 200,
  body `applicationResponseMessageHeaderLevel.applicationResponseStatusCode`
  = "ERROR", reason under `applicationResponseErrorOrWarning[].
  errorOrWarningCodeDescription[].value` ("Invalid status transition:
  Cannot tender or update tender for load 23734580: The load is either
  suspended or not a built load"). The first cut took any 2xx as "sent"
  and then polled 120 s. Now `Get-StatusApiJsonBodyError` reads the body
  like a SOAP fault inside a 200: ERROR = a rejection, failed at once,
  every message verbatim in the Error column (`rejected (HTTP 200,
  applicationResponseStatusCode ERROR): ...`), marked like a userException
  so it is never retried, no poll. tests/13 carries the real body.
- A TMS observation, recorded not judged: after a NAFL commodity-swap
  MODIFY (S15 PDCN refer->dry, S34 DD comm change refer->dry) the load
  still reads PLANNED (305) but TMS calls it "not a built load" and
  refuses to tender it.
- Tests: tests/13 (+4: off-ladder by name incl. the blank-read case, the
  setup-gap floor, the real rejection body end to end, the FALSE tender
  body), config notes, CLAUDE.md, CONTEXT.md. Suite: 9 environmental
  failures only.

**Owner, after the report (2026-10-05): "for this queue after add u will
need to keep it to 300 secs", then "actually make it 400 secs"** -
`timing.addSettleMinimumByQueue`.`PCS.WM.I2.PAYLOAD` 180 -> 300 -> 400 -> 200 -> **140** (owner, after the
latency measurement below: "the azure was the problem i increased
processing time you can now decrease it to 200 secs" - the WM ingestion's
capacity was raised on the Azure side, then "actually make it 140 secs".
140 is under the 150 s regression floor, so a MATRIX run's WM waits after
the ADDs stay at 150 s (setup gap and ADD settle alike) and the 140 only
shows in a SINGLE test, 60 -> 140; the next matrix's CRTD_DTT minus put
times say whether 150 s now covers the last ADD of 134). It governs both the settle before the
status push and (since today) the wait before the setup round, single
test and matrix alike; ASB / LA unlisted, unchanged. tests/13 pins 140.

**Owner, 2026-10-05: "when adds are sent its going very slowly, i can see
the adds coming later, but this was not the issue in prev queue".**
Measured, not assumed. The harness sends at the same rate on both queues
(134 ADD puts in ~163 s, 1.2 s apart, every run since 2026-09-22 - the
harness log). What differs is how fast the TMS behind each queue turns a
message into a load, measured as `SHPM_T.CRTD_DTT` minus the MQ put time
for every ADD of a 134-case run (`LD_LEG_T.CRTD_DTT` is the same to the
second; the WM TMS stamps UTC, the Oracle TMS local time, UTC-5):

| run | TMS | first ADD -> load | median | last ADD -> load |
|---|---|---|---|---|
| run-20260930-145126 (ASB) | Oracle, TS1 | 26 s | 70 s | 117-125 s |
| run-20261005-193738 (WM) | Azure SQL via APIM | 41 s | 220 s | 259-307 s |

Both TMSs fall behind a 1.2 s/ADD feed and the backlog grows through the
run; the WM side drains it at roughly 3.5 s per ADD against 2.1 s on the
Oracle side, so the last of 134 ADDs becomes a load ~5 minutes after its
put instead of ~2. Nothing in the harness changes this - sending slower
would only move the same wait earlier - and the 400 s after-ADD minimum
on WM (above) covers the worst case seen (307 s) for a 134-case run; a
bigger matrix would need proportionally more. The one-off measurement
script is not kept (it needs no code: the two CRTD_DTT columns and the
harness log's put lines are all it reads).

**Owner, 2026-10-05: "the changing the operational status is taking a LOT
of time, why and can we reduce it"** - measured on run-20261005-193738
(134 cases, 1026 s): the shipped 5 s pause between cases 670 s (65%), 136
APIM round trips at 2.3 s 309 s (30%), status polls 18 s, per-case reads
~40 s. Owner: "do 1 and 2 and 140 secs after each after modify phases":
(1) the pause is taken only after a case that actually CALLED the API -
the 29 PLANNED cases (no call) and any case refused before a call leave
nothing to space out (\ in the sequential path; ~2.5 min
saved); (2) the WM byQueue entry carries pushGapSeconds 2 (ASB keeps the
shipped 5 from 2026-09-14) - expected status phase ~8 min instead of 17;
the Error column of the next run is the check for TMS refusing fast
pushes; (3) 	iming.modifySettleMinimumByQueue.PCS.WM.I2.PAYLOAD 240 ->
140 - under the 150 s regression floor and the 260 s after-last settle, so
a MATRIX's WM MODIFY waits stay 150 / 260 and the 140 shows in a SINGLE
test (60 -> 140), same as the ADD floor. Parallel pushes (option 3) not
touched - the owner's call after a clean run. tests/13 pins all three.

**Owner, 2026-10-05 evening: "after modify i need to only wait 150 secs
and even if some operational status fail to change i want the report for
the ones which passed all phases" - "this is for pcs.wm.i2.payload queue
only".** (a) New 	iming.afterLastModifySettleByQueue (queue -> seconds,
an exact value, not a floor): WM 150 replaces the shipped 260 for a WM
run; applied before the single-test rule and the floors, so a WM matrix
waits 150 between MODIFY rounds (modifyRoundGapSeconds, unchanged) and
150 after the last one, a WM single test 140 (its floor); ASB / LA keep
260. tests/13 pins it. (b) The report: already the case - run-20261006-000229
had ONE status push refused (S07@OPEN: "Cannot return load '23735116' to
Open: operational status is not Planned or Tender Rejected" - the new
body-level rejection read, reported at once), that case's MODIFY was
SKIPPED, the other 133 ran every phase and the report shows 133 passed /
1 failed. Nothing changed for it; if the owner saw a run where a status
failure cost the others their report, that run id is the next question.
**run-20261006-011414 (the first matrix after the auto-accept / OPEN
fixes): 134 / 134 status pushes OK - NAFL and HJCS held TENDERED with
AUTOACCEPTCTRL_FALSE and no DD load was at OPEN before its push.**

## 2026-10-06 - WM vs ASB: the PDRY / RDRY MODIFYs move the status on WM where ASB held it (TMS-side, recorded not judged)

Owner, on `run-20261006-020052` (the 18 PDRY / RDRY cases at TENDERED and
TENDER_ACCEPTED): "in prdry and dry test cases some difference in
operational status like pull date and pick delivery having operational
status change and some test cases going to open ... this is different
from what i saw in ASB queue which is right". Traced in
`status-after-modify.csv` across the ASB run `run-20260930-145126` and the
WM runs `run-20261006-011414` (134-case matrix) and `run-20261006-020052`
(18 cases) - same payloads (one registry, one generator), same statuses
verified at push, same carrier at push (`SSM_DONOTUSE / T-SSM`, the
manual SCDS / P-DRY step not applied in either), the only difference the
route:

| case (both at TENDERED and TENDER_ACCEPTED) | ASB after MODIFY | WM after MODIFY |
|---|---|---|
| S17 / S18 pick & delivery change | HELD (TENDERED / TENDER_ACCEPTED) | PLANNED |
| S19 pull date | HELD | PLANNED |
| S20 pull date (RDRY) | HELD | PLANNED (TA), OPEN (TENDERED) |
| S25 delete dry legs (weight) | HELD | PLANNED |
| S22 swap PDCN refer->dry | PLANNED (SCDS P-DRY) | PLANNED (SCDS P-DRY) - same |
| S21 / S23 / S24 commodity changes | PLANNED (carrier blank) | OPEN (carrier blank) |

So on the WM route's TMS a date or weight MODIFY on a tendered load
re-plans it (back to PLANNED) where the ASB route's TMS kept the tender,
and a commodity MODIFY drops it to OPEN where ASB re-planned to PLANNED.
Identical on both WM runs, so it is the WM TMS / Logic App's handling of a
MODIFY on a tendered load, not timing and not the harness. Nothing to
change here: the harness reads and records (this table is what the
Results sheet's "Status After MODIFY" column shows); the difference is the
finding for the TMS / integration team. Note the 2026-09-03 TS1 history:
a destination change took a TENDER_ACCEPTED load back to TENDERED there -
a re-tender on change is normal TMS behaviour; the WM route goes further.

Next: the next WM matrix run - expect the NAFL / HJCS TENDERED cases to
hold, the last ADD block's DD loads to stay PLANNED, and any TMS refusal to
show its reason in the Error column instead of a 120 s timeout.

## 2026-09-30 (evening) - first WM run on the Azure TMS: loads found, pushes fail - the status API is the missing half

`run-20260930-170417` (owner, S04 on the WM queue at four statuses, 17:04
UTC): the loadDatabase.byQueue wiring worked end to end - "loadDatabase:
PCS.WM.I2.PAYLOAD -> sqlserver ...", PreFlight passed in PCS and TMS, the
180 s WM floor applied ("Waiting 180s (timing.addSettleMinimumByQueue ...)"),
all four ADDs landed as PLANNED with load ids (23707014 ...), facts read
(WENL T-DRY, 1 leg, 2 stops, origin=STL). Then OPEN / TENDERED /
TENDER_ACCEPTED all FAILED "did not reach ... within 120s (last seen
PLANNED after 60 polls)". The log shows why: `processTender loadId=23707015
http=200 ok=True` and the same for 23707017 - the calls went to
`statusApi.baseUrl` (TS1) with load ids that exist only in the Azure TMS;
TS1 answers 200 with no fault for an id it does not know (probe,
2026-09-03) and nothing moves. PLANNED passed because it needs no call.
A read-only probe for a TS2 twin of the TS1 host
(`abus-tms-mulews-ts2.jdadelivers.com`) found no DNS; the endpoint has to
come from the owner / the TMS team.

`run-20260930-171821` (owner, 17:18 UTC, the same four cases) repeated it
with the new explanation on every failed line - so the pushes now FAIL FAST:
when the mismatch is known, a status that needs a call is recorded as
`NOT PUSHED` (Ok False, load id resolved, "not pushed: <reason>") without
a call to TS1 and without the 120 s poll; PLANNED still goes through
Set-ShipmentStatus (no call, verified). The MODIFY phase skips those cases
as before. tests/01 pins it.

Built so this is not a 6-minute mystery next time: Send-Payloads detects
"queue with its own TMS but no status API of its own" (loadDatabase.byQueue
without statusApi.byQueue) and prints a yellow-on-red "STATUS PUSHES WILL
NOT WORK ON THIS QUEUE ..." line under the header, and every failed push
carries "pushed to a TMS that does not hold this load". tests/01 pins it.
**Still needed from the owner: the WM TMS's TransportationManager2 SOAP
endpoint (and its token if it differs) -> `statusApi.byQueue."PCS.WM.I2.PAYLOAD"`.**
The owner also sent the bare line "Omar A." after the earlier report -
possibly the contact for it; unconfirmed.

## 2026-09-30 (evening) - WM queue waits: 180 s after the ADDs, at least 240 s after a MODIFY

Owner: "after add for wm queue can u increase wait time in single and
regression tests to 180 secs, and after modify keep at least 240 secs only
for this queue". Both are per-queue FLOORS on `PCS.WM.I2.PAYLOAD` only:

- `timing.addSettleMinimumByQueue."PCS.WM.I2.PAYLOAD"` 160 -> 180 (set
  earlier today at 160). Applied last at the settle after the ADDs.
- New `timing.modifySettleMinimumByQueue."PCS.WM.I2.PAYLOAD"` 240, read by
  `Get-ModifySettleFloor` (both floors now go through
  `Get-QueueSettleFloor -Key`), applied last - after the single-test
  replacement and the regression floor - at the MODIFY round gap (from the
  queues of the phase's MODIFYs) and at the settle after the last round
  (from the closed cases' queues). Only ever raising, so on WM: single test
  60 -> 240 for both; matrix round gap 150 -> 240, after-last settle 260
  stays. ASB / LA unlisted, unchanged. The console names the floor and the
  queue when it applied.
- tests/13 (the 160 pins -> 180; a new test for the MODIFY floor, the two
  call sites and their order, Run-Tests zeroing), config notes, CLAUDE.md,
  CONTEXT.md. Untested live - the next WM run's "Waiting 180s" / "Waiting
  240s" lines are the proof. (WM pushes still address TS1 - see the entry
  below.)

## 2026-09-30 (evening) - PCS.WM.I2.PAYLOAD has its own TMS: Azure SQL, now wired (was "a MySQL login")

Owner: "i want to add new db details related to when we use
PCS.WM.I2.PAYLOAD ... whenever i use this queue i want to use this db ...
its a mysql login" - then the details: server
`otldgx8t2ubgijn8f437kd9x.database.windows.net`, database `bg18ts2tmdb`,
user `hu_ro_tmuser`, a password (pasted in chat; stored in Windows
Credential Manager as `TMS_WM_DB` and NOWHERE in the repo), and "i am using
microsoft sql server to access this - authentication using SQL SERVER
Authentication". It is not MySQL: `*.database.windows.net` is Azure SQL
Database, port 1433 answered and 3306 did not.

**What it is (probed read-only):** SQL Server 12.00.0256, 1653 tables,
`dbo.SHPM_T` / `LD_LEG_T` / `LD_LEG_DETL_T` / `ELMT_T` / `CARR_T` - a TMS
load database with the same names as the Oracle one, holding 132 harness
shipments (`S9500*`), among them today's WM single tests S95004332-36.
**And that explains today's WM failures:** `run-20260930-142514` and
`-143415` (S27 on the WM queue) failed every push "no load id found for
shipment ... after 59 poll(s)" because the harness polled the Oracle
`ABIQATM`; the loads were here all along (load id 23707009 for 95004336,
status 305). So the role is `loadDatabase`, not the message log.

Built (the "where and how" the owner asked for):

- `config.loadDatabase.byQueue."PCS.WM.I2.PAYLOAD"`: type sqlserver, host,
  port 1433, databaseName, user, credentialTarget TMS_WM_DB. Everything
  else (queries, key formats, columns) inherited - `loadIdSql` /
  `statusSql` verified there. The MySQL template on `database.byQueue` is
  gone (wrong engine, wrong role); the mechanism's note stays.
  `statusApi.byQueue` exists with a NOTE only (below).
- `type: sqlserver` runs through .NET SqlClient (PowerShell 5.1 has it): no
  driver jar, no JVM. `Get-SqlClientConnectionString` (encrypted, cert
  checked, ApplicationIntent ReadOnly, SQL auth, never logged),
  `New-SqlServerConnection`, `ConvertTo-SqlServerParameterSql` ('?' ->
  @p0..), `ConvertTo-DbQueryLines` (an IDataReader -> DbQuery's
  COLS/ROW/END protocol, \N for NULL, DbQuery escaping, dates yyyy-MM-dd
  HH:mm:ss, invariant numbers, TRUNCATED past 5000),
  `Invoke-SqlServerQuery`. `Invoke-DbQuery` branches on the engine before
  any jar check (one-shot: one connection per statement);
  `Start-DbQueryServer` returns a `{ Type='sqlserver'; Connection }`
  "server" for the run, `Invoke-DbQueryServerRequest` /
  `Test-DbQueryServerAlive` / `Stop-DbQueryServer` handle it;
  `Test-DbQueryAvailable` is true for it. `Get-LoadDbSettings` carries
  `Type` and `DatabaseName`, port 1433 default. Readers, status polls,
  facts, legs, presence: unchanged code, same parser.
- `Resolve-HarnessConfigForQueue` covers `statusApi` too (configured =
  baseUrl); `Test-QueueSectionOverride` says which section moves for a
  queue, and `Verify-Ids` groups its PCS-side ids by `database` and its
  TMS-side ids by `loadDatabase` (so the WM ids split only on the TMS
  side); console notes are filtered to the section at hand.
  `Probe-LoadDb -Queue` probes a queue's TMS, with SQL Server spellings
  for its own diagnostics (SUSER_SNAME / INFORMATION_SCHEMA / TOP).
- **LIVE, 2026-09-30:** `Verify-Ids -Mode PostRun -RunId
  run-20260930-143415` prints "loadDatabase: PCS.WM.I2.PAYLOAD ->
  sqlserver hu_ro_tmuser@...:1433/bg18ts2tmdb", finds 95004336 FOUND in
  SHPM_T and passes - the first harness read of the WM TMS.
  `Probe-LoadDb -Queue PCS.WM.I2.PAYLOAD -ShipmentNumber 95004336` runs
  end to end (after the probe's Oracle-only diagnostics got their SQL
  Server forms).
- **OPEN FOR THE OWNER - the status API of that TMS.** `statusApi.baseUrl`
  is the TS1 service (`abus-tms-mulews-ts1.jdadelivers.com`); the WM loads
  live in a different instance (`bg18ts2tmdb`, "ts2"). A push for a WM load
  addressed to TS1 names a load id TS1 does not have; TS1 answers 2xx with
  no fault for an unknown id (probe, 2026-09-03), so the harness would find
  the load id now, push into the void and time out on the status poll.
  When the endpoint (and token, if different) is known: `statusApi.byQueue
  ."PCS.WM.I2.PAYLOAD" = { baseUrl, environment, credentialTarget }` - the
  resolver already carries it to Send-Payloads / Set-ShipmentStatus.
- Tests: tests/01 (engines incl. sqlserver + the mssql alias; the resolver
  on the shipped config: WM -> the Azure TMS, database / statusApi
  untouched, ASB / LA untouched, template ignored, filled-in merge, a
  statusApi entry by baseUrl, env var per target; Verify-Ids /
  Send-Payloads wiring), tests/15 (settings, connection string, bind
  translation, protocol lines from a DataTable incl. NULL / escaping /
  dates / truncation round-tripping through the parser, server lifecycle,
  the engine branch order). RUNBOOK c3 rewritten, CLAUDE.md, this entry.
  Not touched: Quick-Test, Report-ShipmentIds, Show-Record, New-ShipmentIds
  (no queue; shipped section), Set-ShipmentStatus.ps1 standalone.
## 2026-09-30 (evening) - UI: the log pane gets the room; the manual-step notice no longer squashes it

Owner: "there is too much gap between the open area which shows the
updates ... and the tick option that we click to send modify, i cant see
whats happening in the update box, the note to change the carrier and
service id is making it even more smaller". Two causes, both in
`ui/Start-Harness.ps1`:

- The window was drawn for a 524 px client area with a 150 px log. Now,
  after the last control is added, the client height grows to the screen's
  room (`WorkingArea.Height - 80`, 780 at most); the log is the only
  control anchored top AND bottom, so the anchors hand every extra pixel to
  it and slide the gate row and status bar down. On a 1080 px screen the
  log is ~400 px tall on open; the minimum size (650 x 560) is unchanged.
- `Show-ManualSteps` (this afternoon) set the log to the DESIGN height
  minus 30 = 120 px. On a maximised window that threw away the log's grown
  height and left exactly the gap the owner saw, with the red notice
  floating in it. Now it takes 30 px off the log's CURRENT height, once
  (`$script:ManualShown`), and `Hide-ManualSteps` gives them back;
  `$script:LogHeightNormal` is gone.

tests/14 pins both. Not run through the form here (the UI is the owner's);
every script parses (tests/14).

## 2026-09-30 (evening) - a regression run keeps no stage wait under 150 s

Owner: "even in the normal scenario in regression testing keep all timings
which are less than 150 secs as 150 secs". Built as a regression-only
FLOOR: `timing.regressionMinimumSeconds` (150) read by
`Get-RegressionFloorSeconds` in `Send-Payloads` (with `Test-SingleTestRun`:
one case = single test = no floor) and applied at the four stage-wait
sites, only ever raising: the setup gap (60 -> 150 - ADDs to setup round,
and between setup rounds), the settle after the ADDs (120 -> 150; the
per-queue minimum comes after it, so WM is 160), the MODIFY round gap (150
already), the after-last-MODIFY settle (260 already); the setup settle
(240) is reached through the ADD-settle site and already qualifies. The
console lines name the floor when it applied. **Not applied to
`statusApi.pushGapSeconds`** (5 s between one push and the next): that is
a pause inside the push loop, not a stage wait, and 150 s there would add
about five and a half hours to a 135-case run - read the owner's "all
timings" as the stage waits; say so if that was not the intent. The
config values themselves (`setupGapSeconds` 60, `batchSettleSeconds` 120)
are unchanged because a single test still uses them; the floor does the
raising at run time. Regression run shape now: ADDs, 150 s, setup MODIFY
round, 240 s, pushes, [gate], MODIFY rounds 150 s apart, 260 s, reads.
tests/13 pins the value, the helpers (two cases -> 150, one case -> 0, key
absent -> 0), the four call sites and their order, the untouched push gap,
the Run-Tests zeroing. CLAUDE.md, CONTEXT.md, the config note. Untested
live.

## 2026-09-30 (evening) - at least 160 s after the ADDs on PCS.WM.I2.PAYLOAD, even in a single test

Owner: "when in PCS.WM.I2.PAYLOAD after ADD we need to have 160 secs wait
even in single test, this is the minimum". Built as a per-queue FLOOR, not
a new stage wait: `timing.addSettleMinimumByQueue` (`"PCS.WM.I2.PAYLOAD":
160`; keys starting `_` are notes) is read by `Get-AddSettleFloor` in
`Send-Payloads` and applied LAST at the settle after the ADDs - after the
regression 120 / single-test 60 choice and after the setup-settle choice -
whenever an ADD of the run went to a listed queue, and only when the floor
is larger. So on the WM queue a single test waits 160 s after its ADD
(was 60) and the matrix 160 s (was 120); a DD row's setup settle (240)
stays; ASB (`PCS.WM.I2.PAYLOAD_ASB`, a different queue name) and LA are not
listed and keep 60 / 120 - add them to the map if the owner wants the floor
there too. The console line names the floor and the queue. Under
`-Resume` with the ADDs already sent nothing waits, as before (no ADD went
out in that process). tests/13 pins the config value, the function against
the shipped config (WM 160, ASB / LA 0, case-insensitive exact name, the
largest of a mixed run, no block = 0), the call site order and the
Run-Tests zeroing. CLAUDE.md, CONTEXT.md, the config note. Untested live -
the next WM single test's "Waiting 160s" line is the proof.

## 2026-09-30 (evening) - the DD load-sequence row goes back to the normal flow

Owner: "for dd_load sequence we are changing again - send add then do
operational status change then send all the modify in modify stage after
operational change phase together with other modify". So
`S39_DD_LOAD_STOP_SEQUENCE` is ADD, push, then MODIFY (stop 2) and MODIFY2
(stop 3) in MODIFY rounds 1 and 2 with every other case - no setup message
at all (the second stop is NOT a setup either; "send all the modify in
modify stage"). The all-setup shape of 2026-09-24 evening is gone from the
registry.

- `tools/Import-ScenarioSheet.ps1`: new `-NormalFlowOn` (default
  `'*LOAD*SEQUENCE*'`) - a row whose test_name matches is the normal flow BY
  NAME on any sheet, whatever `-SetupWithAdd` / `-SetupAllOn` /
  `-StopAddAction` say (NOTE "normal-flow row by name (-NormalFlowOn)" in
  the report); the sheet-based `$isNormalFlow` alone still drives the
  Sheet1 replace rule. `-SetupAllOn` defaults to `@()` (it held
  `'*LOAD*SEQUENCE*'` from 2026-09-24). The 2026-09-24 shape is one switch
  away: `-NormalFlowOn @() -SetupAllOn '*LOAD*SEQUENCE*'`.
- Registry regenerated from a workbook copy (`-SetupWithAdd -SheetPath
  <copy> -OutPath scenarios.csv -Force`): only S39 changed -
  `setup_actions` empty, `ADD;MODIFY;MODIFY2` as before, fields unchanged.
- Send-Payloads: nothing to change - the MODIFY phase already sends in
  rounds by kind, so S39's MODIFY goes in round 1 and its MODIFY2 in round
  2, 150 s apart, and its status after MODIFY is read 260 s after the last
  round with everyone else. The all-setup after-MODIFY read from this
  morning stays in for any row that is all-setup; nothing shipped is now.
- Tests: tests/02 (S39 = ADD;MODIFY;MODIFY2 all in the MODIFY phase,
  MODIFY2 is stop 003, no load-sequence setup), tests/16 (S39 normal by
  name; the synthetic load-sequence row: normal by default with the NOTE,
  all-setup with `-NormalFlowOn @() -SetupAllOn`, leading stop-add with
  `-NormalFlowOn @()` alone; the FILL IN HERE 'Load Sequence' probe is
  normal too), tests/15 comment. Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md.
  Untested live - the next run's S39 rows (2 legs at PLANNED / OPEN after
  MODIFY? none attached at TENDERED / TENDER_ACCEPTED, as on 2026-09-22 and
  2026-09-29) are the proof.

## 2026-09-30 (later still) - the PDRY lane is pinned (BLDV -> 21200) and the gate carries a highlighted manual step

Owner: "for s22 and s23 test cases related to PDRY we need to make sure
the origin is BLDV and destination is 21200 always because it needs that
particular combination only for this test case; also - if i am running
this test case either in single or part of regression, ie if this test
case is involved, put a note to change the carrier to SCDS and service id
to P-DRY after the operational status change phase where you usually stop
- make it highlighted".

- **Lane rule in the import tool** - `tools/Import-ScenarioSheet.ps1
  -LaneRules` (default `'*PDRY*'` -> `ORIGIN_1`/`ORIGIN_2` BLDV, `CODE_217`
  BV, `DESTINATION` 21200) forces the fields onto every message (ADD and
  each MODIFY) of a matching row before the diffs; NOTE in the report;
  `@{}` turns it off. `CODE_217=BV` is the two-letter origin code every
  BLDV export carries (samples, fieldmap) - the DD rows pair `LA` with
  `CODE_217=LA` the same way. Registry regenerated from a copy of the
  workbook (`-SetupWithAdd -SheetPath <copy> -OutPath scenarios.csv
  -Force`): only S22 and S23 changed (`ORIGIN_1=BLDV;ORIGIN_2=BLDV` and
  `CODE_217=BV` added; `DESTINATION=21200` was already there). The other
  five PDRY rows (S17, S19, S21, S24, S25) had the lane from the sheet
  already - the rule matched all seven and changed nothing on them. A
  scratch generation of S22 / S23 (OutRoot / StateDir in the scratchpad,
  `state/next_id.txt` untouched) shows `BLDVBLDV` at 27-34, `21200` at
  40-44 and `BV` at 217-218 on all twelve messages; `Test-Payload` passes.
  Before this, S23's Sheet1 records (and S22, mirrored from them) sat on
  the baseline origin FCL.
- **Manual step at the gate** - `config.manualSteps.afterStatusPush`
  (`match` `*PDRY*`, `step` "Change the CARRIER to SCDS and the SERVICE ID
  to P-DRY on these loads in TMS, then continue"). `Get-ManualSteps`
  (lib) matches the rule against the run's ADD cases (scenario id or test
  name), `Format-ManualStepBanner` frames the result with every matching
  case's test case, ship id and load id (status-results.csv). `Send-Payloads`
  prints it yellow-on-dark-red at the end of the ADD phase, after the
  pushes - the spot where the UI stops - whenever ADDs went out and a case
  matches (single test and matrix alike; never in a dry run). The UI
  (`Show-ManualSteps`, on `AddDone`) writes the same banner to the log,
  shows a red Firebrick notice above the gate (the log pane gives up 30 px
  for it), turns the gate checkbox red and bold and rewords it "I have done
  the MANUAL STEP above and verified the shipments and their statuses";
  `Hide-ManualSteps` on the next Start. A failed read never keeps the gate
  shut (caught, one log line). The step is a config row - another row
  needing hands at the gate is another entry, never code.
- Tests: tests/16 (the seven PDRY rows carry the lane, no MODIFY moves it,
  the default rule on a synthetic PDRY-named row, `-LaneRules @{}`, a
  non-PDRY row untouched, the byte-for-byte sheet check still holds),
  tests/01 (`Get-ManualSteps` / `Format-ManualStepBanner`, the shipped
  config's PDRY step), tests/15 (the banner site in Send-Payloads),
  tests/14 (the UI wiring). Docs: SCENARIOS.md (new section + the S22 / S23
  rows), CLAUDE.md, CONTEXT.md. Untested live: the first S22 / S23 run shows
  the banner and the BLDV loads.

## 2026-09-30 (later) - the DD load-sequence row now gets a status after MODIFY; no wait changed

The owner, after `run-20260930-060408`: "after modify - all steps done the
last modify sent are related to dd_load sequence whose operational status
is not getting observed, is it because there is not enough time at the end
maybe then increase time at end". Checked against the run: **not a timing
matter.** `S39_DD_LOAD_STOP_SEQUENCE` is the all-setup row
(`setup_actions=MODIFY;MODIFY2` - both stop messages go out BEFORE the
push, 06:08 / 06:10, pushes from 06:15), so it has no MODIFY phase and
nothing ever put it in the after-MODIFY list: its `StatusAfterModify` /
`CarrierAfterModify` / `LegsAfterModify` / `ChangesAfterModify` cells were
blank in every regression CSV since 2026-09-24, while its push-time read
was complete (all four statuses reached, `WENL T-DRY`, 4 stops, 3 legs).
The regression run's last MODIFY5s (06:41) were S35 / S36, and every
MODIFY-phase case was read 260 s later (06:46) - the wait worked.

Fix in `Send-Payloads`: `Get-AllSetupClosers` finds, on the -Only-narrowed
manifest before -MsgTypes narrows it, the closing setup row of every case
that has setup messages and no MODIFY-phase message. In a MODIFY phase
(no -MsgTypes, or any MODIFY kind) those cases join `$closedNow` after the
rounds, provided their push verified (status-results.csv `Ok=True`, re-read
so pushes made in this process count, and not `$statusBlocked`), and go
through the same read: status, load facts, Changes, `status-after-modify.csv`
(`LastMsgType` MODIFY2) and the regression CSV's after-MODIFY columns. A
MODIFY phase with nothing to send but such cases (a run of S39 alone) no
longer returns early: it reads them at once with no settle (their messages
went out before the push, four minutes and the pushes ago); with MODIFY
rounds in the run they are read after the usual 260 s. The ADD-only phase
never reads them (the UI's gate comes first). Waits unchanged: 60 / 240 /
150 / 260. tests/15 pins the shape; CLAUDE.md, CONTEXT.md, SCENARIOS.md
say so. Untested live - the next regression run's S39 rows are the proof.

## 2026-09-30 - the single-test 60 s broke DD single tests; fixed (setup round keeps its four minutes)

The owner: "all the dd cases are messed up, did you change these cases
yesterday" - and yes: the single-test wait of 2026-09-29 replaced EVERY
stage wait with 60 s, including the wait after a DD row's setup round
(the second-stop message) before the push. Five DD single tests that
night show it - `run-20260930-001516` / `002509` / `010751` (S39),
`033324` (S29), `033900` (S30): stop message at +31 s, push at +1:03,
**one leg at push time in every one**; at PLANNED the stop attached later
(S29: 2 legs after the MODIFYs), at TENDERED never (S30: 1 leg). Before
the change (`run-20260924-220400`, `run-20260925-014657`): push at +4:05,
two legs. The 01:11 regression run (135 cases) was untouched - regression
waits, 46 of 48 DD cases with two legs at push, the same six rows falling
from TENDERED / TENDER_ACCEPTED to PLANNED as on 2026-09-24. Registry
rows and payload bytes of the DD cases unchanged (byte-compared against
the 2026-09-24 and 13:45 runs, ids and dates masked).

Fix (owner: "yes do this please"): in `Send-Payloads` the single-test
settle applies to the ADD settle only when NO setup message went out;
after a setup round `timing.setupSettleSeconds` (240) stands. The round
gap and after-last-MODIFY overrides are unchanged. `tests/15` pins the
guard; config note, CLAUDE.md, CONTEXT.md, SCENARIOS.md updated.

Then (owner: "can you increase after time to 60 secs"): `timing.setupGapSeconds`
30 -> 60 - the wait between the ADDs and the second-stop setup round, and
between setup rounds. Read as that wait because it was the only one under
60 s. tests/13 pins 60; CLAUDE.md, CONTEXT.md, SCENARIOS.md say so.

**S30 single test at TENDERED, `run-20260930-035626` (owner: "i see
destination change because of 1st modify after operational status
change - check that").** Checked against the payloads and `SHPM_T`: no
destination changed. MODIFY2 (the first message after the push) is the
STOP-1 change - `LOAD_SEQ_130` 001, origin LA -> STL, destination 30500,
which is stop 1's own destination from the ADD; the message before it
(the setup stop-2 message) carried 21200 because it addressed stop 2.
Each two-stop message names the stop it is about, exactly as the owner's
exports do. The load now (read minutes later, load 23362343): leg `_1_1`
STL -> 30500, leg `_2_1` STL -> 21200, `NUM_STOP` 3, `WENL T-DRY`, 305
PLANNED - both origins changed, both destinations as sent. The harness's
own read at 04:03:37, 63 s after MODIFY3 (the single-test 60 s), caught
TMS mid-update: `NUM_STOP` 4 (leg 2 still LA, two pickups), carrier blank
(re-rating). The regression run's S30 @TENDERED (240 s after MODIFY3)
read 3 stops and `WENL` straight away. So for a DD case the 60 s after
the last MODIFY is too short to read the settled load; the fall from
TENDERED to PLANNED on an origin change is the known TMS behaviour
(2026-09-24). Note also that S30's destinations are 30500 / 21200, not
the sheet's 10275 / 10261 - the owner's own 2026-09-14 replacement on
origin-change rows (`-OriginTestDestinations`). Not changed.

Then (owner: "can u reduce time from 240 secs to 150 secs after each
modify phase in regression testing"): `timing.modifyRoundGapSeconds` and
`timing.afterLastModifySettleSeconds` 240 -> 150. `setupSettleSeconds`
stays 240 - it is the wait before the PUSH after a DD row's second-stop
message, not a MODIFY-phase wait, and shortening it is what left the
pushes with one leg earlier tonight. tests/13 pins 150 / 150 / 240.
Then (owner: "increase time after the whole regression testing is done,
make it 260 secs"): `afterLastModifySettleSeconds` 150 -> 260 - the wait
after the LAST MODIFY round before the status-after-MODIFY read; the
150 s between rounds stays. tests/13 now pins 150 / 260 / 240.

**The "Changes" cells (owner: "add new rows in result doc what changed - so
we know in non alc test case alc will change from N to Y, origin the origin
will change, pickup date and delivery will change ... commodity changes and
service id, load sequence new destinations are added with a new leg ...
double destination test cases will have two legs and each leg will have the
change ... after add stage check these and add in one column, after modify
check and add again in one cell with commas - dont add all fields for all
test cases - do the ones that change only").** Built, after committing the
day's work as `959745e`:

- Mapping, from `SHPM_T` (242 columns) read next to five known cases of
  `run-20260930-011113`: origin / destination = `FRM_SHPG_LOC_CD` /
  `TO_SHPG_LOC_CD` per leg row; pickup window = `FRM_PKUP_DTT..TO_PKUP_DTT`
  (S01 10:00 -> 09-29 10:00..09-30 10:00); delivery = `FRM_DLVY_DTT..TO_DLVY_DTT`
  (the date of `TO_DLVY_DTT` is the delivery date, the time is shifted by
  TMS: 04:00 -> 16:00, 06:00 -> 18:00); commodity = `CDTY_CD` (S08 -> REEFER,
  with `LD_LEG_T.SRVC_CD` T-REEFER and `EQMT_TYP` 1LART); weight / pieces =
  `BS_WGT` / `TOT_PCE` (S06 2400/1200/1200/2400 -> 2500/1600/1600/2900 units
  moved 40320/2880 to 43540/3110); ALC flag = `RFRC_NUM3` (S01's MODIFY set
  `NON_ALC_FLAG` N and the row reads Y; every non-alc load reads N).
  `RFRC_NUM2` = the 4th char of `STATUS_122` (S08 `DTNY` -> Y),
  `RFRC_NUM7` = `SECOND_NUM` without leading zeros, `RFRC_NUM6` = the pickup
  window as text. **Finding for the owner: the pickup window TMS holds
  follows the PULL date (`DATE_197` + `TIME_205`), not the pickup stamps at
  49/63** - S03's pull-date MODIFY moved the two pickup dates +2 and left
  `FRM_PKUP_DTT` at 09-29, while S02's date-and-time MODIFY (which moves
  `DATE_197` too) moved it to 10-01. Recorded, not judged.
- `config.loadDatabase.queries.legDetailsSql` (the whole `SHPM_T` row per
  leg, `SHPM_NUM` first) and `config.loadDatabase.changeFacts` (seven
  groups: alc, origin, dest, pickup, delivery, commodity + service, weight
  - each with the record fields that mark it and the columns that show
  it). A group is a config row, never code.
- `New-LoadDbReaders` builds a `LegDetailsReader` (kind `LegDetails`,
  same LIKE key and filter as `Legs`, rows sorted by leg);
  `Read-LoadFacts -LegDetailsReader` carries the rows; `Get-CaseChangeGroups`
  diffs a case's consecutive payload records field by field and returns
  the groups that change (a MODIFY-only case compares with the baseline
  when given); `Format-ChangeFacts` writes the cell - `alc=Y`,
  `dest=L1:30500 L2:21200`, `pickup=<from>..<to>`, `commodity=DRY service
  T-DRY`, `weight=29064..1211`, `-` for a NULL.
- `Send-Payloads` reads a case's groups from its OWN payload files (whole
  manifest, cached per case) and writes `Changes` to status-results.csv and
  status-after-modify.csv and `ChangesAfterAdd` / `ChangesAfterModify` to
  the regression CSV (before PassFail); `Publish-RunReport` shows them as
  "Changes after ADD" / "Changes after MODIFY" next to the legs columns.
  Console prints "TMS changes: ..." under each case.
- Tests: tests/15 (reader, groups, formatter, columns, both call sites),
  tests/12 (report headers). 297 + the 9 stub failures. Untested live:
  the first run with the new cells is the proof; a failed detail read
  lands in Notes like every other facts read.

Also from the 01:11 run, not changed (owner asked for the reasons only):
the two "failed" messages are S29_DD_WEIGHT@PLANNED's MODIFY2 / MODIFY3,
SKIPPED because the load was at OPEN (300) when the PLANNED check ran
(01:21:59, seven minutes after its setup message; it had `WENL T-DRY`
and both stops). Send-Payloads counts a status-skip as a failed message
and throws at the end, so in the UI the PostRun verification and the
final Publish-RunReport did not run - the only report for the run is the
01:33 interim one (ADD phase). The regression CSV and
status-after-modify.csv are complete. Owner's wish for later: count the
case as FAIL, finish PostRun and the report, exit clean.

## 2026-09-29 - the Load Sequence pair moves to `Sheet1`, runs as the normal flow; single tests wait 60 s per stage

The owner pasted a new `Load Sequence` pair into a new workbook sheet,
`Sheet1`: an ADD that already carries what S27's first MODIFY used to do
(legs reordered, 06:00 / 11:00 stamp times, `FLAG_129` 1) and ONE MODIFY
that adds destination 51245 as stop 2 (`LOAD_SEQ_130` 002, `SECOND_NUM`
00244394, `NUM_111` 039583). Two instructions, in order:

1. "for this test case alone ... first send add then change operational
   status and then send modify" - the NORMAL flow, the opposite of the
   all-setup shape S27 / S39 got on 2026-09-24. Left alone the import tool
   would have made it all-setup too (`-SetupAllOn '*LOAD*SEQUENCE*'`
   matches the name).
2. "dont create a new load sequence, replace the 40 with the 27" - the
   first cut had added it as `S40_LOAD_SEQUENCE` next to the old S27; the
   owner wants ONE Load Sequence row, and it is this one.

Built:

- `tools/Import-ScenarioSheet.ps1` has `-NormalFlowSheets` (default
  `Sheet1`, group `normal flow`): read when the workbook has the sheet,
  and its rows are ALWAYS ADD, push, then the MODIFY(s) - `-SetupWithAdd`,
  `-SetupAllOn` and `-StopAddAction` do not apply (a NOTE in the report
  says so). Dates follow the FILL IN HERE rules. **A normal-flow row whose
  `test_name` matches a row on an earlier sheet REPLACES it** - same id,
  same position in the CSV, the earlier row dropped (NOTE in the report,
  and the description ends "replaces the 'FILL IN HERE' row"). A new name
  is a new row numbered on after DESTINATIONS; a repeated name anywhere
  else is still an error. `-NormalFlowSheets @()` makes Sheet1 an
  ordinary sheet.
- The registry is regenerated: **`S27_LOAD_SEQUENCE` is now the Sheet1
  pair** - `ADD;MODIFY`, all four statuses, no `setup_actions`, row 27 as
  before. FILL IN HERE contributes 26 rows, DESTINATIONS 12, Sheet1 1:
  39 scenarios, 135 cases, 397 messages (S27 lost a message per case).
  The owner's workbook is untouched (the old FILL IN HERE row is simply
  superseded; deleting it there changes nothing).
- **Single-test waits: 60 s after each stage** (owner: "wait 60 secs in
  single tests after each stage - after all adds 60 secs and 1 stage of
  modify again wait 60 secs"). `Send-Payloads` decides "single test" from
  the manifest - exactly ONE test case, one scenario at one status, which
  is what the UI's Single test mode generates - and then
  `timing.singleTestSettleSeconds` (60, new in config.json) replaces the
  settle after the ADDs / setup round before the push, the gap between
  MODIFY rounds and the settle after the last MODIFY before the status
  read (`Get-SingleTestSettleSeconds`, applied at those three sites). Any
  run with more than one case - the matrix, or one scenario at all four
  statuses - keeps 120 / 240. Quick-Test's `-CheckAfterSeconds` default
  90 -> 60 for the same reason. The 30 s setup gap and the 5 s push gap
  are unchanged. `tests/Run-Tests.ps1` zeroes the new key like the others.
- Tests: `tests/16` pins the third group, the replacement (S27 from
  Sheet1, no S40, 26 same-destination rows, six MODIFY2 rows) and probes
  the replace rule and the switch exemption on synthetic two-sheet
  workbooks (`New-TestWorkbook -SecondSheet`); `tests/02` pins S27's
  manifest as `ADD;MODIFY` with the MODIFY in the MODIFY phase;
  `tests/13` pins 60 / the three call sites. Docs: CLAUDE.md, CONTEXT.md,
  SCENARIOS.md ("The Sheet1 sheet"), README, RUNBOOK.
- To run it on its own in the UI: Single test, tick `S27_LOAD_SEQUENCE`,
  pick the status - ADD, 60 s, push, gate, MODIFY, 60 s, status + facts.
  Headless the same shape is `Generate-Payloads.ps1 -Only
  S27_LOAD_SEQUENCE -Statuses TENDERED`, `Send-Payloads.ps1 -RunId <id>
  -MsgTypes ADD`, then `-MsgTypes MODIFY -Resume`. What it tests at
  TENDERED / TENDER_ACCEPTED is again "add a stop to a tendered load" -
  on 2026-09-22 TMS never attached one (`LegsAfterModify` 1). Read, not
  judged.
- **First live run of the new pair: `run-20260929-155041`** (the owner,
  while it was still `S40`; 4 statuses, ASB, ids 95003765-68, regression
  waits). All 4 ADDs OK, all 4 pushes verified (`HJCS DCAB-DRY`, 2 stops,
  1 leg), all 4 MODIFYs OK 15:55 UTC, status HELD on all four after the
  MODIFY. Legs after the MODIFY: **2 at PLANNED and OPEN** (`NUM_STOP` 3 -
  the second stop attached), **1 at TENDERED and TENDER_ACCEPTED**
  (`NUM_STOP` 2 - not attached). Same picture as 2026-09-22: TMS does not
  add a stop to a tendered / accepted load, whatever the ADD looked like.
  So on this row the tendered cases record "stop not attached, status
  held", and that is the expected reading, not a harness fault.

### Later on 2026-09-29 - a new PDRY Swap PDCN(DRY>>Refer) pair on Sheet1; the "goes to OPEN" question

The owner pasted a new pair for `PDRY Swap PDCN(DRY>>Refer)` into `Sheet1`
(row 3; statuses cell `.`) after seeing the case "going to open after the
last modify - it should remain in planned / tendered / tender accepted",
and set the rule: "if you find the issue, dont create new test case,
replace with old ones for all operational test cases, and let load
sequence remain same". So:

- **The Sheet1 Load Sequence row had gone** (row 2 empty when the
  workbook was saved at 15:47), which would have flipped S27 back to the
  old all-setup shape on the next import. Restored it from the test
  runner's copy of the morning's workbook
  (`harness-tests-639262739186875390`), as inline strings, after backing
  the workbook up to `out/scenarios-template.backup-20260929-before-restore.xlsx`.
  The owner chose "hold S27" over re-pasting, so this was the one way to
  keep the sheet the single source.
- **`S23_PDRY_SWAP_PDCN_DRY_REFER` is replaced in place** by the Sheet1
  pair: a single dry PDCN ADD (`111103001001001000001.280000241`), a
  MODIFY that swaps to `R` / `REEFER` with two reefer legs, a MODIFY2 that
  empties the second leg. The Sheet1 statuses cell is `.`, which on a
  fresh row means all four - the first cut did that and the owner pushed
  back at once ("i dont want pdry in open and planned but in tendered and
  tender accepted its working"), so **a replacement now keeps the replaced
  row's statuses (and description body) unless its own cells name some**:
  S23 stays TENDERED + TENDER_ACCEPTED. Generated and verified by
  `Test-Payload` (107 / 116 / 120 intended bytes). 39 scenarios, 135
  cases, 397 messages; FILL IN HERE 25, DESTINATIONS 12, Sheet1 2 (then
  24 / 12 / 3 once S22 followed, below).
- **Why the old pair "went to OPEN" - `run-20260929-134558`** (13:45 UTC,
  the regression matrix, S22 and S23 at TENDERED / TENDER_ACCEPTED, ids
  95003706/07/44/45): every message OK, all four pushes verified on
  `SSM_DONOTUSE T-SSM` (2 stops, 1 leg), MODIFY 14:22, MODIFY2 14:27;
  status after MODIFY2 **OPEN on all four**, `CarrierCode` blank,
  `ServiceCode` `P-DRY` (S22) / blank (S23). The same picture as
  2026-09-22: the commodity swap makes TMS re-rate the load, it finds no
  carrier and un-plans it. Harness side clean; TMS rating is what decides
  whether the new pair holds - only a run tells.
- **First run with the new S23 pair - `run-20260929-230612`** (the owner;
  S23 at all four statuses - before the statuses fix - and S22 at two).
  Every push verified on `SSM_DONOTUSE T-SSM`. After MODIFY2: S23 @PLANNED
  and @OPEN HELD (carrier blank, service re-rated to `P-REEFER`); S23
  @TENDERED and @TENDER_ACCEPTED went to **PLANNED**, carrier and service
  KEPT (`SSM_DONOTUSE T-SSM`) - the tender was withdrawn, the load was not
  un-planned. The old S22 pair in the same run: @TENDERED and
  @TENDER_ACCEPTED -> **OPEN**, carrier blank, `P-DRY`. So the new
  payloads change the outcome from "re-rated, no carrier, OPEN" to
  "tender withdrawn, PLANNED". Nothing in the harness changed for this
  row except the payload bytes: the difference is a single-PDCN dry ADD
  (`111103001001001000001.280000241`, baseline origin, no `TIME_205` /
  `CODE_217` / pickup-time overrides) swapped to TWO reefer legs, then
  the second emptied - versus the old two dry legs (7800010 units each)
  swapped to two reefer legs of 195 units plus a 1-unit dry leg, then
  the dry leg emptied.
- **S22 replaced by a SYNTHETIC mirror of the S23 pair** (owner: "is it
  possible to replicate this in S22 ... both tendered and tender accepted,
  just tell how and then go"). Built from the S23 Sheet1 records with the
  commodity side swapped and written to Sheet1 row 4 under the S22
  test_name (backup `out/scenarios-template.backup-20260929-before-s22-mirror.xlsx`):
  ADD = one reefer leg (`111194001001001110027.750001613`, seq 01001),
  `NUM_111` 019387, `DPNY`, R / REEFER; MODIFY = `NUM_111` 002543, `PPNN`,
  D / DRY, dry leg `111103001002001000001.280000241` (seq 01002) plus the
  reefer leg cut to 1 unit the way S23 cut its dry leg
  (`111194001001000010001.000000613`); MODIFY2 empties the reefer leg.
  Envelope bytes are S23's. Statuses inherited (TENDERED +
  TENDER_ACCEPTED). 6 payloads generated and verified. It is the ONE row
  that is not a real export - its description says SYNTHETIC - and it is
  a guess about what TMS keys on; a real reefer -> dry export pasted
  under the same name replaces it. Registry: FILL IN HERE 24,
  DESTINATIONS 12, Sheet1 3; 39 / 135 / 397 unchanged.
  **First run - `run-20260929-235943`** (owner, S22 @TENDERED and
  @TENDER_ACCEPTED): pushes verified on `SSM_DONOTUSE T-SSM`; after
  MODIFY2 both loads at **PLANNED** (not OPEN), carrier blank, service
  re-rated `P-DRY`. Same family of outcome as the S23 pair (PLANNED, not
  OPEN), though S23 kept its carrier and S22 did not. Owner: "so even this
  issue is fixed".
- **`S22_PDRY_SWAP_PDCN_REFER_DRY` (the old real pair) had the same outcome** (above) and
  still the old FILL IN HERE pair (reefer 2 legs -> dry 2 legs + a temp
  leg, MODIFY2 empties it). No new pair given yet; when one lands on
  Sheet1 under the same test_name it replaces S22 the same way.
- **The owner's S27 single test at TENDERED (`run-20260929-162901`)**:
  ADD OK, push verified (`HJCS DCAB-DRY`), MODIFY OK, status HELD at
  TENDERED, legs 1 - the single-test flow works end to end; the stop did
  not attach to the tendered load, as before.

## 2026-09-24 (afternoon) - origin / destination at TENDERED and TENDER_ACCEPTED, and PDRY, traced in the TMS load database

The owner: "origin and destination is acting weird in tendered and tender
accepted, check errors.csv - the latest report also showed this and also
pdry". Nothing in yesterday's work (the setup round, the 30 s / 240 s
timings, the load-sequence rows) touched these two notes; both were
diagnosed on 2026-09-22 as TMS behaviour and left alone, so
`run-20260924-191916` (S04, S05, S30 at all four statuses, 14:19 local,
the "latest report") reproduced them exactly. Read-only look at every load
of that run (`LD_LEG_T` + `SHPM_T`, columns beyond what `Read-LoadFacts`
records) and at the lane history:

**Origin / destination - harness side is clean.** All 32 messages MQ OK,
all 12 pushes verified, the MODIFY payloads of a scenario are
byte-identical across the four statuses apart from the shipment-id bytes
(cmp), and every MODIFY was APPLIED: `SHPM_T.FRM_SHPG_LOC_CD` = `STL` on
all four S04 loads, `TO_SHPG_LOC_CD` = `30500` on all four S05 loads,
updated 14:26 by `LOGICAPP_API`. What differs is what TMS did next:

| Case | After the MODIFY | Load row says |
|---|---|---|
| S05 destination @TENDERED | TENDERED held | re-rated 14:26:13 (`RATD_DTT`), same `WENL T-DRY`, tender RE-ISSUED (`TDRD_USR_CD = LOGICAPP_API`, 310) |
| S05 destination @TENDER_ACCEPTED | -> TENDERED | same re-rate + re-tender; the re-issued tender waits for a new accept, so 320 -> 310. Same as 2026-09-22 and 2026-09-03 |
| S04 origin @TENDERED and @TENDER_ACCEPTED | -> PLANNED | tender withdrawn, `CARR_CD` and `SRVC_CD` CLEARED, no rating at all (`RATD_DTT` null), 305; `LAST_RATD_*` still `WENL T-DRY`. On 2026-09-22 the same case fell to PLANNED but KEPT `WENL T-DRY` |
| S04 origin @PLANNED / @OPEN | held | origin changed, `WENL T-DRY` kept, never re-rated |
| S30 DD origin @TENDERED / @TENDER_ACCEPTED | -> PLANNED | re-rated 14:34 to the same `WENL T-DRY` (903 mi, both legs `STL`), tender withdrawn and NOT re-issued |

So a destination change re-tenders and an origin change un-tenders; that
is the Logic App / TMS rule, not the push (verified at 310 / 320 before
the MODIFY every time) and not the lane (`STL -> 30500` has 82 `WENL
T-DRY` loads in 180 days; the two carrier-less ones are today's S04). A
`JOBSERVER` batch touched the three S04 loads at PLANNED at 14:53:01 and
changed nothing visible. **Nothing to fix in the harness**; the report
already records carrier / service / legs after the MODIFY, and the
recommendation is to read S04 @TENDERED -> PLANNED and S05
@TENDER_ACCEPTED -> TENDERED as the expected TMS result. Worth adding to
the facts read (small change, not done): `CARR_CMTD_YN`, `SRVC_CMTD_YN`,
`RATD_DTT`, `TDRD_USR_CD` and the per-leg `FRM_SHPG_LOC_CD` /
`TO_SHPG_LOC_CD`, so "was the change applied" and "did TMS re-tender or
un-tender" are columns instead of a database session.

**PDRY - the 2026-09-14 / 09-22 statement "no payload names a service" was
WRONG.** Record bytes 216-220 are the equipment type and land verbatim in
`LD_LEG_T.EQMT_TYP` (`1FCDT`, `1BVDP`, `1BVRP`, `1LADT`); bytes 221-230 are
the SERVICE CODE (`T-DRY`, `P-DRY`, `P-REEFER`). The fieldmap's
`CODE_217` + `COMMODITY_CODE` + `SHIP_MODE_2` + `COMMODITY_TEXT` are slices
of those two tokens (`DRYDRAFT` at 223 is the tail of `T-DRYDRAFT`) - the
offsets are right, the names are not; left as they are because tests and
scenarios use them. Our S17 / S19 ADDs carry `1BVDPP-DRY` exactly as
`payloads/raw PDRY_01_ADD_45674723` does. Lane `BLDV -> 21200`, 120 days:

- 2026-08-04 .. 08-21 (owner's manual tests, ids 3104xxxx / 4567xxxx /
  5104xxxx): every `1BVDP` + `P-DRY` ADD was created `SCDS P-DRY`
  **COMMITTED** (`CARR_CMTD_YN = SRVC_CMTD_YN = T`, 23 of 37 never even
  rated) - that is the P-DRY the owner remembers; the owner's own export
  45674723 is one of them (load 23346888). Every `1BVRP` + `P-REEFER` ADD
  (the "delete dry legs, comm = REFER" shape) got `SSM_DONOTUSE T-SSM`,
  tariff 33363 `FLAT $9999999` = TMS's no-rate fallback. One exception in
  the whole period (45674721, 08-10 13:47, `1BVDP` -> SSM).
- 2026-09-06 onward: EVERY P-mode ADD on the lane is ours (prefix 9500)
  and every one - `1BVDP` included - gets the fallback, uncommitted, and
  is rated 12 s after creation. `SCDS P-DRY` (tariff 34546 `SCDS P-DRY
  NY23100 IL21200`) appears only when a MODIFY makes TMS re-rate (S22,
  S24 and friends). Nobody else has sent a P-mode ADD since 08-21, so the
  data cannot separate "the Logic App stopped committing the named service
  after 08-21" from "something in our bytes"; the only bytes that differ
  from the owner's exports are the ids, `SECOND_NUM` / `NUM_111` (sheet
  values) and the dates (ours pick up TODAY, the owner's picked up 3 days
  or a month ahead - though the Aug `1BVRP` fallbacks had +3 days too, so
  dates alone do not explain the Aug split).

Cheapest next step, not done (it sends a message): ONE S17 ADD with the
pickup pair at TODAY+3 (Quick-Test or a one-row generate with the dates
overridden) and read `CARR_CMTD_YN` / `SRVC_CD` after the settle. If it
commits `SCDS P-DRY`, the date policy is the difference and a P-mode date
policy is a config line; if it still falls back, the finding goes to the
Logic App team with load ids 23346888 (Aug, committed) and 23361382 (ours,
fallback) as the pair to compare. CLAUDE.md and CONTEXT.md corrected.

**Later the same afternoon - the owner's own origin test holds TENDERED;
ours does not; TMS's audit trail says why they differ.** The owner
("I am doing the origin and destination change in tendered and tender
accepted and its not changing operational status using my payloads")
pasted the ADD they used into `errors.csv` (shipment 45471173; the MODIFY
cell and the destination row were still empty). Byte compare against our
S04 MODIFY of `run-20260924-191916`: identical apart from the shipment id,
the destination (41202 vs our 30500), the dates (June 2026, i.e. PAST, vs
our TODAY / TODAY+7) and the envelope Action. **TMS keeps an audit trail
we had not used: `AUDT_LD_LEG_T` / `AUDT_SHPM_T` joined to `AUDT_CTL_T`
on `AUDT_CTL_ID` (`AUDT_CNFG_CD` = event, `AUDT_RPTD_DTT` = when,
`AUDT_USR_CD` = who, `AUDT_SEC_DESC` = how TMS classified it, plus the
load's carrier / status / first stop AT that event).** Read-only, it
gives:

| Load | Events (local time) |
|---|---|
| owner 45471173 (load 23361726) | 14:44:50 ADD **origin STL** -> 41202, PLANCOMPLETE `WENL T-DRY`; 14:45:32 **TENDFRST by `API_TEST2`** (tendered in the TMS UI); 14:48:19 MODIFY **STL -> FCL**: `LOAD_IMSHCHG` "**Modified Load**", TENDCNCL, 14:48:21 **TENDOTHER** -> TENDERED again |
| ours S04 @TENDERED 95003333 (load 23361591) | 14:20:08 ADD FCL -> 30500, PLANCOMPLETE `WENL T-DRY`; 14:24:52 TENDFRST by `LOGICAPP_API` (our API push); 14:26:02 MODIFY **FCL -> STL**: `LOAD_IMSHCHG` "**Suspended**", TENDCNCL, no re-tender, carrier cleared -> PLANNED |
| ours S05 @TENDER_ACCEPTED 95003337 | ADD FCL -> 21200; TENDFRST, TENDACC; MODIFY dest -> 30500: `LOAD_IMSHCHG` "Modified Load", TENDCNCL, TENDOTHER -> TENDERED. Same shape as the owner's |

So the harness applied its change exactly as the owner's was applied (the
shipment audit shows `from=STL` written at 14:26:02 on ours and `from=FCL`
at 14:48:19 on theirs). The difference is TMS's verdict on the change:
**"Suspended"** (load infeasible after the change, tender withdrawn, not
re-tendered) versus **"Modified Load"** (re-tendered). The two tests are
not the same test: the sheet's Origin row (and S04) goes **FCL -> STL**
on a load picking up TODAY; the owner's manual test went **STL -> FCL**
to 41202 on June dates, tendered in the UI. Three candidate causes,
none proven: (1) the direction / the new origin STL under equipment
`1FCDT` (the `FC` byte at 217 does not follow the origin - real traffic
proves that - so after FCL -> STL the load says STL with FCL equipment);
(2) our dates - pickup TODAY 10:00 was already inside its window at
14:26, and TMS may refuse to re-plan a load whose pickup has started,
while wholly past dates are not checked; (3) UI tender vs API tender.
The 2026-09-14 remark "this origin and destination combo causes issues,
keep some other destination" was the same symptom before the 21200 ->
30500 remap; the remap did not change it. To settle it, three
single-shipment sends, each read back through the audit trail: (a) the
owner's exact pair (ADD STL -> 41202, MODIFY FCL, June dates, API tender)
- if it holds TENDERED, the API tender is cleared; (b) FCL -> STL with
the pickup pair at TODAY+3 - if it holds, the date policy is the cause
and a policy line fixes S04 / S30; (c) FCL -> STL, TODAY dates, tendered
by the owner in the UI - isolates (3).

**Sent (owner: "choose the origin and destination change I used but keep
the dates the same") - `run-20260924-210757`**, a one-off registry
(scratchpad CSV via `-ScenarioCsv`, `scenarios.csv` untouched): row
`X_OWNER_ORIGIN` = the owner's pair with the harness's dates (ADD origin
STL -> 41202, MODIFY origin FCL) plus the unchanged `S05_DESTINATION`, at
TENDERED and TENDER_ACCEPTED, ids 95003339-95003342, API tender as
always. PreFlight, `Test-Payload` (the generated ADD is the owner's ADD
byte for byte apart from id and dates) and PostRun passed; report
`reports/report-run-20260924-210757-20260924-212506.xlsx`. **Result: the
harness reproduces the owner's outcome exactly.** Both `X_OWNER_ORIGIN`
loads: `LOAD_IMSHCHG` "Modified Load", TENDCNCL, TENDOTHER 3-5 s later;
@TENDERED held TENDERED, @TENDER_ACCEPTED went back to TENDERED (the
re-issued tender awaits a new accept - the owner's own test was at
TENDERED only). S05 identical. So candidates (2) dates and (3) UI-vs-API
tender are CLEARED; what remains is (1) the change itself: **FCL -> STL
(S04, to 30500 or 21200) is what TMS suspends; STL -> FCL to 41202 it
re-tenders.** S30's LA -> STL is the same family (re-planned, not
re-tendered, PLANNED). The sheet's Origin row is FCL -> STL, so the
registry tests the direction TMS suspends; the owner's manual test is
the other direction. Decision for the owner: paste the STL -> FCL pair
(ADD and MODIFY cells) into the `FILL IN HERE` Origin row - and the DD
ORIGIN row if the same is wanted there - and regenerate with the import
tool; `-OriginTestDestinations` leaves 41202 alone.

**Done (owner: "can make the changes too").** The `FILL IN HERE` Origin
row (row 5) of `scenarios-template.xlsx` now carries the owner's pair:
ADD = the payload from errors.csv verbatim minus the XML prolog (shipment
45471173, STL -> 41202, June dates), MODIFY = the same record with Action
`MODIFY` and origin `FCL` (the owner's MODIFY cell was never pasted; this
is what TMS recorded their change as, and what `run-20260924-210757`
sent). Patched by appending two shared strings and re-pointing only that
row's D5 / E5 cells - the old ADD string is shared by six rows, so it
was not edited. Backup `scenarios-template.bak-20260924-163607.xlsx`.
`tools/Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv
-Force` regenerated the registry: only the `S04_ORIGIN` row changed
(`fields` gains `ORIGIN_1=STL;ORIGIN_2=STL;DESTINATION=41202`,
`modify_fields` = `ORIGIN_1=FCL;ORIGIN_2=FCL`; dates still the policy).
Suite: 295 passed + the 9 known `.sh` stub failures. SCENARIOS.md row 4
updated. `S30_DD_ORIGIN` (LA -> STL, DESTINATIONS sheet) was NOT changed
- the owner has not said what the DD origin test should become; at
TENDERED / TENDER_ACCEPTED it will keep landing on PLANNED (re-planned,
not re-tendered) until it is.

**Evening - "the destination in tender accepted is still going to
tendered, try different combinations of origin / destination and use
one that works".** Answered from the audit trail before spending
shipments, every `LOGICAPP_API` load since 2026-08-01: a stop-location
change (first or last stop) on a load whose tender was ACCEPTED ->
**89 loads, tender cancelled on all 89** (re-tendered to 310 or dropped
to 305 / 300 / 355; 14 are back at 320 only because they were
re-accepted later). The 7 "tender kept at 320/335 with a different last
stop" loads are the owner's two-stop reefer shape (FCL -> 52400 then a
second ADD for 21200) where the stop was added BEFORE the tender and the
post-accept change was reference-only (`TENDUPD` "Load Tender Updated").
Changes that touch no stop (dates, weight, commodity, references) keep
the accepted tender 478 times out of 485. So TMS's rule is by change
type, not by lane: **origin or destination change after accept =
tender cancelled and re-issued = TENDERED**; our origin pair did the
same at TENDER_ACCEPTED in `run-20260924-210757` (the owner's manual
test was at TENDERED only). No combination to find; not sent. Options
for the owner: (a) record "TENDER_ACCEPTED -> TENDERED, re-tendered
(`TENDOTHER`)" as the expected result of S04 / S05 at TENDER_ACCEPTED
(the loader's `expected_status` column exists for exactly this); (b) a
harness option to re-accept the re-issued tender after a stop-change
MODIFY, so the case ends at 320 - that tests "re-accept after change",
a different case. **Also this evening: Quick-Test `-CheckAfterSeconds`
240 -> 90** (owner: "for single test keep the wait time around max 90
secs"); regression waits unchanged at 240; tests/13, CLAUDE.md and
CONTEXT.md updated.

**Evening - "DD ORIGIN in OPEN is still not working" - the audit trail
shows WHERE the stop-2 MODIFY goes missing.** `run-20260924-191916`, S30
at three statuses, per-leg events from `AUDT_SHPM_T`:

| Status | MODIFY2 (stop 1 -> STL, sent 14:29) | MODIFY3 (stop 2 -> STL, sent 14:33) |
|---|---|---|
| PLANNED (95003329) | leg `_1_1` "Updated" 14:30:12, `FRM=STL` | leg `_2_1` "Updated" 14:34:15, `FRM=STL`; load `LOAD_IMSHCHG` 14:34:15, stops 4 -> 3 |
| TENDERED (95003335) | leg `_1_1` "Updated" 14:30:12 | leg `_2_1` "Updated" 14:34:24; load event 14:34:24 |
| OPEN (95003332) | leg `_1_1` "Updated" TWICE at 14:30:11 | **nothing** - no leg event, no load event, not even a reference-number event, at 14:34 or ever; `_2_1` still `LA`, stops stay 4 |

Same bytes at all three statuses apart from the shipment id (`cmp`), sent
OK on MQ (`runlog.csv` 14:33:49-52). A change TMS refuses still leaves
`LOAD_IMSHCHG` "Suspended" (S04 this morning) - here TMS saw nothing, so
the seq-002 MODIFY on an OPEN load is dropped BEFORE TMS, i.e. in the
Logic App / ASB route. `COMM_DTL_ERR` and `TMS_COMM_DTL_ERR` (PCS side)
have no rows in the last two days, so it is not logged there either.
**It is specific to the ORIGIN change, not to seq-002 MODIFYs at OPEN in
general**: counting "Updated" events per leg over every DD case of
`run-20260924-053913`, leg `_2_1` received its stop-2 MODIFYs at OPEN on
S28, S29, S31, S32, S33, S34, S35, S36, S37 and S38 exactly as at PLANNED
and TENDERED (same counts, same minutes); only S30's leg `_2_1` has zero
at OPEN (still `LA`, last touched at creation 00:43) while its leg `_1_1`
was updated twice by MODIFY2. So: on an OPEN load whose stop-1 origin
has just moved to STL (the load then shows 4 stops: LA and STL pickups),
the message that moves stop 2's origin to STL leaves no trace; on a
PLANNED or TENDERED load it applies and the stops collapse 4 -> 3. Same
on the owner's `run-20260924-061520` (S95003272). **Nothing the harness
can change**: the message is right (it is the one that works at PLANNED
and TENDERED). Hand the Logic App / TMS team: shipment 95003332, load
23361689, MQ msgid `...04bdc92a` at 19:33:49Z, "MODIFY with load
sequence 002 changing the origin of stop 2 on a load at Open (300)
leaves no trace in TMS; the same message at Planned (305) updates leg
_2_1; other stop-2 changes at Open (dates, weight, commodity) apply".

**Later that night - "destination is fine, can you correct the origin
one" -> the ORDER of the two origin MODIFYs is the fix.**
`run-20260925-011710` (ids 95003348-95003353, PLANNED and OPEN, report
`reports/report-run-20260925-011710-20260925-013627.xlsx`), three rows
from a scratch registry: the shipped S30 (stop-1 origin -> STL, then
stop-2 origin -> STL), `X_DD_ORIGIN_STOP2_FIRST` (the same two messages
in the other order) and `X_DD_ORIGIN_STOP2_ONLY` (stop 2 alone). Legs
read from `SHPM_T` after the 240 s settle:

| Variant | PLANNED | OPEN |
|---|---|---|
| shipped S30: stop 1 then stop 2 | STL / STL, 3 stops | STL / **LA**, 4 stops (4th time) |
| stop 2 first, then stop 1 | STL / STL, 3 stops | **STL / STL, 3 stops** |
| stop 2 only | LA / STL, 4 stops | LA / STL, 4 stops |

So on an OPEN load the Logic App / TMS drops the stop-2 origin change
only when stop 1's origin has ALREADY moved (the load then has two
pickups); sent first, it applies. Fix on our side: swap the DD ORIGIN
row's `modify2_payload` and `modify3_payload` cells in the `DESTINATIONS`
sheet (the stop-2 record with STL becomes MODIFY2, the stop-1 record with
STL becomes MODIFY3 - their own dates travel with them under
`-SheetDateOffsets`, and `-OriginTestDestinations` still maps 10275 /
10261 to 30500 / 21200), then regenerate. Patched copy built and dry-run
(only the S30 row changes); installing it needs the workbook closed -
Excel held it (`~$scenarios-template.xlsx`) when this was written. What
S30 then tests at every status is "origin change on both stops, stop 2
first"; the old order stays reproducible from the scratch CSV in this
entry if the Logic App team wants it.

Worth building regardless: `Read-LoadFacts` reading the audit trail
(events after the push, `AUDT_SEC_DESC`) into Notes, so "Suspended" is a
column instead of a database session. **DD origin at OPEN, one leg**:
unchanged from this morning's note - TMS applies the stop-1 origin and
drops the stop-2 one on an OPEN load (PLANNED / TENDERED update both);
the audit trail of an OPEN DD load is the next thing to read.

## 2026-09-24 - the setup round is ON for the DD rows (owner: "send adds, then send modify for the DD test cases, then go for status push")

The owner read the 2026-09-22 table (second leg at PLANNED / OPEN on every
DD case, never at TENDERED / TENDER_ACCEPTED unless the load fell out of
the tender) and asked for the second stop to go out BEFORE the push, for
the DD rows and the load-sequence rows at all four statuses. Done:

- `scenarios.csv` regenerated with `tools/Import-ScenarioSheet.ps1
  -SetupWithAdd` (the workbook was open in Excel, so from a byte-identical
  copy via `-SheetPath`): the 12 `DESTINATIONS` rows S28-S39 now carry
  `setup_actions=MODIFY` (manifest `Phase=SETUP`, Action still MODIFY, no
  `stop_add_actions`). `S27_LOAD_SEQUENCE` is unchanged BY DESIGN: it is a
  `FILL IN HERE` row whose second destination is its LAST message
  (MODIFY2), and the loader requires a test MODIFY after the setup, so
  there is nothing to move. Its TENDERED / TENDER_ACCEPTED cases will keep
  `LegsAfterModify` 1 (TMS's rule), which is the expected result there.
  Making S27's whole chain pre-push would need the loader rule relaxed
  (a case with no MODIFY phase) - not done, ask the owner if wanted.
- `tests/16` derives the registry with `-SetupWithAdd`; tests 02 and 14
  (x2) that pinned "no setup in the shipped registry" now pin the new
  shape (setups only on DD rows, always the first MODIFY, ride
  `-MsgTypes ADD`, announced as their own round, excluded from the MODIFY
  phase). Suite: 295 passed + the 9 `.sh` stub failures.
- `-Only "S27,S28"` under `powershell -File` arrived as ONE string in
  `Generate-Payloads` and `Send-Payloads` (the same bug `-MsgTypes` had on
  2026-09-07); both now split on commas.
- Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md, README.md, RUNBOOK-AVD.md and
  the import tool's examples all carry the switch now.
- **`timing.setupGapSeconds` = 30** (owner, same night: "send adds, then
  send modify after 30 secs, then push operational status, then the rest
  of the modifies the way you were sending before"): the wait between the
  ADDs and the setup round is now its own setting (`Get-SetupGapSeconds`
  in Send-Payloads; absent = the settle wait). The wait after the setup
  round before any push is still `batchSettleSeconds` (120), and the
  MODIFY rounds after the push are unchanged. `run-20260924-053913` ran
  BEFORE this change, with 120 s before the setups; the next run is the
  first at 30 s - if its DD loads drop to OPEN the way the 0 s / Action
  ADD shape did on 2026-09-15, that is the number to raise.

- **Later the same night - the load-sequence rows send EVERY MODIFY
  before the push** (owner: "for dd_load sequence we need to send all
  modify before operational status changes ... send all add, then modify,
  wait again, then the 2 modify"). Built: `-SetupAllOn` on the import tool
  (default `*LOAD*SEQUENCE*`, with `-SetupWithAdd`) puts every MODIFY of
  S27 / S39 in `setup_actions` (`MODIFY;MODIFY2`); the loader no longer
  insists on a test MODIFY after the setup; `Send-Payloads` sends the
  setups IN ROUNDS BY KIND (all setup MODIFY, `setupGapSeconds`, all setup
  MODIFY2, then the 120 s settle and the pushes) and treats a MODIFY phase
  with nothing to send as a notice (a run of only S27 / S39 has none).
  Fixture row `X_SETUP_ALL`; tests 02, 10, 14, 15, 16 updated. S27 / S39
  at TENDERED / TENDER_ACCEPTED then test "push a load that already has
  all its stops" - the run below says whether the legs hold.
- **Four minutes after any MODIFY** (owner, later still: "you gotta wait
  4 mins after in single test after u send modify and in regression
  testing wait for 4 mins"): `timing.modifyRoundGapSeconds` 120 -> 240,
  `afterLastModifySettleSeconds` 600 -> 240, new `setupSettleSeconds` 240
  (the wait after the setup round before the pushes - a setup message is
  a MODIFY on the wire; absent = the batch settle), and Quick-Test's
  `-CheckAfterSeconds` default 20 -> 240. The 30 s setup gap (ADDs -> first
  setup round, and between setup rounds) is as the owner set it earlier
  tonight and stays. tests/13 pins the four values.
- **S30_DD_ORIGIN at OPEN, "only one leg was updated"** (owner) - read
  from `SHPM_T` on `run-20260924-053913`: at OPEN (S95003222) leg `_1_1`
  has `FRM_SHPG_LOC_CD = STL` (updated 00:55) but leg `_2_1` still `LA`
  (last updated 00:44, when it was created) - the stop-2 origin MODIFY3
  (`ORIGIN_1/2 = STL`, `LOAD_SEQ_130 = 002`, sent OK, byte-identical to the
  one that worked) was not applied, hence `NUM_STOP` 4 (two pickups). At
  PLANNED (S95003209) and TENDERED (S95003235) BOTH legs read `STL`
  (updated 00:58). So it is TMS refusing / dropping the second-stop origin
  change on an OPEN load, not the payload. Same picture on the owner's
  own `run-20260924-061520` (S95003272). Not fixed - TMS side; the
  per-leg read (`FRM_SHPG_LOC_CD` / `TO_SHPG_LOC_CD` per `SHPM_T` row) is
  the "stop-level read" that was missing and could be added to the facts.

**`run-20260924-053913`** - 13 rows x 4 statuses, 52 cases, 216 messages
(52 ADD, 48 SETUP, 4 MODIFY, 52 MODIFY2, 44 MODIFY3, 8 MODIFY4, 8 MODIFY5),
ASB queue, ids 95003206-95003257, PreFlight and `Test-Payload` passed,
started 05:39 UTC headless with `-MsgTypes ADD` only: ADDs, 120 s, the 48
setup messages, 120 s, 52 pushes, status + legs read per case. **The
owner asked for ONLY the first MODIFY (the second stop) and the push - no
MODIFY2..MODIFY5 in this run**; they stay unsent and can follow later with
`Send-Payloads -RunId run-20260924-053913 -MsgTypes
MODIFY,MODIFY2,MODIFY3,MODIFY4,MODIFY5 -Resume`. Then PostRun + report.
(The owner then asked for the rest of the MODIFYs after all - sent with
that exact command, 116 messages in 5 rounds, 0 failed; PostRun passed;
report `reports/report-run-20260924-053913-20260924-061343.xlsx`.)

**Result - the setup round does what it was meant to.** After the ADD +
setup round, **all 52 pushes verified** and every DD case had **2 legs at
all four statuses** (S39 3 after its stop-3 MODIFY; S27 1 at TENDERED /
TENDER_ACCEPTED as expected - its stop comes after the push). After all
the MODIFYs, still 2 legs on every DD case at every status. Status held:
PLANNED 13/13, OPEN 13/13, TENDERED 7/13, TENDER_ACCEPTED 7/13. The six
per tendered status that did not hold fell to **PLANNED** (not OPEN as
on 2026-09-22): S30 (origin / destination change, carrier kept `WENL
T-DRY`) and the commodity swap / delete rows S33, S34, S35, S36, S38
(carrier NULL, re-rated `T-DRY` / `T-REEFER`) - TMS re-rating and
un-tendering a load whose commodity or stops changed, recorded in the
facts columns, not a harness fault. S28, S29, S31, S32, S37, S39 held
TENDERED and TENDER_ACCEPTED with both legs. Remaining question for the
owner: is "the second leg was not updated" (OPEN) still seen with these
payloads, and on which field - a stop-level read is still not built.

## 2026-09-22 - the owner's errors.csv from run-20260922-130256, traced to the TMS load database

The owner exported the Results sheet of `run-20260922-130256` (135 cases,
401 messages, ASB queue) to `errors.csv` with a note per case, and asked
for the TENDERED notes to be read as TENDER_ACCEPTED notes too ("same
issues in both"). First the harness side, from the run's own artifacts:
**all 401 messages went out MQ OK** (134 ADD, 135 MODIFY, 72 MODIFY2, 44
MODIFY3, 8 MODIFY4, 8 MODIFY5; rounds 14:17 / 14:22 / 14:25 / 14:28 /
14:30 UTC, status read at 14:40) and **all 134 pushes verified**. So "some
modify was not sent" is ruled out by `runlog.csv`. Then the TMS load
database, read-only, for every load of the run (the table is
`out/run-20260922-130256/tms-load-facts.csv`; the after-MODIFY facts are
also merged into `results/20260922-080812.csv`, PassFail untouched, the
file as it was is `...csv.bak-before-facts`):

| Owner's note | Cases | What the database says |
|---|---|---|
| "the second leg was not created" (TENDERED; and TENDER_ACCEPTED per the owner) | S27-S33, S37, S39 | a second destination is a second `SHPM_T` row `S<id>_2_1`. **Absent on every one of these** (1 leg, `NUM_STOP` 2). At PLANNED and OPEN the same message created it on every DD case (2 legs, `NUM_STOP` 3; S39 3 legs). TMS does not attach a stop to a tendered / accepted load. |
| "going to open, should remain in planned" (TENDERED + TENDER_ACCEPTED) | S22, S23, S34, S35, S36, S38 | every one has **`CARR_CD` NULL** and a re-rated `SRVC_CD` (S22 `P-DRY`, S23 blank, S34/S36/S38 `T-DRY`, S35 `T-REEFER`; `LAST_RATD_*` still the tendered carrier/service). The commodity / leg swap made TMS re-rate the load, find no carrier, and un-plan it -> OPEN. The non-PDRY swaps that found a carrier on re-rating (S13, S15, S33: `NAFL T-REEFER` / `WENL T-DRY`) fell to PLANNED instead. And once OPEN, the second leg DID attach on S34/S35/S36/S38 (2 legs) - consistent with the row above. |
| "the second leg was not updated" (OPEN) | S28-S38 | the `_2_1` row exists on every one (2 legs); whether MODIFY3's change to it applied is not readable from `SHPM_T` / `LD_LEG_T` columns the harness knows. Every MODIFY3 was sent OK, 3.5 min after MODIFY2. Open: needs the owner to say which field they checked, or a stop-level table. |
| "the service id is T-ssm, it should be P-DRY" (S17-S20 TENDERED; and TENDER_ACCEPTED) | S17-S20, S25 | `SRVC_CD` = **`T-SSM`**, `CARR_CD` = **`SSM_DONOTUSE`** on all nine PDRY loads still at their status, and `LAST_RATD_SRVC_CD = T-SSM` on S21/S22/S23 too - so TMS rated EVERY P-mode ADD to `SSM_DONOTUSE / T-SSM` at creation. `P-DRY` / `P-REEFER` appear only after a commodity MODIFY re-rated the load (S21 `P-REEFER`, S22 `P-DRY`, both carrier NULL; S24 `SCDS P-DRY`, PLANNED). The service is TMS's rating: the record carries `PPNN` / `P` / `PP` exactly as the owner's export did (2026-09-14 byte compare), no payload names a service or carrier, and the real P-mode ADDs in `payloads/raw` carry the pull date on the pickup day as ours do (checked 2026-09-22, so the one candidate byte difference is gone). **For the owner / TMS side: why does rating put a P-mode `BLDV -> 21200` / `-> 93600` ADD on `SSM_DONOTUSE`?** The harness tender-accepts against whatever carrier the load has (S17-S20 @TENDER_ACCEPTED accepted for `SSM_DONOTUSE`). |
| "operational status change was not done properly" (S05 @TENDER_ACCEPTED -> TENDERED) | S05, S30 | the push was verified at 320 (`status-results.csv`, 2.6 s); the destination-change MODIFY took the load back to 310 with `WENL T-DRY` intact - the same fall-back as `S04@TENDER_ACCEPTED` on 2026-09-03. TMS re-tenders on a destination change; the push was fine. |
| S26 no shipment id in the export | S26 | the Results sheet put a MODIFY-only case's id in `Modify Shipment Id`, which the export dropped. Fixed: it is in `Shipment Id`. And `S95002508_1_1` EXISTS in `SHPM_T` with no load - the never-added MODIFY created a shipment leg and no load, which is the outcome the owner wanted to see; the report will say `NOT FOUND` (no load) with `Legs` 1. |

Built, all tested (294 passed, the 9 known `.sh` stub failures only) and
the reads proven live against `ABIQATM`:

- **What TMS made of the load is now recorded per case**, after the push
  and again after the MODIFYs: `loadDatabase.queries.loadFactsSql`
  (`CARR_CD`, `SRVC_CD`, `NUM_STOP` by load id) and `legsSql` +
  `legsKeyFormat` (`SHPM_T` rows `S<id>_%`, kept when shaped
  `S<id>_n_m`). `New-LoadDbReaders` gains `FactsReader` / `LegsReader`;
  `Read-LoadFacts` never throws (a failed read lands in Notes).
  `status-results.csv` and `status-after-modify.csv` gain `CarrierCode,
  ServiceCode, Stops, Legs`; the regression CSV gains `CarrierAfterAdd,
  ServiceAfterAdd, LegsAfterAdd` and `CarrierAfterModify,
  ServiceAfterModify, LegsAfterModify` (PassFail and Notes still last);
  the Results sheet gains `Carrier / Service after ADD`, `Legs after
  ADD`, `Carrier / Service after MODIFY`, `Legs after MODIFY`. ~170 ms a
  case on the run's DbQuery server.
- **The setup round moved to after the ADD settle wait** (ADDs, wait,
  setups, wait, pushes) instead of each setup riding right behind its
  ADD - the back-to-back shape is what dropped the loads to OPEN on
  2026-09-15, and a second-stop MODIFY to a load already at PLANNED is
  proven to attach (every DD case at PLANNED this run). **The registry
  is unchanged** (no setup rows - CLAUDE.md rule); the owner flips it
  with `tools/Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath
  scenarios.csv -Force` if the second leg is to exist before the push to
  TENDERED / TENDER_ACCEPTED. What that changes: the stop-2 message is no
  longer "a MODIFY at status X", it is setup; the date policy moves to
  the first test MODIFY (as on 2026-09-14).
- Results sheet: a MODIFY-only case's id is in `Shipment Id`.
- Tests: 12 (columns, MODIFY-only id), 14 (setup round order), 15
  (settings, both readers, `Read-LoadFacts`, columns, send-flow text).

**Same evening, `run-20260922-171010` (first run with the facts columns):
7 pushes failed, all PDRY rows at TENDER_ACCEPTED** (S17, S19, S21-S25:
"did not reach TENDERED within 120s, last seen PLANNED"). What the
columns say: at push time those seven loads carried `SSM_DONOTUSE` with
service already **`T-DRY` / `T-REEFER`** (not `T-SSM`), their
`processTender` answered 200 after 6-8 s (2 s on the ones that worked)
and the status stayed 305; read again afterwards they are `WENL T-DRY` /
`NAFL T-REEFER`, PLANNED, `SRVC_CMTD_YN = T`. The same nine rows at
TENDERED, pushed 5-15 minutes earlier, tendered fine on `T-SSM`, and so
did S18/S20 (RDRY) at TENDER_ACCEPTED; the previous run's identical
TENDER_ACCEPTED cases went straight to 320 on `SSM_DONOTUSE T-SSM`. So
TMS re-rated these PLANNED P-mode loads (dry / reefer `BLDV -> 21200`)
away from `SSM_DONOTUSE` between the ADD (17:12) and the tender
(17:28-17:42), and a tender that lands during that re-plan does nothing.
Not a harness fault, and not the 2026-09-07 auto-accept. Remedy: the
ladder is idempotent, so `.\Send-Payloads.ps1 -RunId run-20260922-171010
-MsgTypes ADD -Resume` re-pushes exactly the seven (no ADD is re-sent,
PreFlight is on file); the UI's MODIFY phase then reads the new outcome.
Candidate hardening, not done: when a tender times out at PLANNED and
the carrier / service changed while we waited, retry the tender once and
say so in Notes.

**Same evening, second look at the DD payloads (owner: "still not working
... the payloads maybe created are wrong - check the payloads I have given
you, they are working for planned but not for other status").** A byte
compare of the sheet's DD cells against the payloads sent at TENDERED
(S28, S39 of `run-20260922-171010`) found the record identical apart from
the shipment id and the DATES - and the dates are the finding. In every
one of the 12 DESTINATIONS rows the second-stop message (`10261`, seq
002) delivers **one day after** the first stop's date while the stop-1
messages keep the ADD's dates; S39's third stop delivers five days later;
`payloads/raw add_2_destination_02` (real traffic) has stop 2 a day after
stop 1 too. The import tool had been dropping those moves as "exports from
different days" (2026-09-07 note), so every stop the harness sent carried
the same TODAY+7 delivery. Done:

- `tools/Import-ScenarioSheet.ps1 -SheetDateOffsets` (default
  `DESTINATIONS`): each MODIFY's four dates = the ADD's policy dates + that
  message's day offset from the sheet, emitted where the offset changes
  from the message before (specs stack): stop 2 `{{TODAY+8}}`, back on
  stop 1 `{{TODAY+7}}`, S39 stop 3 `{{TODAY+12}}`. The pull /
  date-and-time policy now lands on the message(s) where the SHEET moves
  the pickup pair - on S31 / S32 that is MODIFY2 (stop-1 change) and
  MODIFY3 (stop-2 change), not the first MODIFY, which closes the
  2026-09-07 open question. Delivery-before-pickup is checked per message.
  `FILL IN HERE` unchanged.
- `scenarios.csv` regenerated (12 DD rows changed); `tests/16` pins the
  offsets, the policy placement and the `FILL IN HERE` behaviour; a
  generated S28 / S32 / S39 at TENDERED passes `Test-Payload`.

This is the one difference between the owner's payloads and the harness's
that was left, so the next full run answers whether the +1 delivery is what
lets TMS attach the second stop to a tendered load. If `LegsAfterModify`
is still 1 at TENDERED with these payloads, the payloads are no longer the
suspect and the setup round (`-SetupWithAdd`) is the remaining lever.

**`run-20260922-193527` (70 cases, the DD rows at all four statuses, with
the +1 delivery on stop 2 - confirmed in the sent payloads) answered it:
the dates were not the reason.** `LegsAfterModify` per DD case: PLANNED
2 legs on all 12 (S39 3), OPEN 2 on all 12, TENDERED and TENDER_ACCEPTED
**1 leg on 8 of 12** - the same eight as before (S28-S33, S37, S39) - and
2 only on the four that fell to OPEN (S34, S35, S36, S38). S27 the same
(2 legs at PLANNED / OPEN, 1 at TENDERED / TENDER_ACCEPTED). So the
payloads are byte-identical to the sheet apart from ids and policy dates
AND still no stop attaches to a tendered load. Remaining lever: the setup
round (`-SetupWithAdd`), i.e. second stop before the push. The run's one
push failure (S35 @PLANNED: the ADD itself landed at OPEN, `SSM_DONOTUSE
T-SSM`, no carrier found) is TMS planning; the harness skipped its five
MODIFYs and reported them as failed, as designed.

Owner decisions pending: (1) switch the setup round on for the DD rows
(`-SetupWithAdd`) or keep "second stop as a MODIFY at status X" and read
`LegsAfterModify` = 1 as the expected TMS behaviour; (2) the `T-SSM` /
`SSM_DONOTUSE` rating of P-mode ADDs is a TMS / rating question - the
harness bytes match the real PDRY exports; (3) which field "second leg
not updated" was checked on, so a stop-level read can be added.

## 2026-09-15 - the MODIFY phase goes out in rounds (owner: "all 1st modify, then all 2nd modify, and so on")

TMS can take up to ten minutes over a MODIFY, so a case's MODIFY2 must not
follow its MODIFY straight away. `Send-Payloads` now sends the MODIFY phase
in rounds: every case's MODIFY (manifest order), then
`timing.modifyRoundGapSeconds` (**120**, new), then every MODIFY2, the gap,
every MODIFY3 ... up to MODIFY5. With the whole matrix in each round a
case's messages are already minutes apart before the gap; raise the gap to
600 if MODIFY2 still lands before MODIFY has applied. Nothing else in the
phase changed: the same gate (cases whose push failed are skipped), the
same "closed on its last message" rule, the same settle wait and one status
read per case afterwards. `tests/14` proves the order from a dry run of the
shipped registry; `tests/Run-Tests.ps1` zeroes the gap like the settle waits.

**Same day, "after the last modify is sent you might have to wait for some
more time":** the wait between the last round and the status-after-MODIFY
read is now `timing.afterLastModifySettleSeconds` (**600**), no longer the
120 s batch settle. Absent = the batch settle, so an older config still
runs. `tests/13` pins the value and that Send-Payloads reads it.

## 2026-09-15 - the second stop goes back to the MODIFY phase (owner: "go back to normal")

`run-20260915-032955` (135 cases, 401 messages, the first run with the
2026-09-14 setup phase) failed 36 cases, every one of them a DD row:

| Status | Status after ADD | Reached | Cause |
|---|---|---|---|
| PLANNED (12) | OPEN | OPEN | the load was never PLANNED |
| TENDERED (12) | OPEN | OPEN | processTender on an OPEN load does nothing |
| TENDER_ACCEPTED (12) | OPEN | FAILED | no carrier on an unplanned load |

On the run before (`run-20260914-020139`, second stop as a MODIFY after the
push) every one of those 48 DD cases landed PLANNED and reached its status.
So: a second Action-ADD message right behind the first ADD makes TMS drop
the load to OPEN. The setup phase was not required to fix anything the
owner had reported - it was an attempt at "the second leg is not attached",
and it traded 0 push failures for 36.

Done:
- `tools/Import-ScenarioSheet.ps1`: `-StopAddAction` defaults to `MODIFY`
  (the sheet's Action) and a new `-SetupWithAdd` switch, off, gates the
  setup phase. Defaults = the normal flow: every second-stop message is an
  ordinary MODIFY in the gate phase, date policy on the first MODIFY.
- `scenarios.csv` regenerated: 13 DD rows changed - `setup_actions` and
  `stop_add_actions` blank, the policy back on `modify_fields`.
- The `setup_actions` / `stop_add_actions` mechanism in the loader,
  generator, sender and `Test-Payload` is untouched and now proven from
  `tests/fixtures/scenarios-setup.csv` (tests/02, tests/14); tests/16 pins
  the defaults and both switches.
- CLAUDE.md, CONTEXT.md, SCENARIOS.md say so.

Open finding, back on the list: a second stop sent after the push to
OPEN / TENDERED / TENDER_ACCEPTED does not attach (errors.csv,
2026-09-14). Untried: `-StopAddAction ADD` alone (stop in the MODIFY phase
but with Action ADD).

## 2026-09-14 evening - slow the status phase back down (owner: "too fast, its causing errors")

The owner ran with the morning's speed-up and asked for the old shape
back: ADDs first, wait 120 s, then change the operational status - and
"a bit slower". Three config values, one small code path, no change to
what is sent or recorded:

- `timing.addSettleSeconds` 60 -> **120**: the two-minute wait now applies
  after a single ADD too, not only after several.
- `statusApi.parallelPushes` 6 -> **1**: pushes go one after the other
  again. The runspace-worker path stays in the code, unused, for when TMS
  can take it.
- `statusApi.pushGapSeconds` (**new, 5**): a pause between one case's push
  and the next on the sequential path, never before the first case, never
  in the parallel path. 0 = no pause; absent = 0. `tests/Run-Tests.ps1`
  zeroes it like the settle waits.

The persistent DbQuery JVM and the 2 s poll interval are kept - they only
make each read cheaper, they do not push TMS harder. Test in `tests/13`
pins all three values and the no-pause-before-the-first-case rule.

## 2026-09-14 - the owner's errors.csv from the first full ASB matrix, the status push made fast, load ids in the report

The owner ran the full matrix on the new ASB queue (`run-20260914-020139`,
135 cases, 401 messages) and wrote what they saw per case into `errors.csv`
(their file, untouched here). Every note traced to one of five causes:

1. **"the second leg is not attached / only one leg changed" (every DD row
   at OPEN, TENDERED, TENDER_ACCEPTED; S27 too).** The second-stop message
   was sent in the MODIFY phase, i.e. AFTER the load had been pushed to its
   status; at PLANNED the same message attached fine. Real traffic sends the
   second destination straight after the first, as an ADD
   (`payloads/raw add_2_destination_02_ADD_45674561`, same shipment number,
   `LOAD_SEQ_130=002`). Fix: `setup_actions` / `stop_add_actions` registry
   columns (derived by the import tool from `LOAD_SEQ_130`), manifest
   `Phase` / `EnvelopeAction`, the ADD phase sends ADD + SETUP messages
   before the push, `Test-Payload` checks the Action per manifest row, a
   failed setup message fails its case (`SETUP FAILED`). The date policy
   moves to the first non-setup MODIFY (closes the 2026-09-07 open question).
   **REVERTED 2026-09-15** - see the entry above: the second ADD dropped the
   load to OPEN. Mechanism kept, switched off in the shipped registry.
2. **"Pull date not happening" (S03, S19, S20, S32).** Our pull-date MODIFY
   moved `DATE_197` with the pickup (the 2026-09-03 derivation); every real
   pull-date MODIFY in `payloads/raw` and the owner's own sheet cells leave
   197 at the ADD's value. The import tool now pins `DATE_197={{TODAY}}` on
   pull-date rows. If TMS still shows no pull-date change after this, the
   payload is byte-for-byte what real pull-date traffic sends and the
   difference is on the ASB route.
3. **"this origin and destination combo causes issues, keep some other
   destination, change this for all origin change test cases" (S04, S30).**
   `-OriginTestDestinations` in the import tool, default `21200 -> 30500`,
   `10275 -> 30500`, `10261 -> 21200` (the config.domain known-good list),
   applied to every message of a row named "origin". **Owner to confirm the
   lanes plan**; any other pair is a parameter, not a code change.
4. **"its not a pdry payload, its shows t-ssm" (S17-S20, S25).** A masked
   byte compare of the generated PDRY ADD against the sheet's ADD cell:
   record identical apart from ids and policy dates, envelope identical
   (`SSM` / `ITM` / `ADD   `). The record carries `PPNN` / `P` / `PP`
   exactly as the owner's export did, and no payload anywhere contains the
   text `PDRY`. So the service id TMS shows is NOT taken from our bytes -
   the ASB route derives it from something else (or the same record via the
   legacy route reads as PDRY and via ASB as T-SSM). **A finding for the
   Logic App side, not a harness fix.** Open question to the owner: what
   in the record is meant to say PDRY?
5. **"It should be in Planned" / "moved to open" (status after MODIFY).**
   Observations of TMS, recorded as such. Where the DD rows held TENDERED,
   the MODIFYs had not applied at all (cause 1); S22/S23 going OPEN after a
   PDCN swap at TENDERED is TMS behaviour to raise with the owner.

**Speed (owner: "pushing the operational status ... is taking a long
time").** The run's log: ~720 load-database reads at ~2.2 s each (a JVM
started and `DbQuery.java` compiled for every one) plus 5 s poll sleeps,
22 minutes for 135 pushes, 5 more for the 135 after-MODIFY reads. Now:
`java/DbQuery.java --serve` keeps ONE JVM and connection per run (84 ms a
read, measured live), `verify.pollIntervalSeconds` 5 -> 2, and
`statusApi.parallelPushes` (6 then; **1 since the same evening**, see above)
pushes cases through runspace workers that
call the same `Set-ShipmentStatus` and record through the same code.
Measured read-only on 8 PLANNED cases of the real run: 7 s wall for the
whole status phase, ~200 ms a case, every JVM stopped afterwards (was
~7 s a case). The MQ puts (one JVM each, ~1.2 s, 401 a run) are untouched
- the same trick would apply to `MqPut` if the sends become the bottleneck.

**Report:** the Results sheet has a `Load Id` column next to `Shipment Id`
(from the status push's `SystemLoadId`).

Tests: 02/10/14/16 updated for the new columns, the pinned pull date and
the Action per manifest row; new cases for setup detection, stop-adds, the
origin destination override, the loader's validation and the phase split.
The DbQuery server and the parallel path were proven live (reads only) and
are not unit-tested - they need a JVM and the database.

## 2026-09-13 - third queue: `PCS.WM.I2.PAYLOAD_ASB` (label `ASB`)

The owner added a new queue. It is one config line -
`routing.queueLabels."PCS.WM.I2.PAYLOAD_ASB" = "ASB"` - because every
queue-side choice is built from that list: the CSV `queue` column,
`Generate-Payloads -Queue ASB`, the UI's Queue box (and its banner), the
manifest's `QueueLabel`, and the report. `BOTH` is unchanged (still the
LA + WM pair, `routing.bothQueues`). The registry stays `queue=WM` by the
2026-08-28 decision; nothing is sent to ASB until a run picks it. Two
follow-on edits: the report's Comparison sheet now requires LA **and** WM in
the run (before, any two sides triggered it, so a WM + ASB run would have
produced a sheet of blank LA columns), and the UI combo's dropped list is
wider so the longer name reads in full. `tests/14` covers the ASB label and
asserts BOTH does not include it. `Quick-Test -Queue` takes the full name.

**Open:** what ASB feeds is assumed to be the Azure Service Bus route
(CONTEXT.md background: ordered MODIFY processing via a Service Bus topic) -
the owner has not said, and nothing has been put on it from here yet. The
first live put will also prove PUT authority on that queue.

## 2026-09-07 - the DESTINATIONS sheet and MODIFY3..MODIFY5

The owner asked for a second batch of scenarios (different destinations, one
ADD followed by 2 to 5 MODIFYs) and said the existing 27 rows are the
"same destination" group. Done, all tested (279 passed; the 9 known `.sh`
stub failures only):

- `scenarios-template.xlsx` gained a `DESTINATIONS` sheet: the `FILL IN
  HERE` columns plus `modify3_payload` .. `modify5_payload`, header bold and
  frozen, plus four rows on `how to fill`. The existing sheets were not
  rewritten (the `FILL IN HERE` import is column-for-column identical apart
  from the new group prefix; real Excel opens the file). The workbook as it
  was is `scenarios-template.bak-20260907-140331.xlsx` (gitignored).
- The harness now knows `MODIFY`, `MODIFY2` .. `MODIFY5`
  (`Get-HarnessMsgTypes`, `Get-HarnessModifyMsgTypes`,
  `Get-HarnessModifyFieldColumn` in `lib/Harness.Common.ps1`). The loader
  derives the sequence from the populated `modifyN_fields` columns and
  refuses a gap; the generator stacks each MODIFY on the last; the report has
  one result column per step; the UI's MODIFY phase sends every MODIFY kind.
  `Send-Payloads` needed no logic change: its MODIFY phase already sends
  every non-ADD and reads the case's LAST message from `ActionSequence`.
- `tools/Import-ScenarioSheet.ps1` reads `FILL IN HERE` and (when present)
  `DESTINATIONS` into one CSV, numbering on (`S28`..), prefixing each
  description with the sheet's group (`-SheetGroups`), diffing each MODIFY
  against the one before it, and refusing a blank modify column before a
  filled one. Date policy applies to the first MODIFY only.
- `scenarios.csv` was regenerated: three new columns
  (`modify3_fields`..`modify5_fields`, blank on the 27 rows) and the
  `same destination - ` description prefix. Nothing else changed.

**Also 2026-09-07 - the UI banner said `PCS.LA.I2.PAYLOAD`.** It was
showing config's `mq.queue` default (what a BLANK queue column means), not
where the run went (every row says WM). Fixed the way the owner asked - a
choice: `Generate-Payloads -Queue LA|WM|BOTH|<name>` overrides every row's
queue column for a run (tested in `tests/14`), and the window has a
**Queue** box (defaults to the side the rows agree on, WM) whose choice
drives the banner and the run, frozen while a run is at the gate. The
window was launched to confirm it constructs.

**DESTINATIONS imported (later the same day).** The rows were in Excel
unsaved ("I don't see my test cases" - the file on disk was the empty
sheet); saved through Excel COM, then imported: 12 rows, `S28`..`S39`, 48
cases, 204 messages - the full registry is now **39 scenarios, 135 cases,
401 messages**. Two rows failed first at offsets 366-396: a FIFTH PDCN leg,
never seen in the 75 raw records. `PDCN5_SLOT` (+ sub-fields) added to
`fieldmap.csv`; rows listed in SCENARIOS.md. The rows are the two-stop
shape (stop 1 `10275` seq 001, stop 2 `10261` seq 002), with the sheet's
MODIFYs alternating between the stops.

- **Owner question:** on `S31_DD_DATE_AND_TIME` / `S32_DD_PULL_DATE` the
  date policy moves the FIRST MODIFY, which is the stop-2 message; stop 1's
  MODIFY (MODIFY2) keeps the ADD dates. Right message? If not, the policy
  needs a per-row "which message" choice (tool change).
- Every DD row's sheet MODIFYs moved dates (exports from different days);
  dropped per policy, one NOTE per message in the import report.
- A full run is now 401 MQ puts; the batched flow makes that two settle
  waits plus per-case pushes and reads, not 401 waits.

## Status as of 2026-09-07 - first full matrix run (run-20260907-033255): 86 sent, 8 status pushes failed, all one cause

The owner ran the 87-case matrix through the UI. Every ADD landed, every
PLANNED and OPEN push verified, and 8 of the 48 tender pushes failed with
"reached TENDER_ACCEPTED (320) instead of TENDERED": on the reefer
`LA -> 10275` loads (S09, S11, S15) and the `STL -> 51229` load (S27) the
carrier accepts the tender the moment it is offered. Four of those eight had
`TENDER_ACCEPTED` as their target and had in fact arrived - the harness
failed them because the walk insisted on seeing 310 first. Fixed the same
day: `Set-ShipmentStatus` walks a ladder (see CONTEXT.md, transition map),
arriving early is success with a Note, being carried PAST the target is a
named failure with the remedy, and a load already at its target gets no call
- so a re-push after `-Resume` is safe. Five tests in `tests/13`.

The owner then started a fresh run (run-20260907-035710) with that fix: 86
ADDs OK, 82 pushes OK, exactly the 4 `@TENDERED` auto-accept cases failed,
by name. **Second defect found by that run:** a failed push made the ADD
phase THROW ("4 message(s) failed"), so the UI never set AddDone, wrote no
interim report and never enabled Send MODIFY - 83 good cases stuck behind
the gate. Fixed: push failures are counted apart (`$script:pushFailed`),
reported in the summary, and never throw the ADD phase; the MODIFY phase is
where those cases surface as SKIPPED / failed (text test in `tests/15`). To
finish run-20260907-035710 headless (the UI cannot reopen a run):

```
.\Publish-RunReport.ps1 -RunId run-20260907-035710                          # the interim report the gate would have shown
.\Send-Payloads.ps1 -RunId run-20260907-035710 -MsgTypes MODIFY,MODIFY2 -Resume
.\Verify-Ids.ps1 -Mode PostRun -RunId run-20260907-035710
.\Publish-RunReport.ps1 -RunId run-20260907-035710
```

The four `@TENDERED` cases stay skipped, by name, because TENDERED is not
attainable on those lanes.

**RESOLVED later the same night - "Do not Auto-Accept Tender" is a request
field.** The owner pointed at the TMS tender dialog's Auto-Accept dropdown;
the TransportationManager2 WSDL (fetchable at `<baseUrl>?wsdl` with the API
token - the probe tool's header saying it cannot be fetched was wrong) has
`processTender.AutoAcceptControlEnumVal` with exactly those three choices.
`config.statusApi.tender.autoAcceptControl = AUTOACCEPTCTRL_FALSE` now rides
on every tender. Probed with load id 0 (schema accepted), then proven live:
`run-20260907-autoaccept`, S09 at TENDERED on the reefer `LA -> 10275` lane
(shipment 95000548, load 23358546) held at 310, MODIFY sent, status fell
back to PLANNED like every other TENDERED case. So all 27 rows can run at
all four statuses - no `applicable_statuses` narrowing needed. The 4 skipped
`@TENDERED` cases of run-20260907-035710 cannot be repaired (their loads are
at 320); they simply pass on the next full run.

Also fixed on the way: `-MsgTypes MODIFY,MODIFY2` arrives as ONE string
under `powershell.exe -File` (the runbook launch shape) and was rejected; it
is now split on commas. Owner decision needed: narrow
`applicable_statuses` for S09/S11/S15/S27 (a `statuses` cell in the sheet:
"Planned, Open, Tender Accepted"), or accept 4 permanently-unattainable cases
in every run.

## Status as of 2026-09-06 - the registry is now the owner's 27-row payload sheet

The owner filled `scenarios-template.xlsx` (27 ADD/MODIFY[/MODIFY2] pairs,
all multi-PDCN) and asked for the old six rows to be replaced. Done:

- `tools/Import-ScenarioSheet.ps1` reads the sheet (zip + XML, no Excel, PS
  5.1), diffs each pair against the baseline and each other, tokenises the
  dates, and writes `scenarios.csv`. The shipped CSV IS its output; `tests/16`
  fails on drift. Full matrix generated and `Test-Payload` proven; every one
  of the 197 generated payloads is byte-identical to the sheet's outside the
  shipment-id and date positions.
- `fieldmap.csv` gained `TIME_205` (pull-date HHMMSS), `FLAG_129` and
  `LOAD_SEQ_130` (the bytes the Load Sequence MODIFYs move, semantics
  UNVERIFIED).
- The date rule now allows same-day delivery (real traffic: 11/75 raw
  records). Delivery BEFORE pickup is still a violation.
- **Owner date policy (same day, second round), applied by the tool:** every
  ADD picks up TODAY / delivers TODAY+7; pull-date rows move the two pickup
  dates to TODAY+2 on the MODIFY (times untouched - owner: "change the first
  dates and only that"); date-and-time rows move both pairs +2
  (12:00 / 06:00-06:01); no other row moves a date, so the S07 and Load
  Sequence date moves in the sheet are dropped. No row needs
  `allow_invalid_dates` any more. Origins keep their padding (`LA  `, `JKSV`)
  through the field map; the byte compare against the sheet proves it.
- Scenario ids are renumbered `S01..S27` in sheet order (old ids in
  SCENARIOS.md "History"); tests updated, counts derived from the registry.

Open, for the owner:

- ~~Four rows pushed the pickup past the delivery~~ - RESOLVED by the date
  policy (owner, same day). ~~Origins outside the known-good lists~~ - owner:
  use them, keep the padding. `S07`: owner confirmed it is a commodity test,
  date move ignored. `S26`: owner confirmed - one MODIFY, the desired result
  is a shipment created with NO load id.
- The PDRY rows carry `DATE_197` one day before the pickup in the sheet; the
  policy stamps the pickup date. Not raised by the owner - leave unless TMS
  objects.
- `NUM_111`, `SECOND_NUM`, `STATUS_122`, `TIME_205` and the stamp times are
  copied from the sheet payloads per row. Meaning of `NUM_111`/`SECOND_NUM`
  still unknown; `NUM_111` clearly tracks the leg set (see SCENARIOS.md).
- `scenarios.csv` now carries real PDCN slot strings and per-shipment
  numbers. The CSV is tracked; the sheet and baseline are not. Decide whether
  that is acceptable for the remote.
- Single-PDCN rows and more two-destination rows are coming (owner). The
  tool handles them as long as every changed byte is in a mapped field; the
  first single-PDCN row will show whether the empty-slot shape is the same.

## Status as of 2026-09-03 - ALL FOUR STATUSES VERIFIED LIVE via the UI; batched flow + regression CSV in place; next is payload edits and more test cases

Owner decisions today, applied:

- **No LA-vs-WM comparison.** The deliverable is the WM-side matrix. `BOTH`
  stays in code, unused; the Comparison-reporter nice-to-have below is
  withdrawn.
- **Ignore DELETE for now.** Out of scope until asked for.
- **The load data is in the TMS database, and the owner has its connection**:
  `SUPPORT@64.26.227.46:1521`, **SID** `ABIQATM` (SQL Developer connection
  `ABITEST`). The owner's own working query gave the join:
  `SHPM_T -> LD_LEG_DETL_T (SHPM_ID) -> LD_LEG_T (LD_LEG_ID)`, with
  `CUR_OPTLSTAT_ID` and `CARR_CD` on `LD_LEG_T`. `SHPM_NUM` stores our number
  as `S<8 digits>_1_1`.

What was built (all tested, 251 tests, only the 9 known `.sh`-stub failures):

- `config.json loadDatabase` - the second connection, by SID, with the three
  join queries (`loadIdSql`, `statusSql`, `carrierSql`) and
  `shipmentKeyFormat = S{SHIPMENT_ID}_1_1`. Password via Credential Manager
  `TMS_LOAD_DB` / `TMS_LOAD_DB_PASSWORD`, never in the file.
- `java/DbQuery.java` - read-only value reader (DbCheck only did
  FOUND/MISSING). SELECT-only guard + read-only connection; TAB protocol with
  an `END` marker so torn output is refused. **Source-launched** under SQL
  Developer's Java 17 because the AVD has no javac - measured working against
  ORAT at ~3 s a call.
- `lib/Harness.Common.ps1`: `Get-LoadDbSettings`, `Get-LoadDbPassword`,
  `Invoke-DbQuery`, `ConvertFrom-DbQueryOutput`, `ConvertTo-LoadDbShipmentKey`.
  `lib/StatusApi.Common.ps1`: `New-LoadDbReaders` builds the
  LoadId/Status/Carrier readers; `Wait-ShipmentStatus` now turns a reader
  exception into a failed verification instead of aborting the run.
- `Set-ShipmentStatus.ps1` and `Send-Payloads.ps1` build the readers once, up
  front (`-LoadDbPassword` for a one-off). Nothing needs passing by hand any
  more; `-SystemLoadId` / `-CarrierCode` / `-SystemLoadIdCsv` remain as
  overrides that win.
- `tools/Probe-LoadDb.ps1` - the rehearsal: identity, table/column
  visibility, sample `SHPM_NUM` values, resolve a given shipment exactly as
  the harness would (with a LIKE fallback that shows the real stored form),
  status distribution vs the map, PLANNED-with-carrier candidates.
- `tests/15-LoadDb.Tests.ps1` (21 tests), `tests/09` lints the new source.

Verified live today, in order:

- TCP to `64.26.227.46:1521` succeeds; a bad-password connect returns
  `ORA-01017`, so the SID resolves and the driver, JRE and URL form are right.
- The owner stored the `SUPPORT` password (`TMS_LOAD_DB`) and
  **`tools\Probe-LoadDb.ps1 -ShipmentNumber 45675641` ran clean**: connected
  as `SUPPORT` to `ABIQATM`; `SHPM_T` (242 cols), `LD_LEG_DETL_T`, `LD_LEG_T`
  (350 cols) and `CARR_T` all visible under owner `FMX_ABI_P1`, with every
  column the queries use present and typed as expected (`LD_LEG_ID` and
  `CUR_OPTLSTAT_ID` NUMBER, `SHPM_NUM` VARCHAR2(140), `CARR_CD` VARCHAR2(64)).
- **The key format was wrong by one character and is fixed**: `SHPM_NUM` is
  `S<8 digits>_1_1` with NO underscore after the S (`S45675641_1_1`). Multi-leg
  shipments carry `_1_2`, `_1_3`, `_1_4` as separate rows, so matching `_1_1`
  exactly is deterministic.
- Shipment 45675641 resolves through the configured queries exactly as the
  harness runs them: load `23357497`, status `305 PLANNED`, carrier `WENL`.
- The live `CUR_OPTLSTAT_ID` distribution (1.18M loads) contains only ids in
  the confirmed map - nothing UNMAPPED.
- MQ `stlsg182:1414` reachable; PCS `ORAT` credential and DbCheck in place;
  status API token present; TS1 endpoint answers HTTP 200.
- **First UI attempt (run-20260903-152149, S03_ORIGIN_CHANGE@TENDERED,
  shipment 10053119): the ADD landed - it is at 305 PLANNED in TMS - but the
  push failed on a scoping bug** ("ConvertTo-LoadDbShipmentKey is not
  recognized"): the readers were closures, invisible to a library dot-sourced
  into a script scope, which is how the UI launches Send-Payloads. Fixed
  (registry + unbound scriptblocks, see CONTEXT.md), reproduced by a new
  isolated-runspace test, and re-verified against the live database in the
  UI's launch shape. That shipment's MODIFY was correctly skipped; leave it.
- Added since the probe: `Get-SystemLoadId` now POLLS for the load to appear
  (up to `statusApi.verify.timeoutSeconds`) because the ADD reaches TMS
  asynchronously; a single read right after the ADD would call slow ADDs
  failures. Suite: 242 passed, the 9 known `.sh`-stub failures only.

### Live results 2026-09-03 (afternoon) - three findings from the UI runs

The owner ran single tests through the UI. Outcome per status:

| Status | Push | MODIFY | Status AFTER the MODIFY |
|---|---|---|---|
| TENDERED | worked (310 verified in TMS) | sent | **fell back to PLANNED** |
| TENDER_ACCEPTED | worked (320 verified) | sent | **fell back to TENDERED** |
| OPEN | **failed**: `Operation name ProcessLoadReturnToOpen is not defined` | skipped | - |

What changed as a result, all tested (249 tests, the 9 known stub failures):

- **OPEN: the brief's operation name was wrong**, and that - not the plan
  id - was the earlier 500. `tools/Probe-StatusApiOperation.ps1` tries
  candidate names against TS1 with load id 0 (the service rejects a bad NAME
  before it looks at the load, so nothing real is touched). Result: only
  `processLoadReturnToOpen` (lower-case p) and `processTenderCancel` are
  defined. The element and OperationName are now configurable
  (`statusApi.operations.returnToOpen`) and set to the accepted spelling.
  Both defined names answered **HTTP 200, no fault, for load id 0** - a 2xx
  from this service proves nothing, which the DB-poll design already assumed.
  **OPEN VERIFIED the same evening: a real load reached 300 through the UI.**
- **The status moving after the MODIFY is now recorded per case.** After a
  case's last message the runner watches `CUR_OPTLSTAT_ID` for up to
  `statusApi.verify.afterModifyObserveSeconds` (120 s), stopping the moment it
  leaves the pushed status, and writes `status-after-modify.csv`. The report
  gains a **`Status After MODIFY`** column (green held / amber changed after
  Ns / amber unverified) and a Summary count. It is an observation and never
  changes PASS/FAIL. Note the MODIFY phase now takes up to 2 more minutes per
  case.
- ~~QUESTION FOR THE OWNER: is the fall-back expected?~~ **Owner's answer
  (2026-09-03 evening): ignore it for now - probably a payload issue.** To be
  revisited after the payloads are edited and the test cases expanded, both
  later-stage work. The `Status After MODIFY` column stays informational. If a
  required post-MODIFY status is ever wanted per case, it becomes a scenario
  column and a verdict - not before.

### Flow rebuilt for speed (owner spec, 2026-09-03 evening)

- **Batched sends.** ADD phase: all ADDs back to back, ONE settle wait (60 s
  after one ADD, 120 s after several - `timing.addSettleSeconds` /
  `batchSettleSeconds`; both 120 s since 2026-09-14 evening), then per case:
  status after ADD read, push, verify.
  MODIFY phase: all MODIFYs back to back, one settle wait, one status read per
  case. Per-message waits (`DelayAfterSeconds`, `delay_seconds`) are recorded
  but no longer honoured. The 120 s per-case post-MODIFY watch is replaced by
  the single batch read.
- **Regression CSV** under `results/` named `<yyyyMMdd-HHmmss>.csv`: TestCase,
  TestName, ShipmentId, LoadId, StatusAfterAdd, StatusChange,
  StatusAfterChange, StatusAfterModify, **PassFail (owner's, never
  overwritten)**, Notes. Created after the ADD phase, updated in place after
  the MODIFY phase (`Update-RegressionCsv`, path remembered in
  `out/<RunId>/regression-csv.path`). See CONTEXT.md.
- Tests: `New-TestConfig` now blanks `loadDatabase.host` and zeroes the settle
  waits, so no test can prompt for the SUPPORT password or sleep for minutes.

### Two fixes from the first full 24-case run (2026-09-03, run-20260903-194405)

The run itself was clean: 24 ADDs, 24 pushes verified (6 x PLANNED, OPEN,
TENDERED, TENDER_ACCEPTED), 24 MODIFYs. Two harness faults showed in its
artifacts:

- **Load id blank on every PLANNED case.** PLANNED makes no API call, and
  `Set-ShipmentStatus` only resolved the load id on the way to a call. It now
  resolves it (with the same appear-poll) before verifying 305, so the
  regression CSV carries it and a load that never appears fails the case as
  "the ADD did not process". Test added.
- **DB verification reported 18 of 24 cases FAIL although all 24 worked.**
  `Verify-Ids -Mode PostRun` was asking the PCS log, and the PCS log does not
  see WM-route messages at all: the 18 were MISSING, and the 6 FOUND were
  `ITM -> SSM` replies written at the tender-accept (checked row by row).
  PostRun now checks TMS (`SHPM_T`, every ADDed id must be present) and the
  PCS rows are informational. Re-run on that run: all 24 present in TMS.
- Observation for the owner, unchanged: after the MODIFY, `S03@TENDERED` went
  back to PLANNED, `S03@TENDER_ACCEPTED` to PLANNED, `S04@TENDER_ACCEPTED` to
  TENDERED; the other 21 held. Same two scenarios (origin change, destination
  change) as before - so it is content-specific, not a date problem.

### Shipment ids are now CHECKED before every ADD send, in both databases (owner asked, 2026-09-03)

Answer to "are you checking the shipment id does not exist": until today,
only if someone ran `Verify-Ids -Mode PreFlight` by hand - the UI's ADD phase
never did, and only PCS was consulted. Now:

- **PreFlight checks TMS too**: `SHPM_T.SHPM_NUM = S<id>_1_1` must be absent
  for every id (one IN-list query per 900 ids, `Get-LoadDbShipmentPresence`).
  A check that cannot run is a failure, not a pass.
- **The UI runs PreFlight in its ADD phase** and stops before the queue if it
  fails ("start a new run to get fresh ids").
- **Guardrail 13: `Send-Payloads` refuses a real ADD send** without
  `verify-preflight-results.csv` covering every ADD id with `Ok`.
  `-SkipIdCheck` is the deliberate override; the UI never uses it.
- Not done: `New-ShipmentIds` (the pool screen) still asks only PCS. Since
  PreFlight now catches a TMS collision before the send, that is a
  convenience gap, not a safety one.

### The record's dates are YYYYMMDD after all - the Logic App settled it (2026-09-03, evening)

`prompt.md` stated the stamps are year-DAY-month, and for one afternoon the
harness wrote them that way. The first regression with it failed in the Logic
App: `In function 'addHours', the value provided for date time string
'2026-14-09T06:00:00' was not valid` (action `MaxDlvryTSP`) - it had read our
`20261409` as month 14. So the system under test parses `YYYYMMDD`, every
successful live run today used `YYYYMMDD`, and the one sample with a day above
12 (`20260520`) is only valid as `YYYYMMDD`. The format is flipped back.
**The ADDs sent that afternoon carried past dates (`20260309` = 9 March) -
treat those shipments as junk.** If the legacy side is ever PROVEN to be
day-month, the Logic App error is a defect to raise and
`config.record.dateFormat` flips again - not before.

What stays from that work, because it is right regardless of the ordering:

- One format string, `config.json record.dateFormat` (now `yyyyMMdd`), read
  into the library by `Import-HarnessConfig`; `ConvertTo-HarnessDate` /
  `ConvertFrom-HarnessDate` are the only way dates are written or parsed;
  `{{TODAY+n}}` does `[datetime]` arithmetic then formats. Quick-Test and
  Show-Record carry the same literal. `tests/01` pins the format and proves
  `25 Dec 2026 + 9` rolls the year to `20270103`.
- **The two scenarios from prompt.md are rows** in `scenarios.csv`:
  `S05_DATE_CHANGE` (scenario 1: ADD pickup today / delivery today+9 at the
  record's times; MODIFY moves both pairs, dates AND times) and new
  `S07_PULL_DATE_CHANGE` (scenario 2: MODIFY moves only the pickup pair, the
  delivery stamps stay byte-identical). Every other row now picks up TODAY and
  delivers TODAY+9 (owner). Time defaults to what is in the record; a row
  sets `*_TIME_*` to change it. **6 scenarios x 4 statuses = 24 cases.**
- `tools/Show-RecordDiff.ps1` prints every changed position of a run's
  payloads against the baseline side by side (offset, before, after, field),
  the "diff the changed positions" the owner asked for.
- Sample `MULTI_Comm` (`20260520`) cannot be YYYYDDMM (month 20) - it was a
  badly built payload; ignore it as a reference.

### Payload dates, corrected and ruled (owner, 2026-09-03 evening)

- **PAYLOAD DEFECT FOUND AND FIXED: the field map had the four date/time
  stamps in the wrong order.** They run pickup-earliest, pickup-latest,
  delivery-earliest, delivery-latest (offsets 49/63/77/91); the map had 63
  and 77 the other way round, so every payload generated to date carried the
  DELIVERY date in the pickup-latest slot and the PICKUP date in the
  delivery-earliest slot. Confirmed against all 15 samples (49 and 63 share a
  time, 77 and 91 share another). Fixed in `fieldmap.csv`; the scenario rows
  did not need changing because they name the fields, not the offsets. This
  is a strong candidate for the "payload issue" behind the post-MODIFY
  fall-back - every earlier run sent a pickup window that ENDED two days
  after it started and a delivery window that started before the pickup ended.
- **The HHMMSS of each stamp is now its own field** (`PICKUP_TIME_1/2`,
  `DELIVERY_TIME_1/2`), settable from a scenario row and validated as a time.
- **`DATE_197` always equals the pickup date** (`record.derivedFields`),
  on ADD and MODIFY, unless a row sets it explicitly. This replaces the
  earlier `{{TODAY}}` ADD-only default: with pickup = today it gives today (and
  tomorrow, tomorrow); the MODIFY matches its ADD unless the scenario moves
  the pickup. NOTE: the shipped rows still pick up at TODAY+7, so until they
  are changed DATE_197 reads TODAY+7 - the owner's new scenarios pick up today.
- **Today is now an allowed date** (rule is "not in the past", was "in the
  future") because the owner's scenarios pick up today.
- **STILL NEEDED FROM THE OWNER: the two new scenario definitions.** The
  message describing them was cut off after "SCENARIO 1 - Pickup/Delivery
  date and time change: both pickup datetimes set to today...". Needed per
  scenario: the four stamps for the ADD (date + HHMMSS each) and for the
  MODIFY, and whether DATE_197 follows the pickup (default) or is set
  explicitly. Each becomes one `scenarios.csv` row using the eight
  date/time field names - no code.

### Registry trimmed to 5 scenarios (owner, 2026-09-03 evening)

`S01_BASELINE`, `S07_NEVER_ADDED` and `S08_DOUBLE_MODIFY` are deleted from
`scenarios.csv`. Remaining: S02 non-alc flip, S03 origin, S04 destination,
S05 dates, S06 units - **5 x 4 statuses = 20 test cases, 40 messages** a run.
The never-added and double-MODIFY generator SHAPES are still supported and now
proven from `tests/fixtures/scenarios-shapes.csv` instead of the live registry,
so the registry can be edited without losing coverage. `tests/02` reads the
scenario count from the file rather than hard-coding 8. The open question
about `S07_NEVER_ADDED`'s `expected_status` is moot.

### Where things stand at the end of 2026-09-03

**Every status transition works end to end.** PLANNED, TENDERED,
TENDER_ACCEPTED and OPEN have each been driven on a shipment the harness
created, through the UI, and verified in the TMS load database. The batched
flow and the regression CSV are in place. Nothing in the harness is blocked.

Owner's direction for what comes next, in this order (all later-stage work,
none of it started):

1. **Edit the payloads** - the owner suspects the post-MODIFY status fall-back
   is a payload issue and wants to change what the MODIFYs carry. Reminder for
   whoever does it: a scenario is a `scenarios.csv` row (fields / add_fields /
   modify_fields), the field map is `fieldmap.csv`, and `Test-Payload.ps1`
   must still prove every byte outside the intended fields is untouched.
2. **Increase the test cases** - more `scenarios.csv` rows; the matrix
   (scenarios x statuses) grows with them. Remember 5 scenarios x 4 statuses
   already means 20 shipments a run, 40 MQ puts and ~2 x 120 s settles.
3. **Then** decide whether a particular post-MODIFY status should be REQUIRED
   per case (verdict), or stay an observation.

### Done today, for the record

0. ~~Run one case at OPEN~~ **DONE** - verified at 300 with
   `processLoadReturnToOpen`.
1. ~~Send the staged first real run~~ **DONE via the UI** (S03 and S04 cases,
   TENDERED and TENDER_ACCEPTED both verified). `run-live-01` is still
   there unsent (30 s gap baked in) - delete or ignore it. It was: `S01_BASELINE@TENDERED`, shipment
   `10085485`, ADD + MODIFY, dry run clean. It has NOT been sent - the send
   was held back for explicit authorisation because it changes real shipment
   state on TS1. To send it:

   ```
   .\Send-Payloads.ps1 -RunId run-live-01
   .\Verify-Ids.ps1 -Mode PostRun -RunId run-live-01
   .\Publish-RunReport.ps1 -RunId run-live-01
   .\tools\Probe-LoadDb.ps1 -ShipmentNumber 10085485     # should now show 310 TENDERED
   ```

   Expected sequence: ADD to `PCS.WM.I2.PAYLOAD`, the ADD-to-MODIFY gap,
   load-id poll until `S10085485_1_1` appears in `SHPM_T`, `processTender`,
   poll until `310`, then the MODIFY. `status-results.csv` records the
   outcome verbatim. NOTE: `run-live-01` was generated with the old 30 s gap
   baked into its manifest; the owner asked for **2 minutes** (2026-09-03),
   so `timing.addToModifyDelaySeconds` is now 120 and any NEW run picks that
   up. Regenerate rather than reuse `run-live-01` if the gap matters.

   **Or use the UI** (`ui\Start-Harness.cmd`): Single test, tick
   `S01_BASELINE`, status `TENDERED`, Send ADD. The status push happens in
   the ADD phase (after the gap), the log streams it, and Send MODIFY unlocks
   after the "I have verified" tick. Fixed today so the two-phase flow is
   safe: the MODIFY phase re-reads `status-results.csv` and SKIPS any case
   whose push failed in the ADD phase (previously it only knew about pushes
   made in its own process, so the UI would have sent those MODIFYs).
2. ~~A second case at `OPEN`~~ **DONE** - see above.
3. ~~The UI end to end~~ **DONE** - every live run today went through the UI.
   The full 32-case matrix has not been run as one batch yet; the owner wants
   the payloads edited and the cases expanded first.

Still open from before, unchanged: `expected_status` semantics and
`S07_NEVER_ADDED`'s expectation; whether every scenario is meaningful at all
four statuses; `STATUS_TEXT_226`; `SECOND_NUM` / `DATE_197` / non-139 PDCN
slots; the id watermark near the top of its band.

## Status as of 2026-08-28 (later) - schema answers applied, matrix model

Confirmed facts landed and are no longer treated as hints:

- `LD_LEG_ID` **is** `SystemLoadID`; `CUR_OPTLSTAT_ID` is the status column.
- The full 13-value `CUR_OPTLSTAT_ID` map is in `config.json
  statusApi.statusIdMap` - all of it, not just the four settable ones,
  because a poll has to be able to NAME whatever it finds. A load in a
  non-settable status is reported by name and fails the case; it is never
  "corrected". `315 TENDER_REJECTED` reads as a tender rejection rather than
  a generic timeout, which is the case that would otherwise waste a whole
  verify window saying nothing useful.
- `SystemPlanID` is the constant **9999**, in config as a named constant. The
  envelope builder now REFUSES to fall back to the load id, since that is
  almost certainly what the earlier `ProcessLoadReturnToOpen` 500 was. OPEN
  is therefore probably-correct-now but stays formally UNVERIFIED until a
  real call succeeds.
- **The WENL carrier default is gone** from config, code and tests.
  `processTenderAccept` resolves the carrier from the load's own row at call
  time and FAILS if it cannot - no fallback, because accepting against the
  wrong carrier is worse than not accepting. `TenderAcceptedBy` keeps its
  default; it is an audit string, not a business key.

Scenario model reworked to the matrix (owner-approved 2026-08-28):

- `required_status` -> `applicable_statuses` (`;` list, blank = all four
  settable). Every scenario runs against every applicable status; each
  scenario x status pair is its own test case with its own shipment id.
- Test case id is `scenario_id@STATUS` (owner's choice), e.g.
  `S03_ORIGIN_CHANGE@TENDERED`. No second numeric id was introduced.
- `Generate-Payloads -Statuses` narrows a run; it is also how the UI's
  single-test mode pins one scenario at one status. `-RequiredStatusOverride`
  is gone, replaced by it.
- Manifest gained `TestCaseId` and `Status`; Results gained both plus a
  Status column; Summary gained the per-status pass/fail breakdown.
- PLANNED still makes no API call, but IS verified at 305 - "no call needed"
  is not "assume it worked".
- A full run is now 8 scenarios x 4 statuses x 1 queue = **32 test cases, 68
  messages** (was 34 messages).

**WM ONLY (owner instruction 2026-08-28).** Every scenario is `queue=WM`;
`BOTH` stays supported in code with its own test fixture but is unused.
Consequence worth being explicit about: **the LA-vs-WM comparison that
CONTEXT.md calls "the actual deliverable" cannot happen from a WM-only run.**
The report omits the Comparison sheet entirely for single-sided runs rather
than shipping blank LA columns. If the comparison is still wanted, the queue
column has to go back to `BOTH`.

### STILL BLOCKED - and the blocker is now precisely one thing

The column names are confirmed; the readable OBJECT is not. Three questions
remain:

  a) which table or view exposes `LD_LEG_ID` and `CUR_OPTLSTAT_ID`
  b) the join from the 8-digit shipment number (`COMM_DTL.MSG_ID` = `'0'` +
     the 8 digits) to `LD_LEG_ID`
  c) the exact carrier column on that same object

**`tools/Probe-Schema.ps1` answers all three in one command** - read-only,
no new tooling, no compiler, no write access. It reuses the installed
`DbCheck.class` as an existence oracle (`SELECT <col> FROM <table> WHERE
<col> IN (...)` with both table and column as free text, pointed at
`ALL_TAB_COLUMNS`) and recovers an object name one character at a time,
whole alphabet per query. `sql/explore-loadid.sql` remains the manual
equivalent for anyone who prefers SQL Developer.

**RUN AGAINST THE LIVE DATABASE 2026-08-28. The answer is: `PCS_RO` cannot
see any of it, and no query will fix that.**

The credential was supplied and the probe connected successfully. The result:

```
(a) which key columns can this account see?
  missing LD_LEG_ID          missing CUR_OPTLSTAT_ID
  missing CARR_CD            missing SHPM_ID
  FOUND   MSG_ID             missing SCAC
  missing CARRIER_CODE       missing CARR_ID
  missing MRGE_CSLD_SEQ_NUM  missing SYSTEM_PLAN_ID
```

A wider sweep of 25 candidate names - every plausible variant of
`LD_LEG_ID` / `LOAD_ID` / `SYSTEM_LOAD_ID`, `CUR_OPTLSTAT_ID` /
`OPTLSTAT_ID` / `STATUS_ID`, `SHPM_ID` / `SHIPMENT_ID`, `CARR_CD` /
`CARRIER_CD` / `SCAC` - returned **nothing at all**. The only match anywhere
was `MSG_ID`, the `COMM_DTL` column already in use.

Confirmed readable: `COMM_DTL`, `COMM_DTL_ERR`, `COMM_DTL_MSG`,
`COMM_DTL_MSG_TYP`, `COMM_HLTH_CHK`, `COMM_SEMAPHORE`, `COMM_STAT`,
`TMS_COMM_DTL_ERR` (8 of the 9 - `COMM_DTL_HIST` is NOT visible). Over 40
objects are visible in total, the rest being system views.

**So questions (a), (b) and (c) are not answerable by anyone using this
account.** `sql/explore-loadid.sql` and `tools/Probe-Schema.ps1` are both
ready to run the moment a suitable account exists.

### SETTLED 2026-08-28: ORAT is the wrong database. Full stop.

The owner ran the diagnostics by hand. Connection identity came back:

```
CONNECTED_AS  DB_NAME  SERVICE_NAME  SERVER_HOST  IS_DBA
PCS_RO        ORAT     SYS$USERS     azrts212     FALSE
```

So every query so far - mine and theirs - has run as `PCS_RO` against ORAT,
the PCS integration database. The empty Q1 reproduces what I had already
proven rather than adding anything. (`ISDBA=FALSE` also means
`DBA_TAB_COLUMNS` was never an option.)

The load-shaped object search returned **36 rows, every one of them Oracle's
own internals**: `OLAPSYS.ALL$AW_LOAD_*` analytic-workspace views,
`SYS.LOADER_*` SQL*Loader dictionary views, and `PUBLIC./<hash>_XLOAD`
synonyms for internal Java classes. Not a single application object.

Together with the probe results above - `LD%`, `SHPM%`, `%SHIPMENT%`,
`%TENDER%` all zero, `PCS_RO` owning exactly 9 objects, exactly one
non-internal owner in the database - this is conclusive. **ORAT does not
contain the TMS load tables, and no grant on it will ever produce them.**

### What is actually needed now (two separate things)

1. **Connection details for the TMS database** - host, port, service name and
   a read-only account for the Oracle instance behind
   `abus-tms-mulews-ts1.jdadelivers.com` (Blue Yonder / JDA TMS, TS1). That
   is a different system from PCS. Without it there is no load-id lookup, no
   carrier lookup and **no status verification of any kind** - every status
   push will report UNVERIFIED even when the API call succeeds.
2. ~~**The status API Basic auth token.**~~ **RESOLVED 2026-08-31.** The
   owner supplied the token (from the working Postman call); it is stored as
   the Credential Manager generic credential `TMS_STATUS_API` and
   `Test-StatusApiTokenAvailable` returns true. Real TS1 calls are now
   possible - but verification still reports UNVERIFIED until (1) is solved,
   and a status push changes real shipment state, so a human still says go.

### A possible way round the database - worth asking about

The endpoint is an **Apache Axis** service (a plain GET returns the standard
"Hi there, this is an AXIS service!" page, HTTP 200, no auth). If
`TransportationManager2` exposes a query/get operation - something that
returns a load given a shipment reference - then `SystemLoadID`, the current
status and the carrier could all come from the API itself and the TMS
database would not be needed at all.

I could not enumerate its operations: `?wsdl` times out even at 240s (Axis
generates WSDL dynamically and this is a large service). Someone with the
TMS WSDL, its documentation, or the Postman collection that produced the
original `processTenderAccept` call would know in minutes whether such an
operation exists. **This is the cheapest thing left to check** - it could
unblock everything without any database access.

### ...and it is probably not a grant. It is probably the WRONG DATABASE.

The owner ran Q1 by hand on 2026-08-28 and it also came back **empty**.
Further probing of ORAT as `PCS_RO` the same day:

| Object name pattern | Objects visible |
|---|---|
| `LD%` | 0 |
| `SHPM%` | 0 |
| `%SHIPMENT%` | 0 |
| `%TENDER%` / `%TNDR%` | 0 |
| `%LOAD%` (excluding Oracle internals) | 1 |

and, more tellingly:

- `PCS_RO` **owns 9 objects** - the COMM_* synonyms, exactly the nine from
  the 2026-08-06 note.
- There is **exactly one non-internal owner** visible in the entire
  database. Everything else is Oracle's own dictionary and system views.

That is not the shape of a TMS database with a missing grant. It is the
shape of a database that simply **does not contain the load tables**.

**Leading hypothesis: ORAT is the PCS integration database, and the load
data lives in the TMS database** - the system behind
`abus-tms-mulews-ts1.jdadelivers.com` (Blue Yonder / JDA TMS), which is
almost certainly a separate Oracle instance with its own host, service and
credentials. `config.json database` points only at PCS. If that is right,
no grant on ORAT will ever help and what is actually needed is **connection
details for the TMS database**.

`sql/explore-loadid.sql` Q1-DIAG (D1-D5) distinguishes the three
possibilities - wrong database, missing grant, different column names. D1 is
the one that matters: it reports which database and which account a query
actually ran against, which decides whether anything else is worth trying.

Nothing was guessed and nothing was sent to TS1. `Get-SystemLoadId` throws
naming the grant, verification returns UNVERIFIED, the carrier lookup fails
rather than defaulting, and `-SystemLoadId` / `-CarrierCode` remain the
manual interim path - which now looks like the LONG-TERM path, not a
stopgap, unless the grant changes.

### Carrier is stable across the walk - so it is read before the tender

Owner, 2026-08-28: a load carries the same carrier at TENDER_ACCEPTED as at
TENDERED, and the same one it had at PLANNED. The carrier is never assigned
by this harness.

That turned into a correctness fix, not just an optimisation.
`Set-ShipmentStatus` now resolves the carrier **once, before the first call**
on any walk ending in an accept. Reading it at accept time (the previous
behaviour) meant a load with no carrier would be tendered successfully and
only then fail, leaving it **stranded in TENDERED** with no way to accept and
no way back. Held back before the tender, nothing is sent and the load stays
where it was. A tender-only walk never reads the carrier at all.

## Status as of 2026-08-28 - WinForms UI (Phase 4)

- `ui\Start-Harness.ps1` + `ui\Start-Harness.cmd` (STA launcher). One form,
  no tabs, ~650x550. Verified to launch and render on this machine, and to
  close cleanly. `-ExecutionPolicy Bypass` was NOT blocked here; if it is on
  another machine, say so rather than working around it.
- Thin shell, no business logic - enforced by a test that fails if the form
  starts calling `Set-RecordField`, `Send-MqPayload`, `Reserve-ShipmentIds`,
  `New-StatusApiEnvelope` or `Invoke-DbCheckJava` directly.
- Two runner capabilities were added rather than reimplemented in the form,
  so both work headless: `Generate-Payloads -Only` / `-RequiredStatusOverride`
  and `Send-Payloads -MsgTypes` / `-CancelFlag`. `-Only` filters before id
  allocation so an unselected scenario burns no shipment numbers.
- Streaming the harness scripts' output into the log pane needed NO change to
  any of them: `Write-Host` goes to the information stream, so `6>&1` in the
  runspace pushes it straight onto the queue.
- A background runspace does the work; a 250ms `System.Windows.Forms.Timer`
  on the UI thread drains a synchronized queue. No control is touched from
  the runspace. Abort sets `Cancelled`, checked between messages. Closing
  mid-run prompts, then waits for a clean stop instead of tearing the
  runspace down.
- Progress is read from `runlog.csv` on the timer tick rather than pushed
  from the runspace - the runner is synchronous, so it could not report
  progress mid-script without changing it.
- NOT exercised end to end: a real run needs MQ and (for a status push) the
  TS1 endpoint plus a load id, so the ADD -> gate -> MODIFY flow has only been
  proven headless with `-DryRun` and mocks. Someone should do one real
  single-test run before trusting it with 100 cases.

## Status as of 2026-08-28 - operational status API (Phase 3)

- `lib/StatusApi.Common.ps1` is the whole client: transition map, the three
  SOAP operations, fault handling, retry policy, DB verification and the
  `Set-ShipmentStatus` orchestrator. `Set-ShipmentStatus.ps1` is a thin CLI
  over it (`-WhatIfEnvelope` prints the exact request bodies and sends
  nothing). `Send-Payloads.ps1` calls it between ADD and MODIFY when a
  scenario sets `required_status`. `tests/13-StatusApi.Tests.ps1` covers all
  of it with a mocked HTTP layer and a mocked DB - no network, no database.
- **BLOCKED, and this is the headline.** The brief's Phase 3 schema hints
  (`SHPM_T`, `LD_LEG_T`, `LD_LEG_DETL_T`) name exactly the tables that were
  already proven not to exist for `PCS_RO` on 2026-08-06. The
  `SystemLoadID` lookup and the `CUR_OPTLSTAT_ID` verification poll both
  depend on them, so **neither can run through the current grant**. Nothing
  was guessed: `Get-SystemLoadId` throws with that as the stated reason,
  verification without a reader returns `UNVERIFIED` rather than a silent
  pass, and `statusApi.statusIdMap` ships empty.
- I could not run the exploratory queries myself (no route to the database
  from this session), so `sql/explore-loadid.sql` holds them, read-only and
  annotated, for someone with TMS visibility. It answers three things:
  (1) the join from the 8-digit shipment number to `LD_LEG_ID`, (2) whether
  `SystemPlanID` is its own identifier, (3) the `CUR_OPTLSTAT_ID` -> status
  name mapping. **Until those come back, drive a status with an explicit
  `-SystemLoadId`** (or `Send-Payloads -SystemLoadIdCsv`).
- `PLANNED -> OPEN` stays marked UNVERIFIED in config and in the CLI's own
  output. `processTenderAccept` is the confirmed one (200 OK against TS1).
- Nothing was ever sent to TS1 from this session - a status transition
  changes real shipment state, so it needs a human to say go.

## Bug fixed 2026-08-28 - every entry point was broken under `-File`

`$PSScriptRoot` (and `$PSCommandPath`, and `$MyInvocation.MyCommand.Path`)
are ALL empty while parameters are bound under `powershell.exe -File` on
PS 5.1, so a default of `(Join-Path $PSScriptRoot 'config.json')` failed with
"Cannot bind argument to parameter 'Path' because it is an empty string".
RUNBOOK-AVD.md line 25 documents `-File` as the execution-policy escape
hatch, so this broke the harness on its own target machine - 17 scripts,
including `Quick-Test.ps1` and `Generate-Payloads.ps1`. Path defaults now sit
in the script body. A static test in `tests/01-Lib.Tests.ps1` fails the build
if any param block reintroduces it - it caught three scripts the first sweep
missed, which is why it is a test and not a note.

## Status as of 2026-08-28 - scenario registry loader (Phase 1)

- `Import-HarnessScenarios` in `lib/Harness.Common.ps1` is now the one
  scenario loader. It validates EVERY row up front and names the CSV row and
  line - duplicate ids, `enabled`, `queue`, `required_status`,
  `action_sequence`, `modify_ship_id`, `delay_seconds`,
  `allow_invalid_dates`, `expected_status`, plus every field name in every
  mutation column and the width of its resolved value. Unknown fields and
  over-wide values used to surface part-way through generation with ids
  already burned; they now fail before the first id is allocated.
- Token values are measured AFTER resolution: `PICKUP_DATE_1={{TODAY+7}}` is
  11 raw characters against an 8-wide field, so a naive width check would
  reject every date scenario in the registry.
- `scenarios.csv` gained three columns: `enabled`, `required_status`,
  `action_sequence`. All are optional and blank-default to the old
  behaviour. `required_status` is blank on all 8 shipped rows on purpose -
  see the open question below. `RequiredStatus` and `ActionSequence` now
  reach the manifest.
- **Quick-Test.ps1 gained `-StateDir`**, closing the "test suite mutates the
  REAL `state/next_id.txt`" item below. `tests/08` now allocates from a
  sandbox under `TestTmp`, so a suite run no longer burns ids off the live
  watermark. Before this, running the suite twice in a day failed the
  legacy-absorb test because the first run had pushed the watermark past
  95000123. A new test pins the reason the default still points at the real
  `state/`: Quick-Test and the batch harness must share one watermark.
- Deviation from the Phase 1 brief, deliberate: the brief says "pad or
  truncate every written value to the declared width". This harness
  **throws** on an over-wide value instead (CONTEXT.md guardrail 2). Silently
  truncating a field is exactly the class of defect the whole project exists
  to avoid - it produces a record that still parses and still sends but means
  something different. Padding short values is unchanged.

## Status as of 2026-08-28 - .xlsx run reports

- `Publish-RunReport.ps1` + `lib/Xlsx.Common.ps1`: one timestamped .xlsx per
  run under `reports/` (config `reporting.dir`; folder gitignored). Raw
  OpenXML through `System.IO.Compression` - no Excel, no modules. Excel COM
  was probed (works, Office 16.0) but rejected: untestable on the Mac and
  EXCEL.EXE lingers ~10s after Quit() (orphan risk). Output verified to open
  in real Excel via a one-off COM check, zero orphans. See CONTEXT.md
  "Run reports".
- Crash-safe collection: JSON-lines journal `out/<RunId>/report-journal.jsonl`
  appended per case; `-FromJournal` rebuilds the workbook from the journal
  alone (the case-90 recovery path). Torn trailing lines skip with a warning.
- New tests in `tests/12-Report.Tests.ps1` (structural zip/XML checks only,
  so they pass on the Mac): writer parts, escaping + space preservation,
  numeric cells, sheet-name sanitising, the PS comma-trap regression,
  publish/rebuild/truncated-journal/no-manifest paths.
- **The full report spec arrived 2026-08-28 and the workbook now matches it.**
  (It had been truncated in transit twice, so the earlier sheet layout was my
  design under a "choose whatever is optimal" delegation.) Added since:
  - a `Summary` sheet carrying the ENVIRONMENT - queue manager, host(port),
    channel, queues, database target - plus pass/fail/not-run tallies. The
    environment is written into the journal at collection time, not read from
    config at build time, so `-FromJournal` months later still names the queue
    manager the run actually went to.
  - a `Results` sheet at the spec's granularity: one row per TEST CASE
    (scenario x queue side), not per message, with required vs reached
    operational status and per-step ADD/MODIFY/MODIFY2 outcomes.
  - an `Errors` sheet: failed items only, full verbatim text.
  - autofilter and pass/fail colour-coding, via named styles.
  The old `Run` sheet is renamed `Summary`; `Messages`, `Comparison` and
  `Verification` are unchanged and still carry the per-message detail.
- `status-results.csv` is read if the run produced one (Phase 3) and reaches
  the journal, Summary counts, Results and Errors. A run whose scenarios all
  leave `required_status` blank simply has no such file and Results reports
  "not requested".
- Two OpenXML traps found while adding the colours, both now covered by
  tests: Excel reserves fill indices 0 and 1, so a real fill must start at 2;
  and `autoFilter` must follow `sheetData` in the worksheet part or Excel
  refuses the file. A third, subtler one: a literal CRLF in cell text is
  normalised to LF by every XML parser, so CR is now written as `&#13;` -
  without it a Windows-newline fault body came back altered, which is exactly
  what "never shorten or change error text" is meant to prevent.

## Status as of 2026-08-27 - scenarios.csv columns + round-trip tests

- `scenarios.csv` gained two OPTIONAL columns: `name` (short human label,
  second column) and `expected_status` (last column; blank / `PRESENT` /
  `ABSENT`, validated before any id is burned). Both flow into the manifest
  as `Name` / `ExpectedStatus`; old CSVs and old manifests without them keep
  working (`Get-RowValue` reads absent columns as blank).
- `Verify-Ids.ps1` PostRun honours `ExpectedStatus`: `ABSENT` on an ADDed id
  enforces absence, and either value on a modify-only id upgrades the
  informational check to an enforced one. PreFlight is unchanged.
- **`expected_status` is an existence check, not a `COMM_STAT_CD` check.**
  Checking an actual status code would need `DbCheck.java` to select and
  report a second column - a Java 6 source change compiled off-box (JDK 8,
  `-source/-target 1.6`) and re-embedded via `Install-DbCheck.ps1`. Not done;
  open item below.
- All 8 scenario rows now carry a `name`; `expected_status` is deliberately
  blank everywhere, INCLUDING `S07_NEVER_ADDED`: its modify-only id will
  likely be FOUND in `COMM_DTL` simply because PCS logs every received
  message - FOUND there does not mean a shipment was created. Setting
  `ABSENT` on it would fail the run for the wrong reason. Ask the owner what
  the right expectation is before filling it in.
- New tests: `tests/10-FieldMapLoader.Tests.ps1` (fieldmap/config loader
  validation failures, new-column validation and backward compat) and
  `tests/11-RoundTrip.Tests.ps1` (all 75 raw payloads round-trip
  extract->re-emit byte-for-byte, self-skipping where `payloads/raw/` is
  absent; every scenario round-trips from disk against the baseline with
  shipment numbers and timestamps masked). `tests/05` gained ExpectedStatus
  coverage.

## Status as of 2026-08-06

Transport, Oracle plumbing and the payload baseline are all wired and verified
on the AVD. 15 real payloads arrived as multi-message `.txt` exports
(`Desktop\Payloads`), were split by `tools/Split-Samples.ps1` into `samples/`,
and the baseline now comes from a real MODIFY. The pipeline was rehearsed end
to end on that real baseline against a scratch `-OutRoot`/`-StateDir`: 8
scenarios x BOTH queues -> 34 messages, all 34 PASSED `Test-Payload.ps1`,
`-DryRun` walked the full manifest with 0 failures.

**Nothing blocks a real send.** The Oracle leg is proven end to end:
`.\Verify-Ids.ps1 -Mode PreFlight -Ids 10450003,10450004` returns
"all checks passed" against the live database.

Two things were fixed to get there, both worth knowing about:

1. **The BOM bug.** `[Console]::InputEncoding` is UTF-8 *with BOM*, and .NET
   emits that preamble into a child process's stdin before the payload, so
   `DbCheck` received U+FEFF followed by the password (a 6-character password
   arrived as 7 characters) and Oracle returned ORA-01017 for a correct
   credential. Fixed in `lib/Harness.Common.ps1` and `Quick-Test.ps1`.
2. **The database schema in the handoff notes was wrong.** `SHPM_T` and
   friends do not exist; the real target is `COMM_DTL.MSG_ID`, which stores
   the shipment number with a leading zero. See CONTEXT.md.

Decisions applied by the owner: DELETE stays out of the matrix,
`STATUS_TEXT_226` stays flagged-but-unused, the id watermark was reset, the
Oracle config now points at `COMM_DTL`, and the envelope now carries the
`<?xml ...?>` declaration to match real payloads.

## Wiring tasks (on the AVD)

- [x] **Replace the synthetic baseline.** DONE 2026-08-06. Baseline is now
      a real MODIFY from the `MULTI` export under `samples/`, chosen because
      its origin (`FCL`) and destination (`30500`) are both on the approved
      value lists and all four PDCN legs are populated (so scenarios editing
      `PDCN3_*`/`PDCN4_*` write into real slots rather than blank ones). The
      synthetic file is kept as `templates/record-baseline.txt.bak-*`.
      **No separate ADD baseline is needed** - see the ADD/MODIFY diff item.
      NOTE: the source exports hold SEVERAL messages per file, and
      `Get-PayloadRecord` takes the FIRST `<Data>` match, so
      `Import-Sample.ps1` pointed at a raw export would silently import the
      ADD. Always split first with `tools/Split-Samples.ps1`.
- [x] **Verify the UNVERIFIED rows of `fieldmap.csv`.** DONE 2026-08-06
      against all 15 real samples. Four offsets were wrong and are corrected;
      three are confirmed; one is still open.
      - `NUM_111` 111,**8 -> 6** (117-118 are always spaces)
      - `COMMODITY_CODE` **146 -> 219**, len 1 (`D` for DRY, `R` for REEFER)
      - `SHIP_MODE_2` **134 -> 220**, len 2 (`TT` / `RR`)
      - `COMMODITY_TEXT` **138 -> 223**, len 8 (`DRYDRAFT` proves the length;
        offset 222 is a `-` separator, not part of the field)
      - confirmed as-is: `STATUS_122` (122,4 = the `PTNN`), `SHIP_MODE_1`
        (123,1 = `T`/`R`), `CODE_217` (217,2)
      - `CODE_217` turns out to be a 2-char origin abbreviation
        (`FCL`->`FC`, `JKSV`->`JK`, `BLDV`->`BV`) that does **not** follow an
        origin change on a MODIFY. Leave it alone unless a scenario sets it.
      - `SAME_DAY_BEER_FLAG` (127,1) stays UNVERIFIED: the position fits the
        `PTNNYNNN` block but it is `N` in all 15 samples and never moves.
      - `STATUS_TEXT_226` is **wrong and dangerous** - see Open questions.
      All four bad offsets pointed at regions that are blank in every real
      sample, which is why `Show-Record.ps1` showed them empty.
- [x] **Find SQL Developer's `ojdbc*.jar`** and set `database.oracleJdbcJar`.
      DONE - `ojdbc11.jar` under `sqldeveloper-24.3.1.347.1826-x64`, with
      `database.javaExe` pointed at SQL Developer's own JRE (Java 17.0.13),
      which ojdbc11 requires. Verified 2026-08-06: the driver loads, runs the
      Java-6 `DbCheck.class`, and reaches the instance -
      `jdbc:oracle:thin:@//10.48.22.178:3105/ORAT` returns ORA-01017 for a
      bogus user (not ORA-12514), so the listener resolves `ORAT` and hands
      off. `Test-DbCheckAvailable` is now true, so Verify-Ids takes the JDBC
      path rather than offline mode.
      The `PCS_RO` credential is now proven too: `Verify-Ids -Mode PreFlight`
      returns "all checks passed" against the live database. Getting there
      needed the BOM fix above AND repointing the config at `COMM_DTL` - the
      first ORA-01017 was the BOM, the following ORA-00942 was `SHPM_T` not
      existing.
- [x] **Confirm the embedded classes** on the AVD: `java\Bootstrap-AVD.ps1`
      (MqPut) and `.\Install-DbCheck.ps1` (DbCheck). DONE, verified
      2026-08-06: both classes present at major version 50.
      `Bootstrap-AVD.ps1 -VerifyClasspath` matched 85 jars on the com.ibm.mq
      PATH rule and **found `connector.jar`**; the MQ Explorer JRE reports
      IBM J9 1.6.0. `stlsg182:1414` and `10.48.22.178:3105` both reachable.
- [x] Diff a real ADD against a real MODIFY for the same shipment.
      DONE 2026-08-06 across all five same-shipment ADD/MODIFY pairs
      (one per export that carries an ADD and a MODIFY for the same shipment).
      **Result: there is no operation-semantics field.** Not one pair differs
      by a flag marking the message as an ADD versus a MODIFY - every single
      differing byte is business data (dates, origin, destination, non-alc,
      commodity, shipping mode, PDCN units). There is no `UPDATE_FLAG`.
      So `config.json fieldDefaultsAdd` correctly stays **empty**, and no
      `record-baseline-add.txt` is needed: `ADD` vs `MODIFY` is carried
      entirely by the envelope's `<Action>` element.

## Open questions - ask the owner, don't guess

- **Should `expected_status` check `COMM_STAT_CD` values (e.g. `SNT`) rather
  than existence?** Today it is PRESENT/ABSENT on `COMM_DTL.MSG_ID` because
  `DbCheck.java` only reports FOUND/MISSING per id. A value check needs
  DbCheck to select and print a second column: Java 6 source change, compiled
  off-box, re-embedded via `Install-DbCheck.ps1`, plus offline-SQL and
  read-back support. Also decide what `S07_NEVER_ADDED` should expect - see
  the 2026-08-27 status note on why `ABSENT` there is probably wrong.

- **Verification no longer proves a shipment landed - ACCEPTED.** `PCS_RO` can
  only see the PCS communication tables, so `Verify-Ids` proves PCS received
  the message and forwarded it, not that TMS created a shipment. The owner
  accepted this rather than chasing a TMS grant. In its place the evidence
  trail is `Report-ShipmentIds.ps1`: every id ever used, what test it served,
  which queue side, whether it reached MQ, and whether it now EXISTS in the
  database. Not a substitute for TMS visibility - be clear about that when
  reporting results.
- ~~Which format belongs on the MQ queue?~~ **ANSWERED 2026-08-06: XML.**
  The owner confirmed the `<LegacyData>` XML form is correct. The flat
  `SSM,ITM,MODIFY#<record>` seen on `COMM_DTL_MSG` REC rows is an internal PCS
  representation, not what goes on the queue. No change needed.
- **Is `legacyIdPrefix` always exactly one zero?** Verified on live SSM->ITM
  traffic and consistent with every sample's record offset 1 being `0`. If a
  shipment ever appears whose record starts with something else, the prefix
  becomes a per-record value rather than a constant and this needs revisiting.

- **A third action exists: `DELETE`.** Two of the six real exports end with a
  `<Action>DELETE</Action>` message (in the `MULTI` and `SINGLE` exports,
  each naming its own shipment). In both cases the DELETE targets a
  DIFFERENT shipment from the ADD/MODIFY sequence before it, and the record
  is a normal 3341-char record. Nothing in this harness supports DELETE:
  `config.json envelope` has only `actionAdd`/`actionModify`, and
  `scenarios.csv` has no way to ask for one. Decide whether DELETE belongs in
  the comparison matrix; if so it needs an `actionDelete` in config plus a
  `delete_fields`-style column, which IS a code change and so needs thinking
  about against the "adding a scenario is a row, never a code change" rule.
- **`STATUS_TEXT_226` (226,10) is wrong and currently dangerous.** Its offset
  was guessed from its name. `COMMODITY_TEXT` provably occupies 223-230, so
  226-235 overlaps it - writing `STATUS_TEXT_226` would corrupt the commodity.
  No real sample shows a distinct field there; the region is just
  COMMODITY_TEXT's padding tail. It is marked `SUSPECT-OVERLAPS` in
  `fieldmap.csv` and must not be used. It was left in the map only because
  `Quick-Test.ps1 -StatusText226` and `tests/00-Baseline.Tests.ps1` reference
  the name. Either identify what it really is, or drop the field and its
  Quick-Test switch.
- ~~**The test suite mutates the REAL `state/next_id.txt`.**~~ **FIXED
  2026-08-28** by giving `Quick-Test.ps1` a `-StateDir` parameter and pointing
  `tests/08` at a sandbox. The live watermark sits near the top of its band
  (earlier suite runs pushed it from 10450003 to ~95000137) but nothing was
  ever sent from those ids, and no further suite run will move it. Reset it by
  hand if the band matters.

- ~~**Which `required_status` does each scenario actually need?**~~
  **ANSWERED 2026-08-28: the question was wrong.** There is no single status
  per scenario - every scenario runs against every settable status, and
  `applicable_statuses` narrows only the ones that are genuinely unique to
  one. All 8 shipped rows leave it blank, meaning all four.

- **Are any of the 8 scenarios actually unique to one status?** All of them
  currently run against all four, which is the safe default but may be more
  than is meaningful - a "MODIFY for a never-added shipment" case may not
  need testing at four different statuses. Worth a pass by the owner to set
  `applicable_statuses` where a scenario only makes sense somewhere specific;
  it would cut the matrix from 32 cases without losing coverage.

- **`SECOND_NUM` (offset 10, 8 digits): meaning unknown.** It varies per
  shipment in the samples. If it must be unique, synthetic shipments currently
  all share the baseline value. `fieldDefaults` deliberately leaves it alone;
  override per scenario with `SECOND_NUM=...` once its meaning is known.
- **`DATE_197`: should it track the pickup date, be today, or stay put?** It
  moves on some MODIFYs and not others in the samples. Current behaviour
  (carried over from Quick-Test build 3): it tracks `-PickupDate` when dates
  are stamped, and an explicit `-MessageDate` always wins. The batch harness
  does NOT touch it unless a scenario sets it.
- **Internal layout of PDCN slots whose segment type is not `139`** (`115`,
  `111`, `118`). Only whole-slot fields (`PDCNn_SLOT`) are safe for those.

## Nice-to-haves (not started)

- ~~Comparison reporter (LA vs WM)~~ **WITHDRAWN 2026-09-03** - the owner does
  not want the LA-vs-WM comparison.
- [ ] Datadog correlation helper: join `runlog.csv` to a Datadog CSV export on
      `LegacyShipNum` + UTC time window.
