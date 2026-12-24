"""
Ingestion configuration — folder paths and DB connection settings.

Env-driven so the same script runs unchanged on any host. No poller: the script
processes what sits in INCOMING_DIR and exits; the trigger is external.
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

from dotenv import load_dotenv


def _repo_root() -> Path:
    """Repo root, working both from source and as a PyInstaller-frozen exe.

    When frozen, `__file__` points inside PyInstaller's temp unpack dir, so use
    the directory containing the exe instead — `.env` and the default data/log
    folders must resolve next to the deployed binary.
    """
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent.parent


_REPO_ROOT = _repo_root()

# Local-dev convenience; does not override variables already set by the host.
load_dotenv(_REPO_ROOT / ".env")

# Scanned for incoming .xlsx files, which are read in place and never moved.
# `or` rather than a dict default, so a blank env value falls back instead of
# resolving to an empty path.
_DATA_ROOT = Path(os.environ.get("INGESTION_DATA_ROOT") or (_REPO_ROOT / "data_files"))

INCOMING_DIR = Path(os.environ.get("INGESTION_INCOMING_DIR") or (_DATA_ROOT / "incoming"))

LOG_DIR = Path(os.environ.get("INGESTION_LOG_DIR") or (_REPO_ROOT / "logs"))
LOG_FILE = LOG_DIR / "ingestion.log"

# --- Client-owned employee master: READ-ONLY, never written to --------------
# Name and column differ per environment, so both are configurable. Set
# explicitly rather than relying on MSSQL's case-insensitive default collation,
# so a case-sensitive collation still works.
#
# Interpolated into SQL (identifiers cannot be parameterized) from trusted
# server-side config only, and validated by _safe_identifier() in db.py.
MASTER_TABLE = os.environ.get("INGESTION_MASTER_TABLE") or "dbo.EmployeeMaster"
MASTER_ECODE_COLUMN = os.environ.get("INGESTION_MASTER_ECODE_COLUMN") or "ECode"

# --- Our own tables (created by db/kpi_dashboard_schema_setup.sql) ------------
# Configurable for the same reason as the master. The client asked for no
# separate schema, so these live in `dbo` with an `iprocesskpidashboard_` prefix
# — and the defaults below match that, so a deployment that forgets these four
# env vars still targets the right tables instead of failing on objects that do
# not exist. Validated by _safe_identifier() the same way.
DAILY_KPI_TABLE = (
    os.environ.get("INGESTION_DAILY_KPI_TABLE")
    or "dbo.iprocesskpidashboard_dailykpi"
)
RUN_LOG_TABLE = (
    os.environ.get("INGESTION_RUN_LOG_TABLE")
    or "dbo.iprocesskpidashboard_ingestion_run_log"
)
REJECTS_TABLE = (
    os.environ.get("INGESTION_REJECTS_TABLE")
    or "dbo.iprocesskpidashboard_ingestion_rejects"
)

# MSSQL_PORT is opt-in: set it only when the instance listens on a fixed TCP
# port. Leave unset for a local default instance with only shared memory/named
# pipes. A named instance ignores it and uses the SQL Browser service.
MSSQL_HOST = os.environ.get("MSSQL_HOST", "localhost")
MSSQL_PORT = os.environ.get("MSSQL_PORT")  # None unless explicitly set
MSSQL_DATABASE = os.environ.get("MSSQL_DATABASE", "incentive_kpi_db")
MSSQL_USER = os.environ.get("MSSQL_USER")
MSSQL_PASSWORD = os.environ.get("MSSQL_PASSWORD")
MSSQL_ODBC_DRIVER = os.environ.get("MSSQL_ODBC_DRIVER", "ODBC Driver 18 for SQL Server")

# Set explicitly, not left to the driver default: Driver 18 defaults to yes but
# Driver 17 to no, and a driver swap must not silently disable encryption.
MSSQL_ENCRYPT = os.environ.get("MSSQL_ENCRYPT", "yes")

# `yes` skips cert validation — fine for a local self-signed instance, but it
# still encrypts while remaining MITM-able. Production needs `no` + a CA cert.
# Leave MSSQL_USER unset for Windows auth; set it to use a SQL login.
MSSQL_TRUST_SERVER_CERTIFICATE = os.environ.get("MSSQL_TRUST_SERVER_CERTIFICATE", "yes")


class IncomingDirError(Exception):
    """Raised when the configured incoming directory is missing/invalid."""


def ensure_output_folders() -> None:
    """Create the folders we own (just the log dir). The INCOMING directory is
    deliberately NOT created — see validate_incoming_dir."""
    for d in (LOG_DIR,):
        d.mkdir(parents=True, exist_ok=True)


def validate_incoming_dir() -> None:
    """Verify the incoming directory exists. Never creates it: auto-creating
    would mask a misconfigured path or unavailable mount as "no files found"."""
    if not INCOMING_DIR.exists():
        raise IncomingDirError(
            f"Incoming directory does not exist: {INCOMING_DIR} "
            f"(set INGESTION_DATA_ROOT in backend/.env, or create the folder). "
            f"It is deliberately NOT auto-created."
        )
    if not INCOMING_DIR.is_dir():
        raise IncomingDirError(f"Incoming path exists but is not a directory: {INCOMING_DIR}")


def build_connection_string() -> str:
    # Named instance: use as-is (SQL Browser resolves the port). Plain host:
    # append ",port" only if MSSQL_PORT is set.
    if "\\" in MSSQL_HOST or not MSSQL_PORT:
        server = MSSQL_HOST
    else:
        server = f"{MSSQL_HOST},{MSSQL_PORT}"
    base = (
        f"DRIVER={{{MSSQL_ODBC_DRIVER}}};"
        f"SERVER={server};"
        f"DATABASE={MSSQL_DATABASE};"
        f"Encrypt={MSSQL_ENCRYPT};"
        f"TrustServerCertificate={MSSQL_TRUST_SERVER_CERTIFICATE};"
    )
    if MSSQL_USER:
        return base + f"UID={MSSQL_USER};PWD={MSSQL_PASSWORD};"
    return base + "Trusted_Connection=yes;"
