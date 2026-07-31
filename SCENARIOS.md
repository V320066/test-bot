# Scenario shapes seen in the real payload samples

Decoded from the 29-payload spreadsheet. Each pair is one ADD followed by one
MODIFY for the same shipment, with the MODIFY changing exactly one thing. These
are the shapes to build the matrix from.

| # | What changes on the MODIFY | Example from the samples | Quick-Test | scenarios.csv |
|---|---|---|---|---|
| 1 | **Non-alc flag** Y -> N | 48375134, 48375124 | `-ModifyNonAlc N` | `S02_NONALC_FLIP` |
| 2 | **Origin** | BLDV -> JKSV, FCL -> STL | `-ModifyOrigin STL` | `S03_ORIGIN_CHANGE` |
| 3 | **Destination** | 13733 -> 30500, 21200 -> 30500 | `-ModifyDestination 30500` | `S04_DEST_CHANGE` |
| 4 | **Dates** pickup and delivery moved | 20260608 -> 20260808 | `-ModifyPickupDate ... -ModifyDeliveryDate ...` | `S05_DATE_CHANGE` |
| 5 | **Units / pieces** (weight) | 001000/001 -> 010000/013 | `-ModifyPdcn1Units 1000 -ModifyPdcn1Pieces 13` | `S06_UNITS_CHANGE` |
| 6 | **Modify for a shipment that was never added** | ADD 48375133, MODIFY 48375132 | `-ModifyShipmentId <different>` | `S07_NEVER_ADDED` (`modify_ship_id=NEW`) |
| 7 | **Two MODIFYs in a row**, second changes destination | 48366013: 41200 -> 41202 | run twice with `-ShipmentId` | `S08_DOUBLE_MODIFY` (`modify2_fields`) |
| 8 | **Nothing changes** - baseline | 48375093, 48375117 | no `-Modify*` args | `S01_BASELINE` |

All eight ship in `scenarios.csv` with `queue=BOTH`, so one batch run produces
the full LA-vs-WM comparison set. **Adding a scenario is a row in
scenarios.csv or a set of Quick-Test arguments - never a code change.**

## Values to draw from

Origins (4 chars, space-padded): `STL`, `FCL`, `OHCO`, `CRTV`
Destinations (5-digit): `30500`, `21200`, `40920`, `13733`
Units / pieces: `2400` / `20`

Use **only** those lists. Other values appear in the historical samples - origins
`LA`, `BLDV`, `JKSV` and destinations `70441`, `93600`, `41200`, `41202` - and are
**not** to be used. `LA` in particular should be `STL`.

`.\Quick-Test.ps1 -Matrix` runs every origin x destination pair - 16 shipments,
or 32 with `-BothQueues`.

## Observations worth checking

- **The date rule is: every date in the future, delivery later than pickup, and
  only the YYYYMMDD portion changes** - the HHMMSS after it is left alone. Some
  historical samples violate this (shipment 48375124 has pickup `20260608` with
  delivery `20260409`); treat that as sample noise, not as the rule. The rule is
  enforced by default; `-AllowInvalidDates` (Quick-Test) or
  `allow_invalid_dates=Y` (scenarios.csv) downgrades it to a warning for
  deliberately building a bad-date scenario.
- **The date at offset 197 moves on some MODIFYs and not others.** For 48375124 it
  went 20260608 -> 20260709 on every MODIFY regardless of what else changed; for
  48375134 it moved on the non-alc and date scenarios but not on the origin or
  destination ones. It looks like a message or transaction date rather than
  anything shipment-related. Exposed as `-MessageDate`; in Quick-Test it tracks
  the pickup date when dates are stamped and `-MessageDate` always wins; the
  batch harness leaves it alone unless a scenario sets `DATE_197=`. Still an
  open question - see TODO.md.
- **PDCN legs 3 and 4 are empty on some shipments**, so item count varies. Editing
  `PDCN3_*` on a shipment whose leg 3 is blank will write into an empty slot.
