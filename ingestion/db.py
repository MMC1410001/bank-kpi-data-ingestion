"""
DB access for the ingestion pipeline. Writes only the daily KPI table
(INSERT/UPDATE, never DELETE) and reads, never writes, the client-owned employee
master — per the least-privilege grants.
"""
from __future__ import annotations

import json
import logging
import re
from datetime import date, datetime
from decimal import Decimal

import pyodbc

from . import config
from .config import build_connection_string

logger = logging.getLogger("ingestion")

# Identifiers cannot be query parameters, so configurable table names are
# interpolated. They come from server-side config, never user input or the Excel
# file, but are validated anyway so a malformed value cannot become injected SQL.
_IDENTIFIER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$")


def _table(value: str, setting_name: str) -> str:
    """Validated table name for interpolation into SQL."""
    return _safe_identifier(value, setting_name)


def _safe_identifier(value: str, setting_name: str) -> str:
    """Allow only `name` or `schema.name`; reject anything else outright."""
    if not _IDENTIFIER_RE.match(value or ""):
        raise ValueError(
            f"{setting_name} is not a valid SQL identifier: {value!r}. "
            "Expected 'table' or 'schema.table' (letters, digits, underscore)."
        )
    return value

# Columns compared to decide whether an existing daily row actually changed.
# Order matters: it defines both the SELECT and the comparison. `id`,
# `ecode`, `updated_date` (the key) and the audit timestamps are excluded.
_COMPARABLE_COLUMNS = (
    "cycle_start_date",
    "cycle_end_date",
    "insta_count",
    "bl_non_doctor_count",
    "disbursement_count",
    "disbursement_value_lakhs",
    "wirr_pct",
    "incentive_per_lakh",
    "incentive_accrued",
    "is_incentive_eligible",
    "eligibility_criteria_cases",
    "eligibility_criteria_lakhs",
)

# Both sides are quantized to this scale before comparison, so 12.5 (float from
# validation) and Decimal('12.50') (stored) compare equal rather than as a change.
_DECIMAL_SCALES = {
    "disbursement_value_lakhs": 2,
    "wirr_pct": 2,
    "incentive_accrued": 2,
}


def connect() -> pyodbc.Connection:
    return pyodbc.connect(build_connection_string(), autocommit=False)


def start_run(conn: pyodbc.Connection, source_file_name: str) -> int:
    cursor = conn.cursor()
    cursor.execute(
        f"""
        INSERT INTO {_table(config.RUN_LOG_TABLE, "INGESTION_RUN_LOG_TABLE")} (source_file_name, status)
        OUTPUT INSERTED.run_id
        VALUES (?, 'running')
        """,
        source_file_name,
    )
    run_id = cursor.fetchone()[0]
    conn.commit()
    return run_id


def finish_run(
    conn: pyodbc.Connection,
    run_id: int,
    *,
    status: str,
    rows_read: int,
    rows_inserted: int,
    rows_updated: int,
    rows_unchanged: int,
    rows_rejected: int,
    error_summary: str | None = None,
) -> None:
    cursor = conn.cursor()
    cursor.execute(
        f"""
        UPDATE {_table(config.RUN_LOG_TABLE, "INGESTION_RUN_LOG_TABLE")}
        SET finished_on = SYSDATETIME(),
            status = ?,
            rows_read = ?,
            rows_inserted = ?,
            rows_updated = ?,
            rows_unchanged = ?,
            rows_rejected = ?,
            error_summary = ?
        WHERE run_id = ?
        """,
        status,
        rows_read,
        rows_inserted,
        rows_updated,
        rows_unchanged,
        rows_rejected,
        error_summary,
        run_id,
    )
    conn.commit()


def ecode_exists(conn: pyodbc.Connection, ecode: str) -> bool:
    """True if the ecode exists in the client-owned master table.

    Existence is the ONLY master-side gate: module-eligibility gating was
    removed because the client's master has no such flag. Reinstate a second
    gate if a per-employee module-access column is ever confirmed.
    """
    table = _safe_identifier(config.MASTER_TABLE, "INGESTION_MASTER_TABLE")
    column = _safe_identifier(
        config.MASTER_ECODE_COLUMN, "INGESTION_MASTER_ECODE_COLUMN"
    )
    cursor = conn.cursor()
    # Identifiers interpolated (validated above); the VALUE stays parameterized.
    cursor.execute(f"SELECT 1 FROM {table} WHERE {column} = ?", ecode)
    return cursor.fetchone() is not None


