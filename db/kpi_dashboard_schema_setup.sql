-- ============================================================================
-- ACMEBANK Incentive KPI Dashboard — database schema setup
--
-- Prepared by : Acmetech Technologies
-- Target      : SQL Server 2022 — any environment (test, UAT, production)
-- Date        : 2026-07-28  (last verified on the dev server 2026-08-07)
--
-- >> SELECT THE TARGET DATABASE IN SSMS BEFORE EXECUTING. <<
--    The script contains NO `USE` statement and uses only two-part names
--    (dbo.object), so it creates its objects in whichever database is
--    currently selected. Nothing needs editing per environment.
--
--    Per client instruction (2026-07-30) NO new schema is created: all objects
--    are created in the EXISTING `dbo` schema, alongside the client's
--    dbo.EmployeeMaster table, and are identified by the
--    `iprocesskpidashboard_` name prefix.
--
-- WHAT THIS SCRIPT CREATES (all in the existing `dbo` schema):
--   1. dbo.iprocesskpidashboard_dailykpi                 — table (one row per employee per day)
--   2. dbo.vw_iprocesskpidashboard_employee_latest_kpi   — view  (latest row per employee)
--   3. dbo.iprocesskpidashboard_ingestion_run_log        — table (audit: one row per file run)
--   4. dbo.iprocesskpidashboard_ingestion_rejects        — table (audit: rejected source rows)
--   5. Foreign key from the daily table to the CLIENT's employee master
--      (created ONLY if EmployeeMaster.ECode has a single-column PK/UNIQUE key
--       — see the note in STEP 4)
--
-- WHAT THIS SCRIPT DOES **NOT** DO — IMPORTANT:
--   * It does NOT create, alter, seed, or write to the employee master table
--     (`dbo.EmployeeMaster`). That table is CLIENT-OWNED and is assumed to
--     already exist. This script only REFERENCES it — a foreign key points at
--     it and the view joins to it. There is no CREATE TABLE, ALTER TABLE,
--     INSERT, UPDATE or DELETE against it anywhere.
--   * It does NOT create any login, user, or role, and grants no permissions.
--     Security principals are the DBA's to provision.
--   * It does NOT drop anything. It is additive and safe to re-run
--     (every object is guarded by an IF NOT EXISTS check).
--   * It contains NO application data.
--
-- CLIENT-CONFIRMED FACTS (2026-07-30) that this script relies on:
--   Database     : selected in SSMS  (the script has no USE statement)
--   Master table : dbo.EmployeeMaster   (must already exist; client-owned)
--   Columns used : ECode        NVARCHAR(10)  NOT NULL  -- the join/lookup key
--                  EmployeeName NVARCHAR(100) NULL      -- first name
--                  FatherName   NVARCHAR(50)  NULL      -- middle name
--                  LastName     VARCHAR(50)   NULL      -- note: VARCHAR
--   The master has many other columns (AutoID, CompanyID, DesignationID, ...).
--   We read ONLY the four above and ignore the rest.
--
--   PRIMARY KEY NOTE: the master's PK appears to be COMPOSITE — (ECode,
--   CompanyID). Our application only ever receives and looks up an ecode, so
--   the join and the lookup are on ECode alone. Two consequences:
--     * The foreign key in STEP 4 can only be created if ECode has a
--       single-column PK/UNIQUE key. SQL Server cannot reference part of a
--       composite key. The script detects this and SKIPS the FK rather than
--       failing — everything else still installs and the pipeline still
--       validates every ecode in application code.
--     * If the same ECode can repeat under different CompanyID values, a join
--       on ECode alone would return MORE THAN ONE row per employee. STEP 0d
--       checks the live data for this and warns. See that step.
--
--   The daily table's `ecode` column is typed NVARCHAR(10) to MATCH `ECode`
--   exactly. A type mismatch would block the foreign key and would also
--   degrade every join (implicit conversion prevents index seeks).
--
--   DISPLAY NAME: the master holds the name in THREE parts, so the view
--   composes them into a single `employee_name` for the application:
--        EmployeeName + FatherName + LastName
--   All three are NULLABLE, so the view uses CONCAT_WS to skip missing parts
--   without leaving double spaces or a stray leading/trailing space. See the
--   detailed note in STEP 5.
--
--   >> If the master table lives in a schema other than `dbo`, edit every
--      place marked  <<< SCHEMA >>>  below.
-- ============================================================================

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO


