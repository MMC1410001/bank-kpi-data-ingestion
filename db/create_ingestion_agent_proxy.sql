-- ============================================================================
-- ACMEBANK Incentive KPI — SQL Server Agent Credential + Proxy for the ingestion
-- job's CmdExec step.
--
-- WHY: by default the CmdExec step runs as the SQL Agent service account
-- (NT Service\SQLSERVERAGENT), which cannot reach the venv's base Python
-- (installed under a user profile) — the job fails "No Python at ...".
-- Running the step under a PROXY tied to a CREDENTIAL for a Windows account
-- that HAS access fixes this, and is also the production least-privilege
-- pattern (on the client server, swap in a dedicated least-privilege domain
-- account instead of a personal one; if the incoming folder is a remote SMB
-- share, that account must be a DOMAIN account with read rights on the share).
--
-- SECURITY: this stores a Windows account PASSWORD in a SQL Server credential.
-- Run this yourself in SSMS and replace <YOUR_WINDOWS_PASSWORD> with the real
-- password. Do NOT commit the password. (This file keeps the placeholder.)
--
-- Run as a sysadmin. Idempotent: drops/recreates the credential + proxy.
-- ============================================================================

USE msdb;
GO

DECLARE @cred_name  SYSNAME = N'acmebank_ingestion_cred';
DECLARE @proxy_name SYSNAME = N'acmebank_ingestion_proxy';
DECLARE @job_name   SYSNAME = N'ACMEBANK KPI Daily Ingestion';

-- The Windows account the job runs as. LOCAL TEST: your own account.
-- CLIENT SERVER: a dedicated least-privilege (domain) account instead.
DECLARE @win_account SYSNAME = N'<DB_SERVER>\<ingestion_service_account>';  -- <-- set per server (local test: your own account)
DECLARE @win_password NVARCHAR(256) = N'<YOUR_WINDOWS_PASSWORD>';  -- <-- set in SSMS, do not commit

-- ---- 1. drop existing proxy binding + proxy + credential (idempotent) ----
IF EXISTS (SELECT 1 FROM msdb.dbo.sysproxies WHERE name = @proxy_name)
BEGIN
    -- unbind from any job steps first
    DECLARE @pid INT = (SELECT proxy_id FROM msdb.dbo.sysproxies WHERE name = @proxy_name);
    -- remove subsystem grants
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysproxysubsystem WHERE proxy_id = @pid AND subsystem_id = 3)
        EXEC msdb.dbo.sp_revoke_proxy_from_subsystem @proxy_name = @proxy_name, @subsystem_id = 3; -- 3 = CmdExec
    EXEC msdb.dbo.sp_delete_proxy @proxy_name = @proxy_name;
END
GO
-- (re-declare after GO)
DECLARE @cred_name SYSNAME = N'acmebank_ingestion_cred';
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = @cred_name)
    DROP CREDENTIAL acmebank_ingestion_cred;
GO

-- ---- 2. create credential (stores the Windows identity + password) -------
CREATE CREDENTIAL acmebank_ingestion_cred
    WITH IDENTITY = N'<DB_SERVER>\<ingestion_service_account>',  -- <-- must match @win_account above
         SECRET   = N'<YOUR_WINDOWS_PASSWORD>';                   -- <-- set in SSMS, do not commit
GO

-- ---- 3. create proxy from the credential, grant it CmdExec --------------
EXEC msdb.dbo.sp_add_proxy
    @proxy_name  = N'acmebank_ingestion_proxy',
    @credential_name = N'acmebank_ingestion_cred',
    @enabled = 1;

EXEC msdb.dbo.sp_grant_proxy_to_subsystem
    @proxy_name  = N'acmebank_ingestion_proxy',
    @subsystem_id = 3;   -- 3 = CmdExec
GO

-- ---- 4. point the ingestion job's step at the proxy ---------------------
EXEC msdb.dbo.sp_update_jobstep
    @job_name  = N'ACMEBANK KPI Daily Ingestion',
    @step_id   = 1,
    @proxy_name = N'acmebank_ingestion_proxy';
GO

-- ---- verify -------------------------------------------------------------
SELECT s.step_name, s.command, p.name AS proxy_name, c.credential_identity
FROM msdb.dbo.sysjobsteps s
JOIN msdb.dbo.sysjobs j     ON j.job_id = s.job_id
LEFT JOIN msdb.dbo.sysproxies p ON p.proxy_id = s.proxy_id
LEFT JOIN sys.credentials c ON c.name = N'acmebank_ingestion_cred'
WHERE j.name = N'ACMEBANK KPI Daily Ingestion';
GO
