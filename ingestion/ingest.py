"""
Ingestion entry point: `python -m ingestion.ingest`. Run by an external
scheduler (SQL Server Agent / Task Scheduler); no in-process poller.

Each run processes ONE file from INCOMING_DIR, selected by the DD-MM-YYYY date
in its filename — which the client sets to match `updated_date` inside the rows.
By default it looks for YESTERDAY's date, since the file for a given day is
produced after that day ends.

Selecting on the filename rather than st_mtime is deliberate: mtime records when
the file was last written, so a copy, a re-save or a restore all change it,
which could skip a genuinely new file or accept a stale one.

    python -m ingestion.ingest                       # yesterday's file
    python -m ingestion.ingest --date 16-08-2026      # a specific date
    python -m ingestion.ingest --file corrected.xlsx  # a specific file

Files are read in place and never moved. Re-running is harmless because the
upsert is idempotent.

Every row is validated independently — a bad row is rejected and logged without
stopping the rest of the file. Run status is 'success', 'partial' (some
rejects), 'failed' (nothing handled) or 'no_file'.
"""
from __future__ import annotations

import argparse
import logging
import re
import sys
from datetime import date, timedelta
from logging.handlers import RotatingFileHandler
from pathlib import Path

from . import config, db
from .excel_reader import read_rows
from .validate import validate_row

logger = logging.getLogger("ingestion")


def _setup_console_logging() -> None:
    """Console logging, available before any folder is touched, so an early
    failure is reported without creating folders under a possibly-bad root."""
    logger.setLevel(logging.INFO)
    if any(isinstance(h, logging.StreamHandler) for h in logger.handlers):
        return
    console_handler = logging.StreamHandler(sys.stdout)
    console_handler.setFormatter(logging.Formatter("%(levelname)s %(message)s"))
    logger.addHandler(console_handler)


def _add_file_logging() -> None:
    """Rotating file handler, added only after the incoming dir is validated so
    the log is never written under a misconfigured data root."""
    if any(isinstance(h, RotatingFileHandler) for h in logger.handlers):
        return
    file_handler = RotatingFileHandler(config.LOG_FILE, maxBytes=5_000_000, backupCount=5, encoding="utf-8")
    file_handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    logger.addHandler(file_handler)


def _process_file(conn, file_path: Path) -> None:
    run_id = db.start_run(conn, file_path.name)
    logger.info("run %s: started for file %s", run_id, file_path.name)

    rows_read = 0
    rows_inserted = 0
    rows_updated = 0
    rows_unchanged = 0
    rows_rejected = 0

    try:
        raw_rows = read_rows(file_path)
        rows_read = len(raw_rows)

        # Validate up front so each row is checked exactly once, and so the set
        # of updated_date values is known before the write loop starts.
        validated = [(raw, validate_row(raw)) for raw in raw_rows]

        # Two one-off reads, each replacing a per-row query: the master's ecode
        # list, and the stored rows for the dates this file covers. Neither
        # changes mid-run — we are the only writer, and the master is read-only
        # to us — so one read serves the whole file. Both degrade to the original
        # per-row lookups if they fail, so they are optimizations only and cannot
        # change which rows are accepted.
        known_ecodes = db.load_known_ecodes(conn)
        existing_rows = db.load_existing_rows(
            conn,
            {r.cleaned.get("updated_date") for _, r in validated if r.ok},
        )

        for raw_row, result in validated:
            source_row_number = raw_row.get("_source_row_number", -1)

            if not result.ok:
                reason = "; ".join(result.errors)
                logger.warning("run %s: row %s rejected: %s", run_id, source_row_number, reason)
                db.log_reject(conn, run_id, source_row_number, raw_row.get("ecode"), reason, raw_row)
                rows_rejected += 1
                continue

            ecode = result.cleaned["ecode"]
            # Master-side gate: existence in the client-owned master is the
            # only check (their master has no module-eligibility flag).
            in_master = (
                ecode in known_ecodes
                if known_ecodes is not None
                else db.ecode_exists(conn, ecode)
            )
            if not in_master:
                reason = f"ecode '{ecode}' not found in {config.MASTER_TABLE}"
                logger.warning("run %s: row %s rejected: %s", run_id, source_row_number, reason)
                db.log_reject(conn, run_id, source_row_number, ecode, reason, raw_row)
                rows_rejected += 1
                continue

            outcome = db.upsert_daily_kpi(conn, result.cleaned, existing_rows)
            if outcome == "inserted":
                rows_inserted += 1
            elif outcome == "updated":
                rows_updated += 1
            else:  # "unchanged" — matched an existing row exactly; no write
                rows_unchanged += 1

        # Inserted, updated and unchanged are all successful outcomes; only a
        # file where nothing was handled counts as failed.
        rows_handled = rows_inserted + rows_updated + rows_unchanged
        if rows_handled == 0 and rows_read > 0:
            status = "failed"
        elif rows_rejected > 0:
            status = "partial"
        else:
            status = "success"

        db.finish_run(
            conn,
            run_id,
            status=status,
            rows_read=rows_read,
            rows_inserted=rows_inserted,
            rows_updated=rows_updated,
            rows_unchanged=rows_unchanged,
            rows_rejected=rows_rejected,
        )
        logger.info(
            "run %s: finished status=%s read=%d inserted=%d updated=%d unchanged=%d rejected=%d",
            run_id, status, rows_read, rows_inserted, rows_updated, rows_unchanged, rows_rejected,
        )
        # File is intentionally left in place — not moved or deleted.

    except Exception as exc:  # file-level failure (unreadable, DB error, etc.)
        logger.exception("run %s: file-level failure", run_id)
        db.finish_run(
            conn,
            run_id,
            status="failed",
            rows_read=rows_read,
            rows_inserted=rows_inserted,
            rows_updated=rows_updated,
            rows_unchanged=rows_unchanged,
            rows_rejected=rows_rejected,
            error_summary=str(exc),
        )
        # File left in place on failure too, so it can be inspected/re-run.


