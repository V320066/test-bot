# TODO

## 2026-10-08 - the non-SSM families are pushed to ALL FOUR statuses, walking up from OPEN - UNTESTED LIVE

Owner: "for modify non ssm testing only open is gettingn tested fior
regression testing - i want all status". The 2026-10-06 build pinned the
WRS / WMS families to the one status their ADD lands on (`statusPush
false`, OPEN only); the owner wants the matrix there too.

**Built:**

- `lib/StatusApi.Common.ps1`: the transition map is keyed by where the
  load STARTS (`$script:StatusTransitionMapFrom`; the PLANNED entry is the
  old SSM map, byte for byte, still reachable as `$script:
  StatusTransitionMap`). `Get-StatusTransitionPlan -FromStatus` (blank =
  PLANNED). From OPEN: OPEN = no call; PLANNED = `setLoadToPlanned`;
  TENDERED = `setLoadToPlanned`, `processTender`; TENDER_ACCEPTED = those
  plus `processTenderAccept`. `Set-ShipmentStatus -FromStatus` builds the
  ladder from the start (`OPEN -> PLANNED -> TENDERED -> TENDER_ACCEPTED`),
  so a load found further up is met where it is (planning step skipped),
  one off the ladder refused by name, one past the target failed by name -
  the 2026-10-05 rules, one rung lower. The carrier is read right before
  the first tender when the walk starts with a planning step (an OPEN load
  has none - probed 2026-10-06), up front otherwise as before; no carrier
  = tender held back, the result says "set to PLANNED and nothing more was
  sent". `setLoadToPlanned` maps to the APIM `json.templates.
  setLoadToPlanned` (the brief's body, previously carried unused); on the
  SOAP path `Invoke-StatusApiOperation` returns a failed result naming the
  missing envelope - never a guessed operation name.
- `config.json`: `families.WRS/WMS.statusPush` true (`addLandsAt` OPEN
  unchanged); comments on families, registries and the planning template.
- `Send-Payloads.ps1`: `Get-RowLandsAt` / `Test-RowNeedsCall` (a call is
  owed at any status but the family's landing one - the APIM secret check
  and the byQueue fail-fast use it instead of the literal PLANNED);
  `-FromStatus (Get-RowLandsAt $row)` on the sequential push and
  `FromStatus` on each parallel work item; the header line per pushed
  family names its walk.
- Loader: unchanged code - a pushed family's blank `applicable_statuses`
  is the four, a `statusPush false` family's still its one status.
  `tools/Import-ScenarioSheet.ps1`: a pushed family keeps the sheet's
  statuses cell like an SSM row (blank = all four); **`scenarios-nonssm.csv`
  regenerated: identical apart from the now-blank statuses column**
  (diffed before replacing; 5 rows x 4 = 20 cases).
- UI: the Modify Non-SSM hint reads "pushed from there to every applicable
  status"; the Run button is `Run ADD + Push Status` in every mode.
- **The wait after the last MODIFY of a non-SSM run is 250 s** (owner,
  later on 2026-10-08: "after modify sent in non modify ssm wait for 250
  secs then genrate report"): `timing.afterLastModifySettleByFamily`
  (family -> seconds, WRS / WMS 250; `Get-FamilySettleSeconds` in
  Send-Payloads), applied after the queue's own value (WM 150, kept for
  SSM) and after the single-test rule, so it stands in a single test too;
  the floors only raise it. The status read follows the wait and the UI's
  Publish-RunReport follows the MODIFY phase as before - nothing about the
  report moved. `tests/13` pins the value and the order.
- Tests: `tests/13` (+6: the from-OPEN map, the full walk on the APIM fake
  with the carrier appearing at PLANNED, the held-back tender, meeting the
  load where it is, SSM untouched, the SOAP refusal, Send-Payloads' wiring),
  `tests/17` (pushed, blank = four, a `statusPush false` config still
  refuses a second status, the shipped registry at all four, the UI
  wording), `tests/16` (the registry against the sheet, derived the same
  way). Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md, RUNBOOK c3.

- **The Legs / Changes blanks on every non-SSM case** (owner, 2026-10-08
  evening: "do not change or update db but i can see the fields empty for
  after add and after modify in non ssm modify"; run-20261008-212802:
  Legs 0 and `alc=-` / `origin=-` / `dest=-` / `pickup=-, delivery=-` on
  all 16 WRS cases). Not the database: a read-only probe found
  `W28000053_1` with origin 71429, destination STL, RFRC_NUM3 Y, commodity
  TRADERETURN. The legs / leg-details readers kept only rows whose suffix
  after the key prefix matched the hard-coded SSM shape `^\d+_\d+$`
  (`S<id>_<n>_<m>`), so `W28000053_1` (suffix `1`) and `R90639829`
  (suffix empty) were dropped before they were counted. Now
  `loadDatabase.legsRowPattern` (section default `^\d+_\d+$`, validated
  as a regex) and `config.families.<name>.loadDatabase.legsRowPattern`
  (WRS `^\d+$`, WMS `^(_\d+)?$`), merged by `Resolve-HarnessConfigForFamily`
  with the key formats, read by `Get-LoadDbSettings` / `Get-HarnessFamily`,
  applied by `Test-LoadDbLegRow` in both readers. The probe through the
  fixed readers returns the WRS rows; nothing was written anywhere.
  `tests/15` (+1) and `tests/17` pin it. The next non-SSM run should show
  Legs 1 and the alc / origin / dest / pickup / delivery values. Still
  blank by design: a WRS weight change (the `weight` group names the SSM
  PDCN slots) and every WMS Changes cell (no group names its fields) -
  add a group in `changeFacts`, never code.

- **The WRS origin / destination names were the wrong way round** (owner,
  2026-10-08, after the legs fix: "the origin and destination
  interchnaged accedentaly when adding payloads and that means the report
  will also have wrong details"). The 2026-10-06 `fieldmap-wrs.csv`
  copied the SSM layout's names - ORIGIN_1 at 27, DESTINATION at 31,
  ORIGIN_2 at 40 - but a trade return runs customer -> brewery and the
  WM TMS stores it so: `W28000053_1` FRM_SHPG_LOC_CD 71429 (offset 31),
  TO_SHPG_LOC_CD STL (27 / 40); W28000066_1 (after the "Origin Change"
  MODIFY) FRM 40908, TO JKSV. Read-only probe, nothing written. So the
  Changes cells (origin -> FRM, dest -> TO by the changeFacts groups)
  would have read the wrong column on every WRS case. Renamed: `ORIGIN`
  (31), `DESTINATION_1` (27), `DESTINATION_2` (40), with the probe in
  the notes; `changeFacts` origin group + `ORIGIN`, dest group +
  `DESTINATION_1` / `DESTINATION_2` (config); `scenarios-nonssm.csv`
  regenerated - values identical, only the names swapped (diffed);
  `tests/17` pins the names and that the SSM ones are gone from the WRS
  map. NOT changed: the owner's row names - "Origin Change" (S02) moves
  the brewery code, i.e. the TMS DESTINATION, and "Destination Change"
  (S03) the customer code, the ORIGIN. The Changes cells now say which
  column really moved (`dest=` on S02, `origin=` on S03); the names are
  Test Case cells on the sheet, the owner's to swap (then regenerate).
  Whether the SSM-style names were wrong on the WMS map too is moot: no
  changeFacts group names a WMS field.

- **The WMS payload was replaced on the sheet** (owner, 2026-10-08
  evening: "wms payload was wrong i have added new - scenario-template").
  The new `Modify Nonssm` WMS pair is a BLDV message (RMRKey 299417,
  BreweryCode BLDV, Destination 23110, Origin 23100), same 860-char shape
  - `fieldmap-wms.csv` covers it with no unexplained byte - and its MODIFY
  moves the scheduled / ship TIME 0800 -> 0900 (the old GRAN pair moved
  the scheduled DATE a month). Done: the GRAN baseline
  (`templates/record-baseline-wms.xml`, data, gitignored) set aside and
  the tool rewrote it from the sheet's new ADD, so the S05 ADD fields are
  the dates again rather than every BLDV attribute as a diff;
  `scenarios-nonssm.csv` regenerated (only S05 changed, diffed). The TMS
  key follows the brewery: the owner's own send of the new payload sits
  as `R14299417` (FRM BLDV, TO 23110, 2026-10-08 22:28 UTC; eight R14
  rows since 2026-09-25, all BLDV -> 23110; read-only probe), so
  `config.families.WMS.loadDatabase` is `R14{SHIPMENT_ID}` /
  `R14{SHIPMENT_ID}%` now (R90 was GRAN's; the fieldmap / config notes
  carry both). The `pickup` changeFacts group now also names
  `SCHEDULED_DATE` / `SCHEDULED_TIME` / `SHIP_DATE` / `SHIP_TIME`, so the
  S05 Changes cell shows the pickup window (FRM_PKUP_DTT / TO_PKUP_DTT)
  instead of staying blank; REQUEST_DATE / REQUEST_TIME are in no group
  (whether they are the delivery window is unproven). Note the WMS row
  in TMS has `FRM_SHPG_LOC_CD` = the brewery code (BLDV) and
  `TO_SHPG_LOC_CD` = the Destination attribute (23110), not the Origin
  attribute. `tests/15` / `tests/17` pin the R14 key; the S05 pin is the
  new MODIFY. The WMS case has still not run live through the matrix.

- **WMS pushes state the carrier NFIL** (owner, 2026-10-08, right after
  the payload swap: "when pushing status for wms you need to give carrier
  code for wms as NFIL"). `config.families.WMS.statusApi.carrierCode`
  (read by `Get-HarnessFamily` as `CarrierCode`, validated 2-10
  alphanumerics; SSM / WRS '') -> `Get-RowCarrierCode` in Send-Payloads ->
  `Set-ShipmentStatus -CarrierCode` on the sequential push and on each
  parallel work item. In the walk a stated carrier is used as given: the
  load's CARR_CD is never read, the accept carries `carrierId NFIL`, and
  the result Note reads "carrier NFIL stated by the caller (not read from
  the load)" so the regression Notes show it. The tender template names
  no carrier, so the tender goes out unchanged - if the WM TMS refuses to
  tender a carrier-less WMS load, the APIM body will say so verbatim and
  the tender template would need a `carrierId` (config, and then every
  family must supply one, so a per-family template rather than the shared
  one). The "never default a carrier" rule stands: this is one family's
  stated value, the section still has no default. `tests/13` (+1) and
  `tests/17` pin it. **Live, `run-20261009-022657` (20 cases, the first
  full non-SSM matrix): all 16 WRS cases passed; the 4 WMS cases never
  reached the stated carrier - the step BEFORE it failed: `Cannot set
  load 23764981 to Planned: rating failed.` on PLANNED, TENDERED and
  TENDER_ACCEPTED alike (OPEN passed, no call).** The read-only probe
  after the run: our R14800001..08 all sit at 300 with no carrier, no
  service; the owner's own R14299418 / 19 / 20 (sent 22:35) sit at 305 /
  320 / 320 with CARR_CD NFIL, SRVC_CD BBBK-DRY, EQMT_TYP 1BVDT - so a
  BLDV WMS load CAN be planned, but only once NFIL is on it, and the
  brief's SetLoadToPlanned body carries no carrier. Open question for
  the owner: how were 299418-20 given NFIL - the TMS screen, or an API
  body (a carrier on SetLoadToPlanned / Tender)? Then either that body
  becomes the WMS family's template, or the WMS flow gets a manual step
  before the push (`-MsgTypes ADD -SkipStatusPush`, assign NFIL in TMS,
  `-MsgTypes ADD -Resume` to push - the ladder makes the re-push
  idempotent). Also seen again: S02 / S03 @TENDER_ACCEPTED (the lane
  changes) fell back to OPEN after their MODIFY, as on 212802.
  **PARKED by the owner (2026-10-09: "the wrs is working and only wms is
  not working - we will work on that later")**: WRS is accepted as
  working; the WMS planning question waits for the owner. Until then a
  non-SSM matrix run carries the three failing WMS cases (PLANNED,
  TENDERED, TENDER_ACCEPTED - OPEN passes); to leave them out, set the
  WMS row's `enabled` to N on the `Modify Nonssm` sheet and regenerate -
  never by hand in the CSV (tests/16).

**Not done / still owed:** (1) ~~the first LIVE walk from OPEN~~ - DONE
by the owner the same evening: `run-20261008-212802`, 16 WRS cases, all
four statuses reached and verified (OPEN no call; PLANNED via
`setLoadToPlanned`, which also assigned the carrier - HJCS SLPR-DRY or
WENL T-TR; TENDERED; TENDER_ACCEPTED). Two TENDER_ACCEPTED cases
(S02 / S03) fell back to OPEN after their MODIFY - read and recorded, the
TMS side's doing. An earlier run that evening (`run-20261008-212312`)
went to the ASB queue by mistake: SOAP, no `setLoadToPlanned` envelope,
refused by name as designed. (1b) The WMS row (S05) has not run live
since the matrix switch. (2) A single non-SSM
case at one status is headless only (`Generate-Payloads -ScenarioCsv
scenarios-nonssm.csv -Only <id> -Statuses <status>`); the UI's Single
test mode still reads the SSM registry. (3) `setLoadToPlanned` on a SOAP
queue would need an operation name probed with
`tools/Probe-StatusApiOperation.ps1` first; no non-SSM row targets one.

## 2026-10-06 - MESSAGE FAMILIES: the Modify Non-SSM registry (WRS + WMS), a third UI mode - UNTESTED LIVE

Owner: "i wanna add another set of regression testing - modifynonssm, i
have put payloads in scenario-template in modifynonssm sheet - the add
opens the shipments in open operational status - modify non ssm is
different workflow so please add another button for that to change test
cases page - In wms test case the RMR key is the 6 digit shipment number
and other 4 test cases after data is the shipment number starting with 2
and a 8 digit number".

The sheet `Modify Nonssm` (columns Test Case / ADD / Modify / Notes) holds
five pairs of TWO shapes the harness had never seen:

- four `WRS` records (SenderID WRS, DestinationID ITM): a 194-char `<Data>`
  record, the 8-digit number (25575671..76 - starting with 2) at offset 1
  with no leading zero, the four stamps at the SSM offsets 49/63/77/91,
  weight at 113-117, a `TTNNYNNN` flag block at 122-129 (alc flag at 126,
  as on SSM), two 14-char run stamps at 133 / 161. `fieldmap-wrs.csv`.
- one `WMS` message: `<MessageData><ControlData .../><ApplicationData>
  <RMRLoadDetails .../>` - no PCSHeader, no `<Data>`; 860 chars of
  fixed-width attributes. `RMRKey="639829 "` (6 digits + a space) is the
  shipment number; `SMTStatus` is `NEW` on the ADD and `MODIFIED` on the
  MODIFY (the action); the dates are DAY-MONTH-YEAR. `fieldmap-wms.csv`
  (offsets into the whole message).

**Probed read-only in the WM TMS (Azure SQL) before designing anything:**
the owner's own sends of exactly these payloads sit as `SHPM_T.SHPM_NUM`
`W25575671_1` .. `W25575676_1` (CRTD_DTT 2026-10-06 17:56-18:07 UTC, each
with a load, `CUR_OPTLSTAT_ID` 300 = OPEN, no carrier) and `R90639829`
(2026-10-02, 300). Every R-row's prefix follows the brewery (GRAN R90...,
BLDV R14..., JKSV R7...); the sheet's WMS export is GRAN, so the key is
`R90{SHIPMENT_ID}`, noted as GRAN-only in config. "The add opens the
shipments in open" is therefore a database fact, not an assumption.

**Built - generalised as MESSAGE FAMILIES, never special-cased:**

- `config.families` (WRS, WMS; SSM is the implicit default built from the
  shipped keys): envelope or `recordIs: payload`, `fieldMap`, `baseline`,
  `idFields`, `actionField` (WMS), `idAllocation` {start, max, width,
  stateFile}, `addLandsAt: OPEN`, `statusPush: false`, `loadDatabase`
  {shipmentKeyFormat, legsKeyFormat}. `config.registries` names the two
  registries. Lib: `Get-HarnessFamilyNames` / `Get-HarnessFamily` /
  `Get-HarnessFamilyAssets` (cached map + baseline + template) /
  `Get-RowFamily` / `Resolve-HarnessConfigForFamily` (the key, after the
  queue resolution) / `Get-FamilyPayloadRecord` / `New-FamilyPayload` /
  `Get-FamilyIdFieldDefaults`; `Reserve-ShipmentIds -Family` (own band +
  watermark, never the pool); `Import-HarnessFieldMap` reads a `kind`
  column (`date:<8-char pattern>`); `ConvertTo/From-HarnessDate -Format`;
  `{{TODAY+n|ddMMyyyy}}` tokens; the scenario loader's `family` column
  (+ `-FieldMaps` by family; a never-pushed family runs at `addLandsAt`
  only, anything else refused; `modify_ship_id` width follows the family).
- `Generate-Payloads`: per-row family assets, one id queue per family,
  the family's Action strings / id-field defaults / action field,
  `Family` column in the manifest. `Test-Payload`: per family - envelope
  checks for `data` families, "no PCSHeader" + `SMT_STATUS` per message
  kind for `payload` ones, the family's id fields. `Verify-Ids`: ids
  grouped by queue AND family, each resolved with its key (`W28000001_1`,
  `R90800001` - proved live, PreFlight on a scratch run: all absent; the
  owner's existing rows FOUND through the same path). `Send-Payloads`:
  one reader set per family (same database, the family's key, the SSM
  set's password - no second prompt), `Read-StatusName -Row`,
  `Get-FamilyReaders`, `Test-RowPushed`; a never-pushed case goes through
  `Set-ShipmentStatus -VerifyOnly` (new switch: no call, the PLANNED path
  for any target - OPEN found = pass with a note, anything else fails by
  name, MODIFY withheld), the parallel worker builds readers per family
  and passes VerifyOnly per item; the APIM secret is not demanded for a
  run of never-pushed cases; `Get-CaseChangeLabels` reads the family's
  map / baseline. The 220-MODIFY perf feed earlier today used none of this.
- `tools/Import-ScenarioSheet.ps1`: `-SheetFamily @{ 'Modify Nonssm' =
  'WRS' }`, `-FamilyByName @{ '*WMS*' = 'WMS' }`, header aliases (Test Case
  / ADD / Modify / Notes), a per-family context swapped in per row (the
  helpers keep reading `$fieldMap` / `$baseline` / `$covered` from the
  script scope), `Get-MessageParts` family-aware (record, id field, the
  action from `SMTStatus`), and for a non-SSM row: dates RELATIVE to the
  ADD's earliest date per message (`Get-RelativeDatePairs`, in the
  field's own pattern), the plain diff for everything else, no SSM rules,
  statuses = `addLandsAt`, the `family` cell. A missing family baseline is
  taken from the sheet's first ADD of that family and WRITTEN with
  `-OutPath` (`templates/record-baseline-wrs.txt` 194 chars,
  `record-baseline-wms.xml` 860 chars - gitignored data). The CSV header
  gained a trailing `family` column, so **`scenarios.csv` was regenerated
  with the standard command: byte-identical apart from that column**
  (verified).
- `scenarios-nonssm.csv`: S01_NON_ALC .. S04_PICKUP_CHANGE_WRS (WRS),
  S05_PICKUP_CHANGE_WMS (WMS), all `OPEN`. The generated payloads were
  masked-byte-compared with the sheet: WRS identical apart from ids and
  dates; WMS identical apart from RMRKey and the three dates.
- UI: a third radio **Modify Non-SSM** (off when the registry is missing,
  reason in the startup log) switches `$script:AllScenarios` to the
  non-SSM registry (loaded by the same loader with every family's map),
  the Run button reads `Run ADD + Verify OPEN`, `Start-Work -RegistryCsv`
  hands the file to Generate-Payloads; gate and scripts unchanged.
- Tests: `tests/17-Families.Tests.ps1` (families, key resolution, tokens,
  field-map kinds, loader, id bands, generator on SYNTHETIC fixtures
  `tests/fixtures/family-wrs-baseline.txt` / `family-wms-baseline.xml`,
  Test-Payload pass + three refusals, `-VerifyOnly`, dry run, UI wiring,
  the shipped registry), `tests/16` (+2: the non-SSM registry against the
  sheet, the SSM registry untouched). Docs: CLAUDE.md, SCENARIOS.md,
  RUNBOOK c3 (the commands), config notes.

**Not done / still owed:** (1) the first LIVE non-SSM run - the owner runs
live cases themselves; the proof is `status-results.csv` showing
"verified at OPEN" per case and a status after MODIFY, and PostRun finding
`W<id>_1` / `R90<id>`. (2) The WMS key prefix is GRAN's; a WMS row from
another brewery needs its own family entry. (3) The `Changes` cells for a
WMS case stay blank (no changeFacts group names its fields); WRS cases get
the origin / destination / date / alc groups by shared field names.
(4) `Quick-Test.ps1` is SSM-only, untouched. (5) Id bands 28000001+ and
800001+ are the harness's own choice (the owner's exports are 2557xxxx and
6398xx); PreFlight guards collisions either way.

## 2026-10-05 - the WM queue's status API is JSON (Azure APIM): wired as a second transport under statusApi.byQueue

Owner: "for PCS.WM.I2.PAYLOAD we were unable to change operational status
as it needed json api calls instead of soap calls which was used in
PCS.WM.I2.PAYLOAD_ASB, so only for this queue i wanted to change those api
calls". `run-20261005-183137` (12 WM cases) showed the fail-fast from
2026-09-30 doing its job: 3 PLANNED passed, the 9 that need a call were
`NOT PUSHED` ("no status API of its own"). The owner's brief (prompt.md)
gives the endpoint, the header and the four request bodies.

- `config.json statusApi.byQueue."PCS.WM.I2.PAYLOAD"`: baseUrl (the APIM
  `transportLoadUpdates` route, `%2F` kept), environment APIM-NONPROD,
  credentialTarget `TMS_APIM_KEY`, `protocol: json`,
  `json.subscriptionKeyHeader`, `json.templates` (returnToOpen, tender,
  tenderAccept, setLoadToPlanned - the brief's bodies byte for byte, with
  `{{loadId}}` / `{{planId}}` / `{{carrierId}}` placeholders).
- `lib/StatusApi.Common.ps1`: `Get-StatusApiSettings` carries `Protocol`,
  `JsonTemplates`, `SubscriptionKeyHeader` (json without templates is
  refused up front); `New-StatusApiJsonBody` + `Copy-StatusApiJsonNode` /
  `Find-StatusApiJsonPlaceholders` (structural substitution, unfilled
  placeholder = failed result, no call); `Invoke-StatusApiRequest
  -Protocol / -KeyHeader` (json: key header + application/json; soap:
  unchanged; posts `[uri]$Url` so `%2F` survives; the fake transport gets
  the protocol as a 4th argument); `Invoke-StatusApiOperation` branches on
  the settings' protocol for the body and for failure semantics
  (`Get-StatusApiJsonErrorText`: non-2xx = failure, body verbatim, 4xx not
  retried). Token resolution is per target: `Get-StatusApiCredentialTarget`,
  `Get-StatusApiEnvToken` (TMS_STATUS_API keeps TMS_STATUS_API_TOKEN; any
  other target reads `<target>_TOKEN` then the bare `<target>`, so the
  WM key is `TMS_APIM_KEY` - the same variable `tools/tms_load.py` reads),
  prompt cache per target (`$script:StatusApiTokens`).
- `Send-Payloads`: the parallel status worker now takes the run's queue
  and resolves the config (it never did - with parallelPushes 1 the
  sequential path hid it); the header line names the protocol. The
  "STATUS PUSHES WILL NOT WORK" detection is untouched and now stays quiet
  for WM because `statusApi` moves for that queue.
- `Set-ShipmentStatus.ps1 -Queue`: resolves like a run; `-WhatIfEnvelope`
  prints the JSON bodies for a json queue.
- `tools/tms_load.py`: the owner's standalone Python CLI from the brief
  (positional action, `--dry-run`, raw response verbatim, non-2xx = exit
  1). No Python on this machine, so it is UNRUN - first run it with
  `--dry-run`.
- tests/13 (+8: resolved settings, the three bodies byte-equal to the
  brief, hostile id escaped, arrays stay arrays, header/protocol choice,
  4xx/5xx/timeout semantics, the carrier rule on the JSON path, a full
  TENDER_ACCEPTED and OPEN walk against a fake APIM + fake WM DB, per-target
  secrets, the worker wiring, config refusal), tests/01 (the resolver now
  moves statusApi for WM; the template test uses a queue of its own).
  CLAUDE.md, CONTEXT.md, RUNBOOK c3.

**First WM run on the new transport (run-20261005, 12 cases) died at the
first OPEN push**, 180 s and 12 ADDs in: "The variable
'$script:StatusApiTokens' cannot be retrieved because it has not been
set" - the new per-target prompt cache was read with `$null -eq` under the
runner's StrictMode, and it was reached at all because no APIM key is
stored (the TS1 token had always been found in Credential Manager before
the prompt line, which is why the old single cache never tripped). Fixed
two ways: the cache is created / probed with `Test-Path
variable:script:StatusApiTokens`, and **Send-Payloads now resolves the
status API secret right after the settings, before the first message** -
like the database password - and STOPS with nothing sent and the `cmdkey`
command when a case needs a call and the secret is not resolvable (in the
UI's runspace there is no console to prompt on anyway). The UI's startup
log says per byQueue status API whether its own secret resolves. tests/13
pins all three.

**PROVEN LIVE, 2026-10-05 evening** (key stored in Credential Manager as
`TMS_APIM_KEY`; three loads from `run-20261005-191143`, each pushed with
`Set-ShipmentStatus.ps1 -Queue PCS.WM.I2.PAYLOAD` and verified by the
`CUR_OPTLSTAT_ID` poll in the WM database):

| case | ship | load | calls | result |
|---|---|---|---|---|
| S01_NON_ALC@OPEN | 95004776 | 23734537 | LoadReturnToOpen, HTTP 200 in 4.7 s | OPEN (300) in 5.7 s |
| S01_NON_ALC@TENDERED | 95004779 | 23734533 | Tender, HTTP 200 in 2.3 s | TENDERED (310) in 3.3 s |
| S01_NON_ALC@TENDER_ACCEPTED | 95004782 | 23734532 | Tender then TenderAccept, both HTTP 200 | TENDER_ACCEPTED (320) in 5.7 s |

So: APIM accepts `planId` 9999; `carrierId` is the `CARR_CD` value (WENL,
read from the load).

## 2026-10-05 (late) - first WM matrix on the JSON path: 121/134; auto-accept on NAFL / HJCS, five DD loads at OPEN before any push; APIM says 200 to a refusal

`run-20261005-193738` (134 cases, the first full matrix through
Send-Payloads on the APIM path): PLANNED 29/29, OPEN 29/29, TENDERED 30/38,
TENDER_ACCEPTED 33/38. Owner: "its auto tendering which should not happen
and some are going to open check those". Traced against
`status-results.csv`, the regression CSV and the harness log:

- **8 TENDERED cases landed at TENDER_ACCEPTED - every NAFL (T-REEFER, 7)
  and HJCS (DCAB-DRY, 1) load; all 21 WENL and 9 SSM_DONOTUSE loads held
  TENDERED.** Cause: the brief's tender template sends
  `autoAcceptControlCode` `AUTOACCEPTCTRL_NULL`, which leaves the carrier's
  auto-accept in force; the SOAP side has sent `AUTOACCEPTCTRL_FALSE` since
  2026-09-07 for exactly this. **Fixed in config** (the WM template now
  sends FALSE); verified that APIM accepts the value (WENL 95004797 ->
  TENDERED in 3.3 s). NOT yet verified that it HOLDS a NAFL load: both
  leftover NAFL loads at PLANNED (S34 95004821, S15 95004811 - each had a
  commodity-swap MODIFY) are refused by TMS as "not a built load" (below),
  so the next matrix's own NAFL cases at TENDERED are the proof.
- **5 TENDER_ACCEPTED cases "reached OPEN": they were at OPEN BEFORE any
  push** (`StatusAfterAdd` = OPEN; S28, S29, S32, S34, S37 @TENDER_ACCEPTED,
  loads 23734678 / 677 / 674 / 681 / 680). TMS moved them between the ADD
  and the status phase - the only thing in between is the setup message
  (second stop). All five are in the LAST ADD block, whose second stops
  went out 150-215 s after their ADDs (the setup gap is 150 s in a
  regression run and the WM 180 s ADD minimum applied only before the
  status push); every block that had had 4-5 minutes held PLANNED. Not
  every load in that block dropped (6 of 12 held), so it is a race on the
  TMS side, but the timing fits. **Two fixes:** the WM
  `timing.addSettleMinimumByQueue` floor now applies to the wait before
  the setup round too (applied last, only raising: 150 -> 180 on WM), and
  `Set-ShipmentStatus` now fails BY NAME, with nothing sent, a load found
  OFF the walk's ladder before any call ("already at OPEN before any call
  - not on the PLANNED -> TENDERED -> TENDER_ACCEPTED ladder ... Nothing
  sent") instead of tendering it and reporting "reached OPEN instead of
  TENDERED" (verified live on 95004920). Re-planning an OPEN load (the
  brief's `setLoadToPlanned` body is in config) is the owner's call, not
  something a push does on its own.
- **APIM answers HTTP 200 to a refusal.** Probing the NAFL fix: HTTP 200,
  body `applicationResponseMessageHeaderLevel.applicationResponseStatusCode`
  = "ERROR", reason under `applicationResponseErrorOrWarning[].
  errorOrWarningCodeDescription[].value` ("Invalid status transition:
  Cannot tender or update tender for load 23734580: The load is either
  suspended or not a built load"). The first cut took any 2xx as "sent"
  and then polled 120 s. Now `Get-StatusApiJsonBodyError` reads the body
  like a SOAP fault inside a 200: ERROR = a rejection, failed at once,
  every message verbatim in the Error column (`rejected (HTTP 200,
  applicationResponseStatusCode ERROR): ...`), marked like a userException
  so it is never retried, no poll. tests/13 carries the real body.
- A TMS observation, recorded not judged: after a NAFL commodity-swap
  MODIFY (S15 PDCN refer->dry, S34 DD comm change refer->dry) the load
  still reads PLANNED (305) but TMS calls it "not a built load" and
  refuses to tender it.
- Tests: tests/13 (+4: off-ladder by name incl. the blank-read case, the
  setup-gap floor, the real rejection body end to end, the FALSE tender
  body), config notes, CLAUDE.md, CONTEXT.md. Suite: 9 environmental
  failures only.

**Owner, after the report (2026-10-05): "for this queue after add u will
need to keep it to 300 secs", then "actually make it 400 secs"** -
`timing.addSettleMinimumByQueue`.`PCS.WM.I2.PAYLOAD` 180 -> 300 -> 400 -> 200 -> **140** (owner, after the
latency measurement below: "the azure was the problem i increased
processing time you can now decrease it to 200 secs" - the WM ingestion's
capacity was raised on the Azure side, then "actually make it 140 secs".
140 is under the 150 s regression floor, so a MATRIX run's WM waits after
the ADDs stay at 150 s (setup gap and ADD settle alike) and the 140 only
shows in a SINGLE test, 60 -> 140; the next matrix's CRTD_DTT minus put
times say whether 150 s now covers the last ADD of 134). It governs both the settle before the
status push and (since today) the wait before the setup round, single
test and matrix alike; ASB / LA unlisted, unchanged. tests/13 pins 140.

**Owner, 2026-10-05: "when adds are sent its going very slowly, i can see
the adds coming later, but this was not the issue in prev queue".**
Measured, not assumed. The harness sends at the same rate on both queues
(134 ADD puts in ~163 s, 1.2 s apart, every run since 2026-09-22 - the
harness log). What differs is how fast the TMS behind each queue turns a
message into a load, measured as `SHPM_T.CRTD_DTT` minus the MQ put time
for every ADD of a 134-case run (`LD_LEG_T.CRTD_DTT` is the same to the
second; the WM TMS stamps UTC, the Oracle TMS local time, UTC-5):

| run | TMS | first ADD -> load | median | last ADD -> load |
|---|---|---|---|---|
| run-20260930-145126 (ASB) | Oracle, TS1 | 26 s | 70 s | 117-125 s |
| run-20261005-193738 (WM) | Azure SQL via APIM | 41 s | 220 s | 259-307 s |

Both TMSs fall behind a 1.2 s/ADD feed and the backlog grows through the
run; the WM side drains it at roughly 3.5 s per ADD against 2.1 s on the
Oracle side, so the last of 134 ADDs becomes a load ~5 minutes after its
put instead of ~2. Nothing in the harness changes this - sending slower
would only move the same wait earlier - and the 400 s after-ADD minimum
on WM (above) covers the worst case seen (307 s) for a 134-case run; a
bigger matrix would need proportionally more. The one-off measurement
script is not kept (it needs no code: the two CRTD_DTT columns and the
harness log's put lines are all it reads).

**Owner, 2026-10-05: "the changing the operational status is taking a LOT
of time, why and can we reduce it"** - measured on run-20261005-193738
(134 cases, 1026 s): the shipped 5 s pause between cases 670 s (65%), 136
APIM round trips at 2.3 s 309 s (30%), status polls 18 s, per-case reads
~40 s. Owner: "do 1 and 2 and 140 secs after each after modify phases":
(1) the pause is taken only after a case that actually CALLED the API -
the 29 PLANNED cases (no call) and any case refused before a call leave
nothing to space out (\ in the sequential path; ~2.5 min
saved); (2) the WM byQueue entry carries pushGapSeconds 2 (ASB keeps the
shipped 5 from 2026-09-14) - expected status phase ~8 min instead of 17;
the Error column of the next run is the check for TMS refusing fast
pushes; (3) 	iming.modifySettleMinimumByQueue.PCS.WM.I2.PAYLOAD 240 ->
140 - under the 150 s regression floor and the 260 s after-last settle, so
a MATRIX's WM MODIFY waits stay 150 / 260 and the 140 shows in a SINGLE
test (60 -> 140), same as the ADD floor. Parallel pushes (option 3) not
touched - the owner's call after a clean run. tests/13 pins all three.

**Owner, 2026-10-05 evening: "after modify i need to only wait 150 secs
and even if some operational status fail to change i want the report for
the ones which passed all phases" - "this is for pcs.wm.i2.payload queue
only".** (a) New 	iming.afterLastModifySettleByQueue (queue -> seconds,
an exact value, not a floor): WM 150 replaces the shipped 260 for a WM
run; applied before the single-test rule and the floors, so a WM matrix
waits 150 between MODIFY rounds (modifyRoundGapSeconds, unchanged) and
150 after the last one, a WM single test 140 (its floor); ASB / LA keep
260. tests/13 pins it. (b) The report: already the case - run-20261006-000229
had ONE status push refused (S07@OPEN: "Cannot return load '23735116' to
Open: operational status is not Planned or Tender Rejected" - the new
body-level rejection read, reported at once), that case's MODIFY was
SKIPPED, the other 133 ran every phase and the report shows 133 passed /
1 failed. Nothing changed for it; if the owner saw a run where a status
failure cost the others their report, that run id is the next question.
**run-20261006-011414 (the first matrix after the auto-accept / OPEN
fixes): 134 / 134 status pushes OK - NAFL and HJCS held TENDERED with
AUTOACCEPTCTRL_FALSE and no DD load was at OPEN before its push.**

## 2026-10-06 - WM vs ASB: the PDRY / RDRY MODIFYs move the status on WM where ASB held it (TMS-side, recorded not judged)

Owner, on `run-20261006-020052` (the 18 PDRY / RDRY cases at TENDERED and
TENDER_ACCEPTED): "in prdry and dry test cases some difference in
operational status like pull date and pick delivery having operational
status change and some test cases going to open ... this is different
from what i saw in ASB queue which is right". Traced in
`status-after-modify.csv` across the ASB run `run-20260930-145126` and the
WM runs `run-20261006-011414` (134-case matrix) and `run-20261006-020052`
(18 cases) - same payloads (one registry, one generator), same statuses
verified at push, same carrier at push (`SSM_DONOTUSE / T-SSM`, the
manual SCDS / P-DRY step not applied in either), the only difference the
route:

| case (both at TENDERED and TENDER_ACCEPTED) | ASB after MODIFY | WM after MODIFY |
|---|---|---|
| S17 / S18 pick & delivery change | HELD (TENDERED / TENDER_ACCEPTED) | PLANNED |
| S19 pull date | HELD | PLANNED |
| S20 pull date (RDRY) | HELD | PLANNED (TA), OPEN (TENDERED) |
| S25 delete dry legs (weight) | HELD | PLANNED |
| S22 swap PDCN refer->dry | PLANNED (SCDS P-DRY) | PLANNED (SCDS P-DRY) - same |
| S21 / S23 / S24 commodity changes | PLANNED (carrier blank) | OPEN (carrier blank) |

So on the WM route's TMS a date or weight MODIFY on a tendered load
re-plans it (back to PLANNED) where the ASB route's TMS kept the tender,
and a commodity MODIFY drops it to OPEN where ASB re-planned to PLANNED.
Identical on both WM runs, so it is the WM TMS / Logic App's handling of a
MODIFY on a tendered load, not timing and not the harness. Nothing to
change here: the harness reads and records (this table is what the
Results sheet's "Status After MODIFY" column shows); the difference is the
finding for the TMS / integration team. Note the 2026-09-03 TS1 history:
a destination change took a TENDER_ACCEPTED load back to TENDERED there -
a re-tender on change is normal TMS behaviour; the WM route goes further.

Next: the next WM matrix run - expect the NAFL / HJCS TENDERED cases to
hold, the last ADD block's DD loads to stay PLANNED, and any TMS refusal to
show its reason in the Error column instead of a 120 s timeout.

## 2026-09-30 (evening) - first WM run on the Azure TMS: loads found, pushes fail - the status API is the missing half

`run-20260930-170417` (owner, S04 on the WM queue at four statuses, 17:04
UTC): the loadDatabase.byQueue wiring worked end to end - "loadDatabase:
PCS.WM.I2.PAYLOAD -> sqlserver ...", PreFlight passed in PCS and TMS, the
180 s WM floor applied ("Waiting 180s (timing.addSettleMinimumByQueue ...)"),
all four ADDs landed as PLANNED with load ids (23707014 ...), facts read
(WENL T-DRY, 1 leg, 2 stops, origin=STL). Then OPEN / TENDERED /
TENDER_ACCEPTED all FAILED "did not reach ... within 120s (last seen
PLANNED after 60 polls)". The log shows why: `processTender loadId=23707015
http=200 ok=True` and the same for 23707017 - the calls went to
`statusApi.baseUrl` (TS1) with load ids that exist only in the Azure TMS;
TS1 answers 200 with no fault for an id it does not know (probe,
2026-09-03) and nothing moves. PLANNED passed because it needs no call.
A read-only probe for a TS2 twin of the TS1 host
(`abus-tms-mulews-ts2.jdadelivers.com`) found no DNS; the endpoint has to
come from the owner / the TMS team.

`run-20260930-171821` (owner, 17:18 UTC, the same four cases) repeated it
with the new explanation on every failed line - so the pushes now FAIL FAST:
when the mismatch is known, a status that needs a call is recorded as
`NOT PUSHED` (Ok False, load id resolved, "not pushed: <reason>") without
a call to TS1 and without the 120 s poll; PLANNED still goes through
Set-ShipmentStatus (no call, verified). The MODIFY phase skips those cases
as before. tests/01 pins it.

Built so this is not a 6-minute mystery next time: Send-Payloads detects
"queue with its own TMS but no status API of its own" (loadDatabase.byQueue
without statusApi.byQueue) and prints a yellow-on-red "STATUS PUSHES WILL
NOT WORK ON THIS QUEUE ..." line under the header, and every failed push
carries "pushed to a TMS that does not hold this load". tests/01 pins it.
**Still needed from the owner: the WM TMS's TransportationManager2 SOAP
endpoint (and its token if it differs) -> `statusApi.byQueue."PCS.WM.I2.PAYLOAD"`.**
The owner also sent the bare line "Omar A." after the earlier report -
possibly the contact for it; unconfirmed.

## 2026-09-30 (evening) - WM queue waits: 180 s after the ADDs, at least 240 s after a MODIFY

Owner: "after add for wm queue can u increase wait time in single and
regression tests to 180 secs, and after modify keep at least 240 secs only
for this queue". Both are per-queue FLOORS on `PCS.WM.I2.PAYLOAD` only:

- `timing.addSettleMinimumByQueue."PCS.WM.I2.PAYLOAD"` 160 -> 180 (set
  earlier today at 160). Applied last at the settle after the ADDs.
- New `timing.modifySettleMinimumByQueue."PCS.WM.I2.PAYLOAD"` 240, read by
  `Get-ModifySettleFloor` (both floors now go through
  `Get-QueueSettleFloor -Key`), applied last - after the single-test
  replacement and the regression floor - at the MODIFY round gap (from the
  queues of the phase's MODIFYs) and at the settle after the last round
  (from the closed cases' queues). Only ever raising, so on WM: single test
  60 -> 240 for both; matrix round gap 150 -> 240, after-last settle 260
  stays. ASB / LA unlisted, unchanged. The console names the floor and the
  queue when it applied.
- tests/13 (the 160 pins -> 180; a new test for the MODIFY floor, the two
  call sites and their order, Run-Tests zeroing), config notes, CLAUDE.md,
  CONTEXT.md. Untested live - the next WM run's "Waiting 180s" / "Waiting
  240s" lines are the proof. (WM pushes still address TS1 - see the entry
  below.)

## 2026-09-30 (evening) - PCS.WM.I2.PAYLOAD has its own TMS: Azure SQL, now wired (was "a MySQL login")

Owner: "i want to add new db details related to when we use
PCS.WM.I2.PAYLOAD ... whenever i use this queue i want to use this db ...
its a mysql login" - then the details: server
`otldgx8t2ubgijn8f437kd9x.database.windows.net`, database `bg18ts2tmdb`,
user `hu_ro_tmuser`, a password (pasted in chat; stored in Windows
Credential Manager as `TMS_WM_DB` and NOWHERE in the repo), and "i am using
microsoft sql server to access this - authentication using SQL SERVER
Authentication". It is not MySQL: `*.database.windows.net` is Azure SQL
Database, port 1433 answered and 3306 did not.

**What it is (probed read-only):** SQL Server 12.00.0256, 1653 tables,
`dbo.SHPM_T` / `LD_LEG_T` / `LD_LEG_DETL_T` / `ELMT_T` / `CARR_T` - a TMS
load database with the same names as the Oracle one, holding 132 harness
shipments (`S9500*`), among them today's WM single tests S95004332-36.
**And that explains today's WM failures:** `run-20260930-142514` and
`-143415` (S27 on the WM queue) failed every push "no load id found for
shipment ... after 59 poll(s)" because the harness polled the Oracle
`ABIQATM`; the loads were here all along (load id 23707009 for 95004336,
status 305). So the role is `loadDatabase`, not the message log.

Built (the "where and how" the owner asked for):

- `config.loadDatabase.byQueue."PCS.WM.I2.PAYLOAD"`: type sqlserver, host,
  port 1433, databaseName, user, credentialTarget TMS_WM_DB. Everything
  else (queries, key formats, columns) inherited - `loadIdSql` /
  `statusSql` verified there. The MySQL template on `database.byQueue` is
  gone (wrong engine, wrong role); the mechanism's note stays.
  `statusApi.byQueue` exists with a NOTE only (below).
- `type: sqlserver` runs through .NET SqlClient (PowerShell 5.1 has it): no
  driver jar, no JVM. `Get-SqlClientConnectionString` (encrypted, cert
  checked, ApplicationIntent ReadOnly, SQL auth, never logged),
  `New-SqlServerConnection`, `ConvertTo-SqlServerParameterSql` ('?' ->
  @p0..), `ConvertTo-DbQueryLines` (an IDataReader -> DbQuery's
  COLS/ROW/END protocol, \N for NULL, DbQuery escaping, dates yyyy-MM-dd
  HH:mm:ss, invariant numbers, TRUNCATED past 5000),
  `Invoke-SqlServerQuery`. `Invoke-DbQuery` branches on the engine before
  any jar check (one-shot: one connection per statement);
  `Start-DbQueryServer` returns a `{ Type='sqlserver'; Connection }`
  "server" for the run, `Invoke-DbQueryServerRequest` /
  `Test-DbQueryServerAlive` / `Stop-DbQueryServer` handle it;
  `Test-DbQueryAvailable` is true for it. `Get-LoadDbSettings` carries
  `Type` and `DatabaseName`, port 1433 default. Readers, status polls,
  facts, legs, presence: unchanged code, same parser.
- `Resolve-HarnessConfigForQueue` covers `statusApi` too (configured =
  baseUrl); `Test-QueueSectionOverride` says which section moves for a
  queue, and `Verify-Ids` groups its PCS-side ids by `database` and its
  TMS-side ids by `loadDatabase` (so the WM ids split only on the TMS
  side); console notes are filtered to the section at hand.
  `Probe-LoadDb -Queue` probes a queue's TMS, with SQL Server spellings
  for its own diagnostics (SUSER_SNAME / INFORMATION_SCHEMA / TOP).
- **LIVE, 2026-09-30:** `Verify-Ids -Mode PostRun -RunId
  run-20260930-143415` prints "loadDatabase: PCS.WM.I2.PAYLOAD ->
  sqlserver hu_ro_tmuser@...:1433/bg18ts2tmdb", finds 95004336 FOUND in
  SHPM_T and passes - the first harness read of the WM TMS.
  `Probe-LoadDb -Queue PCS.WM.I2.PAYLOAD -ShipmentNumber 95004336` runs
  end to end (after the probe's Oracle-only diagnostics got their SQL
  Server forms).
- **OPEN FOR THE OWNER - the status API of that TMS.** `statusApi.baseUrl`
  is the TS1 service (`abus-tms-mulews-ts1.jdadelivers.com`); the WM loads
  live in a different instance (`bg18ts2tmdb`, "ts2"). A push for a WM load
  addressed to TS1 names a load id TS1 does not have; TS1 answers 2xx with
  no fault for an unknown id (probe, 2026-09-03), so the harness would find
  the load id now, push into the void and time out on the status poll.
  When the endpoint (and token, if different) is known: `statusApi.byQueue
  ."PCS.WM.I2.PAYLOAD" = { baseUrl, environment, credentialTarget }` - the
  resolver already carries it to Send-Payloads / Set-ShipmentStatus.
- Tests: tests/01 (engines incl. sqlserver + the mssql alias; the resolver
  on the shipped config: WM -> the Azure TMS, database / statusApi
  untouched, ASB / LA untouched, template ignored, filled-in merge, a
  statusApi entry by baseUrl, env var per target; Verify-Ids /
  Send-Payloads wiring), tests/15 (settings, connection string, bind
  translation, protocol lines from a DataTable incl. NULL / escaping /
  dates / truncation round-tripping through the parser, server lifecycle,
  the engine branch order). RUNBOOK c3 rewritten, CLAUDE.md, this entry.
  Not touched: Quick-Test, Report-ShipmentIds, Show-Record, New-ShipmentIds
  (no queue; shipped section), Set-ShipmentStatus.ps1 standalone.
## 2026-09-30 (evening) - UI: the log pane gets the room; the manual-step notice no longer squashes it

Owner: "there is too much gap between the open area which shows the
updates ... and the tick option that we click to send modify, i cant see
whats happening in the update box, the note to change the carrier and
service id is making it even more smaller". Two causes, both in
`ui/Start-Harness.ps1`:

- The window was drawn for a 524 px client area with a 150 px log. Now,
  after the last control is added, the client height grows to the screen's
  room (`WorkingArea.Height - 80`, 780 at most); the log is the only
  control anchored top AND bottom, so the anchors hand every extra pixel to
  it and slide the gate row and status bar down. On a 1080 px screen the
  log is ~400 px tall on open; the minimum size (650 x 560) is unchanged.
- `Show-ManualSteps` (this afternoon) set the log to the DESIGN height
  minus 30 = 120 px. On a maximised window that threw away the log's grown
  height and left exactly the gap the owner saw, with the red notice
  floating in it. Now it takes 30 px off the log's CURRENT height, once
  (`$script:ManualShown`), and `Hide-ManualSteps` gives them back;
  `$script:LogHeightNormal` is gone.

tests/14 pins both. Not run through the form here (the UI is the owner's);
every script parses (tests/14).

## 2026-09-30 (evening) - a regression run keeps no stage wait under 150 s

Owner: "even in the normal scenario in regression testing keep all timings
which are less than 150 secs as 150 secs". Built as a regression-only
FLOOR: `timing.regressionMinimumSeconds` (150) read by
`Get-RegressionFloorSeconds` in `Send-Payloads` (with `Test-SingleTestRun`:
one case = single test = no floor) and applied at the four stage-wait
sites, only ever raising: the setup gap (60 -> 150 - ADDs to setup round,
and between setup rounds), the settle after the ADDs (120 -> 150; the
per-queue minimum comes after it, so WM is 160), the MODIFY round gap (150
already), the after-last-MODIFY settle (260 already); the setup settle
(240) is reached through the ADD-settle site and already qualifies. The
console lines name the floor when it applied. **Not applied to
`statusApi.pushGapSeconds`** (5 s between one push and the next): that is
a pause inside the push loop, not a stage wait, and 150 s there would add
about five and a half hours to a 135-case run - read the owner's "all
timings" as the stage waits; say so if that was not the intent. The
config values themselves (`setupGapSeconds` 60, `batchSettleSeconds` 120)
are unchanged because a single test still uses them; the floor does the
raising at run time. Regression run shape now: ADDs, 150 s, setup MODIFY
round, 240 s, pushes, [gate], MODIFY rounds 150 s apart, 260 s, reads.
tests/13 pins the value, the helpers (two cases -> 150, one case -> 0, key
absent -> 0), the four call sites and their order, the untouched push gap,
the Run-Tests zeroing. CLAUDE.md, CONTEXT.md, the config note. Untested
live.

## 2026-09-30 (evening) - at least 160 s after the ADDs on PCS.WM.I2.PAYLOAD, even in a single test

Owner: "when in PCS.WM.I2.PAYLOAD after ADD we need to have 160 secs wait
even in single test, this is the minimum". Built as a per-queue FLOOR, not
a new stage wait: `timing.addSettleMinimumByQueue` (`"PCS.WM.I2.PAYLOAD":
160`; keys starting `_` are notes) is read by `Get-AddSettleFloor` in
`Send-Payloads` and applied LAST at the settle after the ADDs - after the
regression 120 / single-test 60 choice and after the setup-settle choice -
whenever an ADD of the run went to a listed queue, and only when the floor
is larger. So on the WM queue a single test waits 160 s after its ADD
(was 60) and the matrix 160 s (was 120); a DD row's setup settle (240)
stays; ASB (`PCS.WM.I2.PAYLOAD_ASB`, a different queue name) and LA are not
listed and keep 60 / 120 - add them to the map if the owner wants the floor
there too. The console line names the floor and the queue. Under
`-Resume` with the ADDs already sent nothing waits, as before (no ADD went
out in that process). tests/13 pins the config value, the function against
the shipped config (WM 160, ASB / LA 0, case-insensitive exact name, the
largest of a mixed run, no block = 0), the call site order and the
Run-Tests zeroing. CLAUDE.md, CONTEXT.md, the config note. Untested live -
the next WM single test's "Waiting 160s" line is the proof.

## 2026-09-30 (evening) - the DD load-sequence row goes back to the normal flow

Owner: "for dd_load sequence we are changing again - send add then do
operational status change then send all the modify in modify stage after
operational change phase together with other modify". So
`S39_DD_LOAD_STOP_SEQUENCE` is ADD, push, then MODIFY (stop 2) and MODIFY2
(stop 3) in MODIFY rounds 1 and 2 with every other case - no setup message
at all (the second stop is NOT a setup either; "send all the modify in
modify stage"). The all-setup shape of 2026-09-24 evening is gone from the
registry.

- `tools/Import-ScenarioSheet.ps1`: new `-NormalFlowOn` (default
  `'*LOAD*SEQUENCE*'`) - a row whose test_name matches is the normal flow BY
  NAME on any sheet, whatever `-SetupWithAdd` / `-SetupAllOn` /
  `-StopAddAction` say (NOTE "normal-flow row by name (-NormalFlowOn)" in
  the report); the sheet-based `$isNormalFlow` alone still drives the
  Sheet1 replace rule. `-SetupAllOn` defaults to `@()` (it held
  `'*LOAD*SEQUENCE*'` from 2026-09-24). The 2026-09-24 shape is one switch
  away: `-NormalFlowOn @() -SetupAllOn '*LOAD*SEQUENCE*'`.
- Registry regenerated from a workbook copy (`-SetupWithAdd -SheetPath
  <copy> -OutPath scenarios.csv -Force`): only S39 changed -
  `setup_actions` empty, `ADD;MODIFY;MODIFY2` as before, fields unchanged.
- Send-Payloads: nothing to change - the MODIFY phase already sends in
  rounds by kind, so S39's MODIFY goes in round 1 and its MODIFY2 in round
  2, 150 s apart, and its status after MODIFY is read 260 s after the last
  round with everyone else. The all-setup after-MODIFY read from this
  morning stays in for any row that is all-setup; nothing shipped is now.
- Tests: tests/02 (S39 = ADD;MODIFY;MODIFY2 all in the MODIFY phase,
  MODIFY2 is stop 003, no load-sequence setup), tests/16 (S39 normal by
  name; the synthetic load-sequence row: normal by default with the NOTE,
  all-setup with `-NormalFlowOn @() -SetupAllOn`, leading stop-add with
  `-NormalFlowOn @()` alone; the FILL IN HERE 'Load Sequence' probe is
  normal too), tests/15 comment. Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md.
  Untested live - the next run's S39 rows (2 legs at PLANNED / OPEN after
  MODIFY? none attached at TENDERED / TENDER_ACCEPTED, as on 2026-09-22 and
  2026-09-29) are the proof.

## 2026-09-30 (later still) - the PDRY lane is pinned (BLDV -> 21200) and the gate carries a highlighted manual step

Owner: "for s22 and s23 test cases related to PDRY we need to make sure
the origin is BLDV and destination is 21200 always because it needs that
particular combination only for this test case; also - if i am running
this test case either in single or part of regression, ie if this test
case is involved, put a note to change the carrier to SCDS and service id
to P-DRY after the operational status change phase where you usually stop
- make it highlighted".

- **Lane rule in the import tool** - `tools/Import-ScenarioSheet.ps1
  -LaneRules` (default `'*PDRY*'` -> `ORIGIN_1`/`ORIGIN_2` BLDV, `CODE_217`
  BV, `DESTINATION` 21200) forces the fields onto every message (ADD and
  each MODIFY) of a matching row before the diffs; NOTE in the report;
  `@{}` turns it off. `CODE_217=BV` is the two-letter origin code every
  BLDV export carries (samples, fieldmap) - the DD rows pair `LA` with
  `CODE_217=LA` the same way. Registry regenerated from a copy of the
  workbook (`-SetupWithAdd -SheetPath <copy> -OutPath scenarios.csv
  -Force`): only S22 and S23 changed (`ORIGIN_1=BLDV;ORIGIN_2=BLDV` and
  `CODE_217=BV` added; `DESTINATION=21200` was already there). The other
  five PDRY rows (S17, S19, S21, S24, S25) had the lane from the sheet
  already - the rule matched all seven and changed nothing on them. A
  scratch generation of S22 / S23 (OutRoot / StateDir in the scratchpad,
  `state/next_id.txt` untouched) shows `BLDVBLDV` at 27-34, `21200` at
  40-44 and `BV` at 217-218 on all twelve messages; `Test-Payload` passes.
  Before this, S23's Sheet1 records (and S22, mirrored from them) sat on
  the baseline origin FCL.
- **Manual step at the gate** - `config.manualSteps.afterStatusPush`
  (`match` `*PDRY*`, `step` "Change the CARRIER to SCDS and the SERVICE ID
  to P-DRY on these loads in TMS, then continue"). `Get-ManualSteps`
  (lib) matches the rule against the run's ADD cases (scenario id or test
  name), `Format-ManualStepBanner` frames the result with every matching
  case's test case, ship id and load id (status-results.csv). `Send-Payloads`
  prints it yellow-on-dark-red at the end of the ADD phase, after the
  pushes - the spot where the UI stops - whenever ADDs went out and a case
  matches (single test and matrix alike; never in a dry run). The UI
  (`Show-ManualSteps`, on `AddDone`) writes the same banner to the log,
  shows a red Firebrick notice above the gate (the log pane gives up 30 px
  for it), turns the gate checkbox red and bold and rewords it "I have done
  the MANUAL STEP above and verified the shipments and their statuses";
  `Hide-ManualSteps` on the next Start. A failed read never keeps the gate
  shut (caught, one log line). The step is a config row - another row
  needing hands at the gate is another entry, never code.
- Tests: tests/16 (the seven PDRY rows carry the lane, no MODIFY moves it,
  the default rule on a synthetic PDRY-named row, `-LaneRules @{}`, a
  non-PDRY row untouched, the byte-for-byte sheet check still holds),
  tests/01 (`Get-ManualSteps` / `Format-ManualStepBanner`, the shipped
  config's PDRY step), tests/15 (the banner site in Send-Payloads),
  tests/14 (the UI wiring). Docs: SCENARIOS.md (new section + the S22 / S23
  rows), CLAUDE.md, CONTEXT.md. Untested live: the first S22 / S23 run shows
  the banner and the BLDV loads.

## 2026-09-30 (later) - the DD load-sequence row now gets a status after MODIFY; no wait changed

The owner, after `run-20260930-060408`: "after modify - all steps done the
last modify sent are related to dd_load sequence whose operational status
is not getting observed, is it because there is not enough time at the end
maybe then increase time at end". Checked against the run: **not a timing
matter.** `S39_DD_LOAD_STOP_SEQUENCE` is the all-setup row
(`setup_actions=MODIFY;MODIFY2` - both stop messages go out BEFORE the
push, 06:08 / 06:10, pushes from 06:15), so it has no MODIFY phase and
nothing ever put it in the after-MODIFY list: its `StatusAfterModify` /
`CarrierAfterModify` / `LegsAfterModify` / `ChangesAfterModify` cells were
blank in every regression CSV since 2026-09-24, while its push-time read
was complete (all four statuses reached, `WENL T-DRY`, 4 stops, 3 legs).
The regression run's last MODIFY5s (06:41) were S35 / S36, and every
MODIFY-phase case was read 260 s later (06:46) - the wait worked.

Fix in `Send-Payloads`: `Get-AllSetupClosers` finds, on the -Only-narrowed
manifest before -MsgTypes narrows it, the closing setup row of every case
that has setup messages and no MODIFY-phase message. In a MODIFY phase
(no -MsgTypes, or any MODIFY kind) those cases join `$closedNow` after the
rounds, provided their push verified (status-results.csv `Ok=True`, re-read
so pushes made in this process count, and not `$statusBlocked`), and go
through the same read: status, load facts, Changes, `status-after-modify.csv`
(`LastMsgType` MODIFY2) and the regression CSV's after-MODIFY columns. A
MODIFY phase with nothing to send but such cases (a run of S39 alone) no
longer returns early: it reads them at once with no settle (their messages
went out before the push, four minutes and the pushes ago); with MODIFY
rounds in the run they are read after the usual 260 s. The ADD-only phase
never reads them (the UI's gate comes first). Waits unchanged: 60 / 240 /
150 / 260. tests/15 pins the shape; CLAUDE.md, CONTEXT.md, SCENARIOS.md
say so. Untested live - the next regression run's S39 rows are the proof.

## 2026-09-30 - the single-test 60 s broke DD single tests; fixed (setup round keeps its four minutes)

The owner: "all the dd cases are messed up, did you change these cases
yesterday" - and yes: the single-test wait of 2026-09-29 replaced EVERY
stage wait with 60 s, including the wait after a DD row's setup round
(the second-stop message) before the push. Five DD single tests that
night show it - `run-20260930-001516` / `002509` / `010751` (S39),
`033324` (S29), `033900` (S30): stop message at +31 s, push at +1:03,
**one leg at push time in every one**; at PLANNED the stop attached later
(S29: 2 legs after the MODIFYs), at TENDERED never (S30: 1 leg). Before
the change (`run-20260924-220400`, `run-20260925-014657`): push at +4:05,
two legs. The 01:11 regression run (135 cases) was untouched - regression
waits, 46 of 48 DD cases with two legs at push, the same six rows falling
from TENDERED / TENDER_ACCEPTED to PLANNED as on 2026-09-24. Registry
rows and payload bytes of the DD cases unchanged (byte-compared against
the 2026-09-24 and 13:45 runs, ids and dates masked).

Fix (owner: "yes do this please"): in `Send-Payloads` the single-test
settle applies to the ADD settle only when NO setup message went out;
after a setup round `timing.setupSettleSeconds` (240) stands. The round
gap and after-last-MODIFY overrides are unchanged. `tests/15` pins the
guard; config note, CLAUDE.md, CONTEXT.md, SCENARIOS.md updated.

Then (owner: "can you increase after time to 60 secs"): `timing.setupGapSeconds`
30 -> 60 - the wait between the ADDs and the second-stop setup round, and
between setup rounds. Read as that wait because it was the only one under
60 s. tests/13 pins 60; CLAUDE.md, CONTEXT.md, SCENARIOS.md say so.

**S30 single test at TENDERED, `run-20260930-035626` (owner: "i see
destination change because of 1st modify after operational status
change - check that").** Checked against the payloads and `SHPM_T`: no
destination changed. MODIFY2 (the first message after the push) is the
STOP-1 change - `LOAD_SEQ_130` 001, origin LA -> STL, destination 30500,
which is stop 1's own destination from the ADD; the message before it
(the setup stop-2 message) carried 21200 because it addressed stop 2.
Each two-stop message names the stop it is about, exactly as the owner's
exports do. The load now (read minutes later, load 23362343): leg `_1_1`
STL -> 30500, leg `_2_1` STL -> 21200, `NUM_STOP` 3, `WENL T-DRY`, 305
PLANNED - both origins changed, both destinations as sent. The harness's
own read at 04:03:37, 63 s after MODIFY3 (the single-test 60 s), caught
TMS mid-update: `NUM_STOP` 4 (leg 2 still LA, two pickups), carrier blank
(re-rating). The regression run's S30 @TENDERED (240 s after MODIFY3)
read 3 stops and `WENL` straight away. So for a DD case the 60 s after
the last MODIFY is too short to read the settled load; the fall from
TENDERED to PLANNED on an origin change is the known TMS behaviour
(2026-09-24). Note also that S30's destinations are 30500 / 21200, not
the sheet's 10275 / 10261 - the owner's own 2026-09-14 replacement on
origin-change rows (`-OriginTestDestinations`). Not changed.

Then (owner: "can u reduce time from 240 secs to 150 secs after each
modify phase in regression testing"): `timing.modifyRoundGapSeconds` and
`timing.afterLastModifySettleSeconds` 240 -> 150. `setupSettleSeconds`
stays 240 - it is the wait before the PUSH after a DD row's second-stop
message, not a MODIFY-phase wait, and shortening it is what left the
pushes with one leg earlier tonight. tests/13 pins 150 / 150 / 240.
Then (owner: "increase time after the whole regression testing is done,
make it 260 secs"): `afterLastModifySettleSeconds` 150 -> 260 - the wait
after the LAST MODIFY round before the status-after-MODIFY read; the
150 s between rounds stays. tests/13 now pins 150 / 260 / 240.

**The "Changes" cells (owner: "add new rows in result doc what changed - so
we know in non alc test case alc will change from N to Y, origin the origin
will change, pickup date and delivery will change ... commodity changes and
service id, load sequence new destinations are added with a new leg ...
double destination test cases will have two legs and each leg will have the
change ... after add stage check these and add in one column, after modify
check and add again in one cell with commas - dont add all fields for all
test cases - do the ones that change only").** Built, after committing the
day's work as `959745e`:

- Mapping, from `SHPM_T` (242 columns) read next to five known cases of
  `run-20260930-011113`: origin / destination = `FRM_SHPG_LOC_CD` /
  `TO_SHPG_LOC_CD` per leg row; pickup window = `FRM_PKUP_DTT..TO_PKUP_DTT`
  (S01 10:00 -> 09-29 10:00..09-30 10:00); delivery = `FRM_DLVY_DTT..TO_DLVY_DTT`
  (the date of `TO_DLVY_DTT` is the delivery date, the time is shifted by
  TMS: 04:00 -> 16:00, 06:00 -> 18:00); commodity = `CDTY_CD` (S08 -> REEFER,
  with `LD_LEG_T.SRVC_CD` T-REEFER and `EQMT_TYP` 1LART); weight / pieces =
  `BS_WGT` / `TOT_PCE` (S06 2400/1200/1200/2400 -> 2500/1600/1600/2900 units
  moved 40320/2880 to 43540/3110); ALC flag = `RFRC_NUM3` (S01's MODIFY set
  `NON_ALC_FLAG` N and the row reads Y; every non-alc load reads N).
  `RFRC_NUM2` = the 4th char of `STATUS_122` (S08 `DTNY` -> Y),
  `RFRC_NUM7` = `SECOND_NUM` without leading zeros, `RFRC_NUM6` = the pickup
  window as text. **Finding for the owner: the pickup window TMS holds
  follows the PULL date (`DATE_197` + `TIME_205`), not the pickup stamps at
  49/63** - S03's pull-date MODIFY moved the two pickup dates +2 and left
  `FRM_PKUP_DTT` at 09-29, while S02's date-and-time MODIFY (which moves
  `DATE_197` too) moved it to 10-01. Recorded, not judged.
- `config.loadDatabase.queries.legDetailsSql` (the whole `SHPM_T` row per
  leg, `SHPM_NUM` first) and `config.loadDatabase.changeFacts` (seven
  groups: alc, origin, dest, pickup, delivery, commodity + service, weight
  - each with the record fields that mark it and the columns that show
  it). A group is a config row, never code.
- `New-LoadDbReaders` builds a `LegDetailsReader` (kind `LegDetails`,
  same LIKE key and filter as `Legs`, rows sorted by leg);
  `Read-LoadFacts -LegDetailsReader` carries the rows; `Get-CaseChangeGroups`
  diffs a case's consecutive payload records field by field and returns
  the groups that change (a MODIFY-only case compares with the baseline
  when given); `Format-ChangeFacts` writes the cell - `alc=Y`,
  `dest=L1:30500 L2:21200`, `pickup=<from>..<to>`, `commodity=DRY service
  T-DRY`, `weight=29064..1211`, `-` for a NULL.
- `Send-Payloads` reads a case's groups from its OWN payload files (whole
  manifest, cached per case) and writes `Changes` to status-results.csv and
  status-after-modify.csv and `ChangesAfterAdd` / `ChangesAfterModify` to
  the regression CSV (before PassFail); `Publish-RunReport` shows them as
  "Changes after ADD" / "Changes after MODIFY" next to the legs columns.
  Console prints "TMS changes: ..." under each case.
- Tests: tests/15 (reader, groups, formatter, columns, both call sites),
  tests/12 (report headers). 297 + the 9 stub failures. Untested live:
  the first run with the new cells is the proof; a failed detail read
  lands in Notes like every other facts read.

Also from the 01:11 run, not changed (owner asked for the reasons only):
the two "failed" messages are S29_DD_WEIGHT@PLANNED's MODIFY2 / MODIFY3,
SKIPPED because the load was at OPEN (300) when the PLANNED check ran
(01:21:59, seven minutes after its setup message; it had `WENL T-DRY`
and both stops). Send-Payloads counts a status-skip as a failed message
and throws at the end, so in the UI the PostRun verification and the
final Publish-RunReport did not run - the only report for the run is the
01:33 interim one (ADD phase). The regression CSV and
status-after-modify.csv are complete. Owner's wish for later: count the
case as FAIL, finish PostRun and the report, exit clean.

## 2026-09-29 - the Load Sequence pair moves to `Sheet1`, runs as the normal flow; single tests wait 60 s per stage

The owner pasted a new `Load Sequence` pair into a new workbook sheet,
`Sheet1`: an ADD that already carries what S27's first MODIFY used to do
(legs reordered, 06:00 / 11:00 stamp times, `FLAG_129` 1) and ONE MODIFY
that adds destination 51245 as stop 2 (`LOAD_SEQ_130` 002, `SECOND_NUM`
00244394, `NUM_111` 039583). Two instructions, in order:

1. "for this test case alone ... first send add then change operational
   status and then send modify" - the NORMAL flow, the opposite of the
   all-setup shape S27 / S39 got on 2026-09-24. Left alone the import tool
   would have made it all-setup too (`-SetupAllOn '*LOAD*SEQUENCE*'`
   matches the name).
2. "dont create a new load sequence, replace the 40 with the 27" - the
   first cut had added it as `S40_LOAD_SEQUENCE` next to the old S27; the
   owner wants ONE Load Sequence row, and it is this one.

Built:

- `tools/Import-ScenarioSheet.ps1` has `-NormalFlowSheets` (default
  `Sheet1`, group `normal flow`): read when the workbook has the sheet,
  and its rows are ALWAYS ADD, push, then the MODIFY(s) - `-SetupWithAdd`,
  `-SetupAllOn` and `-StopAddAction` do not apply (a NOTE in the report
  says so). Dates follow the FILL IN HERE rules. **A normal-flow row whose
  `test_name` matches a row on an earlier sheet REPLACES it** - same id,
  same position in the CSV, the earlier row dropped (NOTE in the report,
  and the description ends "replaces the 'FILL IN HERE' row"). A new name
  is a new row numbered on after DESTINATIONS; a repeated name anywhere
  else is still an error. `-NormalFlowSheets @()` makes Sheet1 an
  ordinary sheet.
- The registry is regenerated: **`S27_LOAD_SEQUENCE` is now the Sheet1
  pair** - `ADD;MODIFY`, all four statuses, no `setup_actions`, row 27 as
  before. FILL IN HERE contributes 26 rows, DESTINATIONS 12, Sheet1 1:
  39 scenarios, 135 cases, 397 messages (S27 lost a message per case).
  The owner's workbook is untouched (the old FILL IN HERE row is simply
  superseded; deleting it there changes nothing).
- **Single-test waits: 60 s after each stage** (owner: "wait 60 secs in
  single tests after each stage - after all adds 60 secs and 1 stage of
  modify again wait 60 secs"). `Send-Payloads` decides "single test" from
  the manifest - exactly ONE test case, one scenario at one status, which
  is what the UI's Single test mode generates - and then
  `timing.singleTestSettleSeconds` (60, new in config.json) replaces the
  settle after the ADDs / setup round before the push, the gap between
  MODIFY rounds and the settle after the last MODIFY before the status
  read (`Get-SingleTestSettleSeconds`, applied at those three sites). Any
  run with more than one case - the matrix, or one scenario at all four
  statuses - keeps 120 / 240. Quick-Test's `-CheckAfterSeconds` default
  90 -> 60 for the same reason. The 30 s setup gap and the 5 s push gap
  are unchanged. `tests/Run-Tests.ps1` zeroes the new key like the others.
- Tests: `tests/16` pins the third group, the replacement (S27 from
  Sheet1, no S40, 26 same-destination rows, six MODIFY2 rows) and probes
  the replace rule and the switch exemption on synthetic two-sheet
  workbooks (`New-TestWorkbook -SecondSheet`); `tests/02` pins S27's
  manifest as `ADD;MODIFY` with the MODIFY in the MODIFY phase;
  `tests/13` pins 60 / the three call sites. Docs: CLAUDE.md, CONTEXT.md,
  SCENARIOS.md ("The Sheet1 sheet"), README, RUNBOOK.
- To run it on its own in the UI: Single test, tick `S27_LOAD_SEQUENCE`,
  pick the status - ADD, 60 s, push, gate, MODIFY, 60 s, status + facts.
  Headless the same shape is `Generate-Payloads.ps1 -Only
  S27_LOAD_SEQUENCE -Statuses TENDERED`, `Send-Payloads.ps1 -RunId <id>
  -MsgTypes ADD`, then `-MsgTypes MODIFY -Resume`. What it tests at
  TENDERED / TENDER_ACCEPTED is again "add a stop to a tendered load" -
  on 2026-09-22 TMS never attached one (`LegsAfterModify` 1). Read, not
  judged.
- **First live run of the new pair: `run-20260929-155041`** (the owner,
  while it was still `S40`; 4 statuses, ASB, ids 95003765-68, regression
  waits). All 4 ADDs OK, all 4 pushes verified (`HJCS DCAB-DRY`, 2 stops,
  1 leg), all 4 MODIFYs OK 15:55 UTC, status HELD on all four after the
  MODIFY. Legs after the MODIFY: **2 at PLANNED and OPEN** (`NUM_STOP` 3 -
  the second stop attached), **1 at TENDERED and TENDER_ACCEPTED**
  (`NUM_STOP` 2 - not attached). Same picture as 2026-09-22: TMS does not
  add a stop to a tendered / accepted load, whatever the ADD looked like.
  So on this row the tendered cases record "stop not attached, status
  held", and that is the expected reading, not a harness fault.

### Later on 2026-09-29 - a new PDRY Swap PDCN(DRY>>Refer) pair on Sheet1; the "goes to OPEN" question

The owner pasted a new pair for `PDRY Swap PDCN(DRY>>Refer)` into `Sheet1`
(row 3; statuses cell `.`) after seeing the case "going to open after the
last modify - it should remain in planned / tendered / tender accepted",
and set the rule: "if you find the issue, dont create new test case,
replace with old ones for all operational test cases, and let load
sequence remain same". So:

- **The Sheet1 Load Sequence row had gone** (row 2 empty when the
  workbook was saved at 15:47), which would have flipped S27 back to the
  old all-setup shape on the next import. Restored it from the test
  runner's copy of the morning's workbook
  (`harness-tests-639262739186875390`), as inline strings, after backing
  the workbook up to `out/scenarios-template.backup-20260929-before-restore.xlsx`.
  The owner chose "hold S27" over re-pasting, so this was the one way to
  keep the sheet the single source.
- **`S23_PDRY_SWAP_PDCN_DRY_REFER` is replaced in place** by the Sheet1
  pair: a single dry PDCN ADD (`111103001001001000001.280000241`), a
  MODIFY that swaps to `R` / `REEFER` with two reefer legs, a MODIFY2 that
  empties the second leg. The Sheet1 statuses cell is `.`, which on a
  fresh row means all four - the first cut did that and the owner pushed
  back at once ("i dont want pdry in open and planned but in tendered and
  tender accepted its working"), so **a replacement now keeps the replaced
  row's statuses (and description body) unless its own cells name some**:
  S23 stays TENDERED + TENDER_ACCEPTED. Generated and verified by
  `Test-Payload` (107 / 116 / 120 intended bytes). 39 scenarios, 135
  cases, 397 messages; FILL IN HERE 25, DESTINATIONS 12, Sheet1 2 (then
  24 / 12 / 3 once S22 followed, below).
- **Why the old pair "went to OPEN" - `run-20260929-134558`** (13:45 UTC,
  the regression matrix, S22 and S23 at TENDERED / TENDER_ACCEPTED, ids
  95003706/07/44/45): every message OK, all four pushes verified on
  `SSM_DONOTUSE T-SSM` (2 stops, 1 leg), MODIFY 14:22, MODIFY2 14:27;
  status after MODIFY2 **OPEN on all four**, `CarrierCode` blank,
  `ServiceCode` `P-DRY` (S22) / blank (S23). The same picture as
  2026-09-22: the commodity swap makes TMS re-rate the load, it finds no
  carrier and un-plans it. Harness side clean; TMS rating is what decides
  whether the new pair holds - only a run tells.
- **First run with the new S23 pair - `run-20260929-230612`** (the owner;
  S23 at all four statuses - before the statuses fix - and S22 at two).
  Every push verified on `SSM_DONOTUSE T-SSM`. After MODIFY2: S23 @PLANNED
  and @OPEN HELD (carrier blank, service re-rated to `P-REEFER`); S23
  @TENDERED and @TENDER_ACCEPTED went to **PLANNED**, carrier and service
  KEPT (`SSM_DONOTUSE T-SSM`) - the tender was withdrawn, the load was not
  un-planned. The old S22 pair in the same run: @TENDERED and
  @TENDER_ACCEPTED -> **OPEN**, carrier blank, `P-DRY`. So the new
  payloads change the outcome from "re-rated, no carrier, OPEN" to
  "tender withdrawn, PLANNED". Nothing in the harness changed for this
  row except the payload bytes: the difference is a single-PDCN dry ADD
  (`111103001001001000001.280000241`, baseline origin, no `TIME_205` /
  `CODE_217` / pickup-time overrides) swapped to TWO reefer legs, then
  the second emptied - versus the old two dry legs (7800010 units each)
  swapped to two reefer legs of 195 units plus a 1-unit dry leg, then
  the dry leg emptied.
- **S22 replaced by a SYNTHETIC mirror of the S23 pair** (owner: "is it
  possible to replicate this in S22 ... both tendered and tender accepted,
  just tell how and then go"). Built from the S23 Sheet1 records with the
  commodity side swapped and written to Sheet1 row 4 under the S22
  test_name (backup `out/scenarios-template.backup-20260929-before-s22-mirror.xlsx`):
  ADD = one reefer leg (`111194001001001110027.750001613`, seq 01001),
  `NUM_111` 019387, `DPNY`, R / REEFER; MODIFY = `NUM_111` 002543, `PPNN`,
  D / DRY, dry leg `111103001002001000001.280000241` (seq 01002) plus the
  reefer leg cut to 1 unit the way S23 cut its dry leg
  (`111194001001000010001.000000613`); MODIFY2 empties the reefer leg.
  Envelope bytes are S23's. Statuses inherited (TENDERED +
  TENDER_ACCEPTED). 6 payloads generated and verified. It is the ONE row
  that is not a real export - its description says SYNTHETIC - and it is
  a guess about what TMS keys on; a real reefer -> dry export pasted
  under the same name replaces it. Registry: FILL IN HERE 24,
  DESTINATIONS 12, Sheet1 3; 39 / 135 / 397 unchanged.
  **First run - `run-20260929-235943`** (owner, S22 @TENDERED and
  @TENDER_ACCEPTED): pushes verified on `SSM_DONOTUSE T-SSM`; after
  MODIFY2 both loads at **PLANNED** (not OPEN), carrier blank, service
  re-rated `P-DRY`. Same family of outcome as the S23 pair (PLANNED, not
  OPEN), though S23 kept its carrier and S22 did not. Owner: "so even this
  issue is fixed".
- **`S22_PDRY_SWAP_PDCN_REFER_DRY` (the old real pair) had the same outcome** (above) and
  still the old FILL IN HERE pair (reefer 2 legs -> dry 2 legs + a temp
  leg, MODIFY2 empties it). No new pair given yet; when one lands on
  Sheet1 under the same test_name it replaces S22 the same way.
- **The owner's S27 single test at TENDERED (`run-20260929-162901`)**:
  ADD OK, push verified (`HJCS DCAB-DRY`), MODIFY OK, status HELD at
  TENDERED, legs 1 - the single-test flow works end to end; the stop did
  not attach to the tendered load, as before.

## 2026-09-24 (afternoon) - origin / destination at TENDERED and TENDER_ACCEPTED, and PDRY, traced in the TMS load database

The owner: "origin and destination is acting weird in tendered and tender
accepted, check errors.csv - the latest report also showed this and also
pdry". Nothing in yesterday's work (the setup round, the 30 s / 240 s
timings, the load-sequence rows) touched these two notes; both were
diagnosed on 2026-09-22 as TMS behaviour and left alone, so
`run-20260924-191916` (S04, S05, S30 at all four statuses, 14:19 local,
the "latest report") reproduced them exactly. Read-only look at every load
of that run (`LD_LEG_T` + `SHPM_T`, columns beyond what `Read-LoadFacts`
records) and at the lane history:

**Origin / destination - harness side is clean.** All 32 messages MQ OK,
all 12 pushes verified, the MODIFY payloads of a scenario are
byte-identical across the four statuses apart from the shipment-id bytes
(cmp), and every MODIFY was APPLIED: `SHPM_T.FRM_SHPG_LOC_CD` = `STL` on
all four S04 loads, `TO_SHPG_LOC_CD` = `30500` on all four S05 loads,
updated 14:26 by `LOGICAPP_API`. What differs is what TMS did next:

| Case | After the MODIFY | Load row says |
|---|---|---|
| S05 destination @TENDERED | TENDERED held | re-rated 14:26:13 (`RATD_DTT`), same `WENL T-DRY`, tender RE-ISSUED (`TDRD_USR_CD = LOGICAPP_API`, 310) |
| S05 destination @TENDER_ACCEPTED | -> TENDERED | same re-rate + re-tender; the re-issued tender waits for a new accept, so 320 -> 310. Same as 2026-09-22 and 2026-09-03 |
| S04 origin @TENDERED and @TENDER_ACCEPTED | -> PLANNED | tender withdrawn, `CARR_CD` and `SRVC_CD` CLEARED, no rating at all (`RATD_DTT` null), 305; `LAST_RATD_*` still `WENL T-DRY`. On 2026-09-22 the same case fell to PLANNED but KEPT `WENL T-DRY` |
| S04 origin @PLANNED / @OPEN | held | origin changed, `WENL T-DRY` kept, never re-rated |
| S30 DD origin @TENDERED / @TENDER_ACCEPTED | -> PLANNED | re-rated 14:34 to the same `WENL T-DRY` (903 mi, both legs `STL`), tender withdrawn and NOT re-issued |

So a destination change re-tenders and an origin change un-tenders; that
is the Logic App / TMS rule, not the push (verified at 310 / 320 before
the MODIFY every time) and not the lane (`STL -> 30500` has 82 `WENL
T-DRY` loads in 180 days; the two carrier-less ones are today's S04). A
`JOBSERVER` batch touched the three S04 loads at PLANNED at 14:53:01 and
changed nothing visible. **Nothing to fix in the harness**; the report
already records carrier / service / legs after the MODIFY, and the
recommendation is to read S04 @TENDERED -> PLANNED and S05
@TENDER_ACCEPTED -> TENDERED as the expected TMS result. Worth adding to
the facts read (small change, not done): `CARR_CMTD_YN`, `SRVC_CMTD_YN`,
`RATD_DTT`, `TDRD_USR_CD` and the per-leg `FRM_SHPG_LOC_CD` /
`TO_SHPG_LOC_CD`, so "was the change applied" and "did TMS re-tender or
un-tender" are columns instead of a database session.

**PDRY - the 2026-09-14 / 09-22 statement "no payload names a service" was
WRONG.** Record bytes 216-220 are the equipment type and land verbatim in
`LD_LEG_T.EQMT_TYP` (`1FCDT`, `1BVDP`, `1BVRP`, `1LADT`); bytes 221-230 are
the SERVICE CODE (`T-DRY`, `P-DRY`, `P-REEFER`). The fieldmap's
`CODE_217` + `COMMODITY_CODE` + `SHIP_MODE_2` + `COMMODITY_TEXT` are slices
of those two tokens (`DRYDRAFT` at 223 is the tail of `T-DRYDRAFT`) - the
offsets are right, the names are not; left as they are because tests and
scenarios use them. Our S17 / S19 ADDs carry `1BVDPP-DRY` exactly as
`payloads/raw PDRY_01_ADD_45674723` does. Lane `BLDV -> 21200`, 120 days:

- 2026-08-04 .. 08-21 (owner's manual tests, ids 3104xxxx / 4567xxxx /
  5104xxxx): every `1BVDP` + `P-DRY` ADD was created `SCDS P-DRY`
  **COMMITTED** (`CARR_CMTD_YN = SRVC_CMTD_YN = T`, 23 of 37 never even
  rated) - that is the P-DRY the owner remembers; the owner's own export
  45674723 is one of them (load 23346888). Every `1BVRP` + `P-REEFER` ADD
  (the "delete dry legs, comm = REFER" shape) got `SSM_DONOTUSE T-SSM`,
  tariff 33363 `FLAT $9999999` = TMS's no-rate fallback. One exception in
  the whole period (45674721, 08-10 13:47, `1BVDP` -> SSM).
- 2026-09-06 onward: EVERY P-mode ADD on the lane is ours (prefix 9500)
  and every one - `1BVDP` included - gets the fallback, uncommitted, and
  is rated 12 s after creation. `SCDS P-DRY` (tariff 34546 `SCDS P-DRY
  NY23100 IL21200`) appears only when a MODIFY makes TMS re-rate (S22,
  S24 and friends). Nobody else has sent a P-mode ADD since 08-21, so the
  data cannot separate "the Logic App stopped committing the named service
  after 08-21" from "something in our bytes"; the only bytes that differ
  from the owner's exports are the ids, `SECOND_NUM` / `NUM_111` (sheet
  values) and the dates (ours pick up TODAY, the owner's picked up 3 days
  or a month ahead - though the Aug `1BVRP` fallbacks had +3 days too, so
  dates alone do not explain the Aug split).

Cheapest next step, not done (it sends a message): ONE S17 ADD with the
pickup pair at TODAY+3 (Quick-Test or a one-row generate with the dates
overridden) and read `CARR_CMTD_YN` / `SRVC_CD` after the settle. If it
commits `SCDS P-DRY`, the date policy is the difference and a P-mode date
policy is a config line; if it still falls back, the finding goes to the
Logic App team with load ids 23346888 (Aug, committed) and 23361382 (ours,
fallback) as the pair to compare. CLAUDE.md and CONTEXT.md corrected.

**Later the same afternoon - the owner's own origin test holds TENDERED;
ours does not; TMS's audit trail says why they differ.** The owner
("I am doing the origin and destination change in tendered and tender
accepted and its not changing operational status using my payloads")
pasted the ADD they used into `errors.csv` (shipment 45471173; the MODIFY
cell and the destination row were still empty). Byte compare against our
S04 MODIFY of `run-20260924-191916`: identical apart from the shipment id,
the destination (41202 vs our 30500), the dates (June 2026, i.e. PAST, vs
our TODAY / TODAY+7) and the envelope Action. **TMS keeps an audit trail
we had not used: `AUDT_LD_LEG_T` / `AUDT_SHPM_T` joined to `AUDT_CTL_T`
on `AUDT_CTL_ID` (`AUDT_CNFG_CD` = event, `AUDT_RPTD_DTT` = when,
`AUDT_USR_CD` = who, `AUDT_SEC_DESC` = how TMS classified it, plus the
load's carrier / status / first stop AT that event).** Read-only, it
gives:

| Load | Events (local time) |
|---|---|
| owner 45471173 (load 23361726) | 14:44:50 ADD **origin STL** -> 41202, PLANCOMPLETE `WENL T-DRY`; 14:45:32 **TENDFRST by `API_TEST2`** (tendered in the TMS UI); 14:48:19 MODIFY **STL -> FCL**: `LOAD_IMSHCHG` "**Modified Load**", TENDCNCL, 14:48:21 **TENDOTHER** -> TENDERED again |
| ours S04 @TENDERED 95003333 (load 23361591) | 14:20:08 ADD FCL -> 30500, PLANCOMPLETE `WENL T-DRY`; 14:24:52 TENDFRST by `LOGICAPP_API` (our API push); 14:26:02 MODIFY **FCL -> STL**: `LOAD_IMSHCHG` "**Suspended**", TENDCNCL, no re-tender, carrier cleared -> PLANNED |
| ours S05 @TENDER_ACCEPTED 95003337 | ADD FCL -> 21200; TENDFRST, TENDACC; MODIFY dest -> 30500: `LOAD_IMSHCHG` "Modified Load", TENDCNCL, TENDOTHER -> TENDERED. Same shape as the owner's |

So the harness applied its change exactly as the owner's was applied (the
shipment audit shows `from=STL` written at 14:26:02 on ours and `from=FCL`
at 14:48:19 on theirs). The difference is TMS's verdict on the change:
**"Suspended"** (load infeasible after the change, tender withdrawn, not
re-tendered) versus **"Modified Load"** (re-tendered). The two tests are
not the same test: the sheet's Origin row (and S04) goes **FCL -> STL**
on a load picking up TODAY; the owner's manual test went **STL -> FCL**
to 41202 on June dates, tendered in the UI. Three candidate causes,
none proven: (1) the direction / the new origin STL under equipment
`1FCDT` (the `FC` byte at 217 does not follow the origin - real traffic
proves that - so after FCL -> STL the load says STL with FCL equipment);
(2) our dates - pickup TODAY 10:00 was already inside its window at
14:26, and TMS may refuse to re-plan a load whose pickup has started,
while wholly past dates are not checked; (3) UI tender vs API tender.
The 2026-09-14 remark "this origin and destination combo causes issues,
keep some other destination" was the same symptom before the 21200 ->
30500 remap; the remap did not change it. To settle it, three
single-shipment sends, each read back through the audit trail: (a) the
owner's exact pair (ADD STL -> 41202, MODIFY FCL, June dates, API tender)
- if it holds TENDERED, the API tender is cleared; (b) FCL -> STL with
the pickup pair at TODAY+3 - if it holds, the date policy is the cause
and a policy line fixes S04 / S30; (c) FCL -> STL, TODAY dates, tendered
by the owner in the UI - isolates (3).

**Sent (owner: "choose the origin and destination change I used but keep
the dates the same") - `run-20260924-210757`**, a one-off registry
(scratchpad CSV via `-ScenarioCsv`, `scenarios.csv` untouched): row
`X_OWNER_ORIGIN` = the owner's pair with the harness's dates (ADD origin
STL -> 41202, MODIFY origin FCL) plus the unchanged `S05_DESTINATION`, at
TENDERED and TENDER_ACCEPTED, ids 95003339-95003342, API tender as
always. PreFlight, `Test-Payload` (the generated ADD is the owner's ADD
byte for byte apart from id and dates) and PostRun passed; report
`reports/report-run-20260924-210757-20260924-212506.xlsx`. **Result: the
harness reproduces the owner's outcome exactly.** Both `X_OWNER_ORIGIN`
loads: `LOAD_IMSHCHG` "Modified Load", TENDCNCL, TENDOTHER 3-5 s later;
@TENDERED held TENDERED, @TENDER_ACCEPTED went back to TENDERED (the
re-issued tender awaits a new accept - the owner's own test was at
TENDERED only). S05 identical. So candidates (2) dates and (3) UI-vs-API
tender are CLEARED; what remains is (1) the change itself: **FCL -> STL
(S04, to 30500 or 21200) is what TMS suspends; STL -> FCL to 41202 it
re-tenders.** S30's LA -> STL is the same family (re-planned, not
re-tendered, PLANNED). The sheet's Origin row is FCL -> STL, so the
registry tests the direction TMS suspends; the owner's manual test is
the other direction. Decision for the owner: paste the STL -> FCL pair
(ADD and MODIFY cells) into the `FILL IN HERE` Origin row - and the DD
ORIGIN row if the same is wanted there - and regenerate with the import
tool; `-OriginTestDestinations` leaves 41202 alone.

**Done (owner: "can make the changes too").** The `FILL IN HERE` Origin
row (row 5) of `scenarios-template.xlsx` now carries the owner's pair:
ADD = the payload from errors.csv verbatim minus the XML prolog (shipment
45471173, STL -> 41202, June dates), MODIFY = the same record with Action
`MODIFY` and origin `FCL` (the owner's MODIFY cell was never pasted; this
is what TMS recorded their change as, and what `run-20260924-210757`
sent). Patched by appending two shared strings and re-pointing only that
row's D5 / E5 cells - the old ADD string is shared by six rows, so it
was not edited. Backup `scenarios-template.bak-20260924-163607.xlsx`.
`tools/Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath scenarios.csv
-Force` regenerated the registry: only the `S04_ORIGIN` row changed
(`fields` gains `ORIGIN_1=STL;ORIGIN_2=STL;DESTINATION=41202`,
`modify_fields` = `ORIGIN_1=FCL;ORIGIN_2=FCL`; dates still the policy).
Suite: 295 passed + the 9 known `.sh` stub failures. SCENARIOS.md row 4
updated. `S30_DD_ORIGIN` (LA -> STL, DESTINATIONS sheet) was NOT changed
- the owner has not said what the DD origin test should become; at
TENDERED / TENDER_ACCEPTED it will keep landing on PLANNED (re-planned,
not re-tendered) until it is.

**Evening - "the destination in tender accepted is still going to
tendered, try different combinations of origin / destination and use
one that works".** Answered from the audit trail before spending
shipments, every `LOGICAPP_API` load since 2026-08-01: a stop-location
change (first or last stop) on a load whose tender was ACCEPTED ->
**89 loads, tender cancelled on all 89** (re-tendered to 310 or dropped
to 305 / 300 / 355; 14 are back at 320 only because they were
re-accepted later). The 7 "tender kept at 320/335 with a different last
stop" loads are the owner's two-stop reefer shape (FCL -> 52400 then a
second ADD for 21200) where the stop was added BEFORE the tender and the
post-accept change was reference-only (`TENDUPD` "Load Tender Updated").
Changes that touch no stop (dates, weight, commodity, references) keep
the accepted tender 478 times out of 485. So TMS's rule is by change
type, not by lane: **origin or destination change after accept =
tender cancelled and re-issued = TENDERED**; our origin pair did the
same at TENDER_ACCEPTED in `run-20260924-210757` (the owner's manual
test was at TENDERED only). No combination to find; not sent. Options
for the owner: (a) record "TENDER_ACCEPTED -> TENDERED, re-tendered
(`TENDOTHER`)" as the expected result of S04 / S05 at TENDER_ACCEPTED
(the loader's `expected_status` column exists for exactly this); (b) a
harness option to re-accept the re-issued tender after a stop-change
MODIFY, so the case ends at 320 - that tests "re-accept after change",
a different case. **Also this evening: Quick-Test `-CheckAfterSeconds`
240 -> 90** (owner: "for single test keep the wait time around max 90
secs"); regression waits unchanged at 240; tests/13, CLAUDE.md and
CONTEXT.md updated.

**Evening - "DD ORIGIN in OPEN is still not working" - the audit trail
shows WHERE the stop-2 MODIFY goes missing.** `run-20260924-191916`, S30
at three statuses, per-leg events from `AUDT_SHPM_T`:

| Status | MODIFY2 (stop 1 -> STL, sent 14:29) | MODIFY3 (stop 2 -> STL, sent 14:33) |
|---|---|---|
| PLANNED (95003329) | leg `_1_1` "Updated" 14:30:12, `FRM=STL` | leg `_2_1` "Updated" 14:34:15, `FRM=STL`; load `LOAD_IMSHCHG` 14:34:15, stops 4 -> 3 |
| TENDERED (95003335) | leg `_1_1` "Updated" 14:30:12 | leg `_2_1` "Updated" 14:34:24; load event 14:34:24 |
| OPEN (95003332) | leg `_1_1` "Updated" TWICE at 14:30:11 | **nothing** - no leg event, no load event, not even a reference-number event, at 14:34 or ever; `_2_1` still `LA`, stops stay 4 |

Same bytes at all three statuses apart from the shipment id (`cmp`), sent
OK on MQ (`runlog.csv` 14:33:49-52). A change TMS refuses still leaves
`LOAD_IMSHCHG` "Suspended" (S04 this morning) - here TMS saw nothing, so
the seq-002 MODIFY on an OPEN load is dropped BEFORE TMS, i.e. in the
Logic App / ASB route. `COMM_DTL_ERR` and `TMS_COMM_DTL_ERR` (PCS side)
have no rows in the last two days, so it is not logged there either.
**It is specific to the ORIGIN change, not to seq-002 MODIFYs at OPEN in
general**: counting "Updated" events per leg over every DD case of
`run-20260924-053913`, leg `_2_1` received its stop-2 MODIFYs at OPEN on
S28, S29, S31, S32, S33, S34, S35, S36, S37 and S38 exactly as at PLANNED
and TENDERED (same counts, same minutes); only S30's leg `_2_1` has zero
at OPEN (still `LA`, last touched at creation 00:43) while its leg `_1_1`
was updated twice by MODIFY2. So: on an OPEN load whose stop-1 origin
has just moved to STL (the load then shows 4 stops: LA and STL pickups),
the message that moves stop 2's origin to STL leaves no trace; on a
PLANNED or TENDERED load it applies and the stops collapse 4 -> 3. Same
on the owner's `run-20260924-061520` (S95003272). **Nothing the harness
can change**: the message is right (it is the one that works at PLANNED
and TENDERED). Hand the Logic App / TMS team: shipment 95003332, load
23361689, MQ msgid `...04bdc92a` at 19:33:49Z, "MODIFY with load
sequence 002 changing the origin of stop 2 on a load at Open (300)
leaves no trace in TMS; the same message at Planned (305) updates leg
_2_1; other stop-2 changes at Open (dates, weight, commodity) apply".

**Later that night - "destination is fine, can you correct the origin
one" -> the ORDER of the two origin MODIFYs is the fix.**
`run-20260925-011710` (ids 95003348-95003353, PLANNED and OPEN, report
`reports/report-run-20260925-011710-20260925-013627.xlsx`), three rows
from a scratch registry: the shipped S30 (stop-1 origin -> STL, then
stop-2 origin -> STL), `X_DD_ORIGIN_STOP2_FIRST` (the same two messages
in the other order) and `X_DD_ORIGIN_STOP2_ONLY` (stop 2 alone). Legs
read from `SHPM_T` after the 240 s settle:

| Variant | PLANNED | OPEN |
|---|---|---|
| shipped S30: stop 1 then stop 2 | STL / STL, 3 stops | STL / **LA**, 4 stops (4th time) |
| stop 2 first, then stop 1 | STL / STL, 3 stops | **STL / STL, 3 stops** |
| stop 2 only | LA / STL, 4 stops | LA / STL, 4 stops |

So on an OPEN load the Logic App / TMS drops the stop-2 origin change
only when stop 1's origin has ALREADY moved (the load then has two
pickups); sent first, it applies. Fix on our side: swap the DD ORIGIN
row's `modify2_payload` and `modify3_payload` cells in the `DESTINATIONS`
sheet (the stop-2 record with STL becomes MODIFY2, the stop-1 record with
STL becomes MODIFY3 - their own dates travel with them under
`-SheetDateOffsets`, and `-OriginTestDestinations` still maps 10275 /
10261 to 30500 / 21200), then regenerate. Patched copy built and dry-run
(only the S30 row changes); installing it needs the workbook closed -
Excel held it (`~$scenarios-template.xlsx`) when this was written. What
S30 then tests at every status is "origin change on both stops, stop 2
first"; the old order stays reproducible from the scratch CSV in this
entry if the Logic App team wants it.

Worth building regardless: `Read-LoadFacts` reading the audit trail
(events after the push, `AUDT_SEC_DESC`) into Notes, so "Suspended" is a
column instead of a database session. **DD origin at OPEN, one leg**:
unchanged from this morning's note - TMS applies the stop-1 origin and
drops the stop-2 one on an OPEN load (PLANNED / TENDERED update both);
the audit trail of an OPEN DD load is the next thing to read.

## 2026-09-24 - the setup round is ON for the DD rows (owner: "send adds, then send modify for the DD test cases, then go for status push")

The owner read the 2026-09-22 table (second leg at PLANNED / OPEN on every
DD case, never at TENDERED / TENDER_ACCEPTED unless the load fell out of
the tender) and asked for the second stop to go out BEFORE the push, for
the DD rows and the load-sequence rows at all four statuses. Done:

- `scenarios.csv` regenerated with `tools/Import-ScenarioSheet.ps1
  -SetupWithAdd` (the workbook was open in Excel, so from a byte-identical
  copy via `-SheetPath`): the 12 `DESTINATIONS` rows S28-S39 now carry
  `setup_actions=MODIFY` (manifest `Phase=SETUP`, Action still MODIFY, no
  `stop_add_actions`). `S27_LOAD_SEQUENCE` is unchanged BY DESIGN: it is a
  `FILL IN HERE` row whose second destination is its LAST message
  (MODIFY2), and the loader requires a test MODIFY after the setup, so
  there is nothing to move. Its TENDERED / TENDER_ACCEPTED cases will keep
  `LegsAfterModify` 1 (TMS's rule), which is the expected result there.
  Making S27's whole chain pre-push would need the loader rule relaxed
  (a case with no MODIFY phase) - not done, ask the owner if wanted.
- `tests/16` derives the registry with `-SetupWithAdd`; tests 02 and 14
  (x2) that pinned "no setup in the shipped registry" now pin the new
  shape (setups only on DD rows, always the first MODIFY, ride
  `-MsgTypes ADD`, announced as their own round, excluded from the MODIFY
  phase). Suite: 295 passed + the 9 `.sh` stub failures.
- `-Only "S27,S28"` under `powershell -File` arrived as ONE string in
  `Generate-Payloads` and `Send-Payloads` (the same bug `-MsgTypes` had on
  2026-09-07); both now split on commas.
- Docs: CLAUDE.md, CONTEXT.md, SCENARIOS.md, README.md, RUNBOOK-AVD.md and
  the import tool's examples all carry the switch now.
- **`timing.setupGapSeconds` = 30** (owner, same night: "send adds, then
  send modify after 30 secs, then push operational status, then the rest
  of the modifies the way you were sending before"): the wait between the
  ADDs and the setup round is now its own setting (`Get-SetupGapSeconds`
  in Send-Payloads; absent = the settle wait). The wait after the setup
  round before any push is still `batchSettleSeconds` (120), and the
  MODIFY rounds after the push are unchanged. `run-20260924-053913` ran
  BEFORE this change, with 120 s before the setups; the next run is the
  first at 30 s - if its DD loads drop to OPEN the way the 0 s / Action
  ADD shape did on 2026-09-15, that is the number to raise.

- **Later the same night - the load-sequence rows send EVERY MODIFY
  before the push** (owner: "for dd_load sequence we need to send all
  modify before operational status changes ... send all add, then modify,
  wait again, then the 2 modify"). Built: `-SetupAllOn` on the import tool
  (default `*LOAD*SEQUENCE*`, with `-SetupWithAdd`) puts every MODIFY of
  S27 / S39 in `setup_actions` (`MODIFY;MODIFY2`); the loader no longer
  insists on a test MODIFY after the setup; `Send-Payloads` sends the
  setups IN ROUNDS BY KIND (all setup MODIFY, `setupGapSeconds`, all setup
  MODIFY2, then the 120 s settle and the pushes) and treats a MODIFY phase
  with nothing to send as a notice (a run of only S27 / S39 has none).
  Fixture row `X_SETUP_ALL`; tests 02, 10, 14, 15, 16 updated. S27 / S39
  at TENDERED / TENDER_ACCEPTED then test "push a load that already has
  all its stops" - the run below says whether the legs hold.
- **Four minutes after any MODIFY** (owner, later still: "you gotta wait
  4 mins after in single test after u send modify and in regression
  testing wait for 4 mins"): `timing.modifyRoundGapSeconds` 120 -> 240,
  `afterLastModifySettleSeconds` 600 -> 240, new `setupSettleSeconds` 240
  (the wait after the setup round before the pushes - a setup message is
  a MODIFY on the wire; absent = the batch settle), and Quick-Test's
  `-CheckAfterSeconds` default 20 -> 240. The 30 s setup gap (ADDs -> first
  setup round, and between setup rounds) is as the owner set it earlier
  tonight and stays. tests/13 pins the four values.
- **S30_DD_ORIGIN at OPEN, "only one leg was updated"** (owner) - read
  from `SHPM_T` on `run-20260924-053913`: at OPEN (S95003222) leg `_1_1`
  has `FRM_SHPG_LOC_CD = STL` (updated 00:55) but leg `_2_1` still `LA`
  (last updated 00:44, when it was created) - the stop-2 origin MODIFY3
  (`ORIGIN_1/2 = STL`, `LOAD_SEQ_130 = 002`, sent OK, byte-identical to the
  one that worked) was not applied, hence `NUM_STOP` 4 (two pickups). At
  PLANNED (S95003209) and TENDERED (S95003235) BOTH legs read `STL`
  (updated 00:58). So it is TMS refusing / dropping the second-stop origin
  change on an OPEN load, not the payload. Same picture on the owner's
  own `run-20260924-061520` (S95003272). Not fixed - TMS side; the
  per-leg read (`FRM_SHPG_LOC_CD` / `TO_SHPG_LOC_CD` per `SHPM_T` row) is
  the "stop-level read" that was missing and could be added to the facts.

**`run-20260924-053913`** - 13 rows x 4 statuses, 52 cases, 216 messages
(52 ADD, 48 SETUP, 4 MODIFY, 52 MODIFY2, 44 MODIFY3, 8 MODIFY4, 8 MODIFY5),
ASB queue, ids 95003206-95003257, PreFlight and `Test-Payload` passed,
started 05:39 UTC headless with `-MsgTypes ADD` only: ADDs, 120 s, the 48
setup messages, 120 s, 52 pushes, status + legs read per case. **The
owner asked for ONLY the first MODIFY (the second stop) and the push - no
MODIFY2..MODIFY5 in this run**; they stay unsent and can follow later with
`Send-Payloads -RunId run-20260924-053913 -MsgTypes
MODIFY,MODIFY2,MODIFY3,MODIFY4,MODIFY5 -Resume`. Then PostRun + report.
(The owner then asked for the rest of the MODIFYs after all - sent with
that exact command, 116 messages in 5 rounds, 0 failed; PostRun passed;
report `reports/report-run-20260924-053913-20260924-061343.xlsx`.)

**Result - the setup round does what it was meant to.** After the ADD +
setup round, **all 52 pushes verified** and every DD case had **2 legs at
all four statuses** (S39 3 after its stop-3 MODIFY; S27 1 at TENDERED /
TENDER_ACCEPTED as expected - its stop comes after the push). After all
the MODIFYs, still 2 legs on every DD case at every status. Status held:
PLANNED 13/13, OPEN 13/13, TENDERED 7/13, TENDER_ACCEPTED 7/13. The six
per tendered status that did not hold fell to **PLANNED** (not OPEN as
on 2026-09-22): S30 (origin / destination change, carrier kept `WENL
T-DRY`) and the commodity swap / delete rows S33, S34, S35, S36, S38
(carrier NULL, re-rated `T-DRY` / `T-REEFER`) - TMS re-rating and
un-tendering a load whose commodity or stops changed, recorded in the
facts columns, not a harness fault. S28, S29, S31, S32, S37, S39 held
TENDERED and TENDER_ACCEPTED with both legs. Remaining question for the
owner: is "the second leg was not updated" (OPEN) still seen with these
payloads, and on which field - a stop-level read is still not built.

## 2026-09-22 - the owner's errors.csv from run-20260922-130256, traced to the TMS load database

The owner exported the Results sheet of `run-20260922-130256` (135 cases,
401 messages, ASB queue) to `errors.csv` with a note per case, and asked
for the TENDERED notes to be read as TENDER_ACCEPTED notes too ("same
issues in both"). First the harness side, from the run's own artifacts:
**all 401 messages went out MQ OK** (134 ADD, 135 MODIFY, 72 MODIFY2, 44
MODIFY3, 8 MODIFY4, 8 MODIFY5; rounds 14:17 / 14:22 / 14:25 / 14:28 /
14:30 UTC, status read at 14:40) and **all 134 pushes verified**. So "some
modify was not sent" is ruled out by `runlog.csv`. Then the TMS load
database, read-only, for every load of the run (the table is
`out/run-20260922-130256/tms-load-facts.csv`; the after-MODIFY facts are
also merged into `results/20260922-080812.csv`, PassFail untouched, the
file as it was is `...csv.bak-before-facts`):

| Owner's note | Cases | What the database says |
|---|---|---|
| "the second leg was not created" (TENDERED; and TENDER_ACCEPTED per the owner) | S27-S33, S37, S39 | a second destination is a second `SHPM_T` row `S<id>_2_1`. **Absent on every one of these** (1 leg, `NUM_STOP` 2). At PLANNED and OPEN the same message created it on every DD case (2 legs, `NUM_STOP` 3; S39 3 legs). TMS does not attach a stop to a tendered / accepted load. |
| "going to open, should remain in planned" (TENDERED + TENDER_ACCEPTED) | S22, S23, S34, S35, S36, S38 | every one has **`CARR_CD` NULL** and a re-rated `SRVC_CD` (S22 `P-DRY`, S23 blank, S34/S36/S38 `T-DRY`, S35 `T-REEFER`; `LAST_RATD_*` still the tendered carrier/service). The commodity / leg swap made TMS re-rate the load, find no carrier, and un-plan it -> OPEN. The non-PDRY swaps that found a carrier on re-rating (S13, S15, S33: `NAFL T-REEFER` / `WENL T-DRY`) fell to PLANNED instead. And once OPEN, the second leg DID attach on S34/S35/S36/S38 (2 legs) - consistent with the row above. |
| "the second leg was not updated" (OPEN) | S28-S38 | the `_2_1` row exists on every one (2 legs); whether MODIFY3's change to it applied is not readable from `SHPM_T` / `LD_LEG_T` columns the harness knows. Every MODIFY3 was sent OK, 3.5 min after MODIFY2. Open: needs the owner to say which field they checked, or a stop-level table. |
| "the service id is T-ssm, it should be P-DRY" (S17-S20 TENDERED; and TENDER_ACCEPTED) | S17-S20, S25 | `SRVC_CD` = **`T-SSM`**, `CARR_CD` = **`SSM_DONOTUSE`** on all nine PDRY loads still at their status, and `LAST_RATD_SRVC_CD = T-SSM` on S21/S22/S23 too - so TMS rated EVERY P-mode ADD to `SSM_DONOTUSE / T-SSM` at creation. `P-DRY` / `P-REEFER` appear only after a commodity MODIFY re-rated the load (S21 `P-REEFER`, S22 `P-DRY`, both carrier NULL; S24 `SCDS P-DRY`, PLANNED). The service is TMS's rating: the record carries `PPNN` / `P` / `PP` exactly as the owner's export did (2026-09-14 byte compare), no payload names a service or carrier, and the real P-mode ADDs in `payloads/raw` carry the pull date on the pickup day as ours do (checked 2026-09-22, so the one candidate byte difference is gone). **For the owner / TMS side: why does rating put a P-mode `BLDV -> 21200` / `-> 93600` ADD on `SSM_DONOTUSE`?** The harness tender-accepts against whatever carrier the load has (S17-S20 @TENDER_ACCEPTED accepted for `SSM_DONOTUSE`). |
| "operational status change was not done properly" (S05 @TENDER_ACCEPTED -> TENDERED) | S05, S30 | the push was verified at 320 (`status-results.csv`, 2.6 s); the destination-change MODIFY took the load back to 310 with `WENL T-DRY` intact - the same fall-back as `S04@TENDER_ACCEPTED` on 2026-09-03. TMS re-tenders on a destination change; the push was fine. |
| S26 no shipment id in the export | S26 | the Results sheet put a MODIFY-only case's id in `Modify Shipment Id`, which the export dropped. Fixed: it is in `Shipment Id`. And `S95002508_1_1` EXISTS in `SHPM_T` with no load - the never-added MODIFY created a shipment leg and no load, which is the outcome the owner wanted to see; the report will say `NOT FOUND` (no load) with `Legs` 1. |

Built, all tested (294 passed, the 9 known `.sh` stub failures only) and
the reads proven live against `ABIQATM`:

- **What TMS made of the load is now recorded per case**, after the push
  and again after the MODIFYs: `loadDatabase.queries.loadFactsSql`
  (`CARR_CD`, `SRVC_CD`, `NUM_STOP` by load id) and `legsSql` +
  `legsKeyFormat` (`SHPM_T` rows `S<id>_%`, kept when shaped
  `S<id>_n_m`). `New-LoadDbReaders` gains `FactsReader` / `LegsReader`;
  `Read-LoadFacts` never throws (a failed read lands in Notes).
  `status-results.csv` and `status-after-modify.csv` gain `CarrierCode,
  ServiceCode, Stops, Legs`; the regression CSV gains `CarrierAfterAdd,
  ServiceAfterAdd, LegsAfterAdd` and `CarrierAfterModify,
  ServiceAfterModify, LegsAfterModify` (PassFail and Notes still last);
  the Results sheet gains `Carrier / Service after ADD`, `Legs after
  ADD`, `Carrier / Service after MODIFY`, `Legs after MODIFY`. ~170 ms a
  case on the run's DbQuery server.
- **The setup round moved to after the ADD settle wait** (ADDs, wait,
  setups, wait, pushes) instead of each setup riding right behind its
  ADD - the back-to-back shape is what dropped the loads to OPEN on
  2026-09-15, and a second-stop MODIFY to a load already at PLANNED is
  proven to attach (every DD case at PLANNED this run). **The registry
  is unchanged** (no setup rows - CLAUDE.md rule); the owner flips it
  with `tools/Import-ScenarioSheet.ps1 -SetupWithAdd -OutPath
  scenarios.csv -Force` if the second leg is to exist before the push to
  TENDERED / TENDER_ACCEPTED. What that changes: the stop-2 message is no
  longer "a MODIFY at status X", it is setup; the date policy moves to
  the first test MODIFY (as on 2026-09-14).
- Results sheet: a MODIFY-only case's id is in `Shipment Id`.
- Tests: 12 (columns, MODIFY-only id), 14 (setup round order), 15
  (settings, both readers, `Read-LoadFacts`, columns, send-flow text).

**Same evening, `run-20260922-171010` (first run with the facts columns):
7 pushes failed, all PDRY rows at TENDER_ACCEPTED** (S17, S19, S21-S25:
"did not reach TENDERED within 120s, last seen PLANNED"). What the
columns say: at push time those seven loads carried `SSM_DONOTUSE` with
service already **`T-DRY` / `T-REEFER`** (not `T-SSM`), their
`processTender` answered 200 after 6-8 s (2 s on the ones that worked)
and the status stayed 305; read again afterwards they are `WENL T-DRY` /
`NAFL T-REEFER`, PLANNED, `SRVC_CMTD_YN = T`. The same nine rows at
TENDERED, pushed 5-15 minutes earlier, tendered fine on `T-SSM`, and so
did S18/S20 (RDRY) at TENDER_ACCEPTED; the previous run's identical
TENDER_ACCEPTED cases went straight to 320 on `SSM_DONOTUSE T-SSM`. So
TMS re-rated these PLANNED P-mode loads (dry / reefer `BLDV -> 21200`)
away from `SSM_DONOTUSE` between the ADD (17:12) and the tender
(17:28-17:42), and a tender that lands during that re-plan does nothing.
Not a harness fault, and not the 2026-09-07 auto-accept. Remedy: the
ladder is idempotent, so `.\Send-Payloads.ps1 -RunId run-20260922-171010
-MsgTypes ADD -Resume` re-pushes exactly the seven (no ADD is re-sent,
PreFlight is on file); the UI's MODIFY phase then reads the new outcome.
Candidate hardening, not done: when a tender times out at PLANNED and
the carrier / service changed while we waited, retry the tender once and
say so in Notes.

**Same evening, second look at the DD payloads (owner: "still not working
... the payloads maybe created are wrong - check the payloads I have given
you, they are working for planned but not for other status").** A byte
compare of the sheet's DD cells against the payloads sent at TENDERED
(S28, S39 of `run-20260922-171010`) found the record identical apart from
the shipment id and the DATES - and the dates are the finding. In every
one of the 12 DESTINATIONS rows the second-stop message (`10261`, seq
002) delivers **one day after** the first stop's date while the stop-1
messages keep the ADD's dates; S39's third stop delivers five days later;
`payloads/raw add_2_destination_02` (real traffic) has stop 2 a day after
stop 1 too. The import tool had been dropping those moves as "exports from
different days" (2026-09-07 note), so every stop the harness sent carried
the same TODAY+7 delivery. Done:

- `tools/Import-ScenarioSheet.ps1 -SheetDateOffsets` (default
  `DESTINATIONS`): each MODIFY's four dates = the ADD's policy dates + that
  message's day offset from the sheet, emitted where the offset changes
  from the message before (specs stack): stop 2 `{{TODAY+8}}`, back on
  stop 1 `{{TODAY+7}}`, S39 stop 3 `{{TODAY+12}}`. The pull /
  date-and-time policy now lands on the message(s) where the SHEET moves
  the pickup pair - on S31 / S32 that is MODIFY2 (stop-1 change) and
  MODIFY3 (stop-2 change), not the first MODIFY, which closes the
  2026-09-07 open question. Delivery-before-pickup is checked per message.
  `FILL IN HERE` unchanged.
- `scenarios.csv` regenerated (12 DD rows changed); `tests/16` pins the
  offsets, the policy placement and the `FILL IN HERE` behaviour; a
  generated S28 / S32 / S39 at TENDERED passes `Test-Payload`.

This is the one difference between the owner's payloads and the harness's
that was left, so the next full run answers whether the +1 delivery is what
lets TMS attach the second stop to a tendered load. If `LegsAfterModify`
is still 1 at TENDERED with these payloads, the payloads are no longer the
suspect and the setup round (`-SetupWithAdd`) is the remaining lever.

**`run-20260922-193527` (70 cases, the DD rows at all four statuses, with
the +1 delivery on stop 2 - confirmed in the sent payloads) answered it:
the dates were not the reason.** `LegsAfterModify` per DD case: PLANNED
2 legs on all 12 (S39 3), OPEN 2 on all 12, TENDERED and TENDER_ACCEPTED
**1 leg on 8 of 12** - the same eight as before (S28-S33, S37, S39) - and
2 only on the four that fell to OPEN (S34, S35, S36, S38). S27 the same
(2 legs at PLANNED / OPEN, 1 at TENDERED / TENDER_ACCEPTED). So the
payloads are byte-identical to the sheet apart from ids and policy dates
AND still no stop attaches to a tendered load. Remaining lever: the setup
round (`-SetupWithAdd`), i.e. second stop before the push. The run's one
push failure (S35 @PLANNED: the ADD itself landed at OPEN, `SSM_DONOTUSE
T-SSM`, no carrier found) is TMS planning; the harness skipped its five
MODIFYs and reported them as failed, as designed.

Owner decisions pending: (1) switch the setup round on for the DD rows
(`-SetupWithAdd`) or keep "second stop as a MODIFY at status X" and read
`LegsAfterModify` = 1 as the expected TMS behaviour; (2) the `T-SSM` /
`SSM_DONOTUSE` rating of P-mode ADDs is a TMS / rating question - the
harness bytes match the real PDRY exports; (3) which field "second leg
not updated" was checked on, so a stop-level read can be added.

## 2026-09-15 - the MODIFY phase goes out in rounds (owner: "all 1st modify, then all 2nd modify, and so on")

TMS can take up to ten minutes over a MODIFY, so a case's MODIFY2 must not
follow its MODIFY straight away. `Send-Payloads` now sends the MODIFY phase
in rounds: every case's MODIFY (manifest order), then
`timing.modifyRoundGapSeconds` (**120**, new), then every MODIFY2, the gap,
every MODIFY3 ... up to MODIFY5. With the whole matrix in each round a
case's messages are already minutes apart before the gap; raise the gap to
600 if MODIFY2 still lands before MODIFY has applied. Nothing else in the
phase changed: the same gate (cases whose push failed are skipped), the
same "closed on its last message" rule, the same settle wait and one status
read per case afterwards. `tests/14` proves the order from a dry run of the
shipped registry; `tests/Run-Tests.ps1` zeroes the gap like the settle waits.

**Same day, "after the last modify is sent you might have to wait for some
more time":** the wait between the last round and the status-after-MODIFY
read is now `timing.afterLastModifySettleSeconds` (**600**), no longer the
120 s batch settle. Absent = the batch settle, so an older config still
runs. `tests/13` pins the value and that Send-Payloads reads it.

## 2026-09-15 - the second stop goes back to the MODIFY phase (owner: "go back to normal")

`run-20260915-032955` (135 cases, 401 messages, the first run with the
2026-09-14 setup phase) failed 36 cases, every one of them a DD row:

| Status | Status after ADD | Reached | Cause |
|---|---|---|---|
| PLANNED (12) | OPEN | OPEN | the load was never PLANNED |
| TENDERED (12) | OPEN | OPEN | processTender on an OPEN load does nothing |
| TENDER_ACCEPTED (12) | OPEN | FAILED | no carrier on an unplanned load |

On the run before (`run-20260914-020139`, second stop as a MODIFY after the
push) every one of those 48 DD cases landed PLANNED and reached its status.
So: a second Action-ADD message right behind the first ADD makes TMS drop
the load to OPEN. The setup phase was not required to fix anything the
owner had reported - it was an attempt at "the second leg is not attached",
and it traded 0 push failures for 36.

Done:
- `tools/Import-ScenarioSheet.ps1`: `-StopAddAction` defaults to `MODIFY`
  (the sheet's Action) and a new `-SetupWithAdd` switch, off, gates the
  setup phase. Defaults = the normal flow: every second-stop message is an
  ordinary MODIFY in the gate phase, date policy on the first MODIFY.
- `scenarios.csv` regenerated: 13 DD rows changed - `setup_actions` and
  `stop_add_actions` blank, the policy back on `modify_fields`.
- The `setup_actions` / `stop_add_actions` mechanism in the loader,
  generator, sender and `Test-Payload` is untouched and now proven from
  `tests/fixtures/scenarios-setup.csv` (tests/02, tests/14); tests/16 pins
  the defaults and both switches.
- CLAUDE.md, CONTEXT.md, SCENARIOS.md say so.

Open finding, back on the list: a second stop sent after the push to
OPEN / TENDERED / TENDER_ACCEPTED does not attach (errors.csv,
2026-09-14). Untried: `-StopAddAction ADD` alone (stop in the MODIFY phase
but with Action ADD).

## 2026-09-14 evening - slow the status phase back down (owner: "too fast, its causing errors")

The owner ran with the morning's speed-up and asked for the old shape
back: ADDs first, wait 120 s, then change the operational status - and
"a bit slower". Three config values, one small code path, no change to
what is sent or recorded:

- `timing.addSettleSeconds` 60 -> **120**: the two-minute wait now applies
  after a single ADD too, not only after several.
- `statusApi.parallelPushes` 6 -> **1**: pushes go one after the other
  again. The runspace-worker path stays in the code, unused, for when TMS
  can take it.
- `statusApi.pushGapSeconds` (**new, 5**): a pause between one case's push
  and the next on the sequential path, never before the first case, never
  in the parallel path. 0 = no pause; absent = 0. `tests/Run-Tests.ps1`
  zeroes it like the settle waits.

The persistent DbQuery JVM and the 2 s poll interval are kept - they only
make each read cheaper, they do not push TMS harder. Test in `tests/13`
pins all three values and the no-pause-before-the-first-case rule.

## 2026-09-14 - the owner's errors.csv from the first full ASB matrix, the status push made fast, load ids in the report

The owner ran the full matrix on the new ASB queue (`run-20260914-020139`,
135 cases, 401 messages) and wrote what they saw per case into `errors.csv`
(their file, untouched here). Every note traced to one of five causes:

1. **"the second leg is not attached / only one leg changed" (every DD row
   at OPEN, TENDERED, TENDER_ACCEPTED; S27 too).** The second-stop message
   was sent in the MODIFY phase, i.e. AFTER the load had been pushed to its
   status; at PLANNED the same message attached fine. Real traffic sends the
   second destination straight after the first, as an ADD
   (`payloads/raw add_2_destination_02_ADD_45674561`, same shipment number,
   `LOAD_SEQ_130=002`). Fix: `setup_actions` / `stop_add_actions` registry
   columns (derived by the import tool from `LOAD_SEQ_130`), manifest
   `Phase` / `EnvelopeAction`, the ADD phase sends ADD + SETUP messages
   before the push, `Test-Payload` checks the Action per manifest row, a
   failed setup message fails its case (`SETUP FAILED`). The date policy
   moves to the first non-setup MODIFY (closes the 2026-09-07 open question).
   **REVERTED 2026-09-15** - see the entry above: the second ADD dropped the
   load to OPEN. Mechanism kept, switched off in the shipped registry.
2. **"Pull date not happening" (S03, S19, S20, S32).** Our pull-date MODIFY
   moved `DATE_197` with the pickup (the 2026-09-03 derivation); every real
   pull-date MODIFY in `payloads/raw` and the owner's own sheet cells leave
   197 at the ADD's value. The import tool now pins `DATE_197={{TODAY}}` on
   pull-date rows. If TMS still shows no pull-date change after this, the
   payload is byte-for-byte what real pull-date traffic sends and the
   difference is on the ASB route.
3. **"this origin and destination combo causes issues, keep some other
   destination, change this for all origin change test cases" (S04, S30).**
   `-OriginTestDestinations` in the import tool, default `21200 -> 30500`,
   `10275 -> 30500`, `10261 -> 21200` (the config.domain known-good list),
   applied to every message of a row named "origin". **Owner to confirm the
   lanes plan**; any other pair is a parameter, not a code change.
4. **"its not a pdry payload, its shows t-ssm" (S17-S20, S25).** A masked
   byte compare of the generated PDRY ADD against the sheet's ADD cell:
   record identical apart from ids and policy dates, envelope identical
   (`SSM` / `ITM` / `ADD   `). The record carries `PPNN` / `P` / `PP`
   exactly as the owner's export did, and no payload anywhere contains the
   text `PDRY`. So the service id TMS shows is NOT taken from our bytes -
   the ASB route derives it from something else (or the same record via the
   legacy route reads as PDRY and via ASB as T-SSM). **A finding for the
   Logic App side, not a harness fix.** Open question to the owner: what
   in the record is meant to say PDRY?
5. **"It should be in Planned" / "moved to open" (status after MODIFY).**
   Observations of TMS, recorded as such. Where the DD rows held TENDERED,
   the MODIFYs had not applied at all (cause 1); S22/S23 going OPEN after a
   PDCN swap at TENDERED is TMS behaviour to raise with the owner.

**Speed (owner: "pushing the operational status ... is taking a long
time").** The run's log: ~720 load-database reads at ~2.2 s each (a JVM
started and `DbQuery.java` compiled for every one) plus 5 s poll sleeps,
22 minutes for 135 pushes, 5 more for the 135 after-MODIFY reads. Now:
`java/DbQuery.java --serve` keeps ONE JVM and connection per run (84 ms a
read, measured live), `verify.pollIntervalSeconds` 5 -> 2, and
`statusApi.parallelPushes` (6 then; **1 since the same evening**, see above)
pushes cases through runspace workers that
call the same `Set-ShipmentStatus` and record through the same code.
Measured read-only on 8 PLANNED cases of the real run: 7 s wall for the
whole status phase, ~200 ms a case, every JVM stopped afterwards (was
~7 s a case). The MQ puts (one JVM each, ~1.2 s, 401 a run) are untouched
- the same trick would apply to `MqPut` if the sends become the bottleneck.

**Report:** the Results sheet has a `Load Id` column next to `Shipment Id`
(from the status push's `SystemLoadId`).

Tests: 02/10/14/16 updated for the new columns, the pinned pull date and
the Action per manifest row; new cases for setup detection, stop-adds, the
origin destination override, the loader's validation and the phase split.
The DbQuery server and the parallel path were proven live (reads only) and
are not unit-tested - they need a JVM and the database.

## 2026-09-13 - third queue: `PCS.WM.I2.PAYLOAD_ASB` (label `ASB`)

The owner added a new queue. It is one config line -
`routing.queueLabels."PCS.WM.I2.PAYLOAD_ASB" = "ASB"` - because every
queue-side choice is built from that list: the CSV `queue` column,
`Generate-Payloads -Queue ASB`, the UI's Queue box (and its banner), the
manifest's `QueueLabel`, and the report. `BOTH` is unchanged (still the
LA + WM pair, `routing.bothQueues`). The registry stays `queue=WM` by the
2026-08-28 decision; nothing is sent to ASB until a run picks it. Two
follow-on edits: the report's Comparison sheet now requires LA **and** WM in
the run (before, any two sides triggered it, so a WM + ASB run would have
produced a sheet of blank LA columns), and the UI combo's dropped list is
wider so the longer name reads in full. `tests/14` covers the ASB label and
asserts BOTH does not include it. `Quick-Test -Queue` takes the full name.

**Open:** what ASB feeds is assumed to be the Azure Service Bus route
(CONTEXT.md background: ordered MODIFY processing via a Service Bus topic) -
the owner has not said, and nothing has been put on it from here yet. The
first live put will also prove PUT authority on that queue.

## 2026-09-07 - the DESTINATIONS sheet and MODIFY3..MODIFY5

The owner asked for a second batch of scenarios (different destinations, one
ADD followed by 2 to 5 MODIFYs) and said the existing 27 rows are the
"same destination" group. Done, all tested (279 passed; the 9 known `.sh`
stub failures only):

- `scenarios-template.xlsx` gained a `DESTINATIONS` sheet: the `FILL IN
  HERE` columns plus `modify3_payload` .. `modify5_payload`, header bold and
  frozen, plus four rows on `how to fill`. The existing sheets were not
  rewritten (the `FILL IN HERE` import is column-for-column identical apart
  from the new group prefix; real Excel opens the file). The workbook as it
  was is `scenarios-template.bak-20260907-140331.xlsx` (gitignored).
- The harness now knows `MODIFY`, `MODIFY2` .. `MODIFY5`
  (`Get-HarnessMsgTypes`, `Get-HarnessModifyMsgTypes`,
  `Get-HarnessModifyFieldColumn` in `lib/Harness.Common.ps1`). The loader
  derives the sequence from the populated `modifyN_fields` columns and
  refuses a gap; the generator stacks each MODIFY on the last; the report has
  one result column per step; the UI's MODIFY phase sends every MODIFY kind.
  `Send-Payloads` needed no logic change: its MODIFY phase already sends
  every non-ADD and reads the case's LAST message from `ActionSequence`.
- `tools/Import-ScenarioSheet.ps1` reads `FILL IN HERE` and (when present)
  `DESTINATIONS` into one CSV, numbering on (`S28`..), prefixing each
  description with the sheet's group (`-SheetGroups`), diffing each MODIFY
  against the one before it, and refusing a blank modify column before a
  filled one. Date policy applies to the first MODIFY only.
- `scenarios.csv` was regenerated: three new columns
  (`modify3_fields`..`modify5_fields`, blank on the 27 rows) and the
  `same destination - ` description prefix. Nothing else changed.

**Also 2026-09-07 - the UI banner said `PCS.LA.I2.PAYLOAD`.** It was
showing config's `mq.queue` default (what a BLANK queue column means), not
where the run went (every row says WM). Fixed the way the owner asked - a
choice: `Generate-Payloads -Queue LA|WM|BOTH|<name>` overrides every row's
queue column for a run (tested in `tests/14`), and the window has a
**Queue** box (defaults to the side the rows agree on, WM) whose choice
drives the banner and the run, frozen while a run is at the gate. The
window was launched to confirm it constructs.

**DESTINATIONS imported (later the same day).** The rows were in Excel
unsaved ("I don't see my test cases" - the file on disk was the empty
sheet); saved through Excel COM, then imported: 12 rows, `S28`..`S39`, 48
cases, 204 messages - the full registry is now **39 scenarios, 135 cases,
401 messages**. Two rows failed first at offsets 366-396: a FIFTH PDCN leg,
never seen in the 75 raw records. `PDCN5_SLOT` (+ sub-fields) added to
`fieldmap.csv`; rows listed in SCENARIOS.md. The rows are the two-stop
shape (stop 1 `10275` seq 001, stop 2 `10261` seq 002), with the sheet's
MODIFYs alternating between the stops.

- **Owner question:** on `S31_DD_DATE_AND_TIME` / `S32_DD_PULL_DATE` the
  date policy moves the FIRST MODIFY, which is the stop-2 message; stop 1's
  MODIFY (MODIFY2) keeps the ADD dates. Right message? If not, the policy
  needs a per-row "which message" choice (tool change).
- Every DD row's sheet MODIFYs moved dates (exports from different days);
  dropped per policy, one NOTE per message in the import report.
- A full run is now 401 MQ puts; the batched flow makes that two settle
  waits plus per-case pushes and reads, not 401 waits.

## Status as of 2026-09-07 - first full matrix run (run-20260907-033255): 86 sent, 8 status pushes failed, all one cause

The owner ran the 87-case matrix through the UI. Every ADD landed, every
PLANNED and OPEN push verified, and 8 of the 48 tender pushes failed with
"reached TENDER_ACCEPTED (320) instead of TENDERED": on the reefer
`LA -> 10275` loads (S09, S11, S15) and the `STL -> 51229` load (S27) the
carrier accepts the tender the moment it is offered. Four of those eight had
`TENDER_ACCEPTED` as their target and had in fact arrived - the harness
failed them because the walk insisted on seeing 310 first. Fixed the same
day: `Set-ShipmentStatus` walks a ladder (see CONTEXT.md, transition map),
arriving early is success with a Note, being carried PAST the target is a
named failure with the remedy, and a load already at its target gets no call
- so a re-push after `-Resume` is safe. Five tests in `tests/13`.

The owner then started a fresh run (run-20260907-035710) with that fix: 86
ADDs OK, 82 pushes OK, exactly the 4 `@TENDERED` auto-accept cases failed,
by name. **Second defect found by that run:** a failed push made the ADD
phase THROW ("4 message(s) failed"), so the UI never set AddDone, wrote no
interim report and never enabled Send MODIFY - 83 good cases stuck behind
the gate. Fixed: push failures are counted apart (`$script:pushFailed`),
reported in the summary, and never throw the ADD phase; the MODIFY phase is
where those cases surface as SKIPPED / failed (text test in `tests/15`). To
finish run-20260907-035710 headless (the UI cannot reopen a run):

```
.\Publish-RunReport.ps1 -RunId run-20260907-035710                          # the interim report the gate would have shown
.\Send-Payloads.ps1 -RunId run-20260907-035710 -MsgTypes MODIFY,MODIFY2 -Resume
.\Verify-Ids.ps1 -Mode PostRun -RunId run-20260907-035710
.\Publish-RunReport.ps1 -RunId run-20260907-035710
```

The four `@TENDERED` cases stay skipped, by name, because TENDERED is not
attainable on those lanes.

**RESOLVED later the same night - "Do not Auto-Accept Tender" is a request
field.** The owner pointed at the TMS tender dialog's Auto-Accept dropdown;
the TransportationManager2 WSDL (fetchable at `<baseUrl>?wsdl` with the API
token - the probe tool's header saying it cannot be fetched was wrong) has
`processTender.AutoAcceptControlEnumVal` with exactly those three choices.
`config.statusApi.tender.autoAcceptControl = AUTOACCEPTCTRL_FALSE` now rides
on every tender. Probed with load id 0 (schema accepted), then proven live:
`run-20260907-autoaccept`, S09 at TENDERED on the reefer `LA -> 10275` lane
(shipment 95000548, load 23358546) held at 310, MODIFY sent, status fell
back to PLANNED like every other TENDERED case. So all 27 rows can run at
all four statuses - no `applicable_statuses` narrowing needed. The 4 skipped
`@TENDERED` cases of run-20260907-035710 cannot be repaired (their loads are
at 320); they simply pass on the next full run.

Also fixed on the way: `-MsgTypes MODIFY,MODIFY2` arrives as ONE string
under `powershell.exe -File` (the runbook launch shape) and was rejected; it
is now split on commas. Owner decision needed: narrow
`applicable_statuses` for S09/S11/S15/S27 (a `statuses` cell in the sheet:
"Planned, Open, Tender Accepted"), or accept 4 permanently-unattainable cases
in every run.

## Status as of 2026-09-06 - the registry is now the owner's 27-row payload sheet

The owner filled `scenarios-template.xlsx` (27 ADD/MODIFY[/MODIFY2] pairs,
all multi-PDCN) and asked for the old six rows to be replaced. Done:

- `tools/Import-ScenarioSheet.ps1` reads the sheet (zip + XML, no Excel, PS
  5.1), diffs each pair against the baseline and each other, tokenises the
  dates, and writes `scenarios.csv`. The shipped CSV IS its output; `tests/16`
  fails on drift. Full matrix generated and `Test-Payload` proven; every one
  of the 197 generated payloads is byte-identical to the sheet's outside the
  shipment-id and date positions.
- `fieldmap.csv` gained `TIME_205` (pull-date HHMMSS), `FLAG_129` and
  `LOAD_SEQ_130` (the bytes the Load Sequence MODIFYs move, semantics
  UNVERIFIED).
- The date rule now allows same-day delivery (real traffic: 11/75 raw
  records). Delivery BEFORE pickup is still a violation.
- **Owner date policy (same day, second round), applied by the tool:** every
  ADD picks up TODAY / delivers TODAY+7; pull-date rows move the two pickup
  dates to TODAY+2 on the MODIFY (times untouched - owner: "change the first
  dates and only that"); date-and-time rows move both pairs +2
  (12:00 / 06:00-06:01); no other row moves a date, so the S07 and Load
  Sequence date moves in the sheet are dropped. No row needs
  `allow_invalid_dates` any more. Origins keep their padding (`LA  `, `JKSV`)
  through the field map; the byte compare against the sheet proves it.
- Scenario ids are renumbered `S01..S27` in sheet order (old ids in
  SCENARIOS.md "History"); tests updated, counts derived from the registry.

Open, for the owner:

- ~~Four rows pushed the pickup past the delivery~~ - RESOLVED by the date
  policy (owner, same day). ~~Origins outside the known-good lists~~ - owner:
  use them, keep the padding. `S07`: owner confirmed it is a commodity test,
  date move ignored. `S26`: owner confirmed - one MODIFY, the desired result
  is a shipment created with NO load id.
- The PDRY rows carry `DATE_197` one day before the pickup in the sheet; the
  policy stamps the pickup date. Not raised by the owner - leave unless TMS
  objects.
- `NUM_111`, `SECOND_NUM`, `STATUS_122`, `TIME_205` and the stamp times are
  copied from the sheet payloads per row. Meaning of `NUM_111`/`SECOND_NUM`
  still unknown; `NUM_111` clearly tracks the leg set (see SCENARIOS.md).
- `scenarios.csv` now carries real PDCN slot strings and per-shipment
  numbers. The CSV is tracked; the sheet and baseline are not. Decide whether
  that is acceptable for the remote.
- Single-PDCN rows and more two-destination rows are coming (owner). The
  tool handles them as long as every changed byte is in a mapped field; the
  first single-PDCN row will show whether the empty-slot shape is the same.

## Status as of 2026-09-03 - ALL FOUR STATUSES VERIFIED LIVE via the UI; batched flow + regression CSV in place; next is payload edits and more test cases

Owner decisions today, applied:

- **No LA-vs-WM comparison.** The deliverable is the WM-side matrix. `BOTH`
  stays in code, unused; the Comparison-reporter nice-to-have below is
  withdrawn.
- **Ignore DELETE for now.** Out of scope until asked for.
- **The load data is in the TMS database, and the owner has its connection**:
  `SUPPORT@64.26.227.46:1521`, **SID** `ABIQATM` (SQL Developer connection
  `ABITEST`). The owner's own working query gave the join:
  `SHPM_T -> LD_LEG_DETL_T (SHPM_ID) -> LD_LEG_T (LD_LEG_ID)`, with
  `CUR_OPTLSTAT_ID` and `CARR_CD` on `LD_LEG_T`. `SHPM_NUM` stores our number
  as `S<8 digits>_1_1`.

What was built (all tested, 251 tests, only the 9 known `.sh`-stub failures):

- `config.json loadDatabase` - the second connection, by SID, with the three
  join queries (`loadIdSql`, `statusSql`, `carrierSql`) and
  `shipmentKeyFormat = S{SHIPMENT_ID}_1_1`. Password via Credential Manager
  `TMS_LOAD_DB` / `TMS_LOAD_DB_PASSWORD`, never in the file.
- `java/DbQuery.java` - read-only value reader (DbCheck only did
  FOUND/MISSING). SELECT-only guard + read-only connection; TAB protocol with
  an `END` marker so torn output is refused. **Source-launched** under SQL
  Developer's Java 17 because the AVD has no javac - measured working against
  ORAT at ~3 s a call.
- `lib/Harness.Common.ps1`: `Get-LoadDbSettings`, `Get-LoadDbPassword`,
  `Invoke-DbQuery`, `ConvertFrom-DbQueryOutput`, `ConvertTo-LoadDbShipmentKey`.
  `lib/StatusApi.Common.ps1`: `New-LoadDbReaders` builds the
  LoadId/Status/Carrier readers; `Wait-ShipmentStatus` now turns a reader
  exception into a failed verification instead of aborting the run.
- `Set-ShipmentStatus.ps1` and `Send-Payloads.ps1` build the readers once, up
  front (`-LoadDbPassword` for a one-off). Nothing needs passing by hand any
  more; `-SystemLoadId` / `-CarrierCode` / `-SystemLoadIdCsv` remain as
  overrides that win.
- `tools/Probe-LoadDb.ps1` - the rehearsal: identity, table/column
  visibility, sample `SHPM_NUM` values, resolve a given shipment exactly as
  the harness would (with a LIKE fallback that shows the real stored form),
  status distribution vs the map, PLANNED-with-carrier candidates.
- `tests/15-LoadDb.Tests.ps1` (21 tests), `tests/09` lints the new source.

Verified live today, in order:

- TCP to `64.26.227.46:1521` succeeds; a bad-password connect returns
  `ORA-01017`, so the SID resolves and the driver, JRE and URL form are right.
- The owner stored the `SUPPORT` password (`TMS_LOAD_DB`) and
  **`tools\Probe-LoadDb.ps1 -ShipmentNumber 45675641` ran clean**: connected
  as `SUPPORT` to `ABIQATM`; `SHPM_T` (242 cols), `LD_LEG_DETL_T`, `LD_LEG_T`
  (350 cols) and `CARR_T` all visible under owner `FMX_ABI_P1`, with every
  column the queries use present and typed as expected (`LD_LEG_ID` and
  `CUR_OPTLSTAT_ID` NUMBER, `SHPM_NUM` VARCHAR2(140), `CARR_CD` VARCHAR2(64)).
- **The key format was wrong by one character and is fixed**: `SHPM_NUM` is
  `S<8 digits>_1_1` with NO underscore after the S (`S45675641_1_1`). Multi-leg
  shipments carry `_1_2`, `_1_3`, `_1_4` as separate rows, so matching `_1_1`
  exactly is deterministic.
- Shipment 45675641 resolves through the configured queries exactly as the
  harness runs them: load `23357497`, status `305 PLANNED`, carrier `WENL`.
- The live `CUR_OPTLSTAT_ID` distribution (1.18M loads) contains only ids in
  the confirmed map - nothing UNMAPPED.
- MQ `stlsg182:1414` reachable; PCS `ORAT` credential and DbCheck in place;
  status API token present; TS1 endpoint answers HTTP 200.
- **First UI attempt (run-20260903-152149, S03_ORIGIN_CHANGE@TENDERED,
  shipment 10053119): the ADD landed - it is at 305 PLANNED in TMS - but the
  push failed on a scoping bug** ("ConvertTo-LoadDbShipmentKey is not
  recognized"): the readers were closures, invisible to a library dot-sourced
  into a script scope, which is how the UI launches Send-Payloads. Fixed
  (registry + unbound scriptblocks, see CONTEXT.md), reproduced by a new
  isolated-runspace test, and re-verified against the live database in the
  UI's launch shape. That shipment's MODIFY was correctly skipped; leave it.
- Added since the probe: `Get-SystemLoadId` now POLLS for the load to appear
  (up to `statusApi.verify.timeoutSeconds`) because the ADD reaches TMS
  asynchronously; a single read right after the ADD would call slow ADDs
  failures. Suite: 242 passed, the 9 known `.sh`-stub failures only.

### Live results 2026-09-03 (afternoon) - three findings from the UI runs

The owner ran single tests through the UI. Outcome per status:

| Status | Push | MODIFY | Status AFTER the MODIFY |
|---|---|---|---|
| TENDERED | worked (310 verified in TMS) | sent | **fell back to PLANNED** |
| TENDER_ACCEPTED | worked (320 verified) | sent | **fell back to TENDERED** |
| OPEN | **failed**: `Operation name ProcessLoadReturnToOpen is not defined` | skipped | - |

What changed as a result, all tested (249 tests, the 9 known stub failures):

- **OPEN: the brief's operation name was wrong**, and that - not the plan
  id - was the earlier 500. `tools/Probe-StatusApiOperation.ps1` tries
  candidate names against TS1 with load id 0 (the service rejects a bad NAME
  before it looks at the load, so nothing real is touched). Result: only
  `processLoadReturnToOpen` (lower-case p) and `processTenderCancel` are
  defined. The element and OperationName are now configurable
  (`statusApi.operations.returnToOpen`) and set to the accepted spelling.
  Both defined names answered **HTTP 200, no fault, for load id 0** - a 2xx
  from this service proves nothing, which the DB-poll design already assumed.
  **OPEN VERIFIED the same evening: a real load reached 300 through the UI.**
- **The status moving after the MODIFY is now recorded per case.** After a
  case's last message the runner watches `CUR_OPTLSTAT_ID` for up to
  `statusApi.verify.afterModifyObserveSeconds` (120 s), stopping the moment it
  leaves the pushed status, and writes `status-after-modify.csv`. The report
  gains a **`Status After MODIFY`** column (green held / amber changed after
  Ns / amber unverified) and a Summary count. It is an observation and never
  changes PASS/FAIL. Note the MODIFY phase now takes up to 2 more minutes per
  case.
- ~~QUESTION FOR THE OWNER: is the fall-back expected?~~ **Owner's answer
  (2026-09-03 evening): ignore it for now - probably a payload issue.** To be
  revisited after the payloads are edited and the test cases expanded, both
  later-stage work. The `Status After MODIFY` column stays informational. If a
  required post-MODIFY status is ever wanted per case, it becomes a scenario
  column and a verdict - not before.

### Flow rebuilt for speed (owner spec, 2026-09-03 evening)

- **Batched sends.** ADD phase: all ADDs back to back, ONE settle wait (60 s
  after one ADD, 120 s after several - `timing.addSettleSeconds` /
  `batchSettleSeconds`; both 120 s since 2026-09-14 evening), then per case:
  status after ADD read, push, verify.
  MODIFY phase: all MODIFYs back to back, one settle wait, one status read per
  case. Per-message waits (`DelayAfterSeconds`, `delay_seconds`) are recorded
  but no longer honoured. The 120 s per-case post-MODIFY watch is replaced by
  the single batch read.
- **Regression CSV** under `results/` named `<yyyyMMdd-HHmmss>.csv`: TestCase,
  TestName, ShipmentId, LoadId, StatusAfterAdd, StatusChange,
  StatusAfterChange, StatusAfterModify, **PassFail (owner's, never
  overwritten)**, Notes. Created after the ADD phase, updated in place after
  the MODIFY phase (`Update-RegressionCsv`, path remembered in
  `out/<RunId>/regression-csv.path`). See CONTEXT.md.
- Tests: `New-TestConfig` now blanks `loadDatabase.host` and zeroes the settle
  waits, so no test can prompt for the SUPPORT password or sleep for minutes.

### Two fixes from the first full 24-case run (2026-09-03, run-20260903-194405)

The run itself was clean: 24 ADDs, 24 pushes verified (6 x PLANNED, OPEN,
TENDERED, TENDER_ACCEPTED), 24 MODIFYs. Two harness faults showed in its
artifacts:

- **Load id blank on every PLANNED case.** PLANNED makes no API call, and
  `Set-ShipmentStatus` only resolved the load id on the way to a call. It now
  resolves it (with the same appear-poll) before verifying 305, so the
  regression CSV carries it and a load that never appears fails the case as
  "the ADD did not process". Test added.
- **DB verification reported 18 of 24 cases FAIL although all 24 worked.**
  `Verify-Ids -Mode PostRun` was asking the PCS log, and the PCS log does not
  see WM-route messages at all: the 18 were MISSING, and the 6 FOUND were
  `ITM -> SSM` replies written at the tender-accept (checked row by row).
  PostRun now checks TMS (`SHPM_T`, every ADDed id must be present) and the
  PCS rows are informational. Re-run on that run: all 24 present in TMS.
- Observation for the owner, unchanged: after the MODIFY, `S03@TENDERED` went
  back to PLANNED, `S03@TENDER_ACCEPTED` to PLANNED, `S04@TENDER_ACCEPTED` to
  TENDERED; the other 21 held. Same two scenarios (origin change, destination
  change) as before - so it is content-specific, not a date problem.

### Shipment ids are now CHECKED before every ADD send, in both databases (owner asked, 2026-09-03)

Answer to "are you checking the shipment id does not exist": until today,
only if someone ran `Verify-Ids -Mode PreFlight` by hand - the UI's ADD phase
never did, and only PCS was consulted. Now:

- **PreFlight checks TMS too**: `SHPM_T.SHPM_NUM = S<id>_1_1` must be absent
  for every id (one IN-list query per 900 ids, `Get-LoadDbShipmentPresence`).
  A check that cannot run is a failure, not a pass.
- **The UI runs PreFlight in its ADD phase** and stops before the queue if it
  fails ("start a new run to get fresh ids").
- **Guardrail 13: `Send-Payloads` refuses a real ADD send** without
  `verify-preflight-results.csv` covering every ADD id with `Ok`.
  `-SkipIdCheck` is the deliberate override; the UI never uses it.
- Not done: `New-ShipmentIds` (the pool screen) still asks only PCS. Since
  PreFlight now catches a TMS collision before the send, that is a
  convenience gap, not a safety one.

### The record's dates are YYYYMMDD after all - the Logic App settled it (2026-09-03, evening)

`prompt.md` stated the stamps are year-DAY-month, and for one afternoon the
harness wrote them that way. The first regression with it failed in the Logic
App: `In function 'addHours', the value provided for date time string
'2026-14-09T06:00:00' was not valid` (action `MaxDlvryTSP`) - it had read our
`20261409` as month 14. So the system under test parses `YYYYMMDD`, every
successful live run today used `YYYYMMDD`, and the one sample with a day above
12 (`20260520`) is only valid as `YYYYMMDD`. The format is flipped back.
**The ADDs sent that afternoon carried past dates (`20260309` = 9 March) -
treat those shipments as junk.** If the legacy side is ever PROVEN to be
day-month, the Logic App error is a defect to raise and
`config.record.dateFormat` flips again - not before.

What stays from that work, because it is right regardless of the ordering:

- One format string, `config.json record.dateFormat` (now `yyyyMMdd`), read
  into the library by `Import-HarnessConfig`; `ConvertTo-HarnessDate` /
  `ConvertFrom-HarnessDate` are the only way dates are written or parsed;
  `{{TODAY+n}}` does `[datetime]` arithmetic then formats. Quick-Test and
  Show-Record carry the same literal. `tests/01` pins the format and proves
  `25 Dec 2026 + 9` rolls the year to `20270103`.
- **The two scenarios from prompt.md are rows** in `scenarios.csv`:
  `S05_DATE_CHANGE` (scenario 1: ADD pickup today / delivery today+9 at the
  record's times; MODIFY moves both pairs, dates AND times) and new
  `S07_PULL_DATE_CHANGE` (scenario 2: MODIFY moves only the pickup pair, the
  delivery stamps stay byte-identical). Every other row now picks up TODAY and
  delivers TODAY+9 (owner). Time defaults to what is in the record; a row
  sets `*_TIME_*` to change it. **6 scenarios x 4 statuses = 24 cases.**
- `tools/Show-RecordDiff.ps1` prints every changed position of a run's
  payloads against the baseline side by side (offset, before, after, field),
  the "diff the changed positions" the owner asked for.
- Sample `MULTI_Comm` (`20260520`) cannot be YYYYDDMM (month 20) - it was a
  badly built payload; ignore it as a reference.

### Payload dates, corrected and ruled (owner, 2026-09-03 evening)

- **PAYLOAD DEFECT FOUND AND FIXED: the field map had the four date/time
  stamps in the wrong order.** They run pickup-earliest, pickup-latest,
  delivery-earliest, delivery-latest (offsets 49/63/77/91); the map had 63
  and 77 the other way round, so every payload generated to date carried the
  DELIVERY date in the pickup-latest slot and the PICKUP date in the
  delivery-earliest slot. Confirmed against all 15 samples (49 and 63 share a
  time, 77 and 91 share another). Fixed in `fieldmap.csv`; the scenario rows
  did not need changing because they name the fields, not the offsets. This
  is a strong candidate for the "payload issue" behind the post-MODIFY
  fall-back - every earlier run sent a pickup window that ENDED two days
  after it started and a delivery window that started before the pickup ended.
- **The HHMMSS of each stamp is now its own field** (`PICKUP_TIME_1/2`,
  `DELIVERY_TIME_1/2`), settable from a scenario row and validated as a time.
- **`DATE_197` always equals the pickup date** (`record.derivedFields`),
  on ADD and MODIFY, unless a row sets it explicitly. This replaces the
  earlier `{{TODAY}}` ADD-only default: with pickup = today it gives today (and
  tomorrow, tomorrow); the MODIFY matches its ADD unless the scenario moves
  the pickup. NOTE: the shipped rows still pick up at TODAY+7, so until they
  are changed DATE_197 reads TODAY+7 - the owner's new scenarios pick up today.
- **Today is now an allowed date** (rule is "not in the past", was "in the
  future") because the owner's scenarios pick up today.
- **STILL NEEDED FROM THE OWNER: the two new scenario definitions.** The
  message describing them was cut off after "SCENARIO 1 - Pickup/Delivery
  date and time change: both pickup datetimes set to today...". Needed per
  scenario: the four stamps for the ADD (date + HHMMSS each) and for the
  MODIFY, and whether DATE_197 follows the pickup (default) or is set
  explicitly. Each becomes one `scenarios.csv` row using the eight
  date/time field names - no code.

### Registry trimmed to 5 scenarios (owner, 2026-09-03 evening)

`S01_BASELINE`, `S07_NEVER_ADDED` and `S08_DOUBLE_MODIFY` are deleted from
`scenarios.csv`. Remaining: S02 non-alc flip, S03 origin, S04 destination,
S05 dates, S06 units - **5 x 4 statuses = 20 test cases, 40 messages** a run.
The never-added and double-MODIFY generator SHAPES are still supported and now
proven from `tests/fixtures/scenarios-shapes.csv` instead of the live registry,
so the registry can be edited without losing coverage. `tests/02` reads the
scenario count from the file rather than hard-coding 8. The open question
about `S07_NEVER_ADDED`'s `expected_status` is moot.

### Where things stand at the end of 2026-09-03

**Every status transition works end to end.** PLANNED, TENDERED,
TENDER_ACCEPTED and OPEN have each been driven on a shipment the harness
created, through the UI, and verified in the TMS load database. The batched
flow and the regression CSV are in place. Nothing in the harness is blocked.

Owner's direction for what comes next, in this order (all later-stage work,
none of it started):

1. **Edit the payloads** - the owner suspects the post-MODIFY status fall-back
   is a payload issue and wants to change what the MODIFYs carry. Reminder for
   whoever does it: a scenario is a `scenarios.csv` row (fields / add_fields /
   modify_fields), the field map is `fieldmap.csv`, and `Test-Payload.ps1`
   must still prove every byte outside the intended fields is untouched.
2. **Increase the test cases** - more `scenarios.csv` rows; the matrix
   (scenarios x statuses) grows with them. Remember 5 scenarios x 4 statuses
   already means 20 shipments a run, 40 MQ puts and ~2 x 120 s settles.
3. **Then** decide whether a particular post-MODIFY status should be REQUIRED
   per case (verdict), or stay an observation.

### Done today, for the record

0. ~~Run one case at OPEN~~ **DONE** - verified at 300 with
   `processLoadReturnToOpen`.
1. ~~Send the staged first real run~~ **DONE via the UI** (S03 and S04 cases,
   TENDERED and TENDER_ACCEPTED both verified). `run-live-01` is still
   there unsent (30 s gap baked in) - delete or ignore it. It was: `S01_BASELINE@TENDERED`, shipment
   `10085485`, ADD + MODIFY, dry run clean. It has NOT been sent - the send
   was held back for explicit authorisation because it changes real shipment
   state on TS1. To send it:

   ```
   .\Send-Payloads.ps1 -RunId run-live-01
   .\Verify-Ids.ps1 -Mode PostRun -RunId run-live-01
   .\Publish-RunReport.ps1 -RunId run-live-01
   .\tools\Probe-LoadDb.ps1 -ShipmentNumber 10085485     # should now show 310 TENDERED
   ```

   Expected sequence: ADD to `PCS.WM.I2.PAYLOAD`, the ADD-to-MODIFY gap,
   load-id poll until `S10085485_1_1` appears in `SHPM_T`, `processTender`,
   poll until `310`, then the MODIFY. `status-results.csv` records the
   outcome verbatim. NOTE: `run-live-01` was generated with the old 30 s gap
   baked into its manifest; the owner asked for **2 minutes** (2026-09-03),
   so `timing.addToModifyDelaySeconds` is now 120 and any NEW run picks that
   up. Regenerate rather than reuse `run-live-01` if the gap matters.

   **Or use the UI** (`ui\Start-Harness.cmd`): Single test, tick
   `S01_BASELINE`, status `TENDERED`, Send ADD. The status push happens in
   the ADD phase (after the gap), the log streams it, and Send MODIFY unlocks
   after the "I have verified" tick. Fixed today so the two-phase flow is
   safe: the MODIFY phase re-reads `status-results.csv` and SKIPS any case
   whose push failed in the ADD phase (previously it only knew about pushes
   made in its own process, so the UI would have sent those MODIFYs).
2. ~~A second case at `OPEN`~~ **DONE** - see above.
3. ~~The UI end to end~~ **DONE** - every live run today went through the UI.
   The full 32-case matrix has not been run as one batch yet; the owner wants
   the payloads edited and the cases expanded first.

Still open from before, unchanged: `expected_status` semantics and
`S07_NEVER_ADDED`'s expectation; whether every scenario is meaningful at all
four statuses; `STATUS_TEXT_226`; `SECOND_NUM` / `DATE_197` / non-139 PDCN
slots; the id watermark near the top of its band.

## Status as of 2026-08-28 (later) - schema answers applied, matrix model

Confirmed facts landed and are no longer treated as hints:

- `LD_LEG_ID` **is** `SystemLoadID`; `CUR_OPTLSTAT_ID` is the status column.
- The full 13-value `CUR_OPTLSTAT_ID` map is in `config.json
  statusApi.statusIdMap` - all of it, not just the four settable ones,
  because a poll has to be able to NAME whatever it finds. A load in a
  non-settable status is reported by name and fails the case; it is never
  "corrected". `315 TENDER_REJECTED` reads as a tender rejection rather than
  a generic timeout, which is the case that would otherwise waste a whole
  verify window saying nothing useful.
- `SystemPlanID` is the constant **9999**, in config as a named constant. The
  envelope builder now REFUSES to fall back to the load id, since that is
  almost certainly what the earlier `ProcessLoadReturnToOpen` 500 was. OPEN
  is therefore probably-correct-now but stays formally UNVERIFIED until a
  real call succeeds.
- **The WENL carrier default is gone** from config, code and tests.
  `processTenderAccept` resolves the carrier from the load's own row at call
  time and FAILS if it cannot - no fallback, because accepting against the
  wrong carrier is worse than not accepting. `TenderAcceptedBy` keeps its
  default; it is an audit string, not a business key.

Scenario model reworked to the matrix (owner-approved 2026-08-28):

- `required_status` -> `applicable_statuses` (`;` list, blank = all four
  settable). Every scenario runs against every applicable status; each
  scenario x status pair is its own test case with its own shipment id.
- Test case id is `scenario_id@STATUS` (owner's choice), e.g.
  `S03_ORIGIN_CHANGE@TENDERED`. No second numeric id was introduced.
- `Generate-Payloads -Statuses` narrows a run; it is also how the UI's
  single-test mode pins one scenario at one status. `-RequiredStatusOverride`
  is gone, replaced by it.
- Manifest gained `TestCaseId` and `Status`; Results gained both plus a
  Status column; Summary gained the per-status pass/fail breakdown.
- PLANNED still makes no API call, but IS verified at 305 - "no call needed"
  is not "assume it worked".
- A full run is now 8 scenarios x 4 statuses x 1 queue = **32 test cases, 68
  messages** (was 34 messages).

**WM ONLY (owner instruction 2026-08-28).** Every scenario is `queue=WM`;
`BOTH` stays supported in code with its own test fixture but is unused.
Consequence worth being explicit about: **the LA-vs-WM comparison that
CONTEXT.md calls "the actual deliverable" cannot happen from a WM-only run.**
The report omits the Comparison sheet entirely for single-sided runs rather
than shipping blank LA columns. If the comparison is still wanted, the queue
column has to go back to `BOTH`.

### STILL BLOCKED - and the blocker is now precisely one thing

The column names are confirmed; the readable OBJECT is not. Three questions
remain:

  a) which table or view exposes `LD_LEG_ID` and `CUR_OPTLSTAT_ID`
  b) the join from the 8-digit shipment number (`COMM_DTL.MSG_ID` = `'0'` +
     the 8 digits) to `LD_LEG_ID`
  c) the exact carrier column on that same object

**`tools/Probe-Schema.ps1` answers all three in one command** - read-only,
no new tooling, no compiler, no write access. It reuses the installed
`DbCheck.class` as an existence oracle (`SELECT <col> FROM <table> WHERE
<col> IN (...)` with both table and column as free text, pointed at
`ALL_TAB_COLUMNS`) and recovers an object name one character at a time,
whole alphabet per query. `sql/explore-loadid.sql` remains the manual
equivalent for anyone who prefers SQL Developer.

**RUN AGAINST THE LIVE DATABASE 2026-08-28. The answer is: `PCS_RO` cannot
see any of it, and no query will fix that.**

The credential was supplied and the probe connected successfully. The result:

```
(a) which key columns can this account see?
  missing LD_LEG_ID          missing CUR_OPTLSTAT_ID
  missing CARR_CD            missing SHPM_ID
  FOUND   MSG_ID             missing SCAC
  missing CARRIER_CODE       missing CARR_ID
  missing MRGE_CSLD_SEQ_NUM  missing SYSTEM_PLAN_ID