def load_known_ecodes(conn: pyodbc.Connection) -> set[str] | None:
    """Every ecode in the client-owned master, as a set, in one query.

    Replaces a per-row ecode_exists() call: the master is read-only to us and
    does not change mid-run, so one read serves the whole file instead of ~1,900
    round trips.

    Returns None if the read fails, which the caller treats as "no snapshot" and
    falls back to per-row lookups — so this is a pure optimization.
    """
    table = _safe_identifier(config.MASTER_TABLE, "INGESTION_MASTER_TABLE")
    column = _safe_identifier(
        config.MASTER_ECODE_COLUMN, "INGESTION_MASTER_ECODE_COLUMN"
    )
    try:
        cursor = conn.cursor()
        cursor.execute(f"SELECT {column} FROM {table} WHERE {column} IS NOT NULL")
        # Trimmed because a CHAR/NCHAR master column is space-padded, which would
        # never match the trimmed value validate.py produces.
        known = {str(r[0]).strip() for r in cursor.fetchall()}
        logger.info("master snapshot: %s ecode(s) in %s", len(known), config.MASTER_TABLE)
        return known
    except Exception:
        logger.warning(
            "could not snapshot the employee master; falling back to per-row lookups",
            exc_info=True,
        )
        return None


def log_reject(conn: pyodbc.Connection, run_id: int, source_row_number: int, ecode: str | None, reason: str, raw_row: dict) -> None:
    cursor = conn.cursor()
    cursor.execute(
        f"""
        INSERT INTO {_table(config.REJECTS_TABLE, "INGESTION_REJECTS_TABLE")}
            (run_id, source_row_number, ecode, reason, raw_row_json)
        VALUES (?, ?, ?, ?, ?)
        """,
        run_id,
        source_row_number,
        ecode,
        reason,
        json.dumps(_json_safe(raw_row), default=str),
    )
    conn.commit()


def _json_safe(raw_row: dict) -> dict:
    return {k: (v.isoformat() if isinstance(v, date) else v) for k, v in raw_row.items() if not k.startswith("_")}


def _norm(column: str, value):
    """Canonicalize for comparison, so the stored form (pyodbc driver types) and
    the incoming form (validated Python types) compare correctly."""
    if value is None:
        return None
    if column in _DECIMAL_SCALES:
        # Quantize both sides identically (e.g. -> Decimal('12.50')).
        quantum = Decimal(1).scaleb(-_DECIMAL_SCALES[column])  # 2 -> Decimal('0.01')
        return Decimal(str(value)).quantize(quantum)
    if column == "is_incentive_eligible":
        return bool(value)
    if isinstance(value, datetime):
        return value.date()
    return value


def _row_matches_existing(incoming: dict, existing: dict) -> bool:
    """True if every comparable column is equal after normalization."""
    for column in _COMPARABLE_COLUMNS:
        if _norm(column, incoming[column]) != _norm(column, existing[column]):
            return False
    return True


def load_existing_rows(conn: pyodbc.Connection, updated_dates) -> dict | None:
    """Snapshot the stored rows for the given updated_date values, in one query.

    Keyed on (ecode, updated_date) — the same pair as the table's UNIQUE
    constraint — so a file spanning more than one date is handled correctly.

    Exists to avoid a per-row SELECT: upsert_daily_kpi() would otherwise ask the
    database "does this row exist?" once for every row in the file. On a
    re-upload where nothing changed, that was ~1,800 round trips to discover
    that no write was needed; now it is one.

    Returns None if the read fails, which upsert_daily_kpi() treats as "no
    snapshot" and falls back to its per-row SELECT. Returning {} instead would be
    a bug: an empty dict means "no rows exist for these dates", so every row
    would be treated as new and the INSERTs would collide with the UNIQUE
    constraint.
    """
    dates = sorted({d for d in updated_dates if d is not None})
    if not dates:
        return {}

    table = _table(config.DAILY_KPI_TABLE, "INGESTION_DAILY_KPI_TABLE")
    placeholders = ", ".join("?" for _ in dates)
    try:
        cursor = conn.cursor()
        cursor.execute(
            f"""
            SELECT ecode, updated_date, id, {', '.join(_COMPARABLE_COLUMNS)}
            FROM {table}
            WHERE updated_date IN ({placeholders})
            """,
            *dates,
        )
        snapshot = {}
        for record in cursor.fetchall():
            ecode, updated_date, row_id = record[0], record[1], record[2]
            if isinstance(updated_date, datetime):
                updated_date = updated_date.date()
            snapshot[(ecode, updated_date)] = (
                row_id,
                dict(zip(_COMPARABLE_COLUMNS, record[3:])),
            )
        logger.info(
            "snapshot: %s existing row(s) for %s",
            len(snapshot), ", ".join(d.isoformat() for d in dates),
        )
        return snapshot
    except Exception:
        logger.warning(
            "could not snapshot existing rows; falling back to per-row lookups",
            exc_info=True,
        )
        return None


