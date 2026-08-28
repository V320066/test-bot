-- explore-loadid.sql
--
-- READ-ONLY exploratory queries. Nothing here writes, locks or commits.
--
-- WHY THIS FILE EXISTS
-- The status API keys on SystemLoadID, not on the 8-digit shipment number the
-- harness generates, so every transition needs a lookup first. The handoff
-- notes said that path runs through SHPM_T / LD_LEG_T / LD_LEG_DETL_T.
--
-- Those tables are NOT VISIBLE TO PCS_RO. Checked against the live database
-- on 2026-08-06: the account sees exactly nine objects, all of them PCS
-- *communication* tables (COMM_DTL, COMM_DTL_ERR, COMM_DTL_HIST,
-- COMM_DTL_MSG, COMM_DTL_MSG_TYP, COMM_HLTH_CHK, COMM_SEMAPHORE, COMM_STAT,
-- TMS_COMM_DTL_ERR). Nothing named SHPM_T or LD_LEG% exists for it. So the
-- lookup cannot be built through the current grant, and Get-SystemLoadId
-- fails loudly rather than guessing a query that would die with ORA-00942
-- part-way through a run.
--
-- HOW TO USE THIS
-- Run it in SQL Developer under an account that CAN see the TMS tables, then
-- paste the results back. Question 1 settles the join, 2 settles SystemPlanID
-- and 3 settles the status-id mapping. Until then the status API works only
-- with an explicit -SystemLoadId.
--
-- Replace &SHIPMENT with an 8-digit shipment number the harness has sent, and
-- note that COMM_DTL.MSG_ID stores it with a LEADING ZERO ('0' + 8 digits).


-- ===========================================================================
-- 0. What can this account actually see? Run this FIRST - if it returns
--    nothing for LD_LEG, the rest of the file will not run either and the
--    answer is "this account needs a different grant", not "the query is
--    wrong".
-- ===========================================================================
SELECT owner, table_name
  FROM all_tables
 WHERE table_name IN ('SHPM_T', 'LD_LEG_T', 'LD_LEG_DETL_T', 'ELMT_T')
 ORDER BY owner, table_name;

SELECT owner, object_name, object_type
  FROM all_objects
 WHERE object_name LIKE 'LD\_LEG%' ESCAPE '\'
    OR object_name LIKE 'SHPM%'
 ORDER BY owner, object_name;


-- ===========================================================================
-- 1. THE JOIN PATH: 8-digit shipment number -> LD_LEG_ID
--
--    LD_LEG_ID is the most likely source of SystemLoadID - the one observed
--    value, 23354896, is 8 digits and matches that shape. Confirm that, and
--    confirm which column actually carries the harness's shipment number.
-- ===========================================================================

-- 1a. Where does the shipment number live on the shipment table?
SELECT s.*
  FROM SHPM_T s
 WHERE s.SHPM_ID = '&SHIPMENT'
    OR s.SHPM_DESC LIKE '%&SHIPMENT%';

-- 1b. Columns on the load-leg tables, so the join can be written against
--     real names rather than remembered ones.
SELECT table_name, column_name, data_type, data_length
  FROM all_tab_columns
 WHERE table_name IN ('SHPM_T', 'LD_LEG_T', 'LD_LEG_DETL_T')
 ORDER BY table_name, column_id;

-- 1c. The candidate join, to be corrected once 1b is known. Does exactly ONE
--     row come back per shipment? Get-SystemLoadId refuses to guess when a
--     shipment resolves to more than one load id, so this matters.
SELECT s.SHPM_ID,
       s.MRGE_CSLD_SEQ_NUM,
       l.LD_LEG_ID,
       l.CARR_CD,
       l.CUR_OPTLSTAT_ID
  FROM SHPM_T s
  JOIN LD_LEG_T l ON l.SHPM_ID = s.SHPM_ID      -- <- CONFIRM this join column
 WHERE s.SHPM_ID = '&SHIPMENT';

-- 1d. Sanity check from the other end: given the known-good load id, what
--     shipment does it belong to?
SELECT * FROM LD_LEG_T WHERE LD_LEG_ID = 23354896;


-- ===========================================================================
-- 2. SystemPlanID - a separate identifier, a derivation, or the same value?
--
--    OPEN (ProcessLoadReturnToOpen) is the only unverified transition. The
--    one observed run sent SystemPlanID equal to SystemLoadID and came back
--    HTTP 500 with a Server.userException. Two things are open: whether
--    SystemPlanID is genuinely its own identifier with its own column, and
--    whether that 500 was caused by the plan id, by the load's state at the
--    time, or by something else entirely. This question settles the first.
-- ===========================================================================
SELECT table_name, column_name, data_type
  FROM all_tab_columns
 WHERE column_name LIKE '%PLAN%'
    OR column_name LIKE '%PLN%'
 ORDER BY table_name, column_name;


-- ===========================================================================
-- 3. CUR_OPTLSTAT_ID -> the four operational status names
--
--    Needed for config.json statusApi.statusIdMap, which is deliberately
--    EMPTY until this is answered: a guessed mapping would silently
--    mis-report every verification. 335 has been seen as a load status value;
--    which name it carries is unconfirmed.
-- ===========================================================================

-- 3a. Is there a lookup table at all?
SELECT owner, object_name, object_type
  FROM all_objects
 WHERE object_name LIKE '%OPTLSTAT%'
    OR object_name LIKE '%OPTL\_STAT%' ESCAPE '\'
 ORDER BY owner, object_name;

-- 3b. If one exists, its contents - expect PLANNED, OPEN, TENDERED and
--     TENDER_ACCEPTED among them.
-- SELECT * FROM <the table 3a found> ORDER BY 1;

-- 3c. Failing a lookup table: which ids are actually in use, and how often?
--     Four clustered values would strongly suggest the four statuses.
SELECT CUR_OPTLSTAT_ID, COUNT(*) AS rows_with_it
  FROM LD_LEG_T
 GROUP BY CUR_OPTLSTAT_ID
 ORDER BY rows_with_it DESC;

-- 3d. The most direct evidence: drive one shipment through the transitions
--     with the harness and watch this value change. Run before and after each
--     call for a known load id.
SELECT LD_LEG_ID, CUR_OPTLSTAT_ID, CARR_CD
  FROM LD_LEG_T
 WHERE LD_LEG_ID = 23354896;
