# Runbook - moving to the AVD, setup, and daily use

Everything here assumes the locked-down AVD: Windows PowerShell 5.1, no admin,
MQ Explorer 7.5 as the only MQ software. All scripts are 5.1-compatible.

## 1. Getting the folder onto the AVD

1. **Zip the folder first, transfer the zip, extract on the AVD.** Never copy
   the text files individually through mail/webforms - some channels re-encode
   or convert line endings, and in this project a changed byte is a corrupted
   payload. A zip preserves bytes exactly.
2. Before zipping, delete the machine-local dirs: `out/` (old runs) and
   `state/` (the Mac's id watermark - the AVD must grow its own). `java/build/`
   can go too; the compiled classes are embedded in the installers.
3. On the AVD, **unblock the zip before extracting**
   (`Unblock-File .\test-bot.zip`), otherwise Windows stamps
   mark-of-the-web on every extracted file and you get the "Run once" security
   prompt on each script. If you forget:
   `Get-ChildItem -Recurse -File | Unblock-File` inside the folder.
4. Put the folder somewhere that survives the session. **AVD profiles may be
   non-persistent** - if the folder (or just `state/`) vanishes, the id
   watermark resets and previously used shipment ids would be handed out
   again. See "Keep in mind" below for the safety nets.
5. You use `powershell.exe` on the AVD (5.1), not `pwsh`. If execution policy
   complains: `powershell -ExecutionPolicy Bypass -File .\Quick-Test.ps1 ...`

The `tests/` folder is dev-side only (pwsh 7 + POSIX stubs); it will not run
on the AVD and doesn't need to.

## 2. One-time setup on the AVD

### a. Install the transport classes

```powershell
cd java
.\Bootstrap-AVD.ps1 -VerifyClasspath    # installs MqPut.class + checks jars/JRE
cd ..
.\Install-DbCheck.ps1                   # installs DbCheck.class
```

- `-VerifyClasspath` lists every jar matching the com.ibm.mq PATH rule and
  confirms `connector.jar` is found - if it is missing, the first put dies
  with `NoClassDefFoundError`, so check this now.
- If the AVD still has the `MqPut.class` from the already-successful put,
  Bootstrap leaves it alone (that class is proven; `-Force` overwrites).

### b. Replace the synthetic baseline - THE critical step

`templates/record-baseline.txt` in this folder is **synthetic**: offsets are
right, data is not. Do not send real tests from it.

```powershell
.\Import-Sample.ps1 -SamplePath <a real MODIFY payload .xml>
.\Show-Record.ps1            # verify every field lands where it should
.\Show-Record.ps1 -Ruler     # full offset ruler if something looks off
```

- Get the sample by saving a real payload from MQ Explorer / your 29-payload
  spreadsheet exports, unmodified - Import-Sample refuses non-UTF-8 files and
  entities it can't decode rather than guessing.
- Check the `UNVERIFIED` rows of `fieldmap.csv` against what Show-Record
  displays (NUM_111, STATUS_122, SHIP_MODE_1/2, SAME_DAY_BEER_FLAG,
  COMMODITY_*, CODE_217, STATUS_TEXT_226) and correct offsets/lengths there
  if needed - it's data, not code.
- If a real ADD differs structurally from a MODIFY:
  `.\Import-Sample.ps1 -SamplePath <real ADD.xml> -Kind Add`, and put any
  operation-semantics fields (UPDATE_FLAG etc., found by diffing a real
  ADD/MODIFY pair) into `config.json` -> `fieldDefaultsAdd`.

### c. Wire Oracle (recommended, but optional)

Find SQL Developer's driver and point config at it:

```powershell
Get-ChildItem 'C:\...\sqldeveloper' -Recurse -Filter 'ojdbc*.jar'
```

- Set `database.oracleJdbcJar` in `config.json`.
- If it's **ojdbc8 or newer** also set `database.javaExe` to SQL Developer's
  own `java.exe` (the MQ Explorer JRE is only Java 6).
- **No driver? Everything still works offline**: Verify-Ids/New-ShipmentIds
  emit a `.sql` file to run in SQL Developer; export the result grid as CSV
  and feed it back with `-ResultsCsv`. Quick-Test prints its query.

### c2. Wire the TMS load database (needed for any status push)

`config.json loadDatabase` already points at the TMS test instance
(`SUPPORT@64.26.227.46:1521`, SID `ABIQATM`) and reuses the driver and JRE
from step c. The only thing to add is the password, once:

```powershell
cmdkey /generic:TMS_LOAD_DB /user:SUPPORT /pass      # prompts; stored in Credential Manager
.\tools\Probe-LoadDb.ps1 -ShipmentNumber <an 8-digit shipment that exists in TMS>
```

The probe is read-only. It must show the four tables visible, the
`SHPM_NUM` format matching `S<8 digits>_1_1`, and the shipment resolving to
**exactly one** load id with a status the map can name. If the key format it
prints differs, change `loadDatabase.shipmentKeyFormat` to match. Nothing
else needs configuring: `Set-ShipmentStatus.ps1` and `Send-Payloads.ps1` pick
the readers up from config.

### c3. The WM queue's own TMS - PCS.WM.I2.PAYLOAD lands in Azure SQL

Loads sent to `PCS.WM.I2.PAYLOAD` are processed by a DIFFERENT TMS from the
Oracle instance in step c2: an Azure SQL Database (SQL Server,
`bg18ts2tmdb`, read-only login `hu_ro_tmuser`, SQL Server authentication).
Proved 2026-09-30: WM single tests failed every status push with "no load
id found" while the loads sat in that database with load ids and status
305. `config.json loadDatabase.byQueue."PCS.WM.I2.PAYLOAD"` names it, and
everything that knows the run's queue reads it instead of the Oracle TMS:
`Send-Payloads` (load ids, status polls, load facts, one connection per
run), `Verify-Ids` (the TMS side, per id's queue), `Probe-LoadDb -Queue`.
It is reached through .NET's SqlClient - no driver jar, no JVM, encrypted,
read-only intent. Only the password is outside the file, once:

```powershell
cmdkey /generic:TMS_WM_DB /user:hu_ro_tmuser /pass     # stored 2026-09-30; or $env:TMS_WM_DB_PASSWORD for a session
.\tools\Probe-LoadDb.ps1 -Queue PCS.WM.I2.PAYLOAD -ShipmentNumber <an 8-digit shipment sent to WM>
.\Verify-Ids.ps1 -Mode PostRun -RunId <a WM run>         # "loadDatabase: PCS.WM.I2.PAYLOAD -> sqlserver ..." then FOUND
```

The tables (`dbo.SHPM_T`, `LD_LEG_T`, `LD_LEG_DETL_T`, `ELMT_T`, `CARR_T`)
carry the same names as the Oracle TMS, so the queries, key formats and
columns are inherited unchanged.

**The status API of THAT TMS is JSON** (owner, 2026-10-05): the non-prod
Azure APIM `transportLoadUpdates` endpoint, under
`statusApi.byQueue."PCS.WM.I2.PAYLOAD"` with `protocol: json` and the
owner's request templates. It needs ONE secret outside the file, the APIM
subscription key, stored once (never pasted into chat or a file):

```powershell
cmdkey /generic:TMS_APIM_KEY /user:apim /pass                 # or $env:TMS_APIM_KEY for a session
.\Set-ShipmentStatus.ps1 -ShipmentNumber <ship> -TargetStatus OPEN -Queue PCS.WM.I2.PAYLOAD -WhatIfEnvelope   # prints the JSON bodies, sends nothing
.\Set-ShipmentStatus.ps1 -ShipmentNumber <ship> -TargetStatus OPEN -Queue PCS.WM.I2.PAYLOAD                   # one real push, verified in the WM database
```

A WM run then prints `status : pushing to required_status via APIM-NONPROD
[json] (https://apim-tms-non-prod...)` under its header and the pushes are
verified by the `CUR_OPTLSTAT_ID` poll exactly as on TS1. A non-2xx answer
is recorded with its body verbatim in `status-results.csv`. **Verified live
2026-10-05 evening:** OPEN, TENDERED and TENDER_ACCEPTED each reached on a
WM load through this path and confirmed by the database poll (TODO has the
loads and timings). If the key is missing, a run stops BEFORE its first
ADD with the `cmdkey` line above - nothing is sent. `tools/tms_load.py` is
a standalone Python CLI for the same four calls (Python 3 + `requests`,
not on the AVD).

The same `byQueue` shape exists on `database` (the PCS message log) for a
queue with its own message store - none is known for WM today.
### d. Smoke test, in order

```powershell
.\Quick-Test.ps1 -NoSend               # generate only; eyeball out\quick\...
.\Quick-Test.ps1                       # one real shipment to the LA queue
.\Quick-Test.ps1 -CheckOnly -ShipmentId <that id>   # did MSG_ID appear?
```

## 3. Daily use

### Interactive (one shipment at a time)

```powershell
.\Quick-Test.ps1 -ModifyOrigin STL                   # change one thing on the MODIFY
.\Quick-Test.ps1 -NonAlc N -Destination 30500        # plain switches hit both messages
.\Quick-Test.ps1 -BothQueues                         # LA + WM, separate id each
.\Quick-Test.ps1 -Queue PCS.WM.I2.PAYLOAD_ASB        # one shipment to the ASB queue (Quick-Test takes the full name, not the label)
.\Quick-Test.ps1 -Matrix -BothQueues                 # all origin x destination pairs
.\Quick-Test.ps1 -ModifyShipmentId 10459999          # never-added MODIFY shape
.\Quick-Test.ps1 -Raw "CODE_217=ZZ"                  # any mapped field, literally
```

### Batch (the whole scenario matrix, unattended)

```powershell
.\New-ShipmentIds.ps1 -Count 40                      # verified-absent id pool
.\Generate-Payloads.ps1                              # scenarios.csv -> out\<RunId>\
.\Test-Payload.ps1  -RunId <RunId>                   # REQUIRED - proves the payloads
.\Verify-Ids.ps1    -Mode PreFlight -RunId <RunId>   # REQUIRED - ids absent in PCS AND TMS; Send-Payloads refuses ADDs without it
.\Send-Payloads.ps1 -RunId <RunId> -DryRun           # walk it first
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD     # all ADDs, settle, push every case; writes results\<date-time>.csv
#   ...check the CSV (shipment id, load id, status after ADD, status reached), then:
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY,MODIFY2 -Resume   # all MODIFYs, settle, status after MODIFY into the same CSV
.\Verify-Ids.ps1    -Mode PostRun  -RunId <RunId>    # ADDed ids must now be shipments in TMS (the PCS log does not see the WM route)
.\Publish-RunReport.ps1 -RunId <RunId>               # the .xlsx
.\Report-ShipmentIds.ps1 -CheckDb                    # what was used, for what
```

Or the same through `ui\Start-Harness.cmd`, Regression mode: pick the queue
side in the **Queue** box (LA = legacy WebMethods, WM = Azure Logic Apps,
ASB = `PCS.WM.I2.PAYLOAD_ASB`, the Azure Service Bus route; the banner
follows it; headless equivalent `Generate-Payloads -Queue WM`), Send ADD, read
the CSV, tick, Send MODIFY. The `PassFail` column in the CSV is yours; the
harness never writes it and keeps whatever you type when it updates the file.

### Modify Non-SSM (the WRS / WMS families, 2026-10-06)

The second registry, `scenarios-nonssm.csv`, generated from the workbook's
`Modify Nonssm` sheet. Its ADDs land at OPEN by themselves; since
2026-10-08 every row runs at all four statuses (owner: "i want all
status"), pushed UP from OPEN - PLANNED is one `setLoadToPlanned` call on
the WM queue's APIM endpoint, TENDERED that plus the tender,
TENDER_ACCEPTED plus the accept, OPEN no call at all - each verified in
the WM load database, then the gate, the MODIFYs, the status after them.
The carrier is read from the load once it is PLANNED; a load that
`setLoadToPlanned` leaves without one fails its TENDER_ACCEPTED case by
name at PLANNED (nothing tendered). After the last MODIFY a non-SSM run
waits 250 s (`timing.afterLastModifySettleByFamily`, owner 2026-10-08)
before the status read, then PostRun and the report follow; the WM
queue's 150 s is for SSM runs.

```powershell
# regenerate the registry from a COPY of the workbook (the owner keeps it open);
# a missing family baseline (templates/record-baseline-wrs.txt / -wms.xml) is
# written from the sheet's first ADD of that family
Copy-Item .\scenarios-template.xlsx $env:TEMP\sheet.xlsx
.\tools\Import-ScenarioSheet.ps1 -SheetPath $env:TEMP\sheet.xlsx -SheetName 'Modify Nonssm' -OutPath scenarios-nonssm.csv -Force

.\Generate-Payloads.ps1 -ScenarioCsv scenarios-nonssm.csv -Queue WM   # row x status (20 cases); ids from state\next_id_wrs.txt / next_id_wms.txt
.\Test-Payload.ps1  -RunId <RunId>
.\Verify-Ids.ps1    -Mode PreFlight -RunId <RunId>   # each id checked with its family's TMS key (W<id>_1, R14<id>)
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD     # ADDs, the WM settle, then each case pushed up from OPEN and verified (OPEN: no call)
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY -Resume
.\Verify-Ids.ps1    -Mode PostRun  -RunId <RunId>
.\Publish-RunReport.ps1 -RunId <RunId>
```

In the window: the **Modify Non-SSM** button switches the test cases page
to that registry; **Run ADD + Push Status** (every ticked row at all four
statuses, as in Full regression), read the CSV, tick, **Send MODIFY**.
The mode is off (with the reason in the startup log) when the registry
file is missing. A single non-SSM case at one status is headless only:
`Generate-Payloads -ScenarioCsv scenarios-nonssm.csv -Only <id> -Statuses
<status>`.

### Never reusing a shipment id

Three independent nets, in the order they fire:

1. **`.\New-ShipmentIds.ps1 -Count <n>`** draws random ids from a band BELOW
   the watermark, asks Oracle whether each already exists, drops the ones that
   do, and writes the survivors to `state\id-pool.txt`. `Generate-Payloads`
   consumes that pool before falling back to the watermark. Run it first and
   the ids are screened before they are ever stamped into a payload.
2. **`.\Verify-Ids.ps1 -Mode PreFlight`** re-checks the whole run's ids
   immediately before sending and FAILS the run if any already exist.
3. **The watermark** (`state\next_id.txt`) only ever climbs, and ids are burned
   at allocation, so nothing is reissued even if a run fails.

Generation itself stays offline (guardrail 11) - the Oracle screening happens
in step 1 and step 2, never inside `Generate-Payloads`.

### What ids have been used, and for what

```powershell
.\Report-ShipmentIds.ps1              # every id -> scenario, queue side, msg types
.\Report-ShipmentIds.ps1 -CheckDb     # plus an EXISTS/absent column from Oracle
```

Covers both tools: batch runs via `manifest.csv` (scenario, description, queue
label, and whether each message actually reached MQ per `runlog.csv`) and
Quick-Test runs via the `<id>_<TYPE>.xml` filenames, which carry no scenario.
Writes `out\shipment-id-report.csv`. Anything marked **EXISTS** has landed in
the database and must never be issued again.

- Send refuses to run without a passing Test-Payload proof, and re-hashes
  every file before sending - if a payload changed since verification it
  stops. That is deliberate; regenerate instead of bypassing.
- A failed ADD stops the whole run. Fix, then `-Resume` (skips everything
  already OK). `-Only S04_ORIGIN` re-runs one scenario.
- **Adding a scenario = a row in `scenarios-template.xlsx`** (paste the real
  ADD and MODIFY payloads, one per cell - sheet `FILL IN HERE` for the
  same-destination cases, sheet `DESTINATIONS` for the different-destination
  chains of 2 to 5 MODIFYs, sheet `Sheet1` for a row that must run the
  NORMAL flow - ADD, status push, then its MODIFY(s) - whatever the switches
  say; a `Sheet1` row named like an earlier row REPLACES it, keeping its id,
  which is how the owner's new Load Sequence pair became `S27` on
  2026-09-29), then
  `.\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force`
  (reads all the sheets into one CSV; `-SetupWithAdd` is the shipped shape since
  2026-09-24 - a DD row's second stop goes out before the status push;
  **close the workbook in Excel first** - an open workbook is locked, or
  copy it and pass the copy with `-SheetPath`). Read its report: a NOTE is something to check, an
  ERROR names a byte the field map does not cover. The CSV columns it fills:
  `fields` (every message), `add_fields` / `modify_fields` /
  `modify2_fields`..`modify5_fields` (each a further MODIFY, stacking on the
  last), `modify_ship_id` (`NEW` = never-added shape), `delay_seconds`,
  `allow_invalid_dates`. Values may use `{{SHIPMENT_ID}}`,
  `{{SCENARIO_ID}}`, `{{TODAY+n}}`.
- The comparison is the deliverable: `out\<RunId>\runlog.csv` has
  `LegacyShipNum` + UTC timestamps precisely so it joins against Datadog CSV
  exports; each scenario's LA and WM sides differ only by shipment id.

## 4. Keep in mind

- **Whitespace is data.** Never open a payload or `templates/record-baseline*.txt`
  in an editor that might trim/reformat - actually, just never save them from
  an editor at all. Re-import with Import-Sample instead of hand-editing.
- `ADD` is six characters (`ADD` + three spaces). Everything enforces this;
  don't "fix" it.
- Use only the allowed values: origins `STL FCL OHCO CRTV`, destinations
  `30500 21200 40920 13733`, units/pieces `2400/20`. `LA`-the-origin is dead;
  it means `STL`.
- The date rule (future dates, delivery after pickup) is enforced;
  `-AllowInvalidDates` / `allow_invalid_dates=Y` only for deliberate bad-date
  scenarios.
- Id budget: a `BOTH` scenario burns two ids, a never-added scenario one more
  per side. Quick-Test and the batch share one watermark (`state\next_id.txt`)
  so they can never collide; the random pool lives below `idAllocation.start`.
- **If `state\` is ever lost** (non-persistent profile), the watermark resets
  and old ids could be re-issued. Safety nets: batch runs always do
  `Verify-Ids -Mode PreFlight` (existing ids fail the run), and the pool from
  `New-ShipmentIds` is Oracle-verified. After a profile wipe, either restore
  `state\` from a copy or raise `idAllocation.start` past anything already
  used.
- Never point config at a `*PR*` / `*BPR101` queue manager. The senders
  refuse `*PR*` outright, but don't rely on it - those are Production.
- `PCS_RO` is read-only: verification only, no cleanup through it.
- Keep `out\<RunId>\` folders - they are the exact bytes sent, your evidence
  when a difference shows up between the WebMethods and Logic Apps sides.
- Open questions before leaning on certain fields: SECOND_NUM's meaning,
  DATE_197's true rule, non-139 PDCN slot layouts (see TODO.md).