def upsert_daily_kpi(
    conn: pyodbc.Connection, row: dict, snapshot: dict | None = None
) -> str:
    """UPDATE-in-place upsert on (ecode, updated_date): a same-day resubmission
    corrects the existing row rather than inserting a second one.

    Returns 'inserted', 'updated' or 'unchanged'. 'unchanged' issues no write, so
    last_modified_on means "when the data actually changed", not "when a file
    last mentioned this row". employee_name is not stored here — the view joins
    to master for it.

    `snapshot` is the optional result of load_existing_rows(). When supplied it
    replaces the per-row SELECT entirely — a miss is taken to mean the row does
    not exist, which holds because this pipeline is the only writer to the table
    and never runs concurrently with itself (one scheduled job, one step). If
    that ever changed, a stale miss would hit the UNIQUE constraint and reject
    that single row, which the caller already logs — it cannot corrupt data or
    stop the file.

    Writes stay one-per-row with one transaction each, so a failure on one row
    leaves earlier rows committed and rejects that row alone.
    """
    cursor = conn.cursor()

    if snapshot is not None:
        hit = snapshot.get((row["ecode"], row["updated_date"]))
        existing_row = (
            [hit[0], *(hit[1][c] for c in _COMPARABLE_COLUMNS)] if hit else None
        )
    else:
        cursor.execute(
            f"""
            SELECT id, {', '.join(_COMPARABLE_COLUMNS)}
            FROM {_table(config.DAILY_KPI_TABLE, "INGESTION_DAILY_KPI_TABLE")}
            WHERE ecode = ? AND updated_date = ?
            """,
            row["ecode"],
            row["updated_date"],
        )
        existing_row = cursor.fetchone()

    if existing_row is None:
        cursor.execute(
            f"""
            INSERT INTO {_table(config.DAILY_KPI_TABLE, "INGESTION_DAILY_KPI_TABLE")}
                (ecode, updated_date, cycle_start_date, cycle_end_date,
                 insta_count, bl_non_doctor_count, disbursement_count,
                 disbursement_value_lakhs, wirr_pct, incentive_per_lakh,
                 incentive_accrued, is_incentive_eligible,
                 eligibility_criteria_cases, eligibility_criteria_lakhs)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            row["ecode"],
            row["updated_date"],
            row["cycle_start_date"],
            row["cycle_end_date"],
            row["insta_count"],
            row["bl_non_doctor_count"],
            row["disbursement_count"],
            row["disbursement_value_lakhs"],
            row["wirr_pct"],
            row["incentive_per_lakh"],
            row["incentive_accrued"],
            row["is_incentive_eligible"],
            row["eligibility_criteria_cases"],
            row["eligibility_criteria_lakhs"],
        )
        conn.commit()
        return "inserted"

    # Skip the write if every comparable column matches, so last_modified_on
    # only moves on a real change.
    existing_id = existing_row[0]
    existing = dict(zip(_COMPARABLE_COLUMNS, existing_row[1:]))
    if _row_matches_existing(row, existing):
        return "unchanged"

    cursor.execute(
        f"""
        UPDATE {_table(config.DAILY_KPI_TABLE, "INGESTION_DAILY_KPI_TABLE")}
        SET cycle_start_date = ?,
            cycle_end_date = ?,
            insta_count = ?,
            bl_non_doctor_count = ?,
            disbursement_count = ?,
            disbursement_value_lakhs = ?,
            wirr_pct = ?,
            incentive_per_lakh = ?,
            incentive_accrued = ?,
            is_incentive_eligible = ?,
            eligibility_criteria_cases = ?,
            eligibility_criteria_lakhs = ?,
            last_modified_on = SYSDATETIME()
        WHERE id = ?
        """,
        row["cycle_start_date"],
        row["cycle_end_date"],
        row["insta_count"],
        row["bl_non_doctor_count"],
        row["disbursement_count"],
        row["disbursement_value_lakhs"],
        row["wirr_pct"],
        row["incentive_per_lakh"],
        row["incentive_accrued"],
        row["is_incentive_eligible"],
        row["eligibility_criteria_cases"],
        row["eligibility_criteria_lakhs"],
        existing_id,
    )
    conn.commit()
    return "updated"