```

A wider sweep of 25 candidate names - every plausible variant of
`LD_LEG_ID` / `LOAD_ID` / `SYSTEM_LOAD_ID`, `CUR_OPTLSTAT_ID` /
`OPTLSTAT_ID` / `STATUS_ID`, `SHPM_ID` / `SHIPMENT_ID`, `CARR_CD` /
`CARRIER_CD` / `SCAC` - returned **nothing at all**. The only match anywhere
was `MSG_ID`, the `COMM_DTL` column already in use.

Confirmed readable: `COMM_DTL`, `COMM_DTL_ERR`, `COMM_DTL_MSG`,
`COMM_DTL_MSG_TYP`, `COMM_HLTH_CHK`, `COMM_SEMAPHORE`, `COMM_STAT`,
`TMS_COMM_DTL_ERR` (8 of the 9 - `COMM_DTL_HIST` is NOT visible). Over 40
objects are visible in total, the rest being system views.

**So questions (a), (b) and (c) are not answerable by anyone using this
account.** `sql/explore-loadid.sql` and `tools/Probe-Schema.ps1` are both
ready to run the moment a suitable account exists.

### SETTLED 2026-08-28: ORAT is the wrong database. Full stop.

The owner ran the diagnostics by hand. Connection identity came back:

```
CONNECTED_AS  DB_NAME  SERVICE_NAME  SERVER_HOST  IS_DBA
PCS_RO        ORAT     SYS$USERS     azrts212     FALSE
```

So every query so far - mine and theirs - has run as `PCS_RO` against ORAT,
the PCS integration database. The empty Q1 reproduces what I had already
proven rather than adding anything. (`ISDBA=FALSE` also means
`DBA_TAB_COLUMNS` was never an option.)

The load-shaped object search returned **36 rows, every one of them Oracle's
own internals**: `OLAPSYS.ALL$AW_LOAD_*` analytic-workspace views,
`SYS.LOADER_*` SQL*Loader dictionary views, and `PUBLIC./<hash>_XLOAD`
synonyms for internal Java classes. Not a single application object.

Together with the probe results above - `LD%`, `SHPM%`, `%SHIPMENT%`,
`%TENDER%` all zero, `PCS_RO` owning exactly 9 objects, exactly one
non-internal owner in the database - this is conclusive. **ORAT does not
contain the TMS load tables, and no grant on it will ever produce them.**

### What is actually needed now (two separate things)

1. **Connection details for the TMS database** - host, port, service name and
   a read-only account for the Oracle instance behind
   `abus-tms-mulews-ts1.jdadelivers.com` (Blue Yonder / JDA TMS, TS1). That
   is a different system from PCS. Without it there is no load-id lookup, no
   carrier lookup and **no status verification of any kind** - every status
   push will report UNVERIFIED even when the API call succeeds.
2. ~~**The status API Basic auth token.**~~ **RESOLVED 2026-08-31.** The
   owner supplied the token (from the working Postman call); it is stored as
   the Credential Manager generic credential `TMS_STATUS_API` and
   `Test-StatusApiTokenAvailable` returns true. Real TS1 calls are now
   possible - but verification still reports UNVERIFIED until (1) is solved,
   and a status push changes real shipment state, so a human still says go.

### A possible way round the database - worth asking about

The endpoint is an **Apache Axis** service (a plain GET returns the standard
"Hi there, this is an AXIS service!" page, HTTP 200, no auth). If
`TransportationManager2` exposes a query/get operation - something that
returns a load given a shipment reference - then `SystemLoadID`, the current
status and the carrier could all come from the API itself and the TMS
database would not be needed at all.

I could not enumerate its operations: `?wsdl` times out even at 240s (Axis
generates WSDL dynamically and this is a large service). Someone with the
TMS WSDL, its documentation, or the Postman collection that produced the
original `processTenderAccept` call would know in minutes whether such an
operation exists. **This is the cheapest thing left to check** - it could
unblock everything without any database access.

### ...and it is probably not a grant. It is probably the WRONG DATABASE.

The owner ran Q1 by hand on 2026-08-28 and it also came back **empty**.
Further probing of ORAT as `PCS_RO` the same day:

| Object name pattern | Objects visible |
|---|---|
| `LD%` | 0 |
| `SHPM%` | 0 |
| `%SHIPMENT%` | 0 |
| `%TENDER%` / `%TNDR%` | 0 |
| `%LOAD%` (excluding Oracle internals) | 1 |

and, more tellingly:

- `PCS_RO` **owns 9 objects** - the COMM_* synonyms, exactly the nine from
  the 2026-08-06 note.
- There is **exactly one non-internal owner** visible in the entire
  database. Everything else is Oracle's own dictionary and system views.

That is not the shape of a TMS database with a missing grant. It is the
shape of a database that simply **does not contain the load tables**.

**Leading hypothesis: ORAT is the PCS integration database, and the load
data lives in the TMS database** - the system behind
`abus-tms-mulews-ts1.jdadelivers.com` (Blue Yonder / JDA TMS), which is
almost certainly a separate Oracle instance with its own host, service and
credentials. `config.json database` points only at PCS. If that is right,
no grant on ORAT will ever help and what is actually needed is **connection
details for the TMS database**.

`sql/explore-loadid.sql` Q1-DIAG (D1-D5) distinguishes the three
possibilities - wrong database, missing grant, different column names. D1 is
the one that matters: it reports which database and which account a query
actually ran against, which decides whether anything else is worth trying.

Nothing was guessed and nothing was sent to TS1. `Get-SystemLoadId` throws
naming the grant, verification returns UNVERIFIED, the carrier lookup fails
rather than defaulting, and `-SystemLoadId` / `-CarrierCode` remain the
manual interim path - which now looks like the LONG-TERM path, not a
stopgap, unless the grant changes.

### Carrier is stable across the walk - so it is read before the tender

Owner, 2026-08-28: a load carries the same carrier at TENDER_ACCEPTED as at
TENDERED, and the same one it had at PLANNED. The carrier is never assigned
by this harness.

That turned into a correctness fix, not just an optimisation.
`Set-ShipmentStatus` now resolves the carrier **once, before the first call**
on any walk ending in an accept. Reading it at accept time (the previous
behaviour) meant a load with no carrier would be tendered successfully and
only then fail, leaving it **stranded in TENDERED** with no way to accept and
no way back. Held back before the tender, nothing is sent and the load stays
where it was. A tender-only walk never reads the carrier at all.

## Status as of 2026-08-28 - WinForms UI (Phase 4)

- `ui\Start-Harness.ps1` + `ui\Start-Harness.cmd` (STA launcher). One form,
  no tabs, ~650x550. Verified to launch and render on this machine, and to
  close cleanly. `-ExecutionPolicy Bypass` was NOT blocked here; if it is on
  another machine, say so rather than working around it.
- Thin shell, no business logic - enforced by a test that fails if the form
  starts calling `Set-RecordField`, `Send-MqPayload`, `Reserve-ShipmentIds`,
  `New-StatusApiEnvelope` or `Invoke-DbCheckJava` directly.
- Two runner capabilities were added rather than reimplemented in the form,
  so both work headless: `Generate-Payloads -Only` / `-RequiredStatusOverride`
  and `Send-Payloads -MsgTypes` / `-CancelFlag`. `-Only` filters before id
  allocation so an unselected scenario burns no shipment numbers.
- Streaming the harness scripts' output into the log pane needed NO change to
  any of them: `Write-Host` goes to the information stream, so `6>&1` in the
  runspace pushes it straight onto the queue.
- A background runspace does the work; a 250ms `System.Windows.Forms.Timer`
  on the UI thread drains a synchronized queue. No control is touched from
  the runspace. Abort sets `Cancelled`, checked between messages. Closing
  mid-run prompts, then waits for a clean stop instead of tearing the
  runspace down.
- Progress is read from `runlog.csv` on the timer tick rather than pushed
  from the runspace - the runner is synchronous, so it could not report
  progress mid-script without changing it.
- NOT exercised end to end: a real run needs MQ and (for a status push) the
  TS1 endpoint plus a load id, so the ADD -> gate -> MODIFY flow has only been
  proven headless with `-DryRun` and mocks. Someone should do one real
  single-test run before trusting it with 100 cases.

## Status as of 2026-08-28 - operational status API (Phase 3)

- `lib/StatusApi.Common.ps1` is the whole client: transition map, the three
  SOAP operations, fault handling, retry policy, DB verification and the
  `Set-ShipmentStatus` orchestrator. `Set-ShipmentStatus.ps1` is a thin CLI
  over it (`-WhatIfEnvelope` prints the exact request bodies and sends
  nothing). `Send-Payloads.ps1` calls it between ADD and MODIFY when a
  scenario sets `required_status`. `tests/13-StatusApi.Tests.ps1` covers all
  of it with a mocked HTTP layer and a mocked DB - no network, no database.
- **BLOCKED, and this is the headline.** The brief's Phase 3 schema hints
  (`SHPM_T`, `LD_LEG_T`, `LD_LEG_DETL_T`) name exactly the tables that were
  already proven not to exist for `PCS_RO` on 2026-08-06. The
  `SystemLoadID` lookup and the `CUR_OPTLSTAT_ID` verification poll both
  depend on them, so **neither can run through the current grant**. Nothing
  was guessed: `Get-SystemLoadId` throws with that as the stated reason,
  verification without a reader returns `UNVERIFIED` rather than a silent
  pass, and `statusApi.statusIdMap` ships empty.
- I could not run the exploratory queries myself (no route to the database
  from this session), so `sql/explore-loadid.sql` holds them, read-only and
  annotated, for someone with TMS visibility. It answers three things:
  (1) the join from the 8-digit shipment number to `LD_LEG_ID`, (2) whether
  `SystemPlanID` is its own identifier, (3) the `CUR_OPTLSTAT_ID` -> status
  name mapping. **Until those come back, drive a status with an explicit
  `-SystemLoadId`** (or `Send-Payloads -SystemLoadIdCsv`).
- `PLANNED -> OPEN` stays marked UNVERIFIED in config and in the CLI's own
  output. `processTenderAccept` is the confirmed one (200 OK against TS1).
- Nothing was ever sent to TS1 from this session - a status transition
  changes real shipment state, so it needs a human to say go.

## Bug fixed 2026-08-28 - every entry point was broken under `-File`

`$PSScriptRoot` (and `$PSCommandPath`, and `$MyInvocation.MyCommand.Path`)
are ALL empty while parameters are bound under `powershell.exe -File` on
PS 5.1, so a default of `(Join-Path $PSScriptRoot 'config.json')` failed with
"Cannot bind argument to parameter 'Path' because it is an empty string".
RUNBOOK-AVD.md line 25 documents `-File` as the execution-policy escape
hatch, so this broke the harness on its own target machine - 17 scripts,
including `Quick-Test.ps1` and `Generate-Payloads.ps1`. Path defaults now sit
in the script body. A static test in `tests/01-Lib.Tests.ps1` fails the build
if any param block reintroduces it - it caught three scripts the first sweep
missed, which is why it is a test and not a note.

## Status as of 2026-08-28 - scenario registry loader (Phase 1)

- `Import-HarnessScenarios` in `lib/Harness.Common.ps1` is now the one
  scenario loader. It validates EVERY row up front and names the CSV row and
  line - duplicate ids, `enabled`, `queue`, `required_status`,
  `action_sequence`, `modify_ship_id`, `delay_seconds`,
  `allow_invalid_dates`, `expected_status`, plus every field name in every
  mutation column and the width of its resolved value. Unknown fields and
  over-wide values used to surface part-way through generation with ids
  already burned; they now fail before the first id is allocated.
- Token values are measured AFTER resolution: `PICKUP_DATE_1={{TODAY+7}}` is
  11 raw characters against an 8-wide field, so a naive width check would
  reject every date scenario in the registry.
- `scenarios.csv` gained three columns: `enabled`, `required_status`,
  `action_sequence`. All are optional and blank-default to the old
  behaviour. `required_status` is blank on all 8 shipped rows on purpose -
  see the open question below. `RequiredStatus` and `ActionSequence` now
  reach the manifest.
- **Quick-Test.ps1 gained `-StateDir`**, closing the "test suite mutates the
  REAL `state/next_id.txt`" item below. `tests/08` now allocates from a
  sandbox under `TestTmp`, so a suite run no longer burns ids off the live
  watermark. Before this, running the suite twice in a day failed the
  legacy-absorb test because the first run had pushed the watermark past
  95000123. A new test pins the reason the default still points at the real
  `state/`: Quick-Test and the batch harness must share one watermark.
- Deviation from the Phase 1 brief, deliberate: the brief says "pad or
  truncate every written value to the declared width". This harness
  **throws** on an over-wide value instead (CONTEXT.md guardrail 2). Silently
  truncating a field is exactly the class of defect the whole project exists
  to avoid - it produces a record that still parses and still sends but means
  something different. Padding short values is unchanged.

## Status as of 2026-08-28 - .xlsx run reports

- `Publish-RunReport.ps1` + `lib/Xlsx.Common.ps1`: one timestamped .xlsx per
  run under `reports/` (config `reporting.dir`; folder gitignored). Raw
  OpenXML through `System.IO.Compression` - no Excel, no modules. Excel COM
  was probed (works, Office 16.0) but rejected: untestable on the Mac and
  EXCEL.EXE lingers ~10s after Quit() (orphan risk). Output verified to open
  in real Excel via a one-off COM check, zero orphans. See CONTEXT.md
  "Run reports".
- Crash-safe collection: JSON-lines journal `out/<RunId>/report-journal.jsonl`
  appended per case; `-FromJournal` rebuilds the workbook from the journal
  alone (the case-90 recovery path). Torn trailing lines skip with a warning.
- New tests in `tests/12-Report.Tests.ps1` (structural zip/XML checks only,
  so they pass on the Mac): writer parts, escaping + space preservation,
  numeric cells, sheet-name sanitising, the PS comma-trap regression,
  publish/rebuild/truncated-journal/no-manifest paths.
- **The full report spec arrived 2026-08-28 and the workbook now matches it.**
  (It had been truncated in transit twice, so the earlier sheet layout was my
  design under a "choose whatever is optimal" delegation.) Added since:
  - a `Summary` sheet carrying the ENVIRONMENT - queue manager, host(port),
    channel, queues, database target - plus pass/fail/not-run tallies. The
    environment is written into the journal at collection time, not read from
    config at build time, so `-FromJournal` months later still names the queue
    manager the run actually went to.
  - a `Results` sheet at the spec's granularity: one row per TEST CASE
    (scenario x queue side), not per message, with required vs reached
    operational status and per-step ADD/MODIFY/MODIFY2 outcomes.
  - an `Errors` sheet: failed items only, full verbatim text.
  - autofilter and pass/fail colour-coding, via named styles.
  The old `Run` sheet is renamed `Summary`; `Messages`, `Comparison` and
  `Verification` are unchanged and still carry the per-message detail.
- `status-results.csv` is read if the run produced one (Phase 3) and reaches
  the journal, Summary counts, Results and Errors. A run whose scenarios all
  leave `required_status` blank simply has no such file and Results reports
  "not requested".
- Two OpenXML traps found while adding the colours, both now covered by
  tests: Excel reserves fill indices 0 and 1, so a real fill must start at 2;
  and `autoFilter` must follow `sheetData` in the worksheet part or Excel
  refuses the file. A third, subtler one: a literal CRLF in cell text is
  normalised to LF by every XML parser, so CR is now written as `&#13;` -
  without it a Windows-newline fault body came back altered, which is exactly
  what "never shorten or change error text" is meant to prevent.