-- ============================================================================
-- STEP 0 — PRE-FLIGHT CHECKS (read-only; changes nothing)
-- Verifies the client-owned master table is shaped as expected.
-- ============================================================================
PRINT '=== STEP 0: pre-flight checks (read-only) ===';
GO

-- 0a. Does the client-owned master table exist?
--     It MUST already exist — this script never creates it. If it is missing,
--     stop immediately rather than emitting a cascade of confusing errors.
IF OBJECT_ID('dbo.EmployeeMaster', 'U') IS NULL   -- <<< SCHEMA >>>
BEGIN
    PRINT '';
    PRINT '*** BLOCKER *******************************************************';
    PRINT ' Master table dbo.EmployeeMaster was NOT found.';
    PRINT ' It must already exist - this script never creates it.';
    PRINT ' Confirm the exact table name and schema, then re-run.';
    PRINT ' Nothing has been created. Execution stops here.';
    PRINT '*******************************************************************';
    -- Stops the whole script in SSMS/sqlcmd, so the DBA sees this one clear
    -- message instead of a cascade of downstream "invalid object" errors.
    RAISERROR('Setup aborted: master table dbo.EmployeeMaster not found.', 16, 1);
    SET NOEXEC ON;
END
ELSE
    PRINT '  [OK]   master table dbo.EmployeeMaster found.';
GO

-- 0b. Report the master's actual column types, so any mismatch with our
--     assumptions (ECode NVARCHAR(10); the three name columns) is visible in
--     the output.
PRINT '  --- master columns as they actually exist on this server ---';
SELECT
    column_name  = c.name,
    data_type    = t.name,
    max_length   = CASE WHEN t.name LIKE 'n%char' THEN c.max_length / 2 ELSE c.max_length END,
    is_nullable  = c.is_nullable
FROM sys.columns c
JOIN sys.types   t ON t.user_type_id = c.user_type_id
WHERE c.object_id = OBJECT_ID('dbo.EmployeeMaster')   -- <<< SCHEMA >>>
ORDER BY c.column_id;
GO

-- 0c. Is ECode backed by a SINGLE-COLUMN PK/UNIQUE key?
--     This decides only whether the foreign key in STEP 4 can be created. It is
--     NOT fatal: the master's PK is expected to be composite (ECode,
--     CompanyID), in which case SQL Server cannot reference ECode alone. The
--     script then installs everything else and skips the FK.
--     Also reports the actual PK columns, so the DBA can see what was found.
IF OBJECT_ID('dbo.EmployeeMaster', 'U') IS NOT NULL   -- <<< SCHEMA >>>
BEGIN
    DECLARE @pk_cols NVARCHAR(500) = STUFF((
        SELECT ', ' + c.name
        FROM sys.indexes i
        JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
        JOIN sys.columns       c  ON c.object_id  = ic.object_id AND c.column_id = ic.column_id
        WHERE i.object_id = OBJECT_ID('dbo.EmployeeMaster')   -- <<< SCHEMA >>>
          AND i.is_primary_key = 1
        ORDER BY ic.key_ordinal
        FOR XML PATH('')), 1, 2, '');

    PRINT '  master PRIMARY KEY column(s): ' + ISNULL(@pk_cols, '(none)');

    IF EXISTS (
        SELECT 1
        FROM sys.indexes i
        JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
        JOIN sys.columns       c  ON c.object_id  = ic.object_id AND c.column_id = ic.column_id
        WHERE i.object_id = OBJECT_ID('dbo.EmployeeMaster')   -- <<< SCHEMA >>>
          AND (i.is_primary_key = 1 OR i.is_unique = 1)
          AND c.name = 'ECode'
          AND i.index_id > 0
          -- single-column key only: a composite key cannot back this FK
          AND (SELECT COUNT(*) FROM sys.index_columns x
               WHERE x.object_id = i.object_id AND x.index_id = i.index_id) = 1
    )
        PRINT '  [OK]   ECode has a single-column PK/UNIQUE key - the foreign key CAN be created.';
    ELSE
        PRINT '  [NOTE] ECode has no single-column PK/UNIQUE key (composite PK). The foreign key will be SKIPPED - see STEP 4. Everything else still installs.';
