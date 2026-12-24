-- ============================================================================
-- ACMEBANK Incentive KPI Dashboard — SQL Server Agent job for daily ingestion
--
-- Creates an Agent job that runs the Python ingestion pipeline once a day via
-- a CmdExec step calling backend\run_ingestion.bat (which runs
-- `python -m ingestion.ingest` in the venv). The pipeline picks the latest
-- .xlsx dated today from INGESTION_INCOMING_DIR, processes it, and exits.
--
-- Prerequisites (all confirmed on the target server before running this):
--   1. SQL Server Agent service is RUNNING (and set to Automatic start).
--   2. Agent XPs enabled:
--        EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
--        EXEC sp_configure 'Agent XPs', 1; RECONFIGURE;
--   3. Python venv + the repo exist on the server, and the repo-root .env is
--      set (DB connection + INGESTION_INCOMING_DIR).
--   4. The account the step runs as (see "Run-as identity" below) can:
--        - read the incoming folder, and
--        - connect to SQL Server with INSERT/UPDATE on
--          dbo.iprocesskpidashboard_dailykpi, SELECT on dbo.EmployeeMaster, and
--          INSERT/UPDATE on the ingestion log/reject tables (per the
--          least-privilege grants).
--
-- Run-as identity (IMPORTANT — client DBA decides):
--   A CmdExec step runs, by default, under the SQL Server Agent SERVICE
--   account. That account is often more privileged than desired and may not
--   have the right filesystem/DB rights. Best practice on the client server is
--   to create a dedicated Windows login + an Agent PROXY for the CmdExec
--   subsystem, and set @proxy_name below. For LOCAL dev we let it run as the
--   Agent service account (proxy left unset).
--
-- Idempotent: drops the job if it already exists, then recreates it. Safe to
-- re-run. Adjust @bat_path and the schedule time to your environment.
-- ============================================================================

USE msdb;
GO

DECLARE @job_name  SYSNAME      = N'ACMEBANK KPI Daily Ingestion';
-- Full path to run_ingestion.bat in THIS repo's checkout on the DB server.
DECLARE @bat_path  NVARCHAR(500) = N'<PATH_TO_REPO>\acmebank-kpi-ingestion\run_ingestion.bat';  -- <-- edit per server
DECLARE @run_time  INT          = 110000;  -- HHMMSS, 24h. 110000 = 11:00:00. <-- edit as needed
-- DECLARE @proxy_name SYSNAME    = N'acmebank_ingestion_proxy';  -- set on client server; leave unset for local

-- ---- drop existing job (idempotent) -------------------------------------
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job_name)
    EXEC msdb.dbo.sp_delete_job @job_name = @job_name, @delete_unused_schedule = 1;

-- ---- create job ---------------------------------------------------------
EXEC msdb.dbo.sp_add_job
    @job_name   = @job_name,
    @enabled    = 1,
    @description = N'Runs the ACMEBANK incentive KPI Excel ingestion pipeline once daily (picks the latest file dated today).';

-- ---- job step: CmdExec -> run_ingestion.bat -----------------------------
-- @on_fail_action = 2 (quit reporting failure) so a nonzero exit from the
-- pipeline (e.g. missing incoming dir -> exit 2) marks the job run failed.
--
-- RETRY: one attempt, 5 minutes later. Aimed at transient infrastructure —
-- the DB briefly unreachable, a network share not yet mounted, a login
-- timeout. Those resolve on their own and a retry costs nothing.
--
-- Retrying is SAFE because a re-run is idempotent: the upsert is keyed on
-- (ecode, updated_date), so rows already loaded are compared and skipped as
-- unchanged rather than duplicated, and files are read in place and never
-- moved. A partially-completed run therefore finishes cleanly on the retry.
--
-- Retrying does NOT help a bad file, and does not need to: a row that fails
-- validation is rejected and logged individually while the rest of the file
-- proceeds, so the run reports success/partial rather than failing. Only a
-- whole-file problem (unreadable workbook, missing headers) fails the run,
-- and the retry simply fails the same way a second time — which is harmless,
-- and leaves two matching entries in the run log rather than hiding one.
EXEC msdb.dbo.sp_add_jobstep
    @job_name       = @job_name,
    @step_name      = N'Run ingestion pipeline',
    @subsystem      = N'CMDEXEC',
    @command        = @bat_path,
    @retry_attempts = 1,
    @retry_interval = 5,      -- minutes
    @on_success_action = 1,   -- quit reporting success
    @on_fail_action    = 2;   -- quit reporting failure
    -- , @proxy_name = @proxy_name   -- uncomment + set on the client server

-- ---- schedule: daily at @run_time ---------------------------------------
EXEC msdb.dbo.sp_add_jobschedule
    @job_name       = @job_name,
    @name           = N'Daily',
    @freq_type      = 4,        -- daily
    @freq_interval  = 1,        -- every 1 day
    @active_start_time = @run_time;

-- ---- target the local server so the job runs here -----------------------
EXEC msdb.dbo.sp_add_jobserver @job_name = @job_name;  -- defaults to (local)
GO

-- ---- verify -------------------------------------------------------------
SELECT j.name, j.enabled, s.step_name, s.subsystem, s.command,
       sch.name AS schedule_name, sch.active_start_time
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobsteps s      ON s.job_id = j.job_id
JOIN msdb.dbo.sysjobschedules js ON js.job_id = j.job_id
JOIN msdb.dbo.sysschedules sch   ON sch.schedule_id = js.schedule_id
WHERE j.name = N'ACMEBANK KPI Daily Ingestion';
GO

-- To run the job on demand (test without waiting for the schedule):
--   EXEC msdb.dbo.sp_start_job @job_name = N'ACMEBANK KPI Daily Ingestion';
-- To see run history:
--   SELECT run_status, run_date, run_time, message
--   FROM msdb.dbo.sysjobhistory h
--   JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id
--   WHERE j.name = N'ACMEBANK KPI Daily Ingestion' ORDER BY h.instance_id DESC;
