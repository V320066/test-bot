# CONTEXT - decisions already made, with reasons

This file is the record of decisions for the MQ test harness. Read it (plus
`TODO.md` and `SCENARIOS.md`) before changing anything. Don't re-derive these.

## What this project does

Sends an ADD payload followed by a MODIFY payload to two IBM MQ queues for a
growing set of test scenarios - each with its own 8-digit shipment number - then
checks Oracle to confirm the shipment landed.

The two queues feed two implementations of the same integration:

| Queue | Feeds |
|---|---|
| `PCS.LA.I2.PAYLOAD` | legacy **WebMethods** |
| `PCS.WM.I2.PAYLOAD` | **Azure** Logic Apps |

(The naming reads backwards but is confirmed.) A `BOTH` scenario goes to both
sides with identical field values and a separate shipment number each, so the two
implementations can be diffed scenario by scenario. **The comparison is the
deliverable, not the send.** This replaces putting messages by hand through MQ
Explorer's Put Test Message dialog.

## The two tools

- **`Quick-Test.ps1`** - interactive. One shipment: generate ADD + MODIFY, send
  both with a gap, query Oracle. Every field defaults to the baseline; you only
  name what you change. Day-to-day tool.
- **The batch harness** - `Generate-Payloads.ps1` -> `Test-Payload.ps1` ->
  `Send-Payloads.ps1` -> `Verify-Ids.ps1`, driven by `scenarios.csv`, with a
  manifest, resumable run log and per-payload proof. `New-ShipmentIds.ps1`
  pre-allocates verified-absent ids.

Both share `config.json`, `fieldmap.csv` and `templates/`. Keep them sharing.
The batch scripts share code through `lib/Harness.Common.ps1` (dot-sourced);
`Quick-Test.ps1` is deliberately self-contained so it can be copied alone.

## Environment - hard constraints

- Runs inside an **Azure Virtual Desktop** session. Locked-down image: no admin
  rights, nothing installable, recursive reads under `C:\Program Files` denied.
- **PowerShell 5.1 only** on the AVD. No external modules. Everything in this
  repo must stay 5.1-compatible: no ternary, no `??`, no `-AsHashtable`, no
  3-argument `Join-Path`, UTF-8-no-BOM writes must go through
  `[System.Text.UTF8Encoding]::new($false)` / `New-Object`, never
  `-Encoding UTF8` (5.1 adds a BOM).
- Development happens on a Mac under PowerShell 7. Paths use forward slashes
  where possible and the Java classpath separator always comes from
  `[IO.Path]::PathSeparator`.
- **AVD profiles may be non-persistent.** `state/` holds id allocation state.
- Not a UI-automation bot; never script MQ Explorer's UI.

## Transport - solved and verified, do not redesign

No MQ client on the image - only standalone MQ Explorer V7.5. The transport is
Java using MQ Explorer's own JRE and bundled MQ classes. A put to
`PCS.LA.I2.PAYLOAD` on `STLSG182` has already succeeded from the AVD and
returned an MQ message id (which also proved PUT authority).

