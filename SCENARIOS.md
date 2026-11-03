# The scenario registry

**Since 2026-09-06 `scenarios.csv` is GENERATED from the owner's
`scenarios-template.xlsx`** (sheet `FILL IN HERE`, one real ADD/MODIFY payload
pair per row) by `tools/Import-ScenarioSheet.ps1`. Do not hand-edit the CSV:
put the payloads in the sheet and re-run

```
.\tools\Import-ScenarioSheet.ps1                          # report only
.\tools\Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv -Force
```

`-SetupWithAdd` is the shipped shape since 2026-09-24 (owner): the second
stop of a `DESTINATIONS` row is a setup message sent before the status push.

`tests/16` fails if the shipped CSV is not byte-for-byte what the tool derives
from the sheet. The sheet is gitignored (real payloads, `*.xlsx`).

What the tool does with a row (it is what the sheet's "how to fill" tab
promises):

- The ADD is diffed against `templates/record-baseline.txt` - every differing
  field becomes `fields` (applied to every message of the row). The MODIFY is
  diffed against the ADD into `modify_fields`, the MODIFY2 against the MODIFY
  into `modify2_fields`, and so on to `modify5_fields` (the `DESTINATIONS`
  sheet's chains; the modify columns must be filled left to right, a gap
  fails the row). Whole `PDCNn_SLOT`s are used for legs, so a 115/111/
  118 leg or an emptied slot (nine spaces, zeros, a space) is reproduced
  exactly - the leading spaces of an empty slot are part of the value and
  `ConvertFrom-FieldSpec` keeps them.
- Shipment ids are dropped (the harness stamps one per test case). Five sheet
  rows pair an ADD with a MODIFY exported for a *different* shipment; that is
  fine, the tool notes it.