## Status as of 2026-08-27 - scenarios.csv columns + round-trip tests

- `scenarios.csv` gained two OPTIONAL columns: `name` (short human label,
  second column) and `expected_status` (last column; blank / `PRESENT` /
  `ABSENT`, validated before any id is burned). Both flow into the manifest
  as `Name` / `ExpectedStatus`; old CSVs and old manifests without them keep
  working (`Get-RowValue` reads absent columns as blank).
- `Verify-Ids.ps1` PostRun honours `ExpectedStatus`: `ABSENT` on an ADDed id
  enforces absence, and either value on a modify-only id upgrades the
  informational check to an enforced one. PreFlight is unchanged.
- **`expected_status` is an existence check, not a `COMM_STAT_CD` check.**
  Checking an actual status code would need `DbCheck.java` to select and
  report a second column - a Java 6 source change compiled off-box (JDK 8,
  `-source/-target 1.6`) and re-embedded via `Install-DbCheck.ps1`. Not done;
  open item below.
- All 8 scenario rows now carry a `name`; `expected_status` is deliberately
  blank everywhere, INCLUDING `S07_NEVER_ADDED`: its modify-only id will
  likely be FOUND in `COMM_DTL` simply because PCS logs every received
  message - FOUND there does not mean a shipment was created. Setting
  `ABSENT` on it would fail the run for the wrong reason. Ask the owner what
  the right expectation is before filling it in.