# The agreed filename convention, matched in full:  incentive_kpi_DD-MM-YYYY.xlsx
#
# Anchored deliberately. Matching the date anywhere in the name would also accept
# "copy of incentive_kpi_16-08-2026.xlsx" or "kpi_backup_16-08-2026.xlsx", and
# with two candidates for the same date the newest by mtime would win — so a
# stray copy left in the folder could be loaded instead of the real file.
_FILENAME_RE = re.compile(r"^incentive_kpi_(\d{2})-(\d{2})-(\d{4})$", re.IGNORECASE)

# Just the date, for parsing the --date argument.
_DATE_ARG_RE = re.compile(r"(\d{2})-(\d{2})-(\d{4})")


def filename_date(path: Path) -> date | None:
    """The date of a file following the agreed convention, else None.

    None means "not one of ours" — a wrong prefix, a wrong date format, or an
    impossible date such as 31-02-2026 — and the file is skipped.
    """
    match = _FILENAME_RE.fullmatch(path.stem)
    if not match:
        return None
    day, month, year = (int(g) for g in match.groups())
    try:
        return date(year, month, day)
    except ValueError:
        return None  # e.g. 31-02-2026


def target_date(today: date | None = None) -> date:
    """The date whose file this run should process: yesterday.

    The client's file for a given day is produced afterwards, so the 11:00 run
    picks up the previous day's data. The filename date matches `updated_date`
    inside the rows (client-confirmed), which is what makes the filename a
    reliable selector.
    """
    return (today or date.today()) - timedelta(days=1)


def select_file_for_date(directory: Path, wanted: date) -> Path | None:
    """The .xlsx whose filename date is `wanted`, or None.

    Selects on the FILENAME, not st_mtime. mtime records when the file was last
    written, which a copy, a re-save, a restore or a `git pull` all change — so
    it could skip a genuinely new file or accept a stale one. The filename is
    set by whoever produced the data and survives every transfer mechanism.

    Excel lock/temp files ("~$name.xlsx") are skipped. If more than one file
    carries the same date the newest by mtime wins, so a corrected re-upload
    supersedes the original.
    """
    candidates: list[tuple[float, Path]] = []
    for path in directory.glob("*.xlsx"):
        if path.name.startswith("~$"):
            continue  # Excel lock/temp file
        if filename_date(path) == wanted:
            candidates.append((path.stat().st_mtime, path))
    if not candidates:
        return None
    candidates.sort(key=lambda t: (t[0], t[1].name))
    return candidates[-1][1]