| Piece | Location |
|---|---|
| JRE | `C:\Program Files (x86)\IBM\WebSphere MQ Explorer\jre\jre\bin\java.exe` - IBM J9, **Java 1.6.0** |
| MQ classes | `plugins\com.ibm.mq.runtime_7.5.0.*.jar` and siblings |
| `connector.jar` | `plugins\com.ibm.mq.runtime.thirdparty_7.5.0.*\lib\` |

Four hard-won rules. Preserve all of them:

1. **The JRE is Java 1.6.** `MqPut.class` and `DbCheck.class` must be class file
   major version 50. The `.java` sources stay free of generics, diamond,
   try-with-resources, multi-catch, lambdas and `java.nio.file`. They are
   compiled elsewhere (JDK 8, `-source 1.6 -target 1.6`) and shipped as base64
   inside `java/Bootstrap-AVD.ps1` / `Install-DbCheck.ps1`, because the AVD has
   no compiler.
2. **`MqPut.java` uses reflection** for every MQ class so it compiles with no MQ
   jars present.
3. **`connector.jar` is required** (`com.ibm.mq` references `javax.resource`)
   and lives inside a *directory-form* plugin. The classpath rule matches jars
   whose full **path** contains `com.ibm.mq`, never just the filename. A
   filename filter misses it and the first put dies with `NoClassDefFoundError`.
4. **PowerShell turns native stderr into a terminating error** when
   `$ErrorActionPreference = 'Stop'` (and `java -version` writes to stderr on
   success). Every external call goes through `Invoke-NativeCommand`, which
   drops to `Continue` for its duration.
5. **A BOM will silently corrupt anything piped to a child process.** .NET
   builds the child's stdin `StreamWriter` from `[Console]::InputEncoding`
   with `AutoFlush` on, so it emits that encoding's PREAMBLE before your
   payload. On this AVD `[Console]::InputEncoding` is UTF-8 **with BOM**, so
   `DbCheck`'s `readLine()` received `﻿` + the password and Oracle
   answered `ORA-01017` for a completely correct credential - for hours.
   Setting `$OutputEncoding` alone does NOT fix this. `Invoke-NativeCommand`
   (and Quick-Test's own `Invoke-Native`) now swap in a preamble-free UTF-8
   for the duration of the call and restore it afterwards. If a piped secret
   is ever mysteriously rejected, check the byte count first.

### MQ target

| Setting | Value |
|---|---|
| Queue manager | `STLSG182` (TEST tier) |
| Host / port | `stlsg182` / `1414` (alternate `10.48.22.157`) |
| Channel | `SYSTEM.DEF.SVRCONN` |
| User | `mqm`, no password |
| CCSID | 1208 |

No reply queue (nothing comes back), no message expiry, **no RFH2 header** - a
plain XML body (MQSTR) is what the consumers expect. **Never target a `*PR*` or
`*BPR101` queue manager - those are Production.**

## Payload format - the crux

A thin XML envelope wrapping one fixed-width flat record (~3341 chars):

```
<LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>MODIFY</Action></PCSHeader><Data>...record...</Data></LegacyData>
```

- ADD vs MODIFY is the `Action` element. **`ADD` is space-padded to six
  characters** (`ADD` + three spaces) to match MODIFY's width. Never trim it.
- The two records are otherwise near-identical in structure.

### The whitespace between fields is data

Most important constraint in the project. The record must be **byte-for-byte
identical** to the baseline except at deliberate field edits. A stray space, a
field one byte off, or an editor trimming trailing whitespace produces a payload
that still parses and still sends but **means something different** - a defect
that looks like a bug in the system under test. Consequences, all of which stay:

- The record is extracted with a **regex against raw text**, never an XML parser
  (parsers may normalise whitespace / line endings in element text).
- Files are written UTF-8, **no BOM, no trailing newline**.
- Nothing collapses runs of spaces, ever.
- `Test-Payload.ps1` **proves** the guarantee per payload: it diffs each
  generated record against the baseline and asserts every differing byte falls
  inside a field that scenario intended to change (the manifest's
  `AppliedFields` column makes that checkable). It also records a SHA-256 per
  payload; `Send-Payloads.ps1` refuses to send a file whose hash no longer
  matches the proof. Run it between generate and send. **Never weaken it.**

### Editing a field means writing bytes at an offset

No `{{FIELD}}` templating inside the record. `fieldmap.csv` maps field name ->
offset (1-based), length, justification, pad char. Every write is padded to
exactly the field length; a value longer than its field **throws** rather than
truncating. The `verified` column marks which offsets were confirmed against the
real payloads and which are ASSUMED - verify assumed ones with
`Show-Record.ps1` against a real sample before relying on them.

The previously-ASSUMED offsets were checked against 15 real samples on
2026-08-06. **Four were wrong** and are corrected: `NUM_111` is length 6 not 8,
`COMMODITY_CODE` is at 219 not 146, `SHIP_MODE_2` is at 220 not 134, and
`COMMODITY_TEXT` is at 223 not 138. All four originally pointed at regions that
are blank in every real record, so `Show-Record.ps1` displayed them empty -
that emptiness is the tell. `CODE_217` turns out to be a 2-char origin
abbreviation (`FCL`->`FC`) that does *not* track an origin change on a MODIFY.
`STATUS_TEXT_226` is still wrong: it overlaps `COMMODITY_TEXT` and must not be
written - see TODO.md.

### Field semantics - confirmed against 29 real payloads

See `fieldmap.csv` for the full map. Key facts:

- `SHIP_NUM_A` (2,8) and `SHIP_NUM_B` (18,8) are the same number and **must
  always match** (except the deliberate never-added MODIFY scenario, where both
  ship fields of the MODIFY carry the *other* id, still matching each other).
- `ORIGIN_1` (27,4) and `ORIGIN_2` (31,4) must always match; 4 chars
  space-padded.
- Each date field covers only the `YYYYMMDD` of its 14-char timestamp; the
  `HHMMSS` after it is preserved untouched. **Business rule: every date in the
  future, delivery later than pickup.** Enforced by default;
  `-AllowInvalidDates` / `allow_invalid_dates=Y` downgrades to a warning for
  deliberate bad-date scenarios. Historical samples that violate it are noise.
- `NON_ALC_FLAG` (126,1): the `Y` in `PTNNYNNN`. **Y = non-alcoholic,
  N = alcoholic.**
- PDCN legs start at 242, stride 31, 99 slots. A populated 139-layout slot is
  `139` + 4-char code + 5-char seq + 6-digit units + 10-char decimal + `141`.
  **Units are stored x10** (2400 -> `024000`); **pieces** are the 3-digit
  integer part of the decimal (20 -> `020`). Verified across all 29 samples.
  Segment types other than `139` (`115`, `111`, `118`) may lay out differently -
  only whole-slot fields (`PDCNn_SLOT`) are safe for those.

### Values to use

Origins `STL`, `FCL`, `OHCO`, `CRTV`; destinations `30500`, `21200`, `40920`,
`13733`; units/pieces `2400`/`20`. **Only these.** Historical values (`LA`,
`BLDV`, `JKSV`, `70441`, `93600`, `41200`, `41202`) must not be used; `LA`
should be `STL`.

## Baseline record

`templates/record-baseline.txt` is the byte-source of every generated record.
**It is now a REAL record** (imported 2026-08-06 from
a real MODIFY under `samples/`), chosen because its origin `FCL` and
destination `30500` are both on the approved lists and all four PDCN legs are
populated. The synthetic file that preceded it (built by
`tools/New-SyntheticBaseline.ps1`) is kept as `record-baseline.txt.bak-*`.

To replace it again:

```
.\tools\Split-Samples.ps1 -SourceDir <folder of raw exports>   # ALWAYS first
.\Import-Sample.ps1 -SamplePath .\samples\<a single MODIFY>.xml
.\Show-Record.ps1                                              # verify offsets
```

**Split before importing.** The real exports arrive as `.txt` files holding
several messages back to back (ADD, MODIFY, sometimes DELETE), and
`Get-PayloadRecord` takes the FIRST `<Data>` match - so `Import-Sample.ps1`
pointed at a raw export silently imports the ADD and leaves the MODIFY
baseline untouched. `Split-Samples.ps1` writes one message per file.

**The extract/re-emit round-trip is proven against real traffic.** All 75
split payloads under `payloads/raw/` survive `Get-PayloadRecord` ->
`New-EnvelopeXml` byte-for-byte (verified 2026-08-27, enforced by
`tests/11-RoundTrip.Tests.ps1`, which self-skips on clones without the
gitignored raw data). One asymmetry: the splits carry no `<?xml ...?>`
declaration while generated payloads do (owner decision 2026-08-06), so the
comparison starts at `<LegacyData`.

**No `record-baseline-add.txt` is needed.** Diffing all five same-shipment
ADD/MODIFY pairs in the real samples found no operation-semantics field - no
`UPDATE_FLAG`, nothing that marks a record as an ADD rather than a MODIFY.
Every differing byte is business data. ADD vs MODIFY lives entirely in the
envelope's `<Action>`, which is why `config.json fieldDefaultsAdd` is empty.

### A third action exists: DELETE

Two real exports end with `<Action>DELETE</Action>` carrying a normal
3341-char record, each targeting a *different* shipment from the ADD/MODIFY
sequence before it. **The harness does not support DELETE** - `config.json`
has only `actionAdd`/`actionModify` and `scenarios.csv` cannot request one.
Whether it belongs in the comparison matrix is an open question (TODO.md).

## Database - Oracle

| Setting | Value |
|---|---|
| Host / port / service | `10.48.22.178` / `3105` / `ORAT` |
| User | `PCS_RO` - **read-only**, verification only |
| Shipment column | **`MSG_ID`** in **`COMM_DTL`**, holding **`0` + the 8-digit shipment number** |

- Oracle, not SQL Server: `ALL_TAB_COLUMNS` not `INFORMATION_SCHEMA`, no bracket
  quoting, and an `IN` list caps at 1000 expressions - everything chunks at 900
  and ORs the groups.
- `DbCheck.java` uses only `java.sql`; the Oracle driver is needed at **run**
  time only. Point `database.oracleJdbcJar` at SQL Developer's `ojdbc*.jar`; if
  it's ojdbc8+ also set `database.javaExe` to SQL Developer's own `java.exe`
  (the MQ Explorer JRE is only Java 6).
- **With no driver configured the checks still work offline**: they emit the SQL
  to run in SQL Developer and can read back an exported CSV
  (`-ResultsCsv`). Never make a driver mandatory.

### The real schema - checked against the live database 2026-08-06

The schema previously recorded here (`SHPM_T`, `LD_LEG_T`, `LD_LEG_DETL_T`,
`ELMT_T`) **does not exist**. Nothing by those names is visible to `PCS_RO`.
What the account can actually see is nine objects - the PCS *communication*
tables, reached through private synonyms so they need no schema prefix:

`COMM_DTL`, `COMM_DTL_ERR`, `COMM_DTL_HIST`, `COMM_DTL_MSG`,
`COMM_DTL_MSG_TYP`, `COMM_HLTH_CHK`, `COMM_SEMAPHORE`, `COMM_STAT`,
`TMS_COMM_DTL_ERR` (owned by `TMS`).

- **`COMM_DTL`** is the message log: `COMM_DTL_ID`, `MSG_ID`, `MSG_ORIGN_ID`,
  `MSG_DEST_ID`, `COMM_MSG_TYP_TXT`, `COMM_STAT_CD`, `PCS_RCVD_TSP`,
  `PCS_SENT_TSP`, `CRLTN_ID`. Our traffic appears as
  `MSG_ORIGN_ID='SSM'`, `MSG_DEST_ID='ITM'`, `COMM_STAT_CD='SNT'`.
- **`MSG_ID` carries a leading zero.** It is `0` + the 8-digit shipment
  number - the record's first 9 characters, since record offset 1 is a
  constant `0` on this traffic. `config.json database.legacyIdPrefix` ("0")
  is prepended before every lookup; without it every id reports MISSING.
  Verified against live SSM->ITM rows and all 15 real samples.
- `MSG_ID` is a shared free-text column across integrations (VARCHAR2(30):
  millions of rows at lengths 8 and 9, plus `ID:<guid>` values and free-text
  descriptions). Match it exactly, never with `LIKE`.
- **`COMM_DTL_MSG.COMM_DTL_MSG_TXT`** is a CLOB holding the payload itself,
  joined on `COMM_DTL_ID` and tagged `COMM_DTL_MSG_TYP_CD` = `REC` (what PCS
  received) or `SNT` (what PCS sent onward). This is how to prove the exact
  bytes that arrived.

**What verification now means.** `PCS_RO` cannot see shipment data at all, so
the harness proves *PCS received the message and forwarded it* - not that a
shipment landed in TMS. That is a real narrowing of the original goal and no
config change fixes it; it needs a different grant or account. It is still
enough for the LA-vs-WM comparison, which is the actual deliverable.

### The connection is CORRECT and WORKING - do not go looking for a fault

Re-verified 2026-08-28. `PCS_RO`/`ORAT` connects fine, `COMM_DTL` is
readable, shipment-id lookups work, and traffic is current (latest SSM
message: 2026). Nothing is broken and nothing needs fixing here.

What this database does NOT contain is the TMS *load* data - `LD_LEG_ID`,
`CUR_OPTLSTAT_ID`, the carrier. That is not a grant that lapsed; the tables
have never been in this instance. ORAT is the PCS integration database; TMS
is the separate system behind `abus-tms-mulews-ts1.jdadelivers.com`.

Message flow visible in `COMM_DTL` (2026-08-28), worth knowing:

| Origin -> Destination | Notes |
|---|---|
| `SSM` -> `ITM` | our traffic; `MSG_ID` is always 9 chars (`'0'` + 8 digits) |
| `ITM` -> `SSM` | **a reply channel exists**, also using the 9-char id |
| `TMS` -> `PCS` | `MSG_ID` lengths 7, 10, 14, 16 |
| `PCS` -> `ITM`, `PCS` -> `TMS` | |
| `ITM` -> `PCS`, `ITM` -> `WMS`, `WMS` -> `ITM` | |

`CRLTN_ID` is populated, so messages can be correlated. `COMM_DTL_MSG` uses
only `REC` and `SNT`.

**The reply channel was investigated as a way to recover the load id without
TMS access, and it does not carry one.** A bounded scan of 100 `ITM -> SSM`
reply bodies found no occurrence of `LoadID`, `SystemLoadID`, `LD_LEG` or
even `LOAD`, and the known load id `23354896` appears nowhere in
`COMM_DTL.MSG_ID`. So the load id cannot be harvested from PCS.

Note the `REC` rows are not XML: they read `SSM,ITM,MODIFY#<record>`, a flat
form PCS converts to XML on the way out. Which form belongs on the MQ queue
is worth confirming with the integration owner before leaning on this.

