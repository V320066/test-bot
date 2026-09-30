# MQ shipment test harness

Sends an ADD then a MODIFY payload to IBM MQ queues per test scenario -
each with its own 8-digit shipment number - then checks Oracle to confirm the
shipment landed. The queues feed the legacy **WebMethods**, the new
**Azure Logic Apps** and (since 2026-09-13) the **Azure Service Bus**
implementation of the same integration; the queue side is picked per run
(`LA`, `WM`, `ASB`, or `BOTH` for the LA + WM pair). Replaces putting
messages by hand through MQ Explorer.

**Read [CONTEXT.md](CONTEXT.md) first** - it records every decision already
made, with reasons. [SCENARIOS.md](SCENARIOS.md) catalogues the scenario
shapes; [TODO.md](TODO.md) has the open wiring tasks and open questions.

> **First thing after cloning:** `templates/record-baseline.txt` is **not in
> git** - it is data, and once a real payload is imported it holds a real
> shipment record. Bootstrap a synthetic one (offsets correct, values
> invented) so the harness and tests run:
>
> ```powershell
> .\tools\New-SyntheticBaseline.ps1
> ```
>
> **Before any real send,** replace it with a real record. The raw exports
> hold several messages per file and the importer takes the first one, so
> split first or you will silently import the ADD:
>
> ```powershell
> .\tools\Split-Samples.ps1 -SourceDir <folder of raw exports>
> .\Import-Sample.ps1 -SamplePath .\samples\<a single MODIFY>.xml
> .\Show-Record.ps1
> ```

## Day to day (interactive)

```powershell
.\Quick-Test.ps1                              # one shipment, ADD+MODIFY, auto id
.\Quick-Test.ps1 -ModifyOrigin STL            # change something on the MODIFY
.\Quick-Test.ps1 -Matrix -BothQueues          # every origin x destination, both sides
.\Quick-Test.ps1 -NoSend                      # generate only
.\Quick-Test.ps1 -CheckOnly -ShipmentId 90001234
```

## Batch matrix (unattended)

```powershell
.\New-ShipmentIds.ps1 -Count 20               # optional: pre-verified id pool
.\Generate-Payloads.ps1                       # scenarios.csv -> out/<RunId>/ + manifest
.\Test-Payload.ps1  -RunId <RunId>            # REQUIRED proof step - never skip
.\Verify-Ids.ps1    -Mode PreFlight -RunId <RunId>
.\Send-Payloads.ps1 -RunId <RunId>            # resumable: -Resume, -Only, -DryRun
.\Verify-Ids.ps1    -Mode PostRun  -RunId <RunId>
```

Adding a scenario = a payload chain (one ADD, one to five MODIFYs) pasted into
**scenarios-template.xlsx** (`FILL IN HERE`, `DESTINATIONS`, or `Sheet1` for
a row that must run ADD, status push, then MODIFY whatever the switches say;
a `Sheet1` row named like an earlier row replaces it, keeping its id), then
`.\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force`
regenerates **scenarios.csv** from all the sheets (see SCENARIOS.md;
`-SetupWithAdd` sends a DD row's second stop before the status push, owner
decision 2026-09-24; `Sheet1` rows are exempt, owner 2026-09-29). Never a
code change.

## Files

| File | Role |
|---|---|
| `Quick-Test.ps1` | interactive generate -> send -> check, one shipment at a time (self-contained) |
| `Generate-Payloads.ps1` | render every scenario's ADD+MODIFY by editing the record at byte offsets |
| `Test-Payload.ps1` | **proves** each payload differs from the baseline only at intended offsets |
| `Send-Payloads.ps1` | replay a run's manifest to MQ, resumable, with a run log |
| `Verify-Ids.ps1` | PreFlight (ids must not exist) and PostRun (ids must exist) Oracle checks |
| `New-ShipmentIds.ps1` | random ids verified absent from Oracle, written as a single-use pool |
| `Import-Sample.ps1` / `Show-Record.ps1` | baseline extraction, offset ruler, field-map verification |
| `java/Bootstrap-AVD.ps1` | one-file installer for the MQ putter (embeds the compiled Java 6 class as base64) |
| `Install-DbCheck.ps1` | same, for the JDBC shipment checker |
| `java/Build-Embed.ps1` | recompile the Java sources (JDK 8-11) and re-embed them into the installers |
| `lib/Harness.Common.ps1` | shared engine for the batch scripts (Quick-Test stays standalone) |
| `config.json` / `fieldmap.csv` / `templates/` | shared by both tools - keep them sharing |
| `scenarios.csv` | the scenario matrix - one row per scenario |
| `tools/New-SyntheticBaseline.ps1` | rebuilds the synthetic placeholder baseline |
| `tests/Run-Tests.ps1` | the unit/integration test suite (runs on the Mac under pwsh) |

## Environment

Target: a locked-down Azure Virtual Desktop, **PowerShell 5.1**, no admin, no
MQ client - transport is Java via MQ Explorer's own Java 1.6 JRE and bundled
MQ jars (already proven with a real put). Development and tests run on a Mac
under PowerShell 7. Everything stays 5.1-compatible; see CONTEXT.md for the
hard rules.

## Tests

```powershell
pwsh -NoProfile -File tests/Run-Tests.ps1
```

Covers the byte-exact record engine, every generation guardrail, the
Test-Payload proof, send gating/resume/dry-run (against a stub transport),
Oracle chunking and offline mode, id allocation, and Quick-Test end to end
(generation side).
