# Scenario shapes seen in the real payload samples

Decoded from the 29-payload spreadsheet. Each pair is one ADD followed by one
MODIFY for the same shipment, with the MODIFY changing exactly one thing. These
are the shapes to build the matrix from.

| # | What changes on the MODIFY | Example from the samples | Quick-Test | scenarios.csv |
|---|---|---|---|---|
| 1 | **Non-alc flag** Y -> N | 48375134, 48375124 | `-ModifyNonAlc N` | `S02_NONALC_FLIP` |
| 2 | **Origin** | BLDV -> JKSV, FCL -> STL | `-ModifyOrigin STL` | `S03_ORIGIN_CHANGE` |
| 3 | **Destination** | 13733 -> 30500, 21200 -> 30500 | `-ModifyDestination 30500` | `S04_DEST_CHANGE` |
| 4 | **Pickup/Delivery date AND time change** (prompt.md scenario 1): ADD picks up today, delivers today+9; MODIFY moves both pairs (today+2 12:00 / today+11 06:00-06:01) | 20260608 -> 20260808 | `-ModifyPickupDate ... -ModifyDeliveryDate ...` | `S05_DATE_CHANGE` |
| 4b | **Pull date change** (prompt.md scenario 2): MODIFY moves ONLY the pickup pair (today+1 11:00); delivery stamps untouched; `DATE_197` follows the pickup | | `-ModifyPickupDate ...` | `S07_PULL_DATE_CHANGE` |
| 5 | **Units / pieces** (weight) | 001000/001 -> 010000/013 | `-ModifyPdcn1Units 1000 -ModifyPdcn1Pieces 13` | `S06_UNITS_CHANGE` |
| ~~6~~ | ~~Modify for a shipment that was never added~~ | | `-ModifyShipmentId <different>` | **REMOVED 2026-09-03** (was `S07_NEVER_ADDED`; the `modify_ship_id=NEW` shape still works, see `tests/fixtures/scenarios-shapes.csv`) |
| ~~7~~ | ~~Two MODIFYs in a row~~ | | run twice with `-ShipmentId` | **REMOVED 2026-09-03** (was `S08_DOUBLE_MODIFY`; the `modify2_fields` shape still works, same fixture) |
| ~~8~~ | ~~Nothing changes - baseline~~ | | no `-Modify*` args | **REMOVED 2026-09-03** (was `S01_BASELINE`) |

**Five scenarios ship in `scenarios.csv`** (owner's trim, 2026-09-03), all
`queue=WM`, each run at all four settable statuses: 20 test cases a run. The
LA-vs-WM comparison is not wanted. **Adding a scenario is a row in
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

- **Dates are `YYYYMMDD`** (year-month-day, proven by the Logic App rejecting
  a month-14 value when the harness briefly wrote day-month). The rule
  is: no date in the past (today is allowed), delivery later than pickup. The
  HHMMSS of each stamp is its own field (`*_TIME_*`), left alone unless a
  scenario sets it. `DATE_197`, the pull date, always follows the pickup. Some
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