## Shipment ids

8 digits, one per scenario **per side** (a `BOTH` scenario consumes two; 60
comparison scenarios need 120). ADD and MODIFY share the id except in the
deliberate mismatch scenario. `New-ShipmentIds.ps1` writes a verified-absent
single-use pool to `state/id-pool.txt`; the batch generator consumes the pool
when present, otherwise falls back to the persisted watermark
`state/next_id.txt`. **Quick-Test shares that same watermark** so the two
tools can never hand out the same id (an old `state/quick-next-id.txt` is
absorbed - higher value wins - then retired). The id space is partitioned:
the watermark climbs through `[idAllocation.start, max]`, while
`New-ShipmentIds.ps1` draws its random pool from `[min, start-1]` - so pool
and watermark can never collide either. Ids are **burned at allocation time**
and never recycled, even if the run fails.

## Data contracts (batch harness)

### scenarios.csv columns

Every row is loaded and validated by `Import-HarnessScenarios`
(`lib/Harness.Common.ps1`) - the single scenario registry loader, shared by
the generator and the UI so neither re-implements it. It validates **every
row before returning any of them**, and names the CSV row and line number in
the message, because ids are burned at allocation time: a bad file must fail
at zero cost.

| Column | Meaning |
|---|---|
| `scenario_id` | unique key; duplicate ids fail the run |
| `enabled` | blank or `Y` = run it; `N` skips the row without deleting it. Blank means enabled, so files written before the column existed keep working |
| `name` | optional short human label, carried to the manifest's `Name` column |
| `description` | free text |
| `queue` | blank = config default, `LA`, `WM`, `BOTH`, or a full queue name |
| `applicable_statuses` | `;` list of settable statuses this scenario runs against. **Blank means all four** - see "The matrix" below. A scenario unique to one status lists only that one. Replaces the old single-valued `required_status`, which encoded the wrong model; an older CSV using `required_status` still loads, read as a one-element list |
| `action_sequence` | blank derives the historical plan - `ADD;MODIFY`, plus `MODIFY2` when `modify2_fields` is populated. An explicit `;` list of `ADD`/`MODIFY`/`MODIFY2` overrides it, which is what lets an ADD-only or MODIFY-only case ship as a row rather than a code change. Setting `modify2_fields` while omitting `MODIFY2` fails the run rather than silently dropping the second MODIFY |
| `fields` | `FIELD=VALUE;FIELD=VALUE` applied to ADD **and** MODIFY |
| `add_fields` / `modify_fields` | per-message overrides, same syntax |
| `modify2_fields` | if non-empty, a **second** MODIFY is generated and sent after the first (the two-MODIFYs-in-a-row shape) |
| `modify_ship_id` | blank = same id as ADD; `NEW` = allocate a fresh id (the never-added shape); or an explicit 8-digit id |
| `delay_seconds` | overrides `timing.addToModifyDelaySeconds` for this scenario |
| `allow_invalid_dates` | `Y` downgrades the date rule to a warning for this scenario |
| `expected_status` | blank, `PRESENT`, or `ABSENT` (anything else fails the run, BEFORE ids are burned). Overrides Verify-Ids' PostRun expectation: `ABSENT` on an ADDed id enforces absence; either value on a modify-only id turns its informational check into an enforced one. Blank keeps the defaults. PreFlight ignores it. NOTE: this is an existence check on `COMM_DTL.MSG_ID`, NOT a `COMM_STAT_CD` value check - see TODO.md |

