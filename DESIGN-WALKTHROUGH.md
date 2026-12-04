# The MQ shipment test harness - design, history and end-to-end walkthrough

Written 2026-09-30 from the code, `CONTEXT.md`, `SCENARIOS.md`, `TODO.md`,
`RUNBOOK-AVD.md`, `config.json`, the test suite and the run artefacts under
`out/`. It is a long read on purpose: it is meant to let someone who has
never seen the project demonstrate it, explain every decision that shaped
it, and find the function behind any behaviour. Where a decision was the
owner's, the owner's words are quoted as `TODO.md` records them.

How this document is organised:

| Part | What it covers |
|---|---|
| 1 | What the harness is for and what it replaced |
| 2 | The systems around it (MQ, PCS, the three routes, two TMS instances, the status API) |
| 3 | The environment constraints and the coding rules they forced |
| 4 | Architecture at a glance - files, layers, data flow, run artefacts |
| 5 | The payload: envelope, fixed-width record, field map, dates, legs |
| 6 | The baseline record and the real samples |
| 7 | The scenario registry: the owner's workbook, the import tool, the 39 rows |
| 8 | The matrix model and shipment ids |
| 9 | A run end to end: generate, prove, pre-flight, ADD phase, setup round, pushes, the gate, MODIFY rounds, reads, post-run, report |
| 10 | Every wait and where its value came from |
| 11 | The operational status API client |
| 12 | The databases: PCS, the Oracle TMS, the Azure SQL TMS, DbQuery, the readers |
| 13 | The MQ transport: Java 6, reflection, the BOM bug |
| 14 | Reporting: the regression CSV, the workbook, the journal |
| 15 | The UI and the gate |
| 16 | The guardrails, in one list |
| 17 | The decision log, by date |
| 18 | Failures and incidents: what broke, why, what changed |
| 19 | What has been proven live, with the evidence |
| 20 | Open items |
| 21 | Function reference, file by file |
| 22 | The test suite |
| 23 | Glossary |

---

## 1. What the harness is for

A shipment integration takes an `ADD` message (create a shipment) and later
`MODIFY` messages (change it) off IBM MQ queues and turns them into loads in
Blue Yonder / JDA TMS. Three implementations of that integration exist side
by side: the legacy WebMethods route, the new Azure Logic Apps route, and
since 2026-09-13 an Azure Service Bus route. The team needed to prove, for a
growing set of business scenarios, that a change sent to a shipment while its
load sits at a given operational status (PLANNED, OPEN, TENDERED,
TENDER_ACCEPTED) is handled correctly.

Before this harness, every payload was put by hand through MQ Explorer's
"Put Test Message" dialog, one at a time, with the shipment number edited by
hand inside a 3341-character fixed-width record where a single stray space
changes the meaning of the message. There was no record of what was sent, no
proof the bytes were right, and no way to repeat a run.

The harness replaces that with:

- a **registry of scenarios** generated from the owner's own real payloads;
- a **generator** that edits the record at byte offsets and writes every
  payload to disk exactly as it will be sent;
- a **proof step** that diffs every payload against the baseline and refuses
  to let a byte change outside the fields the scenario meant to change;
- a **sender** that puts the messages on MQ in a batched, resumable flow,
  pushes each load to its target operational status through the TMS SOAP
  API, verifies the status in the TMS database, and reads back what TMS made
  of the load;
- a **verifier** that checks shipment ids before and after a run in the
  databases that actually hold them;
- a **report**: a per-run regression CSV the owner marks up, and a real
  `.xlsx` workbook;
- a small **WinForms UI** whose only purpose is a human gate between the ADD
  phase and the MODIFY phase.

The deliverable, by the owner's decisions of 2026-08-28 and 2026-09-03, is
the **WM-side regression matrix**: every scenario at every settable status
against `PCS.WM.I2.PAYLOAD`, with the status pushed and verified between the
ADD and the MODIFY. The original idea of diffing the LA and WM sides scenario
by scenario was dropped (owner, 2026-09-03: no LA-vs-WM comparison), and
`DELETE` is out of scope.

Today the registry holds **39 scenarios**, which at the four statuses make
**135 test cases** and **397 messages** per full run.

---

## 2. The systems around the harness

```
                     +---------------------------+
                     |  owner's workbook (.xlsx) |  real ADD / MODIFY payload pairs
                     +-------------+-------------+
                                   | tools/Import-ScenarioSheet.ps1
                                   v
                           scenarios.csv  (generated, tests/16 pins it)
                                   |
   templates/record-baseline.txt   | Generate-Payloads.ps1
   fieldmap.csv, config.json ----->|
                                   v
                      out/<RunId>/*.xml + manifest.csv
                                   |
                  Test-Payload.ps1 | byte proof + SHA-256   (verify-payloads.csv)
                  Verify-Ids.ps1   | PreFlight: id absent in PCS and TMS
                                   v
                     Send-Payloads.ps1  --java MqPut-->  IBM MQ  STLSG182 (TEST)
                                   |                         |
                                   |          +--------------+----------------+
                                   |          |              |                |
                                   |   PCS.LA.I2.PAYLOAD  PCS.WM.I2.PAYLOAD  PCS.WM.I2.PAYLOAD_ASB
                                   |   (legacy WebMethods) (Azure Logic Apps)  (Azure Service Bus)
                                   |          |              |                |
                                   |          v              v                v
                                   |      PCS message log  Azure SQL TMS   Oracle TMS (TS1)
                                   |      (ORAT, COMM_DTL)  bg18ts2tmdb     ABIQATM
                                   |                                          ^
                                   |  status push (SOAP: processTender,       |
                                   +--processTenderAccept,-------------------- TransportationManager2 (TS1)
                                   |  processLoadReturnToOpen)
                                   |  status read / load facts: SELECT via DbQuery (Oracle) or SqlClient (Azure SQL)
                                   v
              status-results.csv, status-after-modify.csv, runlog.csv, results/<stamp>.csv
                                   |
                     Publish-RunReport.ps1 -> reports/report-<RunId>-<stamp>.xlsx
```

The pieces, and the names the project uses for them:

| Thing | Where | What it is |
|---|---|---|
| Queue manager | `STLSG182`, host `stlsg182:1414`, channel `SYSTEM.DEF.SVRCONN`, user `mqm`, CCSID 1208 | The TEST-tier MQ. Anything matching `*PR*` or `*BPR101` is Production and is refused. |
| `PCS.LA.I2.PAYLOAD`, label `LA` | config `routing.queueLabels` | Feeds legacy WebMethods. The naming reads backwards but is confirmed. |
| `PCS.WM.I2.PAYLOAD`, label `WM` | same | Feeds the Azure Logic Apps route. Its loads land in the **Azure SQL** TMS (`bg18ts2tmdb`), discovered 2026-09-30. |
| `PCS.WM.I2.PAYLOAD_ASB`, label `ASB` | same | The Azure Service Bus route, added 2026-09-13. Its loads land in the Oracle TMS. Most matrix runs since 2026-09-14 went here. |
| PCS | Oracle `10.48.22.178:3105/ORAT`, user `PCS_RO` | The integration message log. `COMM_DTL.MSG_ID` holds `0` + the 8-digit shipment number. Never held load data. WM-route messages are not logged here at all. |
| TMS load database (Oracle) | `64.26.227.46:1521`, SID `ABIQATM`, user `SUPPORT` | Blue Yonder / JDA TMS test instance TS1. `SHPM_T`, `LD_LEG_DETL_T`, `LD_LEG_T`, `CARR_T`. Where load ids, statuses, carriers, services and legs live. |
| TMS load database (Azure SQL) | `otldgx8t2ubgijn8f437kd9x.database.windows.net:1433`, db `bg18ts2tmdb`, user `hu_ro_tmuser` | The WM route's own TMS. Same table names, reached through .NET SqlClient. |
| Status API | `https://abus-tms-mulews-ts1.jdadelivers.com/webservices/services/TransportationManager2` | SOAP service (Apache Axis) that tenders, accepts and returns loads to open. Basic auth token in Credential Manager. The WM TMS's equivalent endpoint is still unknown (open item). |

Credentials never live in files. Each secret resolves in the same order: an
environment variable, then a Windows Credential Manager generic credential,
then an in-memory prompt. The targets are `TMS_DB` (PCS), `TMS_LOAD_DB` (the
Oracle TMS), `TMS_WM_DB` (the Azure SQL TMS) and `TMS_STATUS_API` (the token).

---

## 3. Environment constraints and the rules they forced

The harness runs inside a locked-down Azure Virtual Desktop. Every hard rule
in `CLAUDE.md` traces back to one of these constraints.

| Constraint | Rule it produced |
|---|---|
| Windows PowerShell **5.1** only, no modules installable | No ternary, no `??`, no `-AsHashtable`, no 3-argument `Join-Path`. UTF-8 without BOM is written through `UTF8Encoding($false)`, never `-Encoding UTF8` (5.1 adds a BOM). |
| No admin rights, nothing installable, no MQ client | Transport is Java using MQ Explorer's **own** JRE and bundled jars. |
| MQ Explorer's JRE is IBM J9 **Java 1.6** | `MqPut.class` and `DbCheck.class` are class-file major version 50; the `.java` sources use no generics, diamond, try-with-resources, multi-catch, lambdas or `java.nio`. They are compiled elsewhere with a JDK 8-11 and shipped as base64 inside one-file installers. |
| No `javac` on the AVD, but SQL Developer's bundled Java 17 carries `jdk.compiler` | `java/DbQuery.java` is **source-launched** at run time; it stays one file with no dependency beyond `java.sql`. |
| `powershell.exe -File` is the documented launch | `$PSScriptRoot` is empty while parameters bind, so no `param()` default may use it; paths default to `''` and resolve in the body. A test enforces it. |
| `powershell.exe` defaults to MTA, WinForms needs STA | The UI is launched by `ui\Start-Harness.cmd` which passes `-STA`. |
| Native programs write to stderr on success and `$ErrorActionPreference='Stop'` turns that into a terminating error | Every external call goes through `Invoke-NativeCommand`, which drops to `Continue` for the call. |
| `[Console]::InputEncoding` on the AVD is UTF-8 **with BOM** | `Invoke-NativeCommand` swaps in a preamble-free UTF-8 for the duration of a piped call. Without that the Oracle password arrived with U+FEFF in front of it (see Part 18). |
| AVD profiles may be non-persistent | Id allocation state is in `state/`; pre-flight re-checks every id against the databases before any send. |
| Development happens on a Mac under PowerShell 7 | Everything stays 5.1-compatible; the suite runs under `pwsh`; 9 tests fail on Windows on `.sh` stubs and that is environmental. |
| Libraries are dot-sourced into a **script** scope by `& .\Script.ps1` and by the UI's runspace | No `.GetNewClosure()` in library code: a closure's scope chain is module -> global and cannot see those functions. State is parked in a `$script:` registry and unbound scriptblocks are handed out. |

Two more rules are about data rather than the platform:

- **The whitespace inside the record is data.** Nothing trims, collapses or
  reflows anything between `<Data>` and `</Data>`. Records are extracted with
  a regex, never an XML parser. Payload files are UTF-8, no BOM, no trailing
  newline.
- **Real data never goes to a remote.** `templates/record-baseline.txt`,
  `samples/`, `Payloads/`, `payloads/raw/`, the workbook, `results/`,
  `reports/` and `out/` are all gitignored. A fresh clone bootstraps a
  synthetic baseline with `tools/New-SyntheticBaseline.ps1`.

---

## 4. Architecture at a glance

### 4.1 Layers

```
 ui/Start-Harness.ps1          thin WinForms shell: no business logic, only the gate
        |
        | calls the same scripts a headless run uses
        v
 Generate-Payloads.ps1  Test-Payload.ps1  Verify-Ids.ps1  Send-Payloads.ps1  Publish-RunReport.ps1
 Set-ShipmentStatus.ps1  New-ShipmentIds.ps1  Report-ShipmentIds.ps1  Import-Sample.ps1  Show-Record.ps1
        |
        | dot-source
        v
 lib/Harness.Common.ps1     config, field map, byte editing, tokens, registry loader, ids, MQ send,
                            PCS checks, DbQuery server, SqlClient, credentials, CSV helpers, manual steps
 lib/StatusApi.Common.ps1   SOAP envelopes, retry, fault detection, readers, ladder walk, DB polls,
                            load facts, change facts
 lib/Xlsx.Common.ps1        raw OpenXML workbook writer
        |
        v
 java/MqPut.java (Java 6, reflection)   java/DbCheck.java (Java 6)   java/DbQuery.java (Java 6, source-launched)
```

`Quick-Test.ps1` is deliberately **self-contained** (it carries its own copy
of the record engine) so it can be copied alone to any machine; everything
else shares the libraries.

### 4.2 Files and roles

| File | Role |
|---|---|
| `config.json` | Every environment-specific value: MQ, routing labels, envelope constants, record rules, databases (with `byQueue` overrides), status API, reporting, logging, id allocation, manual steps, timing. Comments are `_comment` keys and record why each value is what it is. |
| `fieldmap.csv` | Field name -> 1-based offset, length, justification, pad char, `verified` flag, notes. The only place a field's position is known. |
| `scenarios.csv` | The scenario registry. **Generated** from the workbook; never hand-edited. |
| `scenarios-template.xlsx` | The owner's workbook: sheets `FILL IN HERE`, `DESTINATIONS`, `Sheet1`. Gitignored. |
| `templates/envelope.xml` | The XML wrapper with `{{SENDER_ID}}`, `{{DESTINATION_ID}}`, `{{ACTION}}`, `{{DATA}}`. |
| `templates/record-baseline.txt` | The byte source of every record: a real MODIFY record, 3341 chars. Gitignored. |
| `Generate-Payloads.ps1` | Registry -> `out/<RunId>/` payloads + `manifest.csv`. Offline. |
| `Test-Payload.ps1` | The proof: every payload differs from the baseline only inside intended fields; SHA-256 per file. |
| `Verify-Ids.ps1` | PreFlight (ids absent) and PostRun (ADDed ids present) against PCS and the TMS database(s). |
| `Send-Payloads.ps1` | The batched two-phase sender: ADDs, setup round, pushes, MODIFY rounds, reads, regression CSV. |
| `Set-ShipmentStatus.ps1` | One shipment to one status from the command line; same library as the sender. |
| `Publish-RunReport.ps1` | Journal + `.xlsx` workbook. |
| `New-ShipmentIds.ps1` | A verified-absent single-use id pool. |
| `Report-ShipmentIds.ps1` | What ids were used, for what, and whether they exist. |
| `Import-Sample.ps1` / `Show-Record.ps1` | Baseline extraction and the offset ruler. |
| `Quick-Test.ps1` | Interactive one-shipment tool. |
| `tools/Import-ScenarioSheet.ps1` | Workbook -> `scenarios.csv`. |
| `tools/Split-Samples.ps1`, `Validate-RawPayloads.ps1`, `Show-RecordDiff.ps1` | Raw export handling and byte diffs. |
| `tools/Probe-LoadDb.ps1`, `Probe-Schema.ps1`, `Probe-StatusApiOperation.ps1` | Read-only probes used to settle facts about the databases and the API. |
| `tools/New-SyntheticBaseline.ps1` | Synthetic baseline for a fresh clone. |
| `java/*` | The three Java 6 sources, the build/embed script and the AVD bootstrap installer. |
| `ui/Start-Harness.cmd`, `ui/Start-Harness.ps1` | The UI. |
| `tests/Run-Tests.ps1`, `tests/00..16-*.Tests.ps1` | The suite (297 checks on 2026-09-30, plus 9 known `.sh` stub failures on Windows). |
| `CONTEXT.md`, `SCENARIOS.md`, `TODO.md`, `RUNBOOK-AVD.md`, `CLAUDE.md`, `README.md` | The record of decisions, the scenario catalogue, the dated work log, the operator runbook, the rules for an AI collaborator, the entry page. |

### 4.3 Artefacts of one run (`out/<RunId>/`)

| File | Written by | Purpose |
|---|---|---|
| `NNN_<Scenario>_<Status>_<QueueLabel>_<ShipId>_<MsgType>.xml` | Generate-Payloads | The exact bytes sent. Kept forever as evidence. |
| `manifest.csv` | Generate-Payloads | One row per message: run, seq, scenario, test case, status, queue, msg type, ship number, file, applied fields, phase (ADD/SETUP/MODIFY), envelope action. |
| `verify-payloads.csv` | Test-Payload | Per-payload PASS/FAIL, diff count, SHA-256. Send-Payloads refuses to run without it. |
| `verify-preflight-results.csv` / `verify-postrun-results.csv` | Verify-Ids | Per id: role, FOUND/MISSING, expected, Ok. The PreFlight file gates the ADD send. |
| `runlog.csv` | Send-Payloads | One row per MQ put, appended immediately, UTC timestamps, MQ message id. Drives `-Resume`. |
| `status-results.csv` | Send-Payloads | One row per status push: load id, required, reached, Ok, elapsed, error verbatim, carrier, service, stops, legs, changes. Gates the MODIFY phase. |
| `status-after-modify.csv` | Send-Payloads | One row per case after its last MODIFY: status observed, changed?, facts. An observation, never a verdict. |
| `regression-csv.path` | Send-Payloads | Pointer to this run's `results/<yyyyMMdd-HHmmss>.csv` so the MODIFY phase updates the same file. |
| `report-journal.jsonl` | Publish-RunReport | One JSON line per message/status/verify row; the workbook is built only from this. |