- New tests: `tests/10-FieldMapLoader.Tests.ps1` (fieldmap/config loader
  validation failures, new-column validation and backward compat) and
  `tests/11-RoundTrip.Tests.ps1` (all 75 raw payloads round-trip
  extract->re-emit byte-for-byte, self-skipping where `payloads/raw/` is
  absent; every scenario round-trips from disk against the baseline with
  shipment numbers and timestamps masked). `tests/05` gained ExpectedStatus
  coverage.

## Status as of 2026-08-06

Transport, Oracle plumbing and the payload baseline are all wired and verified
on the AVD. 15 real payloads arrived as multi-message `.txt` exports
(`Desktop\Payloads`), were split by `tools/Split-Samples.ps1` into `samples/`,
and the baseline now comes from a real MODIFY. The pipeline was rehearsed end
to end on that real baseline against a scratch `-OutRoot`/`-StateDir`: 8
scenarios x BOTH queues -> 34 messages, all 34 PASSED `Test-Payload.ps1`,
`-DryRun` walked the full manifest with 0 failures.

**Nothing blocks a real send.** The Oracle leg is proven end to end:
`.\Verify-Ids.ps1 -Mode PreFlight -Ids 10450003,10450004` returns
"all checks passed" against the live database.

Two things were fixed to get there, both worth knowing about:

1. **The BOM bug.** `[Console]::InputEncoding` is UTF-8 *with BOM*, and .NET
   emits that preamble into a child process's stdin before the payload, so
   `DbCheck` received U+FEFF followed by the password (a 6-character password
   arrived as 7 characters) and Oracle returned ORA-01017 for a correct
   credential. Fixed in `lib/Harness.Common.ps1` and `Quick-Test.ps1`.
2. **The database schema in the handoff notes was wrong.** `SHPM_T` and
   friends do not exist; the real target is `COMM_DTL.MSG_ID`, which stores
   the shipment number with a leading zero. See CONTEXT.md.

Decisions applied by the owner: DELETE stays out of the matrix,
`STATUS_TEXT_226` stays flagged-but-unused, the id watermark was reset, the
Oracle config now points at `COMM_DTL`, and the envelope now carries the
`<?xml ...?>` declaration to match real payloads.

## Wiring tasks (on the AVD)

- [x] **Replace the synthetic baseline.** DONE 2026-08-06. Baseline is now
      a real MODIFY from the `MULTI` export under `samples/`, chosen because
      its origin (`FCL`) and destination (`30500`) are both on the approved
      value lists and all four PDCN legs are populated (so scenarios editing
      `PDCN3_*`/`PDCN4_*` write into real slots rather than blank ones). The
      synthetic file is kept as `templates/record-baseline.txt.bak-*`.
      **No separate ADD baseline is needed** - see the ADD/MODIFY diff item.
      NOTE: the source exports hold SEVERAL messages per file, and
      `Get-PayloadRecord` takes the FIRST `<Data>` match, so
      `Import-Sample.ps1` pointed at a raw export would silently import the
      ADD. Always split first with `tools/Split-Samples.ps1`.
