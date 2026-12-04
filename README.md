# MQ shipment test harness

Regression and performance testing for the PCS -> TMS shipment integration.
The harness puts shipment messages on IBM MQ queues, drives each load to an
operational status through the TMS status API, sends the MODIFYs, and reads
the TMS database to report what actually happened to every shipment.
It replaces putting messages by hand through MQ Explorer.

## Start here: the UI

```
ui\Start-Harness.cmd
```

Double-click it, or run it from the repo folder. **Launch the `.cmd`, not the
`.ps1`** - the window is WinForms and needs an STA thread, which the `.cmd`
sets up (`powershell.exe -STA -ExecutionPolicy Bypass -NoProfile -File
ui\Start-Harness.ps1`). If group policy blocks `-ExecutionPolicy Bypass` on
your machine, stop and say so rather than working around it.

The window has four modes:

| Mode | What it runs | Registry |
|---|---|---|
| **Full regression** | every scenario at every applicable status | `scenarios.csv` (SSM) |
| **Single test** | one scenario at one status | `scenarios.csv` (SSM) |
| **Modify Non-SSM** | the WRS / WMS message families, all four statuses | `scenarios-nonssm.csv` |
| **Performance** | N messages of one kind (ADD, MODIFY, EDI, TU, DELETE, Budex) | see [Performance](#performance-runs) |

Every mode goes through the same gate:

1. **Run ADD + Push Status** - the ADDs go out, the harness waits, and each
   load is pushed to its target status and verified in the database.
2. You read the interim report and check the shipment ids against the test
   names, then tick **"I have verified..."**.
3. Only then does **Send MODIFY** enable.

A regression run that sent setup messages (the two-stop rows) or holds a
manual-step case (PDRY / RDRY) stops once more, earlier: after the setup
round the button reads **Push Status** and `out\<RunId>\check-before-push.csv`
lists what TMS holds for every case. Do the manual TMS changes shown in the
red notice, then continue.

The UI holds no logic of its own - it calls the scripts below, so everything
it does can also be done from the command line.

## First-time setup

Full steps are in [RUNBOOK-AVD.md](RUNBOOK-AVD.md). In short:

```powershell
cd java; .\Bootstrap-AVD.ps1 -VerifyClasspath; cd ..   # MQ putter
.\Install-DbCheck.ps1                                  # JDBC checker
.\tools\New-SyntheticBaseline.ps1                      # placeholder baseline so things run
```

`templates/record-baseline*` is **not in git** - it is data, and a real one
holds a real shipment record. Before any real send, import a real record.
Raw exports hold several messages per file and the importer takes the first,
so split first or you silently import the ADD:

```powershell
.\tools\Split-Samples.ps1 -SourceDir <folder of raw exports>
.\Import-Sample.ps1 -SamplePath .\samples\<a single MODIFY>.xml
.\Show-Record.ps1
```

### Secrets

No password or key is stored in this repo. `config.json` only names the
Windows Credential Manager entry for each one; store them once per machine:

```powershell
cmdkey /generic:TMS_DB         /user:PCS_RO        /pass   # PCS message log (Oracle)
cmdkey /generic:TMS_LOAD_DB    /user:SUPPORT       /pass   # TMS load database (Oracle)
cmdkey /generic:TMS_WM_DB      /user:hu_ro_tmuser  /pass   # Azure SQL TMS
cmdkey /generic:TMS_STATUS_API /user:api           /pass   # SOAP status API
cmdkey /generic:TMS_APIM_KEY   /user:apim          /pass   # APIM JSON status API key
```

`/pass` with no value prompts for it, so the secret never lands in a file or
in shell history. Each can also come from an environment variable for one
session (`TMS_DB_PASSWORD`, `TMS_APIM_KEY`, ...). A run that needs a secret
it cannot find stops before the first ADD - nothing is sent.

## Queues

| Label | Queue | Notes |
|---|---|---|
| `WM` | `PCS.WM.I2.PAYLOAD` | |
| `ASB` | `PCS.WM.I2.PAYLOAD_ASB` | |
| `LA` | `PCS.LA.I2.PAYLOAD` | |
| `SCI` | `PCS.WM.SCI.PAYLOAD` | Budex kinds only |

The labels never move. What does move is which of WM / ASB feeds the **Azure
TMS** (Azure SQL database, APIM JSON status API, its own waits) - the two
routes get interchanged on the queue manager. That rule set is the profile
`AZURE_TMS`, assigned to a queue by one line in `config.json`
(`routing.queueProfiles`). The UI's Queue box shows the profile in brackets
on the queue that has it.

```powershell
powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1 -Show     # where is it now
powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1           # toggle WM <-> ASB
powershell -NoProfile -File tools\Swap-WmAsbQueues.ps1 -Queue WM # put it on a named side
```

## Command line

### One shipment, interactive

```powershell
.\Quick-Test.ps1                              # ADD + MODIFY, auto id
.\Quick-Test.ps1 -ModifyOrigin STL            # change something on the MODIFY
.\Quick-Test.ps1 -NoSend                      # generate only
.\Quick-Test.ps1 -CheckOnly -ShipmentId 90001234
```

### A regression run

```powershell
.\Generate-Payloads.ps1 -Queue WM                    # scenarios.csv -> out\<RunId>\ + manifest
.\Test-Payload.ps1  -RunId <RunId>                   # REQUIRED proof step - never skip
.\Verify-Ids.ps1    -Mode PreFlight -RunId <RunId>   # ids must not exist yet
.\Send-Payloads.ps1 -RunId <RunId> -DryRun           # walk it first
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD     # ADDs, setup round; stops before the push if a check is owed
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes ADD -Resume              # the push stage (only after such a stop)
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY,MODIFY2 -Resume   # the MODIFYs, settle, status after MODIFY
.\Verify-Ids.ps1    -Mode PostRun  -RunId <RunId>
.\Publish-RunReport.ps1 -RunId <RunId>               # the .xlsx report
```

`-Only <scenario id>` and `-Statuses <status>` on `Generate-Payloads` narrow
a run; `-ScenarioCsv scenarios-nonssm.csv` runs the Modify Non-SSM registry.

### Performance runs

`New-PerformanceRun.ps1` builds the run; nothing is sent until the usual
scripts send it. `-Report` shows what the database holds and writes nothing.

```powershell
.\New-PerformanceRun.ps1 -Kind ADD_SSM -Count 50 -Queue WM
.\New-PerformanceRun.ps1 -Kind MODIFY_SSM -Count 45 -Queue WM -Only S01_NON_ALC
.\New-PerformanceRun.ps1 -Kind TU_PICKED -Count 20 -Queue WM -Report
.\New-PerformanceRun.ps1 -Kind BUDEX_OTHER -Count 20          # the SCI queue is implied
.\Test-Payload.ps1  -RunId <RunId>
.\Send-Payloads.ps1 -RunId <RunId> -MsgTypes MODIFY           # ADD for an ADD kind
```

| Kinds | Sends | To |
|---|---|---|
| `ADD_SSM`, `ADD_NONSSM` | N new ADDs cut from the registry | new shipments |
| `MODIFY_SSM`, `MODIFY_NONSSM` | one MODIFY each, no ADD | shipments the harness made earlier |
| `EDI_214`, `EDI_990` | EDI status messages | existing shipments at IN_TRANSIT / TENDERED |
| `TU_TENDERUPDATE`, `TU_PICKED`, `TU_DOWNLOAD`, `TU_CLOSED` | TU status messages | existing shipments |
| `DELETE_SSM`, `DELETE_NONSSM` | DELETE - the shipment must be gone afterwards | existing shipments |
| `BUDEX_ACCEPT_DECLINE`, `BUDEX_OTHER`, `BUDEX_GETAVAILABLE`, `BUDEX_GETLOCDETAIL` | BudX requests on the SCI queue | existing shipments (GetLocDetail: none) |

"Existing" always means proven in the database the chosen queue feeds today.
Too few such shipments and the run is refused by name, with the counts.

### One status push, by hand

```powershell
.\Set-ShipmentStatus.ps1 -ShipmentNumber <ship> -TargetStatus TENDERED -Queue PCS.WM.I2.PAYLOAD -WhatIfEnvelope   # prints the request, sends nothing
.\Set-ShipmentStatus.ps1 -ShipmentNumber <ship> -TargetStatus TENDERED -Queue PCS.WM.I2.PAYLOAD
```

Statuses: `PLANNED`, `OPEN`, `TENDERED`, `TENDER_ACCEPTED`. A push is only
ever proven by the status the database holds afterwards, never by the HTTP
answer.

## Adding test cases

Never a code change - test cases are rows the owner pastes into
`scenarios-template.xlsx` (not in git), and a tool regenerates the registry:

| Sheet | Registry | Regenerate with |
|---|---|---|
| `FILL IN HERE`, `DESTINATIONS`, `Sheet1` | `scenarios.csv` | `tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force` |
| `Modify Nonssm` | `scenarios-nonssm.csv` | `tools\Import-ScenarioSheet.ps1 -SheetName 'Modify Nonssm' -OutPath scenarios-nonssm.csv -Force` |
| `EDI` | `scenarios-edi.csv` | `tools\Import-EdiSheet.ps1 -OutPath scenarios-edi.csv -Force` |
| `TU` | `scenarios-tu.csv` | `tools\Import-TuSheet.ps1 -OutPath scenarios-tu.csv -Force` |
| `Budex` | `scenarios-budex.csv` | `tools\Import-BudexSheet.ps1 -OutPath scenarios-budex.csv -Force` |

Don't hand-edit the CSVs: the tests fail when a registry drifts from its
sheet. A new pair for an existing test replaces it rather than adding a new
case. See [SCENARIOS.md](SCENARIOS.md).

## Where things are

| Path | Role |
|---|---|
| `ui\Start-Harness.cmd` | **the launcher** for the window (`ui\Start-Harness.ps1`) |
| `Quick-Test.ps1` | one shipment, generate -> send -> check (self-contained) |
| `Generate-Payloads.ps1` | builds a run: every case's payloads + `manifest.csv` under `out\<RunId>\` |
| `Test-Payload.ps1` | **proves** each payload differs from its template only where intended |
| `Send-Payloads.ps1` | sends a run in phases, pushes statuses, reads results; resumable |
| `Verify-Ids.ps1` | PreFlight (ids must not exist) / PostRun (ids must exist, or be gone for a DELETE) |
| `New-PerformanceRun.ps1` | builds a performance run of one kind |
| `Set-ShipmentStatus.ps1` | one status push for one shipment |
| `Publish-RunReport.ps1` | the per-run `.xlsx` report |
| `New-ShipmentIds.ps1` / `Report-ShipmentIds.ps1` | id pool; which ids were used for what |
| `Import-Sample.ps1` / `Show-Record.ps1` | baseline import, offset ruler |
| `tools\` | sheet importers, `Swap-WmAsbQueues`, database and status-API probes |
| `lib\` | the shared engine: `Harness.Common`, `StatusApi.Common`, `Performance.Common` |
| `java\` | Java 6 MQ putter and JDBC query tool, with their installers |
| `config.json` | queues, databases, status API, waits - every rule lives here |
| `fieldmap*.csv` | where each field sits in each message family's record |
| `scenarios*.csv` | the generated registries |
| `tests\` | the test suite |
| `out\`, `state\`, `results\`, `reports\`, `logs\`, `samples\`, `Payloads\` | run output and real data - **never in git** |

## Environment

Target: a locked-down Azure Virtual Desktop - **Windows PowerShell 5.1**, no
admin, no MQ client. MQ transport is Java through MQ Explorer's own JRE;
Oracle reads go through a small JDBC tool, Azure SQL through .NET. All
scripts stay 5.1-compatible.

## Tests

```powershell
powershell -NoProfile -File tests\Run-Tests.ps1     # Windows PowerShell 5.1
pwsh -NoProfile -File tests/Run-Tests.ps1           # PowerShell 7, if installed
```

On Windows 9 tests fail on `.sh` stubs; that is environmental. Anything else
failing is a regression.

## More

- [RUNBOOK-AVD.md](RUNBOOK-AVD.md) - setup on the AVD and daily use, step by step
- [CONTEXT.md](CONTEXT.md) - every decision already made, with reasons
- [SCENARIOS.md](SCENARIOS.md) - the scenario shapes
- [TODO.md](TODO.md) - open items and the log of live runs
- [DESIGN-WALKTHROUGH.md](DESIGN-WALKTHROUGH.md) - how the code fits together
