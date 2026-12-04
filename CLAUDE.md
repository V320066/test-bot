# Claude Code guidance for this repo

Read `CONTEXT.md`, `TODO.md` and `SCENARIOS.md` before changing anything.
They record decisions already made, with reasons. Don't re-derive them.

Hard rules that are easy to trip over:

- **Everything must stay PowerShell 5.1 compatible** (the AVD target): no
  ternary, no `??`, no `-AsHashtable`, no 3-arg `Join-Path`. UTF-8-no-BOM
  writes go through `UTF8Encoding($false)`, never `-Encoding UTF8`.
- **Record dates are `yyyyMMdd` (year-month-day) - proven by the system under
  test, not assumed.** A brief switch to year-day-month (from a mistaken
  brief) made the Logic App fail on `2026-14-09T06:00:00`; do not repeat it
  without evidence of that kind. The four 14-char stamps at 49/63/77/91
  (pickup earliest, pickup latest, delivery earliest, delivery latest) and
  `DATE_197` all use it. Format and parse ONLY through `ConvertTo-HarnessDate`
  / `ConvertFrom-HarnessDate` and `config.record.dateFormat` (Quick-Test,
  being self-contained, carries the same literal). Do date arithmetic on
  `[datetime]` and format the result; never on the digits. `DATE_197` (the
  pull date) is derived from `PICKUP_DATE_1` by `record.derivedFields`.
- **The whitespace inside the record is data.** Never trim, collapse, or
  reflow anything between `<Data>...</Data>`. Records are extracted with a
  regex, never an XML parser. Payload files: UTF-8, no BOM, no trailing
  newline.
- `templates/record-baseline.txt` is **gitignored - it is data, not code.** It
  holds a real shipment record, so it never goes to a remote. A fresh clone
  bootstraps with `tools/New-SyntheticBaseline.ps1`. Same for `samples/` and
  `Payloads/` (raw exports).
- `templates/record-baseline.txt` is now a REAL record (imported 2026-08-06).
  Real exports hold SEVERAL messages per file and `Get-PayloadRecord` takes the
  FIRST `<Data>` match, so always `tools/Split-Samples.ps1` before
  `Import-Sample.ps1` - otherwise you silently import the ADD.
- Tests must not hard-code baseline VALUES (origins, PDCN units). The baseline
  is real data now and will change again; assert shape and derive expected
  values from the baseline itself.
- The `.java` files must stay Java 6 (no generics/diamond/try-with-resources/
  multi-catch/lambda/nio); they compile at class file major version 50 via
  `java/Build-Embed.ps1` with a JDK 8-11. `java/DbQuery.java` is additionally
  **source-launched** at run time under SQL Developer's Java 17 (the AVD has
  no javac, but that JRE carries `jdk.compiler`) - keep it a single file with
  no dependencies beyond `java.sql`, and keep it SELECT-only.