END
GO

-- 0d. DATA CHECK: does any ECode appear more than once?
--     The view joins on ECode alone (our application only ever knows an ecode).
--     If ECode repeats - e.g. the same employee code under two CompanyID
--     values - that join returns MORE THAN ONE row per employee and the
--     dashboard would show duplicates or the wrong person's name.
--     Read-only; reports only.
IF OBJECT_ID('dbo.EmployeeMaster', 'U') IS NOT NULL   -- <<< SCHEMA >>>
BEGIN
    DECLARE @dups INT;
    SELECT @dups = COUNT(*) FROM (
        SELECT ECode FROM dbo.EmployeeMaster   -- <<< SCHEMA >>>
        GROUP BY ECode HAVING COUNT(*) > 1
    ) d;

    IF @dups = 0
        PRINT '  [OK]   ECode is unique in the current data - a join on ECode returns one row per employee.';
    ELSE
    BEGIN
        PRINT '  [WARNING] ' + CAST(@dups AS VARCHAR(20)) + ' ECode value(s) appear MORE THAN ONCE in dbo.EmployeeMaster.';
        PRINT '            The dashboard view joins on ECode alone, so those employees would';
        PRINT '            return duplicate rows. This needs a decision before go-live:';
        PRINT '            either ECode must be unique, or the join needs an additional';
        PRINT '            column (e.g. CompanyID) that our application does not currently';
        PRINT '            receive. Please raise this with Acmetech.';
    END
END
GO

-- 0e. Confirm the three name columns the view composes actually exist. Without
--     this check a missing/renamed column would surface later as a confusing
--     "invalid column name" error while creating the view.
IF OBJECT_ID('dbo.EmployeeMaster', 'U') IS NOT NULL   -- <<< SCHEMA >>>
BEGIN
    DECLARE @missing NVARCHAR(200) = '';

    IF COL_LENGTH('dbo.EmployeeMaster', 'EmployeeName') IS NULL   -- <<< SCHEMA >>>
        SET @missing = @missing + 'EmployeeName ';
    IF COL_LENGTH('dbo.EmployeeMaster', 'FatherName') IS NULL     -- <<< SCHEMA >>>
        SET @missing = @missing + 'FatherName ';
    IF COL_LENGTH('dbo.EmployeeMaster', 'LastName') IS NULL       -- <<< SCHEMA >>>
        SET @missing = @missing + 'LastName ';

    IF @missing = ''
        PRINT '  [OK]   name columns present: EmployeeName, FatherName, LastName.';
    ELSE
    BEGIN
        PRINT '  [BLOCKER] missing name column(s): ' + @missing;
        RAISERROR('Setup aborted: expected name column(s) not found on dbo.EmployeeMaster. The view composes employee_name from EmployeeName + FatherName + LastName.', 16, 1);
        SET NOEXEC ON;
    END
END
GO


-- ============================================================================
-- STEP 1 — (no schema is created)
--
-- Per client instruction (2026-07-30) all objects are created in the EXISTING
-- `dbo` schema, alongside dbo.EmployeeMaster. No new schema is introduced.
-- Our objects are instead distinguished by the `iprocesskpidashboard_` name
-- prefix, so they are still easy to identify and grant on as a group.
-- ============================================================================
PRINT '=== STEP 1: no schema created (objects go in dbo, per client) ===';
GO


-- ============================================================================
-- STEP 2 — iprocesskpidashboard_dailykpi
--
-- One row per (ecode, updated_date), enforced by a UNIQUE constraint. A
-- same-day resubmission/correction UPDATEs that existing row rather than
-- inserting a second one.
--   created_on        : set once, never changes.
--   last_modified_on  : NULL on insert. Set ONLY when a re-upload actually
--                       changes a value — the pipeline compares the incoming
--                       row against the stored one and skips identical rows
--                       entirely. So a NULL here means "never corrected", and
--                       a timestamp means "corrected, then".
--
-- `employee_name` is deliberately NOT stored here — the employee's name has a
-- single source of truth in the client's master table, and the view below
-- joins to it. This prevents stale names on historical rows.
--
-- `ecode` is NVARCHAR(10) to exactly match EmployeeMaster.ECode.
-- ============================================================================
PRINT '=== STEP 2: table iprocesskpidashboard_dailykpi ===';
GO

