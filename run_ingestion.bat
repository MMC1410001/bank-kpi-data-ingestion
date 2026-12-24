@echo off
REM ============================================================
REM ACMEBANK KPI Dashboard - ingestion runner (Windows)
REM
REM Runs the Python ingestion pipeline once: it picks the file named
REM incentive_kpi_DD-MM-YYYY.xlsx for YESTERDAY's date from the configured
REM incoming folder (INGESTION_INCOMING_DIR in .env), processes it, and exits.
REM
REM Used by:
REM   - SQL Server Agent job step (scheduled daily run) - see
REM     db/create_ingestion_agent_job.sql,
REM   - Windows Task Scheduler (alternative scheduler), and
REM   - manual re-runs ("a new file arrived, process it now"):
REM         double-click this file, or run it from a terminal.
REM
REM Keeping the command in one .bat means every trigger runs the pipeline
REM identically, and the path lives in exactly one place.
REM ============================================================

REM cd to this script's own folder (repo root) so "ingestion" imports as a package.
cd /d "%~dp0"

REM Use the venv Python (NOT system python) - deps live in the venv.
REM
REM Accepts either folder name: some checkouts use "venv", others ".venv".
REM Hardcoding one meant the .bat failed with "The system cannot find the path
REM specified" (exit code 3) on a server using the other - and as a SQL Agent
REM CmdExec step that surfaces only as an exit code, with no hint of the cause.
set "PY="
if exist ".venv\Scripts\python.exe" set "PY=.venv\Scripts\python.exe"
if not defined PY if exist "venv\Scripts\python.exe" set "PY=venv\Scripts\python.exe"

if not defined PY goto :no_venv

REM %* forwards any arguments through, so the same .bat serves the scheduled
REM run and a manual reprocess:
REM     run_ingestion.bat                        -> yesterday's file
REM     run_ingestion.bat --date 16-08-2026      -> a specific date
REM     run_ingestion.bat --file corrected.xlsx  -> a specific file
"%PY%" -m ingestion.ingest %*

REM Exit code from Python is preserved so Task Scheduler can flag failures.
exit /b %ERRORLEVEL%

:no_venv
echo ERROR: no virtual environment found under "%CD%".
echo        Expected .venv\Scripts\python.exe or venv\Scripts\python.exe
echo        Create one with:  python -m venv .venv
exit /b 3