- [x] **Verify the UNVERIFIED rows of `fieldmap.csv`.** DONE 2026-08-06
      against all 15 real samples. Four offsets were wrong and are corrected;
      three are confirmed; one is still open.
      - `NUM_111` 111,**8 -> 6** (117-118 are always spaces)
      - `COMMODITY_CODE` **146 -> 219**, len 1 (`D` for DRY, `R` for REEFER)
      - `SHIP_MODE_2` **134 -> 220**, len 2 (`TT` / `RR`)
      - `COMMODITY_TEXT` **138 -> 223**, len 8 (`DRYDRAFT` proves the length;
        offset 222 is a `-` separator, not part of the field)
      - confirmed as-is: `STATUS_122` (122,4 = the `PTNN`), `SHIP_MODE_1`
        (123,1 = `T`/`R`), `CODE_217` (217,2)
      - `CODE_217` turns out to be a 2-char origin abbreviation
        (`FCL`->`FC`, `JKSV`->`JK`, `BLDV`->`BV`) that does **not** follow an
        origin change on a MODIFY. Leave it alone unless a scenario sets it.
      - `SAME_DAY_BEER_FLAG` (127,1) stays UNVERIFIED: the position fits the
        `PTNNYNNN` block but it is `N` in all 15 samples and never moves.
      - `STATUS_TEXT_226` is **wrong and dangerous** - see Open questions.
      All four bad offsets pointed at regions that are blank in every real
      sample, which is why `Show-Record.ps1` showed them empty.