Values may contain tokens: `{{SHIPMENT_ID}}`, `{{SCENARIO_ID}}`, `{{TODAY}}`,
`{{TODAY+n}}`, `{{TODAY-n}}` (yyyyMMdd). Any other `{{...}}` left after
resolution fails the run. Field values are padded by the field map, so
`ORIGIN_1=FCL` is safe - never rely on trailing spaces surviving a CSV editor.

**Adding a scenario is a row in this file, never a code change.**

### The matrix - a run is scenarios x statuses

**EVERY scenario runs against EVERY settable operational status.** A full
regression is the matrix, not a list: one scenario at one status is one test
case, with **its own shipment id** and its own row in the Results sheet. Some
scenarios are unique to a single status and only run there - that is what
`applicable_statuses` narrows.

A test case is identified as `scenario_id@STATUS`, e.g.
`S03_ORIGIN_CHANGE@TENDERED`. Neither half identifies it alone. The existing
`scenario_id` is reused rather than introducing a second numeric id, so there
is one identifier per row and nothing to keep in sync.

`Generate-Payloads -Statuses` narrows a run to named statuses (blank = all
four); that is also how the UI's single-test mode pins one scenario at one
status. The Summary sheet carries a **per-status pass/fail breakdown**,
because a single total hides the thing you most want from a matrix run:
*which status* is failing.

