# CONTEXT - decisions already made, with reasons

This file is the record of decisions for the MQ test harness. Read it (plus
`TODO.md` and `SCENARIOS.md`) before changing anything. Don't re-derive these.

## What this project does

Sends an ADD payload followed by a MODIFY payload to two IBM MQ queues for a
growing set of test scenarios - each with its own 8-digit shipment number - then
checks Oracle to confirm the shipment landed.

The queues feed the implementations of the same integration:

| Queue | Label | Feeds |
|---|---|---|
| `PCS.LA.I2.PAYLOAD` | `LA` | legacy **WebMethods** |
| `PCS.WM.I2.PAYLOAD` | `WM` | **Azure** Logic Apps |
| `PCS.WM.I2.PAYLOAD_ASB` | `ASB` | **Azure Service Bus** route (added 2026-09-13) |

(The naming reads backwards but is confirmed.) A `BOTH` scenario goes to the
LA and WM sides with identical field values and a separate shipment number
each, so the two implementations *could* be diffed scenario by scenario.
`ASB` is not part of `BOTH`; it is reached by its label (queue column,
`Generate-Payloads -Queue ASB`, or the UI's Queue box). The label list lives
in config `routing.queueLabels` - **adding a queue is a config line, never a
code change**: the resolver, the UI's Queue box, the banner, the manifest's
`QueueLabel` column and the report all read that list.

**Which of the two WM-side queues feeds the Azure TMS is a PROFILE
assignment, not a fact about the name** (2026-10-13). The routes behind
`PCS.WM.I2.PAYLOAD` and `PCS.WM.I2.PAYLOAD_ASB` get interchanged on the
queue manager (first seen 2026-10-12; owner: "they get interchanged a
lot"), so the Azure rule set - the Azure SQL TMS, the APIM JSON status API
with its 2 s push gap, the 140 / 150 / 140 s waits - is keyed by the profile
name `AZURE_TMS` in every by-queue map, and `routing.queueProfiles`
(`queue name -> profile`) names the queue that carries it; a queue not
listed there uses the shipped sections (Oracle `ABIQATM`, TS1 SOAP). The
labels never move - a label is the queue manager's name, nothing more. The
first cut (2026-10-12) swapped the NAMES in config instead, labels
included; "ASB" in the Queue box then sent to the plain queue with the
Oracle / SOAP rules and every WRS push failed by name
(`run-20261013-140152`) - the lesson behind the rule. `tools/Swap-WmAsbQueues.ps1`
moves the profile with one command (toggle, or `-Queue WM|ASB`), editing
exactly the one line; the UI shows the profile in brackets on its queue;
tests derive the carrier (`Get-AzureQueuePair`) and never pin which queue
by name. Since 2026-10-12 the carrier is `PCS.WM.I2.PAYLOAD_ASB`.

**The deliverable, as of the owner's decisions on 2026-08-28 and 2026-09-03,
is the WM-side regression matrix**: every scenario at every settable
operational status against `PCS.WM.I2.PAYLOAD`, with the status pushed and
verified between ADD and MODIFY. **The LA-vs-WM comparison is NOT wanted**
(owner, 2026-09-03) - `BOTH` stays supported in code but nothing uses it and
the Comparison sheet is omitted. This replaces putting messages by hand through
MQ Explorer's Put Test Message dialog.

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
- **THE RECORD'S DATES ARE `YYYYMMDD` (year-month-day) - settled by the
  system under test, 2026-09-03.** `prompt.md` stated year-day-month and the
  harness wrote that for one afternoon; the Logic App then failed with
  `In function 'addHours', the value provided for date time string
  '2026-14-09T06:00:00' was not valid` (action `MaxDlvryTSP`) - it had read
  our `20261409` as month 14. Every successful live run used `YYYYMMDD`, and
  the one sample with a day above 12 (`MULTI_Comm`, `20260520`) is only valid
  that way. The ADDs sent during that afternoon carried dates like
  `20260309` = 9 March, in the past - treat those shipments as junk. If the
  legacy side is ever PROVEN to be day-month, then that error is a Logic App
  defect and `record.dateFormat` flips back; not on a hunch. Every date the
  harness writes or parses goes through `ConvertTo-HarnessDate` /
  `ConvertFrom-HarnessDate` and that single pattern; `{{TODAY+n}}` does real
  `[datetime]` arithmetic (month and year rollover) then formats, never digit
  math. `tests/01` pins the format and the rollover.
- **Four 14-char `YYYYMMDDHHMMSS` stamps sit back to back at 49-104, in the
  order pickup-earliest, pickup-latest, delivery-earliest, delivery-latest**
  (owner, 2026-09-03, and every sample: 49 and 63 share a time such as
  `100000`, 77 and 91 share another such as `040000`/`040100`). The field
  map had 63 and 77 mislabelled as delivery-1 and pickup-2 until 2026-09-03,
  so every payload generated before that put the delivery date into the
  pickup-latest slot and vice versa - a real payload defect, now fixed:
  `PICKUP_DATE_1`=49, `PICKUP_DATE_2`=63, `DELIVERY_DATE_1`=77,
  `DELIVERY_DATE_2`=91. Each date field is the `YYYYMMDD`; the `HHMMSS` of
  each stamp is its own field now (`PICKUP_TIME_1/2`, `DELIVERY_TIME_1/2`),
  untouched unless a scenario sets it and validated as a real time.
  **Business rule: no date in the past (today is allowed - the owner's
  scenarios pick up today), delivery not before pickup.** Same-day delivery
  is allowed since 2026-09-06: 11 of the 75 raw export records and nine of
  the 27 owner-sheet payloads pick up and deliver on one date, so "later
  than" was the harness's assumption, not the system's. Enforced by default;
  `-AllowInvalidDates` / `allow_invalid_dates=Y` downgrades to a warning for
  deliberate bad-date scenarios. The registry itself never needs it: the
  owner's date policy (2026-09-06, applied by `tools/Import-ScenarioSheet.ps1`)
  gives every ADD pickup TODAY / delivery TODAY+7, pull-date rows the two
  pickup dates at TODAY+2 (times untouched), date-and-time rows both pairs +2 (12:00 / 06:00-06:01),
  and no date move anywhere else - except that the **DESTINATIONS rows keep
  the sheet's day offsets per message** (2026-09-22): the second stop of a
  two-stop shipment delivers one day after the first (TODAY+8 against
  TODAY+7), as the owner's exports and real traffic both have it, and the
  pull / date-and-time policy lands where the sheet moves the pickup pair.
  Flattening every stop to one delivery date was the harness's doing, and
  the second stop then never attached to a tendered load
  (`tools/Import-ScenarioSheet.ps1 -SheetDateOffsets`, SCENARIOS.md).
- **`DATE_197` (the standalone 8-char pull date at 197) equals the pickup
  date on every message EXCEPT a pull-date MODIFY** - owner rule 2026-09-03,
  implemented as `config.json record.derivedFields` in the generator: after
  a message's fields are applied, `DATE_197` is written with the record's
  `PICKUP_DATE_1` (ADD and MODIFY alike) unless the scenario set it
  explicitly. So an ADD picking up today carries today, tomorrow's run
  carries tomorrow, and a date-and-time MODIFY moves it with the pickup.
  Derived writes appear in `AppliedFields`, so the payload proof still
  accounts for every byte. **The exception (2026-09-14):** every real
  pull-date MODIFY in `payloads/raw` (`PULL_DATE_03/04`, `Pulldate_02`,
  `PULL_DATE_multi_02`) and every pull-date pair in the owner's sheet moves
  the pickup pair and leaves 197 exactly where the ADD put it - only the
  harness was moving it, and the owner reported "pull date not happening"
  on every pull-date case of the first full matrix. So the import tool pins
  `DATE_197={{TODAY}}` on a pull-date row's MODIFY (an explicit value wins
  over the derivation), which reproduces the real traffic byte for byte.
- `NON_ALC_FLAG` (126,1): the `Y` in `PTNNYNNN`. **Y = non-alcoholic,
  N = alcoholic.**
- PDCN legs start at 242, stride 31, 99 slots; the field map covers slots
  1-5 (slot 5 at 366 added 2026-09-07 when the owner's DESTINATIONS rows
  carried a fifth leg). A populated 139-layout slot is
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

**`DATE_197` - the fifth date - is stamped TODAY on every ADD** (owner
instruction 2026-09-03, `config.json fieldDefaultsAdd`). What the 15 real
samples say about it: on an ADD it equals the pickup date or the day before
(`20260608/20260608`, `20260403/20260402`); on a MODIFY it sometimes stays and
sometimes moves with a changed pickup (`20260908` pickup, `20260808` here);
the export files call it the *pull date*. It is NOT one of the four
pickup/delivery dates the scenarios stamp as TODAY+7 / TODAY+9. MODIFYs still
carry the baseline's `20260808` - the owner has only asked for the ADD so far;
if the MODIFY should track it too, the same line moves to `fieldDefaults`.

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
**Owner decision 2026-09-03: ignore DELETE for now.** It is out of scope
until asked for; if it ever comes back it needs an `actionDelete` in config
plus a way for a row to request it (see TODO.md). **2026-10-27: it came
back for PERFORMANCE runs only** - three TU-sheet rows (Delete SSM, Delete
WRS, Delete WMS: an SSM / WRS `DELETE`, a WMS `SMTStatus CANCELLED`) sent
to existing shipments the database holds, expected to be GONE afterwards
(`scenarios-tu.csv` `expect absent`, kinds DELETE_SSM / DELETE_NONSSM).
The regression registry is untouched: still no DELETE scenario, no
`actionDelete`. See TODO 2026-10-27 and the TU bullet in CLAUDE.md.

## Database - Oracle

| Setting | Value |
|---|---|
| Host / port / service | `172.18.206.22` / `3105` / `ORAT` (since 2026-10-27; `10.48.22.178`, a front for the same instance, resets the Oracle handshake since that day) |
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

**What verification through PCS means - and on the WM route, it means
nothing.** Proven 2026-09-03: a 24-case run showed 18 ADDs `MISSING` in
`COMM_DTL` while every one of them had a load id and its pushed status in
TMS; the 6 `FOUND` were `ITM -> SSM` replies logged at the tender-accept, not
our messages. Messages put on `PCS.WM.I2.PAYLOAD` go to the Logic App and are
never logged in `COMM_DTL`. So `Verify-Ids` now treats the **TMS load
database as authoritative** in both modes: PreFlight requires the id absent
in `SHPM_T`, PostRun requires every ADDed id present in `SHPM_T`; the PCS
rows are kept as informational and can no longer fail a case. Without a
configured `loadDatabase` the PCS check still runs alone and says so.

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

## Database - the TMS LOAD database (`config.json loadDatabase`)

**A second, separate Oracle instance** - the Blue Yonder / JDA TMS test
database behind the TS1 endpoint. This is where the load data has been all
along; ORAT never had it. Connection details arrived from the owner on
2026-09-03 (their SQL Developer connection `ABITEST`):

| Setting | Value |
|---|---|
| Host / port | `64.26.227.46` / `1521` |
| **SID** (not a service name) | `ABIQATM` |
| User | `SUPPORT` - treated as **read-only**; the harness only ever SELECTs |
| JDBC thin URL | `jdbc:oracle:thin:@64.26.227.46:1521:ABIQATM` |
| Password | Credential Manager `TMS_LOAD_DB` (or `TMS_LOAD_DB_PASSWORD`), never in config |

SID and service name spell the thin URL differently (`@host:port:SID` versus
`@//host:port/service`); `Get-LoadDbSettings` builds whichever one config
sets and refuses both at once. Verified 2026-09-03: TCP to 1521 succeeds from
the AVD and a deliberate bad-password connect returns `ORA-01017`, which
means the listener resolves `ABIQATM` and hands off - only the credential is
outstanding.

### The join - the handoff schema was right, just in the wrong database

The owner's working query (2026-09-03) settles what three weeks of probing
ORAT could not: `SHPM_T`, `LD_LEG_DETL_T`, `LD_LEG_T`, `ELMT_T` and `CARR_T`
exist here, and the path is

```
SHPM_T A  --SHPM_ID-->  LD_LEG_DETL_T B  --LD_LEG_ID-->  LD_LEG_T C  --CARR_CD-->  CARR_T
```

- `SHPM_T.SHPM_NUM` holds our shipment as **`S<8 digits>_1_1`** - capital S,
  **no underscore after it** - confirmed against a real row 2026-09-03
  (`45675641` is stored as `S45675641_1_1`; the owner's first description had
  an extra underscore). `loadDatabase.shipmentKeyFormat` is that template;
  `{SHIPMENT_ID}` is replaced by the bare 8 digits before binding. `_1_1` is
  the first leg: multi-leg shipments appear as separate `_1_2`, `_1_3`, `_1_4`
  rows, so an exact match on `_1_1` is deterministic.
- `LD_LEG_T.LD_LEG_ID` **is** `SystemLoadID`; `LD_LEG_T.CUR_OPTLSTAT_ID` is the
  status; `LD_LEG_T.CARR_CD` is the carrier.
- `ELMT_T` is **not** joined by the harness: it multiplies rows and adds
  nothing needed. `DISTINCT` on the load id because `LD_LEG_DETL_T` can hold
  several detail rows per shipment per load; a shipment on more than one load
  yields several ids and `Get-SystemLoadId` refuses to guess.
- **A second destination is a second `SHPM_T` row** (2026-09-22):
  `S<8 digits>_2_1` beside the first stop's `S<8 digits>_1_1` (the `_1_2`
  rows noted above are a different multi-leg shape; a second DESTINATION
  added by our MODIFY is `_2_1` on every DD case of `run-20260922-130256`,
  and `S39`'s third stop is `_3_1`). `LD_LEG_T.NUM_STOP` goes 2 -> 3 with
  it. So "was the second leg created" is a count of those rows:
  `loadDatabase.queries.legsSql` + `legsKeyFormat` (`S{SHIPMENT_ID}_%`,
  bound to a LIKE, rows filtered to `S<digits>_<n>_<m>`), read by
  `Read-LoadFacts` after the push and after the MODIFYs.
- **`LD_LEG_T.SRVC_CD` is the "service id"** the owner reads in TMS
  (`T-DRY`, `T-REEFER`, `T-DRYDRAFT`, `P-DRY`, `P-REEFER`, `DCAB-DRY`,
  `T-SSM`), rated by TMS with the carrier (`CARR_CD`: `WENL`, `NAFL`,
  `HJCS`, `SCDS`, `SSM_DONOTUSE`); `LAST_RATD_CARR_CD` / `LAST_RATD_SRVC_CD`
  keep the previous rating. Read through `queries.loadFactsSql` (carrier,
  service, `NUM_STOP` - the first three columns, by position). **Correction
  2026-09-24: the record DOES name the service.** Record bytes 216-220 are
  the equipment type - `1FCDT`, `1BVDP`, `1BVRP`, `1LADT` - and TMS stores
  them verbatim in `LD_LEG_T.EQMT_TYP`; bytes 221-230 are the service code
  (`T-DRY`, `P-DRY`, `P-REEFER`, `R-DRY`), so the fieldmap's `CODE_217` /
  `COMMODITY_CODE` / `SHIP_MODE_2` / `COMMODITY_TEXT` are slices of those two
  tokens (`1BV`+`D`+`P` / `P-DRY`; `DRYDRAFT` at 223 is the tail of
  `T-DRYDRAFT`). Our P-mode payloads carry `1BVDPP-DRY` exactly as the
  owner's exports do. What the harness never names is the CARRIER. Whether
  TMS honours the named service is the Logic App / TMS side: on
  `BLDV -> 21200` every `1BVDP`/`P-DRY` ADD from 2026-08-04 to 08-21 (37
  loads, the owner's) was created with `SCDS P-DRY` COMMITTED
  (`CARR_CMTD_YN = SRVC_CMTD_YN = T`, mostly never rated), every
  `1BVRP`/`P-REEFER` ADD got `SSM_DONOTUSE T-SSM` (tariff 33363 `FLAT
  $9999999`, the no-rate fallback), and since 2026-09-06 EVERY P-mode ADD
  on the lane (all ours - nobody else has sent one) gets the fallback;
  `SCDS P-DRY` (tariff 34546) appears only when a MODIFY makes TMS re-rate.
  Read-only evidence in TODO 2026-09-24.

The three queries live in `config.json loadDatabase.queries`, each with
exactly one `?` bind, and are what `New-LoadDbReaders` turns into the
`LoadIdReader` / `StatusReader` / `CarrierReader` scriptblocks that
`Set-ShipmentStatus` consumes. **Those scriptblocks are deliberately NOT
closures.** The first live UI run (2026-09-03, shipment 10053119) failed its
push with "`ConvertTo-LoadDbShipmentKey` is not recognized": a
`.GetNewClosure()` block resolves commands through module -> global and
cannot see a library dot-sourced into `Send-Payloads`' script scope, which
is how the UI's runspace (and any `& .\Send-Payloads.ps1`) loads it.
`powershell -File` puts the libraries in the global scope, so the suite had
passed. The readers now bake a registry id into an unbound scriptblock that
calls `Invoke-LoadDbReader` by name; `tests/15` reproduces the launch shape
in a fresh runspace. `Set-ShipmentStatus.ps1` and `Send-Payloads.ps1`
build them once, up front, so a password prompt can never land mid-run. A
`loadDatabase` section that is absent or has a blank host means "not
configured" and everything reports UNVERIFIED exactly as before.

### How it is read: `java/DbQuery.java`, source-launched

`DbCheck` only answers FOUND/MISSING; the status push needs *values*.
`DbQuery` runs one statement and prints rows in a TAB protocol
(`COLS`/`ROW`/`END`, with `\t \r \n \\` escapes and `\N` for NULL - no
trimming, whitespace is data). It is **read-only twice over**: the statement
must be a single `SELECT`/`WITH` with no `;` (anything else exits 3 without
connecting) and the connection is set read-only. A missing `END` line means
torn output and is refused, not read as zero rows.

**There is no javac on the AVD**, but SQL Developer's bundled Java 17 runtime
carries the `jdk.compiler` module, so `java -cp ojdbc11.jar DbQuery.java ...`
source-launches the file (about 3 s a call, compile included - measured
against ORAT 2026-09-03). That is the run-time path; `java/classes/DbQuery.class`
is preferred if one is ever installed. The source stays Java 6 (linted by
`tests/09`, compiled at `-target 1.6` by `Build-Embed.ps1` where a JDK 8 exists)
so the promise about the `.java` files still holds.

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
| `queue` | blank = config default, a label from `routing.queueLabels` (`LA`, `WM`, `ASB`), `BOTH` (= LA + WM), or a full queue name |
| `applicable_statuses` | `;` list of settable statuses this scenario runs against. **Blank means all four** - see "The matrix" below. A scenario unique to one status lists only that one. Replaces the old single-valued `required_status`, which encoded the wrong model; an older CSV using `required_status` still loads, read as a one-element list |
| `action_sequence` | blank derives the historical plan - `ADD;MODIFY`, plus `MODIFY2`..`MODIFY5` for each populated `modifyN_fields`. An explicit `;` list of `ADD`/`MODIFY`/`MODIFY2`..`MODIFY5` overrides it, which is what lets an ADD-only or MODIFY-only case ship as a row rather than a code change. Setting a `modifyN_fields` while omitting its `MODIFYn` fails the run rather than silently dropping that MODIFY |
| `setup_actions` | (2026-09-14) `;` list of MODIFY kinds that finish CREATING the shipment rather than test it - the second destination of a two-stop row. They go out in the **ADD phase**, **before the status push**, as their own round **after the ADD settle wait** (since 2026-09-22; before that right behind the ADD, which dropped the load to OPEN) (manifest `Phase=SETUP`; `-MsgTypes ADD` carries them, a MODIFY-only phase never does). Must be the leading MODIFY kinds of `action_sequence`; since 2026-09-24 they may be ALL of them (the case then has no MODIFY phase - the push is its test). Sent in rounds by kind (every setup `MODIFY`, `timing.setupGapSeconds`, every setup `MODIFY2` ...). A setup message that fails to send fails its case: no push, MODIFYs withheld, `SETUP FAILED` in `status-results.csv`. **`MODIFY` on every `DESTINATIONS` row (S28-S38) and `MODIFY;MODIFY2` on the load-sequence rows S27 / S39 since 2026-09-24** (owner: second stop before the push - a stop sent after the push to TENDERED / TENDER_ACCEPTED never attached, TODO.md 2026-09-22; and for the load-sequence rows "send all modify before operational status changes"); the registry is generated with `-SetupWithAdd` (`-SetupAllOn '*LOAD*SEQUENCE*'` by default) and `tests/16` derives it the same way. Blank on the other `FILL IN HERE` rows. Was blank 2026-09-15 .. 2026-09-23 (owner: "go back to normal" after the 2026-09-14 Action-ADD-behind-the-ADD shape dropped the loads to OPEN) |
| `stop_add_actions` | (2026-09-14) `;` list of MODIFY kinds sent with envelope **Action ADD** instead of MODIFY - the message that introduces a new stop (`LOAD_SEQ_130`). Real traffic adds a destination that way (`payloads/raw add_2_destination_02_ADD_45674561`). The message keeps its MODIFY kind everywhere else; the manifest's `EnvelopeAction` column says which Action it carries and `Test-Payload` checks it. **Blank on every shipped row since 2026-09-15**; the import tool only fills it with `-StopAddAction ADD` |
| `fields` | `FIELD=VALUE;FIELD=VALUE` applied to ADD **and** every MODIFY |
| `add_fields` / `modify_fields` | per-message overrides, same syntax |
| `modify2_fields` .. `modify5_fields` | each non-empty column adds one more MODIFY after the previous one (up to five in a row - the owner's destination chains, 2026-09-07). **They stack**: `MODIFYn` carries every earlier MODIFY's edits plus its own, so a column holds only what changes at that step. Fill them left to right; a blank column before a filled one fails the load (it is almost certainly a row pasted one column off) |
| `modify_ship_id` | blank = same id as ADD; `NEW` = allocate a fresh id (the never-added shape); or an explicit 8-digit id |
| `delay_seconds` | overrides `timing.addToModifyDelaySeconds` for this scenario |
| `allow_invalid_dates` | `Y` downgrades the date rule to a warning for this scenario |
| `expected_status` | blank, `PRESENT`, or `ABSENT` (anything else fails the run, BEFORE ids are burned). Overrides Verify-Ids' PostRun expectation: `ABSENT` on an ADDed id enforces absence; either value on a modify-only id turns its informational check into an enforced one. Blank keeps the defaults. PreFlight ignores it. NOTE: this is an existence check on `COMM_DTL.MSG_ID`, NOT a `COMM_STAT_CD` value check - see TODO.md |

Values may contain tokens: `{{SHIPMENT_ID}}`, `{{SCENARIO_ID}}`, `{{TODAY}}`,
`{{TODAY+n}}`, `{{TODAY-n}}` (rendered in the record's `yyyyMMdd`, see
"Field semantics"). Any other `{{...}}` left after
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

The registry is GENERATED from `scenarios-template.xlsx` by
`tools/Import-ScenarioSheet.ps1` - see SCENARIOS.md; `tests/16` fails if the
CSV drifts from the sheet. Two sheets feed it (2026-09-07): `FILL IN HERE`,
the **same-destination** group (27 rows, 2026-09-06: 17 at all four
statuses, 9 at TENDERED + TENDER_ACCEPTED, one MODIFY-only row at PLANNED,
seven rows with a MODIFY2 - 87 test cases and 197 messages on their own), and
`DESTINATIONS`, the **different-destination** group (12 rows imported
2026-09-07, one ADD then 2 to 5 MODIFYs per row, 48 cases and 204
messages), numbered on from S28. A third sheet since 2026-09-29: `Sheet1`,
the **normal-flow** group (`-NormalFlowSheets`, default `Sheet1`) - rows
that are ALWAYS ADD, status push, then MODIFY(s), never a setup message
whatever `-SetupWithAdd` / `-SetupAllOn` say (and `-NormalFlowOn`, default
`*LOAD*SEQUENCE*`, gives a row the same flow BY NAME on any sheet since
2026-09-30 evening - the DD load-sequence row), and a Sheet1 row named like
an earlier row REPLACES it (same id and position). The owner's new `Load
Sequence` pair lives there and replaced the FILL IN HERE row as
`S27_LOAD_SEQUENCE` (ADD, then one MODIFY adding stop 2), and later that
day a new PDRY dry -> reefer swap pair replaced `S23_PDRY_SWAP_PDCN_DRY_REFER`
(a replacement keeps the replaced row's statuses unless its cell names
some, so S23 stays TENDERED / TENDER_ACCEPTED), and a synthetic mirror of
that pair replaced `S22_PDRY_SWAP_PDCN_REFER_DRY` (the one row that is not
a real export, marked so in its description), so FILL IN HERE contributes
24 rows and Sheet1 three. Each row's description starts with its group.
**The full run is 39 scenarios, 135 test cases, 397 messages.** (The baseline, never-added and double-MODIFY scenarios went on
2026-09-03; the `modify_ship_id=NEW`, `modify2_fields` and `modify3_fields`
SHAPES stay supported and are proven from `tests/fixtures/scenarios-shapes.csv`.)

### WM only - the LA side is not sent

**Owner decision 2026-08-28: only `PCS.WM.I2.PAYLOAD`.** Every shipped
scenario has `queue=WM`. `BOTH` is still fully supported in code and covered
by its own test fixture, but nothing in the registry uses it.

The consequence to be aware of: the LA-vs-WM comparison described further up
as "the deliverable" **cannot happen from a WM-only run**. The report omits
the `Comparison` sheet entirely unless BOTH the LA and WM sides are in the
run, rather than shipping a page of blank LA columns that would read as
missing data (a WM + ASB run gets no sheet either - the comparison is LA vs
WM, nothing else). Put `BOTH` back in the queue column and the sheet returns
on its own.

### The send flow is BATCHED (owner, 2026-09-03: "needs to be fast")

`Send-Payloads` no longer walks the manifest one message at a time with
per-message waits. It runs two phases:

1. **ADD phase.** Every ADD goes out back to back. If a registry row asks
   for it (`setup_actions`, manifest `Phase=SETUP`), the **SETUP**
   messages follow as a **round of their own after `timing.setupGapSeconds`**
   (60 s since 2026-09-30, owner: "increase after time to 60 secs"; 30 s
   from 2026-09-24: "send adds, then send modify after 30 secs, then
   push"; before that the full ADD settle wait, 2026-09-22) -
   never right behind their ADD: that back-to-back shape
   dropped every DD load to OPEN on `run-20260915-032955` (36 failures),
   while the same second-stop message sent as a plain MODIFY to a load
   that had settled at PLANNED attached and the load stayed PLANNED
   (`run-20260922-130256`, all 12 DD cases at PLANNED, 2 legs each in
   `SHPM_T`). **Since 2026-09-24 the shipped registry has setup rows: every
   `DESTINATIONS` row's second stop** (owner, after TODO.md 2026-09-22: a
   second stop sent after the push to TENDERED / TENDER_ACCEPTED never
   attaches) - generated with `tools/Import-ScenarioSheet.ps1
   -SetupWithAdd`. The load-sequence rows `S27` / `S39` sent EVERY MODIFY
   as setup (`-SetupAllOn '*LOAD*SEQUENCE*'`) from 2026-09-24 evening - the
   setups go out **in rounds by kind** (all setup MODIFY, the setup gap,
   all setup MODIFY2) and such a case has no MODIFY phase; since 2026-09-30
   it still gets the status after MODIFY read (below), because a case that
   closes in the ADD phase was never in the after-MODIFY list and `S39`'s
   after-MODIFY columns stayed blank in every regression CSV. **Both are
   the normal flow now**: `S27` from `Sheet1` since 2026-09-29, `S39` by
   name since 2026-09-30 evening (owner: "send add then do operational
   status change then send all the modify in modify stage ... together
   with other modify" - `-NormalFlowOn`, default `*LOAD*SEQUENCE*`;
   `-SetupAllOn` empty), so S39's stop 2 and stop 3 ride in MODIFY rounds
   1 and 2 with everyone else. Then **one** settle wait (after the
   setup round when there was one, else after the ADDs) - `timing.addSettleSeconds` after a single ADD,
   `timing.batchSettleSeconds` after several, **both 120 s** since the
   evening of 2026-09-14 (the owner wants the full two minutes before any
   status is touched) - for PCS, the Logic App and TMS to absorb them. Then,
   per test case: read the status the load landed in (**status after ADD**,
   normally PLANNED), push it to the case's status, verify in the load
   database. Cases already pushed OK earlier in the run
   (`status-results.csv`) are not pushed again on `-Resume`. The pushes run
   **`statusApi.parallelPushes` cases at a time** - **1 shipped** (one after
   the other) with **`statusApi.pushGapSeconds`** (5) between cases: the
   owner found 6 at a time, back to back, caused errors in TMS
   (2026-09-14 evening). The parallel path is still there (each worker
   runspace builds its own readers and calls the same `Set-ShipmentStatus`,
   every outcome recorded through the same code) for when TMS can take it.
   The first full matrix (2026-09-14 morning) took 22 minutes for 135 pushes
   one after the other, almost all of it a JVM start per database read;
   with the persistent DbQuery server the sequential path is a fraction of
   that.
2. **MODIFY phase - in rounds** (owner, 2026-09-15). Round 1 is every
   case's MODIFY back to back, then `timing.modifyRoundGapSeconds` (**100**
   since 2026-10-15 - the owner: "in wm after each modify phase u can reduce time to 100 secs and in asb queue";
   150 from 2026-09-30: "reduce time from 240 secs to 150 secs after each
   modify phase in regression testing"; 240 from 2026-09-24: "wait 4 mins
   after you send modify"; 120 before that), round 2 every
   MODIFY2, the gap, round 3 every MODIFY3 ...
   up to MODIFY5; manifest order inside a round, cases whose push failed
   skipped and logged. A case must not get its next message straight
   after the last - with the whole matrix in every round, a case's
   messages are already minutes apart before the gap. Then **one** wait of
   `timing.afterLastModifySettleSeconds` (**100** since 2026-10-15 - the owner:
   "in wm after each modify phase u can reduce time to 100 secs and in asb queue", with its OWN
   regression floor `timing.modifyRegressionMinimumSeconds` 100 so the 150 s
   `regressionMinimumSeconds` no longer raises it; 260 from 2026-09-30
   evening: "increase time after the whole regression testing is done";
   150 for a few hours that day; 240 from 2026-09-24; 600 from
   2026-09-15, "the most TMS has been seen to take over a MODIFY") and
   **one** status read per case (**status after
   MODIFY**), written to `status-after-modify.csv` for the report. **A
   manual step at a stop** (owner, 2026-09-30): when a case matches an
   entry of `config.manualSteps` (the PDRY rows - carrier SCDS, service
   id P-DRY, set by hand in TMS) a framed yellow-on-red banner lists every
   matching case's ship id and load id (`Get-ManualSteps -Stage` /
   `Format-ManualStepBanner`), and the UI shows a red notice above the
   gate and a red gate checkbox. **Two stages since 2026-10-30**:
   `beforeStatusPush` - the STOP BEFORE THE PUSH (below), where the PDRY
   step now sits because "pdry changes can only be done in planned status"
   - and `afterStatusPush`, the Send MODIFY gate (empty now, still
   honoured); the PDRY rows themselves are pinned to origin BLDV (code BV)
   -> 21200 on every message by the import tool's `-LaneRules`. **The
   stop before the status push (owner, 2026-10-30: "after sending setup
   messages stop the process and ask me to check then we can go ahead and
   change operational status and then send modify"):** a REGRESSION run
   that sent setup messages or holds a `beforeStatusPush` case ends its
   ADD phase after the setup round, before the settle and any push -
   `Invoke-PrePushStop` writes `check-before-push.csv` (ship id, load id,
   the status TMS holds now, stops, legs per case; lib
   `Format-PrePushCheckLines`) and the banner; the push stage is
   `-MsgTypes ADD -Resume`, which waits only what is LEFT of the settle
   since the run's last setup message (`Get-LastSentUtcFromRunlog`,
   `Get-RemainingSettleSeconds` - the checking time counts), removes the
   file as the pushes begin (its presence = the push is owed, the UI's
   first gate "Push Status") and pushes. `Test-PrePushCheckWanted`,
   `config.prePushCheck.enabled`; never a single test. **A setup case
   found at OPEN is re-planned** (same day: all 33 two-stop DD cases of
   `run-20261030-164849` were at OPEN before their push, stop attached,
   TMS-side - the 2026-10-23 run with identical payloads held PLANNED):
   `Get-RowPushPlan` starts its walk at OPEN (setLoadToPlanned, tender,
   accept) when the status API has the operation
   (`config.statusApi.setupCases.replanFromOpen`), the accept falling back
   to `fallbackCarrierCode` WENL only when the re-planned load has no
   carrier (`Set-ShipmentStatus -FallbackCarrierCode`); a single-stop load
   at OPEN is still refused by name. **The
   all-setup cases join this read** (2026-09-30, `Get-AllSetupClosers` in
   `Send-Payloads`): every case with setup messages and no MODIFY-phase
   message whose push verified (status-results.csv `Ok`, re-read so this
   process's pushes count) is read with the others - `LastMsgType` is its
   closing setup message (MODIFY2) - and a MODIFY phase with nothing to send
   (that row alone) no longer returns early; it reads them at once, with no
   settle, since their messages went out before the push. The ADD-only
   phase never reads them (the UI's gate comes first). Four
   minutes still apply after the setup round before the pushes
   (`timing.setupSettleSeconds`, 240 - unchanged on 2026-09-30).
   **On `PCS.WM.I2.PAYLOAD` the wait after the ADDs is at least 140 s and
   every MODIFY-stage wait at least 100 s (since 2026-10-15; 140 from
   2026-10-05: "140 secs after each after modify phases"; 240 before - so
   a single test goes 60 -> 100 and a matrix waits 100), single test and
   matrix alike** - and, from 2026-10-05 evening, the WM queue's own
   after-last-MODIFY wait: 	iming.afterLastModifySettleByQueue 100 (150 until
   2026-10-15) REPLACES the shipped value (100 too now) for a WM run ("after modify i need to only
   wait 150 secs ... for pcs.wm.i2.payload queue only"), applied before
   the single-test rule and the floors, so a WM matrix waits 100 after its
   last MODIFY round and a WM single test 100 (150 / 140 until 2026-10-15)
   (owner, 2026-09-30 evening: "when in PCS.WM.I2.PAYLOAD after ADD we
   need to have 160 secs wait even in single test, this is the minimum",
   then "increase wait time in single and regression tests to 180 secs,
   and after modify keep at least 240 secs only for this queue"; 2026-10-05:
   "for this queue after add u will need to keep it to 300 secs", then
   "actually make it 400 secs", then, after the Azure ingestion's capacity was
   raised, "you can now decrease it to 200 secs", then "actually make it 140
   secs" - below the 150 s regression floor, so it only showed in a single
   test (60 -> 140); a matrix kept 150 - the same
   floor also sets the wait before the setup round. **2026-11-05: 95, in a
   single test AND a matrix** - owner: "reduce time in single test from
   140 secs to 95 secs and regression testing"; because a minimum cannot
   lower the 150 s regression floor, the Azure route now has its own VALUE
   for the settle after the ADDs, `timing.addSettleByQueue` `AZURE_TMS`
   95, applied at the ADD settle after the single-test rule and the
   regression floor - replacing both - and before the per-queue minimum,
   itself lowered to 95 so it cannot raise it back; never after a setup
   round (`setupSettleSeconds` 240 stands) and not at the setup gap (the
   minimum alone: a single test 60 -> 95, a matrix 150); ASB and LA are
   unlisted and keep 60 / 150):
   `timing.addSettleMinimumByQueue` and `timing.modifySettleMinimumByQueue`
   map a queue name to floors that `Get-AddSettleFloor` /
   `Get-ModifySettleFloor` apply LAST - after the single-test replacement
   and the regression floor - at the ADD settle, the MODIFY round gap and
   the after-last-MODIFY settle, so on WM 60 / 120 / 150 become 180 after
   the ADDs and 240 between rounds and before the status read (the 260
   after-last settle of the matrix and the 240 setup settle already
   qualify), never lowering anything. ASB and LA are not listed and keep
   the ordinary waits. **And a REGRESSION run
   keeps no stage wait under 150 s** (owner, 2026-09-30 evening: "even in
   the normal scenario in regression testing keep all timings which are
   less than 150 secs as 150 secs"): `timing.regressionMinimumSeconds`
   (150) is applied by `Get-RegressionFloorSeconds` at every stage wait -
   the setup gap (60 -> 150, between the ADDs and the setup round and
   between setup rounds), the settle after the ADDs (120 -> 150, then the
   per-queue minimum on top) and, until 2026-10-15, the MODIFY round gap
   and the after-last settle - whenever the manifest holds more than one
   case. **Since 2026-10-15 the two MODIFY-phase waits have their own
   floor**, `timing.modifyRegressionMinimumSeconds` (100,
   `Get-RegressionFloorSeconds -Key`; an absent key falls back to the
   plain one), so the owner's 100 s after each MODIFY phase stands in a
   matrix on WM and ASB alike ("in wm after each modify phase u can reduce time to 100 secs and in asb queue"). Not the 5 s pause between pushes (not a stage wait; 150 s there
   would add hours). A single test is not a regression run and keeps its
   own waits.
   **A SINGLE TEST waits 60 s after each stage instead** (owner,
   2026-09-29: "wait 60 secs in single tests after each stage - after all
   adds 60 secs and 1 stage of modify again wait 60 secs"): when the
   manifest holds exactly ONE test case (one scenario at one status - the
   UI's Single test mode), `Get-SingleTestSettleSeconds` returns
   `timing.singleTestSettleSeconds` (60) and it replaces the ADD settle,
   the MODIFY round gap and the after-last-MODIFY settle; any run with
   more cases keeps the regression waits. It never replaces the wait after
   a setup round (2026-09-30: with 60 s there, five DD single tests pushed
   before TMS had attached the second stop and found one leg) - after a
   setup message `setupSettleSeconds` (240) stands. `Quick-Test
   -CheckAfterSeconds` is 60 too (90 from the 2026-09-24 evening).

`-MsgTypes ADD` then `-MsgTypes MODIFY,MODIFY2 -Resume` is the two-phase form
the UI uses, with the owner's check between them; with no `-MsgTypes` both
phases run in one process. **Three stages since 2026-10-30 when the run
stops before the push** (a regression run with setup messages or a PDRY
case): `-MsgTypes ADD` (ADDs, setup round, stop + `check-before-push.csv`),
`-MsgTypes ADD -Resume` (the push stage: the settle remainder, the pushes,
the gate), then the MODIFYs; a no-`-MsgTypes` run stops the same way and
`-Resume` alone carries on from there. The manifest's `DelayAfterSeconds`
and the `delay_seconds` scenario column are still recorded but no longer
waited on.

**Load-database reads go through ONE JVM per run** (2026-09-14):
`java/DbQuery.java --serve` keeps the process and its connection open and
answers one statement per request line over stdin/stdout, same protocol as a
one-shot run (`ERR<TAB>msg` on a failed statement, the process survives).
`New-LoadDbReaders` starts it on the first read and `Close-LoadDbReaders`
(in every caller's `finally`) stops it; a server that cannot start falls
back to one JVM per read. Measured on the AVD: 2.3 s for the first read
(JVM start + source compile + connect), 84 ms per read after that, against
2.2 s per read before. The first full matrix made ~720 reads.

### The regression CSV (`reporting.regressionCsvDir`, default `results/`)

The owner's review artefact. One file per run named `<yyyyMMdd-HHmmss>.csv`
(local time, when the ADD phase started; remembered in
`out/<RunId>/regression-csv.path` so the MODIFY phase finds the same file),
one row per test case:

| Column | Written by | Meaning |
|---|---|---|
| `TestCase`, `TestName`, `ShipmentId` | ADD phase | `S03_ORIGIN_CHANGE@TENDERED`, the scenario's name, the 8-digit number |
| `LoadId` | ADD phase | `LD_LEG_ID` resolved from the TMS database |
| `StatusAfterAdd` | ADD phase | status read after the settle wait, before any push |
| `StatusChange` | ADD phase | the status the case was pushed to |
| `StatusAfterChange` | ADD phase | the status verified after the push (`FAILED` if the push failed) |
| `CarrierAfterAdd`, `ServiceAfterAdd`, `LegsAfterAdd` | ADD phase | (2026-09-22) what TMS made of the load once it was at its status: `LD_LEG_T.CARR_CD`, `LD_LEG_T.SRVC_CD` (the **service id** the owner reads in TMS - `T-DRY`, `T-REEFER`, `P-DRY`, `T-SSM`; TMS rates the load to it, the harness never sets it) and the shipment's **legs** - the `SHPM_T` rows `S<id>_1_1`, `S<id>_2_1` ..., one per destination. Read through `loadDatabase.queries.loadFactsSql` / `legsSql`; blank when those are not configured |
| `ChangesAfterAdd` | ADD phase | (2026-09-30, owner: "add rows in the result doc of what changed ... do the ones that change only") what this case CHANGES, as TMS held it after the push - ONLY the groups the case's own payloads change, one cell, comma-separated: `alc=Y`, `origin=STL`, `dest=L1:30500 L2:21200`, `pickup=<from>..<to>`, `delivery=<from>..<to>`, `commodity=DRY service T-DRY`, `weight=<BS_WGT>..<TOT_PCE>`. Per leg (`L1` / `L2`) when the shipment has several. The groups, their record fields and their `SHPM_T` columns are `config.loadDatabase.changeFacts`, read by `legDetailsSql`; which groups a case gets is decided by diffing its consecutive payloads (`Get-CaseChangeGroups`), so a non-alc case shows `alc` only and a DD case shows `dest` per leg. Mapping proven on `run-20260930-011113`: alc = `RFRC_NUM3` (Y when `NON_ALC_FLAG` is N), pickup window = `FRM_PKUP_DTT..TO_PKUP_DTT` (follows `DATE_197` + `TIME_205`, not the 49/63 stamps - S03's pull-date move left it unchanged), delivery date = `TO_DLVY_DTT`, commodity = `CDTY_CD`, weight / pieces = `BS_WGT` / `TOT_PCE` |
| `StatusAfterModify` | MODIFY phase | the status read after the settle wait following the MODIFY |
| `CarrierAfterModify`, `ServiceAfterModify`, `LegsAfterModify` | MODIFY phase | the same three facts read after the MODIFYs. `LegsAfterModify` = 1 on a two-stop case IS "the second leg was not created"; a blank carrier with a new service IS "TMS re-rated it and found no carrier" (the OPEN cases) |
| `ChangesAfterModify` | MODIFY phase | the same groups as `ChangesAfterAdd`, read after the MODIFYs - the two cells side by side are "what changed" (`alc=Y` -> `alc=N`) |
| `PassFail` | **the owner** | never written by the harness; preserved on every update |
| `Notes` | both | read errors and fault text, verbatim |

`Update-RegressionCsv` merges by `TestCase`, only ever overwrites a column
with a non-blank value, never touches `PassFail`, and appends cases it has
not seen (the never-added MODIFY scenario only appears in the MODIFY phase).
The folder is gitignored - it carries real ids and the owner's verdicts.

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
   reached, status after MODIFY, **carrier / service and legs after the
   push and after the MODIFYs** (2026-09-22, plain facts from the load
   database, see the regression CSV columns), per-step ADD/MODIFY/MODIFY2
   outcome, DB verification, first/last send timestamps, error. A
   MODIFY-only case shows its one id under `Shipment Id`.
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

**Some tariffs accept the tender the instant it is offered** (first full
matrix run, 2026-09-07: every reefer load on `LA -> 10275` and the dry
`STL -> 51229` load went `PLANNED -> 320` on `processTender` alone; eight
cases failed for it). **Solved at the source the same night:** the TMS
tender dialog's "Auto-Accept" choice is a request field -
`processTender.AutoAcceptControlEnumVal` (`AUTOACCEPTCTRL_FALSE` = "Do not
Auto-Accept Tender", `_TRUE`, `_USEDEFAULT`; from the TransportationManager2
WSDL, which IS fetchable with the API token at `<baseUrl>?wsdl`, 7.4 MB).
It sits after `LoadTenderData` in the sequence; the older `AutoAcceptFlag`
is obsolete per the WSDL. `config.statusApi.tender.autoAcceptControl`
carries it, the shipped value is `AUTOACCEPTCTRL_FALSE`, blank omits the
element. Proven live on the worst lane (S09, reefer `LA -> 10275`, shipment
95000548, load 23358546): held at 310 for minutes, MODIFY sent, status fell
back to PLANNED as every TENDERED case does. The ladder below stays as the
safety net for any lane that still overshoots. `Set-ShipmentStatus` walks a LADDER
(`PLANNED -> TENDERED -> TENDER_ACCEPTED`) rather than a fixed step list: it
reads the load's status before the first call, skips any step the load has
already passed, treats arriving at the target early as success (with a Note
saying the carrier auto-accepted, which lands in the regression Notes), and
fails BY NAME when the load is carried PAST the target - `TENDERED` cannot be
held on such a lane, and the error says to run that scenario at
`TENDER_ACCEPTED` or narrow `applicable_statuses`. The same ladder makes a
re-push after `-Resume` idempotent: a load already at its target gets no
call. Never "correct" an overshoot; there is no call that takes a load back
from 320 to 310. A failed push does NOT fail the ADD phase (counted apart, in
`pushFailed`): the ADDs went out, the case is recorded in
`status-results.csv`, the UI still writes the interim report and opens its
gate, and the MODIFY phase is where that case surfaces as SKIPPED / failed.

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
accepts. **Do not "correct" it.** The return-to-open operation is
`processLoadReturnToOpen` - lower-case p like the other two; the brief's
`ProcessLoadReturnToOpen` is rejected as "not defined" (see below). The
transition map key inside the code is still spelled the old way; only the
wire names, from `config.statusApi.operations.returnToOpen`, matter.

**A second transport since 2026-10-05: JSON, for the WM queue only.** The
owner: the WM route's TMS "needed json api calls instead of soap calls".
`statusApi.byQueue."PCS.WM.I2.PAYLOAD"` names the non-prod Azure APIM
`transportLoadUpdates` endpoint with `protocol: json`, credential target
`TMS_APIM_KEY` (env var or Credential Manager; sent as
`Ocp-Apim-Subscription-Key`, no Basic auth, no SOAPAction) and
`json.templates` - one request per operation, copied from the owner's
brief: `returnToOpen` (an ARRAY, with `planId` 9999), `tender` (an
object, `autoAcceptControlCode` `AUTOACCEPTCTRL_NULL` as given),
`tenderAccept` (an object, `carrierId` from the load, `tenderAcceptedBy`
"EDI"), and `setLoadToPlanned` (carried, never sent: PLANNED needs no
call). `New-StatusApiJsonBody` substitutes the whole-string placeholders
by walking the parsed template, so a value can never break out of its
string and a one-element array stays an array (`ConvertTo-Json
-InputObject`). `Invoke-StatusApiRequest -Protocol json` posts the `[uri]`
as is - .NET keeps the `%2F` the APIM route needs. Failure is a non-2xx
with its body verbatim; a 4xx is never retried, 0 / 5xx are. **And a 200
is not success**: APIM acknowledges the document with 200 and TMS's
verdict sits in the body - `applicationResponseMessageHeaderLevel.
applicationResponseStatusCode` "ERROR" with the reason under
`applicationResponseErrorOrWarning[].errorOrWarningCodeDescription[].value`
(seen 2026-10-05: "Invalid status transition: Cannot tender or update
tender for load 23734580: The load is either suspended or not a built
load"). `Get-StatusApiJsonBodyError` reads it exactly as a SOAP fault
inside a 200 is read: a rejection, failed at once, every message verbatim,
never retried, no poll. The tender template sends `AUTOACCEPTCTRL_FALSE`
(the brief's `AUTOACCEPTCTRL_NULL` let NAFL / HJCS loads auto-accept, 8 of
38 TENDERED cases on run-20261005-193738); FALSE is accepted by APIM
(WENL load tendered and held). The transition
map, the carrier rule, `SystemPlanID` and the poll are the same code; the
resolver (`Resolve-HarnessConfigForQueue`) merges the entry for that queue
in Send-Payloads (main thread and status workers alike) and in
`Set-ShipmentStatus.ps1 -Queue`. ASB and LA keep the shipped SOAP section
untouched. **Verified live 2026-10-05 evening**: OPEN (load 23734537),
TENDERED (23734533) and TENDER_ACCEPTED (23734532), each a 200 from APIM
and each confirmed by the `CUR_OPTLSTAT_ID` poll in the WM database within
six seconds; `planId` 9999 accepted, `carrierId` = the load's `CARR_CD`,
`AUTOACCEPTCTRL_NULL` held TENDERED on that lane. The secret is resolved
before the first ADD (Send-Payloads) so a missing key stops a run with
nothing sent; the first matrix run through Send-Payloads on this path is
the remaining proof for the batch flow.

**What is still NOT proven. Do not build on either without checking.**

1. **The load-database lookups are PROVEN against the live TMS database
   (2026-09-03) but have not yet driven a real status push.**
   `tools/Probe-LoadDb.ps1 -ShipmentNumber 45675641` connected as `SUPPORT`
   to `ABIQATM`, found all four tables (owner `FMX_ABI_P1`) with the expected
   columns and types, and resolved the shipment through the configured
   queries to load `23357497`, status `305 PLANNED`, carrier `WENL` - exactly
   one row each. The stored key turned out to be `S45675641_1_1` (no
   underscore after the S), and `shipmentKeyFormat` was corrected to
   `S{SHIPMENT_ID}_1_1`. What remains unproven is the whole chain on a
   shipment the harness itself created: ADD -> load appears -> `processTender`
   -> poll sees `310`. `run-live-01` is staged for exactly that and awaits a
   human go. The manual path (`-SystemLoadId` / `-CarrierCode`,
   `Send-Payloads -SystemLoadIdCsv`) still works and still wins when given.

   (History: 2026-08-06 to 2026-08-28 were spent proving that `PCS_RO` on
   ORAT cannot see any of this - 25 candidate column names, zero hits, one
   non-internal owner in the whole instance. That was correct: ORAT is the
   PCS database and never held the load tables. The schema names in the
   original handoff were right; only the database was wrong.)
2. **`PLANNED` -> `OPEN` is VERIFIED (owner, 2026-09-03 evening: a real load
   reached 300 through the UI). The reason for the earlier failure was the
   operation name in the brief, not the plan id.** All four settable statuses
   have now been driven and verified live. History of how:
   The first live attempt (2026-09-03, `S04_DEST_CHANGE@OPEN`) got
   `com.i2.cis.api.operation.OperationException: Operation name
   ProcessLoadReturnToOpen is not defined` - so the earlier 500 was the name,
   not the plan id. `tools/Probe-StatusApiOperation.ps1` then tested 12
   candidates against TS1 with load id `0` (the service checks the name
   before the load, so nothing real is touched): only
   **`processLoadReturnToOpen`** (lower-case p) and `processTenderCancel`
   are defined. The element and OperationName now come from
   `config.statusApi.operations.returnToOpen`, set to the accepted spelling.
   Both defined names returned **HTTP 200 with no fault for load id 0** -
   which is why a 2xx from this service is never treated as proof and the
   `CUR_OPTLSTAT_ID` poll is the only verification - and it is what verified
   OPEN.

3. **The status MOVES after the MODIFY, and the harness now records where
   to.** Live runs on 2026-09-03: `TENDERED` fell back to `PLANNED`, and
   `TENDER_ACCEPTED` back to `TENDERED`, once the MODIFY had been processed.
   Whether that is expected TMS behaviour (a re-plan / re-tender on change)
   or a defect in the integration is the **owner's call** - the harness
   does not judge it. **Owner's call, 2026-09-03: ignore it for now** - it is
   probably a payload issue, to be revisited after the payloads are edited
   and the test cases are expanded (both later-stage work). Until then the
   `Status After MODIFY` column is informational only. After each case's LAST message (`MODIFY`, or `MODIFY2`
   when there is one) `Send-Payloads` watches the status for
   `statusApi.verify.afterModifyObserveSeconds` (120 s), stopping early the
   moment it leaves the pushed status, and writes one row per case to
   `status-after-modify.csv`. The report shows it as **`Status After
   MODIFY`** (green "held", amber "changed after Ns", amber UNVERIFIED) plus
   a Summary count; it never changes the PASS/FAIL verdict. It is kept out of
   `status-results.csv` on purpose: that file's `Ok` gates the MODIFY.

**Verification is a DB poll, never the HTTP response.** After each call the
client polls for `CUR_OPTLSTAT_ID` until the expected status appears or the
timeout expires. A 200 is not proof: SOAP services return faults with a 200
status, so every response is checked for a fault regardless of code. With no
status reader available the result is `UNVERIFIED` and `Ok=$false` - honestly
unverified, never a silent pass. `statusApi.statusIdMap` carries the full
confirmed 13-value map (the table above, confirmed 2026-08-28); an id outside
it still reports as `UNMAPPED(<id>)` rather than being guessed.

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

## Message families - SSM, WRS, WMS (2026-10-06)

Everything above describes the SSM record. The owner's `Modify Nonssm`
sheet brought two other message shapes, and the harness now models a
shape as a FAMILY (`config.families`; SSM is the default, built from the
keys that always existed - nothing about the SSM path moved):

| | SSM | WRS | WMS |
|---|---|---|---|
| envelope | PCSHeader SSM/ITM + `<Data>` | PCSHeader **WRS**/ITM + `<Data>` | none - the whole `MessageData` XML is the record (`recordIs: payload`) |
| record | 3341 chars, `fieldmap.csv` | 194 chars, `fieldmap-wrs.csv` | 860 chars, `fieldmap-wms.csv` (offsets into the message; the attributes are fixed-width) |
| shipment id | `SHIP_NUM_A` / `SHIP_NUM_B`, 8 digits at 2 / 18 | `SHIP_NUM`, 8 digits at 1, starts with 2 | `RMR_KEY`, 6 digits + a space (`RMRKey="639829 "`) |
| action | `<Action>` ADD / MODIFY | `<Action>` | `SMTStatus` NEW / MODIFIED (`actionField`) |
| dates | yyyyMMdd | yyyyMMdd (the stamps at the SSM offsets) | **ddMMyyyy** (`kind: date:ddMMyyyy` in the map; `{{TODAY+n\|ddMMyyyy}}`) |
| ids | 10450001.. (+ pool), `next_id.txt` | 28000001.., `next_id_wrs.txt` | 800001.., `next_id_wms.txt` |
| TMS key | `S<id>_1_1` | `W<id>_1` | `R14<id>` (BLDV's prefix - the sheet's payload since 2026-10-08; GRAN R90, JKSV R7) |
| after ADD | PLANNED, then pushed | **OPEN**, then pushed UP (since 2026-10-08) | **OPEN**, then pushed UP (since 2026-10-08) |
| registry | `scenarios.csv` | `scenarios-nonssm.csv` | `scenarios-nonssm.csv` |

The "after ADD" facts were PROBED, not assumed (2026-10-06): the owner's
own sends of the sheet's payloads sit in the WM TMS as `W25575671_1`..
`W25575676_1` and `R90639829`, every one at `CUR_OPTLSTAT_ID` 300 with no
carrier. Until 2026-10-08 that was the whole story (`statusPush false`:
verified at OPEN with `Set-ShipmentStatus -VerifyOnly`, one case per row,
"verified at OPEN" in `status-results.csv`). Then the owner: "for modify
non ssm testing only open is getting tested for regression testing - i
want all status" - so both families are now PUSHED, and the push starts
where the ADD left the load. The transition map is keyed by the start
(`Get-StatusTransitionPlan -FromStatus`; `Set-ShipmentStatus -FromStatus`
gets the family's `addLandsAt` from Send-Payloads, both paths): from OPEN
the ladder is OPEN -> PLANNED -> TENDERED -> TENDER_ACCEPTED, with OPEN
needing no call, PLANNED one `setLoadToPlanned` (the APIM JSON template
the 2026-10-05 brief carried "for completeness"), TENDERED that then the
tender, TENDER_ACCEPTED then the accept - each step verified by the
CUR_OPTLSTAT_ID poll as ever, a load found further up met where it is, a
load off the ladder (TENDERED when PLANNED is wanted) refused by name. The
carrier is read AFTER the planning step and before the tender, because an
OPEN load has none; no carrier at PLANNED = the tender held back, the case
failed at PLANNED by name, as the up-front read does on an SSM load.
On a SOAP queue `setLoadToPlanned` is the operation
`config.statusApi.operations.setLoadToPlanned` names (2026-11-02, the ASB
queue; `element` / `operationName` / optional `envelope` lines with
`{{element}}` `{{operationName}}` `{{loadId}}` `{{planId}}`, the built-in
body being the LoadPlan shape return-to-open takes; lib
`Get-StatusApiSoapOperations`, `Get-SetLoadToPlannedSoapGapText`); with
the name blank it fails by name with nothing sent, never a guessed
operation name (TS1, 2026-09-03) - `tools\Probe-StatusApiOperation.ps1
-For setLoadToPlanned` finds the name, `Set-ShipmentStatus.ps1
-FromStatus OPEN -WhatIfEnvelope` shows the body. The
SSM map is the PLANNED entry, byte for byte what it was. `statusPush
false` keeps its meaning for a family that must never be pushed; no
shipped family uses it. A non-SSM case is therefore ADD, the settle wait,
the push from OPEN, the gate, the MODIFY round, the status after MODIFY -
exactly an SSM case one rung lower. Send-Payloads builds one reader set per family
(`Resolve-HarnessConfigForFamily` merges the family's key formats over
`loadDatabase`, AFTER the queue resolution picked the database), and the
parallel worker does the same per item. Verify-Ids groups ids by queue
and family and checks each with its key.

A row names its family in the `family` column (blank = SSM; the loader
validates against config and width-checks against the family's map via
`-FieldMaps`); the manifest carries `Family`; `Get-RowFamily` reads it
back (old manifests = SSM). The import tool reads the `Modify Nonssm`
sheet as WRS (`-SheetFamily`) with its `*WMS*` row as WMS
(`-FamilyByName`), diffs each row against its family's baseline, keeps the
sheet's dates RELATIVE to the ADD's earliest date (TODAY+n per message,
in the field's own pattern) and applies none of the SSM rules; a missing
family baseline is written from the sheet's first ADD of that family with
`-OutPath`. Baselines are data (gitignored); the tests run on the
SYNTHETIC fixtures `tests/fixtures/family-*`. A new shape is a
`config.families` entry + a field map + a baseline - no code.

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
**A first gate since 2026-10-30:** when the sender stopped before the
status push (`check-before-push.csv` in the run folder - setup messages
went out, or a PDRY case needs its manual step while the loads are
PLANNED) the same box and button read "I have checked the shipments after
the setup messages" / **Push Status** (`$sync['PushPending']`); pressing
it runs the push stage (`Send-Payloads -MsgTypes ADD -Resume`, Phase
`PUSH`), and the Send MODIFY gate opens only once that has cleared the
file. The check list is shown in the log by the lib's
`Format-PrePushCheckLines`; no interim report is written at the first
gate (there are no status results yet).

Two runner capabilities exist to support it, both usable headless because
that is the rule:

- `Generate-Payloads -Only <ids>` (filters BEFORE id allocation, so an
  unselected scenario costs no shipment numbers), `-Statuses <status>` (the
  single-test mode override) and `-Queue LA|WM|ASB|BOTH|<full name>` (the
  window's **Queue** box, 2026-09-07: overrides every row's queue column
  for that run, resolved by the same rule as the column so a typo fails
  before any id is burned). The banner shows the SELECTED queue, not
  config's `mq.queue` default - that default is only what a blank queue
  column means, and showing it made the window say `PCS.LA.I2.PAYLOAD`
  while every row went to WM. The box defaults to the side the registry
  rows agree on (WM) and is frozen from the ADD phase until the MODIFYs
  have gone, because the queue is baked into the manifest.
- `Send-Payloads -MsgTypes ADD` then `-MsgTypes MODIFY,MODIFY2,..,MODIFY5 -Resume`,
  which is the two-phase flow, and `-CancelFlag <hashtable>`, checked
  **between messages** so a run stops at a boundary rather than mid-put.
  The status push runs in the ADD phase (after the ADD-to-MODIFY gap, 120 s
  by owner decision 2026-09-03). **The MODIFY phase seeds its skip list from
  `status-results.csv`** (last outcome per test case), because it is a fresh
  process: without that, every shipment that failed its push would still get
  its MODIFY, which is exactly the false result the skip exists to prevent.
  A MODIFY-only phase builds no readers and needs no load-database password.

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
13. **A real send of ADDs requires a PASSING `Verify-Ids -Mode PreFlight` for
    the run** (added 2026-09-03 after the owner asked whether ids were being
    checked - until then PreFlight was a runbook step the UI never ran).
    PreFlight now checks BOTH databases: the id must be absent from PCS
    (`COMM_DTL.MSG_ID`) and, when `loadDatabase` is configured, absent as a
    shipment in TMS (`SHPM_T.SHPM_NUM = S<id>_1_1`, one IN-list query per 900
    ids). An id TMS already has would make the ADD a silent MODIFY. The UI
    runs PreFlight in its ADD phase and stops before the queue if it fails;
    `Send-Payloads` refuses ADDs without `verify-preflight-results.csv`
    covering every ADD id with `Ok`. `-SkipIdCheck` is the deliberate
    override; the UI never uses it.

## Background (why this exists)

Triaging `ModifyActionSSMLegacyMSG` failures in the
`TMS-Inbound-Integrations-Prod` Logic App from Datadog exports, and separately
building ordered MODIFY processing (a Service Bus topic feeding
`CallModifyFAInSequence` in the `la-tms-inbound-integrations` Logic App
Standard). Until this harness, payloads were sent by hand through MQ Explorer.