def _log_near_misses(directory: Path, wanted: date) -> None:
    """List what IS present when nothing matches.

    A no-match run exits 0 by design, so without this a filename-format change
    on the client's side would look identical to a quiet day — and could go
    unnoticed for a long time.
    """
    others = [p.name for p in directory.glob("*.xlsx") if not p.name.startswith("~$")]
    if others:
        logger.warning(
            "no file named incentive_kpi_%s.xlsx, but %d .xlsx present: %s",
            wanted.strftime("%d-%m-%Y"), len(others), ", ".join(sorted(others)[:10]),
        )


def _parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="python -m ingestion.ingest",
        description=(
            "Load one daily KPI file into the database. With no arguments, "
            "processes the file whose filename date is YESTERDAY."
        ),
    )
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--file",
        metavar="NAME",
        help=(
            "Process this file instead of selecting by date. A bare filename is "
            "resolved inside the incoming folder; an absolute path is used as "
            "given. For reprocessing a correction or a run that failed."
        ),
    )
    group.add_argument(
        "--date",
        metavar="DD-MM-YYYY",
        help="Process the file for this date instead of yesterday.",
    )
    return parser.parse_args(argv)


def _resolve_target(args: argparse.Namespace) -> tuple[Path | None, str]:
    """The file to process and a human label for the run log."""
    if args.file:
        path = Path(args.file)
        if not path.is_absolute():
            path = config.INCOMING_DIR / path
        if not path.is_file():
            logger.error("file not found: %s", path)
            raise SystemExit(2)
        return path, path.name

    if args.date:
        parsed = _DATE_ARG_RE.fullmatch(args.date)
        if not parsed:
            logger.error("--date must be DD-MM-YYYY, got %r", args.date)
            raise SystemExit(2)
        day, month, year = (int(g) for g in parsed.groups())
        try:
            wanted = date(year, month, day)
        except ValueError:
            logger.error("--date is not a real date: %r", args.date)
            raise SystemExit(2)
    else:
        wanted = target_date()

    return select_file_for_date(config.INCOMING_DIR, wanted), wanted.isoformat()


def main(argv: list[str] | None = None) -> None:
    args = _parse_args(argv)
    _setup_console_logging()

    # Validated before any output folder is created, so a bad data root never
    # fabricates folders.
    try:
        config.validate_incoming_dir()
    except config.IncomingDirError as exc:
        logger.error("%s", exc)
        raise SystemExit(2)

    config.ensure_output_folders()
    _add_file_logging()

    file_path, label = _resolve_target(args)

    if file_path is None:
        # A legitimate outcome (weekend, holiday, or simply no upload), so the
        # job still exits successfully rather than crying wolf every morning.
        # Still recorded in the run log: without a row, "ran and found nothing"
        # would be indistinguishable from "never ran".
        # Only the date-selection paths can land here — --file either resolves
        # to a real file or exits 2 above — so `label` is an ISO date.
        logger.info("no file dated %s found in %s", label, config.INCOMING_DIR)
        _log_near_misses(config.INCOMING_DIR, date.fromisoformat(label))
        try:
            conn = db.connect()
            try:
                run_id = db.start_run(conn, f"(no file for {label})")
                db.finish_run(
                    conn, run_id, status="no_file",
                    rows_read=0, rows_inserted=0, rows_updated=0,
                    rows_unchanged=0, rows_rejected=0,
                    error_summary=f"No .xlsx dated {label} in {config.INCOMING_DIR}",
                )
                logger.info("run %s: recorded status=no_file", run_id)
            finally:
                conn.close()
        except Exception:
            # Never fail the job over the audit row: the text log above is the
            # durable record, and a DB blip on a nothing-to-do day is not an alert.
            logger.warning("could not record the no_file run in the DB", exc_info=True)
        return

    logger.info("selected file for %s: %s", label, file_path.name)

    conn = db.connect()
    try:
        _process_file(conn, file_path)
    finally:
        conn.close()


if __name__ == "__main__":
    main()