IF OBJECT_ID('dbo.iprocesskpidashboard_dailykpi', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.iprocesskpidashboard_dailykpi (
        id                          BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT pk_iprocesskpidashboard_dailykpi PRIMARY KEY,

        -- NVARCHAR(10): matches EmployeeMaster.ECode exactly (type AND length).
        -- Must stay in step with the master - a width/type mismatch blocks the
        -- foreign key and forces an implicit conversion on every join.
        ecode                       NVARCHAR(10)    NOT NULL,

        updated_date                DATE            NOT NULL,
        cycle_start_date            DATE            NOT NULL,
        cycle_end_date              DATE            NOT NULL,

        insta_count                 INT             NOT NULL,
        bl_non_doctor_count         INT             NOT NULL,
        disbursement_count          INT             NOT NULL,
        disbursement_value_lakhs    DECIMAL(12,2)   NOT NULL,
        wirr_pct                    DECIMAL(5,2)    NOT NULL,
        incentive_per_lakh          SMALLINT        NOT NULL,
        incentive_accrued           DECIMAL(12,2)   NOT NULL,
        is_incentive_eligible       BIT             NOT NULL,

        -- Populated when the employee is NOT eligible; may also be present on
        -- eligible rows (confirmed from client sample data). Nullable.
        eligibility_criteria_cases  INT             NULL,
        eligibility_criteria_lakhs  INT             NULL,

        -- SYSDATETIME(), not SYSUTCDATETIME(): these columns are read directly
        -- in SSMS by the ops team, so they hold SERVER LOCAL time (IST). A UTC
        -- value in a DATETIME2 carries no offset to say so, and every reader
        -- would have to remember to convert it.
        created_on                  DATETIME2       NOT NULL
            CONSTRAINT df_daily_kpi_created_on  DEFAULT (SYSDATETIME()),
        -- NULL until the row is actually changed by a later re-upload, so
        -- "has this row ever been corrected?" is answerable with a single
        -- IS NOT NULL test. A default here would make every new row look
        -- modified at the moment it was created.
        last_modified_on            DATETIME2       NULL,

        CONSTRAINT uq_iprocesskpidashboard_dailykpi_ecode_date UNIQUE (ecode, updated_date)
    );
    PRINT '  created table dbo.iprocesskpidashboard_dailykpi';
END
ELSE
    PRINT '  table iprocesskpidashboard_dailykpi already exists - skipped';
GO

-- Supporting index for the "latest row per employee" lookup.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'ix_iprocesskpidashboard_dailykpi_ecode_date'
                 AND object_id = OBJECT_ID('dbo.iprocesskpidashboard_dailykpi'))
BEGIN
    CREATE INDEX ix_iprocesskpidashboard_dailykpi_ecode_date
        ON dbo.iprocesskpidashboard_dailykpi (ecode, updated_date DESC);
    PRINT '  created index ix_iprocesskpidashboard_dailykpi_ecode_date';
END
ELSE
    PRINT '  index ix_iprocesskpidashboard_dailykpi_ecode_date already exists - skipped';
GO


-- ============================================================================
-- STEP 3 — Ingestion audit tables
-- Internal to the ingestion pipeline; they record what each daily file run did
-- and why any row was rejected. No KPI data flows through them.
-- ============================================================================
PRINT '=== STEP 3: ingestion audit tables ===';
GO

