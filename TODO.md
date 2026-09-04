# TODO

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
  `batchSettleSeconds`), then per case: status after ADD read, push, verify.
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
