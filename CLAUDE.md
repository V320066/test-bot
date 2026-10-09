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
- **A queue can carry its own database, and the WM queue does** (owner,
  2026-09-30): `PCS.WM.I2.PAYLOAD` lands in the Azure SQL TMS
  (`bg18ts2tmdb`, SQL Server authentication), not the Oracle one -
  `config.loadDatabase.byQueue."PCS.WM.I2.PAYLOAD"`, merged over the
  section by `Resolve-HarnessConfigForQueue` for that queue (Send-Payloads
  once per run, Verify-Ids per id's queue, `Probe-LoadDb -Queue`); the
  same `byQueue` shape exists on `database` and `statusApi`. Engines:
  `type` oracle (default), sqlserver, mysql - `Get-DbJdbcUrl` /
  `Get-DbJdbcJar`; **sqlserver runs through .NET SqlClient** (no jar, no
  JVM: `Invoke-SqlServerQuery` speaks DbQuery's COLS/ROW/END protocol, one
  open connection is the run's "server"). Password by
  `<credentialTarget>_PASSWORD` or Credential Manager (`TMS_WM_DB`, stored
  2026-09-30). Java untouched. A byQueue entry with a blank host (blank
  baseUrl for statusApi) is a template and is ignored.
- **The WM queue's status API is JSON, not SOAP** (owner, 2026-10-05: "it
  needed json api calls instead of soap calls"). `statusApi.byQueue
  ."PCS.WM.I2.PAYLOAD"` is the non-prod Azure APIM `transportLoadUpdates`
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
  (run-20261005-193738). **The WM ADD minimum (140 s since 2026-10-05) also governs the wait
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
  deliverable), and DELETE is out of scope. Don't reopen either.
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
  starts at PLANNED and nothing about its walk moved. `setLoadToPlanned`
  has NO SOAP envelope: on a SOAP queue it fails by name with nothing
  sent. `statusPush false` still means "verified at `addLandsAt` with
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
  round before the push, 150 s after each MODIFY round** (owner,
  2026-09-24: "wait 4 mins after you send modify, in a single test and in
  regression testing"; 2026-09-30: "reduce time from 240 secs to 150 secs
  after each modify phase in regression testing"): `setupSettleSeconds`
  240, `modifyRoundGapSeconds` 150, `afterLastModifySettleSeconds` 260
  (owner, later on 2026-09-30: "increase time after the whole regression
  testing is done, make it 260 secs") - for the regression run.
  **A SINGLE TEST waits 60 s after each stage** (owner, 2026-09-29: "wait
  60 secs in single tests after each stage - after all adds 60 secs and 1
  stage of modify again wait 60 secs"): a run whose manifest holds exactly
  ONE test case (one scenario at one status - the UI's Single test mode)
  uses `timing.singleTestSettleSeconds` (60) for the settle after the
  ADDs, the MODIFY round gap and the after-last-MODIFY settle
  (`Get-SingleTestSettleSeconds` in Send-Payloads); any run with more
  cases keeps the regression waits. **Except on `PCS.WM.I2.PAYLOAD`: at
  least 140 s after the ADDs and at least 140 s after a MODIFY (between
  rounds and before the status read; 240 until 2026-10-05: "140 secs after
  each after modify phases"), single test and matrix alike; and since
  2026-10-05 evening the WM queue has its OWN after-last-MODIFY wait,
  	iming.afterLastModifySettleByQueue 150, replacing the shipped 260 -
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
  Azure ingestion's capacity - "you can now decrease it to 200 secs", then "actually make it 140 secs" -
  under the 150 s regression floor, so a matrix run keeps 150 and the 140
  bites in a single test) - `timing.addSettleMinimumByQueue` /
  `timing.modifySettleMinimumByQueue` (queue name -> seconds,
  `Get-AddSettleFloor` / `Get-ModifySettleFloor`), applied last so they
  only ever raise the wait; ASB and LA are not listed and keep the ordinary
  waits. **And in a REGRESSION run no
  stage wait is under 150 s** (owner, 2026-09-30: "even in the normal
  scenario in regression testing keep all timings which are less than 150
  secs as 150 secs"): `timing.regressionMinimumSeconds` (150,
  `Get-RegressionFloorSeconds`) raises the ADD settle 120 -> 150 and the
  setup gap 60 -> 150 when the run holds more than one case; the setup
  settle (240), round gap (150) and after-last settle (260) already
  qualify; the 5 s push gap is not a stage wait and is untouched; a single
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

**Manual step at the gate (owner, 2026-09-30):** when a case in the run
matches `config.manualSteps.afterStatusPush` (the PDRY rows: set the
carrier to SCDS and the service id to P-DRY in TMS once the status is in),
`Send-Payloads` prints a framed yellow-on-red banner at the end of the ADD
phase with every matching case's ship id and load id, and the UI shows a
red notice above the gate plus a red gate checkbox. Lib:
`Get-ManualSteps` / `Format-ManualStepBanner`. The PDRY rows themselves are
pinned to origin BLDV (code BV) -> destination 21200 on every message by
the import tool's `-LaneRules` (default `*PDRY*`); regenerate the registry
after changing the rule. See SCENARIOS.md.

The window's whole purpose is the gate at the bottom: ADDs go out, you read
the interim report to check shipment ids against test names, you tick "I have
verified...", and only then does **Send MODIFY** enable. Don't add another
path to a MODIFY. The two-phase flow is `Send-Payloads -MsgTypes ADD` then
`-MsgTypes MODIFY,MODIFY2 -Resume`, both available headless.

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

Work runs in a background runspace; the UI thread only drains a synchronized
queue on a 250ms timer and never touches a control from inside the runspace.
Abort sets a `Cancelled` flag the runner checks *between* messages, so a run
stops at a boundary rather than mid-put.