- **The WM and ASB routes get interchanged on the queue manager, so the
  Azure rule set is a PROFILE that one config line assigns to a queue**
  (owner, 2026-10-12: "someone changed the asb and wm queue and
  interchanged them"; 2026-10-13: "make it easier to change queues
  properties between wm and asb as they get interchanged a lot - make sure
  all properties are properly interchanged"). The LABELS never move: WM is
  always `PCS.WM.I2.PAYLOAD` and ASB always `PCS.WM.I2.PAYLOAD_ASB`, as the
  queue manager names them (the 2026-10-12 cut swapped the names in
  `routing.queueLabels` instead, so "ASB" in the Queue box sent to the
  plain queue with the Oracle / SOAP rules and every WRS push failed by
  name - `run-20261013-140152`; never again). Every by-queue map -
  `loadDatabase.byQueue`, `statusApi.byQueue`, `database.byQueue`,
  `timing.addSettleByQueue` / `addSettleMinimumByQueue` /
  `modifySettleMinimumByQueue` / `afterLastModifySettleByQueue` - is
  keyed by the profile name
  **`AZURE_TMS`** (the Azure SQL TMS, the APIM JSON status API with its 2 s
  push gap, the 95 / 100 / 100 s waits), and `routing.queueProfiles`
  (`queue name -> profile`) says which queue carries it: lib
  `Get-QueueProfile` / `Get-QueueRuleKeys` / `Find-QueueRuleEntry` look a
  queue up by its profile first, then by its own name (an entry keyed by a
  queue name still works). **To interchange: `powershell -NoProfile -File
  tools\Swap-WmAsbQueues.ps1`** (a toggle; `-Queue WM` / `-Queue ASB` puts
  the profile on a named side, `-Show` prints where it is, `-WhatIf` writes
  nothing) - it edits exactly that one line, so every property moves
  together by construction. The UI's Queue box shows the profile in
  brackets on the queue that has it. Tests derive the carrier with
  `Get-AzureQueuePair` and never pin WHICH queue by name (`tests/18`); a
  swap breaks no test. `Verify-Ids` / `Probe-LoadDb -Queue` on an OLD run
  resolve its manifest's queue name against the rules as they stand now -
  check an old run with the profile where it was when the run was sent.
  From 2026-10-12 to 2026-10-13 the Azure TMS was fed from
  `PCS.WM.I2.PAYLOAD_ASB` (proved against both databases on 2026-10-13:
  WM's shipments in Oracle only, ASB's in Azure SQL only); **since
  2026-10-14 it is fed from `PCS.WM.I2.PAYLOAD` again** (owner: "back to
  normal which was there last week"; proved the same day - 45 SSM
  MODIFYs put on WM created 45 shipments in Azure SQL and touched nothing
  in Oracle, TODO 2026-10-14) and the profile is on WM. **A bare MODIFY on
  the Azure route CREATES the shipment** (same proof) - and the Azure
  non-prod TMS is refreshed from time to time (every S950* shipment it
  held on 2026-10-08 was gone on 2026-10-14), so "the id exists" must be
  proved in the database the queue feeds TODAY, never from a run's
  history. **A run whose pushes need a call
  its queue's status API cannot make is refused by name at Generate,
  BEFORE any id is allocated, and again at Send before the first ADD**
  (`run-20261013-144723`: four WRS cases on WM, 3 of 4 failed at
  "setLoadToPlanned has no SOAP envelope" after the ids and the settle
  were spent; `run-20261013-152009` burned four more before the Send-side
  check caught it): `Get-StatusApiOperationGap` in `lib/StatusApi.Common`
  (over `Test-StatusApiOperationAvailable` /
  `Get-QueuesWithStatusApiOperation`), called by Generate-Payloads after
  the plan and before `Reserve-ShipmentIds` and by Send-Payloads right
  after the secret check; the message names the queue that can (`-Queue
  ASB`) and the swap command. The UI's Modify Non-SSM mode moves the
  Queue box to that queue by itself.
- **A queue can carry its own database, and the Azure-fed queue does**
  (owner, 2026-09-30): its ADDs land in the Azure SQL TMS
  (`bg18ts2tmdb`, SQL Server authentication), not the Oracle one -
  `config.loadDatabase.byQueue.AZURE_TMS` (keyed `PCS.WM.I2.PAYLOAD` until
  2026-10-13), merged over the section by `Resolve-HarnessConfigForQueue`
  for the queue carrying that profile (Send-Payloads once per run,
  Verify-Ids per id's queue, `Probe-LoadDb -Queue`); the same `byQueue`
  shape exists on `database` and `statusApi`. Engines:
  `type` oracle (default), sqlserver, mysql - `Get-DbJdbcUrl` /
  `Get-DbJdbcJar`; **sqlserver runs through .NET SqlClient** (no jar, no
  JVM: `Invoke-SqlServerQuery` speaks DbQuery's COLS/ROW/END protocol, one
  open connection is the run's "server"). Password by
  `<credentialTarget>_PASSWORD` or Credential Manager (`TMS_WM_DB`, stored
  2026-09-30). Java untouched. A byQueue entry with a blank host (blank
  baseUrl for statusApi) is a template and is ignored.
- **The Azure-fed queue's status API is JSON, not SOAP** (owner, 2026-10-05:
  "it needed json api calls instead of soap calls"). `statusApi.byQueue
  .AZURE_TMS` (keyed `PCS.WM.I2.PAYLOAD` until 2026-10-13; the queue that
  carries it is `routing.queueProfiles`' call) is the non-prod Azure APIM `transportLoadUpdates`
  endpoint with `protocol: json`, its own secret (`TMS_APIM_KEY`, env var
  or Credential Manager, sent as `Ocp-Apim-Subscription-Key`, never Basic
  auth) and one request template per operation under `json.templates`
  (returnToOpen = OPEN, tender = TENDERED, tenderAccept = the accept step),
  copied from the owner's brief. The `%2F` in the path is the route - keep
  it. Placeholders (`{{loadId}}`, `{{planId}}`, `{{carrierId}}`) are whole
  string values substituted by walking the structure
  (`New-StatusApiJsonBody`), never by editing JSON text; arrays stay
  arrays. The transition map, carrier-from-the-load, `SystemPlanID` 9999
  and the `CUR_OPTLSTAT_ID` poll as the only proof are shared with SOAP;
  only the body and headers differ (`Invoke-StatusApiRequest -Protocol`).
  A non-2xx is the failure with its body verbatim; a 4xx is not retried.
  **APIM answers HTTP 200 to a refusal**: a body whose
  `applicationResponseStatusCode` is ERROR is a rejection
  (`Get-StatusApiJsonBodyError`), failed at once with every message
  verbatim and never retried - a 2xx alone proves nothing, as on TS1.
  **The tender template sends `AUTOACCEPTCTRL_FALSE`, not the brief's
  `AUTOACCEPTCTRL_NULL`**: NULL let every NAFL / HJCS load auto-accept
  (run-20261005-193738). **The WM ADD minimum (95 s since 2026-11-05, 140 from 2026-10-05) also governs the wait
  before the setup round** (five DD loads whose second stop arrived
  150-215 s after the ADD were at OPEN before any push), and a load found
  OFF the walk's ladder (OPEN when a tender is wanted) fails by name with
  nothing sent - never tendered "to see".
  The shipped section (ASB, LA) stays SOAP and nothing about it moved.
  Change a template in config, never in code; `tools/tms_load.py` is the
  owner's standalone Python CLI for the same four calls. **All three
  transitions are verified live on this path (2026-10-05 evening: OPEN,
  TENDERED, TENDER_ACCEPTED, each confirmed by the WM database poll)**; the
  key is stored as Credential Manager `TMS_APIM_KEY`. Send-Payloads
  resolves the status API secret BEFORE the first ADD and stops with
  nothing sent when it cannot - never a prompt mid-run.
- **Two databases, never confuse them.** `config.database` is PCS (ORAT,
  `PCS_RO`, the `COMM_*` message log). `config.loadDatabase` is the TMS load
  database (SID `ABIQATM`, `SUPPORT`) where `LD_LEG_ID`, `CUR_OPTLSTAT_ID`
  and `CARR_CD` live. Credentials are `TMS_DB` and `TMS_LOAD_DB` respectively.
  Every load-side read goes through `Invoke-DbQuery` with a bind; never
  interpolate a value into SQL text.
- **Owner decisions 2026-09-03:** no LA-vs-WM comparison (WM matrix is the
  deliverable), and DELETE is out of scope for the REGRESSION registry.
  Don't reopen either. **Since 2026-10-27 DELETE exists for PERFORMANCE
  runs only**, as TU-sheet rows sent to existing shipments the database
  holds (DELETE_SSM, DELETE_NONSSM - see the TU kinds bullet); the
  regression registry still has no DELETE scenario and no `actionDelete`.
- **No `.GetNewClosure()` in `lib/` code that calls other lib functions.** A
  closure's scope chain is module -> global, so it cannot see functions
  dot-sourced into a script's scope, which is how `& .\Script.ps1` and the
  UI's runspace load the libraries. `powershell -File` hides the bug by
  putting the libraries in the global scope, so the test suite alone will
  not catch it. Park state in a `$script:` registry and hand out unbound
  scriptblocks instead (see `New-LoadDbReaders`); `tests/15` has an
  isolated-runspace test that reproduces the real launch shape.
- Never weaken `Test-Payload.ps1` or the guardrails listed in CONTEXT.md.
- Adding a scenario must remain a `scenarios.csv` row - never a code change.
  **Since 2026-09-06 the rows are GENERATED**: the owner pastes real payload
  pairs into `scenarios-template.xlsx` (gitignored) and
  `tools/Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force`
  rewrites the registry (`-SetupWithAdd` since 2026-09-24, see the two-stop
  bullet below); `tests/16` fails if the CSV drifts from the sheet, so don't
  hand-edit it. A byte the sheet changes outside `fieldmap.csv` fails the row
  with its offset - map the field, never guess. Two data sheets since
  2026-09-07: `FILL IN HERE` (same destination, ADD + 1-2 MODIFYs) and
  `DESTINATIONS` (different destination, ADD + 2-5 MODIFYs,
  `modify_payload`..`modify5_payload`); the tool reads both into ONE CSV.
  **A third since 2026-09-29: `Sheet1`, the NORMAL-FLOW sheet**
  (`-NormalFlowSheets`, group `normal flow`): its rows are always ADD,
  status push, then MODIFY(s) - never a setup message, whatever
  `-SetupWithAdd` / `-SetupAllOn` say (a row named `*LOAD*SEQUENCE*` is the
  same by name on any sheet, `-NormalFlowOn`, 2026-09-30) - and **a Sheet1 row named like a
  row on an earlier sheet REPLACES it** (same id, same position; owner:
  "dont create a new load sequence, replace the 40 with the 27"). That is
  how `S27_LOAD_SEQUENCE` became the owner's new pair (ADD, then ONE
  MODIFY adding stop 2: "first send add then change operational status
  and then send modify"), `S23_PDRY_SWAP_PDCN_DRY_REFER` (a new pair) and
  `S22_PDRY_SWAP_PDCN_REFER_DRY` (a SYNTHETIC mirror of the S23 pair the
  harness built at the owner's request - the only row that is not a real
  export; swap it for a real one when there is one); the old FILL IN HERE
  rows are dropped. A replacement KEEPS the replaced
  row's statuses (and description body) unless its own cells say
  otherwise - the PDRY rows stay TENDERED / TENDER_ACCEPTED ("i dont want
  pdry in open and planned"). Owner rule: a new pair for an existing test
  REPLACES it, never a new test case; Load Sequence stays as it is.
  A case is ADD then up to five MODIFYs (`MODIFY`, `MODIFY2`..`MODIFY5`,
  columns `modify_fields`..`modify5_fields`, each stacking on the last) -
  never hard-code the list, use `Get-HarnessMsgTypes` /
  `Get-HarnessModifyMsgTypes`. **Dates come from the policy, not the sheet,
  EXCEPT on the `DESTINATIONS` sheet (2026-09-22): there each MODIFY keeps
  the sheet's day offsets from its ADD** - the second stop delivers a day
  after the first, the third five days - because that is what the owner's
  exports and real traffic carry, and flattening it is what made the second
  stop fail to attach. `-SheetDateOffsets @()` turns it off; do not.
- **Same-day delivery is valid** (real traffic proves it); only delivery
  BEFORE pickup and past dates are date-rule violations.
- **MESSAGE FAMILIES (owner, 2026-10-06: "i wanna add another set of
  regression testing - modifynonssm ... modify non ssm is different
  workflow"). A family is one message shape** - envelope (or none), field
  map, baseline, where the shipment id sits and how wide it is, its own id
  band and watermark file, how the TMS keys the shipment, where an ADD
  lands and whether it is ever pushed. `config.families` names `WRS`
  (SenderID WRS, a 194-char `<Data>` record whose 8-digit number starting
  with 2 is the FIRST field, `fieldmap-wrs.csv`,
  `templates/record-baseline-wrs.txt`, stored as `SHPM_T.SHPM_NUM =
  W<id>_1`) and `WMS` (an RMRLoadDetails XML with no PCSHeader: the whole
  860-char message is the record, `recordIs: payload`, the attributes are
  fixed-width fields in `fieldmap-wms.csv`, the 6-digit `RMRKey` is the
  id, `SMTStatus` NEW / MODIFIED is the action - `actionField` - stored as
  `R14<id>`, the BLDV prefix - R90 for the GRAN payload the sheet carried until 2026-10-08). **Both land at OPEN** (`addLandsAt`,
  probed on the owner's own sends W25575671_1..76 and R90639829, all at
  300) **and since 2026-10-08 are PUSHED from there to all four statuses**
  (owner: "for modify non ssm testing only open is getting tested for
  regression testing - i want all status"): the transition map is keyed
  by where the load STARTS (`Get-StatusTransitionPlan -FromStatus`,
  `Set-ShipmentStatus -FromStatus` = the family's `addLandsAt`), so from
  OPEN the ladder is OPEN -> PLANNED (`setLoadToPlanned`, the APIM JSON
  template that was carried unused) -> TENDERED -> TENDER_ACCEPTED, OPEN
  itself needing no call; the carrier is read AFTER the planning step and
  before the tender (an OPEN load has none), still never defaulted; SSM
  starts at PLANNED and nothing about its walk moved. **On a SOAP queue
  `setLoadToPlanned` is the operation `config.statusApi.operations
  .setLoadToPlanned` names, and nothing else** (owner, 2026-11-02:
  "modify non ssm for asb queue is not working use the soap calls we use
  for modify and follow the same rules as wm queues in terms of carrier
  id"): `element` / `operationName` like `returnToOpen`, an optional
  `envelope` (lines, `{{element}}` `{{operationName}}` `{{loadId}}`
  `{{planId}}`) replacing the built-in LoadPlan body; the walk, the
  carrier read after the planning step, the WMS NFIL and the WENL
  fallback are the one `Set-ShipmentStatus` for both protocols. **The name
  is NEVER guessed** (TS1, 2026-09-03: "Operation name ... is not
  defined"): with `operationName` blank the SOAP side cannot plan a load
  and Generate / Send / the UI refuse or redirect such a run by name as
  before; `tools\Probe-StatusApiOperation.ps1 -For setLoadToPlanned`
  (dummy load id) finds it, then it goes in config - shipped BLANK on
  2026-11-02 because TS1 stopped answering that afternoon (TODO). Do not
  fetch `?wsdl` to find it: two tries got HTTP 524 and the service timed
  out on every call for 10+ minutes after. `statusPush false` still means "verified at `addLandsAt` with
  `Set-ShipmentStatus -VerifyOnly`, one status, no call" for a family that
  must never be pushed - neither shipped family uses it now. Send-Payloads
  builds one reader set per family (`Resolve-HarnessConfigForFamily` swaps
  the key), pushes each case up from its landing status, gates the MODIFY
  on the push, and reads the status after the MODIFY as for any case. The
  first live walk from OPEN is still owed (TODO 2026-10-08): whether
  `setLoadToPlanned` puts a carrier on a WRS / WMS load is the open
  question, and a load it leaves carrier-less fails the TENDER_ACCEPTED
  case by name at PLANNED. **(Answered the same evening: run-20261008-212802
  reached all four statuses on 16 WRS cases - `setLoadToPlanned` plans
  the load AND assigns the carrier; HJCS SLPR-DRY / WENL T-TR.)** **The
  leg readers keep only rows whose suffix matches
  `loadDatabase.legsRowPattern`** (section default `^\d+_\d+$`, the SSM
  `S<id>_<n>_<m>` shape; per family under
  `config.families.<name>.loadDatabase.legsRowPattern`: WRS `^\d+$` for
  `W<id>_<n>`, WMS `^(_\d+)?$` for `R14<id>`; `Test-LoadDbLegRow`). Until
  2026-10-08 the SSM shape was hard-coded, so every WRS / WMS row was
  dropped: Legs 0 and the Changes cells blank on every non-SSM case while
  the rows sat in SHPM_T (owner: "i can see the fields empty for after add
  and after modify in non ssm modify"). A new family with its own leg
  shape sets the pattern in config, never in code. **The WRS lane is the
  SSM lane reversed** (owner, 2026-10-08: "the origin and destination
  interchanged accidentally when adding payloads"): a trade return runs
  customer -> brewery, and TMS stores the 5-digit code at offset 31 as
  `FRM_SHPG_LOC_CD` and the brewery code at 27 / 40 as `TO_SHPG_LOC_CD`
  (probed on W28000053_1). `fieldmap-wrs.csv` therefore names them
  `ORIGIN` and `DESTINATION_1` / `DESTINATION_2` (the `changeFacts`
  origin / dest groups list those names), NOT the SSM `ORIGIN_1` /
  `DESTINATION` - the names the 2026-10-06 map copied from the SSM
  layout said the opposite of what TMS does. The sheet's "Origin Change"
  / "Destination Change" rows are still named the wrong way round
  (S02 moves the brewery code = the TMS destination; S03 the customer
  code = the origin); the harness reports what TMS holds, the names are
  the owner's to swap on the sheet. SSM is the default
  family, built from the shipped keys - nothing about the SSM registry
  moved except a blank `family` column at the end of every row. The
  non-SSM rows live in THEIR OWN registry, `scenarios-nonssm.csv`
  (`config.registries.modifyNonSsm`), generated by
  `tools/Import-ScenarioSheet.ps1 -SheetName 'Modify Nonssm' -OutPath
  scenarios-nonssm.csv -Force` (`-SheetFamily` / `-FamilyByName`: the
  sheet is WRS, its `*WMS*` row WMS; the sheet's columns are Test Case /
  ADD / Modify / Notes), with the sheet's dates kept RELATIVE to the ADD's
  earliest date (`{{TODAY+n}}`, `{{TODAY+n|ddMMyyyy}}` for the WMS
  day-month-year fields - the `kind` column of a field map) and none of the
  SSM-only rules (origin destinations, lane rules, stop-adds, setup, the
  pull / date policy). The family baselines are DATA (gitignored,
  `templates/record-baseline*`): the import tool writes a missing one from
  the sheet's first ADD of that family; tests use the SYNTHETIC fixtures
  under `tests/fixtures/family-*`. Ids: WRS 28000001-28999999
  (`state/next_id_wrs.txt`), WMS 800001-899999 (`state/next_id_wms.txt`),
  never the SSM pool; PreFlight / PostRun check each id with its family's
  key. The UI's third mode, **Modify Non-SSM**, switches the test cases
  page to that registry and runs the same scripts through the same gate
  (`Run ADD + Push Status`, then `Send MODIFY`) - a matrix of its rows x
  the four statuses, like Full regression. `tests/17` pins all of it,
  `tests/16` the registry against the sheet. Generalise, never special-case:
  a new shape is a `config.families` entry + a field map + a baseline.
- **Since 2026-09-24 the second stop of a `DESTINATIONS` (DD) row is a SETUP
  message: sent in the ADD phase, BEFORE the status push, with the sheet's
  Action (MODIFY)** - the owner's decision after the database fact of
  2026-09-22 (a stop sent after the push to TENDERED / TENDER_ACCEPTED
  never creates its `SHPM_T` `_2_1` row; at PLANNED / OPEN it always
  did). The registry is generated with `-SetupWithAdd` (`setup_actions=
  MODIFY` on the 12 DD rows, manifest `Phase=SETUP`) and `tests/16`
  derives it the same way. The send shape is ADDs, `timing.setupGapSeconds`
  (60 s since 2026-09-30, owner: "increase after time to 60 secs"; 30 s
  from 2026-09-24: "send modify after 30 secs"), setup round,
  settle wait (120 s), pushes - **never a setup right behind its ADD**, and
  **never Action ADD** (`-StopAddAction ADD`): the 2026-09-14 shape that
  did both dropped every DD load to OPEN on `run-20260915-032955` and
  failed 36 cases. What a TENDERED DD case now tests is "modify a two-stop
  tendered load", not "add a stop to a tendered load". **The DD
  load-sequence row (`S39_DD_LOAD_STOP_SEQUENCE`) is the NORMAL flow since
  2026-09-30 evening** (owner: "send add then do operational status change
  then send all the modify in modify stage after operational change phase
  together with other modify"): ADD, push, then its MODIFY (stop 2) and
  MODIFY2 (stop 3) in the MODIFY rounds with everyone else. The import
  tool's `-NormalFlowOn` (default `*LOAD*SEQUENCE*`) makes a row the
  normal flow BY NAME on any sheet, and `-SetupAllOn` is empty by default.
  From 2026-09-24 evening to then it sent EVERY MODIFY as setup ("send all
  add, then modify, wait again, then the 2nd modify, then the push" -
  `-SetupAllOn '*LOAD*SEQUENCE*'`; `S27_LOAD_SEQUENCE` likewise until
  2026-09-29, when the owner replaced it from `Sheet1`); the loader still
  allows `setup_actions` to cover every MODIFY, the sender still sends
  setups in rounds by kind with `timing.setupGapSeconds` between (ADDs,
  60 s, all setup MODIFY, 60 s, all setup MODIFY2, then
  `timing.setupSettleSeconds`, pushes), and an all-setup case still gets
  its **status after MODIFY** at the end of the MODIFY phase (2026-09-30,
  `Get-AllSetupClosers` - before that S39's after-MODIFY columns were never
  filled) - none of which the shipped registry uses now. **Four minutes after the setup
  round before the push, 100 s after each MODIFY round and 100 s after the
  last one, on WM and ASB alike** (owner, 2026-10-15: "in wm after each modify phase u can reduce time to 100 secs and in asb queue";
  2026-09-24: "wait 4 mins after you send modify, in a single test and in
  regression testing"; 2026-09-30: "reduce time from 240 secs to 150 secs
  after each modify phase in regression testing", then "increase time after
  the whole regression testing is done, make it 260 secs"): `setupSettleSeconds`
  240, `modifyRoundGapSeconds` 100, `afterLastModifySettleSeconds` 100 (150 /
  260 until 2026-10-15), under their OWN regression floor
  `timing.modifyRegressionMinimumSeconds` (100, `Get-RegressionFloorSeconds
  -Key`) - the 150 s `regressionMinimumSeconds` keeps the ADD-side waits -
  for the regression run.
  **A SINGLE TEST waits 60 s after each stage** (owner, 2026-09-29: "wait
  60 secs in single tests after each stage - after all adds 60 secs and 1
  stage of modify again wait 60 secs"): a run whose manifest holds exactly
  ONE test case (one scenario at one status - the UI's Single test mode)
  uses `timing.singleTestSettleSeconds` (60) for the settle after the
  ADDs, the MODIFY round gap and the after-last-MODIFY settle
  (`Get-SingleTestSettleSeconds` in Send-Payloads); any run with more
  cases keeps the regression waits. **Except on the queue carrying
  `AZURE_TMS` (WM today): exactly 95 s after the ADDs, single test AND
  matrix** (owner, 2026-11-05: "reduce time in single test from 140 secs
  to 95 secs and regression testing" - `timing.addSettleByQueue`
  `AZURE_TMS` 95, a VALUE that REPLACES the single-test 60, the shipped
  120 and the 150 s regression floor at the ADD settle, applied after
  them and before the per-queue minimum, which is 95 too; never after a
  setup round - the 240 s setup settle stands - and not at the setup gap,
  where only the minimum still raises a single test's 60 to 95 and a
  matrix keeps 150; ASB / LA unlisted keep 60 / 150), **and at
  least 100 s after a MODIFY (between
  rounds and before the status read; 140 from 2026-10-05: "140 secs after
  each after modify phases", 240 before; 100 since 2026-10-15), single test
  and matrix alike; and since
  2026-10-05 evening the WM queue has its OWN after-last-MODIFY wait,
  	iming.afterLastModifySettleByQueue 100 (150 until 2026-10-15), replacing the shipped value, itself 100 now -
  owner: "after modify i need to only wait 150 secs ... for
  pcs.wm.i2.payload queue only"; and since 2026-10-08 a message FAMILY
  has its own, `timing.afterLastModifySettleByFamily` (WRS / WMS 250,
  `Get-FamilySettleSeconds`), applied after the queue's value AND after
  the single-test rule - so a non-SSM run waits 250 s after its last
  MODIFY before the status read and the report, single test or matrix -
  owner: "after modify sent in non modify ssm wait for 250 secs then
  genrate report"; the floors still only raise it**
  (owner, 2026-09-30: "when in PCS.WM.I2.PAYLOAD after ADD we need to have
  160 secs wait even in single test, this is the minimum", then "increase
  wait time ... to 180 secs, and after modify keep at least 240 secs only
  for this queue"; 2026-10-05: "for this queue after add u will need to
  keep it to 300 secs", then "actually make it 400 secs", then - after the owner raised the
  Azure ingestion's capacity - "you can now decrease it to 200 secs", then "actually make it 140 secs";
  2026-11-05: 95, see above - a minimum under the 150 s regression floor
  can only ever show in a single test, which is why the 95 is ALSO a
  per-queue value) - `timing.addSettleMinimumByQueue` /
  `timing.modifySettleMinimumByQueue` (queue name -> seconds,
  `Get-AddSettleFloor` / `Get-ModifySettleFloor`), applied last so they
  only ever raise the wait; ASB and LA are not listed and keep the ordinary
  waits. **And in a REGRESSION run no
  stage wait is under 150 s** (owner, 2026-09-30: "even in the normal
  scenario in regression testing keep all timings which are less than 150
  secs as 150 secs"): `timing.regressionMinimumSeconds` (150,
  `Get-RegressionFloorSeconds`) raises the ADD settle 120 -> 150 and the
  setup gap 60 -> 150 when the run holds more than one case; the setup
  settle (240) already qualifies; **the two MODIFY-phase waits have their
  own floor since 2026-10-15**, `timing.modifyRegressionMinimumSeconds`
  (100, `Get-RegressionFloorSeconds -Key`, falling back to the plain key
  when absent), so the owner's 100 s after each MODIFY phase stands in a
  matrix on WM and ASB alike; the 5 s push gap is not a stage wait and is untouched; a single
  test keeps its 60 s. **Never after a setup round**: the
  first cut shortened that wait too and five DD single tests on
  2026-09-30 pushed a minute after the second-stop message and found ONE
  leg (at TENDERED the stop then never attaches) - `setupSettleSeconds`
  (240) stands whenever a setup message went out, `tests/15` pins it. Quick-Test's `-CheckAfterSeconds`
  defaults to **60** for the same reason (90 from the 2026-09-24 evening). A
  MODIFY phase with nothing to send is a notice, not an error. The
  2026-09-15 normal flow (second stop as a MODIFY after the push) is one
  switch away: regenerate without `-SetupWithAdd` and update the tests
  that pin the shape (02, 14, 16). The date policy on a setup row lands
  where the sheet moves the pickup pair (S31 / S32: MODIFY2), as before.
- **What TMS made of a load is READ and RECORDED, never judged**
  (2026-09-22): carrier, service (`LD_LEG_T.SRVC_CD` - the "service id"
  the owner reads in TMS), `NUM_STOP` and the legs (`SHPM_T` rows) go into
  `status-results.csv` / `status-after-modify.csv`, the regression CSV
  (`CarrierAfterAdd` .. `LegsAfterModify`) and the Results sheet through
  `Read-LoadFacts` and the `loadFactsSql` / `legsSql` config queries. A
  facts read that fails lands in Notes and never fails a case. **Since
  2026-09-30 the "Changes" cells** (`ChangesAfterAdd` /
  `ChangesAfterModify`, `Changes` on the two status CSVs, "Changes after
  ADD / MODIFY" on the Results sheet) show what the case changes as TMS
  holds it - ONLY the groups the case's own payloads change
  (`config.loadDatabase.changeFacts`: alc, origin, dest, pickup, delivery,
  commodity + service, weight), per leg when there are several, read by
  `legDetailsSql` (owner: "dont add all fields for all test cases - do the
  ones that change only"). Add a group in config, never in code. **The record
  DOES name the service** (2026-09-24 correction): bytes 216-220 are the
  equipment type (`1BVDP`, `1FCDT` - they land verbatim in
  `LD_LEG_T.EQMT_TYP`) and 221-230 the service code (`P-DRY`, `P-REEFER`,
  `T-DRY`); the fieldmap's `COMMODITY_CODE` / `SHIP_MODE_2` /
  `COMMODITY_TEXT` are pieces of those two tokens. Ours are byte-identical
  to the real exports there. No payload names a CARRIER; whether TMS
  commits the named service (`SCDS P-DRY`, Aug 4-21) or falls back to
  `SSM_DONOTUSE T-SSM` (every P-mode ADD since 2026-09-06, ours and
  anyone's) is the Logic App / TMS side - see TODO 2026-09-24.
  A pull-date MODIFY pins `DATE_197` at the ADD's
  value (real pull-date traffic never moves it); the derivation still applies
  everywhere else.
- **Load-database reads go through one DbQuery JVM per run**
  (`java/DbQuery.java --serve`, started by `New-LoadDbReaders`); every
  script that builds readers closes them in a `finally`
  (`Close-LoadDbReaders`). Status pushes run `statusApi.parallelPushes` at a
  time through runspace workers that call the same `Set-ShipmentStatus`; keep
  anything the workers need free of `$script:` state from the caller.
  **Shipped at 1** with `statusApi.pushGapSeconds` (5) between cases since
  2026-09-14 evening: the owner found 6 at a time caused errors in TMS.
  Don't raise it again without the owner asking. **Since 2026-10-05 the
  WM queue's byQueue entry carries its own pushGapSeconds (2)** - the
  shipped 5 s pause was 65% of a 17-minute status phase - and **the pause
  is taken only after a case that actually called the API**: PLANNED and
  refused cases leave nothing to space out.
- **A run is the MATRIX of scenarios x settable statuses.** One scenario at
  one status is one test case (`S03_ORIGIN_CHANGE@TENDERED`) with its own
  shipment id. `applicable_statuses` blank means all four.
- **Never default a carrier code.** `processTenderAccept` reads it from the
  load's own row and fails if it cannot - accepting against the wrong carrier
  is worse than not accepting. `SystemPlanID` is the constant 9999 and must
  never fall back to the load id. **A family may STATE its carrier** (owner,
  2026-10-08: "when pushing status for wms you need to give carrier code
  for wms as NFIL"): `config.families.WMS.statusApi.carrierCode` NFIL goes
  to `Set-ShipmentStatus -CarrierCode` on both push paths
  (`Get-RowCarrierCode`), the accept carries it as `carrierId`, the load's
  CARR_CD is not read, and the result's Note says "carrier NFIL stated by
  the caller". That is the owner's value for one family, not a default:
  the section has none, SSM and WRS state none and keep reading the load.
  Only the accept template names a carrier; the tender goes out as for
  every family.
- The registry is **WM only** by owner decision; `BOTH` still works but is
  unused, so the LA-vs-WM Comparison sheet is omitted from single-sided runs.
- Run the tests after changes: `pwsh -NoProfile -File tests/Run-Tests.ps1`.
  On Windows 9 tests fail on `.sh` stubs; that is environmental, not a
  regression. Anything else failing is.
- **Never put a path default of `(Join-Path $PSScriptRoot ...)` in a `param()`
  block.** `$PSScriptRoot` is empty while parameters bind under
  `powershell.exe -File`, which is how the runbook tells operators to launch
  these scripts. Default to `''` and resolve in the body. A test enforces it.

## The UI

```
ui\Start-Harness.cmd          <- launch it with this, not the .ps1
```

The `.cmd` exists because WinForms needs an STA thread and `powershell.exe`
defaults to MTA; it runs
`powershell.exe -STA -ExecutionPolicy Bypass -NoProfile -File ...\Start-Harness.ps1`.
If group policy blocks `-ExecutionPolicy Bypass` on a machine, say so rather
than working around it.

**The UI holds no business logic.** It calls the same scenario loader,
generator, payload verifier, sender, status API and reporter a headless run
uses, so everything it does is still doable from the command line. If
something needs adding, put it in the core and call it from both - a test
fails the build if the form starts calling `Set-RecordField`,
`Send-MqPayload` and friends directly.

**Manual step, at one of TWO stops (owner, 2026-09-30 / 2026-10-30):**
`config.manualSteps` has a list per stage, `beforeStatusPush` and
`afterStatusPush` (lib `Get-ManualSteps -Stage`, blank = both; records
carry `Stage`; `Format-ManualStepBanner` heads itself by stage). **The
PDRY step (set the carrier to SCDS and the service id to P-DRY in TMS) is
under `beforeStatusPush` since 2026-10-30** (owner: "pdry changes can
only be done in planned status and hence we need to wait after setup
messages") - it is shown at the STOP BEFORE THE PUSH below, while the
loads are still PLANNED; `afterStatusPush` (the Send MODIFY gate, where
it sat from 2026-09-30) is empty and still honoured. **An entry may name
the SERVICE the case's ADD record carries** (`service`, a wildcard over
bytes 221-230 - `config.manualSteps.recordService`; lib
`Get-RecordServiceToken` / `Get-ManualStepCases`, which Send-Payloads AND
the UI use to build the cases): the shipped list is three entries - PDRY
+ `P-REEFER` -> "Set CARRIER MATU, SERVICE ID P-REEFER, EQUIPMENT TYPE
1LARP", PDRY + `P-DRY` -> SCDS / P-DRY / 1BVDP, RDRY + `R-DRY` -> UP /
R-DRY / SLDR (owner, 2026-10-30 evening: "please also include R-dry test
cases - and also mention what to change to"). NOTE: TMS has NO MATU
P-REEFER rate on BLDV -> 21200 - the six reefer PDRY loads set to it in
`run-20261030-190459` were refused "Rating failed for Load" at the
tender; the values are the owner's, the rate is the TMS side's. The
banner is framed yellow-on-red with every matching case's ship id, load
id and record service; the UI shows a red notice above the gate plus a
red gate checkbox. The PDRY rows
themselves are pinned to origin BLDV (code BV) -> destination 21200 on
every message by the import tool's `-LaneRules` (default `*PDRY*`);
regenerate the registry after changing the rule. See SCENARIOS.md.

**THE STOP BEFORE THE STATUS PUSH (owner, 2026-10-30: "in regression
testing for modify after sending setup messages stop the process and ask
me to check then we can go ahead and change operational status and then
send modify").** A REGRESSION run (more than one test case) that sent
setup messages (the two-stop DD rows) or holds a `beforeStatusPush`
manual-step case (PDRY) ends its ADD phase right after the setup round,
BEFORE the settle wait and any push: `Send-Payloads` (`Invoke-PrePushStop`)
writes `out\<RunId>\check-before-push.csv` (per case: ship id, load id,
the status TMS holds NOW, stops, legs, setup sent, manual step - lib
`$HarnessPrePushCheckColumns` / `Format-PrePushCheckLines` /
`Get-PrePushCheckPath`), prints it with the banner, and stops. **The push
stage is `Send-Payloads -RunId <id> -MsgTypes ADD -Resume`**: nothing is
re-sent, the wait still owed since the run's last setup message is
finished (`Get-LastSentUtcFromRunlog` over runlog.csv +
`Get-RemainingSettleSeconds` - owner: "stop at once, finish the wait
after go-ahead", so the checking time counts), the check file is removed
as the pushes begin (its presence = "the push is owed"), every case is
pushed and the usual gate opens; then the MODIFY phase. The decision is
`Test-PrePushCheckWanted` (`config.prePushCheck.enabled`); **a single
test never stops** (owner's choice), nor a run with neither reason, nor a
dry run, nor the push stage itself (it sent nothing). The UI shows it as
a FIRST gate: the same box and button read "Push Status"
(`$sync['PushPending']`, `Show-PrePushCheck`, Phase `PUSH`), then "Send
MODIFY" as before. `tests/01`, `13`, `14` pin it. First live run owed
(TODO 2026-10-30).

**A SETUP CASE FOUND AT OPEN IS RE-PLANNED (owner, 2026-10-30: "DD setups
are gonna lead to it being in open so change to planned first and then
tender or tender accept and keep carrier code as wenl").** `run-20261030-
164849` (WM feeding Azure): all 33 two-stop DD cases at PLANNED /
TENDERED / TENDER_ACCEPTED were at OPEN before their push - the stop had
attached (3 stops, 2 legs) and TMS re-opened the load; byte-identical
payloads and the same timing had held PLANNED on 2026-10-23 (ASB), so it
is the TMS side. Now `Send-Payloads` (`Get-RowPushPlan`, both push paths)
starts the walk at OPEN for an SSM case that has a SETUP row in the
manifest, is pushed, is FOUND at OPEN by the pre-push status read, and
whose queue's status API has `setLoadToPlanned` (`config.statusApi
.setupCases.replanFromOpen`; a SOAP queue has it only once
`statusApi.operations.setLoadToPlanned` names the operation, else it
still refuses by name) -
setLoadToPlanned, then the tender / accept, the WRS / WMS ladder - and
the accept uses `setupCases.fallbackCarrierCode` (WENL) **only when the
re-planned load has no carrier** (`Set-ShipmentStatus
-FallbackCarrierCode`; the load's own CARR_CD is read first and wins -
WENL on T-DRY, NAFL on T-REEFER today; the Note says when the fallback
was used). A single-stop load at OPEN is still refused by name - a real
TMS fault worth seeing. The status found before the push stays in
`StatusAfterAdd` and the re-plan goes into the Notes - reported, never
hidden. Lib `Get-StatusApiSetupCaseRules`.

The window's whole purpose is the gate at the bottom: ADDs go out, you read
the interim report to check shipment ids against test names, you tick "I have
verified...", and only then does **Send MODIFY** enable. Don't add another
path to a MODIFY. The two-phase flow is `Send-Payloads -MsgTypes ADD` then
`-MsgTypes MODIFY,MODIFY2 -Resume`, both available headless - three stages
when the run stops before the push (above): `-MsgTypes ADD`, `-MsgTypes
ADD -Resume` (the push), then the MODIFYs.

**Three modes since 2026-10-06:** Full regression and Single test over
`scenarios.csv` (SSM), and **Modify Non-SSM** over `scenarios-nonssm.csv`
(`config.registries.modifyNonSsm`; the WRS / WMS families, whose ADD lands
at OPEN and is pushed from there to every applicable status - all four
since 2026-10-08 - so the Run button reads `Run ADD + Push Status` there
too).
The mode only decides which registry the list shows and which file
`Generate-Payloads -ScenarioCsv` gets; the gate and the scripts are the
same. A missing non-SSM registry leaves the mode off, with the reason in
the startup log.

**A fourth mode since 2026-10-14: Performance** (owner: "create in UI for
addssm, addnonssm, modifyssm and modifynonssm, where i can choose any one
of these and it will ask for number of shipments and then send that many
payloads for that in the queue i selected for performance testing
following the rules i gave like it should exist in db and select any add
or modify i have in our harness which only need one modify or add and the
create report to check before the modify the fields we usually check and
after modify what happened - after add and modify are sent wait for 120
secs"; same evening: "no sending adds - i want to do to existing
shipments the modify and modify non ssm and for adds send adds ... task 2
is adding 3 more to performance testing that is edi ... with which
operational status with in transit meaning 335 and what has to be changed
so take existing shipments change those field that is usually shipment
number and carrier code and then send them"). Pick a kind, a number of
shipments and the queue; **`New-PerformanceRun.ps1`** (root, headless too)
builds the run and nothing is sent until the usual scripts send it:

- **ADD SSM / ADD non-SSM** (`Get-PerformanceKinds`): N ADDs cut from the
  registry (`New-PerformanceRegistry`, lib: only rows that need exactly one
  ADD, no setup message, no manual step - `Test-PerformanceEligible` says
  why a row is out; the ticked rows are cycled, copies `<id>_P001`..,
  pinned to the landing status), `Generate-Payloads -RunKind PERFORMANCE`
  (manifest column `RunKind`), Test-Payload, PreFlight, the ADDs, the
  wait, each shipment verified in the database, report. No MODIFY phase,
  the gate stays shut.
- **MODIFY SSM / MODIFY non-SSM: NO ADD.** N shipments the harness created
  earlier (`Get-HarnessCreatedShipments`: every `out\*\manifest.csv` ADD,
  newest first, with the creating scenario's `fields` resolved AS OF the
  run's day) that EXIST in the database the chosen queue feeds, with a
  load, at `config.performance.kinds.<kind>.status` (SSM PLANNED, non-SSM
  OPEN - `Get-ExistingShipmentsFromDb`, `Select-ExistingShipments`, fewer
  than N = refused by name with the counts by status). Each gets ONE MODIFY:
  the creator's `fields` + the modify_fields of the MODIFY scenario(s)
  ticked in the window, cycled (`New-ExistingShipmentRegistry`: MODIFY-only
  rows with `modify_ship_id` - the generator draws NO id for such a row).
  The ADD phase of the window sends nothing: it lists the shipments
  (`existing-shipments.csv`) and opens the gate; Send MODIFY sends.
- **EDI kinds, one per KIND of `scenarios-edi.csv`** (`registries.edi`,
  generated by `tools\Import-EdiSheet.ps1` from the EDI sheet; a drift
  test in `tests/20`). **Since 2026-10-28 the rows of one flow SHARE a
  kind** (owner: "combine edi 214 both edi a and edi aa and for edi 990
  combine edi 990 a and edi 990 d ... sending them equally ... payloads
  are different check that and changes remains the same like shipment
  number and carrier id"): the registry's `kind` column, the payload's
  Action by default (`EDI_214` = EDI 214 A + EDI214 AA at IN_TRANSIT 335,
  `EDI_990` = EDI 990 D + EDI 990 A at TENDERED - the old single `EDI_990`
  row was the D, decline; A is the accept; `-KindOn` overrides by name;
  a registry without the column is one kind per row, as before). A run
  of the kind draws ONE pool of N shipments found in the database at that
  status with a carrier, ANY SSM-shaped key (`Get-DbShipmentPool`), and
  **deals them over the kind's rows in turn** (`Write-EdiRunFiles -Rows`:
  the first to the first row, the second to the second, ... - an equal
  share each, the first rows one more when N does not divide, the
  messages alternating in the send order, no shipment used twice); each
  message is ITS row's payload with the elements that row lists replaced
  by the shipment's number (Number, OrderNum) and carrier (ScacCd,
  EquipmentOwnerCd, AppSenderId - `config.performance.edi.elementSources`),
  nothing else (`New-EdiPayload`); each row keeps its own elements (the
  214 AA stamps OrderNum too). `Group-EdiRowsByKind` refuses a kind whose
  rows differ in status or Action, or two of whose rows carry the SAME
  payload byte for byte (import and kind-build alike). Manifest rows
  MsgType MODIFY, `PayloadKind` EDI, `Template` = the row's file under
  `templates-edi\`; **Test-Payload proves an EDI message against its own
  row's template** (`Test-EdiPayload`: byte-identical outside the listed
  elements, each carrying the shipment's value, well-formed). The UI's
  list page shows one line per row of the kind. Gate, then Send MODIFY.

- **TU kinds, one per ENABLED row of `scenarios-tu.csv`** (`registries.tu`,
  generated by `tools\Import-TuSheet.ps1` from the TU sheet; owner,
  2026-10-21: "picked, download and closed ... on already existing
  shipments but dont send add and scaled also dont send and also tender
  update - we did tender updates before"): TU_TENDERUPDATE (`TNRDUP`, at
  TENDERED - `run-20261009-051336` sent it at TENDERED and
  TENDER_ACCEPTED, the tender is outstanding at TENDERED), TU_PICKED,
  TU_DOWNLOAD, TU_CLOSED (at TENDER_ACCEPTED, the furthest status the
  harness drives to; both are the tool's `-StatusOn` / `-DefaultStatus`,
  a note naming a status wins); Scaled is in the file with `enabled` N
  and is no kind. **Three DELETE rows since 2026-10-27** (owner: "put
  delete wrs and delete wms in same bracket or test as delete Non ssm,
  check db for existig shipments and this payload will cause it to gt
  deleted and shipment wont exist"): the registry's `family` (blank =
  SSM; read off the MESSAGE by `Get-TuFamilyForPayload` - SenderID WRS,
  no `<Data>` = WMS), `kind` (rows sharing one kind: Delete WRS + Delete
  WMS = **DELETE_NONSSM**, Delete SSM = **DELETE_SSM**; blank = TU_<id>;
  `-KindOn`) and `expect` (`absent` = the shipment must be GONE
  afterwards; `-ExpectAbsentOn`) columns; status **ANY** (the notes'
  "any / all operational status"; `-AnyStatusOn`) = every status in
  `config.performance.tu.anyStatuses`, spread equally
  (`Get-DbShipmentPoolSpread`); such a kind is always drawn from the
  database, N split over its rows, each row in ITS family's key shape
  (`Get-ShipmentKeyShape` from `shipmentKeyFormat`; WMS stays on the
  family's R14 / BLDV prefix). A non-SSM row's change fields come from
  its family's FIELD MAP (`Find-FamilyTuChangeFields`: the id fields -
  WMS `RMR_KEY` 637:7, six digits and a space, `IdWidth` 6 - and the
  VALUE KINDS the notes name, brewery / destination / origin, through
  `performance.tu.valueFields` and read from the load by
  `valueSources`: brewery `FRM_SHPG_LOC_CD`, destination
  `TO_SHPG_LOC_CD`; **origin has no SHPM_T column, so it is reported
  "not written" and the template's value stays**); the manifest carries
  `Family`, `ExpectedStatus ABSENT`, each shipment's own `Status` and
  `AppliedValues`; Test-Payload proves the WMS message whole
  (`-RecordIs payload`); after the settle Send-Payloads reports NOT
  FOUND as **DELETED** (the pass) and a shipment still there as a
  failure by its status, and Verify-Ids PostRun enforces absence. First
  live DELETE run still owed (TODO 2026-10-27). **Where the N shipments come from is
  `config.performance.kinds.<kind>.shipmentSource`** (or one
  `performance.shipmentSource` for all; lib `Get-PerformanceShipmentSource`):
  `harness`, the default, or `database` - **TU_CLOSED is on `database`
  since 2026-10-27** (owner: "for closed its checking only the harness
  sent add, check db and find any tender accepted shipments"): ANY
  shipment the queue's database holds at the row's status with an
  SSM-shaped key, newest first, whoever made it - the EDI kinds' pool
  (`Get-DbShipmentPool`, `-RequireCarrier $false` for a row that writes no
  carrier, so a carrier-less load qualifies; a row that writes one still
  takes only loads that have it), `Creator` "(any - database)" in
  `existing-shipments.csv`; put the other TU rows there with one config
  line each, never a code change; a MODIFY kind on `database` is refused
  by name (it repeats the creator's record). On `harness`: N
  **harness-made** shipments that exist in the queue's
  database at that status (`Select-ExistingShipments -AnyCreator`, and
  `-RequireCarrier` for a row that writes the carrier - a load without
  one is skipped, never defaulted); the row's SSM message is the
  template and its `change_fields` (`<kind>@<offset>:<length>`, 1-based
  like fieldmap.csv, DETECTED at import by `Find-TuChangeFields` from the
  record and the owner's notes - the number at 2 / 18 or the first field,
  a carrier the notes name, the date stamps when the notes say "1 week
  later" = `date_days` 7) are the only bytes that move: the shipment's
  number, the load's own CARR_CD, every stamp shifted together so the
  earliest lands `date_days` after the run day, times kept
  (`New-TuPayload`, `Write-TuRunFiles`; manifest `PayloadKind TU`,
  `Template`, `DateDays`). **Test-Payload proves a TU message against
  its template** (`Test-TuPayload`: envelope and record byte-identical
  outside the fields, the values the shipment's, one common date delta,
  the earliest not in the past). A row with a `PayloadKind` (EDI / TU)
  gets no Changes cells - a status message changes no load field. Gate,
  then Send MODIFY. A new TU message is a sheet row; regenerate with
  `tools\Import-TuSheet.ps1 -OutPath scenarios-tu.csv -Force` (`tests/21`
  pins the registry against the sheet; the workbook reads while Excel
  has it open since 2026-10-21).

- **BUDEX kinds, one per KIND of `scenarios-budex.csv`** (`registries.budex`,
  generated by `tools\Import-BudexSheet.ps1` from the `Budex` sheet; owner,
  2026-11-03 - the brief is `briefs/2026-11-03-budex-performance.md`:
  "combine accept and decline together ... TSPUpd, SET, ShipTSP,
  ArrivalTSPUpd these named as budex - other ... keep them equally ...
  four new performance testing: Accept/Decline, BudexOther, GetAvailable,
  GetLocDetail"). A row is a whole `<BudXRequest>` XML (SenderID BUD): a
  REQUEST with `<Param Name=".." Value=".."/>` entries (GetAvailable,
  GetLocDetail) or a CARRIER UPDATE with the load's `<ID>` and the
  carrier's `<Scac>` (Action `CarrierUpdate`, the `<Response>` says which
  of Accept / Decline / ArrivalTSPUpd / SET / TSPUpd / ShipTSP). The sheet
  has no header and no notes column: name (A), message (B), and a named
  row WITHOUT a message is a section heading whose kind the rows under it
  share (`-KindOn`: "Accept/Decline" -> **BUDEX_ACCEPT_DECLINE**, "Other
  communication" -> **BUDEX_OTHER**; an ungrouped row is `BUDEX_<Action>`
  - **BUDEX_GETAVAILABLE**, **BUDEX_GETLOCDETAIL**). What changes is the
  brief, carried as the tool's `-ChangesByAction` (GetAvailable:
  `Param:ShipmentNumber;Param:SCAC;Param:Status;Param:StartDate;Param:EndDate`;
  GetLocDetail: `Param:LocationID`; CarrierUpdate: `ID;Scac`) and
  `config.performance.budex.paramSources` / `elementSources` say what each
  takes (`Get-BudexSourceKinds`: shipmentNumber, carrier, loadId,
  loadStatus = the request's spelling from `budex.statusText` - Tendered /
  In Transit / Accepted, loadStartDate / loadEndDate = the load's own
  `STRD_DTT` / `END_DTT` (probed 2026-11-03, populated) as yyyyMMdd +
  000000 / 235959 (`budex.loadDates`; owner, 2026-11-03: the whole day),
  location = one of `budex.locations` GRAN / LA / STL / OHCO / FCL / BLDV).
  **The SCAC Param is written as the bare carrier code** (the template
  carried `" SFIK,"`; owner, 2026-11-03: bare). A kind whose rows take a
  shipment value draws ONE pool of N with a carrier, SSM-shaped keys,
  **spread equally over `statuses`** (TENDERED / IN_TRANSIT /
  TENDER_ACCEPTED - the brief's "Tendered, In Transit, Accepted", the
  tool's `-Statuses`; `Get-DbShipmentPoolSpread -ExtraColumns` reads the
  date columns along) and **deals it over the kind's rows in turn** like
  the EDI kinds (`Write-BudexRunFiles`); GetLocDetail touches no shipment
  and no database - N requests cycling over the locations, each used
  equally, the manifest rows with a BLANK `LegacyShipNum` and `Status`,
  which Send-Payloads records as "N/A (no shipment)" with no status read
  and Verify-Ids skips. Manifest `PayloadKind BUDEX`, `Template` under
  `templates-budex\`, `AppliedFields` the tokens, `AppliedValues` the
  status text / dates / location; **Test-Payload proves a BudX message
  against its own template** (`Test-BudexPayload`: byte-identical outside
  the changes, each carrying the manifest's own LegacyShipNum / Carrier /
  SystemLoadId or AppliedValues - `Get-BudexExpectedValues`).
  `Group-BudexRowsByKind` refuses a kind whose rows differ in statuses or
  in needing a shipment, or carry the same payload. The kind's `Target`
  is what the UI's list page and startup log say it goes to. **Every Budex
  kind goes to `PCS.WM.SCI.PAYLOAD` (label `SCI`) and nowhere else**
  (owner, 2026-11-03: "for these 4 new performance testing there is a new
  queue - only for these 4"): `config.performance.budex.queue`, carried by
  the kinds as `Queue` (`Get-BudexQueue`); New-PerformanceRun takes it when
  `-Queue` is blank and refuses another queue by name, the UI's Queue box
  moves to it when a Budex kind is picked. The queue feeds the Azure SQL
  TMS (owner), so `routing.queueProfiles` puts it on `AZURE_TMS` as a
  SECOND carrier outside the WM / ASB pair - `Swap-WmAsbQueues` and
  `Get-AzureQueuePair` only look at the pair, so the SCI line never moves
  (and the swap tool's line regex now allows the `\r` a CRLF line carries
  before its newline; the SCI line after the carrier's exposed that). `tests/22`
  pins all of it and the registry against the sheet. First live run of
  any Budex kind owed (TODO 2026-11-03).

All kinds: `timing.performanceSettleSeconds` (**40 since 2026-10-28**, owner:
"after sending payloads in performance testing only wait 40 secs be it
any performance testing at the end"; 120 from 2026-10-14) REPLACES every other
wait rule (`Get-PerformanceSettleSeconds`, applied last at the three stage
waits). `lib/Performance.Common.ps1` holds the existing-shipment, EDI, TU
and Budex code; the kinds, the ADD cut and the wait are in Harness.Common.
`tests/19`, `tests/20`, `tests/21` and `tests/22` pin it. A new kind is a
library / registry entry, never a UI change; a new EDI flow, TU message or
Budex request is a sheet row. **The owner pastes briefs over CLAUDE.md by
accident** (2026-11-03: the whole file was replaced by the Budex brief) -
a brief belongs under `briefs/<date>-<topic>.md`; if CLAUDE.md ever reads
like a brief, restore it from git plus the uncommitted work before doing
anything else.

Work runs in a background runspace; the UI thread only drains a synchronized
queue on a 250ms timer and never touches a control from inside the runspace.
Abort sets a `Cancelled` flag the runner checks *between* messages, so a run
stops at a boundary rather than mid-put.
