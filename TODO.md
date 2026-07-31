# TODO

## Wiring tasks (on the AVD)

- [ ] **Replace the synthetic baseline.** `templates/record-baseline.txt` in this
      repo is synthetic (built by `tools/New-SyntheticBaseline.ps1`) so the
      harness and tests run without the real samples. Run
      `.\Import-Sample.ps1 -SamplePath <real MODIFY payload.xml>` before any
      real send. If a real ADD differs structurally, also import one with
      `-Kind Add`.
- [ ] **Verify the UNVERIFIED rows of `fieldmap.csv`** against a real sample
      with `.\Show-Record.ps1` (NUM_111, STATUS_122, SHIP_MODE_1/2,
      SAME_DAY_BEER_FLAG, COMMODITY_TEXT/CODE, CODE_217, STATUS_TEXT_226 -
      offsets/lengths were assumed from the handoff notes and field names).
- [ ] **Find SQL Developer's `ojdbc*.jar`** and set `database.oracleJdbcJar`.
      If it is ojdbc8 or newer, also set `database.javaExe` to SQL Developer's
      own `java.exe` (the MQ Explorer JRE is only Java 6). Until then the
      Oracle checks run in offline mode (they print/emit SQL and can read back
      an exported CSV with `-ResultsCsv`).
- [ ] **Confirm the embedded classes** on the AVD: `java\Bootstrap-AVD.ps1`
      (MqPut) and `.\Install-DbCheck.ps1` (DbCheck). Both verify the class file
      magic and major version 50 (Java 6) after decoding. If the AVD already
      has a working `java/classes/MqPut.class` from the earlier successful put,
      the bootstrap leaves it alone unless `-Force`.
- [ ] Diff a real ADD against a real MODIFY for the same shipment and put any
      operation-semantics fields (UPDATE_FLAG etc.) into
      `config.json fieldDefaultsAdd`.

## Open questions - ask the owner, don't guess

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

- [ ] Comparison reporter: join the LA and WM sides of a run (same scenario,
      different shipment ids) against Oracle `compareColumns` and produce the
      scenario-by-scenario diff that is the actual deliverable.
- [ ] Datadog correlation helper: join `runlog.csv` to a Datadog CSV export on
      `LegacyShipNum` + UTC time window.