With 8 scenarios x 4 statuses x 1 queue, a full run is 32 test cases and 68
messages.

### WM only - the LA side is not sent

**Owner decision 2026-08-28: only `PCS.WM.I2.PAYLOAD`.** Every shipped
scenario has `queue=WM`. `BOTH` is still fully supported in code and covered
by its own test fixture, but nothing in the registry uses it.

The consequence to be aware of: the LA-vs-WM comparison described further up
as "the deliverable" **cannot happen from a WM-only run**. The report omits
the `Comparison` sheet entirely when a run has only one queue side, rather
than shipping a page of blank LA columns that would read as missing data. Put
`BOTH` back in the queue column and the sheet returns on its own.

### out/&lt;RunId&gt;/manifest.csv (written by Generate-Payloads)

`RunId, Seq, ScenarioId, TestCaseId, Status, Name, Description, Queue, QueueLabel,
MsgType (ADD|MODIFY|MODIFY2), LegacyShipNum, File, AppliedFields, DelayAfterSeconds,
ExpectedStatus, ActionSequence`

(`Name` and `ExpectedStatus` added 2026-08-27; `ActionSequence` 2026-08-28;
`TestCaseId` and `Status` replaced `RequiredStatus` when the matrix model
landed. Every consumer reads manifest columns by NAME via `Get-RowValue`, so
older manifests still work - the new columns just read as blank.)

### out/&lt;RunId&gt;/verify-payloads.csv (written by Test-Payload)

`File, ScenarioId, MsgType, LegacyShipNum, RecordLength, DiffCount, Sha256,
Result, Detail` - the per-payload proof. Send-Payloads refuses to run without it
(all rows PASS) and re-hashes every file before sending.

### out/&lt;RunId&gt;/runlog.csv (written by Send-Payloads)

`TimestampUtc, RunId, ScenarioId, MsgType, Queue, LegacyShipNum, Status,
MqMessageId, Error` - appended one row per message, immediately, so `-Resume`
can skip anything already OK. The shipment column is named `LegacyShipNum` and
timestamps are UTC ISO-8601, deliberately matching the Datadog CSV exports so
correlation is a join.

## Run reports - real .xlsx, never CSV

`Publish-RunReport.ps1 -RunId <id>` builds one timestamped workbook per
invocation: `<reporting.dir>/report-<RunId>-<utcstamp>.xlsx` (config
`reporting.dir`, default `reports/`, gitignored - reports carry real shipment
ids).

**Route decision (2026-08-28): raw OpenXML via `System.IO.Compression`
(`lib/Xlsx.Common.ps1`), NOT Excel COM.** Both were probed on the AVD and both
work, but COM was rejected because (a) the Mac dev box has no Excel, so the
suite could never test a COM writer, and (b) EXCEL.EXE measurably lingers
~10 seconds after `Quit()` even with correct `ReleaseComObject` hygiene - an
orphan-process risk on the locked-down AVD. The OpenXML output was verified
in REAL Excel 16 via a one-off COM check (all cell types, XML escaping, and
preserved space runs read back correctly; zero orphaned EXCEL.EXE). If a COM
route is ever reconsidered, any orphan check must POLL with a timeout - an
instant check reports phantom leaks on every run.