- **Dates are NOT copied from the sheet - the owner's date policy
  (2026-09-06) is applied by the tool:**
  - every ADD picks up `{{TODAY}}` and delivers `{{TODAY+7}}` (both stamps
    of each pair); the ADD's stamp *times* come from the sheet payload
  - a **pull-date** row (name says "pull") moves ONLY the two pickup DATES
    to `{{TODAY+2}}` on its MODIFY; the pickup times and both delivery
    stamps stay exactly as the ADD sent them ("change the first dates and
    only that")
  - a **date-and-time** row (name says "date", not "pull") moves both pairs
    +2 on its MODIFY - pickup `{{TODAY+2}}` 12:00, delivery `{{TODAY+9}}`
    06:00 / 06:01
  - every other row keeps the ADD dates on every message; the date moves the
    sheet carried on S07 and the Load Sequence MODIFY are dropped (the tool
    says so in a NOTE) - EXCEPT on the `DESTINATIONS` sheet
    (`-SheetDateOffsets`, 2026-09-22), where each MODIFY keeps the sheet's
    day offsets from its ADD: the second stop delivers a day after the
    first, and the pull / date-and-time policy lands on the message where
    the sheet moves the pickup pair. See "The DESTINATIONS sheet" below.
  - `DATE_197` is never copied for an ADD - it is derived from the pickup
    (owner rule 2026-09-03). On a **pull-date** row's MODIFY it is PINNED at
    the ADD's value (`DATE_197={{TODAY}}`, 2026-09-14): every real
    pull-date MODIFY in `payloads/raw` and every pull-date pair in the sheet
    leaves 197 alone while the pickup pair moves, and the owner saw "pull
    date not happening" on every pull-date case while the harness was
    moving it. Date-and-time rows still let it follow the pickup.
  The offsets and times are tool parameters (`-AddDeliveryDay`,
  `-ModifyShiftDays`, `-PullDatePickupTime`, `-DateChange*Time`) with these
  defaults, so the policy changes in one place.
- **Two-stop rows - the setup round (owner, 2026-09-24):** the shipped
  registry is generated with `-SetupWithAdd`, which puts the LEADING
  stop-adds of a row, as long as a MODIFY is left for the test, into
  `setup_actions` - sent in the ADD phase as a round of their own after the
  ADD settle wait, **before the status push**, with the sheet's Action
  (MODIFY). That is every `DESTINATIONS` row (S28-S38, `setup_actions=
  MODIFY`) - **except the DD load-sequence row `S39_DD_LOAD_STOP_SEQUENCE`,
  which is the NORMAL flow since 2026-09-30 evening** (owner: "send add
  then do operational status change then send all the modify in modify
  stage after operational change phase together with other modify"): ADD,
  push, then MODIFY (stop 2, `LOAD_SEQ_130` 002) and MODIFY2 (stop 3, 003)
  in the MODIFY rounds with the other cases, no setup message. The import
  tool's `-NormalFlowOn` (default `*LOAD*SEQUENCE*`) gives a row that flow
  by name on any sheet, whatever `-SetupWithAdd` / `-SetupAllOn` /
  `-StopAddAction` say (NOTE in the report). From 2026-09-24 evening to
  then it sent EVERY MODIFY as setup (`-SetupAllOn '*LOAD*SEQUENCE*'`,
  now empty by default): ADD, stop 2, the setup gap, stop 3, then the push
  - no MODIFY phase; the sender still sends setups in rounds by kind with
  `timing.setupGapSeconds` (60 since 2026-09-30; 30 before) between, and
  an all-setup case still gets its status after MODIFY at the end of the
  MODIFY phase (2026-09-30). The date policy lands where the sheet moves
  the pickup pair, as before. (`S27_LOAD_SEQUENCE` had the all-setup shape
  until 2026-09-29 - see "The Sheet1 sheet" below.) What S39 tests at
  TENDERED / TENDER_ACCEPTED is again "add stops to a tendered load" -
  on 2026-09-22 and 2026-09-29 TMS never attached one; read, not judged.
  Without the switch you get the 2026-09-15 normal flow (second stop as an
  ordinary MODIFY after the push). `-StopAddAction ADD` stays off: it
  emits a new-stop MODIFY in `stop_add_actions` so the generator stamps
  envelope **Action ADD** (how the raw export
  `add_2_destination_02_ADD_45674561` shows real traffic adding a
  destination), and live that dropped the loads to OPEN. See "Decided
  2026-09-24" below.
- **Origin-change rows** (name / what_changes says "origin") get a
  replacement destination on every message: `-OriginTestDestinations`,
  default `21200 -> 30500`, `10275 -> 30500`, `10261 -> 21200` (the
  `config.domain` known-good list). Owner, 2026-09-14: the sheet's origin x
  destination combination "causes issues - keep some other destination,
  change this for all origin change test cases". `@{}` turns it off; pick
  other values if these lanes do not plan.
- A byte that differs outside every `fieldmap.csv` field FAILS the row with
  the offset. Three fields were added for this batch: `TIME_205` (the
  HHMMSS of the pull-date stamp), `FLAG_129` and `LOAD_SEQ_130` (the two
  bytes the Load Sequence MODIFYs move).
- `statuses` "Tendered , Tender Accepted" -> `TENDERED;TENDER_ACCEPTED`;
  blank or `.` -> all four. A row whose add cell is a MODIFY with an empty
  modify cell becomes `action_sequence=MODIFY`.
- `scenario_id` = `S<row number>_<TEST_NAME slug>`; `name` = the sheet's
  `test_name`; `description` = the PDCN column + `what_changes` + `notes`.

## The 27 rows (owner sheet, 2026-09-06)

All `queue=WM`. "all four" = PLANNED, OPEN, TENDERED, TENDER_ACCEPTED.
A full run is **87 test cases, 197 messages**.

| # | scenario_id | What the MODIFY changes | Statuses | Notes |
|---|---|---|---|---|
| 1 | `S01_NON_ALC` | `NON_ALC_FLAG` Y -> N | all four | shipment 45675648 family |
| 2 | `S02_PICKUP_DELIVERY` | both pairs +2 days: pickup today+2 12:00, delivery today+9 06:00/06:01 | all four | date-and-time policy |
| 3 | `S03_PULL_DATE` | the two pickup dates only: today+2, times untouched; delivery stays | all four | pull-date policy |
| 4 | `S04_ORIGIN` | `ORIGIN` STL -> FCL on destination 41202 (the owner's own 2026-09-24 pair, sheet Origin row replaced that day; the earlier FCL -> STL pair is what TMS "Suspended" at TENDERED / TENDER_ACCEPTED - see TODO 2026-09-24) | all four | |
| 5 | `S05_DESTINATION` | `DESTINATION` 21200 -> 30500 | all four | |
| 6 | `S06_WEIGHT` | units on all four 139 legs | all four | |
| 7 | `S07_ADD_NEW_COMM_DRY_DRYDRAUGHT` | adds legs 3+4 (115/118), commodity DRY -> DRYDRAFT, `STATUS_122` P->D, `NUM_111` | all four | the sheet payload also moved the pickup; owner: commodity test, date move ignored |
| 8 | `S08_ADD_NEW_COMM_DRY_REFER` | adds leg 3 (111), commodity -> REEFER, legs 1-2 end 241 -> 243 | all four | sheet says "2 new pdcns", payload adds one |
| 9 | `S09_DELETE_REFER_LEGS_COMM_DRY` | 4 legs -> 2 dry legs, REEFER -> DRY | all four | MODIFY from a different shipment |
| 10 | `S10_DELETE_DRYDRAUGHT_LEGS_COMM_DRY` | legs 3-4 emptied, DRYDRAFT -> DRY | all four | MODIFY from a different shipment |
| 11 | `S11_DELETE_DRY_LEGS_COMM_REFER` | dry legs 3-4 emptied, reefer legs reordered, commodity stays | all four | |
| 12 | `S12_DELETE_DRY_LEGS_COMM_DRYDRAUGHT` | dry legs 3-4 emptied, commodity stays DRYDRAFT | all four | |
| 13 | `S13_SWAP_PDCN_DRY_REFER` | legs 1-2 -> reefer legs + temp leg 3; MODIFY2 empties leg 3 | all four | ADD, MODIFY, MODIFY2 |
| 14 | `S14_SWAP_PDCN_DRY_DRYDRAUGHT` | same shape, DRYDRAFT | all four | ADD, MODIFY, MODIFY2 |
| 15 | `S15_SWAP_PDCN_REFER_DRY` | reefer -> dry, then leg 3 emptied | all four | ADD, MODIFY, MODIFY2; MODIFY from a different shipment |
| 16 | `S16_SWAP_PDCN_DRYDRAUGHT_DRY` | DRYDRAFT -> dry, then leg 3 emptied | all four | ADD, MODIFY, MODIFY2; MODIFY from a different shipment |
| 17 | `S17_PDRY_PICK_DELIVERY_CHANGE` | date-and-time policy (both pairs +2), service P | TENDERED, TENDER_ACCEPTED | origin BLDV |
| 18 | `S18_RDRY_PICK_DELIVERY_CHANGE` | date-and-time policy (both pairs +2), service R | TENDERED, TENDER_ACCEPTED | destination 93600 |
| 19 | `S19_PDRY_PULL_DATE` | pull-date policy (pickup dates today+2, times untouched) | TENDERED, TENDER_ACCEPTED | |
| 20 | `S20_RDRY_PULL_DATE` | pull-date policy (pickup dates today+2, times untouched) | TENDERED, TENDER_ACCEPTED | |
| 21 | `S21_PDRY_ADD_NEW_COMM_DRY_REFER` | adds reefer legs 3-4, commodity -> REEFER | TENDERED, TENDER_ACCEPTED | |
| 22 | `S22_PDRY_SWAP_PDCN_REFER_DRY` (from sheet `Sheet1` since 2026-09-29, group `normal flow`) | **SYNTHETIC mirror of the new S23 pair**: single reefer PDCN ADD (commodity R / REEFER, `DPNY`); MODIFY: commodity D / DRY (`PPNN`), a dry leg added and the reefer leg cut to 1 unit; MODIFY2 empties the reefer leg; origin BLDV -> 21200 on every message (lane rule, 2026-09-30) | TENDERED, TENDER_ACCEPTED (inherited) | ADD, MODIFY, MODIFY2 - built by the harness from the S23 records at the owner's request ("is it possible to replicate this ... just tell how and then go") after the old real pair fell to OPEN; NOT a real export, replace it with one when there is one |
| 23 | `S23_PDRY_SWAP_PDCN_DRY_REFER` (from sheet `Sheet1` since 2026-09-29, group `normal flow`) | single dry PDCN ADD; MODIFY: commodity D -> R (`REEFER`), two reefer legs; MODIFY2 empties the second; origin BLDV -> 21200 on every message (lane rule, 2026-09-30) | TENDERED, TENDER_ACCEPTED (inherited from the replaced row - the Sheet1 cell is `.`; owner: "i dont want pdry in open and planned") | ADD, MODIFY, MODIFY2 - the owner's replacement pair after the old one fell to OPEN at TENDERED / TENDER_ACCEPTED (TMS re-rated, carrier dropped, `run-20260929-134558`); the same TMS behaviour is the thing under test |
| 24 | `S24_PDRY_DELETE_REFER_LEGS_COMM_DRY` | 4 legs -> 2 dry legs, REEFER -> DRY | TENDERED, TENDER_ACCEPTED | |
| 25 | `S25_PDRY_DELETE_DRY_LEGS_COMM_REFER` | dry legs 3-4 emptied | TENDERED, TENDER_ACCEPTED | MODIFY from a different shipment |
| 26 | `S26_ADD_USING_MODIFY` | **MODIFY only** for a never-added id | PLANNED | owner: the desired outcome is that the shipment gets created with NO load id; no status push, the after-MODIFY status read is the observation |
| 27 | `S27_LOAD_SEQUENCE` (from sheet `Sheet1` since 2026-09-29, group `normal flow`) | the ADD already carries the reordered legs, 06:00 / 11:00 stamp times and `FLAG_129` 1 that the old first MODIFY used to bring; ONE MODIFY: second destination 51229 -> 51245, `LOAD_SEQ_130` 001->002, `SECOND_NUM`, `NUM_111`, legs | all four | **the normal flow**: ADD, status push, then the MODIFY in the MODIFY phase - the owner's "first send add then change operational status and then send modify". It REPLACED the FILL IN HERE row of the same name (ADD + 2 MODIFYs, every MODIFY setup since 2026-09-24). Never a setup message, whatever the import switches say. At TENDERED / TENDER_ACCEPTED it tests whether a stop sent after the push attaches |

Rows 8-27 carry the values their real exports carry - origins `LA`, `JKSV`,
`BLDV`, destinations `10275`, `40920`, `41200`, `93600`, `51229/51245`, their
own `SECOND_NUM`, `NUM_111`, `TIME_205` and stamp times. The "use only these
lists" rule below still governs `Quick-Test -Matrix`; the registry reproduces
the owner's payloads as given.

Still to come per the owner: single-PDCN rows and more two-destination rows.

## The DESTINATIONS sheet (2026-09-07) - the different-destination group

The workbook has a second data sheet, `DESTINATIONS`: the same columns plus
`modify3_payload` to `modify5_payload`, for the owner's different-destination
scenarios (one ADD, then 2 to 5 MODIFYs). The 27 rows above are the
**same-destination** group; each row's description now starts with its group
(`same destination - ` / `different destination - `). The tool reads both
sheets into one `scenarios.csv`, numbering the destination rows on from
`S28`; the harness sends `MODIFY`, `MODIFY2` .. `MODIFY5` in order, each
stacking on the last, and the report has a result column per step. The
date policy applies to the first MODIFY only; a later MODIFY that moves a
date in the sheet is noted and kept at the first MODIFY's dates.

Imported 2026-09-07 (12 rows, all four statuses, all `queue=WM`): **48 test
cases, 204 messages**; with the 27 same-destination rows the full run is
**39 scenarios, 135 test cases, 401 messages**.

The rows share one two-stop shipment shape: the ADD is the first stop
(`LA -> 10275`, `LOAD_SEQ_130=001`), and the sheet's MODIFYs alternate
between the second stop (`10261`, `LOAD_SEQ_130=002`, its own `SECOND_NUM`
and `NUM_111`) and the first stop again - so "MODIFY" is usually the
second-stop message and "MODIFY2" is the first stop carrying the actual
change. Two rows carry a **fifth PDCN leg** (`PDCN5_SLOT`, offset 366, added
to the field map for them).

| # | scenario_id | Messages | What changes | Notes |
|---|---|---|---|---|
| 28 | `S28_DD_ALCHOHOL_CHANGE` | ADD, MODIFY, MODIFY2, MODIFY3 | MODIFY2 flips `NON_ALC_FLAG` Y -> N on stop 1 | |
| 29 | `S29_DD_WEIGHT` | ADD, MODIFY, MODIFY2, MODIFY3 | leg slots (units) on both stops | |
| 30 | `S30_DD_ORIGIN` | ADD, MODIFY, MODIFY2, MODIFY3 | MODIFY2 moves `ORIGIN` LA -> STL on stop 1 | |
| 31 | `S31_DD_DATE_AND_TIME` | ADD, MODIFY, MODIFY2, MODIFY3 | MODIFY = stop 2 (delivery +1); date-and-time policy on MODIFY2 (the stop-1 change), MODIFY3 (stop 2) inherits it | since 2026-09-22, where the sheet moves the pickup |
| 32 | `S32_DD_PULL_DATE` | ADD, MODIFY, MODIFY2, MODIFY3 | MODIFY = stop 2 (delivery +1); pull-date policy on MODIFY2 (pickup +2, pull date pinned), MODIFY3 = stop 2 with the moved pickup and its +1 delivery | since 2026-09-22 |
| 33 | `S33_DD_COMM_CHANGE_DRY_REFER` | ADD, MODIFY, MODIFY2, MODIFY3 | MODIFY2 adds reefer legs incl. a 5th, commodity DRY -> REEFER, `STATUS_122` -> DTNY | first `PDCN5_SLOT` use |
| 34 | `S34_DD_COMM_CHANGE_REFER_DRY` | ADD, MODIFY, MODIFY2, MODIFY3 | ADD is reefer with 5 legs; MODIFY2 drops to dry legs, REEFER -> DRY, `STATUS_122` -> PTNN | `PDCN5_SLOT` |
| 35 | `S35_DD_SWAP_COMM_DRY_REFER` | ADD, MODIFY .. MODIFY5 | dry -> reefer legs with a temp leg 3 emptied by MODIFY3, repeated for stop 2 (MODIFY4/5) | five MODIFYs |
| 36 | `S36_DD_SWAP_COMM_REFER_DRY` | ADD, MODIFY .. MODIFY5 | reefer -> dry, same shape | five MODIFYs |
| 37 | `S37_DD_DELETE_COMM_DELETING_DRY_LEGS_FROM_REEFER` | ADD, MODIFY, MODIFY2, MODIFY3 | dry legs removed from a reefer shipment, both stops | |
| 38 | `S38_DD_DELETE_COMM_DELETING_REEFER_LEGS_FROM_DRY` | ADD, MODIFY, MODIFY2, MODIFY3 | reefer legs removed, commodity -> DRY, both stops | |
| 39 | `S39_DD_LOAD_STOP_SEQUENCE` | ADD, MODIFY, MODIFY2 | ADD `52400` seq 001, MODIFY `21200` seq 002, MODIFY2 `53400` seq 003 - a third destination | the three-stop shape |

**The DESTINATIONS rows keep the sheet's day offsets (2026-09-22).** The
"date moves" in these rows were never exports from different days: every
one of the 12 rows gives the second stop (`10261`, seq 002) a delivery
**one day after** the first stop's, and the stop-1 messages keep the ADD's
dates (S39's third stop: five days later). Real traffic does the same
(`payloads/raw add_2_destination_02`: stop 2 delivers the day after stop
1). The tool had flattened every stop to TODAY+7, and the owner's reading
of `run-20260922-171010` was "the payloads maybe created are wrong - they
work for planned but not for other status". So on a `-SheetDateOffsets`
sheet (default `DESTINATIONS`) each MODIFY's dates are the ADD's policy
dates PLUS that message's offset from the sheet, per date field, emitted
where the offset changes from the message before (the specs stack): the
stop-2 message delivers `{{TODAY+8}}`, a message back on stop 1
`{{TODAY+7}}`, S39's third stop `{{TODAY+12}}`. On `S31` / `S32` the pull /
date-and-time policy lands where the SHEET moves the pickup pair - the
stop-1 change (MODIFY2) and the stop-2 change (MODIFY3) - which answers
the 2026-09-07 question below. `FILL IN HERE` is unchanged (S07 / S27
moves still dropped, owner rule 2026-09-06). `tests/16` pins all of it;
the payload proof passes (delivery after pickup on every message).

**Resolved 2026-09-14, reopened 2026-09-15 (which message should the date
policy move on the two-stop rows, and when does the second stop go out?).**
On 2026-09-14 the second-stop message became a SETUP message
(`setup_actions=MODIFY`, sent with the ADD as an Action-ADD stop-add, before
the status push) carrying the ADD's dates, with the policy on MODIFY2. The
reason: on the first full matrix (`run-20260914-020139`) every DD row's
second stop attached at PLANNED and NOT when sent after the push to OPEN /
TENDERED / TENDER_ACCEPTED (owner's errors.csv: "only one leg changed",
"the second leg is not attached"), and real traffic sends the second
destination straight after the first, as an ADD
(`payloads/raw add_2_destination_02_ADD_45674561`).

The next run (`run-20260915-032955`) showed the cost: a second Action-ADD
message right behind the first drops the load to **OPEN (300)** instead of
PLANNED, so all 12 DD rows failed at PLANNED (reached OPEN), at TENDERED
(reached OPEN) and at TENDER_ACCEPTED (no carrier on an unplanned load) -
36 of 135 cases, against 0 of those on the run before. The owner asked for
the normal flow back: the second stop is an ordinary MODIFY after the push
with the sheet's Action, and the policy is on the first MODIFY again (on
`S31` / `S32` that is the stop-2 message, with the stop's fields after the
date pairs). The switches stay in the import tool (`-SetupWithAdd`,
`-StopAddAction ADD`) and the mechanism is tested from a fixture.

**Measured 2026-09-22 (`run-20260922-130256`, all 401 messages MQ OK,
all 134 pushes verified; `SHPM_T` read afterwards - the per-case table is
`out/run-20260922-130256/tms-load-facts.csv`):** a second destination is
a second `SHPM_T` row, `S<id>_2_1`. Every DD case at **PLANNED and OPEN**
has it (2 legs, `NUM_STOP` 3; `S39` 3 legs); at **TENDERED and
TENDER_ACCEPTED** none of `S27`-`S33`, `S37`, `S39` has it (1 leg) - the
stop-2 MODIFY was sent and TMS did not attach it to a tendered load. The
four DD rows that DID get their second leg at TENDERED / TENDER_ACCEPTED
(`S34`, `S35`, `S36`, `S38`) are exactly the ones whose commodity swap
made TMS re-rate the load, drop the carrier and fall to OPEN - the leg
attached once the load was OPEN. So "the second leg was not created" is a
TMS rule about tendered loads, and the harness now writes
`LegsAfterAdd` / `LegsAfterModify` per case so it is read, not guessed.
The way round it is the setup round (second stop before the push, now sent
after the ADD settle wait rather than behind the ADD). `-StopAddAction ADD`
alone (Action ADD on a stop sent after the push) is still untried.

**Decided 2026-09-24 (owner: "send adds, then send modify for the DD
test cases, then go for status push").** `run-20260922-193527` had ruled
the payload bytes out (the sheet's +1 delivery on stop 2 restored, still 1
leg on the same eight rows at TENDERED / TENDER_ACCEPTED), so the owner
switched the setup round on: the registry is generated with
`-SetupWithAdd`, every DD row carries `setup_actions=MODIFY`, and
`tests/16` derives the CSV the same way. Action stays MODIFY. What a DD
case at TENDERED / TENDER_ACCEPTED now tests is a change to a load that
was tendered WITH both stops. S27 cannot take the switch (its new stop is
its last message) and keeps 1 leg at those two statuses by TMS's rule.
First run with the shape: `run-20260924-053913` (13 rows x 4 statuses, ASB)
- see TODO.md.

## The Sheet1 sheet (2026-09-29) - the normal-flow group

A third data sheet, `Sheet1`, same columns. The import tool reads it when
the workbook has it (`-NormalFlowSheets`, default `Sheet1`, group `normal
flow`) and its rows are ALWAYS the normal flow: ADD, status push, then the
MODIFY(s) in the MODIFY phase - `-SetupWithAdd`, `-SetupAllOn` and
`-StopAddAction` do not apply, and the report says so in a NOTE (a row
named `*LOAD*SEQUENCE*` on ANY sheet gets the same flow by name since
2026-09-30 evening, `-NormalFlowOn`). Dates
follow the FILL IN HERE rules (ADD dates kept, no sheet offsets). **A
Sheet1 row whose `test_name` matches a row on an earlier sheet REPLACES
that row** - same id, same position in the CSV, the earlier row dropped
(owner: "dont create a new load sequence, replace the 40 with the 27");
a new name is a new row numbered on after DESTINATIONS. Anywhere else a
repeated name is still an error.

That is how `S27_LOAD_SEQUENCE` became the owner's new pair (ADD with the
reordered legs, then ONE MODIFY adding stop 2 - "first send add then
change operational status and then send modify"), and later the same day
`S23_PDRY_SWAP_PDCN_DRY_REFER` (a new PDRY dry -> reefer swap pair) and
`S22_PDRY_SWAP_PDCN_REFER_DRY` (a SYNTHETIC mirror of that pair, built by
the harness at the owner's request - the one row that is not a real
export): 24 rows now come from FILL IN HERE, 12 from DESTINATIONS, 3 from
Sheet1; still 39 scenarios, 135 cases, 397 messages. **A replacement keeps the replaced
row's statuses and description body unless its own cells say otherwise**
(owner, 2026-09-29: "i dont want pdry in open and planned" - the Sheet1
statuses cell is `.`, which on a fresh row would mean all four; S23 stays
a TENDERED / TENDER_ACCEPTED test). Owner rule (same day): when a new pair
arrives for an existing test it REPLACES the row - never a new test case;
Load Sequence stays as it is. `tests/16` pins the replacements and probes
the rule on a synthetic two-sheet workbook.

**Single-test waits (owner, same day: "wait 60 secs in single tests after
each stage - after all adds 60 secs and 1 stage of modify again wait 60
secs").** A run whose manifest holds exactly ONE test case (one scenario at
one status - the UI's Single test mode) waits `timing.singleTestSettleSeconds`
(60) after the ADDs before the push and 60 s after the MODIFY stage before
the status read, instead of the regression run's 120 s after the ADDs, 150 s
between MODIFY rounds and 260 s after the last MODIFY (2026-09-30; 240
before). Quick-Test's
`-CheckAfterSeconds` is 60 too. **A DD single test keeps the four minutes
after its setup round** (2026-09-30): with 60 s there the push came before
TMS had attached the second stop - one leg at push time in all five DD
single tests that night, and at TENDERED the stop never attached after.

## History

The registry before 2026-09-06 was six hand-written rows (`S02_NONALC_FLIP`,
`S03_ORIGIN_CHANGE`, `S04_DEST_CHANGE`, `S05_DATE_CHANGE`, `S06_UNITS_CHANGE`,
`S07_PULL_DATE_CHANGE`; `S01_BASELINE`, `S07_NEVER_ADDED` and
`S08_DOUBLE_MODIFY` had been removed on 2026-09-03). Their replacements are
rows 1-6 above, built from the owner's own payloads rather than from the
baseline plus a rule. Old regression CSVs under `results/` still carry the old
ids. The `modify_ship_id=NEW` and `modify2_fields` shapes stay proven from
`tests/fixtures/scenarios-shapes.csv`.

## Values to draw from (Quick-Test)

Origins (4 chars, space-padded): `STL`, `FCL`, `OHCO`, `CRTV`
Destinations (5-digit): `30500`, `21200`, `40920`, `13733`
Units / pieces: `2400` / `20`

`.\Quick-Test.ps1 -Matrix` runs every origin x destination pair - 16
shipments, or 32 with `-BothQueues`. Quick-Test keeps to these lists; the
registry does not (see above).

## Observations worth checking

- **Dates are `YYYYMMDD`** (year-month-day, proven by the Logic App rejecting
  a month-14 value when the harness briefly wrote day-month). The rule is: no
  date in the past (today is allowed), delivery not before pickup. Same-day
  delivery is accepted by the rule (11 of the 75 raw export records have it)
  though no shipped row uses it: the registry's dates come from the owner's
  policy above, never from the sheet. The HHMMSS of each stamp is its own
  field (`*_TIME_*`), copied from the ADD payload and changed only by the
  date-policy MODIFYs. `DATE_197`, the pull date, follows the pickup on
  every message except a pull-date MODIFY, where it stays at the ADD's value
  as it does in every real pull-date export (2026-09-14).
- **`NUM_111` co-varies with the leg set.** In the owner's pairs it changes
  on every MODIFY that adds, removes or re-types a leg (039610 for the dry
  115303/111103 pair, 269022 for the reefer 111194/115394 pair, ...) and
  stays put on a plain weight change. Meaning still unknown; the registry
  carries the real values.
- **`STATUS_122` P -> D and back** rides along with every commodity change
  (`PTNN` -> `DTNN` / `DTNY`; `PPNN` -> `DPNY` on the PDRY rows). Also
  reproduced as given.
- **PDCN legs 3 and 4 are empty on some shipments**, so item count varies.
  The empty-slot shape is nine spaces, `000000000000.00000000`, one space.

## The PDRY lane and the manual step at the gate (owner, 2026-09-30)

"For S22 and S23 related to PDRY we need to make sure the origin is BLDV
and destination is 21200 always - it needs that particular combination
only." The import tool's `-LaneRules` (default `'*PDRY*'` -> `ORIGIN_1` /
`ORIGIN_2` `BLDV`, `CODE_217` `BV`, `DESTINATION` `21200`) forces those
fields onto EVERY message of a row whose test_name matches, before the
diffs, so the ADD carries them and no MODIFY undoes them; a NOTE in the
import report says so. The five other PDRY rows on `FILL IN HERE` (S17,
S19, S21, S24, S25) already had that lane from the sheet - real PDRY
traffic is `BLDV -> 21200` (CONTEXT.md) - so only the Sheet1 pair (S23) and
its synthetic mirror (S22), which sat on the baseline origin FCL, changed.
`-LaneRules @{}` turns it off.

"If this test case is involved - single test or regression - put a note to
change the carrier to SCDS and service id to P-DRY after the operational
status change phase where you usually stop - make it highlighted."
`config.manualSteps` holds the rule (`match` `*PDRY*`, `step` "Change the
CARRIER to SCDS and the SERVICE ID to P-DRY on these loads in TMS ...").
`Send-Payloads` prints the matched steps as a framed banner (yellow on
dark red) listing every matching case with its shipment id and load id;
the UI shows the same banner in the log, a red notice above the gate and
a red gate checkbox reading "I have done the MANUAL STEP above ...".
Nothing appears on a run without such a case. **Since 2026-10-30 the step
sits at the STOP BEFORE THE STATUS PUSH** (`manualSteps.beforeStatusPush`;
owner: "pdry changes can only be done in planned status and hence we need
to wait after setup messages"): a regression run ends its ADD phase after
the setup messages, before any push, with the banner and
`check-before-push.csv`; the owner makes the change while the loads are
PLANNED, then the push stage (`Send-Payloads -MsgTypes ADD -Resume`, the
UI's **Push Status**) tenders them. **The step is picked by the SERVICE
the ADD record carries** (2026-10-30 evening, after the first run of the
stop: the dry PDRY loads tendered on SCDS P-DRY, the three reefer ones -
S22, S24, S25, whose record says `P-REEFER` - were set to MATU P-REEFER
and TMS refused the tender with "Rating failed for Load"; owner: "please
also include R-dry test cases - and also mention what to change to MATU,
P-REEFER, 1LARP; SCDS, P-DRY, 1BVDP; UP, R-DRY, SLDR"): three entries,
each with a `service` pattern over bytes 221-230 of the record - PDRY +
P-REEFER -> carrier MATU, service P-REEFER, equipment 1LARP; PDRY + P-DRY
-> SCDS, P-DRY, 1BVDP; RDRY + R-DRY -> UP, R-DRY, SLDR - and the banner
prints each load's record service next to its ids. The rating question
is TMS's: in the Azure database the only MATU P-REEFER loads from BLDV
are those six, all stuck at PLANNED, while MATU P-REEFER tenders fine
from LA / CAMO. `afterStatusPush` (the Send MODIFY
gate, where the step sat from 2026-09-30) is empty and still honoured. A
single test does not stop, so a PDRY single test still shows the step
after its push, at the only gate it has - make the change there if TMS
allows it, or run the row in a regression matrix.

## Two-stop DD rows are re-planned from OPEN (owner, 2026-10-30)

`run-20261030-164849` (the first full matrix on WM since the profile moved
back): all 33 two-stop DD cases (S28-S38) at PLANNED, TENDERED and
TENDER_ACCEPTED were found at OPEN before their push - the second stop had
attached (3 stops, 2 legs, carrier assigned) and TMS moved the load from
PLANNED to OPEN. Byte-identical payloads and the same timing (ADD to setup
205-309 s, 240 s settle) had held PLANNED on 2026-10-23 through ASB, so the
change is on the TMS / Logic App side. The 12 DD cases at OPEN and every
single-stop row passed.

Owner: "DD setups are gonna lead to it being in open so change to planned
first and then tender or tender accept and keep carrier code as wenl" -
and, asked how WENL applies, "only when TMS left no carrier". So a case
with a setup message that is FOUND at OPEN before its push now walks the
WRS / WMS ladder: `setLoadToPlanned`, then the tender, then the accept, the
carrier read from the load after the planning step and WENL used only when
the load has none (`config.statusApi.setupCases`; `Set-ShipmentStatus
-FallbackCarrierCode`). The status found before the push stays in the
regression CSV's `StatusAfterAdd` (OPEN) and the re-plan is in the Notes,
so what TMS did is still visible. What such a case tests is now "a
two-stop load re-planned by the API, then tendered / accepted, then
modified". A single-stop load at OPEN is still refused by name, and so is
a setup case at OPEN on a SOAP queue whose
`config.statusApi.operations.setLoadToPlanned` names no operation (since
2026-11-02 the SOAP side plans a load through that entry). First live
run of this walk owed (TODO 2026-10-30).
## The non-SSM registry - `scenarios-nonssm.csv` (owner, 2026-10-06)

"I wanna add another set of regression testing - modifynonssm, i have put
payloads in scenario-template in modifynonssm sheet - the add opens the
shipments in open operational status - modify non ssm is different
workflow so please add another button for that ... In wms test case the
RMR key is the 6 digit shipment number and other 4 test cases after data
is the shipment number starting with 2 and a 8 digit number."

The `Modify Nonssm` sheet (columns Test Case / ADD / Modify / Notes) holds
five pairs of a different shape from everything above, so it is its OWN
registry, generated by

```
.\tools\Import-ScenarioSheet.ps1 -SheetName 'Modify Nonssm' -OutPath scenarios-nonssm.csv -Force
```

and never mixed into `scenarios.csv` (the default sheet list does not read
it). `tests/16` pins it against the sheet like the SSM registry. Each row
names its **message family** (`config.families`) in the `family` column:

| rows | family | shape | id | TMS key | after ADD |
|---|---|---|---|---|---|
| Non Alc, Origin Change, Destination Change, PickUp Change_WRS | `WRS` | SenderID WRS, a 194-char `<Data>` record (`fieldmap-wrs.csv`); the stamps sit at the SSM offsets 49/63/77/91, the weight at 113, the alc flag at 126 | the 8-digit number at offset 1, starting with 2 | `W<id>_1` | OPEN (300), no carrier - then pushed up (2026-10-08) |
| PickUp Change_WMS | `WMS` | an RMRLoadDetails XML with no PCSHeader - the whole 860-char message is the record, its fixed-width attributes the fields (`fieldmap-wms.csv`); `SMTStatus` NEW / MODIFIED is the action | the 6-digit `RMRKey` (+ a space) | `R14<id>` (BLDV's prefix since the 2026-10-08 payload; R90 was GRAN's) | OPEN (300) - then pushed up (2026-10-08) |

Both facts about the TMS side were PROBED on 2026-10-06 against the
owner's own sends of these payloads (W25575671_1 .. W25575676_1, R90639829
and the earlier R90639824..27 / R90629222, every one at
`CUR_OPTLSTAT_ID` 300). Until 2026-10-08 the flow stopped there: verify
OPEN, no call, one case per row. **Since 2026-10-08 every row runs at
all four statuses** (owner: "for modify non ssm testing only open is
getting tested for regression testing - i want all status"), so the
registry carries a blank `applicable_statuses` on each row and the flow
is: ADD, the WM settle wait, the **push UP from OPEN** (OPEN: no call,
verified; PLANNED: `setLoadToPlanned` - the APIM JSON template on the
queue carrying AZURE_TMS, or on the SOAP (ASB) side the operation
`config.statusApi.operations.setLoadToPlanned` names (owner, 2026-11-02:
"modify non ssm for asb queue is not working use the soap calls we use
for modify and follow the same rules as wm queues in terms of carrier
id" - the same walk and carrier rules, SOAP envelopes; blank name = that
queue refused by name, as before);
TENDERED: that, then the tender; TENDER_ACCEPTED: then the accept - each
verified in the WM load database, the carrier read from the load once it
is PLANNED and never defaulted), the gate, the MODIFY round, a 250 s
wait (`timing.afterLastModifySettleByFamily`, owner: "after modify sent
in non modify ssm wait for 250 secs then genrate report"), the status
after MODIFY, the report. 5 rows x 4 statuses = 20 cases. A row may
still narrow its statuses in the sheet like an SSM row.

What the import tool does differently on a non-SSM row: the ADD is diffed
against the family's baseline with the family's field map (an unexplained
byte still fails the row with its offset); every date field (the field
map's `kind` column, `date:yyyyMMdd` on WRS, `date:ddMMyyyy` on WMS) is
emitted RELATIVE to the ADD's earliest date - `{{TODAY}}`, `{{TODAY+1}}`,
`{{TODAY+30|ddMMyyyy}}` - so the sheet's day structure survives (pickup
latest the day after earliest, delivery latest a week on, the pickup
change a month later) and the row never goes stale; the id field(s) and
the action field are stamped by the generator, not copied; none of the
SSM rules apply (origin destinations, lane rules, stop-adds, setup, the
pull / date policy). The family baselines are data: `templates/
record-baseline-wrs.txt` and `templates/record-baseline-wms.xml`, written
by the tool from the sheet's first ADD of each family when missing
(gitignored with the SSM baseline). The S03 and S04 rows carry two 14-char
run stamps (`STAMP_133` / `STAMP_161`) copied verbatim from the sheet -
export timestamps, kept as the owner's payloads have them.

Ids come from each family's own band and watermark (`config.families.
<name>.idAllocation`: WRS 28000001.., 8 digits; WMS 800001.., 6 digits;
`state/next_id_wrs.txt` / `next_id_wms.txt`), never from the SSM pool;
PreFlight proves absence with the family's key before any ADD. The
regression CSV, the status CSVs and the report carry these cases exactly
like SSM ones (`S01_NON_ALC@OPEN`, load id, status after ADD = OPEN,
status after MODIFY, the Changes groups the WRS map's field names belong
to - origin, dest, pickup, delivery, alc; `config.loadDatabase.changeFacts`
lists `ORIGIN` / `DESTINATION_1` / `DESTINATION_2` next to the SSM names).

**The WRS lane is the SSM lane the other way round** (owner, 2026-10-08:
"the origin and destination interchanged accidentally when adding
payloads and that means the report will also have wrong details"). A
trade return runs from the customer back to the brewery, and the WM TMS
stores it so: `W28000053_1` has `FRM_SHPG_LOC_CD` 71429 (the 5-digit
code at offset 31) and `TO_SHPG_LOC_CD` STL (the brewery code at 27 /
40) - probed read-only the same evening. The 2026-10-06 field map had
named those offsets after the SSM record, where the brewery is the
origin, so every "origin" / "dest" Changes cell on a WRS case would have
read the wrong column. Since 2026-10-08 `fieldmap-wrs.csv` calls them
`ORIGIN` (31) and `DESTINATION_1` / `DESTINATION_2` (27 / 40) and the
registry was regenerated (values identical, names swapped). **That
leaves the two row NAMES the wrong way round**: the sheet's "Origin
Change" row moves the brewery code (STL -> JKSV), which TMS holds as the
destination, and "Destination Change" moves the customer code (71429 ->
01240), the origin. The harness reports what TMS holds, so the Changes
cell on `S02_ORIGIN_CHANGE` reads `dest=...` and on
`S03_DESTINATION_CHANGE` `origin=...`. The names are the owner's (Test
Case cells on the `Modify Nonssm` sheet): swap the two names, or the two
payload pairs, and regenerate.
