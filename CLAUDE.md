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
- Run the tests after changes: `pwsh -NoProfile -File tests/Run-Tests.ps1`.
