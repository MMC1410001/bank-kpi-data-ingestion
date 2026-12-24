"""
Per-row datatype and range validation. A row failing any check is rejected in
full with one combined reason and never reaches the daily table. No KPI value is
computed here — only parsed and range-checked as received.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date, datetime


@dataclass
class ValidationResult:
    ok: bool
    cleaned: dict = field(default_factory=dict)
    errors: list[str] = field(default_factory=list)


# Some source systems write a literal 'Null' into a cell rather than leaving it
# empty. Treated as blank so a stray placeholder does not reject a valid row.
_NULLISH = {"", "null", "nan", "na", "n/a", "none", "-"}


def _is_blank(value) -> bool:
    """True if a cell value should be treated as empty/absent."""
    if value is None:
        return True
    if isinstance(value, str) and value.strip().lower() in _NULLISH:
        return True
    return False


def _require(raw: dict, key: str, errors: list[str]) -> str | None:
    value = raw.get(key)
    if _is_blank(value):
        errors.append(f"{key}: missing required value")
        return None
    return str(value).strip()


def _parse_int(raw_value: str | None, key: str, errors: list[str], *, min_value: int | None = None, max_value: int | None = None) -> int | None:
    if raw_value is None:
        return None
    try:
        value = int(float(raw_value))  # tolerates "2.0"-style Excel cell values
    except (TypeError, ValueError):
        errors.append(f"{key}: '{raw_value}' is not a valid integer")
        return None
    if min_value is not None and value < min_value:
        errors.append(f"{key}: {value} is below minimum {min_value}")
    if max_value is not None and value > max_value:
        errors.append(f"{key}: {value} exceeds maximum {max_value}")
    return value


def _parse_decimal(raw_value: str | None, key: str, errors: list[str], *, min_value: float | None = None, max_value: float | None = None) -> float | None:
    if raw_value is None:
        return None
    try:
        value = float(raw_value)
    except (TypeError, ValueError):
        errors.append(f"{key}: '{raw_value}' is not a valid decimal number")
        return None
    if min_value is not None and value < min_value:
        errors.append(f"{key}: {value} is below minimum {min_value}")
    if max_value is not None and value > max_value:
        errors.append(f"{key}: {value} exceeds maximum {max_value}")
    return round(value, 2)


def _parse_date(raw_value, key: str, errors: list[str]) -> date | None:
    """Takes the raw cell value so native Excel date cells work directly, with a
    fallback to common string formats."""
    if raw_value is None or (isinstance(raw_value, str) and not raw_value.strip()):
        errors.append(f"{key}: missing required value")
        return None
    # Native Excel datetime/date cells (openpyxl returns these for date-typed cells).
    if isinstance(raw_value, datetime):
        return raw_value.date()
    if isinstance(raw_value, date):
        return raw_value
    text = str(raw_value).strip()
    for fmt in ("%d-%b-%Y", "%Y-%m-%d", "%d/%m/%Y", "%Y-%m-%d %H:%M:%S", "%d-%m-%Y"):
        try:
            return datetime.strptime(text, fmt).date()
        except ValueError:
            continue
    errors.append(f"{key}: '{raw_value}' is not a recognized date (expected DD-MMM-YYYY)")
    return None


def _parse_bool(raw_value: str | None, key: str, errors: list[str]) -> bool | None:
    if raw_value is None:
        return None
    normalized = str(raw_value).strip().lower()
    if normalized in ("yes", "y", "true", "1"):
        return True
    if normalized in ("no", "n", "false", "0"):
        return False
    errors.append(f"{key}: '{raw_value}' is not a recognized Yes/No value")
    return None


def validate_row(raw: dict) -> ValidationResult:
    """`raw` maps column name -> Excel cell value. Returns the cleaned, typed
    values ready for upsert, or the reasons the row was rejected."""
    errors: list[str] = []
    cleaned: dict = {}

    ecode = _require(raw, "ecode", errors)
    cleaned["ecode"] = ecode

    employee_name = _require(raw, "employee_name", errors)
    cleaned["employee_name"] = employee_name

    cleaned["updated_date"] = _parse_date(raw.get("updated_date"), "updated_date", errors)
    cleaned["cycle_start_date"] = _parse_date(raw.get("cycle_start_date"), "cycle_start_date", errors)
    cleaned["cycle_end_date"] = _parse_date(raw.get("cycle_end_date"), "cycle_end_date", errors)

    cleaned["insta_count"] = _parse_int(_require(raw, "insta_count", errors), "insta_count", errors, min_value=0)
    cleaned["bl_non_doctor_count"] = _parse_int(_require(raw, "bl_non_doctor_count", errors), "bl_non_doctor_count", errors, min_value=0)
    cleaned["disbursement_count"] = _parse_int(_require(raw, "disbursement_count", errors), "disbursement_count", errors, min_value=0)
    cleaned["disbursement_value_lakhs"] = _parse_decimal(_require(raw, "disbursement_value_lakhs", errors), "disbursement_value_lakhs", errors, min_value=0)
    cleaned["wirr_pct"] = _parse_decimal(_require(raw, "wirr_pct", errors), "wirr_pct", errors, min_value=0, max_value=20)
    cleaned["incentive_per_lakh"] = _parse_int(_require(raw, "incentive_per_lakh", errors), "incentive_per_lakh", errors, min_value=0, max_value=600)
    cleaned["incentive_accrued"] = _parse_decimal(_require(raw, "incentive_accrued", errors), "incentive_accrued", errors, min_value=0)

    is_eligible = _parse_bool(_require(raw, "is_incentive_eligible", errors), "is_incentive_eligible", errors)
    cleaned["is_incentive_eligible"] = is_eligible

    # Required when NOT eligible (the UI shows the criteria line only then).
    # Optional when eligible: the client's real files do sometimes carry values
    # on eligible rows, so accept and store rather than reject.
    def _parse_optional_int(key: str) -> int | None:
        raw_value = raw.get(key)
        if _is_blank(raw_value):  # empty OR a null-ish placeholder ('Null', etc.)
            return None
        return _parse_int(str(raw_value).strip(), key, errors, min_value=0)

    if is_eligible is False:
        cleaned["eligibility_criteria_cases"] = _parse_int(
            _require(raw, "eligibility_criteria_cases", errors), "eligibility_criteria_cases", errors, min_value=0
        )
        cleaned["eligibility_criteria_lakhs"] = _parse_int(
            _require(raw, "eligibility_criteria_lakhs", errors), "eligibility_criteria_lakhs", errors, min_value=0
        )
    else:
        cleaned["eligibility_criteria_cases"] = _parse_optional_int("eligibility_criteria_cases")
        cleaned["eligibility_criteria_lakhs"] = _parse_optional_int("eligibility_criteria_lakhs")

    if cleaned.get("cycle_start_date") and cleaned.get("cycle_end_date"):
        if cleaned["cycle_start_date"] > cleaned["cycle_end_date"]:
            errors.append("cycle_start_date is after cycle_end_date")

    return ValidationResult(ok=not errors, cleaned=cleaned, errors=errors)
