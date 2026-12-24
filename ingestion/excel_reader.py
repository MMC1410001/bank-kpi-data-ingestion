"""
Reads a daily incentive Excel file into raw row dicts keyed by DB column name.
Pure I/O and header mapping — validation and type coercion are validate.py's job.
"""
from __future__ import annotations

from pathlib import Path

import openpyxl

# Maps expected DB column name -> accepted header spellings in the source
# file (case-insensitive). Extend this if the client's file uses different
# header text than the schema's column names.
_HEADER_ALIASES: dict[str, tuple[str, ...]] = {
    "ecode": ("ecode", "user_id", "employee_code", "employee code"),
    "employee_name": ("employee_name", "user_name", "employee name"),
    "updated_date": ("updated_date", "updated date"),
    "cycle_start_date": ("cycle_start_date", "cycle start date"),
    "cycle_end_date": ("cycle_end_date", "cycle end date"),
    "insta_count": ("insta_count", "insta count"),
    "bl_non_doctor_count": ("bl_non_doctor_count", "bl - non doctor count", "bl non doctor count"),
    "disbursement_count": ("disbursement_count", "disbursement count"),
    "disbursement_value_lakhs": ("disbursement_value_lakhs", "disbursement value lakhs", "disbursement value (lakhs)"),
    "wirr_pct": ("wirr_pct", "wirr", "wirr %"),
    "incentive_per_lakh": ("incentive_per_lakh", "incentive per lakh", "incentive / lakh"),
    "incentive_accrued": ("incentive_accrued", "incentive accrued"),
    "is_incentive_eligible": ("is_incentive_eligible", "eligible_flag", "eligible for incentive", "incentive eligible"),
    "eligibility_criteria_cases": ("eligibility_criteria_cases", "num_eligibility_criteria", "eligibility criteria cases"),
    "eligibility_criteria_lakhs": ("eligibility_criteria_lakhs", "eligibility_amount_lakhs", "eligibility criteria lakhs"),
}


def _normalize(header: str) -> str:
    return " ".join(str(header).strip().lower().split())


def _build_column_index(header_row: tuple) -> dict[str, int]:
    """Map DB column name -> 0-based cell index in this file's header row."""
    normalized_headers = [_normalize(h) if h is not None else "" for h in header_row]
    column_index: dict[str, int] = {}
    for db_column, aliases in _HEADER_ALIASES.items():
        for alias in aliases:
            if alias in normalized_headers:
                column_index[db_column] = normalized_headers.index(alias)
                break
    return column_index


def read_rows(file_path: Path) -> list[dict]:
    """One dict per data row, keyed by DB column name. Columns absent from the
    file simply do not appear, and validate.py flags them as missing.

    `_source_row_number` is the Excel row number, so an error message matches
    what a human sees in the file.
    """
    workbook = openpyxl.load_workbook(file_path, read_only=True, data_only=True)
    sheet = workbook.worksheets[0]

    rows_iter = sheet.iter_rows(values_only=True)
    try:
        header_row = next(rows_iter)
    except StopIteration:
        workbook.close()
        return []

    column_index = _build_column_index(header_row)

    rows: list[dict] = []
    for excel_row_number, row in enumerate(rows_iter, start=2):  # row 1 was the header
        if row is None or all(cell is None for cell in row):
            continue  # skip fully blank rows
        record = {db_column: row[idx] if idx < len(row) else None for db_column, idx in column_index.items()}
        record["_source_row_number"] = excel_row_number
        rows.append(record)

    workbook.close()
    return rows