- [x] **Find SQL Developer's `ojdbc*.jar`** and set `database.oracleJdbcJar`.
      DONE - `ojdbc11.jar` under `sqldeveloper-24.3.1.347.1826-x64`, with
      `database.javaExe` pointed at SQL Developer's own JRE (Java 17.0.13),
      which ojdbc11 requires. Verified 2026-08-06: the driver loads, runs the
      Java-6 `DbCheck.class`, and reaches the instance -
      `jdbc:oracle:thin:@//10.48.22.178:3105/ORAT` returns ORA-01017 for a
      bogus user (not ORA-12514), so the listener resolves `ORAT` and hands
      off. `Test-DbCheckAvailable` is now true, so Verify-Ids takes the JDBC
      path rather than offline mode.
      The `PCS_RO` credential is now proven too: `Verify-Ids -Mode PreFlight`
      returns "all checks passed" against the live database. Getting there
      needed the BOM fix above AND repointing the config at `COMM_DTL` - the
      first ORA-01017 was the BOM, the following ORA-00942 was `SHPM_T` not
      existing.
- [x] **Confirm the embedded classes** on the AVD: `java\Bootstrap-AVD.ps1`
      (MqPut) and `.\Install-DbCheck.ps1` (DbCheck). DONE, verified
      2026-08-06: both classes present at major version 50.
      `Bootstrap-AVD.ps1 -VerifyClasspath` matched 85 jars on the com.ibm.mq
      PATH rule and **found `connector.jar`**; the MQ Explorer JRE reports
      IBM J9 1.6.0. `stlsg182:1414` and `10.48.22.178:3105` both reachable.
