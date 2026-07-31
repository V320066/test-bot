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
29 real payloads and which are ASSUMED - verify assumed ones with
`Show-Record.ps1` against a real sample before relying on them.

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
**The file currently in the repo is SYNTHETIC** (built by
`tools/New-SyntheticBaseline.ps1`) so the harness and tests run end to end.
Before real sends, replace it with a real record:

```
.\Import-Sample.ps1 -SamplePath <real MODIFY payload.xml>
```

If a real ADD differs structurally, import one with `-Kind Add` to create
`templates/record-baseline-add.txt`; ADD messages then start from that.

## Database - Oracle

| Setting | Value |
|---|---|
| Host / port / service | `10.48.22.178` / `3105` / `ORAT` |
| User | `PCS_RO` - **read-only**, verification only |
| Shipment column | **`MSG_ID`** holds the 8-digit shipment number (in `SHPM_T`) |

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

Schema in use: `SHPM_T` (`MSG_ID`, `SHPM_ID`, `SHPM_DESC`,
`MRGE_CSLD_SEQ_NUM`), `LD_LEG_T` / `LD_LEG_DETL_T` (`LD_LEG_ID`, `CARR_CD`,
`CUR_OPTLSTAT_ID`), `ELMT_T`.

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

| Column | Meaning |
|---|---|
| `scenario_id` | unique key; duplicate ids fail the run |
| `description` | free text |
| `queue` | blank = config default, `LA`, `WM`, `BOTH`, or a full queue name |
| `fields` | `FIELD=VALUE;FIELD=VALUE` applied to ADD **and** MODIFY |
| `add_fields` / `modify_fields` | per-message overrides, same syntax |
| `modify2_fields` | if non-empty, a **second** MODIFY is generated and sent after the first (the two-MODIFYs-in-a-row shape) |
| `modify_ship_id` | blank = same id as ADD; `NEW` = allocate a fresh id (the never-added shape); or an explicit 8-digit id |
| `delay_seconds` | overrides `timing.addToModifyDelaySeconds` for this scenario |
| `allow_invalid_dates` | `Y` downgrades the date rule to a warning for this scenario |

Values may contain tokens: `{{SHIPMENT_ID}}`, `{{SCENARIO_ID}}`, `{{TODAY}}`,
`{{TODAY+n}}`, `{{TODAY-n}}` (yyyyMMdd). Any other `{{...}}` left after
resolution fails the run. Field values are padded by the field map, so
`ORIGIN_1=FCL` is safe - never rely on trailing spaces surviving a CSV editor.

**Adding a scenario is a row in this file, never a code change.**

### out/&lt;RunId&gt;/manifest.csv (written by Generate-Payloads)

`RunId, Seq, ScenarioId, Description, Queue, QueueLabel, MsgType (ADD|MODIFY|MODIFY2),
LegacyShipNum, File, AppliedFields, DelayAfterSeconds`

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