Outside the run folder: `results/<stamp>.csv` (the owner's regression CSV),
`reports/report-<RunId>-<stamp>.xlsx`, `logs/harness-YYYYMMDD.log` (one line
per MQ put and DB query, secrets excluded), `state/next_id.txt` and
`state/id-pool.txt`.

---

## 5. The payload

### 5.1 The envelope

```
<?xml version="1.0" encoding="UTF-8"?><LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>MODIFY</Action></PCSHeader><Data>...3341-char record...</Data></LegacyData>
```

- ADD versus MODIFY lives **only** in `<Action>`. `ADD` is space-padded to
  six characters (`ADD   `) to match `MODIFY`'s width; nothing ever trims it,
  and `Test-Payload` compares it case-sensitively with the padding.
- Diffing all five same-shipment ADD/MODIFY pairs in the real samples
  (2026-08-06) found **no operation-semantics field** in the record itself.
  Every differing byte is business data, which is why there is no separate
  ADD baseline and `config.fieldDefaultsAdd` is empty.
- A third action, `DELETE`, exists in real exports. It is out of scope by
  owner decision (2026-09-03).
- Generated payloads carry the `<?xml ...?>` declaration (owner decision
  2026-08-06); the split raw exports do not, so round-trip comparisons start
  at `<LegacyData`.

### 5.2 The record and the field map

The record is a fixed-width flat line of 3341 characters. There is no
templating inside it: **editing a field means writing bytes at an offset**.
`fieldmap.csv` is the map. Every write is padded to exactly the field length
(left-justified fields pad on the right with spaces; right-justified numeric
fields pad on the left with zeros); a value longer than its field **throws**
rather than truncating; any edit that changes the total length fails the run.

The fields that matter most:

| Field | Offset, length | Meaning |
|---|---|---|
| `SHIP_NUM_A` | 2, 8 | The shipment number. Offset 1 is a constant `0`, so PCS's `MSG_ID` is the record's first 9 characters. |
| `SECOND_NUM` | 10, 8 | A second number that varies per shipment; meaning unknown (TMS shows it in `RFRC_NUM7`). |
| `SHIP_NUM_B` | 18, 8 | The shipment number repeated. Must always equal `SHIP_NUM_A`. |
| `ORIGIN_1`, `ORIGIN_2` | 27, 4 and 31, 4 | Origin code twice, space-padded. Must match. |
| `DESTINATION` | 40, 5 | Five-digit destination. |
| `PICKUP_DATE_1` + `PICKUP_TIME_1` | 49, 8 + 57, 6 | First 14-char stamp: pickup earliest. |
| `PICKUP_DATE_2` + `PICKUP_TIME_2` | 63, 8 + 71, 6 | Pickup latest. |
| `DELIVERY_DATE_1` + `DELIVERY_TIME_1` | 77, 8 + 85, 6 | Delivery earliest. |
| `DELIVERY_DATE_2` + `DELIVERY_TIME_2` | 91, 8 + 99, 6 | Delivery latest (its time is one minute after the earliest in every sample). |
| `NUM_111` | 111, 6 | Six digits that co-vary with the leg set. Meaning unknown. |
| `STATUS_122` | 122, 4 | The `PTNN` block; `P` becomes `D` on commodity changes. Its second char is `SHIP_MODE_1`. |
| `NON_ALC_FLAG` | 126, 1 | `Y` = non-alcoholic, `N` = alcoholic. TMS shows it inverted in `RFRC_NUM3`. |
| `SAME_DAY_BEER_FLAG` | 127, 1 | Unverified: `N` in every sample. |
| `FLAG_129` | 129, 1 | Unverified: became `1` on the MODIFY that adds a second destination. |
| `LOAD_SEQ_130` | 130, 3 | The stop sequence: `001` for the first stop, `002` for a second destination, `003` for a third. |
| `DATE_197` + `TIME_205` | 197, 8 + 205, 6 | The **pull date** stamp (preceded by a `P` at 196). Derived from the pickup date on every message except a pull-date MODIFY. TMS's pickup window follows this stamp, not the ones at 49/63. |
| `CODE_217` | 217, 2 | Two-letter origin code (`FCL`->`FC`, `BLDV`->`BV`). Does not follow an origin change. |
| bytes 216-220 | | The **equipment type** (`1FCDT`, `1BVDP`, `1BVRP`, `1LADT`); TMS stores it verbatim in `LD_LEG_T.EQMT_TYP`. |
| bytes 221-230 | | The **service code** (`T-DRY`, `P-DRY`, `P-REEFER`, `T-DRYDRAFT`). The fieldmap's `COMMODITY_CODE` (219), `SHIP_MODE_2` (220) and `COMMODITY_TEXT` (223) are slices of these two tokens: offsets right, names historical. |
| `STATUS_TEXT_226` | 226, 10 | **Wrong and never written**: it overlaps the service code. Flagged `SUSPECT-OVERLAPS`. |
| `PDCN1_SLOT` .. `PDCN5_SLOT` | 242, 31; stride 31 | The legs. A populated 139-layout slot is `139` + 4-char code + 5-char seq + 6-digit units (stored x10) + 10-char decimal (pieces are its 3-digit integer part) + `141`. An empty slot is nine spaces, `000000000000.00000000`, one space. Segment types `115`, `111`, `118` lay out differently, so only whole slots are safe for those. |

The full field-by-field table is in Part 21.K. The `verified` column records
which offsets were confirmed against real payloads. On 2026-08-06 four
ASSUMED offsets were found wrong (all pointed at regions blank in every real
record, which is the tell): `NUM_111` length, `COMMODITY_CODE`,
`SHIP_MODE_2`, `COMMODITY_TEXT`. On 2026-09-03 the four date stamps were
found **mislabelled**: the map had 63 as delivery-1 and 77 as pickup-2, so
every payload before that date carried the delivery date in the
pickup-latest slot and vice versa. On 2026-09-07 `PDCN5_SLOT` (366) was added
when the owner's DESTINATIONS rows carried a fifth leg.

### 5.3 Dates

- **Record dates are `yyyyMMdd`.** This was proven by the system under test:
  `prompt.md` (the original brief) said year-day-month, the harness wrote
  that for one afternoon on 2026-09-03, and the Logic App failed in action
  `MaxDlvryTSP` with `In function 'addHours', the value provided for date
  time string '2026-14-09T06:00:00' was not valid`. Every successful live run
  used year-month-day, and the one sample with a day above 12 (`20260520`)
  is only valid that way.
- One pattern, `config.record.dateFormat`, drives everything. Formatting and
  parsing go only through `ConvertTo-HarnessDate` / `ConvertFrom-HarnessDate`
  with `InvariantCulture`. `{{TODAY+n}}` does real `[datetime]` arithmetic
  (month and year rollover) and then formats; never digit math. `tests/01`
  pins `25 Dec 2026 + 9 -> 20270103`.
- The business rule: no date in the past (today is allowed - the owner's
  scenarios pick up today), delivery not before pickup. **Same-day delivery
  is valid** (11 of 75 raw export records have it). Times must be `HHMMSS`.
  `allow_invalid_dates=Y` on a row downgrades the rule to a warning.
- `DATE_197` is derived: `config.record.derivedFields` maps it to
  `PICKUP_DATE_1`, written after a message's fields are applied unless the
  scenario sets it explicitly. The exception, found 2026-09-14 from the
  owner's "pull date not happening": every real pull-date MODIFY moves the
  pickup pair and leaves 197 where the ADD put it, so the import tool pins
  `DATE_197={{TODAY}}` on a pull-date row's MODIFY.

### 5.4 Values

Quick-Test draws from the known-good lists in `config.domain`: origins
`STL`, `FCL`, `OHCO`, `CRTV`; destinations `30500`, `21200`, `40920`,
`13733`; units/pieces `2400`/`20`. The registry does not: it reproduces the
owner's payloads as given (origins `LA`, `JKSV`, `BLDV`, destinations
`10275`, `41202`, `51229`, and so on), because the point is to send what the
owner's real exports send.

---

## 6. The baseline record and the real samples

`templates/record-baseline.txt` is the byte source of every generated record.
It is a **real MODIFY record** imported on 2026-08-06, chosen because its
origin `FCL` and destination `30500` are on the approved lists and all four
PDCN legs are populated. Import rules that bit people:

1. Real exports arrive as `.txt` files holding several messages back to back
   (ADD, MODIFY, sometimes DELETE). `Get-PayloadRecord` takes the **first**
   `<Data>` match, so `Import-Sample.ps1` pointed at a raw export silently
   imports the ADD. Always run `tools/Split-Samples.ps1` first.
2. `Read-BaselineRecords` decodes with strict UTF-8 and refuses any CR/LF in
   the file: an editor's trailing newline would become part of every record.
3. The extract/re-emit round trip is proven against real traffic: all 75
   split payloads under `payloads/raw/` survive `Get-PayloadRecord` ->
   `New-EnvelopeXml` byte for byte (`tests/11`, self-skipping on clones
   without the data). `tools/Validate-RawPayloads.ps1` showed every record is
   exactly 3341 characters, ASCII, no tabs, no BOM, CRLF line endings between
   messages.
4. Tests never assert baseline **values** (origins, units): the baseline is
   real data and will change; they assert shape and derive expectations from
   the baseline itself.

---

## 7. The scenario registry

### 7.1 From the workbook to `scenarios.csv`

Since 2026-09-06 the registry is **generated**. The owner pastes real
ADD/MODIFY payload pairs into `scenarios-template.xlsx` and the import tool
turns each row into a CSV row:

```
.\tools\Import-ScenarioSheet.ps1                                        # report only
.\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force
```

What the tool does with a row:

- The ADD record is diffed against the baseline; every differing field (by
  the field map) becomes `fields`, applied to every message of the row. The
  MODIFY is diffed against the ADD into `modify_fields`, MODIFY2 against
  MODIFY into `modify2_fields`, and so on to `modify5_fields`. Whole
  `PDCNn_SLOT`s are used for legs so a 115/111/118 leg or an emptied slot is
  reproduced exactly.
- Shipment ids are dropped; the harness stamps one per test case.
- **A byte that differs outside every field-map field fails the row with its
  offset.** The field map needs an entry; guessing would corrupt a payload.
  This is how `TIME_205`, `FLAG_129`, `LOAD_SEQ_130` and `PDCN5_SLOT` were
  discovered.
- **Dates are not copied from the sheet.** The owner's date policy
  (2026-09-06) applies: every ADD picks up `{{TODAY}}` and delivers
  `{{TODAY+7}}`; a row whose name says "pull" moves only the two pickup
  dates to `{{TODAY+2}}` on its MODIFY (times untouched, 197 pinned); a row
  whose name says "date" moves both pairs +2 (12:00 / 06:00-06:01); every
  other row keeps the ADD's dates on every message. The one exception is the
  `DESTINATIONS` sheet, where each MODIFY keeps the sheet's **day offsets**
  from its ADD (the second stop delivers a day after the first, S39's third
  stop five days later), because that is what the owner's exports and real
  traffic carry (2026-09-22).
- Origin-change rows get a replacement destination on every message
  (`-OriginTestDestinations`, owner 2026-09-14: the sheet's combination
  "causes issues").
- PDRY rows are pinned to origin `BLDV` (code `BV`) -> destination `21200`
  on every message (`-LaneRules`, owner 2026-09-30).
- `statuses` cells like "Tendered , Tender Accepted" become
  `TENDERED;TENDER_ACCEPTED`; blank or `.` means all four. A row whose add
  cell is a MODIFY with no modify cell becomes `action_sequence=MODIFY`.
- `scenario_id` is `S<row number>_<TEST_NAME slug>`; the description is the
  sheet group plus the PDCN column, `what_changes` and `notes`.
- The tool round-trips the written CSV through `Import-HarnessScenarios` so
  the file is proven to load exactly as the generator will read it, and
  `tests/16` regenerates the same way and fails if the shipped CSV drifts.

Three data sheets:

| Sheet | Group | Shape | Rows today |
|---|---|---|---|
| `FILL IN HERE` | `same destination` | ADD + 1-2 MODIFYs, same destination | 24 (S01-S26 less the replaced ones) |
| `DESTINATIONS` | `different destination` | ADD + 2-5 MODIFYs, two stops (stop 2 is `LOAD_SEQ_130=002`) | 12 (S28-S39) |
| `Sheet1` | `normal flow` | Always ADD, push, then MODIFY(s); a row named like an earlier row **replaces** it in place | 3 (S27, S23, S22) |

### 7.2 The setup round and the normal flow

A **setup action** is a MODIFY kind that finishes *creating* the shipment
rather than testing it: the second destination of a two-stop row. Setup
messages go out in the ADD phase, before the status push, as a round of their
own after a gap, with envelope Action MODIFY. This exists because TMS does
not attach a stop to a load that is already tendered or accepted (proven
2026-09-22), so a second stop sent after the push to TENDERED never created
its `SHPM_T` `_2_1` row. With `-SetupWithAdd` every DESTINATIONS row carries
`setup_actions=MODIFY`; what such a case tests at TENDERED is then "modify a
two-stop tendered load".

The **normal flow** (ADD, push, then every MODIFY in the MODIFY phase) is
what `Sheet1` rows always get, and what `-NormalFlowOn` (default
`*LOAD*SEQUENCE*`) gives any row by name. So `S27_LOAD_SEQUENCE` (the owner's
2026-09-29 pair) and `S39_DD_LOAD_STOP_SEQUENCE` (since 2026-09-30 evening)
send their stop-adds after the push: at TENDERED they test whether a stop
sent after the push attaches, and the answer so far is that it does not. That
is read and recorded, never judged.

`-StopAddAction ADD` (envelope Action ADD on a stop-add, the way real traffic
does it) stays off: on 2026-09-15 that shape, sent right behind the ADD,
dropped every DD load to OPEN and failed 36 cases.

### 7.3 The CSV columns