- [x] Diff a real ADD against a real MODIFY for the same shipment.
      DONE 2026-08-06 across all five same-shipment ADD/MODIFY pairs
      (one per export that carries an ADD and a MODIFY for the same shipment).
      **Result: there is no operation-semantics field.** Not one pair differs
      by a flag marking the message as an ADD versus a MODIFY - every single
      differing byte is business data (dates, origin, destination, non-alc,
      commodity, shipping mode, PDCN units). There is no `UPDATE_FLAG`.
      So `config.json fieldDefaultsAdd` correctly stays **empty**, and no
      `record-baseline-add.txt` is needed: `ADD` vs `MODIFY` is carried
      entirely by the envelope's `<Action>` element.

## Open questions - ask the owner, don't guess

- **Should `expected_status` check `COMM_STAT_CD` values (e.g. `SNT`) rather
  than existence?** Today it is PRESENT/ABSENT on `COMM_DTL.MSG_ID` because
  `DbCheck.java` only reports FOUND/MISSING per id. A value check needs
  DbCheck to select and print a second column: Java 6 source change, compiled
  off-box, re-embedded via `Install-DbCheck.ps1`, plus offline-SQL and
  read-back support. Also decide what `S07_NEVER_ADDED` should expect - see
  the 2026-08-27 status note on why `ABSENT` there is probably wrong.

- **Verification no longer proves a shipment landed - ACCEPTED.** `PCS_RO` can
  only see the PCS communication tables, so `Verify-Ids` proves PCS received
  the message and forwarded it, not that TMS created a shipment. The owner
  accepted this rather than chasing a TMS grant. In its place the evidence
  trail is `Report-ShipmentIds.ps1`: every id ever used, what test it served,
  which queue side, whether it reached MQ, and whether it now EXISTS in the
  database. Not a substitute for TMS visibility - be clear about that when
  reporting results.
- ~~Which format belongs on the MQ queue?~~ **ANSWERED 2026-08-06: XML.**
  The owner confirmed the `<LegacyData>` XML form is correct. The flat
  `SSM,ITM,MODIFY#<record>` seen on `COMM_DTL_MSG` REC rows is an internal PCS
  representation, not what goes on the queue. No change needed.
- **Is `legacyIdPrefix` always exactly one zero?** Verified on live SSM->ITM
  traffic and consistent with every sample's record offset 1 being `0`. If a
  shipment ever appears whose record starts with something else, the prefix
  becomes a per-record value rather than a constant and this needs revisiting.

- **A third action exists: `DELETE`.** Two of the six real exports end with a
  `<Action>DELETE</Action>` message (in the `MULTI` and `SINGLE` exports,
  each naming its own shipment). In both cases the DELETE targets a
  DIFFERENT shipment from the ADD/MODIFY sequence before it, and the record
  is a normal 3341-char record. Nothing in this harness supports DELETE:
  `config.json envelope` has only `actionAdd`/`actionModify`, and
  `scenarios.csv` has no way to ask for one. Decide whether DELETE belongs in
  the comparison matrix; if so it needs an `actionDelete` in config plus a
  `delete_fields`-style column, which IS a code change and so needs thinking
  about against the "adding a scenario is a row, never a code change" rule.
- **`STATUS_TEXT_226` (226,10) is wrong and currently dangerous.** Its offset
  was guessed from its name. `COMMODITY_TEXT` provably occupies 223-230, so
  226-235 overlaps it - writing `STATUS_TEXT_226` would corrupt the commodity.
  No real sample shows a distinct field there; the region is just
  COMMODITY_TEXT's padding tail. It is marked `SUSPECT-OVERLAPS` in
  `fieldmap.csv` and must not be used. It was left in the map only because
  `Quick-Test.ps1 -StatusText226` and `tests/00-Baseline.Tests.ps1` reference
  the name. Either identify what it really is, or drop the field and its
  Quick-Test switch.
- ~~**The test suite mutates the REAL `state/next_id.txt`.**~~ **FIXED
  2026-08-28** by giving `Quick-Test.ps1` a `-StateDir` parameter and pointing
  `tests/08` at a sandbox. The live watermark sits near the top of its band
  (earlier suite runs pushed it from 10450003 to ~95000137) but nothing was
  ever sent from those ids, and no further suite run will move it. Reset it by
  hand if the band matters.

- ~~**Which `required_status` does each scenario actually need?**~~
  **ANSWERED 2026-08-28: the question was wrong.** There is no single status
  per scenario - every scenario runs against every settable status, and
  `applicable_statuses` narrows only the ones that are genuinely unique to
  one. All 8 shipped rows leave it blank, meaning all four.

- **Are any of the 8 scenarios actually unique to one status?** All of them
  currently run against all four, which is the safe default but may be more
  than is meaningful - a "MODIFY for a never-added shipment" case may not
  need testing at four different statuses. Worth a pass by the owner to set
  `applicable_statuses` where a scenario only makes sense somewhere specific;
  it would cut the matrix from 32 cases without losing coverage.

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

- ~~Comparison reporter (LA vs WM)~~ **WITHDRAWN 2026-09-03** - the owner does
  not want the LA-vs-WM comparison.
- [ ] Datadog correlation helper: join `runlog.csv` to a Datadog CSV export on
      `LegacyShipNum` + UTC time window.
