@echo off
REM ============================================================
REM Build the self-contained ingestion executable (Windows).
REM
REM Produces  dist\acmebank_ingest.exe  — a single file with no external
REM Python dependency. Deploy that exe together with a matching .env into
REM one folder on the DB server (e.g. D:\acmebank_ingestion\), and point the
REM SQL Server Agent job's CmdExec step at the exe.
REM
REM Prereq: run from the backend venv with PyInstaller installed
REM   .venv\Scripts\python -m pip install pyinstaller
REM ============================================================

cd /d "%~dp0"

".venv\Scripts\python.exe" -m PyInstaller --onefile --name acmebank_ingest ^
  --hidden-import pyodbc --hidden-import openpyxl --hidden-import dotenv ^
  --collect-submodules openpyxl ^
  ingest_entry.py

echo.
echo Built dist\acmebank_ingest.exe
echo Deploy it with a matching .env in the same folder on the DB server.
