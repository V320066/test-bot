# Claude Code guidance for this repo

Read `CONTEXT.md`, `TODO.md` and `SCENARIOS.md` before changing anything.
They record decisions already made, with reasons. Don't re-derive them.

Hard rules that are easy to trip over:

- **Everything must stay PowerShell 5.1 compatible** (the AVD target): no
  ternary, no `??`, no `-AsHashtable`, no 3-arg `Join-Path`. UTF-8-no-BOM
  writes go through `UTF8Encoding($false)`, never `-Encoding UTF8`.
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
  `java/Build-Embed.ps1` with a JDK 8-11.
- Never weaken `Test-Payload.ps1` or the guardrails listed in CONTEXT.md.
- Adding a scenario must remain a `scenarios.csv` row - never a code change.
- **A run is the MATRIX of scenarios x settable statuses.** One scenario at
  one status is one test case (`S03_ORIGIN_CHANGE@TENDERED`) with its own
  shipment id. `applicable_statuses` blank means all four.
- **Never default a carrier code.** `processTenderAccept` reads it from the
  load's own row and fails if it cannot - accepting against the wrong carrier
  is worse than not accepting. `SystemPlanID` is the constant 9999 and must
  never fall back to the load id.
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

The window's whole purpose is the gate at the bottom: ADDs go out, you read
the interim report to check shipment ids against test names, you tick "I have
verified...", and only then does **Send MODIFY** enable. Don't add another
path to a MODIFY. The two-phase flow is `Send-Payloads -MsgTypes ADD` then
`-MsgTypes MODIFY,MODIFY2 -Resume`, both available headless.

Work runs in a background runspace; the UI thread only drains a synchronized
queue on a 250ms timer and never touches a control from inside the runspace.
Abort sets a `Cancelled` flag the runner checks *between* messages, so a run
stops at a boundary rather than mid-put.
