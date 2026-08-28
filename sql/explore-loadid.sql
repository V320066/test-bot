-- explore-loadid.sql
--
-- READ-ONLY exploratory queries. Nothing here writes, locks or commits.
--
-- ===========================================================================
-- WHAT IS ALREADY CONFIRMED (2026-08-28) - do not re-derive these
-- ===========================================================================
--
--   Load ID column            : LD_LEG_ID        <- this IS SystemLoadID
--   Operational status column : CUR_OPTLSTAT_ID
--   SystemPlanID              : the constant 9999. Not derived, not looked
--                               up, not a column. Already in config.json.
--
--   CUR_OPTLSTAT_ID map (all thirteen, already in config.json statusIdMap):
--     300 LL OPEN       Open              <- settable
--     305 LL PLANNED    Planned           <- settable (where an ADD lands)
--     310 LL TENDERED   Tendered          <- settable
--     315 LL TNDR REJ   Tender Rejected
--     320 LL TNDR ACPT  Tender Accepted   <- settable
--     325 LL LOADINGCN  Confirming
--     330 LL LOADED CN  Picked Up
--     335 LL INTRANSIT  In Transit
--     340 LL STOPPED    Stopped
--     345 LL COMPLETED  Completed
--     350 LL CLOSED     Closed
--     355 LL CANCELLED  Canceled
--     360 LL DELETE     Deleted
--
-- ===========================================================================
-- WHAT IS STILL UNKNOWN - this file exists for exactly these three things
-- ===========================================================================
--
--   (a) WHICH TABLE OR VIEW can the read-only account actually read that
--       exposes LD_LEG_ID and CUR_OPTLSTAT_ID? The COLUMN names are now
--       confirmed; the readable OBJECT is not. On 2026-08-06 the PCS_RO grant
--       could see exactly nine objects, all of them PCS *communication*
--       tables (COMM_DTL, COMM_DTL_ERR, COMM_DTL_HIST, COMM_DTL_MSG,
--       COMM_DTL_MSG_TYP, COMM_HLTH_CHK, COMM_SEMAPHORE, COMM_STAT,
--       TMS_COMM_DTL_ERR) - nothing named SHPM_T or LD_LEG%.
--
--   (b) THE JOIN PATH from the 8-digit shipment number the harness generates
--       to LD_LEG_ID. The shipment number reaches the DB as COMM_DTL.MSG_ID,
--       stored with a LEADING ZERO: '0' + the 8 digits.
--
--   (c) THE CARRIER COLUMN on that same readable object. The harness never
--       assigns carriers - the carrier is already on the load by the time it
--       is tendered - so processTenderAccept reads it at call time and FAILS
--       rather than defaulting. There is deliberately no fallback value.
--
-- Until (a), (b) and (c) are answered, Get-SystemLoadId throws naming the
-- missing grant, verification returns UNVERIFIED rather than a silent pass,
-- and -SystemLoadId / -CarrierCode are the manual interim path.
--
-- HOW TO USE THIS: run it in SQL Developer under an account that CAN see the
-- TMS load tables, then paste the results back. Replace &SHIPMENT with an
-- 8-digit shipment number the harness has sent.


-- ===========================================================================
-- (a) WHICH OBJECT IS READABLE?
--
--     Run this FIRST. If nothing comes back, the answer is "this account
--     needs a different grant" rather than "the query is wrong", and the rest
--     of the file will not run either.
--
--     Searching by COLUMN rather than by table name on purpose: the column
--     names are the confirmed part, and the object may well be a view or a
--     synonym under a name nobody has guessed yet.
-- ===========================================================================
SELECT owner, table_name, column_name, data_type, data_length
  FROM all_tab_columns
 WHERE column_name IN ('LD_LEG_ID', 'CUR_OPTLSTAT_ID')
 ORDER BY owner, table_name, column_name;

-- Same question through the views/synonyms the account can actually reach.
SELECT owner, object_name, object_type
  FROM all_objects
 WHERE object_type IN ('TABLE', 'VIEW', 'SYNONYM', 'MATERIALIZED VIEW')
   AND object_name IN (
         SELECT DISTINCT table_name
           FROM all_tab_columns
          WHERE column_name IN ('LD_LEG_ID', 'CUR_OPTLSTAT_ID'))
 ORDER BY owner, object_name;

-- What CAN this account see at all? Useful when the two above come back empty.
SELECT owner, object_name, object_type
  FROM all_objects
 WHERE object_type IN ('TABLE', 'VIEW', 'SYNONYM')
 ORDER BY owner, object_name;


-- ===========================================================================
-- (c) THE CARRIER COLUMN
--
--     Answered off the same object as (a). CARR_CD is the name from the old
--     handoff notes - confirm it, because a wrong guess here means either a
--     failed accept or, far worse, an accept against the WRONG carrier.
-- ===========================================================================
SELECT owner, table_name, column_name, data_type, data_length
  FROM all_tab_columns
 WHERE table_name IN (
         SELECT DISTINCT table_name
           FROM all_tab_columns
          WHERE column_name = 'LD_LEG_ID')
   AND (column_name LIKE '%CARR%' OR column_name LIKE '%SCAC%')
 ORDER BY owner, table_name, column_name;


-- ===========================================================================
-- (b) THE JOIN PATH: 8-digit shipment number -> LD_LEG_ID
--
--     Fill <READABLE_OBJECT> in from (a) before running these.
-- ===========================================================================

-- b1. The shipment number as the DB stores it: '0' + the 8 digits.
SELECT COMM_DTL_ID, MSG_ID, MSG_ORIGN_ID, MSG_DEST_ID,
       COMM_MSG_TYP_TXT, COMM_STAT_CD, PCS_RCVD_TSP, CRLTN_ID
  FROM COMM_DTL
 WHERE MSG_ID = '0&SHIPMENT';

-- b2. Which columns on the readable object could carry a shipment number?
--     The join key is the thing to find here.
-- SELECT column_name, data_type, data_length
--   FROM all_tab_columns
--  WHERE table_name = '<READABLE_OBJECT>'
--  ORDER BY column_id;

-- b3. The candidate lookup. EXACTLY ONE row must come back per shipment -
--     Get-SystemLoadId refuses to guess when a shipment resolves to more than
--     one load id, so a duplicate here is a real answer, not a nuisance.
-- SELECT LD_LEG_ID, CUR_OPTLSTAT_ID, <CARRIER_COLUMN>
--   FROM <READABLE_OBJECT>
--  WHERE <SHIPMENT_COLUMN> = '&SHIPMENT';

-- b4. Sanity check from the other end. 23354896 is the one load id observed
--     in the wild; it is 8 digits, which is what made LD_LEG_ID the likely
--     source of SystemLoadID in the first place.
-- SELECT LD_LEG_ID, CUR_OPTLSTAT_ID, <CARRIER_COLUMN>
--   FROM <READABLE_OBJECT>
--  WHERE LD_LEG_ID = 23354896;


-- ===========================================================================
-- CONFIRMATION: the status map against live data
--
--     Not needed to unblock anything - the map is already confirmed - but a
--     cheap sanity check that the values in use match the thirteen above.
--     Anything outside that set means the map has grown and config.json
--     statusIdMap needs the new row, or a poll will report UNMAPPED(<id>).
-- ===========================================================================
-- SELECT CUR_OPTLSTAT_ID, COUNT(*) AS rows_with_it
--   FROM <READABLE_OBJECT>
--  GROUP BY CUR_OPTLSTAT_ID
--  ORDER BY CUR_OPTLSTAT_ID;
