-- ============================================================================
-- ACMEBANK Incentive KPI Dashboard — inspection / helper queries (SSMS)
--
-- READ-ONLY convenience queries for eyeballing the data and the ingestion
-- audit trail. Run individual statements by selecting the block and pressing
-- F5.
--
-- Object names match db/kpi_dashboard_schema_setup.sql: everything lives in
-- `dbo` (per the client's convention — there is no `incentive_kpi` schema on
-- the client's server) and is prefixed `iprocesskpidashboard_`.
--
-- Timestamps (created_on, last_modified_on, started_on, finished_on) hold
-- SERVER LOCAL time (IST), not UTC. On UAT, rows written before 2026-08-19 are
-- the exception — they predate the switch and read 5h30m behind wall-clock.
--
-- NOTE: the cleanup/reset block at the very bottom is DESTRUCTIVE and is
-- commented out on purpose. Only uncomment it deliberately.
-- ============================================================================

USE [<<< YOUR DATABASE NAME >>>];
GO

-- ----------------------------------------------------------------------------
-- 1. Employee master (client-owned reference table — SELECT only, never write)
-- ----------------------------------------------------------------------------
SELECT TOP 100 ECode, EmployeeName
FROM dbo.EmployeeMaster
ORDER BY EmployeeName;

-- 1a. How many of the master's ecodes have KPI rows, and how many do not.
--     A large "missing" count explains a run with many rejects.
SELECT
    (SELECT COUNT(*) FROM dbo.EmployeeMaster)                          AS master_rows,
    (SELECT COUNT(DISTINCT ecode) FROM dbo.iprocesskpidashboard_dailykpi) AS ecodes_with_kpi;

-- ----------------------------------------------------------------------------
-- 2. Daily KPI table (raw ingested rows — one per ecode + updated_date)
--    This is what the ingestion pipeline writes to.
-- ----------------------------------------------------------------------------
SELECT TOP 100 *
FROM dbo.iprocesskpidashboard_dailykpi
ORDER BY updated_date DESC, ecode;

-- 2a. One employee's full history, oldest to newest.
SELECT updated_date, insta_count, bl_non_doctor_count, disbursement_count,
       disbursement_value_lakhs, wirr_pct, incentive_per_lakh, incentive_accrued,
       is_incentive_eligible, created_on, last_modified_on
FROM dbo.iprocesskpidashboard_dailykpi
WHERE ecode = 'C145698'          -- <-- change ecode as needed
ORDER BY updated_date;

-- 2b. Rows that were CORRECTED after they were first loaded.
--     last_modified_on is NULL on insert and set only when a re-upload actually
--     changed a value, so IS NOT NULL is exactly "this row was corrected".
SELECT ecode, updated_date, created_on, last_modified_on
FROM dbo.iprocesskpidashboard_dailykpi
WHERE last_modified_on IS NOT NULL
ORDER BY last_modified_on DESC;

-- 2c. Row count per updated_date — quick "which days have we loaded".
SELECT updated_date, COUNT(*) AS rows_loaded
FROM dbo.iprocesskpidashboard_dailykpi
GROUP BY updated_date
ORDER BY updated_date DESC;

-- ----------------------------------------------------------------------------
-- 3. The view the API actually reads (latest row per employee + name via JOIN)
--    This is exactly what the dashboard shows.
-- ----------------------------------------------------------------------------
SELECT TOP 100 *
FROM dbo.vw_iprocesskpidashboard_employee_latest_kpi
ORDER BY employee_name;

-- 3a. A single employee (what GET /api/kpi/{ecode} returns)
SELECT *
FROM dbo.vw_iprocesskpidashboard_employee_latest_kpi
WHERE ecode = 'C145698';         -- <-- change ecode as needed

-- ----------------------------------------------------------------------------
-- 4. Ingestion run log (one row per file processed) — the audit trail
--    status: running / success / partial / failed / no_file
-- ----------------------------------------------------------------------------
SELECT run_id, source_file_name, started_on, finished_on, status,
       rows_read, rows_inserted, rows_updated, rows_unchanged, rows_rejected,
       error_summary
FROM dbo.iprocesskpidashboard_ingestion_run_log
ORDER BY run_id DESC;

-- 4a. Just the most recent run.
SELECT TOP (1) *
FROM dbo.iprocesskpidashboard_ingestion_run_log
ORDER BY run_id DESC;

-- 4b. Runs that need attention (rejected rows, outright failure, or a missing
--     file on a day the job ran).
SELECT run_id, source_file_name, started_on, status,
       rows_read, rows_rejected, error_summary
FROM dbo.iprocesskpidashboard_ingestion_run_log
WHERE status IN ('failed', 'partial', 'no_file')
ORDER BY run_id DESC;

-- 4c. Runs still marked 'running' — a job that died before finish_run() could
--     update it. Should be empty; anything here needs investigating.
SELECT run_id, source_file_name, started_on
FROM dbo.iprocesskpidashboard_ingestion_run_log
WHERE status = 'running'
ORDER BY run_id DESC;

-- ----------------------------------------------------------------------------
-- 5. Ingestion rejects (one row per rejected record, with the reason)
-- ----------------------------------------------------------------------------
SELECT TOP 100 reject_id, run_id, source_row_number, ecode, reason, created_on
FROM dbo.iprocesskpidashboard_ingestion_rejects
ORDER BY reject_id DESC;

-- 5a. THE ONE TO RUN FIRST when a run reports rejects. Groups by reason, so a
--     few hundred rejects collapse into the handful of distinct causes.
--     "ecode ... not found in dbo.EmployeeMaster" means the master is not fully
--     populated — a client-side data question, not a pipeline defect.
--     Anything else is a validation failure worth reading in detail.
SELECT run_id, reason, COUNT(*) AS n
FROM dbo.iprocesskpidashboard_ingestion_rejects
GROUP BY run_id, reason
ORDER BY run_id DESC, n DESC;

-- 5b. Rejects for the most recent run, with the raw offending row (JSON).
SELECT r.source_row_number, r.ecode, r.reason, r.raw_row_json
FROM dbo.iprocesskpidashboard_ingestion_rejects AS r
WHERE r.run_id = (SELECT MAX(run_id) FROM dbo.iprocesskpidashboard_ingestion_run_log)
ORDER BY r.source_row_number;

-- 5c. Rejects for one specific run.
SELECT source_row_number, ecode, reason
FROM dbo.iprocesskpidashboard_ingestion_rejects
WHERE run_id = 13               -- <-- change run_id as needed
ORDER BY source_row_number;

-- ----------------------------------------------------------------------------
-- 6. Quick health snapshot — row counts across everything at once
-- ----------------------------------------------------------------------------
SELECT 'employee_master'   AS table_name, COUNT(*) AS row_count FROM dbo.EmployeeMaster
UNION ALL SELECT 'daily_kpi',         COUNT(*) FROM dbo.iprocesskpidashboard_dailykpi
UNION ALL SELECT 'latest_view',       COUNT(*) FROM dbo.vw_iprocesskpidashboard_employee_latest_kpi
UNION ALL SELECT 'ingestion_run_log', COUNT(*) FROM dbo.iprocesskpidashboard_ingestion_run_log
UNION ALL SELECT 'ingestion_rejects', COUNT(*) FROM dbo.iprocesskpidashboard_ingestion_rejects;

-- 6a. Is the server clock what you expect? These should differ by 5h30m, and
--     server_local_now should match your wall clock.
SELECT SYSDATETIME() AS server_local_now, SYSUTCDATETIME() AS server_utc_now;

-- ============================================================================
-- DESTRUCTIVE — reset for a fresh ingestion test. Uncomment deliberately.
-- Clears daily KPI + audit rows. Never touches EmployeeMaster: it is
-- client-owned and the pipeline only ever reads it.
-- Rejects is deleted before run_log because of the FK from rejects -> run_log.
-- ============================================================================
-- DELETE FROM dbo.iprocesskpidashboard_ingestion_rejects;
-- DELETE FROM dbo.iprocesskpidashboard_ingestion_run_log;
-- DELETE FROM dbo.iprocesskpidashboard_dailykpi;
-- GO