IF OBJECT_ID('dbo.iprocesskpidashboard_ingestion_run_log', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.iprocesskpidashboard_ingestion_run_log (
        run_id              BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT pk_iprocesskpidashboard_ingestion_run_log PRIMARY KEY,
        source_file_name    NVARCHAR(260)   NOT NULL,
        -- Server local time (IST) — see the note on created_on above.
        started_on          DATETIME2       NOT NULL
            CONSTRAINT df_run_log_started DEFAULT (SYSDATETIME()),
        finished_on         DATETIME2       NULL,
        status              NVARCHAR(20)    NOT NULL
            -- 'no_file' records a day the job ran but the client had not
            -- uploaded a file. Without it the audit table would simply have no
            -- row for that day, making "job ran, nothing to load" impossible to
            -- distinguish from "job never ran".
            CONSTRAINT ck_run_log_status
                CHECK (status IN ('running','success','partial','failed','no_file')),
        rows_read           INT NOT NULL CONSTRAINT df_run_log_rows_read      DEFAULT (0),
        rows_inserted       INT NOT NULL CONSTRAINT df_run_log_rows_inserted  DEFAULT (0),
        rows_updated        INT NOT NULL CONSTRAINT df_run_log_rows_updated   DEFAULT (0),
        rows_unchanged      INT NOT NULL CONSTRAINT df_run_log_rows_unchanged DEFAULT (0),
        rows_rejected       INT NOT NULL CONSTRAINT df_run_log_rows_rejected  DEFAULT (0),
        error_summary       NVARCHAR(MAX)   NULL
    );
    PRINT '  created table dbo.iprocesskpidashboard_ingestion_run_log';
END
ELSE
    PRINT '  table iprocesskpidashboard_ingestion_run_log already exists - skipped';
GO

IF OBJECT_ID('dbo.iprocesskpidashboard_ingestion_rejects', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.iprocesskpidashboard_ingestion_rejects (
        reject_id           BIGINT IDENTITY(1,1) NOT NULL
            CONSTRAINT pk_iprocesskpidashboard_ingestion_rejects PRIMARY KEY,
        run_id              BIGINT          NOT NULL
            CONSTRAINT fk_rejects_run REFERENCES dbo.iprocesskpidashboard_ingestion_run_log (run_id),
        source_row_number   INT             NOT NULL,
        -- Deliberately WIDER than the master's ECode NVARCHAR(10): this column
        -- records the value AS IT APPEARED in the source file, including values
        -- that were rejected precisely because they were too long or malformed.
        -- Truncating here would hide the very defect being logged.
        ecode               NVARCHAR(50)    NULL,
        reason              NVARCHAR(500)   NOT NULL,
        raw_row_json        NVARCHAR(MAX)   NULL,
        -- Server local time (IST) — see the note on created_on above.
        created_on          DATETIME2       NOT NULL
            CONSTRAINT df_rejects_created_on DEFAULT (SYSDATETIME())
    );
    PRINT '  created table dbo.iprocesskpidashboard_ingestion_rejects';
END
ELSE
    PRINT '  table iprocesskpidashboard_ingestion_rejects already exists - skipped';
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'ix_rejects_run'
                 AND object_id = OBJECT_ID('dbo.iprocesskpidashboard_ingestion_rejects'))
BEGIN
    CREATE INDEX ix_rejects_run ON dbo.iprocesskpidashboard_ingestion_rejects (run_id);
    PRINT '  created index ix_rejects_run';
END
ELSE
    PRINT '  index ix_rejects_run already exists - skipped';
GO


-- ============================================================================
-- STEP 4 — RELATIONSHIP: daily KPI  ->  client employee master
--
-- Enforces that every KPI row belongs to a real employee in the client's
-- master table. The ingestion pipeline ALSO checks this in application code
-- (rejecting + logging unknown ecodes with a clear reason), so the constraint
-- is a database-level safety net, not the primary validation.
--
-- CONDITIONAL: the master's PK is expected to be COMPOSITE — (ECode,
-- CompanyID) — and SQL Server cannot create a foreign key that references only
-- part of a composite key (error 1776). This step therefore creates the FK ONLY
-- if ECode has a single-column PK/UNIQUE key, and otherwise SKIPS it with a
-- clear message. Skipping is SAFE: the ingestion pipeline already verifies
-- every ecode exists in the master before inserting, and rejects + logs any
-- that do not. The constraint is a database-level safety net, not the primary
-- validation.
--
-- To have the FK as well, the client's DBA would need to add a UNIQUE
-- constraint on ECode alone — which is only valid if ECode really is unique.
--
-- NOTE ON ON DELETE / ON UPDATE: deliberately omitted, i.e. NO ACTION. If a
-- row is ever deleted from the master while KPI rows reference it, the delete
-- is blocked rather than silently cascading away incentive history.
--
-- This is an ALTER on OUR table only. The client's master is not modified.
-- ============================================================================
PRINT '=== STEP 4: foreign key to client employee master ===';
GO

