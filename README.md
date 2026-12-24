# acmebank-kpi-ingestion

> **Sanitised reference implementation.** This is a public copy of a private client project. Client, product and people names, hosts, keys and all data are replaced with made-up values; no client data, screenshots or source files are included. Git history starts fresh.


Daily data-ingestion pipeline for the **ACMEBANK Incentive KPI Dashboard**. Reads
the client's daily Excel file and loads it into MSSQL, where the API
(`acmebank-kpi-backend`) reads it for display. Part of the AcmeHR platform
(Acmetech Technologies).

Companion repos: [`acmebank-kpi-backend`](../acmebank-kpi-backend) (API),
[`acmebank-kpi-frontend`](../acmebank-kpi-frontend) (UI).

## Where it runs
On the **DB server** (Windows Server 2022 + SQL Server 2022), scheduled by **SQL
Server Agent** (running the source Python under a Credential + Proxy account).
It is a batch job: it runs once, processes the current file, and exits — there
is no long-running service and no in-process poller.

## What it does
1. Looks in `INGESTION_INCOMING_DIR` for the one file named
   **`incentive_kpi_DD-MM-YYYY.xlsx`**, where the date is **yesterday's** — the
   client's file for a given day is produced after that day ends. The date in
   the name matches `updated_date` inside the rows. Everything else is ignored;
   files are read in place and never moved or deleted.

   Matched on the **filename**, not the file's modified-time: mtime records when
   a file was last written, so copying, re-saving or restoring it would either
   skip a genuinely new file or re-process an old one. The pattern is anchored to
   the whole name, so `copy of incentive_kpi_...xlsx` and
   `incentive_kpi_... (1).xlsx` are not candidates.

   Two overrides for manual runs, forwarded through `run_ingestion.bat`:
   ```
   run_ingestion.bat --date 16-08-2026      # a different date, same name check
   run_ingestion.bat --file corrected.xlsx  # this file, bypassing the name check
   ```
2. Reads rows via `openpyxl`, mapping flexible client header spellings to the
   canonical DB columns.
3. Validates each row against the KPI spec (datatypes/ranges). A bad row is
   rejected and logged **without halting the rest of the file**.
4. Upserts **one row per `(ecode, updated_date)`** into
   `dbo.iprocesskpidashboard_dailykpi` — a same-day corrected re-upload UPDATEs
   the existing row in place (unchanged rows write nothing). Verifies the
   `ecode` exists in the client-owned master (`dbo.EmployeeMaster`) first
   (SELECT-only; never writes to that table).
5. Logs a per-run summary + per-row rejects to DB audit tables, and technical
   detail to `logs/ingestion.log`.

Least-privilege DB grants: INSERT+UPDATE on
`dbo.iprocesskpidashboard_dailykpi` (no DELETE), SELECT-only on
`dbo.EmployeeMaster`.

## Stack
- Python 3.11+, pyodbc → MSSQL, openpyxl, python-dotenv

## Prerequisites
- Python 3.11+ (installed machine-wide, or run under a proxy account with venv
  access — the SQL Agent service account cannot reach a per-user Python)
- ODBC Driver 18 for SQL Server
- MSSQL schema applied — run `db/kpi_dashboard_schema_setup.sql`. One script,
  run once per environment: tables, indexes, the view, and grants. See
  `db/kpi_dashboard_schema_setup_INSTRUCTIONS.txt` for the walkthrough.

## Setup
```bash
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt
copy .env.example .env            # set MSSQL_* + INGESTION_INCOMING_DIR
```

## Run (manual / scheduled)
```bash
python -m ingestion.ingest        # or: run_ingestion.bat
```

Every `ecode` in the file must already exist in the employee master, or that row
is rejected. Master is **client-owned** and populated before the daily file
arrives — this pipeline only ever reads it. For a local database you must
therefore populate the master table yourself before the first run.

## Scheduling (production)
SQL Server Agent job step runs `run_ingestion.bat` under a Credential + Proxy.
See `db/create_ingestion_agent_job.sql` and `db/create_ingestion_agent_proxy.sql`
(the proxy account, not the Agent service account, is what can reach Python).

## Configuration (`.env` / real env vars)
| Var | Purpose | Default |
|---|---|---|
| `MSSQL_HOST` / `MSSQL_PORT` | DB host; port is opt-in | `localhost` / unset |
| `MSSQL_DATABASE` | database name | `incentive_kpi_db` |
| `MSSQL_USER` / `MSSQL_PASSWORD` | SQL login (blank = Windows/Trusted) | unset |
| `MSSQL_ODBC_DRIVER` | ODBC driver name | `ODBC Driver 18 for SQL Server` |
| `MSSQL_TRUST_SERVER_CERTIFICATE` | `no` in prod with a trusted cert | `yes` |
| `INGESTION_INCOMING_DIR` | folder scanned for the daily `.xlsx` | `<repo>/data_files/incoming` |
| `INGESTION_DATA_ROOT` / `INGESTION_LOG_DIR` | override data/log roots | `<repo>/data_files`, `<repo>/logs` |

The incoming dir must already exist — it is not auto-created (a missing path
fails loudly). See `.env.example` for full notes.

## Repo layout
```
ingestion/          pipeline package (config, db, excel_reader, ingest, validate)
ingest_entry.py     PyInstaller entry point (optional frozen-.exe fallback)
run_ingestion.bat   scheduler/manual runner (python -m ingestion.ingest)
build_ingest_exe.bat  builds the optional frozen .exe
db/                 schema DDL + SQL Agent job/proxy scripts
inspect_queries.sql read-only inspection queries
samples/            example client files (dev/test; gitignored)
```

## Security
Handles bank incentive data end to end. Least-privilege grants, no DELETE,
SELECT-only on the client master. Run a security review before committing.