| Column | Meaning |
|---|---|
| `scenario_id` | Unique key; duplicates fail the load. |
| `enabled` | Blank or `Y` runs; `N` skips without deleting. |
| `name`, `description` | The sheet's `test_name`; the group-prefixed description. |
| `queue` | Blank = config default; a label (`LA`, `WM`, `ASB`); `BOTH` (LA + WM); or a full queue name. Every shipped row says `WM`. |
| `applicable_statuses` | `;` list; blank = all four. The PDRY rows and `S26` narrow it. |
| `action_sequence` | Blank derives `ADD;MODIFY` plus `MODIFY2..5` for each filled column; an explicit list overrides (`MODIFY` alone is the never-added shape). |
| `setup_actions` | Leading MODIFY kinds sent in the ADD phase before the push. |
| `stop_add_actions` | MODIFY kinds sent with envelope Action ADD. Blank on every shipped row. |
| `fields` | `FIELD=VALUE;...` applied to ADD and every MODIFY. |
| `add_fields`, `modify_fields`, `modify2_fields` .. `modify5_fields` | Per-message overrides; the MODIFY columns **stack** (MODIFYn carries every earlier MODIFY's edits plus its own) and must be filled left to right - a gap fails the load because it is almost certainly a row pasted one column off. |
| `modify_ship_id` | Blank = same id; `NEW` = a fresh id (never-added shape); or an explicit id. |
| `delay_seconds` | Recorded in the manifest, no longer waited on. |
| `allow_invalid_dates` | `Y` downgrades the date rule to a warning. |
| `expected_status` | `PRESENT` / `ABSENT` override for PostRun. |

Values may use `{{SHIPMENT_ID}}`, `{{SCENARIO_ID}}`, `{{TODAY}}`,
`{{TODAY+n}}`, `{{TODAY-n}}`. Any other `{{...}}` left after resolution fails
the run.

### 7.4 The 39 rows

Same-destination group (`FILL IN HERE`, all `queue=WM`; "all four" =
PLANNED, OPEN, TENDERED, TENDER_ACCEPTED):

| Id | What the MODIFY changes | Statuses |
|---|---|---|
| `S01_NON_ALC` | `NON_ALC_FLAG` Y -> N | all four |
| `S02_PICKUP_DELIVERY` | date-and-time policy: both pairs +2 days | all four |
| `S03_PULL_DATE` | pull-date policy: pickup dates +2, 197 pinned | all four |
| `S04_ORIGIN` | origin STL -> FCL on destination 41202 (the owner's own 2026-09-24 pair) | all four |
| `S05_DESTINATION` | destination 21200 -> 30500 | all four |
| `S06_WEIGHT` | units on all four 139 legs | all four |
| `S07_ADD_NEW_COMM_DRY_DRYDRAUGHT` | adds legs 3+4, commodity DRY -> DRYDRAFT | all four |
| `S08_ADD_NEW_COMM_DRY_REFER` | adds leg 3, commodity -> REEFER | all four |
| `S09_DELETE_REFER_LEGS_COMM_DRY` | 4 legs -> 2 dry legs, REEFER -> DRY | all four |
| `S10_DELETE_DRYDRAUGHT_LEGS_COMM_DRY` | legs 3-4 emptied, DRYDRAFT -> DRY | all four |
| `S11_DELETE_DRY_LEGS_COMM_REFER` | dry legs emptied, reefer legs reordered | all four |
| `S12_DELETE_DRY_LEGS_COMM_DRYDRAUGHT` | dry legs emptied | all four |
| `S13`..`S16 SWAP_PDCN_*` | legs swapped between dry/reefer/drydraft with a temporary leg 3 that MODIFY2 empties | all four, ADD + MODIFY + MODIFY2 |
| `S17_PDRY_PICK_DELIVERY_CHANGE`, `S18_RDRY_...` | date-and-time policy on a P / R service | TENDERED, TENDER_ACCEPTED |
| `S19_PDRY_PULL_DATE`, `S20_RDRY_PULL_DATE` | pull-date policy | TENDERED, TENDER_ACCEPTED |
| `S21_PDRY_ADD_NEW_COMM_DRY_REFER` | adds reefer legs, commodity -> REEFER | TENDERED, TENDER_ACCEPTED |
| `S22_PDRY_SWAP_PDCN_REFER_DRY` (Sheet1) | **synthetic** mirror of S23 built by the harness at the owner's request; the only row that is not a real export | TENDERED, TENDER_ACCEPTED |
| `S23_PDRY_SWAP_PDCN_DRY_REFER` (Sheet1) | the owner's replacement pair: single dry leg -> two reefer legs, MODIFY2 empties the second | TENDERED, TENDER_ACCEPTED (inherited) |
| `S24_PDRY_DELETE_REFER_LEGS_COMM_DRY`, `S25_PDRY_DELETE_DRY_LEGS_COMM_REFER` | leg deletions on PDRY | TENDERED, TENDER_ACCEPTED |
| `S26_ADD_USING_MODIFY` | **MODIFY only** for a never-added id; the desired outcome is a shipment with no load id | PLANNED |
| `S27_LOAD_SEQUENCE` (Sheet1) | ONE MODIFY adding stop 2 (51229 -> 51245, `LOAD_SEQ_130` 002); the normal flow | all four |

Different-destination group (`DESTINATIONS`, S28-S39, all four statuses, ADD
= first stop `LA -> 10275`, the MODIFYs alternate between stop 2 (`10261`,
seq 002) and stop 1): `S28_DD_ALCHOHOL_CHANGE`, `S29_DD_WEIGHT`,
`S30_DD_ORIGIN`, `S31_DD_DATE_AND_TIME`, `S32_DD_PULL_DATE`,
`S33_DD_COMM_CHANGE_DRY_REFER`, `S34_DD_COMM_CHANGE_REFER_DRY`,
`S35_DD_SWAP_COMM_DRY_REFER` (five MODIFYs), `S36_DD_SWAP_COMM_REFER_DRY`
(five), `S37_DD_DELETE_COMM_DELETING_DRY_LEGS_FROM_REEFER`,
`S38_DD_DELETE_COMM_DELETING_REEFER_LEGS_FROM_DRY`,
`S39_DD_LOAD_STOP_SEQUENCE` (ADD 52400 seq 001, MODIFY 21200 seq 002,
MODIFY2 53400 seq 003 - the three-stop shape, normal flow).

The history before 2026-09-06 was six hand-written rows (`S02_NONALC_FLIP`,
`S03_ORIGIN_CHANGE`, ...) built from the baseline plus a rule; the
`modify_ship_id=NEW` and `modify2_fields` shapes stay proven from
`tests/fixtures/scenarios-shapes.csv`, and the setup/stop-add shapes from
`tests/fixtures/scenarios-setup.csv`.

---

## 8. The matrix model and shipment ids

**A run is the matrix of scenarios x settable statuses.** One scenario at one
status is one test case, identified as `scenario_id@STATUS`
(`S03_PULL_DATE@TENDERED`), with its own shipment id and its own row in the
report. `applicable_statuses` narrows a scenario to the statuses it is unique
to. `Generate-Payloads -Statuses` narrows a run, which is how the UI's Single
test mode pins one scenario at one status. The Summary sheet carries a
per-status pass/fail breakdown because a single total hides the thing you
most want from a matrix run: which status is failing.

Shipment ids are 8 digits, one per test case per queue side (`BOTH` consumes
two; a never-added row one more). Three nets make sure an id is never reused:

1. `New-ShipmentIds.ps1 -Count n` draws random ids from the band **below**
   `idAllocation.start`, asks the database whether each exists, and writes
   the survivors to `state/id-pool.txt`. The generator consumes the pool
   first.
2. Otherwise the watermark `state/next_id.txt` climbs through
   `[idAllocation.start, max]`. Quick-Test shares the same watermark, so the
   two tools can never hand out the same id; the pool band and the watermark
   band cannot collide either.
3. `Verify-Ids -Mode PreFlight` re-checks every id of the run against PCS
   **and** the TMS `SHPM_T` immediately before sending, and `Send-Payloads`
   refuses a real ADD send without a passing PreFlight file covering every
   ADD id (guardrail 13, added 2026-09-03 when the owner asked "are you
   checking the shipment id does not exist"). An id TMS already has would
   turn the ADD into a silent MODIFY.

Ids are **burned at allocation time**: both state files are updated before
the ids are used, and nothing is recycled even if the run then fails. That is
why the registry loader validates every row before any id is allocated: a bad
file must fail at zero cost.

---

## 9. A run end to end

This is the regression run as the owner runs it from the UI, with the
headless equivalent of every step. Everything the UI does is a script call.

### 9.1 The pipeline

```
 Generate-Payloads  ->  Test-Payload  ->  Verify-Ids -Mode PreFlight  ->  Send-Payloads -MsgTypes ADD
        (offline)         (offline)         (PCS + TMS reads)              ADDs, setup round, pushes, banner
                                                                                   |
                                                                      the GATE: the operator checks
                                                                      results/<stamp>.csv and ticks
                                                                                   |
                                                                                   v
 Publish-RunReport  <-  Verify-Ids -Mode PostRun  <-  Send-Payloads -MsgTypes MODIFY,MODIFY2..MODIFY5 -Resume
     (.xlsx)                (TMS SHPM_T present)        MODIFY rounds, settle, status after MODIFY
```

Headless:

```powershell
.\New-ShipmentIds.ps1 -Count 140                               # optional: verified-absent pool
.\Generate-Payloads.ps1 -Queue WM                              # scenarios.csv -> out\<RunId>\
.\Test-Payload.ps1  -RunId <RunId>                             # REQUIRED
.\Verify-Ids.ps1    -Mode PreFlight -RunId <RunId>             # REQUIRED - Send-Payloads refuses ADDs without it
.\Send-Payloads.ps1 -RunId <RunId> -DryRun                     # walk it first
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD               # ADD phase: ADDs, setup round, then (regression run with setup
#                                                              # messages or a PDRY case) it STOPS - check-before-push.csv
#   check the list (status TMS holds, stops, legs), do the PDRY step while the loads are PLANNED, then:
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD -Resume       # the push stage (2026-10-30): settle remainder, pushes, results\<stamp>.csv
#   read results\<stamp>.csv, do any manual step the banner names, then:
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY,MODIFY2,MODIFY3,MODIFY4,MODIFY5 -Resume
.\Verify-Ids.ps1    -Mode PostRun  -RunId <RunId>
.\Publish-RunReport.ps1 -RunId <RunId>
```

### 9.2 Generate (`Generate-Payloads.ps1`)

1. Loads config, the field map, the baseline(s) and the envelope template.
2. Refuses to overwrite an existing `manifest.csv` under the run id.
3. Loads **every** registry row through `Import-HarnessScenarios`, which
   validates everything (duplicate ids, unknown fields, over-wide values
   measured after token resolution, statuses, sequences, setup actions,
   gaps in the modify columns) and names the CSV row and line on failure.
   This runs before any id is allocated.
4. Applies `-Only` (before allocation, so an unselected scenario costs no
   id), `-Statuses` (blank = all four) and `-Queue` (overrides every row's
   queue column, resolved by the same rule so a typo fails here).
5. Builds the plan: for each status, for each applicable scenario, for each
   queue target - one test case. Reserves exactly that many ids (plus one per
   `modify_ship_id=NEW`).
6. For each case, for each message in `action_sequence`: stacks the field
   pairs (config defaults, the row's `fields`, then `add_fields` or the
   accumulated `modify_fields..modifyN_fields`), resolves tokens, checks the
   date rule, writes every field with `Set-RecordField`, applies derived
   fields (`DATE_197` from `PICKUP_DATE_1` unless explicitly set), asserts
   the record length did not change, wraps it in the envelope (Action ADD for
   an ADD or a stop-add kind, else MODIFY) and writes the file UTF-8 no BOM
   no trailing newline.
7. Writes `manifest.csv` with `Phase` (ADD / SETUP / MODIFY) and
   `EnvelopeAction` per row.

Generation is offline: no MQ, no database.

### 9.3 Prove (`Test-Payload.ps1`)

For every manifest row: SHA-256 the file; refuse a BOM or trailing newline;
check the envelope action case-sensitively (ADD keeps its three spaces);
check sender and destination ids; extract the record by regex; compare it to
the baseline with `Compare-RecordToBaseline`, which allows differing bytes
only inside the fields named in the manifest's `AppliedFields`; check both
ship-number fields equal the manifest's number. Any differing byte outside an
intended field names its offset. The result is `verify-payloads.csv`, which
is written even on failure, and the script then throws "Do not send this
run." Orphan `.xml` files in the run folder are reported. **Never weaken it.**

### 9.4 Pre-flight (`Verify-Ids.ps1 -Mode PreFlight`)

Every id in the manifest must be absent from `COMM_DTL.MSG_ID` (with the
leading-zero prefix) **and**, when a load database is configured, absent as
`S<id>_1_1` in `SHPM_T`. Ids are grouped by queue when the queue has its own
database (`config.*.byQueue`). Without a driver the script emits the SQL for
SQL Developer and reads the exported CSV back with `-ResultsCsv`. The result
file `verify-preflight-results.csv` is what `Send-Payloads` checks before any
ADD goes out.

### 9.5 The ADD phase (`Send-Payloads.ps1 -MsgTypes ADD`)

Gates first, in this order: the queue manager must not look like Production;
`verify-payloads.csv` must exist with every file `PASS`; every ADD id must
have an `Ok=True` row in the PreFlight results; a run whose queue has its
own database must contain only that queue; the run's config is resolved for
that queue (`Resolve-HarnessConfigForQueue`), and if the queue overrides the
load database but not the status API a loud "STATUS PUSHES WILL NOT WORK ON
THIS QUEUE" line is printed (this is the WM situation today). Then the load
database readers are built **once, up front**, so a password prompt can never
land mid-run.

Then the phase runs:

1. **ADDs back to back.** Each file is re-hashed against the proof; a changed
   file stops the run. Each put goes through `Send-MqPayload` -> `MqPut`; the
   returned MQ message id and a UTC timestamp are appended to `runlog.csv`
   immediately. A failed ADD **stops the entire run** (guardrail 6). The
   cancel flag is checked between messages.
2. **Setup round(s)**, when the manifest has `Phase=SETUP` rows: wait
   `timing.setupGapSeconds` (60; 150 in a regression run), then every setup
   `MODIFY`, then the gap again, then every setup `MODIFY2`, and so on by
   kind. A setup message that fails to send fails its case (`SETUP FAILED`
   in `status-results.csv`, no push, MODIFYs withheld).
2b. **The stop before the push** (2026-10-30, `Invoke-PrePushStop`): a
   regression run that sent setup messages or holds a `beforeStatusPush`
   manual-step case (PDRY) ends the phase HERE - before the settle, before
   any push - writing `check-before-push.csv` (per case: ship id, load id,
   the status TMS holds now, stops, legs, setup sent, manual step) and
   printing it with the banner. The push stage is `-MsgTypes ADD -Resume`:
   nothing re-sent, the settle counted from the run log's last setup
   message (`Get-LastSentUtcFromRunlog`, `Get-RemainingSettleSeconds`), the
   file removed as the pushes begin. A single test never stops
   (`Test-PrePushCheckWanted`, `config.prePushCheck`).
3. **One settle wait** before any status is touched: `setupSettleSeconds`
   (240) if a setup round went out, otherwise the ADD settle (120; 60 for a
   single test; raised to 150 by the regression floor and to 180 on the WM
   queue). The full rule set is in Part 10. In the push stage only what is
   left of it since the last message is waited.
4. **The status pushes**, one case at a time with `pushGapSeconds` (5)
   between them (the parallel path exists but ships at 1). Per case:
   read the status the load landed in (**status after ADD**, normally
   PLANNED); decide the start of the walk (`Get-RowPushPlan`: the family's
   landing status - or OPEN for a setup case FOUND at OPEN on a status API
   that has `setLoadToPlanned`, with `setupCases.fallbackCarrierCode` for
   an accept on a carrier-less load, 2026-10-30); call `Set-ShipmentStatus`,
   which resolves the load id by
   polling `SHPM_T -> LD_LEG_DETL_T`, walks the ladder (Part 11) and
   verifies by polling `CUR_OPTLSTAT_ID`; then `Read-LoadFacts` (carrier,
   service, stops, legs, and the per-leg details behind the Changes cell).
   Everything is appended to `status-results.csv` with the fault body
   verbatim. A failed push is counted apart (`pushFailed`) and never throws
   the phase: the ADDs went out, the gate must still open for the other
   cases. Cases already `Ok` in `status-results.csv` are not pushed again on
   a re-run.
5. The regression CSV `results/<yyyyMMdd-HHmmss>.csv` is created with one
   row per case (`TestCase`, `TestName`, `ShipmentId`, `LoadId`,
   `StatusAfterAdd`, `StatusChange`, `StatusAfterChange`, `CarrierAfterAdd`,
   `ServiceAfterAdd`, `LegsAfterAdd`, `ChangesAfterAdd`, `Notes`) and its
   path remembered in `regression-csv.path`.
6. **The manual-step banner.** If any case matches
   `config.manualSteps.afterStatusPush` (today: `*PDRY*` -> "Change the
   CARRIER to SCDS and the SERVICE ID to P-DRY on these loads in TMS, then
   continue"), a framed yellow-on-dark-red banner lists every matching case
   with its ship id and load id. Nothing prints on a run without such a case.

The UI then writes the interim report and opens the gate.

### 9.6 The gate

The operator opens `results/<stamp>.csv` (or the interim workbook), checks
that each shipment id and load id belongs to the test it was meant for, that
`StatusAfterChange` is the status the case needed, does any manual step the
banner named, and ticks "I have verified the shipments and their statuses".
Only then does **Send MODIFY** enable. There is no other path to a MODIFY
from the window. Starting a new run clears the tick, because ticking has to
mean "I checked *these* shipments".

### 9.7 The MODIFY phase (`Send-Payloads.ps1 -MsgTypes MODIFY,... -Resume`)

A fresh process, so it rebuilds its state from the run folder:

1. `-Resume` seeds the skip list from `runlog.csv` (messages already OK).
2. The **status skip list** is seeded from `status-results.csv`: the last
   outcome per case wins, and any case whose push did not verify has every
   MODIFY **skipped and logged** (`SKIPPED`, counted as a failed case). A
   MODIFY against the wrong state is worse than no MODIFY, because it looks
   like a real test result.
3. **Rounds by kind**: every case's `MODIFY` back to back, then
   `modifyRoundGapSeconds` (100 since 2026-10-15; 60 for a single test on ASB, 100 on WM),
   then every `MODIFY2`, the gap, every `MODIFY3` ... up to `MODIFY5`. With
   the whole matrix in each round a case's messages are already minutes
   apart before the gap; TMS has been seen to take up to ten minutes over a
   MODIFY. A case is "closed" when its last message has gone out.
4. **All-setup closers** (a case whose every MODIFY was setup and so never
   appears in the MODIFY rounds) join the read list if their push verified.
   Until 2026-09-30 such cases never had their after-MODIFY columns filled.
5. **One settle wait** (`afterLastModifySettleSeconds` 100 since 2026-10-15; 60 for a
   single test on ASB, 100 on WM; 0 when nothing was sent in this phase), then
   **one status read per closed case**: the status now, whether it moved off
   the pushed status, the load facts and the Changes cell. Appended to
   `status-after-modify.csv` and merged into the same regression CSV
   (`StatusAfterModify`, `CarrierAfterModify`, `ServiceAfterModify`,
   `LegsAfterModify`, `ChangesAfterModify`). `PassFail` is never written by
   the harness and whatever the owner typed is preserved.
6. Exit: cancelled runs report "CANCELLED" and exit 0; a run with failed or
   skipped messages throws at the end so the exit code is non-zero.

### 9.8 Post-run and the report

`Verify-Ids -Mode PostRun` requires every ADDed id to exist as a shipment in
TMS `SHPM_T`; the PCS rows are informational only, because the PCS log does
not see WM-route messages (proven 2026-09-03: 18 of 24 ADDs "MISSING" in
`COMM_DTL` while every one had a load in TMS). A modify-only id that turns
up is reported with "created from a bare MODIFY?".

`Publish-RunReport` collects manifest, proof, runlog, status, after-modify
and verify rows into `report-journal.jsonl` (one JSON line each, flushed per
row) and builds the workbook only from the journal: Summary (with the
per-status breakdown), Results (one row per test case, with the TMS facts
and Changes before and after), Errors (verbatim), Messages, Verification,
and Comparison only when both LA and WM are in the run.

### 9.9 What a single test looks like

The UI's Single test mode is one scenario at one status:
`Generate-Payloads -Only S27_LOAD_SEQUENCE -Statuses TENDERED`. The manifest
holds exactly one case, which is what `Get-SingleTestSettleSeconds` keys on:
the ADD settle, the MODIFY round gap and the after-last settle become 60 s.
The wait after a setup round is **never** shortened (240 s stands), and the
WM per-queue floors (180 after ADDs, 240 after a MODIFY) still apply.
`Quick-Test.ps1` is the other single-shipment path: it generates an ADD and a
MODIFY from switches, sends them a few seconds apart, waits
`-CheckAfterSeconds` (60) and checks PCS.

---

## 10. Every wait, and where its value came from

Values as shipped in `config.json` on 2026-09-30. "Single" = a manifest with
exactly one test case; "Regression" = more than one.

| Stage | Config key | Base | Single test | Regression | On `PCS.WM.I2.PAYLOAD` |
|---|---|---|---|---|---|
| ADDs -> setup round, and between setup rounds | `timing.setupGapSeconds` | 60 | 60 | 150 (regression floor) | same |
| After the ADDs, before the pushes (no setup sent) | `addSettleSeconds` / `batchSettleSeconds` | 120 / 120 | 60 | 150 | 95 single test and matrix alike (`addSettleByQueue`, 2026-11-05; at least 95 by `addSettleMinimumByQueue`) |
| After the setup round, before the pushes | `setupSettleSeconds` | 240 | **240** (never shortened) | 240 | 240 |
| Between one push and the next | `statusApi.pushGapSeconds` | 5 | 5 | 5 (not a stage wait) | 5 |
| Load-id and status polls | `statusApi.verify.pollIntervalSeconds` / `timeoutSeconds` | 2 / 120 | | | |
| Between MODIFY rounds | `modifyRoundGapSeconds` | 100 | 60 | 100 (`modifyRegressionMinimumSeconds`, 2026-10-15) | at least 100 (`modifySettleMinimumByQueue`) |
| After the last MODIFY round, before the read | `afterLastModifySettleSeconds` | 100 | 60 | 100 | 100 (`afterLastModifySettleByQueue`), at least 100 |
| After-MODIFY observation window | `statusApi.verify.afterModifyObserveSeconds` | 120 (acts as the on/off switch) | | | |
| Quick-Test before its PCS check | `-CheckAfterSeconds` | 60 | | | |

Order of evaluation at every stage wait (in `Send-Payloads`): the base
value; the single-test replacement (`Get-SingleTestSettleSeconds`), except
after a setup round; the regression floor (`Get-RegressionFloorSeconds`,
`timing.regressionMinimumSeconds` 150 on the ADD side; at the two MODIFY-phase
waits `timing.modifyRegressionMinimumSeconds` 100 since 2026-10-15), which only raises; the per-queue
minimum (`Get-AddSettleFloor` / `Get-ModifySettleFloor`), applied last so
nothing can undercut it. The 5 s push gap is deliberately exempt: 150 s there
would add about five hours to a 135-case run.

How each value got there:

| Date | Owner's words / event | Change |
|---|---|---|
| 2026-09-03 | "needs to be fast" | The per-message waits were replaced by the batched flow: one settle after the ADDs (60 single / 120 batch), one after the MODIFYs. |
| 2026-09-14 morning | "pushing the operational status ... is taking a long time" | One DbQuery JVM per run (84 ms a read instead of 2.2 s), poll interval 5 -> 2, six parallel pushes. |
| 2026-09-14 evening | "too fast, its causing errors" | ADD settle 60 -> 120 even after one ADD; parallel pushes 6 -> 1; push gap 5. |
| 2026-09-15 | "all 1st modify, then all 2nd modify, and so on"; "after the last modify is sent you might have to wait for some more time" | MODIFY rounds with a 120 s gap; after-last settle 600. |
| 2026-09-24 | "send adds, then send modify after 30 secs, then push"; "wait 4 mins after you send modify, in a single test and in regression testing" | Setup gap 30; round gap 240; after-last 240; setup settle 240; Quick-Test check 240. |
| 2026-09-24 evening | "for single test keep the wait time around max 90 secs" | Quick-Test check 90. |
| 2026-09-29 | "wait 60 secs in single tests after each stage" | `singleTestSettleSeconds` 60; Quick-Test check 60. |
| 2026-09-30 night | Five DD single tests found one leg at push time | The single-test 60 s no longer applies after a setup round. "can you increase after time to 60 secs": setup gap 30 -> 60. |
| 2026-09-30 | "reduce time from 240 secs to 150 secs after each modify phase in regression testing"; then "increase time after the whole regression testing is done, make it 260 secs" | Round gap 150; after-last 260. |
| 2026-09-30 evening | "when in PCS.WM.I2.PAYLOAD after ADD we need to have 160 secs wait even in single test"; "increase ... to 180 secs, and after modify keep at least 240 secs only for this queue"; "even in the normal scenario in regression testing keep all timings which are less than 150 secs as 150 secs" | WM ADD floor 160 then 180; WM MODIFY floor 240; regression floor 150. |
| 2026-10-15 | "in wm after each modify phase u can reduce time to 100 secs and in asb queue" | Round gap 150 -> 100, after-last settle 260 -> 100 (the shipped values and the Azure profile's own), WM MODIFY minimum 140 -> 100; the two MODIFY-phase waits get their own regression floor, `modifyRegressionMinimumSeconds` 100, so the 150 s floor keeps the ADD side only. |

---

## 11. The operational status API client (`lib/StatusApi.Common.ps1`)

### 11.1 The transition map

A load sits at **PLANNED (305)** after its ADD. The targets and the SOAP
operations that reach them:

| Target | Calls | Notes |
|---|---|---|
| `PLANNED` | none | Still **verified** at 305: "no call needed" is not "assume it worked". The load id is resolved too, because it is the proof the ADD created a load. |
| `OPEN` | `processLoadReturnToOpen` | Lower-case `p`. The brief's `ProcessLoadReturnToOpen` is "not defined" on TS1. |
| `TENDERED` | `processTender` | With `AutoAcceptControlEnumVal = AUTOACCEPTCTRL_FALSE` so the carrier cannot accept instantly. |
| `TENDER_ACCEPTED` | `processTender` then `processTenderAccept` | Never reachable in one call. |

The thirteen `CUR_OPTLSTAT_ID` values (300 OPEN, 305 PLANNED, 310 TENDERED,
315 TENDER_REJECTED, 320 TENDER_ACCEPTED, 325 CONFIRMING, 330 PICKED_UP, 335
IN_TRANSIT, 340 STOPPED, 345 COMPLETED, 350 CLOSED, 355 CANCELLED, 360
DELETED) live in `config.statusApi.statusIdMap` so the harness can **name**
any status a load turns up in. Only four are settable. A poll that lands on
a non-settable status fails the case by name; 315 reads as a tender
rejection, never as a timeout.

### 11.2 The envelope and the wire

All three operations POST to the same endpoint with `Authorization: Basic
<token>`, `Content-Type: application/xml` (with the SOAP 1.2 envelope
namespace - that combination is what the server accepts; do not "correct"
it), a present-but-empty `SOAPAction`, TLS 1.2 forced, the body sent as
UTF-8 bytes. `SystemPlanID` is the **constant 9999** from config; the
envelope builder refuses to fall back to the load id, which is almost
certainly what the first return-to-open HTTP 500 was. `processTenderAccept`
needs a `CarrierCode` and the builder throws without one.

### 11.3 Verification is a database poll, never the HTTP response

A 200 is not proof: SOAP services return faults with a 200 status, and TS1
answers 200 with no fault for a load id that does not exist (proven with
load id 0 on 2026-09-03 and again with Azure-only load ids on 2026-09-30).
So every response is checked for a fault regardless of code, and the only
proof of a transition is `Wait-ShipmentStatus` polling `CUR_OPTLSTAT_ID`
every 2 s for up to 120 s. With no status reader available the result is
`UNVERIFIED` and `Ok=$false`, never a silent pass.

Retries happen only on genuine transients: connection failures, timeouts and
5xx responses that are **not** SOAP `userException`s (those mean the request
was understood and rejected). Three attempts, 2 s then 4 s.

### 11.4 No default carrier, read before tendering

The harness never assigns carriers. The carrier is already on the load from
PLANNED onward and does not change through tender or accept (owner,
2026-08-28), so `processTenderAccept` reads `CarrierCode` from the load's own
`LD_LEG_T` row and **fails** if it cannot. The old `WENL` default came from a
single Postman call and is gone. On any walk that ends in an accept the
carrier is resolved **before the first call**: reading it at accept time
would tender a carrier-less load and strand it in TENDERED with no way back.

### 11.5 The ladder walk (`Set-ShipmentStatus`)

On 2026-09-07 the first full matrix showed that some lanes accept a tender
the instant it is offered, so `processTender` landed on 320 and eight
TENDERED cases failed. Two things were done. The root fix was found in the
WSDL the same night: `processTender.AutoAcceptControlEnumVal`, sent as
`AUTOACCEPTCTRL_FALSE`, held the worst lane at 310. The safety net is the
ladder: `Set-ShipmentStatus` reads where the load is first, skips any step
already passed, treats arriving at the target early as success (with a Note
that the carrier auto-accepted), and fails **by name** when the load is
carried past the target ("run this scenario at TENDER_ACCEPTED instead, or
narrow its applicable_statuses"). The same ladder makes a re-push after
`-Resume` idempotent. There is no call that takes a load back from 320 to
310, so an overshoot is never "corrected".

### 11.6 Status after MODIFY

Live runs on 2026-09-03 showed TENDERED falling back to PLANNED and
TENDER_ACCEPTED to TENDERED once the MODIFY was processed. The owner's call:
"ignore it for now". So after a case's last MODIFY the harness **observes**
(`Wait-StatusChangeAfterModify`) and records; the report shows "held" in
green or "changed after Ns" in amber and the verdict is unaffected. Later
reads from TMS's audit tables explained the pattern: a destination change
re-tenders the load (TENDOTHER, so TENDER_ACCEPTED becomes TENDERED), an
origin change `FCL -> STL` suspends and un-tenders it (back to PLANNED), a
commodity swap that makes TMS re-rate and find no carrier un-plans it (OPEN).

### 11.7 Secrets and logging

The Basic token resolves from `TMS_STATUS_API_TOKEN`, then Credential
Manager `TMS_STATUS_API`, then a prompt held in memory. It never touches disk
and the Authorization header is excluded from every log line. No error text
is ever shortened: a fault body is the whole diagnostic.

---

## 12. The databases

### 12.1 Two databases, then three

| | PCS (`config.database`) | TMS Oracle (`config.loadDatabase`) | TMS Azure SQL (`loadDatabase.byQueue."PCS.WM.I2.PAYLOAD"`) |
|---|---|---|---|
| What | The integration message log | The load database behind the TS1 endpoint | The load database the WM route feeds |
| Used for | Did PCS receive our message (`COMM_DTL.MSG_ID`)? Informational on the WM route. | Load id, status polls, carrier, facts, legs, pre-flight presence | The same, for runs on the WM queue |
| Access | `DbCheck.class` under SQL Developer's Java 17 with `ojdbc11.jar` | `DbQuery.java` source-launched, one server JVM per run | .NET `System.Data.SqlClient`, one open connection per run, no jar, no JVM |
| Credential | `TMS_DB` | `TMS_LOAD_DB` | `TMS_WM_DB` |

The first three weeks of database work (2026-08-06 to 08-28) were spent
proving that `PCS_RO` on ORAT cannot see `SHPM_T` or `LD_LEG_T` at all: 25
candidate column names, zero hits, the connection identity
`DB_NAME ORAT, SERVER_HOST azrts212`. The schema in the original handoff was
right; only the database was wrong. The owner's own SQL Developer connection
(`ABITEST`) settled it on 2026-09-03, and the first probe resolved shipment
45675641 to load 23357497, status 305, carrier WENL.

On 2026-09-30 WM single tests failed every push with "no load id found"
while the loads sat in an Azure SQL database with load ids and status 305.
The owner called it "a mysql login"; port 1433 answered and 3306 did not, so
it is SQL Server. `Resolve-HarnessConfigForQueue` merges a `byQueue` entry
over the section for the run's queue; the tables carry the same names so the
queries and key formats are inherited unchanged. The same `byQueue` shape
exists on `database` and `statusApi`; the WM TMS's status endpoint is still
unknown, so a WM run finds its load ids but its pushes are failed fast as
`NOT PUSHED`.

### 12.2 The join and the keys

```
SHPM_T A --SHPM_ID--> LD_LEG_DETL_T B --LD_LEG_ID--> LD_LEG_T C --CARR_CD--> CARR_T
```

- `SHPM_T.SHPM_NUM` stores our shipment as `S<8 digits>_1_1` (no underscore
  after the S; the owner's first description had one). A second destination
  is a second row `S<8 digits>_2_1`, a third stop `_3_1`; `LD_LEG_T.NUM_STOP`
  goes 2 -> 3 -> 4 with them. So "was the second leg created" is a count of
  those rows, read through `legsSql` with the key `S{SHIPMENT_ID}_%` bound
  to a LIKE and filtered to `S<digits>_<n>_<m>`.
- `LD_LEG_T.LD_LEG_ID` **is** `SystemLoadID`; `CUR_OPTLSTAT_ID` the status;
  `CARR_CD` the carrier; `SRVC_CD` the "service id" the owner reads in TMS;
  `EQMT_TYP` the equipment type from record bytes 216-220.
- `ELMT_T` is not joined: it multiplies rows. `DISTINCT` on the load id
  because `LD_LEG_DETL_T` can hold several rows per shipment; a shipment on
  more than one load yields several ids and the harness refuses to guess.
- Every query in `config.loadDatabase.queries` has exactly one `?` bind
  (`loadIdSql`, `statusSql`, `carrierSql`, `loadFactsSql`, `legsSql`,
  `legDetailsSql`). No value is ever interpolated into SQL text; identifiers
  that must go into SQL text are validated as identifiers.

### 12.3 DbQuery, the one-JVM-per-run server

`DbCheck` only answers FOUND/MISSING; the status push needs values.
`DbQuery.java` runs one statement and prints rows in a TAB protocol
(`COLS`, `ROW`..., optional `TRUNCATED`, `END <count>`; `\t \r \n \\`
escaped, `\N` for NULL, nothing trimmed). A missing `END` means torn output
and is refused, never read as zero rows. It is read-only twice over: the
statement must be a single `SELECT` or `WITH` with no `;` (anything else
exits 3 before connecting), and the connection is set read-only.

The first full matrix (2026-09-14) made about 720 reads at ~2.2 s each (a
JVM start plus source compile per read): 25 of 105 minutes. `--serve` mode
keeps one JVM and one connection for the run and answers `Q<TAB>sql<TAB>binds`
request lines; measured 2.3 s for the first read and 84 ms after that.
`New-LoadDbReaders` starts it on the first read, `Close-LoadDbReaders` stops
it in every caller's `finally`, a server that dies mid-run is restarted once,
and a server that cannot start falls back to one JVM per read.

### 12.4 Readers without closures

`New-LoadDbReaders` hands `Set-ShipmentStatus` six scriptblocks
(`LoadIdReader`, `StatusReader`, `CarrierReader`, `FactsReader`, `LegsReader`,
`LegDetailsReader`). The first live UI run (2026-09-03, shipment 10053119)
failed its push with "`ConvertTo-LoadDbShipmentKey` is not recognized": the
readers were `.GetNewClosure()` blocks, whose scope chain is module -> global,
and the libraries had been dot-sourced into `Send-Payloads`' **script**
scope by the UI's runspace. `powershell -File` had hidden the bug by putting
the libraries in the global scope, so the suite passed. The fix: state lives
in `$script:HarnessLoadDbReaderSets[<guid>]` and each reader is an unbound
scriptblock that calls `Invoke-LoadDbReader -Id <guid> -Kind <kind>` by name.
`tests/15` reproduces the launch shape in an isolated runspace.

### 12.5 Credentials

`Get-DbPassword` (PCS) and `Get-LoadDbPassword` (TMS) are separate chains
with separate names so the two accounts can never be confused. Credential
Manager is read through an inline P/Invoke (`CredReadW`) because the AVD
allows no modules. Passwords travel to Java on **stdin**, never on a command
line, and the SqlClient connection string (which contains the password) is
never logged.

---

## 13. The MQ transport

There is no MQ client on the image, only standalone MQ Explorer 7.5. The
transport is `java/MqPut.java` run by MQ Explorer's own JRE with its bundled
MQ jars. A put to `PCS.LA.I2.PAYLOAD` on `STLSG182` succeeded from the AVD on
day one and returned an MQ message id, which also proved PUT authority.

Rules, each of which once cost time:

1. **The JRE is Java 1.6**, so the class is major version 50 and the source
   is Java 6. It is compiled elsewhere (`java/Build-Embed.ps1`, JDK 8-11,
   `-source 1.6 -target 1.6`) and embedded as base64 in
   `java/Bootstrap-AVD.ps1`, which validates the magic and major version
   before installing and leaves a proven class alone unless `-Force`.
2. **Every MQ class is loaded by reflection** (`Class.forName`), so the file
   compiles with no MQ jars present.
3. **`connector.jar` is required** (`com.ibm.mq` references
   `javax.resource`) and lives inside a *directory-form* plugin
   (`plugins/com.ibm.mq.runtime.thirdparty_7.5.0.*/lib/`). The classpath
   rule matches every jar whose full **path** contains `com.ibm.mq`, never
   just the filename; a filename filter misses it and the first put dies
   with `NoClassDefFoundError`. The test suite plants a decoy jar to prove
   the rule.
4. **The bytes on the queue are the bytes of the file**: `MQMessage.write(
   byte[])`, never `writeString`; format `MQSTR`, CCSID 1208, no RFH2
   header, no reply queue, no expiry.
5. **Native stderr** is handled by `Invoke-NativeCommand` (`java -version`
   writes its banner to stderr on success).
6. **The stdin BOM.** .NET builds a child's stdin writer from
   `[Console]::InputEncoding` with AutoFlush on, so it emits that encoding's
   preamble first. On the AVD that encoding is UTF-8 with BOM, so `DbCheck`'s
   `readLine()` received `U+FEFF` + the password and Oracle answered
   `ORA-01017` for a correct credential, for hours. Setting `$OutputEncoding`
   alone does not fix it. `Invoke-NativeCommand` (and Quick-Test's own
   `Invoke-Native`, and `Start-DbQueryServer`) swap in a preamble-free UTF-8
   for the call. If a piped secret is ever mysteriously rejected, count the
   bytes first.

---

## 14. Reporting

### 14.1 The regression CSV (`results/<yyyyMMdd-HHmmss>.csv`)

The owner's review artefact, specified 2026-09-03. One file per run, named
from local time when the ADD phase started, one row per test case, written
after the ADD phase and updated in place after the MODIFY phase.
`Update-RegressionCsv` merges by `TestCase`, only ever overwrites a column
with a non-blank value, preserves any column the owner added, and **never
touches `PassFail`**. Columns: `TestCase`, `TestName`, `ShipmentId`,
`LoadId`, `StatusAfterAdd`, `StatusChange`, `StatusAfterChange`,
`CarrierAfterAdd`, `ServiceAfterAdd`, `LegsAfterAdd`, `ChangesAfterAdd`,
`StatusAfterModify`, `CarrierAfterModify`, `ServiceAfterModify`,
`LegsAfterModify`, `ChangesAfterModify`, `PassFail`, `Notes`.

The **facts** columns (2026-09-22) exist because the owner's notes on a run
("the second leg was not created", "the service id is T-SSM", "going to
open") were observations of TMS that the harness could read for itself:
`LegsAfterModify` = 1 on a two-stop case *is* "the second leg was not
created"; a blank carrier with a new service *is* "TMS re-rated it and found
no carrier". They are read, never judged.

The **Changes** cells (2026-09-30, owner: "add rows in the result doc of
what changed ... do the ones that change only") show only the groups the
case's own payloads change (`config.loadDatabase.changeFacts`: alc, origin,
dest, pickup, delivery, commodity + service, weight), per leg when there are
several, e.g. `dest=L1:51229 L2:51245, delivery=L1:...` Which groups a case
gets is decided by diffing its consecutive payloads (`Get-CaseChangeGroups`);
the values come from `legDetailsSql` over `SHPM_T` (mapping proven on
`run-20260930-011113`: alc = `RFRC_NUM3`, pickup window =
`FRM_PKUP_DTT..TO_PKUP_DTT`, delivery = `TO_DLVY_DTT`, commodity =
`CDTY_CD`, weight / pieces = `BS_WGT` / `TOT_PCE`). Adding a group is a
config line, never code.

### 14.2 The workbook (`Publish-RunReport.ps1`, `lib/Xlsx.Common.ps1`)

Route decision (2026-08-28): raw OpenXML through `System.IO.Compression`,
not Excel COM. COM was probed and rejected because the Mac dev box has no
Excel (the suite could never test it) and `EXCEL.EXE` lingers about ten
seconds after `Quit()`, an orphan risk on the locked-down AVD. The output
was verified in real Excel 16 once via COM.

Writer facts: inline strings only (no sharedStrings part); every text cell
`xml:space="preserve"` (whitespace is data in reports too); CR encoded as
`&#13;` so a verbatim fault body survives XML normalisation; numbers are
native numeric cells with `InvariantCulture`; fills start at index 2 because
Excel reserves 0 and 1; `autoFilter` must follow `sheetData` or Excel
refuses the file; builds to `.tmp` and moves into place; named styles
(`pass`, `fail`, `warn`, `header`) so no sheet builder hard-codes a
stylesheet index; the PS 5.1 comma trap (`@(, @(row1), @(row2))` wraps row1)
is defused in the sheet renderer.

Crash safety: collection appends one JSON line per message/status/verify row
to `report-journal.jsonl`, flushed per row, and the workbook is built only
from the journal (`-FromJournal` rebuilds without touching any run
artefact). A torn trailing line is skipped with a warning.

Sheets: **Summary** (run, result, environment from the journal, counts, the
per-status breakdown), **Results** (one row per test case: case, scenario,
status, name, queue, result, shipment id, load id, modify shipment id,
actions sent, status reached, status after MODIFY, carrier/service and legs
and changes after ADD and after MODIFY, per-step results, DB verification,
first/last sent, error verbatim), **Errors** (failed items only, full text),
**Messages** (manifest x proof x runlog), **Comparison** (only when LA and
WM are both in the run), **Verification**.

---

## 15. The UI and the gate (`ui/Start-Harness.ps1`)

One form, launched through `ui\Start-Harness.cmd` (`-STA`). It holds **no
business logic**: it calls `Generate-Payloads`, `Test-Payload`, `Verify-Ids`,
`Send-Payloads` and `Publish-RunReport` with the same parameters a headless
run uses, and `tests/14` fails the build if it starts calling
`Set-RecordField`, `Send-MqPayload` or friends directly.

Controls: the environment banner (green only for the known TEST queue
manager `STLSG182`, amber for anything unrecognised, red for a config error
or a production-looking name - a wrong-environment run is the worst failure
mode this window has); Full regression / Single test radios; a filter box
and the scenario checklist (single-select in Single test mode); the target
status combo (enabled only in Single test); **Run ADD + Push Status**,
Abort, Open Report; the **Queue** box (LA / WM / ASB from
`routing.queueLabels`, defaulting to the side every registry row agrees on,
frozen from the ADD phase until the MODIFYs have gone because the queue is
baked into the manifest); the log pane (the only control anchored top and
bottom, so the window grows to the screen and the log gets the room); the
red manual-step notice; the gate checkbox; **Send MODIFY**; a status bar
with pass/fail counts read from `runlog.csv`.

The ADD phase in the runspace: generate (with `-Only`, `-Statuses` in Single
test, `-Queue`), prove, PreFlight (a failure stops before the queue), send
ADDs with `-MsgTypes ADD -CancelFlag $sync`, then write the interim report.
`AddDone` is set only when `Send-Payloads` ran to the end. The MODIFY phase:
`-MsgTypes MODIFY..MODIFY5 -Resume`, PostRun verify, report.

Threading: the work runs in a background STA runspace; the scripts'
`Write-Host` output is captured with `6>&1` and pushed onto a synchronized
queue; the UI thread drains up to 200 lines every 250 ms and never touches a
control from inside the runspace. Abort sets `Cancelled`, which the runner
checks between messages. Closing the window mid-run asks, then sets
`Cancelled` and waits up to 60 s for a clean stop rather than tearing the
runspace down under an MQ put.

The gate: `Send MODIFY` is enabled only when `AddDone` is true, the box is
ticked, and nothing is running. A new run clears the tick and hides the
manual-step notice. When a case matches `config.manualSteps.afterStatusPush`
the notice appears in red above the gate, the checkbox turns red and reads
"I have done the MANUAL STEP above and verified the shipments and their
statuses", and the log carries the banner with every ship id and load id.

---

## 16. The guardrails, in one list

Each prevents a failure that would look like a defect in the system under
test.

1. Any edit that changes the record's total length fails the run.
2. A value longer than its field throws rather than truncating.
3. An unresolved `{{TOKEN}}` fails the run.
4. A field name not in `fieldmap.csv` fails the run.
5. A duplicate `scenario_id` fails the run.
6. A failed ADD stops the run - its MODIFY would have nothing to target.
7. `Test-Payload.ps1` must run between generate and send; `Send-Payloads`
   refuses without the proof file and re-hashes every file before sending.
8. `-DryRun` walks the whole manifest without connecting to anything.
9. `-Resume` skips messages already logged OK for that run.
10. `-Only` re-runs individual scenarios.
11. Generation is offline.
12. The run log carries `LegacyShipNum` and UTC timestamps so it joins
    Datadog exports; every payload is kept on disk exactly as sent.
13. A real send of ADDs requires a passing PreFlight (ids absent in PCS and
    TMS); `-SkipIdCheck` is the deliberate override the UI never uses.

And the ones that have no number but are enforced just the same: never a
`*PR*` queue manager; ids burned at allocation, pool below the watermark
band; `yyyyMMdd` through one code path; whitespace is data, regex
extraction, UTF-8 no BOM no trailing newline; Java 6 only, raw bytes on the
queue, DbQuery SELECT-only; no `$PSScriptRoot` in a `param()` block; the UI
has no business logic; no default carrier, `SystemPlanID` 9999, a 2xx is not
proof; a failed push never closes the gate, a skipped MODIFY is a failed
case; the registry is generated, unexplained bytes are refused with their
offset; `PassFail` belongs to the owner; the whitespace inside a report cell
is preserved; secrets never on disk, never in a log.

---

## 17. The decision log, by date

Owner quotes are as `TODO.md` records them.

### 2026-07-31 - built

The harness is written from the handoff documents as an LA-vs-WM comparison
tool: Quick-Test plus the batch pipeline, byte-exact record engine, the
twelve guardrails, Java 6 `MqPut` (reflection) and `DbCheck`, synthetic
baseline, 122 tests. A multi-agent adversarial review adds the shared id
watermark, strict UTF-8 decodes, invariant-culture dates, entity detection,
stdin UTF-8 for the password and ordered field application. The AVD runbook
is written.

### 2026-08-06 - first wiring on the AVD

- The stdin BOM bug is found and fixed (Part 18).
- The documented schema (`SHPM_T`, `LD_LEG_T`) does not exist for `PCS_RO`;
  the real PCS target becomes `COMM_DTL.MSG_ID` with its leading zero.
- The field map is checked against 15 real samples: four offsets corrected,
  `CODE_217` understood, `STATUS_TEXT_226` flagged as an overlap.
- 15 real payloads arrive; `Split-Samples.ps1` is written; the baseline
  becomes a real MODIFY record; baselines become gitignored data.
- No operation-semantics field exists in the record. **Owner decisions:**
  DELETE stays out; the queue format is XML; the envelope carries the XML
  declaration.

### 2026-08-27 - credentials, raw exports, validation

Passwords leave config for the env-var / Credential Manager / prompt chain;
a file run log; 16 raw exports split into 75 payloads and validated byte by
byte; golden templates; `name` and `expected_status` columns; the round-trip
test.

### 2026-08-28 - four phases in one day, and the wrong database settled

- **Phase 1** the single registry loader; over-wide values throw (a
  deliberate deviation from the brief's "pad or truncate").
- The `$PSScriptRoot`-in-`param()` bug breaks 17 scripts under `-File`;
  defaults move into bodies and a test enforces it.
- **Phase 2** the OpenXML report (COM probed and rejected).
- **Phase 3** the status API client, blocked on the load database.
- **Phase 4** the WinForms UI with the gate.
- Schema answers applied: `LD_LEG_ID` is `SystemLoadID`, the 13-value status
  map, `SystemPlanID` 9999, the `WENL` default removed, the matrix model
  (`applicable_statuses`, `scenario_id@STATUS`). **Owner decision: WM only**
  - the comparison deliverable cannot happen from a WM-only run, said
  explicitly.
- The carrier is read before tendering (owner: the carrier is the same from
  PLANNED through accept).
- Probes prove `PCS_RO`/ORAT is the PCS integration database, not TMS
  (`DB_NAME ORAT, SERVER_HOST azrts212`; every load-shaped object is an
  Oracle internal). The reply channel carries no load id.

### 2026-08-31 - the status API token is supplied and stored.

### 2026-09-03 - the TMS database, all four statuses live, two payload defects

- **Owner decisions:** no LA-vs-WM comparison; ignore DELETE; the load data
  is in the TMS database (`SUPPORT@64.26.227.46:1521`, SID `ABIQATM`); the
  owner's own query gives the join; `SHPM_NUM` is `S<8 digits>_1_1`.
- `config.loadDatabase`, `DbQuery.java` (source-launched under Java 17),
  `New-LoadDbReaders`, `Probe-LoadDb.ps1`. The key format is corrected by one
  character against a real row.
- The closure/scope bug breaks the first UI push and is fixed.
- TENDERED and TENDER_ACCEPTED verified live; OPEN fails on the operation
  name, the probe finds `processLoadReturnToOpen`, OPEN verified the same
  evening. A 2xx proves nothing (load id 0 gets 200).
- The status moves after the MODIFY; **owner: "ignore it for now"**; the
  after-MODIFY observation is added.
- **Owner: "needs to be fast"** - the batched flow; the regression CSV with
  the owner's `PassFail`.
- `run-20260903-194405`, the first 24-case run: clean, and it shows PostRun
  must use TMS, not PCS. **Owner asks whether ids are checked** - guardrail
  13 is added.
- The date-format incident, and the mislabelled date stamps (Part 18).
- The registry is trimmed to five scenarios at the owner's request; the
  owner's direction: edit the payloads, increase the test cases, then decide
  on the post-MODIFY status.

### 2026-09-06 - the registry becomes the owner's sheet

27 real pairs in `scenarios-template.xlsx`; `Import-ScenarioSheet.ps1`;
`tests/16` pins drift; three new fields in the map; same-day delivery
allowed. **Owner date policy** (ADD today / today+7; pull rows move the
pickup pair +2; date rows move both pairs +2; nothing else moves). Owner:
S07 is a commodity test, S26 should create a shipment with no load id,
origins outside the known-good lists "use them, keep the padding".

### 2026-09-07 - the first full matrix

- `run-20260907-033255` (87 cases): 8 TENDERED pushes land on 320 - the
  auto-accept lanes. The ladder walk is added; the same night the WSDL
  yields `AutoAcceptControlEnumVal` and `AUTOACCEPTCTRL_FALSE` holds the
  worst lane at 310.
- A failed push had thrown the whole ADD phase and left 83 good cases stuck
  behind a closed gate; push failures are now counted apart.
- `-MsgTypes A,B` arrives as one string under `-File`; split on commas.
- The `DESTINATIONS` sheet with up to five MODIFYs; `PDCN5_SLOT`; 39
  scenarios, 135 cases.
- The UI banner showed config's default queue rather than where the run
  went (owner); the **Queue box** and `-Queue` override are added, WM
  default.

### 2026-09-13 - the ASB queue is added as one config line.

### 2026-09-14 - the owner's first `errors.csv`; speed; then "too fast"

- From `run-20260914-020139`: the second stop never attaches after the push
  (first attempt at setup messages, later reverted); the pull date must not
  move (197 pinned); origin-change rows get a replacement destination
  (owner: the combination "causes issues"); "its not a pdry payload, it
  shows t-ssm" traced to TMS rating, not the bytes.
- Owner: pushing "is taking a long time" - one JVM per run, 2 s polls, six
  parallel pushes. Evening, owner: "too fast, its causing errors" - 120 s
  ADD settle, one push at a time, 5 s gap. **Rule: do not raise parallel
  pushes again without the owner asking.**

### 2026-09-15 - the OPEN drop; rounds

`run-20260915-032955` fails 36 DD cases: a second Action-ADD message right
behind the ADD drops the load to OPEN. **Owner: "go back to normal."**
Owner: "all 1st modify, then all 2nd modify, and so on" - MODIFY rounds;
"after the last modify is sent you might have to wait" - 600 s after-last
settle.

### 2026-09-22 - errors traced to the TMS database; load facts; sheet date offsets

- `run-20260922-130256` (all 401 messages OK, all 134 pushes verified) is
  read against `SHPM_T`: TMS does not attach a stop to a tendered load; the
  commodity swaps that re-rate and lose the carrier fall to OPEN; the PDRY
  loads are rated `SSM_DONOTUSE T-SSM` at creation. **Owner: TENDERED notes
  apply to TENDER_ACCEPTED too.**
- The facts columns and `Read-LoadFacts` are built; the setup round moves
  to after the ADD settle.
- Owner: "the payloads maybe created are wrong - they work for planned but
  not for other status" - a byte compare finds the dropped +1 day on the
  second stop; `-SheetDateOffsets` restores it. `run-20260922-193527` proves
  the dates were not the reason.

### 2026-09-24 - the setup round goes on; four-minute waits; the audit trail

- **Owner: "send adds, then send modify for the DD test cases, then go for
  status push"** - `-SetupWithAdd` becomes the shipped shape; setup gap 30;
  load-sequence rows send every MODIFY before the push (`-SetupAllOn`);
  "wait 4 mins after you send modify" - 240 s everywhere a MODIFY went out.
  `run-20260924-053913`: every DD case has two legs at all four statuses.
- The PDRY correction: the record **does** name the service (bytes
  221-230); whether TMS commits it is the Logic App / TMS side.
- The TMS audit tables (`AUDT_LD_LEG_T`, `AUDT_SHPM_T`, `AUDT_CTL_T`) are
  discovered; a destination change re-tenders, an origin change `FCL ->
  STL` suspends. The owner's own origin pair replaces S04 ("can make the
  changes too"). Any stop-location change after accept cancels the tender
  (89 of 89 loads). Owner: single tests wait "around max 90 secs".
- Night: the DD origin row's two MODIFYs are in the wrong order for an
  OPEN load; the patched workbook is built but not installed (Excel held
  the file).

### 2026-09-29 - `Sheet1`, replacement, single-test waits, the PDRY pairs

- The owner's new Load Sequence pair on `Sheet1`: "first send add then
  change operational status and then send modify"; "dont create a new load
  sequence, replace the 40 with the 27". `-NormalFlowSheets` and the replace
  rule.
- "wait 60 secs in single tests after each stage" - `singleTestSettleSeconds`.
- A new PDRY swap pair replaces S23 ("if you find the issue, dont create new
  test case, replace with old ones"; "i dont want pdry in open and planned"
  - a replacement inherits statuses). A synthetic mirror replaces S22 at the
  owner's request. The Sheet1 Load Sequence row had vanished from the
  workbook and was recovered from the test runner's dated copy (the memory
  note "check the registry diff before regenerating" comes from this).

### 2026-09-30 - timings, Changes cells, PDRY lane, S39, floors, the WM TMS

- Night: the single-test 60 s had shortened the setup settle and five DD
  single tests pushed with one leg; the setup settle is exempted; setup gap
  60; round gap 150; after-last 260 (owner's words in Part 10).
- The "Changes" cells (owner: "do the ones that change only").
- All-setup cases get their after-MODIFY read (`Get-AllSetupClosers`).
- PDRY lane pinned to `BLDV -> 21200` and the manual step at the gate
  (owner: "make it highlighted").
- S39 back to the normal flow ("send all the modify in modify stage after
  operational change phase together with other modify").
- The UI window grows so the log is readable ("i cant see whats happening
  in the update box").
- The WM queue's TMS is Azure SQL; `byQueue`, SqlClient, `Probe-LoadDb
  -Queue`; the first harness read of that database. WM floors 180 / 240; the
  regression floor 150.
- `run-20260930-170417` shows WM pushes go to the wrong TMS; they now fail
  fast as `NOT PUSHED` until the WM status endpoint is known.

---

## 18. Failures and incidents

| When | What was seen | Root cause | What changed |
|---|---|---|---|
| 2026-08-06 | `ORA-01017` for a correct Oracle password, for hours | .NET writes the console input encoding's preamble to a child's stdin; the AVD's is UTF-8 with BOM, so the password arrived as 7 bytes | `Invoke-NativeCommand` swaps in preamble-free UTF-8 for the call; `tests/01` and the runbook note "count the bytes" |
| 2026-08-06 | `ORA-00942` on `SHPM_T` | The handoff schema does not exist in the PCS database | PCS checks target `COMM_DTL.MSG_ID` with the leading-zero prefix |
| 2026-08-06 | `Show-Record` showed four fields empty | Four assumed offsets pointed at blank regions | Corrected from 15 samples; `verified` column |
| 2026-08-28 | Every entry point failed "Cannot bind argument to parameter 'Path'" under `-File` | `$PSScriptRoot` is empty while parameters bind on PS 5.1 | Defaults moved to the body; a static test |
| 2026-08-06 to 08-28 | Three weeks of probing found no load tables | ORAT is the PCS database; the TMS is a different instance | `config.loadDatabase`; the owner's connection |
| 2026-09-03 | First UI push: "`ConvertTo-LoadDbShipmentKey` is not recognized" | `.GetNewClosure()` readers cannot see functions dot-sourced into a script scope | `$script:` registry + unbound scriptblocks; isolated-runspace test |
| 2026-09-03 | OPEN push: "Operation name ProcessLoadReturnToOpen is not defined" | The brief's spelling; the earlier 500 was the name, not the plan id | `Probe-StatusApiOperation.ps1`; the name in config |
| 2026-09-03 | Logic App: `'2026-14-09T06:00:00' was not valid` | The harness wrote year-day-month for one afternoon on the brief's say-so | `yyyyMMdd` through one code path; the afternoon's shipments are junk (past dates) |
| 2026-09-03 | Every earlier payload had the delivery date in the pickup-latest slot | Stamps 63 and 77 mislabelled in the field map | Corrected; times split into their own fields |
| 2026-09-03 | PostRun reported 18 of 24 ADDs MISSING | The PCS log never sees WM-route messages | TMS `SHPM_T` is authoritative; PCS informational |
| 2026-09-03 | Load id blank on every PLANNED case | Resolved only on the way to a call | PLANNED resolves it too |
| 2026-09-07 | 8 TENDERED pushes reached 320 | Some lanes auto-accept the tender | Ladder walk; `AUTOACCEPTCTRL_FALSE` |
| 2026-09-07 | 83 good cases stuck behind a closed gate | A failed push threw the ADD phase | `pushFailed` counted apart |
| 2026-09-07 | `-MsgTypes MODIFY,MODIFY2` treated as one type | `-File` passes the list as one string | Split on commas (again for `-Only` on 09-24) |
| 2026-09-07 | Banner said `PCS.LA.I2.PAYLOAD` on a WM run | It showed config's default, not the run's queue | Queue box; banner follows it |
| 2026-09-14 | "pull date not happening" on every pull-date case | The harness moved `DATE_197` with the pickup; real traffic does not | `DATE_197={{TODAY}}` pinned on pull-date MODIFYs |
| 2026-09-14 | 22 minutes for 135 pushes | A JVM start and source compile per read | DbQuery `--serve`, 84 ms a read |
| 2026-09-14 | TMS errors during pushes | Six parallel pushes, back to back | One at a time, 5 s apart |
| 2026-09-15 | 36 DD cases landed OPEN | A second Action-ADD message right behind the ADD | Reverted; later the setup round after a gap with Action MODIFY |
| 2026-09-22 | "the second leg is not attached" at TENDERED | TMS does not attach a stop to a tendered load | Read as a fact (`LegsAfterModify`); the setup round before the push |
| 2026-09-22 | 7 PDRY pushes at TENDER_ACCEPTED timed out | TMS was re-rating the loads between the ADD and the tender | `-MsgTypes ADD -Resume` re-pushes exactly those; candidate retry noted |
| 2026-09-24 | S30 at OPEN: stop 2's origin never updated | On an OPEN load the stop-2 change is dropped once stop 1 has moved; MODIFY order | Patched workbook built, not installed (open) |
| 2026-09-29 | The Sheet1 Load Sequence row disappeared from the workbook | The owner's save lost it | Recovered from the test runner's copy; "diff before regenerating" |
| 2026-09-30 | Five DD single tests found one leg at push time | The single-test 60 s had replaced the 240 s setup settle | Exempted; `tests/15` pins it |
| 2026-09-30 | S39's after-MODIFY cells always blank | An all-setup case was never scheduled for the read | `Get-AllSetupClosers` |
| 2026-09-30 | WM single tests: "no load id found" after 59 polls | The WM route's loads live in Azure SQL, not the Oracle TMS | `loadDatabase.byQueue`, SqlClient |
| 2026-09-30 | WM pushes HTTP 200, status never moves | TS1 answers 200 for a load id it does not have | Fail fast as `NOT PUSHED`; the WM status endpoint is an open item |

---

## 19. What has been proven live

| Claim | Evidence |
|---|---|
| Record dates are `yyyyMMdd` | The Logic App's `2026-14-09` failure; every successful run; sample `20260520` |
| The four stamps are pickup-earliest / pickup-latest / delivery-earliest / delivery-latest | All 15 samples share times 49/63 and 77/91 |
| Bytes 216-220 are the equipment type and 221-230 the service code | `LD_LEG_T.EQMT_TYP` holds them verbatim |
| No operation-semantics field in the record | Five same-shipment pairs differ only by business data |
| Every raw record is 3341 chars, ASCII, no tabs, no BOM | `Validate-RawPayloads` over 75 payloads |
| The stdin BOM broke Oracle auth | 6-char password arrived as 7 |
| ORAT is the PCS database, not TMS | `DB_NAME ORAT, SERVER_HOST azrts212`; zero load objects |
| The PCS log does not see WM-route messages | 18 of 24 MISSING with loads in TMS (`run-20260903-194405`) |
| TMS Oracle: key `S<8 digits>_1_1`, join through `LD_LEG_DETL_T` | Shipment 45675641 -> load 23357497, 305, WENL |
| The 13-value status map is complete | Distribution over 1.18M loads contains only mapped ids |
| Closures are invisible under the UI launch shape | `run-20260903-152149` |
| Return-to-open is `processLoadReturnToOpen` | Probe with load id 0; a real load reached 300 |
| A 2xx from the service proves nothing | 200 for load id 0; 200 for Azure-only ids |
| All four settable statuses reachable and verified | 2026-09-03; `run-20260903-194405` 24/24 |
| `AUTOACCEPTCTRL_FALSE` holds an auto-accept lane | Shipment 95000548, load 23358546, held at 310 |
| A second Action-ADD behind the ADD drops the load to OPEN | `run-20260915-032955` 36 failures vs 0 the run before |
| TMS does not attach a stop to a tendered / accepted load | `run-20260922-130256`, `-193527`, `run-20260929-155041`, `-162901` |
| A setup round before the push attaches the stop at every status | `run-20260924-053913`: 52/52 pushes, two legs everywhere |
| Shortening the setup settle to 60 s loses the leg | Five single tests 2026-09-30 vs `run-20260924-220400` |
| Destination change re-tenders; `FCL -> STL` suspends | `run-20260924-191916` + audit trail |
| The harness reproduces the owner's own origin outcome | `run-20260924-210757` |
| Any stop-location change after accept cancels the tender | 89 of 89 `LOGICAPP_API` loads since 2026-08-01 |
| Every P-mode ADD since 2026-09-06 is rated `SSM_DONOTUSE T-SSM` | Lane `BLDV -> 21200` history; loads 23346888 vs 23361382 |
| The PDRY swap -> OPEN was the payload pair | Old pair OPEN; new S23 pair PLANNED with carrier kept |
| TMS's pickup window follows the pull date | S03 vs S02 on `run-20260930-011113` |
| TMS takes minutes over a DD MODIFY | `run-20260930-035626` read at 63 s mid-update |
| One JVM per run is ~26x faster per read | 84 ms vs 2.2 s |
| `PCS.WM.I2.PAYLOAD` lands in Azure SQL | `run-20260930-142514` / `-143415`; PostRun found 95004336 there |
| The WM TMS is not TS1 | `run-20260930-170417`: 200 against TS1, status never moved |

---

## 20. Open items (as of 2026-09-30 evening)

1. **The WM TMS's status API endpoint** (`statusApi.byQueue."PCS.WM.I2.PAYLOAD"`:
   base URL, environment, token). Until it is known every WM push is `NOT
   PUSHED`. Runbook section c3.
2. **Untested live**: the WM floors (180 / 240), the regression floor (150),
   S39 in the normal flow in a regression run, the PDRY lane and the
   manual-step banner, the Changes cells, the all-setup after-MODIFY read.
3. **`S30_DD_ORIGIN` MODIFY order**: the patched workbook (stop 2 first) was
   dry-run on 2026-09-25 and not installed. The owner has not said what the
   DD origin test should be at TENDERED / TENDER_ACCEPTED.
4. **Logic App / TMS hand-off**: shipment 95003332, load 23361689, MQ msgid
   `...04bdc92a` - a stop-2 origin MODIFY on an OPEN load leaves no trace.
5. **`SCDS P-DRY` vs `SSM_DONOTUSE T-SSM`**: why the service stopped being
   committed after 2026-08-21. Interim: the manual step at the gate.
6. **Origin / destination at TENDER_ACCEPTED**: record the re-tender as
   expected via `expected_status`, or add a re-accept option - the owner's
   call.
7. "The second leg was not updated" at OPEN - which field the owner checked.
8. Worth building: the audit trail in `Read-LoadFacts` Notes; `CARR_CMTD_YN`
   / `SRVC_CMTD_YN` / `RATD_DTT` in the facts; retry a tender once when the
   carrier changed while waiting; count a status-skip as FAIL and still run
   PostRun and the report (owner's wish, 2026-09-30).
9. What `PCS.WM.I2.PAYLOAD_ASB` feeds is assumed (Service Bus).
10. `S22` is synthetic; swap for a real export when there is one.
11. Field-map names for bytes 216-230 are historical; `STATUS_TEXT_226` is
    still an overlap to identify or drop.
12. Older questions: `expected_status` as a `COMM_STAT_CD` check;
    `SECOND_NUM` / `NUM_111` meaning; non-139 PDCN slot layouts;
    `SAME_DAY_BEER_FLAG`, `FLAG_129`, `LOAD_SEQ_130` semantics;
    `New-ShipmentIds` asks only PCS; the watermark is near the top of its
    band.
13. The working tree holds the uncommitted work after commit `959745e` (the
    Changes cells, PDRY lane, S39 normal flow, floors, UI, the WM TMS).

---

## 21. Function reference

Every function in the repository, grouped by file. "Calls" names the lib
functions a function depends on. Parameters are listed in order; scriptblock
parameters named `-Invoker`, `-HttpInvoker`, `-Sleeper`, `-Logger`,
`-QueryInvoker` are test seams.

### 21.A `lib/Harness.Common.ps1` - the shared engine (95 functions)

Script state: `$script:HarnessDbPasswords` (per-target PCS password cache),
`$script:HarnessDateFormat` (`yyyyMMdd`, overridable only by
`config.record.dateFormat`), `$script:HarnessOperationalStatuses`
(`PLANNED, OPEN, TENDERED, TENDER_ACCEPTED` in transition order),
`$script:HarnessMaxModify` (5), `$script:HarnessMsgTypes` (`ADD, MODIFY,
MODIFY2..MODIFY5`), `$script:HarnessLoadDbPassword`,
`$script:HarnessSqlClientMaxRows` (5000). Column constants:
`$HarnessRunLogColumns`, `$HarnessStatusResultColumns`,
`$HarnessAfterModifyColumns`, `$HarnessRegressionCsvColumns`.

**Logging**

| Function | Parameters | What it does |
|---|---|---|
| `Get-HarnessLogSetting` | `$Config, $Name, $Default` | Reads `config.logging.<Name>` with a default. |
| `Get-LogTruncated` | `$Config, $Text` | Flattens CR/LF and truncates a body to `payloadTruncateLength` (200) for a log line. |
| `Write-HarnessLog` | `$Config, $Message` | Appends one UTC-stamped line to `logs/harness-YYYYMMDD.log`, UTF-8 no BOM. Never throws (logging must never break a send); retries an `IOException` 20 times because parallel pushes append from several runspaces. |

**Native processes**

| Function | Parameters | What it does |
|---|---|---|
| `Invoke-NativeCommand` | `$Exe, $Arguments, $StdIn` | The only way an external program is run. Drops `$ErrorActionPreference` to `Continue`, merges stderr, returns `@{ Output; ExitCode }`. With `-StdIn` it sets `$OutputEncoding` and `[Console]::InputEncoding` to preamble-free UTF-8 for the call (the BOM bug) and restores them in `finally`. |

**Dates**

| Function | Parameters | What it does |
|---|---|---|
| `Get-HarnessDateFormat` | | Returns the one format string. |
| `ConvertTo-HarnessDate` | `[datetime]$Date` | Formats with `InvariantCulture`. |
| `ConvertFrom-HarnessDate` | `$Value, $Label` | Requires eight digits, `ParseExact`; throws with the label. |

**Config, paths, field map**

| Function | Parameters | What it does |
|---|---|---|
| `Import-HarnessConfig` | `$Path` | `ConvertFrom-Json`; validates `record.dateFormat` (8 chars with `yyyy`, `MM`, `dd`) and sets the script format - the only place it changes. |
| `Resolve-HarnessPath` | `$HarnessRoot, $Path` | Rooted path as-is, else joined to the root (the body-side resolution the `param()` rule relies on). |
| `Import-HarnessFieldMap` | `$Path` | `fieldmap.csv` -> hashtable `name -> @{ Offset; Length; Justify; Pad }`; skips blank/zero rows; throws on duplicates. |

**Record editing**

| Function | Parameters | What it does |
|---|---|---|
| `Set-RecordField` | `$Record, $FieldMap, $Name, $Value` | Pads to the field width (L right-pad, R left-pad with the pad char) and splices at the 1-based offset. Throws on an unknown field, a field past the record end, or a value wider than the field (guardrails 2 and 4). |
| `Get-RecordField` | `$Record, $FieldMap, $Name` | Substring at the field. |

**Tokens and field specs**

| Function | Parameters | What it does |
|---|---|---|
| `Resolve-HarnessTokens` | `$Text, $TokenMap` | Replaces map entries, then `{{TODAY([+-]n)?}}` with real `[datetime]` arithmetic. Any `{{...}}` left throws (guardrail 3). |
| `ConvertFrom-FieldSpec` | `$Text` | `FIELD=VALUE;FIELD=VALUE` -> ordered pairs; the value is everything after the first `=`, untrimmed; a segment without `=` throws `Malformed field override`. |

**Scenario registry**

| Function | Parameters | What it does |
|---|---|---|
| `Get-HarnessOperationalStatuses` / `Get-HarnessMsgTypes` / `Get-HarnessModifyMsgTypes` | | Copies of the constants (modify types = all but ADD). |
| `Get-HarnessModifyFieldColumn` | `$MsgType` | `MODIFY -> modify_fields`, `MODIFYn -> modifyN_fields`. |
| `Get-TestCaseId` | `$ScenarioId, $Status` | `S03_PULL_DATE@TENDERED`. |
| `ConvertTo-HarnessBool` | `$Text, $Default` | Y/YES/TRUE/1, N/NO/FALSE/0, blank = default, else throws. |
| `Import-HarnessScenarios` | `$Path, $FieldMap, $Config, -IncludeDisabled` | The registry loader. Validates every row before returning any: duplicate ids, `enabled`, queue (resolved now through `Get-QueueTargets`), `applicable_statuses` (blank = all four; legacy `required_status` accepted), `expected_status`, `modify_ship_id`, `delay_seconds`, `action_sequence` (derived or explicit; a gap in `modifyN_fields` refused), `setup_actions` / `stop_add_actions` (leading MODIFY kinds of the sequence; may be all of them), every field pair's name and token-resolved width. Names the CSV row and line on failure. Returns objects with the parsed columns plus `Row0` (the raw row). |

**Envelope and payload files**

| Function | Parameters | What it does |
|---|---|---|
| `ConvertTo-XmlEscapedRecord` / `ConvertFrom-XmlEscapedRecord` | `$Record` / `$Text` | `& < >` only. |
| `Get-PayloadRecord` | `$PayloadText` | Regex `<Data>(.*?)</Data>`, first match; throws on any entity other than the three (it would shift every offset). |
| `Get-PayloadAction` | `$PayloadText` | The raw, untrimmed `<Action>` value. |
| `New-EnvelopeXml` | `$Template, $SenderId, $DestinationId, $Action, $Record` | Substitutes the three header tokens, refuses any other unresolved token **before** inserting the record, requires `{{DATA}}`. |
| `Write-PayloadFile` | `$Path, $Content` | Refuses content ending in CR/LF; writes UTF-8 no BOM. |
| `Test-PayloadFileBytes` | `$Path` | Reports a BOM or a trailing newline. |

**Baselines and comparison**

| Function | Parameters | What it does |
|---|---|---|
| `Read-BaselineRecords` | `$TemplatesDir, $Config` | Strict UTF-8 read of `record-baseline.txt` and optional `record-baseline-add.txt`; any CR/LF throws; enforces `expectedLength` when set. Returns `@{ Modify; Add }`. |
| `Compare-RecordToBaseline` | `$Record, $Baseline, $FieldMap, $AllowedFields` | The proof at the heart of `Test-Payload`: a length change is fatal; every differing byte must fall inside an allowed field; up to 25 violations with offsets. |
| `Test-HarnessDateRule` | `$Fields` | Past dates and delivery-before-pickup are issues; malformed dates and times throw; same-day is valid. |

**Queues and MQ**

| Function | Parameters | What it does |
|---|---|---|
| `Get-QueueTargets` | `$Config, $QueueColumn` | Blank -> `mq.queue`; `BOTH` -> `routing.bothQueues`; a label -> its queue; a dotted name -> itself; else throws. |
| `Get-QueueLabel` | `$Config, $QueueName` | The label or the name. |
| `Assert-NotProdQueueManager` | `$Config` | Throws on `*PR*`. |
| `Get-MqClasspath` | `$Config, $HarnessRoot` | Every jar under `mqRoot` whose path contains `com.ibm.mq`, plus `extraJars`, plus the class dir; requires `MqPut.class`. |
| `Send-MqPayload` | `$Config, $Classpath, $QueueName, $PayloadPath` | One `MqPut` put; logs `MQ PUT OK/FAIL`; returns the message id hex; throws on failure. |

**Databases by engine and queue**

| Function | Parameters | What it does |
|---|---|---|
| `Get-DbType` | `$Db` | `oracle` (default), `sqlserver` (`mssql` alias), `mysql`; else throws. |
| `Get-DbJdbcUrl` | `$Section` | Oracle by SID (`@h:p:SID`) or service (`@//h:p/svc`), exactly one; MySQL; SQL Server (`;databaseName=`). |
| `Get-DbJdbcJar` | `$Db` | `jdbcJar` then `oracleJdbcJar`. |
| `Format-DbTarget` | `$Db` | `type user@host:port/db` for console lines, never a password. |
| `Resolve-HarnessConfigForQueue` | `$Config, $Queue` | Merges the matching `byQueue` entry of `database`, `loadDatabase` and `statusApi` over its section; blank-host entries are templates; a named `type` blanks foreign addressing keys; returns the original object when nothing applies, else a copy stamped `_resolvedForQueue`. |
| `Get-QueueDbNotes` | `$Config, $Queue` | One console line per overridden section. |
| `Test-QueueSectionOverride` | `$Config, $Queue, $Section` | Whether that section changes for the queue (Verify-Ids groups ids by it). |
| `Get-ManifestQueues` | `$Rows` | Distinct queues, first-seen order. |

**PCS checks (DbCheck)**

| Function | Parameters | What it does |
|---|---|---|
| `Get-OracleTableRef` / `Get-LegacyIdPrefix` / `ConvertTo-LegacyLookupId` | `$Config`(, `$Id`) | `schema.table`; the `0` prefix; prefix + id. |
| `Get-OfflineIdSql` | `$Config, $Ids` | `SELECT ... IN (...) OR IN (...)` chunked at 900, for SQL Developer. |
| `Test-DbCheckAvailable` | `$Config, $HarnessRoot` | Driver jar and `DbCheck.class` present. |
| `Invoke-DbCheckJava` | `$Config, $HarnessRoot, $Ids, $Password` | Runs `DbCheck` in chunks of 800 ids per process, password on stdin, parses `FOUND|MISSING`. |
| `Read-FoundIdsFromCsv` | `$Path, $Prefix` | Any 8-digit (or prefixed 9-digit) token in an exported CSV counts as found. |

**Run identity and ids**

| Function | Parameters | What it does |
|---|---|---|
| `New-RunId` / `Get-UtcTimestamp` | | `run-yyyyMMdd-HHmmss` UTC; `yyyy-MM-ddTHH:mm:ssZ` (matches Datadog exports). |
| `Resolve-RunDir` | `$OutRoot, $RunId, `$RunDir` | Explicit dir, else `out/<RunId>`, else the newest run with a notice. |
| `Reserve-ShipmentIds` | `$Config, $StateDir, $Count` | Pool first, then the watermark; both files updated **before** the ids are used; a pool id inside the watermark band throws; the max throws. |

**CSV helpers**

| Function | Parameters | What it does |
|---|---|---|
| `ConvertTo-CsvField` | `$Value` | Quotes when needed. |
| `Add-CsvRow` | `$Path, $Columns, $Row` | Appends one row (header first if new), flushed immediately - what makes `-Resume` and the journal crash-safe. |
| `Add-RunLogEntry` | `$Path, $Row` | `Add-CsvRow` with the run-log columns. |
| `Write-CsvFile` | `$Path, $Columns, $Rows` | Whole-file rewrite via `.tmp` + move. |
| `Update-RegressionCsv` | `$Path, $Rows` | Merge by `TestCase`; only non-blank values apply; `PassFail` never overwritten; unknown cases appended. |
| `Get-RegressionCsvPath` | `$Config, $HarnessRoot, $RunDir, -CreateIfMissing` | The path in `regression-csv.path`, or a new `results/yyyyMMdd-HHmmss.csv` (local time). |
| `Get-RowValue` | `$Row, $Name` | Optional-column access that survives StrictMode. |

**Manual steps**

| Function | Parameters | What it does |
|---|---|---|
| `Get-ManualSteps` | `$Config, $Cases` | Matches `manualSteps.afterStatusPush` wildcards against scenario id and name; returns steps with their matching cases. |
| `Format-ManualStepBanner` | `$Steps` | The framed `!` banner lines, plain text so console and UI read the same. |

**Credentials**

| Function | Parameters | What it does |
|---|---|---|
| `Get-DbPasswordInteractive` | `$User` | `Read-Host -AsSecureString`, BSTR zero-freed. |
| `Get-CredManPassword` | `$Target` | P/Invoke `CredReadW`; `$null` when absent or unavailable (Mac). |
| `Get-DbPassword` | `$Config` | `<target>_PASSWORD` env, Credential Manager, prompt cached per target. |
| `Get-LoadDbPassword` | `$Settings, $Password` | The same chain under the load database's own names. |
| `Test-LoadDbPasswordAvailable` | `$Settings` | Resolvable without prompting (the UI asks). |

**Load database settings and change facts**

| Function | Parameters | What it does |
|---|---|---|
| `Get-LoadDbSettings` | `$Config, $Section` | `$null` when absent or blank host; otherwise validates type, port, user, URL, driver/JRE fallbacks to the PCS section (same engine only), identifiers (they go into SQL text), `shipmentKeyFormat`, the six queries (exactly one `?` each), `legsKeyFormat`, and parses `changeFacts` groups. Returns the settings object with `SchemaKnown`. |
| `ConvertTo-LoadDbShipmentKey` | `$Settings, $ShipmentNumber` | `S{SHIPMENT_ID}_1_1` filled in. |
| `Get-LoadDbShipmentPresence` | `$Settings, $ShipmentNumbers, $Password, $Config, $HarnessRoot, $Invoker` | One `IN (?, ?...)` query per 900 ids over `SHPM_T`; id -> bool. PreFlight's TMS side. |
| `Resolve-DbQueryProgram` | `$Config, $HarnessRoot, $OracleJdbcJar` | `DbQuery.class` if installed, else the `.java` source to launch. |

**SQL Server through SqlClient**

| Function | Parameters | What it does |
|---|---|---|
| `Get-SettingsDbType` | `$Settings` | `Type` or `oracle`. |
| `Get-SqlClientConnectionString` | `$Settings, $Password` | Encrypted, `ApplicationIntent=ReadOnly`, SQL auth; never logged. |
| `New-SqlServerConnection` | `$Settings, $Password` | Opens a `SqlConnection`. |
| `ConvertTo-SqlServerParameterSql` | `$Sql` | `?` -> `@p0, @p1...`. |
| `ConvertTo-DbQueryLines` | `$Reader, $MaxRows` | Emits the DbQuery wire protocol from an `IDataReader`. |
| `Invoke-SqlServerQuery` | `$Connection, $Sql, $Binds` | One statement; bind count must match; returns protocol lines. |
| `Test-DbQueryAvailable` | `$Config, $HarnessRoot, $Settings` | True for sqlserver; else jar + JRE + program. |
| `ConvertFrom-DbQueryEscaped` / `ConvertTo-DbQueryEscaped` | `$Value` | The `\t \r \n \\ \N` escapes (plain if/elseif on purpose: `continue` inside a `switch` leaves the switch, which corrupted every escape once). |

**The DbQuery server**

| Function | Parameters | What it does |
|---|---|---|
| `Start-DbQueryServer` | `$Settings, $Config, $HarnessRoot, $Password` | sqlserver: one open connection. JVM: starts `DbQuery --serve` with redirected pipes, BOM-less console encoding during the start, stderr drained asynchronously, password on stdin, waits for `READY`. |
| `Test-DbQueryServerAlive` | `$Server` | Connection open / process not exited. |
| `Invoke-DbQueryServerRequest` | `$Server, $Sql, $Binds` | Writes a `Q` line, reads until `END`; `ERR` throws verbatim; a reply cut short throws. |
| `Stop-DbQueryServer` | `$Server, $Config` | `QUIT`, wait 5 s, kill; close/dispose. |
| `ConvertFrom-DbQueryOutput` | `$Lines` | Parses `COLS/ROW/END` into `@{ Columns; Rows; RowCount; Truncated }`; a missing `END` or a count mismatch throws. |
| `Invoke-DbQuery` | `$Settings, $Sql, $Binds, $Password, $Config, $HarnessRoot, $Invoker, $Server` | One read-only statement with binds through, in precedence: the test invoker, the server, a one-shot SqlClient connection, a one-shot JVM. Logs `LOADDB QUERY`. |

### 21.B `lib/StatusApi.Common.ps1` - the status client (33 functions)

Script state: `$script:StatusTransitionMap`, `$script:StatusApiToken`,
`$script:HarnessLoadDbReaderSets` (the reader registry, guarded so
re-dot-sourcing does not wipe live sets).

| Function | Parameters | What it does |
|---|---|---|
| `Get-StatusTransitionPlan` | `$TargetStatus` | The ordered operation list; empty for PLANNED; unknown throws. |
| `Get-StatusApiSettings` | `$Config` | Validates `statusApi` (https only) into a flat object: base URL, environment, credential target, timeouts, retry, verify, parallel pushes, push gap, return-to-open names, tender auto-accept, `SystemPlanId`, the status map. |
| `Get-StatusApiToken` | `$Settings, $Token` | Explicit, env `TMS_STATUS_API_TOKEN`, Credential Manager, prompt (cached). |
| `Test-StatusApiTokenAvailable` | `$Settings` | Resolvable without prompting. |
| `New-StatusApiEnvelope` | `$Operation, $SystemLoadId, $SystemPlanId, $CarrierCode, $TenderAcceptedBy, $ReturnToOpenElement, $ReturnToOpenOperationName, $AutoAcceptControl` | The three SOAP bodies, CRLF-joined, byte-faithful to the contract; `AutoAcceptControlEnumVal` after `LoadTenderData`; throws for an accept without a carrier or a return-to-open without a plan id. |
| `Get-SoapFaultText` | `$Body` | The whole body when it contains a `<Fault>` element (namespace-agnostic regex, never an XML parse). |
| `Test-SoapUserException` | `$Body` | `userException` means understood and rejected: never retried. |
| `Invoke-StatusApiRequest` | `$Url, $Body, $Token, $TimeoutSec, $HttpInvoker` | Exactly one POST (TLS 1.2, UTF-8 bytes, Basic header, empty `SOAPAction`, `application/xml`); recovers the body from an HTTP error response; never throws. |
| `Invoke-StatusApiOperation` | `$Operation, $SystemLoadId, $Settings, $Token, $ShipmentNumber, $SystemPlanId, $CarrierCode, $TenderAcceptedBy, $HttpInvoker, $CarrierReader, $Logger, $Config` | One operation with retry: resolves the carrier for an accept (failure = a failed result, not an exception), builds the envelope, calls, checks for a fault regardless of HTTP code, logs every attempt without the token, retries only transients with backoff. Returns a result object. |
| `Invoke-ProcessTender` / `Invoke-ProcessTenderAccept` / `Invoke-ProcessLoadReturnToOpen` | | One wrapper per operation. |
| `Get-SystemLoadId` | `$ShipmentNumber, $LoadIdReader, $Config, $Settings, $Sleeper` | Polls the reader until a load id appears (the ADD is asynchronous); throws "the ADD did not process" on timeout and "ambiguous" on more than one. |
| `Resolve-CarrierCode` | `$SystemLoadId, $ShipmentNumber, $CarrierCode, $CarrierReader` | Explicit value or the load's own row; no default, no fallback; a null column throws. |
| `New-LoadDbReaders` | `$Config, $HarnessRoot, $Password, $QueryInvoker` | Builds the six reader scriptblocks without closures (registry id baked into an unbound block); resolves the password once up front; `$null` when no load database; throws when half-configured. |
| `Read-LoadFacts` | `$ShipmentNumber, $SystemLoadId, $FactsReader, $LegsReader, $LegDetailsReader` | Carrier, service, stops, legs, leg details; every reader in its own try/catch; never throws. |
| `Get-CaseChangeGroups` | `$Records, $FieldMap, $ChangeFacts, $Baseline` | The `changeFacts` groups whose fields differ between consecutive records. |
| `Format-ChangeFacts` | `$Facts, $Groups, $ChangeFacts` | The `alc=Y, dest=L1:... L2:...` cell. |
| `Format-LoadFacts` | `$Facts` | `WENL T-DRY, 2 leg(s), 3 stop(s)`. |
| `Get-LoadDbReaderServer` | `$Set` | The set's DbQuery server, started on first use; `$null` after a failed start (one-shot fallback). |
| `Invoke-LoadDbReaderQuery` | `$Set, $Sql, $Binds` | One statement; restarts a dead server once; never hides a statement error. |
| `Close-LoadDbReaders` | `$Readers, $Id` | Stops the server; safe twice. |
| `Get-LoadDbReaderSecret` | `$Id` | The resolved password for a worker runspace. |
| `Read-ShipmentStatusName` | `$ShipmentNumber, $Settings, $StatusReader` | One read decoded by name; `UNVERIFIED` / `NOT FOUND`. |
| `Invoke-LoadDbReader` | `$Id, $Kind, $Arg` | The body of every reader: `LoadId`, `Status` (ambiguity throws), `Carrier`, `Facts` (first three columns by position), `Legs` (LIKE + shape filter, sorted), `LegDetails` (whole rows). |
| `Wait-ShipmentStatus` | `$ShipmentNumber, $TargetStatus, $Settings, $StatusReader, $Sleeper, $WaitingStatuses` | The database poll; an unexpected status fails by name on the first poll (315 as a rejection); timeout fails with the last seen; no reader = `UNVERIFIED`. |
| `Wait-StatusChangeAfterModify` | `$ShipmentNumber, $RequiredStatus, $Settings, $StatusReader, $Sleeper` | Observe only; stops when the status leaves the pushed one. |
| `Get-StatusIdEntry` / `ConvertFrom-StatusId` / `ConvertTo-StatusId` / `Get-SettableStatuses` / `Get-StatusDescription` | `$Settings, ...` | The map helpers; `UNMAPPED(<id>)` for an unknown id; `TENDER_REJECTED (315, LL TNDR REJ - Tender Rejected)`. |
| `Get-StatusSkipDecision` | `$MsgType, $SideKey, $Blocked` | ADD never skipped; a MODIFY kind skipped when its case is blocked. |
| `Set-ShipmentStatus` | `$ShipmentNumber, $TargetStatus, $Settings, $SystemLoadId, $SystemPlanId, $CarrierCode, $Token, $LoadIdReader, $StatusReader, $CarrierReader, $HttpInvoker, $Logger, $Sleeper, $Config` | The orchestrator: PLANNED verified without a call; load id resolved; carrier resolved up front for an accept; the ladder walk with skip / early-arrival / overshoot-by-name; every step verified by the poll. Returns a result object, never throws on a service failure. |

### 21.C `lib/Xlsx.Common.ps1` - the workbook writer (12 functions)

| Function | Parameters | What it does |
|---|---|---|
| `Get-XlsxColumnName` | `$Index` | 1 -> A, 27 -> AA. |
| `ConvertTo-XlsxXmlText` | `$Text` | Escapes `& < >`, drops XML-invalid control chars, encodes CR as `&#13;`. |
| `ConvertTo-XlsxXmlAttribute` | `$Text` | Plus `&quot;`. |
| `Get-XlsxSafeSheetName` | `$Name` | Strips `[]:*?/\`, 31 chars. |
| `Get-XlsxStyleId` | `$Style` | `default 0, header 1, pass 2, fail 3, warn 4`; unknown throws. |
| `New-XlsxCell` | `$Value, $Style` | A styled cell, validated at build time. |
| `Resolve-XlsxCell` | `$Cell` | Unwraps a styled cell. |
| `ConvertTo-XlsxCellXml` | `$Ref, $Value, $StyleId` | Numeric types as `<v>`, everything else inline string with `xml:space="preserve"`; a styled empty cell still paints. |
| `ConvertTo-XlsxCellText` | `$Text` | Wrapper. |
| `ConvertTo-XlsxSheetXml` | `$Header, $Rows, -AutoFilter` | Defuses the comma trap, derives widths (8-60), frozen bold header, `autoFilter` after `sheetData`. |
| `New-XlsxWorkbook` | `$Path, $Sheets` | Content types, rels, workbook, styles (fills from index 2), one sheet part each; `.tmp` then move. |

### 21.D `Send-Payloads.ps1` - the sender

Parameters: `-ConfigPath`, `-OutRoot`, `-RunId`, `-RunDir`, `-DryRun`,
`-Resume`, `-Only`, `-SkipStatusPush`, `-SystemLoadIdCsv` (manual load-id
override, `LegacyShipNum,SystemLoadId`), `-StatusToken`, `-LoadDbPassword`,
`-MsgTypes` (the two-phase switch), `-SkipIdCheck` (the deliberate override
of guardrail 13), `-CancelFlag` (a hashtable with `Cancelled`, checked
between messages).

| Function | Parameters | What it does |
|---|---|---|
| `Get-ManifestPhase` | `$row` | `Phase` column (ADD / SETUP / MODIFY), derived for older manifests. |
| `Get-AllSetupClosers` | `$Rows` | The highest-Seq SETUP row of every case that has setup rows and no MODIFY-phase row - its "last MODIFY" for the after-MODIFY read. |
| `Test-Cancelled` | | Reads the cancel flag; sets `$script:cancelled`. |
| `Send-ManifestMessage` | `$row` | In order: already-OK skip (`-Resume`); status skip list (`Get-StatusSkipDecision`, logs `SKIPPED`, counts failed); missing file (throws for an ADD); the SHA-256 hash gate; DryRun; `Send-MqPayload` with a runlog row. Returns `SENT`, `SKIP`, `GATED`, `DRY` or `FAIL`; a failed ADD throws (guardrail 6). |
| `Get-SettleSeconds` | `$SentCount` | `addSettleSeconds` for one message, `batchSettleSeconds` for more. |
| `Get-QueueSettleFloor` | `$Key, $Queues` | The largest configured per-queue minimum among the queues. |
| `Get-AddSettleFloor` / `Get-ModifySettleFloor` | `$Queues` | `addSettleMinimumByQueue` / `modifySettleMinimumByQueue`; only ever raise. |
| `Get-QueueSettleFloor -Key addSettleByQueue` | `$Queues` | the queue's OWN settle after the ADDs (Azure route 95, 2026-11-05); replaces the single-test value and the regression floor, never a setup settle. |
| `Test-SingleTestRun` | | Exactly one case in the whole manifest. |
| `Get-RegressionFloorSeconds` | | `regressionMinimumSeconds` unless a single test. |
| `Get-SingleTestSettleSeconds` | | `singleTestSettleSeconds` for a single test, else -1. |
| `Get-SetupGapSeconds` | | `setupGapSeconds`, else the batch settle. |
| `Read-StatusName` | `$Ship` | `Read-ShipmentStatusName` with the run's readers. |
| `Get-CaseChangeLabels` | `$Row` | Memoised per case: reads every payload of the case from the whole manifest and diffs consecutive records through `Get-CaseChangeGroups`. |
| `Write-CaseOutcome` | `$Row, $AfterAdd, $Result` | Records one push the same way for the sequential and parallel paths: `Read-LoadFacts`, `Format-ChangeFacts`, the `status-results.csv` row, the load-id map, the skip list on failure, `pushFailed`. Returns the regression row. |
| `Get-KnownLoadId` | `$Row` | From `status-results.csv`, the override map, or one reader call - for the after-MODIFY facts read only. |
| `$statusWorkerScript` + `Invoke-ParallelStatusPush` | `$Rows, $Workers` | The runspace-pool path: each worker dot-sources the libs, builds its own readers from the pre-resolved password, calls the same `Set-ShipmentStatus`; the main thread drains results through `Write-CaseOutcome`. Ships with one worker. |

The flow itself is Part 9.5 and 9.7.

### 21.E `Generate-Payloads.ps1`, `Test-Payload.ps1`, `Verify-Ids.ps1`

`Generate-Payloads.ps1` parameters: `-ConfigPath`, `-ScenarioCsv`,
`-FieldMapPath`, `-TemplatesDir`, `-OutRoot`, `-StateDir`, `-RunId`, `-Only`,
`-Statuses`, `-Queue`.

| Function | Parameters | What it does |
|---|---|---|
| `Get-ConfigFieldDefaults` | `$Section` | `fieldDefaults` / `fieldDefaultsAdd` / `fieldDefaultsModify` as pairs, skipping `_` keys. |
| `New-RecordFromBaseline` | `$Baseline, $FieldPairs, $TokenMap, -AllowInvalidDates` | Resolves tokens (last write wins, order kept for the proof), runs the date rule, writes every field, applies `derivedFields` (written only when the value differs, and then listed in `AppliedFields`), asserts the record length (guardrail 1). Returns `@{ Record; AppliedFields }`. |

`Test-Payload.ps1` (`-ConfigPath`, `-FieldMapPath`, `-TemplatesDir`,
`-OutRoot`, `-RunId`, `-RunDir`) defines no functions; its flow is Part 9.3.

`Verify-Ids.ps1` (`-Mode PreFlight|PostRun`, `-ConfigPath`, `-OutRoot`,
`-RunId`, `-RunDir`, `-Ids`, `-ResultsCsv`, `-DbPassword`) defines no
functions; its flow is Part 9.4 and 9.8. Roles in its result file: `ADD`,
`MODIFY_ONLY`, `TMS`.

### 21.F `Publish-RunReport.ps1`

Parameters: `-ConfigPath`, `-OutRoot`, `-RunId`, `-RunDir`, `-ReportDir`,
`-FromJournal`.

| Function | Parameters | What it does |
|---|---|---|
| `Get-MsgOf` | `$Group, $Type` | The group's message of that kind. |
| `Get-StepCell` | `$Msg` | `-`, `PROOF <result>`, `NOT SENT`, `OK` or the send status, styled. |
| `Get-VerifyFor` | `$ShipNum` | Verify rows for an id, matching with or without the prefix. |
| `Get-StatusFor` / `Get-AfterModifyFor` | `$ScenarioId, $QueueLabel, $Status` | The push row / the last after-MODIFY row for a case (matched on status because the same scenario is pushed to several). |
| `Get-CarrierServiceText` | `$Obj` | `WENL T-DRY`. |
| `Get-CaseLabel` | `$Row` | `TestCaseId` or derived. |
| `Get-Meta` | `$Name` | A field of the journal's `meta` line. |

Journal line types: `meta` (environment captured at collection so
`-FromJournal` months later still says where the run went), `case`,
`status`, `afterModify`, `verify`.

### 21.G `tools/Import-ScenarioSheet.ps1`

Parameters: `-SheetPath`, `-SheetName`, `-SheetGroups`, `-NormalFlowSheets`
(`Sheet1`), `-OutPath`, `-Queue` (`WM`), `-StartNumber`, `-AddPickupDay` (0),
`-AddDeliveryDay` (7), `-ModifyShiftDays` (2), `-PullDatePickupTime`,
`-DateChangePickupTime` (120000), `-DateChangeDeliveryTime1/2`
(060000/060100), `-SheetDateOffsets` (`DESTINATIONS`), `-StopAddAction`
(`MODIFY`), `-SetupWithAdd`, `-SetupAllOn` (empty), `-NormalFlowOn`
(`*LOAD*SEQUENCE*`), `-OriginTestDestinations` (`21200->30500`,
`10275->30500`, `10261->21200`), `-LaneRules` (`*PDRY*` -> BLDV / BV /
21200), `-Force`.

| Function | Parameters | What it does |
|---|---|---|
| `Read-ZipEntryText` / `Get-XlsxSheetNames` / `Read-XlsxSheet` / `ConvertTo-ColumnIndex` / `Get-Cell` | | A minimal xlsx reader: workbook rels, shared strings, inline strings, cell values; no Excel. |
| `ConvertTo-Ascii` | `$Text` | Curly quotes straightened, non-ASCII to `?` (5.1 reads a BOM-less `.ps1` as ANSI). |
| `ConvertTo-ScenarioSlug` | `$Name` | `S<nn>_<SLUG>`'s slug. |
| `ConvertTo-StatusList` | `$Text` | "Tendered , Tender Accepted" -> `TENDERED;TENDER_ACCEPTED`; blank or `.` -> all. |
| `Get-DateKind` | `$TestName, $WhatChanges` | `pull`, `datetime` or `none`. |
| `Test-OriginChangeRow` | `$TestName, $WhatChanges` | Name says "origin". |
| `ConvertTo-CsvCell` | `$Value` | CSV quoting. |
| `Get-FieldValue` / `ConvertTo-SpecValue` | `$Record, $Name` / `$Name, $Raw` | Read a field; keep right-justified values whole, strip only the pad of left-justified ones. |
| `Get-DayToken` | `$Days` | `{{TODAY+N}}`. |
| `Get-UnmappedOffsets` | `$A, $B` | Differing offsets not covered by any field-map field - the "fail the row with the offset" rule. |
| `Get-ChangedFields` | `$From, $To, $Exclude` | `FIELD=value` for every compare field that differs. |
| `Test-SheetMovesDates` | `$From, $To` | Any of the four date fields differs. |
| `Get-MessageParts` | `$Text, $What` | Record (length must equal the baseline's), Action, ship id from a pasted payload. |

Per-row flow: parse the ADD and the MODIFY chain (left to right, a gap 
throws); derive the sequence; apply origin-destination replacement and lane
rules to the records before diffing; detect stop-adds by a new
`LOAD_SEQ_130` and count leading ones as setup (unless the row is normal
flow by sheet or by name); refuse unmapped bytes; apply the date policy at
the first non-setup MODIFY; on an offsets sheet keep each message's day
offsets; build the specs; decide `allow_invalid_dates`; number or replace;
inherit statuses and description on a replacement; write the line; print
the report; round-trip the CSV through the loader.

### 21.H `ui/Start-Harness.ps1`

Parameters: `-RepoRoot`, `-ConfigPath`, `-ScenarioCsv`.

| Function | Parameters | What it does |
|---|---|---|
| `Get-SelectedQueue` | | The queue name behind the combo. |
| `Update-EnvBanner` | | Rewrites the banner for the selected queue. |
| `Write-UiLog` | `$Text` | Appends to the log pane, verbatim. |
| `Update-ScenarioList` | | Rebuilds the checklist from the filter, preserving ticks. |
| `Get-SelectedScenarioIds` | | Ids of the ticked rows. |
| `Start-Work` | `$Phase, $RunId, $Only, $StatusOverride, $Queue` | Resets the shared state, starts the STA runspace with `$workScript`, freezes the queue box, starts the timer. |
| `Stop-Work` | | Stops the timer, `EndInvoke`, disposes; re-enables Run; thaws the queue box only when not waiting at the gate. |
| `Update-Progress` | | Pass/fail counts from `runlog.csv` each tick. |
| `Show-ManualSteps` / `Hide-ManualSteps` | `$RunId` | The red notice and the red gate checkbox; never keeps the gate shut on a read failure. |
| `Update-ModifyGate` | | `Send MODIFY` = `AddDone` and ticked and not running
| `$workScript` | `$Sync, $RepoRoot, $Opts` | The runspace body: the ADD phase (generate, prove, PreFlight, send ADDs) or the MODIFY phase (send MODIFYs, PostRun), then the report; output captured with `6>&1` onto the queue. |

### 21.I `Quick-Test.ps1` and the other scripts

**`Quick-Test.ps1`** (self-contained). Parameters cover what to send
(`-ShipmentId`, `-Count`, `-DelaySeconds`, `-Queue`, `-BothQueues`,
`-Matrix`), every domain field (`-Origin`, `-Destination`, `-PickupDate`,
`-DeliveryDate`, `-NonAlc`, `-SameDayBeer`, `-ShippingMode`, `-Commodity`,
`-Pdcn1..4Units/Pieces`, `-MessageDate`, `-SecondNum`, `-Num111`,
`-Status122`, `-Code217`, `-StatusText226`), ADD-only and MODIFY-only
variants (`-Add*`, `-Modify*`), `-ModifyShipmentId` (the never-added shape),
`-Raw` / `-AddRaw` / `-ModifyRaw`, `-AllowInvalidDates`, `-KeepBaselineDates`,
`-PickupInDays` (7), `-DeliveryAfterPickupDays` (2), `-NoSend`, `-NoCheck`,
`-CheckOnly`, `-CheckAfterSeconds` (60), `-DbPassword`, `-ConfigPath`,
`-OutDir`, `-StateDir`.

| Function | What it does |
|---|---|
| `Invoke-Native` | The script's own native wrapper with the BOM fix. |
| `Get-QtLogSetting` / `Get-QtTruncated` / `Write-QtLog` | Its own logging. |
| `Get-QtCredManPassword` | Its own Credential Manager read. |
| `Set-Field` / `Add-Overrides` | Its own byte editor and `FIELD=VALUE` parser. |
| `Write-DateIssue` / `Test-FutureDate` | The date rule. |
| `Format-Units` / `Format-Pieces` | Units x10 into six digits; pieces into three. |
| `Get-AutoId` | The shared watermark (`state/next_id.txt`), burned before use; absorbs a legacy `quick-next-id.txt`. |
| `Get-ClassDir` | `transportPaths.javaClassDir`. |
| `Invoke-DbCheck` | The PCS check, or the SQL to run offline. |
| `New-Payload` | Stamps both ship numbers, applies fields in order, asserts the length, wraps the envelope. |
| `Send-One` | Classpath by path rule, `MqPut`, refuses `*PR*`. |

**`Set-ShipmentStatus.ps1`** (`-ShipmentNumber`, `-TargetStatus`,
`-ConfigPath`, `-SystemLoadId`, `-SystemPlanId`, `-CarrierCode`, `-Token`,
`-LoadDbPassword`, `-WhatIfEnvelope`): builds the readers, prints the plan,
previews the envelopes without sending (`-WhatIfEnvelope` with placeholders
rather than invented values), or drives the status and prints every call and
fault body verbatim; closes the readers in `finally`; throws on failure.

**`New-ShipmentIds.ps1`** (`-Count`, `-ConfigPath`, `-StateDir`,
`-ResultsCsv`, `-SkipDbCheck`, `-DbPassword`): `Write-Pool` merges unique
ids into `state/id-pool.txt`; `New-CandidateIds` draws from the band below
the watermark; up to five rounds of `Invoke-DbCheckJava`, or the offline
candidates + SQL + read-back path.

**`Import-Sample.ps1`** (`-SamplePath`, `-Kind Auto|Add|Modify`,
`-TemplatesDir`, `-OutPath`, `-NoWrite`): strict UTF-8 read, action from the
envelope, record by regex, sanity peeks at the ship numbers and origins,
backs up the old baseline, writes the new one.

**`Show-Record.ps1`** (`-RecordPath`, `-PayloadPath`, `-FieldMapPath`,
`-TemplatesDir`, `-Field`, `-Ruler`, `-RulerWidth`, `-PassThru`): every
field's value with spaces as middle dots, cross-field checks (ship numbers,
origins, dates parse, 139 slots coherent), an offset ruler. `Show-Value`,
`Get-F`.

**`Report-ShipmentIds.ps1`** (`-ConfigPath`, `-OutRoot`, `-StateDir`,
`-OutFile`, `-CheckDb`, `-DbPassword`): every id ever used, from batch
manifests and Quick-Test filenames, with sent/failed counts and an
`EXISTS` column from the database; `Add-Use` accumulates per id per source.

**`Install-DbCheck.ps1`** (`-ClassDir`, `-Force`) and
**`java/Bootstrap-AVD.ps1`** (`-ClassDir`, `-ConfigPath`, `-Force`,
`-VerifyClasspath`): decode the embedded base64 class, validate `CAFEBABE`
and major version 50 (`Test-ClassBytes`), leave a valid class alone;
`-VerifyClasspath` lists the `com.ibm.mq` jars and warns if `connector.jar`
is missing.

**`java/Build-Embed.ps1`** (`-Javac`, `-FromClasses`, `-BuildDir`): compiles
the three sources at `-target 1.6` (JDK 8-11), asserts the class version
(`Assert-Java6Class`), splices the base64 between the markers
(`Set-EmbeddedClass`) and re-decodes it to prove the splice byte for byte;
`DbQuery` is compiled to keep the promise honest but never embedded.

**Tools:** `New-SyntheticBaseline.ps1` (`Put` writes values into a 3341-char
space-filled builder; refuses to overwrite without `-Force`);
`Probe-LoadDb.ps1` (`-ShipmentNumber`, `-LoadId`, `-SampleRows`, `-Queue`;
identity, the four tables, key format, resolution to exactly one load, the
live status distribution, PLANNED candidates; never prompts, never writes);
`Probe-Schema.ps1` (recovers object names one character per query by using
`DbCheck` as an existence oracle over `ALL_TAB_COLUMNS`; `Test-Values`,
`Get-ObjectNames`, `Get-ColumnsOn`); `Probe-StatusApiOperation.ps1` (tries
candidate operation names with load id 0; refuses outside a test
environment); `Show-RecordDiff.ps1` (field-by-field before/after for a
payload or a whole run; bytes outside the map in red as "Test-Payload would
refuse this"); `Split-Samples.ps1` (one `<LegacyData>` block per file,
named `<source>_<nn>_<ACTION>_<ship>.xml`); `Validate-RawPayloads.ps1` (raw
bytes: record length, tabs, EOL, encoding, BOM, anomalies against the
majority).

### 21.J The Java sources

**`MqPut.java`** - `main` (every MQ class by `Class.forName`; sets
`MQEnvironment` host/port/channel/user; `MQQueueManager`, `accessQueue` with
`MQOO_OUTPUT + MQOO_FAIL_IF_QUIESCING`; `MQMessage.characterSet 1208`,
`format MQSTR`, `write(byte[])` of the raw file; `put`; prints `OK <msgid
hex>`; exit 2 on any error with the `connector.jar` hint on
`NoClassDefFoundError`), `readFile`, `toHex`.

**`DbCheck.java`** - `main` (`DbCheck <url> <user> <table> <column> <ids>`,
password from the first stdin line; `IN (?,...)` in chunks of 900 with
`setString` binds; prints `FOUND|MISSING <id>`; exit 2 on error).

**`DbQuery.java`** - `main` (one statement with binds, or `--serve`),
`runQuery` (the COLS/ROW/TRUNCATED/END protocol, `MAX_ROWS` 5000),
`open` (connect + `setReadOnly`), `serve` (password, `READY`, `Q` request
lines, `ERR` on failure, `QUIT`/EOF ends; `isValid(3)` before each query
with reconnect), `splitTabs`, `unescape`, `escape`, `isReadOnlySql` (single
`SELECT`/`WITH`, comments stripped, no `;`; refused statements exit 3).

### 21.K `fieldmap.csv`, every row

Columns: `field, offset, length, justify, pad, verified, notes`. L pads right
with spaces; R pads left with `0`.

| Field | Off | Len | J | Verified | Notes |
|---|---|---|---|---|---|
| SHIP_NUM_A | 2 | 8 | R | YES | shipment number, occurrence 1 of 2 |
| SECOND_NUM | 10 | 8 | R | YES | varies per shipment; meaning unknown |
| SHIP_NUM_B | 18 | 8 | R | YES | must match SHIP_NUM_A |
| ORIGIN_1 | 27 | 4 | L | YES | origin, space-padded |
| ORIGIN_2 | 31 | 4 | L | YES | must match ORIGIN_1 |
| DESTINATION | 40 | 5 | R | YES | 5-digit |
| PICKUP_DATE_1 | 49 | 8 | L | YES | pickup earliest |
| PICKUP_TIME_1 | 57 | 6 | L | YES | its HHMMSS |
| PICKUP_DATE_2 | 63 | 8 | L | YES | pickup latest (corrected 2026-09-03) |
| PICKUP_TIME_2 | 71 | 6 | L | YES | |
| DELIVERY_DATE_1 | 77 | 8 | L | YES | delivery earliest (corrected 2026-09-03) |
| DELIVERY_TIME_1 | 85 | 6 | L | YES | |
| DELIVERY_DATE_2 | 91 | 8 | L | YES | delivery latest |
| DELIVERY_TIME_2 | 99 | 6 | L | YES | one minute after DELIVERY_TIME_1 in the samples |
| NUM_111 | 111 | 6 | R | YES | was length 8; 117-118 are spaces |
| STATUS_122 | 122 | 4 | L | YES | `PTNN`; P -> D on commodity changes |
| SHIP_MODE_1 | 123 | 1 | L | YES | T or R |
| NON_ALC_FLAG | 126 | 1 | L | YES | Y non-alcoholic, N alcoholic |
| SAME_DAY_BEER_FLAG | 127 | 1 | L | UNVERIFIED | N in every sample |
| FLAG_129 | 129 | 1 | L | UNVERIFIED | 1 on the stop-adding MODIFY |
| LOAD_SEQ_130 | 130 | 3 | R | UNVERIFIED | stop sequence 001 / 002 / 003 |
| DATE_197 | 197 | 8 | L | YES | the pull date; derived from the pickup |
| TIME_205 | 205 | 6 | L | YES | the pull-date stamp's HHMMSS |
| CODE_217 | 217 | 2 | L | YES | two-letter origin code; does not follow an origin change |
| COMMODITY_CODE | 219 | 1 | L | YES | D / R (a slice of the equipment token) |
| SHIP_MODE_2 | 220 | 2 | L | YES | TT / RR (a slice) |
| COMMODITY_TEXT | 223 | 8 | L | YES | DRY / REEFER / DRYDRAFT (the service code's tail; 222 is `-`) |
| STATUS_TEXT_226 | 226 | 10 | L | SUSPECT-OVERLAPS | overlaps COMMODITY_TEXT; never written |
| PDCNn_SLOT | 242 + (n-1)*31 | 31 | L | YES | whole leg slot, n = 1..5; safe for any segment type |
| PDCNn_TYPE / CODE / SEQ / UNITS / DECIMAL / PIECES / END | slot +0 / +3 / +7 / +12 / +18 / +18 / +28 | 3 / 4 / 5 / 6 / 10 / 3 / 3 | L / L / R / R / L / R / L | YES | the 139 layout; units stored x10; pieces = the decimal's integer part; END is `141` |

---

## 22. The test suite

```
pwsh -NoProfile -File tests/Run-Tests.ps1            # all
pwsh -NoProfile -File tests/Run-Tests.ps1 -Filter 02,04
```

`tests/Run-Tests.ps1` never talks to MQ or a database. It builds a sandbox
under `$TEMP/harness-tests-<ticks>`: a fake MQ Explorer tree with a
directory-form `connector.jar` and a decoy jar that must not be picked up,
fake classes, a fake driver, and two stubs (`mqput-stub.sh`, which fails on
`FAIL.QUEUE` with an MQJE001 and otherwise returns a fixed message id, and
`dbcheck-stub.sh`, which reports ids ending in 7 as FOUND). The stubs are
`.sh`, which is why 9 tests fail on Windows; that is environmental. Three
configs are derived from `config.json` with every wait zeroed, the per-queue
minimums and `byQueue` entries emptied (the WM Azure SQL entry would put a
live database into a test run), the load database host blanked, and the id
band moved to `90000001`; the third has a production-looking queue manager.
On 2026-09-30 the suite is 297 checks.

| File | What it pins |
|---|---|
| `00-Baseline` | Every documented offset in the field map; the PDCN slot geometry; the baseline is 3341 chars, no BOM, no trailing newline, internally consistent; a coherent 139 slot by **shape** only; the envelope template's four tokens; `ADD   ` is six characters. |
| `01-Lib` | `Set-RecordField` padding and the throws (guardrails 2, 4); tokens (3); XML escape round trip; `Compare-RecordToBaseline`; offline SQL chunking; id reservation and the pool band; the classpath path rule and the decoy; **`yyyyMMdd`** and the rollover; the date rule with same-day allowed; field specs; BOM / newline detection; Gregorian digits under `ar-SA`; entity refusal; a baseline with a newline refused; run-log columns; **no `$PSScriptRoot` in any `param()`**; manual steps; JDBC URL spelling per engine; `Resolve-HarnessConfigForQueue` against the shipped config (WM gets Azure SQL, ASB/LA untouched, templates ignored); source assertions on how Verify-Ids and Send-Payloads use the resolver. |
| `02-Generate` | The full matrix with counts derived from the registry; sheet-shaped rows (PDRY at two statuses, S26 MODIFY-only, swaps with MODIFY2); one case per status with its own id; WM only; the never-added, double and triple MODIFY shapes from the fixture; clean bytes and the right Action; the shipped setup shape (S28 ADD;SETUP;MODIFY;MODIFY, S27 and S39 normal flow, no stop-add anywhere); ship numbers at both offsets; dates only in the date windows; `DATE_197` derived and listed; every ADD today / today+7; exactly which rows move the pickup; the pull-date and date-and-time policies byte for byte; the blank slot shape; the guardrail CSVs (5, 4, 3, 2, past date, bad columns, unknown queue). |
| `03-TestPayload` | The proof passes a clean run; a byte outside an intended field fails with `offset 130`; a trailing newline, a BOM, a length change, a trimmed `ADD`, a missing file each fail. |
| `04-Send` | Guardrails 7, 8, 9, 10, 6; manifest order and message ids; the hash gate; the production refusal; `-Only` with an unknown id. |
| `05-VerifyIds` | Offline SQL with prefixed ids; PostRun with a read-back; PreFlight failing on an existing id; the JDBC stub; `ExpectedStatus=ABSENT`; conflicting expectations. |
| `06-NewShipmentIds` | Ids below the band; the stub drops FOUND ids; the offline two-step; merging. |
| `07-ImportShow` | Byte-exact import incl. entities and space runs; ADD auto-detect; backup; non-UTF-8 refused; Show-Record catches a broken origin pair and a bad date, survives a truncated record, rejects `-RulerWidth 0`. |
| `08-QuickTest` | Generation side: dates, times, `DATE_197`, units/pieces, both slots, six-char ADD, `-Modify*`, `-Raw`, the never-added pair, the shared watermark, legacy file absorbed, `-CheckOnly` SQL. |
| `09-Java` | The Java 6 lint over the sources; reflection and `write` in MqPut; `CHUNK = 900` and `readLine` in DbCheck; `isReadOnlySql`, `setReadOnly`, exit 3 and the `END` marker in DbQuery; the installers validate major 50 and leave a valid class alone; optional `javac -target 1.6` compile. |
| `10-FieldMapLoader` | Loader failures name the row and line and happen before any id is burned; every registry column's rules (statuses, enabled, sequences, gaps, setup / stop-add validation, widths after token resolution); the shipped CSV loads clean. |
| `11-RoundTrip` | All 75 raw payloads re-emit byte for byte (self-skips without the data); every generated scenario differs from the baseline only inside its applied fields. |
| `12-Report` | The OpenXML writer (column names, parts, inline strings with `xml:space`, `&#13;`, the comma trap, named styles and reserved fills, widths, autofilter order, duplicate sheets); the report on a real run folder (journal, sheets, no Comparison for one side, Comparison for BOTH, `-FromJournal`, a torn journal); a hand-built run (Results per case, Status After MODIFY as an observation, the facts columns, Errors verbatim, Summary per status). |
| `13-StatusApi` | The transition map; envelopes byte-faithful; `SystemPlanID` 9999 never the load id; **no default carrier anywhere**; faults on 200; retry policy; the token never logged; load-id errors; the poll (timeout, rejection by name, non-settable by name, `UNMAPPED`); the orchestrator walks (PLANNED verified, carrier up front, rejection stops the accept, 200 with no movement fails); run gating; config values (push gap, the waits, https only); auto-accept handling; `AutoAcceptControlEnumVal`; the WM ADD floor, the regression floor (four stage waits, never the push gap) and the WM MODIFY floor. |
| `14-UiWiring` | Every `.ps1` parses; the `.cmd` uses `-STA`; **the UI calls no core function**; `-Only`, `-Statuses`, `-Queue`; the two phases partition the manifest; rounds by kind; setups ride with the ADDs after the settle, never in the gate phase; `DELETE` rejected; the cancel flag stops at a boundary as CANCELLED; the manual-step notice and red checkbox; the log pane gets the extra height. |
| `15-LoadDb` | The shipped load-database settings; fallbacks and refusals; the key template; the DbQuery protocol parser (torn output refused); readers bind the key and return the first column; **readers work in an isolated runspace** (the closure bug); the two-phase skip list; the after-MODIFY observation; the batched flow; the facts and legs readers; the leg details and the seven change groups; the setup round and the single-test exemption after a setup; `Get-LoadDbShipmentPresence`; **guardrail 13**; the regression CSV lifecycle; `processLoadReturnToOpen` on the wire; push failures never close the gate; all-setup closers; the banner; MySQL and SQL Server settings, the connection string, the protocol from an `IDataReader`. |
| `16-ImportSheet` | The shipped CSV is byte for byte what the tool derives (self-skips without the workbook); the row shapes and policies in the shipped registry; synthetic workbooks: single rows, pull-date switches, two-stop rows under every switch combination, normal flow by sheet and by name, the replace rule with inheritance, origin destinations, sheet day offsets, three-MODIFY chains, a gap refused, **an unmapped byte refused with its offset**, lane rules. |

---

## 23. Glossary

| Term | Meaning |
|---|---|
| ADD / MODIFY / DELETE | The envelope `<Action>`: create, change, delete a shipment. DELETE is out of scope. |
| ASB | `PCS.WM.I2.PAYLOAD_ASB`, the Azure Service Bus route; where most matrix runs since 2026-09-14 went. |
| AVD | Azure Virtual Desktop, the locked-down machine the harness runs on. |
| Baseline | `templates/record-baseline.txt`, the real MODIFY record every generated record starts from. |
| Case / test case | One scenario at one status on one queue side: `S03_PULL_DATE@TENDERED`. |
| Changes cell | What the case changes, as TMS holds it, only for the groups the case's payloads touch. |
| DD | "Different destination", the two-stop rows S28-S39 from the `DESTINATIONS` sheet. |
| DbCheck / DbQuery | The Java existence check (PCS) and the Java row reader (TMS). |
| Facts | Carrier, service, stops, legs read from TMS after the push and after the MODIFYs. |
| Gate | The UI checkbox between the ADD phase and Send MODIFY. |
| LA / WM | The queue labels (legacy WebMethods / Azure Logic Apps). The names read backwards and are confirmed. |
| Ladder | `PLANNED -> TENDERED -> TENDER_ACCEPTED`, walked by `Set-ShipmentStatus`. |
| Leg | A `SHPM_T` row `S<id>_<n>_1`; one per destination. |
| Load id | `LD_LEG_T.LD_LEG_ID`, the TMS `SystemLoadID`. |
| Manifest | `out/<RunId>/manifest.csv`, one row per message. |
| Normal flow | ADD, status push, then every MODIFY in the MODIFY phase. |
| PCS | The integration message log database (ORAT). |
| PDCN | A leg slot in the record (31 chars from offset 242, stride 31). |
| PDRY / RDRY | Rows whose service code is `P-DRY` / `R-DRY` (the `BLDV -> 21200` lane). |
| Proof | `verify-payloads.csv`, written by `Test-Payload`. |
| Pull date | The stamp at 197 (`DATE_197` + `TIME_205`). |
| Regression CSV | `results/<stamp>.csv`, the owner's review file with `PassFail`. |
| Regression run | A manifest with more than one test case; the full matrix is 135. |
| Setup message | A stop-add MODIFY sent in the ADD phase before the push. |
| Single test | The UI mode and any manifest with exactly one test case. |
| Status after ADD / after change / after MODIFY | The three status reads per case. |
| Stop-add | A MODIFY that introduces a new `LOAD_SEQ_130`. |
| TMS | Blue Yonder / JDA Transportation Management System; two test instances are involved (Oracle TS1 and the Azure SQL one behind WM). |
| TS1 | The TMS test endpoint `abus-tms-mulews-ts1.jdadelivers.com`. |
| Watermark / pool | The two id sources under `state/`. |

---

*End of document.*