IF EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = 'fk_iprocesskpidashboard_dailykpi_employee')
    PRINT '  foreign key already exists - skipped';
ELSE IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes i
    JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
    JOIN sys.columns       c  ON c.object_id  = ic.object_id AND c.column_id = ic.column_id
    WHERE i.object_id = OBJECT_ID('dbo.EmployeeMaster')   -- <<< SCHEMA >>>
      AND (i.is_primary_key = 1 OR i.is_unique = 1)
      AND c.name = 'ECode'
      AND i.index_id > 0
      AND (SELECT COUNT(*) FROM sys.index_columns x
           WHERE x.object_id = i.object_id AND x.index_id = i.index_id) = 1
)
BEGIN
    PRINT '  [SKIPPED] EmployeeMaster.ECode has no single-column PRIMARY KEY/UNIQUE';
    PRINT '            key (the PK is composite), so SQL Server cannot create a';
    PRINT '            foreign key to it. This is expected and NOT an error.';
    PRINT '            Every other object is installed and the application works:';
    PRINT '            the ingestion pipeline validates each ecode against the';
    PRINT '            master before inserting, and rejects unknown codes.';
END
ELSE
BEGIN
    ALTER TABLE dbo.iprocesskpidashboard_dailykpi
        ADD CONSTRAINT fk_iprocesskpidashboard_dailykpi_employee
        FOREIGN KEY (ecode) REFERENCES dbo.EmployeeMaster (ECode);   -- <<< SCHEMA >>>
    PRINT '  created foreign key -> dbo.EmployeeMaster (ECode)';
END
GO


-- ============================================================================
-- STEP 5 — vw_iprocesskpidashboard_employee_latest_kpi
--
-- Returns exactly ONE row per employee: their most recent daily record,
-- joined to the client's master table for the employee name.
--
-- This view is the ONLY object the dashboard API reads from. It never touches
-- iprocesskpidashboard_dailykpi directly (least-privilege).
--
-- ROW_NUMBER() picks the newest row per employee because an employee has one
-- row per DAY the client's file included them; this selects the latest date.
-- INNER JOIN is correct: the master is authoritative and always populated
-- before daily rows arrive, so a KPI row without a master entry should not
-- appear on the dashboard.
--
-- EMPLOYEE DISPLAY NAME (client-confirmed 2026-07-30)
-- The master stores the name in three separate, all-NULLABLE columns:
--        EmployeeName (first)  +  FatherName (middle)  +  LastName
-- The view composes them into one `employee_name` so the application keeps a
-- single field and needs no name-assembly logic of its own.
--
-- CONCAT_WS(' ', ...) is used deliberately, because it:
--   * SKIPS NULL parts entirely rather than turning the whole result into NULL
--     (which plain `a + ' ' + b` would do), and
--   * inserts the separator only BETWEEN present values, so a missing middle
--     name yields "Bharti Korpe", not "Bharti  Korpe" with a double space, and
--     no leading/trailing space is produced.
--
-- NULLIF(LTRIM(RTRIM(...)), '') wraps each part so that a column containing
-- only spaces is treated as absent. CONCAT_WS skips NULLs but NOT empty
-- strings, so without this an all-blank column would still contribute a
-- separator and reintroduce the double space.
--
-- If every part is NULL/blank the result is an empty string, which is then
-- returned as the ecode instead - the dashboard must always show something
-- identifying rather than a blank header.
--
-- LastName is VARCHAR while the others are NVARCHAR; SQL Server promotes to
-- NVARCHAR in the concatenation, so the composed value is NVARCHAR. No
-- explicit CAST is required.
-- ============================================================================
PRINT '=== STEP 5: view vw_iprocesskpidashboard_employee_latest_kpi ===';
GO

