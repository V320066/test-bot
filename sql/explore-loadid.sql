-- explore-loadid.sql
--
-- FIVE READ-ONLY QUERIES. Nothing here writes, locks or commits.
-- Run them in order - each one's output tells you what to substitute into the
-- next. Paste the results back and the harness can be wired up.
--
-- Run these under an account that can SEE THE TMS LOAD TABLES. PCS_RO cannot:
-- verified against the live database on 2026-08-28, not one of LD_LEG_ID,
-- CUR_OPTLSTAT_ID, CARR_CD, SHPM_ID, SCAC, CARRIER_CODE (or 19 other
-- variants) is visible to it. Only MSG_ID matched, which is the COMM_DTL
-- column already in use. That is why these have to be run by hand.
--
-- ===========================================================================
-- ALREADY CONFIRMED - do not spend time re-deriving these
-- ===========================================================================
--   LD_LEG_ID        IS SystemLoadID for the SOAP calls
--   CUR_OPTLSTAT_ID  is the operational status column
--   SystemPlanID     is the constant 9999 - not a column, not derived
--   Status map: 300 Open, 305 Planned, 310 Tendered, 315 Tender Rejected,
--               320 Tender Accepted, 325 Confirming, 330 Picked Up,
--               335 In Transit, 340 Stopped, 345 Completed, 350 Closed,
--               355 Canceled, 360 Deleted
--
-- WHAT IS STILL UNKNOWN, and what each query below answers:
--   Q1 -> which OBJECT exposes LD_LEG_ID and CUR_OPTLSTAT_ID
--   Q2 -> that object's full column list (gives the join key AND the carrier)
--   Q3 -> a real row, to confirm which column holds the shipment number
--   Q4 -> the join itself, from the harness's 8-digit number to LD_LEG_ID
--   Q5 -> a load sitting at PLANNED, as a safe candidate for the first
--         real TS1 tender


-- ===========================================================================
-- Q1. WHICH OBJECT CARRIES BOTH COLUMNS?
--
--     Objects having BOTH LD_LEG_ID and CUR_OPTLSTAT_ID - that pair is what
--     the harness needs, so anything with only one of them is a distraction.
--     Expect one row, possibly a table and a view over it.
--
--     >>> Send me: owner, table_name.
-- ===========================================================================
SELECT owner,
       table_name,
       COUNT(*) AS matched_columns
  FROM all_tab_columns
 WHERE column_name IN ('LD_LEG_ID', 'CUR_OPTLSTAT_ID')
 GROUP BY owner, table_name
HAVING COUNT(*) = 2
 ORDER BY owner, table_name;


-- ===========================================================================
-- Q2. THAT OBJECT'S COLUMNS
--
--     Substitute the owner and table from Q1. This single result answers two
--     of the three open questions at once: which column carries the shipment
--     number (the join key), and which one is the carrier.
--
--     >>> Send me: the whole list. It is usually 20-60 rows. If it is huge,
--         the filtered version underneath is enough.
-- ===========================================================================
SELECT column_name, data_type, data_length, nullable
  FROM all_tab_columns
 WHERE owner      = '&OWNER_FROM_Q1'
   AND table_name = '&TABLE_FROM_Q1'
 ORDER BY column_id;

-- If the full list is unwieldy, this narrows it to the likely candidates:
SELECT column_name, data_type, data_length
  FROM all_tab_columns
 WHERE owner      = '&OWNER_FROM_Q1'
   AND table_name = '&TABLE_FROM_Q1'
   AND (   column_name LIKE '%CARR%'      -- the carrier
        OR column_name LIKE '%SCAC%'
        OR column_name LIKE '%SHPM%'      -- the shipment number
        OR column_name LIKE '%SHIP%'
        OR column_name LIKE '%MSG%'
        OR column_name LIKE '%REF%'
        OR column_name LIKE '%EXT%'
        OR column_name LIKE '%LD_LEG%'    -- the load id
        OR column_name LIKE '%OPTLSTAT%') -- the status
 ORDER BY column_name;


-- ===========================================================================
-- Q3. ONE REAL ROW
--
--     23354896 is the only load id ever observed in the wild, so it is the
--     natural anchor. Seeing one populated row makes the join key obvious:
--     whichever column holds an 8- or 9-digit shipment-shaped value is the
--     one the harness needs.
--
--     If that id no longer exists, use the fallback underneath instead.
--
--     >>> Send me: the row. Redact anything commercially sensitive - I only
--         need the column NAMES and the SHAPE of the values.
-- ===========================================================================
SELECT *
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 WHERE LD_LEG_ID = 23354896;

-- Fallback if 23354896 is gone - any five recent loads will do:
SELECT *
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 WHERE ROWNUM <= 5;


-- ===========================================================================
-- Q4. THE JOIN, PROVEN
--
--     Substitute the shipment-number column you spotted in Q2/Q3, and an
--     8-digit shipment number the harness has actually sent.
--
--     TWO THINGS MATTER HERE:
--       1. does the value need the leading zero? COMM_DTL.MSG_ID stores it
--          as '0' + the 8 digits, and the load table may or may not.
--       2. does EXACTLY ONE row come back? The harness refuses to guess when
--          a shipment resolves to more than one load id, so a duplicate is a
--          real answer, not a nuisance.
--
--     >>> Send me: the row count, and the LD_LEG_ID / status / carrier values.
-- ===========================================================================
SELECT &SHIPMENT_COLUMN_FROM_Q2 AS shipment_ref,
       LD_LEG_ID,
       CUR_OPTLSTAT_ID,
       &CARRIER_COLUMN_FROM_Q2  AS carrier
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 WHERE &SHIPMENT_COLUMN_FROM_Q2 = '&SHIPMENT_8_DIGITS';

-- ...and the same with the leading zero, in case that is the stored form:
SELECT &SHIPMENT_COLUMN_FROM_Q2 AS shipment_ref,
       LD_LEG_ID,
       CUR_OPTLSTAT_ID,
       &CARRIER_COLUMN_FROM_Q2  AS carrier
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 WHERE &SHIPMENT_COLUMN_FROM_Q2 = '0&SHIPMENT_8_DIGITS';


-- ===========================================================================
-- Q5. A SAFE CANDIDATE FOR THE FIRST REAL TS1 CALL
--
--     A load already sitting at PLANNED (305) WITH a carrier on it is exactly
--     what the first real processTender needs: nothing else has to work
--     first, and the carrier is already there for a later accept.
--
--     Also worth a glance: the status distribution confirms the map above
--     matches live data. Anything outside 300-360 means the map has grown and
--     config.json statusIdMap needs the extra row.
--
--     >>> Send me: two or three LD_LEG_IDs at 305, plus their carriers.
--         Pick ones nobody minds us tendering - this WILL change real state.
-- ===========================================================================
SELECT LD_LEG_ID,
       CUR_OPTLSTAT_ID,
       &CARRIER_COLUMN_FROM_Q2 AS carrier
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 WHERE CUR_OPTLSTAT_ID = 305                       -- Planned
   AND &CARRIER_COLUMN_FROM_Q2 IS NOT NULL
   AND ROWNUM <= 5;

-- Status distribution, as a sanity check on the map:
SELECT CUR_OPTLSTAT_ID, COUNT(*) AS loads
  FROM &OWNER_FROM_Q1..&TABLE_FROM_Q1
 GROUP BY CUR_OPTLSTAT_ID
 ORDER BY CUR_OPTLSTAT_ID;
