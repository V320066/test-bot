-- explore-loadid.sql
--
-- ANSWERED 2026-09-03 - kept as the record of how. The load data is in the
-- TMS database (SUPPORT@64.26.227.46:1521, SID ABIQATM), not in ORAT, and
-- the owner's own query gave the join:
--
--   SHPM_T A JOIN LD_LEG_DETL_T B ON A.SHPM_ID = B.SHPM_ID
--            JOIN LD_LEG_T      C ON B.LD_LEG_ID = C.LD_LEG_ID
--   A.SHPM_NUM = 'S_<8 digits>_1_1'   C.CUR_OPTLSTAT_ID   C.CARR_CD
--
-- The live equivalents of Q1-Q5 now run automatically through
-- tools/Probe-LoadDb.ps1, and the harness queries are in config.json
-- loadDatabase.queries. Use this file only if you prefer SQL Developer.
--
-- FIVE READ-ONLY QUERIES. Nothing here writes, locks or commits.
-- Run them in order - each one's output tells you what to substitute into the
-- next.
--
-- Run these against the TMS database, not ORAT. PCS_RO on ORAT cannot see
-- any of it: verified 2026-08-28, not one of LD_LEG_ID, CUR_OPTLSTAT_ID,
-- CARR_CD, SHPM_ID, SCAC, CARRIER_CODE (or 19 other variants) is visible
-- there. Only MSG_ID matched, which is the COMM_DTL column already in use.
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
--
--     CAME BACK EMPTY on 2026-08-28. Work through Q1-DIAG below before going
--     any further - an empty result here has three quite different causes and
--     they need different fixes.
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
-- Q1-DIAG. WHY WAS Q1 EMPTY?
--
--     Three possible causes, in order of likelihood:
--
--       1. WRONG DATABASE. ORAT on 10.48.22.178 is the PCS *integration*
--          database - the COMM_* message log. The load data belongs to TMS,
--          the system behind abus-tms-mulews-ts1.jdadelivers.com, which is
--          very likely a SEPARATE Oracle instance. If so, no grant on ORAT
--          will ever help and we need connection details for the TMS
--          database instead. THIS IS THE MOST LIKELY ANSWER.
--       2. NO GRANT. ALL_TAB_COLUMNS only shows objects you have privileges
--          on, so the tables can exist and still be invisible. D3 settles it.
--       3. DIFFERENT COLUMN NAMES in this environment. D2 settles it.
--
--     >>> Send me the output of D1 first - it tells us which database and
--         which account you were actually connected as, which decides
--         whether the rest is worth running at all.
-- ===========================================================================

-- D1. Where am I, and as whom? Run this in the SAME connection as Q1.
SELECT USER                                        AS connected_as,
       SYS_CONTEXT('USERENV', 'DB_NAME')           AS db_name,
       SYS_CONTEXT('USERENV', 'SERVICE_NAME')      AS service_name,
       SYS_CONTEXT('USERENV', 'SERVER_HOST')       AS server_host,
       SYS_CONTEXT('USERENV', 'ISDBA')             AS is_dba
  FROM dual;

-- D2. Loosen the match: EITHER column, and anything that merely looks like
--     them. Catches a naming difference between environments.
SELECT owner, table_name, column_name
  FROM all_tab_columns
 WHERE column_name IN ('LD_LEG_ID', 'CUR_OPTLSTAT_ID')
    OR column_name LIKE '%LD\_LEG%' ESCAPE '\'
    OR column_name LIKE '%OPTLSTAT%'
    OR column_name LIKE '%OPTL\_STAT%' ESCAPE '\'
 ORDER BY owner, table_name, column_name;

-- D3. Do the tables exist but are simply not granted to you? DBA_TAB_COLUMNS
--     ignores object privileges. Needs DBA or SELECT_CATALOG_ROLE; if it
--     errors with ORA-00942, you do not have that and cause 2 stays open.
SELECT owner, table_name, column_name
  FROM dba_tab_columns
 WHERE column_name IN ('LD_LEG_ID', 'CUR_OPTLSTAT_ID')
 ORDER BY owner, table_name, column_name;

-- D4. Any load- or shipment-shaped object at all, whatever its columns are
--     called. If this is empty too, cause 1 (wrong database) is confirmed.
SELECT owner, object_name, object_type
  FROM all_objects
 WHERE object_type IN ('TABLE', 'VIEW', 'SYNONYM', 'MATERIALIZED VIEW')
   AND (   object_name LIKE 'LD%'
        OR object_name LIKE '%LOAD%'
        OR object_name LIKE 'SHPM%'
        OR object_name LIKE '%SHIPMENT%'
        OR object_name LIKE '%TNDR%'
        OR object_name LIKE '%TENDER%')
 ORDER BY owner, object_name;

-- D5. What CAN this account see? If it is only the COMM_* tables, you are on
--     the PCS database and the load data is not here.
SELECT owner, COUNT(*) AS objects
  FROM all_objects
 WHERE object_type IN ('TABLE', 'VIEW', 'SYNONYM')
 GROUP BY owner
 ORDER BY objects DESC;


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