CREATE OR ALTER VIEW dbo.vw_iprocesskpidashboard_employee_latest_kpi AS
WITH ranked AS (
    SELECT
        k.*,
        ROW_NUMBER() OVER (
            PARTITION BY k.ecode
            ORDER BY k.updated_date DESC, k.created_on DESC, k.id DESC
        ) AS rn
    FROM dbo.iprocesskpidashboard_dailykpi AS k
)
SELECT
    ranked.id,
    ranked.ecode,
    -- Employee name comes from the CLIENT's master table (single source of
    -- truth), composed from its three name parts. See the note above.
    -- Falls back to the ecode if all three parts are NULL/blank, so the
    -- dashboard never renders an empty name.
    COALESCE(
        NULLIF(
            CONCAT_WS(' ',
                NULLIF(LTRIM(RTRIM(m.EmployeeName)), ''),
                NULLIF(LTRIM(RTRIM(m.FatherName)),   ''),
                NULLIF(LTRIM(RTRIM(m.LastName)),     '')
            ),
        ''),
        ranked.ecode
    ) AS employee_name,
    ranked.updated_date,
    ranked.cycle_start_date,
    ranked.cycle_end_date,
    ranked.insta_count,
    ranked.bl_non_doctor_count,
    ranked.disbursement_count,
    ranked.disbursement_value_lakhs,
    ranked.wirr_pct,
    ranked.incentive_per_lakh,
    ranked.incentive_accrued,
    ranked.is_incentive_eligible,
    ranked.eligibility_criteria_cases,
    ranked.eligibility_criteria_lakhs,
    ranked.created_on,
    ranked.last_modified_on
FROM ranked
INNER JOIN dbo.EmployeeMaster AS m               -- <<< SCHEMA >>>
    ON m.ECode = ranked.ecode
WHERE ranked.rn = 1;
GO

PRINT '  created/updated view dbo.vw_iprocesskpidashboard_employee_latest_kpi';
GO


-- ============================================================================
-- STEP 6 — VERIFICATION (read-only summary of what now exists)
-- ============================================================================
PRINT '';
PRINT '=== STEP 6: verification ===';
GO

-- Objects are identified by the `iprocesskpidashboard_` name prefix, since they
-- now live in `dbo` alongside the client's own objects rather than in a
-- separate schema.
SELECT object_type = 'TABLE', object_name = s.name + '.' + t.name
FROM sys.tables t JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE t.name LIKE 'iprocesskpidashboard[_]%'
UNION ALL
SELECT 'VIEW', s.name + '.' + v.name
FROM sys.views v JOIN sys.schemas s ON s.schema_id = v.schema_id
WHERE v.name LIKE 'vw[_]iprocesskpidashboard[_]%'
UNION ALL
SELECT 'FOREIGN KEY', fk.name FROM sys.foreign_keys fk
WHERE fk.name = 'fk_iprocesskpidashboard_dailykpi_employee'
ORDER BY object_type, object_name;
GO

-- Confirm the view is queryable end to end (returns 0 rows until data loads).
BEGIN TRY
    DECLARE @n INT;
    SELECT @n = COUNT(*) FROM dbo.vw_iprocesskpidashboard_employee_latest_kpi;
    PRINT '  [OK] view is queryable. Current row count: ' + CAST(@n AS VARCHAR(20));
END TRY
BEGIN CATCH
    PRINT '  [FAIL] view could not be queried: ' + ERROR_MESSAGE();
END CATCH
GO

PRINT '';
PRINT '=== SETUP COMPLETE ===';
PRINT 'Review the output above. Expected objects:';
PRINT '  tables : iprocesskpidashboard_dailykpi,'
PRINT '           iprocesskpidashboard_ingestion_run_log,'
PRINT '           iprocesskpidashboard_ingestion_rejects';
PRINT '  view   : vw_iprocesskpidashboard_employee_latest_kpi';
PRINT '  fk     : fk_iprocesskpidashboard_dailykpi_employee -> dbo.EmployeeMaster';
PRINT '           (only if ECode has a single-column PK/UNIQUE key - see STEP 4.';
PRINT '            If it was SKIPPED that is expected, not an error.)';
PRINT '';
PRINT 'The client-owned master table (dbo.EmployeeMaster) was NOT created or';
PRINT 'modified by this script - it is only referenced and joined to.';
PRINT '';
PRINT 'No logins, users, roles or permissions were created by this script.';
PRINT 'The application logins and their grants are provisioned separately by';
PRINT 'the DBA - Acmetech will supply the required permission list.';
GO

-- Clear the abort switch set by Step 0a, so the session is left in a normal
-- state whether or not the script aborted early.
SET NOEXEC OFF;
GO