Writer facts worth keeping: inline strings only (no sharedStrings part), all
text cells `xml:space="preserve"` (whitespace is data here too), **CR encoded
as `&#13;`** because every XML parser normalises a literal CRLF in element
text to a bare LF and a verbatim fault body must survive intact, numeric .NET
values become native numeric cells, ship numbers stay strings, builds to
`.tmp` then moves into place, and the sheet renderer defuses the PS 5.1 comma
trap (`@(, @(row1), @(row2))` wraps row1 - found via the real-Excel check).

**Crash-safety - the journal.** Collection appends one JSON line per message
to `out/<RunId>/report-journal.jsonl` (UTF-8 no BOM, flushed per case): a
failure at case 90 keeps the first 89. The workbook is built ONLY from the
journal, so `-FromJournal` rebuilds it without touching any run artifact
(proven by a test that hides manifest.csv during the rebuild). A corrupt
trailing line (torn write) is skipped with a warning, never fatal.

Sheets, in workbook order:

1. `Summary` - run id, overall result, report/collection timestamps, the
   environment (queue manager, host(port), channel, queues, database target),
   then test-case and message counts with pass/fail/not-run tallies.
2. `Results` - **one row per test case**, where a test case is one scenario at
   one status on one queue side (`S03_ORIGIN_CHANGE@TENDERED`). Case id,
   scenario, status, name, queue, result, shipment ids, actions sent, status
   reached, per-step ADD/MODIFY/MODIFY2 outcome, DB verification, first/last
   send timestamps, error.
3. `Errors` - failed items only, with the **full verbatim** text. Nothing in
   this pipeline shortens an error string.
4. `Messages` - one row per message: manifest x Test-Payload proof x runlog.
5. `Comparison` - LA vs WM ship + send status. **Omitted when the run has
   only one queue side**, which is every run against the current WM-only
   registry.
6. `Verification` - verify-*-results.

Only manifest.csv is required; every other artifact degrades to blank
columns. Every sheet but `Summary` carries an autofilter, the header row is
frozen and bold everywhere, and pass/fail/not-run cells are colour-coded
through named styles (`New-XlsxCell -Value x -Style pass|fail|warn`) so no
sheet builder hard-codes a stylesheet index.

Two writer traps worth keeping in mind. Excel reserves fill indices 0 and 1
(none, gray125), so a real colour has to start at index 2 or every fill in
the workbook lands one slot off. And `autoFilter` must come *after*
`sheetData` in the worksheet part - the schema is order-sensitive and Excel
rejects the file outright otherwise.

## Operational status API - `lib/StatusApi.Common.ps1`

Between a shipment's ADD and its MODIFY, a scenario's `required_status` says
where the shipment must be. Blank (every shipped row today) means no push at
all, so the whole feature is inert until someone opts in.

**The transition map.** A shipment sits in `PLANNED` right after creation:

| Target | Calls |
|---|---|
| `PLANNED` | none at all - but still VERIFIED at 305 |
| `OPEN` | `ProcessLoadReturnToOpen` |
| `TENDERED` | `processTender` |
| `TENDER_ACCEPTED` | `processTender` **then** `processTenderAccept` |

`TENDER_ACCEPTED` is never reachable in a single call - there is no direct
`PLANNED` -> `TENDER_ACCEPTED` path. `PLANNED` needing no call is *not* the
same as assuming it worked: a shipment that is not at 305 after its ADD is
exactly what a run should catch, so it is polled like any other.

### `CUR_OPTLSTAT_ID` - the confirmed status map (2026-08-28)

| Id | Code | Status | Settable |
|---|---|---|---|
| 300 | `LL OPEN` | `OPEN` | yes |
| 305 | `LL PLANNED` | `PLANNED` | yes |
| 310 | `LL TENDERED` | `TENDERED` | yes |
| 315 | `LL TNDR REJ` | `TENDER_REJECTED` | no |
| 320 | `LL TNDR ACPT` | `TENDER_ACCEPTED` | yes |
| 325 | `LL LOADINGCN` | `CONFIRMING` | no |
| 330 | `LL LOADED CN` | `PICKED_UP` | no |
| 335 | `LL INTRANSIT` | `IN_TRANSIT` | no |
| 340 | `LL STOPPED` | `STOPPED` | no |
| 345 | `LL COMPLETED` | `COMPLETED` | no |
| 350 | `LL CLOSED` | `CLOSED` | no |
| 355 | `LL CANCELLED` | `CANCELLED` | no |
| 360 | `LL DELETE` | `DELETED` | no |

All thirteen live in `config.json statusApi.statusIdMap`, not just the four
settable ones: the harness must be able to **decode any status a load turns
up in**. A poll that lands on a non-settable status reports it BY NAME and
fails the case - it never tries to correct it, and never waits out a timeout
that says nothing. `315 TENDER_REJECTED` is called out specially because it
is a plausible outcome of `processTender` and must read as a tender
rejection rather than a generic timeout.

`SystemPlanID` is the **constant 9999** for every load - not derived, not
looked up. It lives in config as a named constant. The envelope builder
refuses to fall back to the load id, because sending `SystemPlanID` =
`SystemLoadID` is almost certainly what the earlier
`ProcessLoadReturnToOpen` HTTP 500 (`Server.userException`) was.

### No default carrier, ever - and read it BEFORE tendering

We never assign carriers. The carrier is **already on the load from PLANNED
onward and does not change through tender or accept** (owner, 2026-08-28), so
the value read at any point in the walk is the value the accept will use.

`processTenderAccept` therefore reads `CarrierCode` from the **load's own
database row**, and **fails** if it cannot be resolved or is null. There is no
fallback. The old `WENL` default came from a single observed Postman call and
should never have been one: a hardcoded carrier risks either failing the
accept or, far worse, succeeding **against the wrong carrier**. `WENL` is gone
from config, code and tests as a default; it survives only as an example
inside a fixture.

Because the carrier is stable, `Set-ShipmentStatus` resolves it **once, up
front, before the first call** on any walk that ends in an accept. That is not
just an optimisation - it is what stops a load being **stranded**. Reading it
at accept time would mean tendering successfully and only then discovering
there is no carrier, leaving the load in `TENDERED` with no way to accept it
and no way back. Held back before the tender, the load stays exactly where it
was. A tender-only walk never looks the carrier up at all.

`TenderAcceptedBy` is different - an audit string saying who accepted, not a
business key - so it keeps a sensible default.

All three operations POST to the same endpoint (`config.statusApi.baseUrl`,
environment-specific, TS1 today) with `Authorization: Basic <token>`,
`Content-Type: application/xml` and a **present but empty** `SOAPAction`.
Note the SOAP 1.2 envelope namespace travelling with `application/xml`
rather than `application/soap+xml`: that combination is what the server
accepts. **Do not "correct" it.** `ProcessLoadReturnToOpen` has a leading
capital P on both the element and the OperationName, unlike the other two.

**What is still NOT proven. Do not build on either without checking.**

1. **`PCS_RO` cannot see the load data. Verified live, 2026-08-28.** The
   COLUMN names are confirmed - `LD_LEG_ID` *is* `SystemLoadID`, and
   `CUR_OPTLSTAT_ID` is the status - but the account cannot read any object
   carrying them. This is no longer inferred from the 2026-08-06 note; it was
   re-checked against the live database with `tools/Probe-Schema.ps1`:

   > `SELECT COLUMN_NAME FROM ALL_TAB_COLUMNS WHERE COLUMN_NAME IN (...)`
   > over 25 candidate names - `LD_LEG_ID`, `LD_ID`, `LOAD_ID`,
   > `SYSTEM_LOAD_ID`, `CUR_OPTLSTAT_ID`, `OPTLSTAT_ID`, `STATUS_ID`,
   > `SHPM_ID`, `SHIPMENT_ID`, `CARR_CD`, `CARRIER_CD`, `SCAC`, ... -
   > returns **nothing**. Not one load, status or carrier column is visible
   > anywhere in the database.

   Only `MSG_ID` matched, which is the `COMM_DTL` column already in use. Eight
   of the nine PCS communication tables are readable (`COMM_DTL_HIST` is not);
   more than 40 objects are visible in total, but they are system views and
   the comm tables.

   **The fix is a GRANT, not a query.** No amount of SQL will reach data the
   account cannot see. Three things follow, all blocked on that one grant:
   - which table or view exposes `LD_LEG_ID` and `CUR_OPTLSTAT_ID`,
   - the join from the 8-digit shipment number (`COMM_DTL.MSG_ID`, stored as
     `'0'` + the 8 digits) to `LD_LEG_ID`,
   - the exact carrier column on that same object.

   So `Get-SystemLoadId` throws naming the missing grant rather than emitting
   a query that would die with ORA-00942 mid-run, verification returns
   `UNVERIFIED` rather than a silent pass, and the carrier lookup fails
   rather than defaulting. `sql/explore-loadid.sql` holds the read-only
   queries for whoever has TMS visibility. Until then a load id and a carrier
   must be supplied by hand (`-SystemLoadId` / `-CarrierCode`, or
   `Send-Payloads -SystemLoadIdCsv`).
2. **`PLANNED` -> `OPEN` is still formally UNVERIFIED**, but probably fixed:
   the one observed failure sent `SystemPlanID` equal to `SystemLoadID`
   rather than the constant 9999. It stays marked unverified until a real
   call succeeds. `processTenderAccept` is confirmed working (200 OK against
   TS1).

**Verification is a DB poll, never the HTTP response.** After each call the
client polls for `CUR_OPTLSTAT_ID` until the expected status appears or the
timeout expires. A 200 is not proof: SOAP services return faults with a 200
status, so every response is checked for a fault regardless of code. With no
status reader available the result is `UNVERIFIED` and `Ok=$false` - honestly
unverified, never a silent pass. `statusApi.statusIdMap` is deliberately
EMPTY because the id-to-name mapping is not derivable from anything `PCS_RO`
can see; an unmapped id reports as `UNMAPPED(<id>)` rather than being guessed.

**Retry only on genuine transients**: connection failures, timeouts, and 5xx
responses that are NOT SOAP `userException`s. A userException means the
request was understood and rejected, so retrying wastes time and muddies the
log.

**Secrets.** The Basic auth token resolves exactly like the DB password -
`TMS_STATUS_API_TOKEN`, then Credential Manager
(`statusApi.credentialTarget`), then an in-memory prompt. It never touches
disk, and **the Authorization header is excluded from every log line**. No
error text is ever shortened anywhere in this pipeline: a fault body is the
whole diagnostic.

**When a status cannot be reached**, `Send-Payloads` records the scenario-side
as failed and **skips its MODIFY** rather than sending it against a shipment
in the wrong state - a MODIFY against the wrong state is worse than no MODIFY,
because it looks like a real test result. The other queue side of the same
scenario is unaffected.

## The UI - `ui\Start-Harness.ps1`

A single ~650x550 form, launched through `ui\Start-Harness.cmd` (WinForms
needs STA; `powershell.exe` defaults to MTA). It is a **thin shell with no
business logic** - it calls the same loader, generator, verifier, sender,
status API and reporter a headless run uses, and a test fails the build if it
starts calling core functions like `Set-RecordField` or `Send-MqPayload`
directly.

**The gate is the point.** ADDs go out, the interim workbook is written so
shipment ids can be checked against test names, and `Send MODIFY` stays
disabled until the ADD phase has completed **and** the "I have verified..."
box is ticked. Starting a new run clears the tick - it has to mean "I checked
*these* shipments". There is no other path to a MODIFY from the window.

Two runner capabilities exist to support it, both usable headless because
that is the rule:

- `Generate-Payloads -Only <ids>` (filters BEFORE id allocation, so an
  unselected scenario costs no shipment numbers) and
  `-RequiredStatusOverride <status>` (the single-test mode override).
- `Send-Payloads -MsgTypes ADD` then `-MsgTypes MODIFY,MODIFY2 -Resume`,
  which is the two-phase flow, and `-CancelFlag <hashtable>`, checked
  **between messages** so a run stops at a boundary rather than mid-put.

Threading: a background runspace does the work, the UI thread drains a
`[hashtable]::Synchronized` message queue on a 250ms timer, and no control is
touched from inside the runspace. The harness scripts' `Write-Host` output is
captured with `6>&1` and pushed onto that queue, which is why streaming their
output needed no change to any of them. Abort sets `Cancelled`; closing the
window mid-run prompts, then sets `Cancelled` and WAITS for a clean stop
rather than tearing the runspace down. The runspace and PowerShell instance
are disposed in the completion handler.

The environment banner is colour-coded from what config actually says: green
only for the known TEST queue manager, amber for anything unrecognised, red
for a config error or a production-looking name. Unrecognised is treated as
suspect rather than assumed safe - a wrong-environment run is the worst
failure mode this window has.

## `$PSScriptRoot` is empty under `powershell.exe -File`

On PS 5.1, `$PSScriptRoot`, `$PSCommandPath` and
`$MyInvocation.MyCommand.Path` are **all empty while parameters are being
bound** under `-File`. A parameter default of
`(Join-Path $PSScriptRoot 'config.json')` therefore dies with "Cannot bind
argument to parameter 'Path' because it is an empty string" - and
RUNBOOK-AVD.md documents `-File` as the execution-policy escape hatch, so
this broke every entry point on the AVD. Path defaults are `''` in the param
block and resolved in the script BODY, where `$PSScriptRoot` is populated
again. A path passed in explicitly is left exactly as given, so relative
paths still resolve against the caller's directory. `tests/01-Lib.Tests.ps1`
fails the build if any param block reintroduces it.

## Guardrails - preserve all of these

Each prevents a failure that would look like a defect in the system under test.

1. Any edit that changes the record's total length **fails the run**.
2. A value longer than its field **throws** rather than truncating.
3. An unresolved `{{TOKEN}}` fails the run.
4. A field name not in `fieldmap.csv` fails the run.
5. A duplicate `scenario_id` fails the run.
6. **A failed ADD stops the run** - its MODIFY would have nothing to target.
7. `Test-Payload.ps1` must run between generate and send (enforced by the
   proof-file + hash gate in Send-Payloads).
8. `-DryRun` walks the whole manifest without connecting to anything.
9. `-Resume` skips messages already logged OK for that RunId.
10. `-Only` re-runs individual scenarios.
11. Generation is **offline** - no MQ, no Oracle. Only sending and verifying
    need connectivity.
12. Run log: `LegacyShipNum` column name, UTC timestamps, every payload kept on
    disk exactly as sent under `out/<RunId>/`.

## Background (why this exists)

Triaging `ModifyActionSSMLegacyMSG` failures in the
`TMS-Inbound-Integrations-Prod` Logic App from Datadog exports, and separately
building ordered MODIFY processing (a Service Bus topic feeding
`CallModifyFAInSequence` in the `la-tms-inbound-integrations` Logic App
Standard). Until this harness, payloads were sent by hand through MQ Explorer.
