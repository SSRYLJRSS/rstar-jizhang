#!/usr/bin/env python3
# Shared deterministic confirmation/replay/receipt engine for fixed legacy
# Rstar adapters. Pure Python 3.8+ standard library, zero network, zero
# subprocess, zero float; source files are read-only and never modified.

import hashlib
import json
import os
import re
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402

ADAPTER_PLAN_SCHEMA = "rstar-adapter-plan.v1"
ADAPTER_CONFIRM_SCHEMA = "rstar-adapter-confirmation.v1"
ADAPTER_RECEIPT_SCHEMA = "rstar-adapter-receipt.v1"

CONFIRMATION_SNAPSHOT_FILENAME = "rstar-adapter-confirmation.v1.json"
CONTEXT_SNAPSHOT_FILENAME = "book-context.v1.json"
RECEIPT_FILENAME = "rstar-adapter-receipt.v1.json"

CANCEL_CHOICE = "取消并停在待确认"
CONFIRMATION_METHODS = ("interactive_confirm", "manual_edit")
MAX_CONFIRMATION_BYTES = 4 * 1024 * 1024
HEX64_RE = re.compile(r"^[0-9a-f]{64}$", re.ASCII)


class _DuplicateKey(Exception):
    pass


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def canonical_json_bytes(obj):
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")


def plan_hash(plan):
    return sha256_hex(canonical_json_bytes(plan))


def failure(errors):
    return {
        "ok": False,
        "mode": "strict_context",
        "deliverable": False,
        "errors": errors,
    }


def json_line(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")


def error_exit_code(code):
    if code.startswith("context_"):
        return 2
    if code in (
        "unsupported_extension",
        "adapter_unsupported_xls",
        "output_conflicts_input",
        "source_unreadable",
        "adapter_confirmation_unreadable",
        "io_error",
    ):
        return 2
    return 1


def usage_text():
    return (
        "usage: convert_rstar_legacy_<csv|xlsx>.py preview --source <src> --context <book-context.v1.json> [--version <v>]\n"
        "       convert_rstar_legacy_<csv|xlsx>.py confirm --source <src> --context <book-context.v1.json> --out <confirmed.json> [--version <v>]\n"
        "       convert_rstar_legacy_<csv|xlsx>.py run --source <src> --confirmed <confirmed.json> --context <book-context.v1.json> --out <out.csv|out.xlsx> [--receipt-dir <dir>] [--version <v>]\n"
        "       convert_rstar_legacy_<csv|xlsx>.py verify --source <src> --confirmed <confirmed.json> --context <book-context.v1.json> --artifact <out.csv|out.xlsx> [--receipt-dir <dir>] [--version <v>]\n"
    )


def _parse_args(argv):
    if not argv:
        return None, "missing subcommand"
    command = argv[0]
    if command in ("-h", "--help"):
        return "HELP", None
    if command not in ("preview", "confirm", "run", "verify"):
        return None, "unknown subcommand"
    opts = {
        "command": command,
        "source": None,
        "confirmed": None,
        "context": None,
        "out": None,
        "artifact": None,
        "receipt_dir": None,
        "version": None,
    }
    allowed = {
        "preview": ("source", "context", "version"),
        "confirm": ("source", "context", "out", "version"),
        "run": ("source", "confirmed", "context", "out", "receipt_dir", "version"),
        "verify": ("source", "confirmed", "context", "artifact", "receipt_dir", "version"),
    }[command]
    index = 1
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        if not arg.startswith("--"):
            return None, "unexpected positional argument"
        key = arg[2:].replace("-", "_")
        if key not in allowed:
            return None, "unknown option " + arg
        if index + 1 >= len(argv):
            return None, "missing value for " + arg
        if opts[key] is not None:
            return None, "duplicate option " + arg
        opts[key] = argv[index + 1]
        index += 2
    return opts, None


def read_raw_file(path, max_bytes, unreadable_code, too_large_code=None):
    if not isinstance(path, str) or path == "" or not os.path.isfile(path):
        raise lc.LedgerIOError(unreadable_code, "file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(max_bytes + 1)
    except OSError:
        raise lc.LedgerIOError(unreadable_code, "file cannot be read")
    if len(raw) > max_bytes:
        raise lc.LedgerIOError(too_large_code or "file_too_large", "file exceeds size limit")
    return raw


def write_bytes_atomic(path, raw):
    parent = os.path.dirname(os.path.abspath(path)) or "."
    if not os.path.isdir(parent):
        os.makedirs(parent)
    tmp_path = None
    try:
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".rstar-adapter-", suffix=".part", dir=parent)
        os.close(tmp_fd)
        with open(tmp_path, "wb") as handle:
            handle.write(raw)
        os.replace(tmp_path, path)
        tmp_path = None
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass


def _parse_strict_json(raw, max_bytes, code):
    if len(raw) > max_bytes:
        raise lc.LedgerIOError(code, "JSON file exceeds size limit")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise lc.LedgerIOError(code, "JSON file must be strict UTF-8")
    try:
        return json.loads(text, object_pairs_hook=_pairs, parse_constant=_reject_constant)
    except _DuplicateKey:
        raise lc.LedgerIOError(code, "JSON contains duplicate key")
    except (ValueError, TypeError, RecursionError):
        raise lc.LedgerIOError(code, "JSON must be strict UTF-8 JSON")


def _pairs(items):
    obj = {}
    for key, value in items:
        if key in obj:
            raise _DuplicateKey()
        obj[key] = value
    return obj


def _reject_constant(_token):
    raise ValueError("invalid_constant")


def load_context(path):
    if not isinstance(path, str) or path == "" or not os.path.isfile(path):
        raise lc.LedgerIOError("context_unreadable", "ledger context file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(lc.BOOK_CONTEXT_MAX_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("context_unreadable", "ledger context file cannot be read")
    if len(raw) > lc.BOOK_CONTEXT_MAX_BYTES:
        raise lc.LedgerIOError("context_unreadable", "ledger context file exceeds size limit")
    ctx = lc.parse_strict_context_bytes(raw)
    return ctx, raw


def load_confirmation(path):
    if not isinstance(path, str) or path == "" or not os.path.isfile(path):
        raise lc.LedgerIOError("adapter_confirmation_unreadable", "confirmed adapter file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_CONFIRMATION_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("adapter_confirmation_unreadable", "confirmed adapter file cannot be read")
    if len(raw) > MAX_CONFIRMATION_BYTES:
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter file exceeds size limit")
    return _parse_strict_json(raw, MAX_CONFIRMATION_BYTES, "adapter_confirmation_invalid"), raw


def _validate_plan_items(items):
    if not isinstance(items, list):
        raise lc.LedgerIOError("adapter_plan_invalid", "confirmations must be an array")
    seen = set()
    for item in items:
        if not isinstance(item, dict):
            raise lc.LedgerIOError("adapter_plan_invalid", "confirmation item must be an object")
        for key in ("id", "topic", "question", "candidates", "draft_choice"):
            if key not in item:
                raise lc.LedgerIOError("adapter_plan_invalid", "confirmation item missing required field")
        allowed = {"id", "topic", "question", "candidates", "draft_choice", "value_prompts"}
        for key in item:
            if key not in allowed:
                raise lc.LedgerIOError("adapter_plan_invalid", "confirmation item has unknown field")
        for key in ("id", "topic", "question", "draft_choice"):
            if not isinstance(item.get(key), str) or not item[key].strip():
                raise lc.LedgerIOError("adapter_plan_invalid", "confirmation text fields must be non-empty strings")
        if item["id"] in seen:
            raise lc.LedgerIOError("adapter_plan_invalid", "confirmation ids must be unique")
        seen.add(item["id"])
        candidates = item.get("candidates")
        if not isinstance(candidates, list) or len(candidates) == 0:
            raise lc.LedgerIOError("adapter_plan_invalid", "confirmation candidates must be a non-empty array")
        seen_choices = set()
        for candidate in candidates:
            if not isinstance(candidate, str) or not candidate.strip() or candidate in seen_choices:
                raise lc.LedgerIOError("adapter_plan_invalid", "confirmation candidates must be unique non-empty strings")
            seen_choices.add(candidate)
        if item["draft_choice"] not in seen_choices:
            raise lc.LedgerIOError("adapter_plan_invalid", "confirmation draft_choice must be a candidate")
        prompts = item.get("value_prompts")
        if prompts is not None:
            if not isinstance(prompts, dict):
                raise lc.LedgerIOError("adapter_plan_invalid", "confirmation value_prompts must be an object")
            for choice, specs in prompts.items():
                if choice not in seen_choices:
                    raise lc.LedgerIOError("adapter_plan_invalid", "value_prompts choice must be a candidate")
                if not isinstance(specs, list) or len(specs) == 0:
                    raise lc.LedgerIOError("adapter_plan_invalid", "value_prompts entries must be non-empty arrays")
                seen_keys = set()
                for spec in specs:
                    if not isinstance(spec, dict) or set(spec.keys()) != {"key", "prompt"}:
                        raise lc.LedgerIOError("adapter_plan_invalid", "value prompt requires exactly key and prompt")
                    if not isinstance(spec["key"], str) or not spec["key"].strip() or spec["key"] in seen_keys:
                        raise lc.LedgerIOError("adapter_plan_invalid", "value prompt keys must be unique non-empty strings")
                    if not isinstance(spec["prompt"], str) or not spec["prompt"].strip():
                        raise lc.LedgerIOError("adapter_plan_invalid", "value prompt text must be non-empty")
                    seen_keys.add(spec["key"])


def finalize_plan(adapter, fields, source_raw, context_raw, ledger_ctx):
    confirmations = fields.get("confirmations", [])
    _validate_plan_items(confirmations)
    plan = {
        "schema": ADAPTER_PLAN_SCHEMA,
        "adapter_id": adapter.ADAPTER_ID,
        "adapter_version": adapter.ADAPTER_VERSION,
        "source_version": fields["source_version"],
        "header_sha256": fields["header_sha256"],
        "source_file_sha256": sha256_hex(source_raw),
        "context_sha256": sha256_hex(context_raw),
        "input_data_rows": fields["input_data_rows"],
        "legacy_columns": list(fields.get("legacy_columns", [])),
        "confirmations": confirmations,
    }
    return plan, sha256_hex(canonical_json_bytes(plan))


def _read_input_line():
    try:
        return input()
    except EOFError:
        raise lc.LedgerIOError("confirmation_aborted", "confirmation input ended")


def _print_plan_summary(adapter, state, plan, include_rows=True):
    sys.stdout.write("Fixed legacy adapter preview (local only; do not upload real data):\n")
    sys.stdout.write("  adapter_id: %s\n" % plan["adapter_id"])
    sys.stdout.write("  adapter_version: %s\n" % plan["adapter_version"])
    sys.stdout.write("  source_version: %s\n" % plan["source_version"])
    sys.stdout.write("  header_sha256: %s\n" % plan["header_sha256"])
    sys.stdout.write("  source_file_sha256: %s\n" % plan["source_file_sha256"])
    sys.stdout.write("  context_sha256: %s\n" % plan["context_sha256"])
    sys.stdout.write("  input_data_rows: %d\n" % plan["input_data_rows"])
    legacy_columns = plan.get("legacy_columns", [])
    sys.stdout.write("  legacy_columns: %s\n" % (", ".join(legacy_columns) if legacy_columns else "(none)"))
    for line in state.get("preview_lines", []):
        sys.stdout.write("  %s\n" % line)
    confirmations = plan["confirmations"]
    sys.stdout.write("  confirmations (%d):\n" % len(confirmations))
    if not confirmations:
        sys.stdout.write("    (none)\n")
    for index, item in enumerate(confirmations):
        sys.stdout.write("    [%d] id=%s topic=%s\n" % (index + 1, item["id"], item["topic"]))
        sys.stdout.write("        question: %s\n" % item["question"])
        sys.stdout.write(
            "        candidates: "
            + " | ".join(
                "%d=%s" % (choice_index + 1, candidate)
                for choice_index, candidate in enumerate(item["candidates"])
            )
            + "\n"
        )
        sys.stdout.write("        draft_choice: %s\n" % item["draft_choice"])
    if include_rows:
        preview_rows = state.get("preview_rows", [])
        sys.stdout.write("  source rows (first 20 of %d):\n" % len(preview_rows))
        for label, cells in preview_rows[:20]:
            sys.stdout.write("    source %s: %s\n" % (label, json.dumps(cells, ensure_ascii=False)))


def _interactive_confirm(plan):
    resolutions = []
    items = plan["confirmations"]
    for index, item in enumerate(items):
        sys.stdout.write(
            "Resolve confirmation %d/%d [%s] topic=%s\n" % (index + 1, len(items), item["id"], item["topic"])
        )
        sys.stdout.write("  question: %s\n" % item["question"])
        for choice_index, candidate in enumerate(item["candidates"]):
            sys.stdout.write("  %d. %s\n" % (choice_index + 1, candidate))
        sys.stdout.write("  draft_choice: %s\n" % item["draft_choice"])
        sys.stdout.write("Choose candidate (number or exact text): ")
        sys.stdout.flush()
        answer = _read_input_line().strip()
        sys.stdout.write("\n")
        if answer.isdigit():
            number = int(answer, 10)
            if number < 1 or number > len(item["candidates"]):
                raise lc.LedgerIOError("confirmation_aborted", "confirmation choice number is out of range")
            choice = item["candidates"][number - 1]
        elif answer in item["candidates"]:
            choice = answer
        else:
            raise lc.LedgerIOError("confirmation_aborted", "confirmation choice is not a listed candidate")
        if choice == CANCEL_CHOICE:
            raise lc.LedgerIOError("needs_user_confirmation", "user did not confirm the fixed adapter rule")
        resolution = {"id": item["id"], "choice": choice}
        prompts = item.get("value_prompts", {})
        if choice in prompts:
            values = {}
            for spec in prompts[choice]:
                sys.stdout.write(spec["prompt"] + " ")
                sys.stdout.flush()
                value = _read_input_line().strip()
                sys.stdout.write("\n")
                if value == "" or "\x00" in value:
                    raise lc.LedgerIOError("confirmation_value_invalid", "required confirmation value is empty or invalid")
                values[spec["key"]] = value
            resolution["values"] = values
        resolutions.append(resolution)
    sys.stdout.write("Type CONFIRM to write the confirmed adapter plan: ")
    sys.stdout.flush()
    answer = _read_input_line().strip()
    sys.stdout.write("\n")
    if answer != "CONFIRM":
        raise lc.LedgerIOError("confirmation_aborted", "user did not confirm adapter plan")
    return resolutions


def _validate_confirmation(adapter, plan, confirmation, source_raw, context_raw):
    if not isinstance(confirmation, dict):
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter file must be a JSON object")
    expected_keys = {
        "schema",
        "status",
        "adapter_id",
        "adapter_version",
        "source_version",
        "header_sha256",
        "source_file_sha256",
        "context_sha256",
        "draft_plan_sha256",
        "confirmed_by",
        "method",
        "resolutions",
    }
    if set(confirmation.keys()) != expected_keys:
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter file fields are invalid")
    if confirmation.get("schema") != ADAPTER_CONFIRM_SCHEMA:
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter file schema is invalid")
    if confirmation.get("status") != "confirmed":
        raise lc.LedgerIOError("adapter_not_confirmed", "adapter plan is not confirmed")
    for key in ("adapter_id", "adapter_version", "source_version", "confirmed_by"):
        value = confirmation.get(key)
        if not isinstance(value, str) or not value.strip():
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter metadata is incomplete")
    if confirmation.get("method") not in CONFIRMATION_METHODS:
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation method is invalid")
    for key in ("header_sha256", "source_file_sha256", "context_sha256", "draft_plan_sha256"):
        value = confirmation.get(key)
        if not isinstance(value, str) or not HEX64_RE.match(value):
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed adapter hash fields must be 64 lowercase hex")
    if confirmation.get("adapter_id") != adapter.ADAPTER_ID or confirmation.get("adapter_version") != adapter.ADAPTER_VERSION:
        raise lc.LedgerIOError("adapter_version_mismatch", "confirmed adapter metadata does not match this adapter")
    if confirmation.get("source_version") != plan["source_version"]:
        raise lc.LedgerIOError("adapter_version_mismatch", "confirmed source version does not match detected source version")
    if confirmation.get("header_sha256") != plan["header_sha256"]:
        raise lc.LedgerIOError("adapter_header_mismatch", "confirmed header fingerprint differs from source header")
    if (
        confirmation.get("source_file_sha256") != plan["source_file_sha256"]
        or confirmation.get("context_sha256") != plan["context_sha256"]
        or confirmation.get("draft_plan_sha256") != plan_hash(plan)
    ):
        raise lc.LedgerIOError("adapter_confirmation_mismatch", "confirmation hashes do not match current source/context/plan")
    resolutions = confirmation.get("resolutions")
    if not isinstance(resolutions, list):
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmations resolutions must be an array")
    items_by_id = dict((item["id"], item) for item in plan["confirmations"])
    if len(resolutions) != len(items_by_id):
        raise lc.LedgerIOError("adapter_confirmation_mismatch", "confirmations resolutions do not cover every confirmation item")
    seen = set()
    for resolution in resolutions:
        if not isinstance(resolution, dict):
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation resolution must be an object")
        if "id" not in resolution or "choice" not in resolution:
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation resolution requires id and choice")
        allowed = {"id", "choice", "values"}
        if any(key not in allowed for key in resolution.keys()):
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation resolution has unknown field")
        resolution_id = resolution.get("id")
        choice = resolution.get("choice")
        if not isinstance(resolution_id, str) or resolution_id not in items_by_id or resolution_id in seen:
            raise lc.LedgerIOError("adapter_confirmation_mismatch", "confirmation resolution id is unknown or duplicated")
        if not isinstance(choice, str) or choice not in items_by_id[resolution_id]["candidates"]:
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation choice is not one of the listed candidates")
        if choice == CANCEL_CHOICE:
            raise lc.LedgerIOError("adapter_not_confirmed", "confirmation resolution cancelled generation")
        item = items_by_id[resolution_id]
        prompts = item.get("value_prompts", {})
        if choice in prompts:
            values = resolution.get("values")
            expected_value_keys = set(spec["key"] for spec in prompts[choice])
            if not isinstance(values, dict) or set(values.keys()) != expected_value_keys:
                raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation values do not match required value fields")
            for key, value in values.items():
                if not isinstance(value, str) or not value.strip() or "\x00" in value:
                    raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation values must be non-empty strings")
        elif "values" in resolution:
            raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmation choice does not accept values")
        seen.add(resolution_id)
    if seen != set(items_by_id.keys()):
        raise lc.LedgerIOError("adapter_confirmation_mismatch", "confirmation resolutions do not cover every confirmation item")
    return resolutions


def _build_confirmation(plan, resolutions):
    return {
        "schema": ADAPTER_CONFIRM_SCHEMA,
        "status": "confirmed",
        "adapter_id": plan["adapter_id"],
        "adapter_version": plan["adapter_version"],
        "source_version": plan["source_version"],
        "header_sha256": plan["header_sha256"],
        "source_file_sha256": plan["source_file_sha256"],
        "context_sha256": plan["context_sha256"],
        "draft_plan_sha256": plan_hash(plan),
        "confirmed_by": "local_user",
        "method": "interactive_confirm",
        "resolutions": resolutions,
    }


def format_from_output_path(path):
    lower = path.lower()
    if lower.endswith(".csv"):
        return "csv"
    if lower.endswith(".xlsx"):
        return "xlsx"
    raise lc.LedgerIOError("unsupported_extension", "output artifact must be .csv or .xlsx")


def encode_output(rows, out_format):
    if out_format == "csv":
        return lc.write_csv_bytes(lc.STANDARD_HEADERS, rows, include_bom=True)
    if out_format == "xlsx":
        return lc.write_xlsx_bytes(lc.STANDARD_HEADERS, rows, sheet_name=lc.STANDARD_SHEET_NAME)
    raise lc.LedgerIOError("unsupported_extension", "output artifact must be .csv or .xlsx")


def convert_and_validate(adapter, state, ledger_ctx, resolutions):
    plan = state["plan"]
    result = adapter.convert(state, ledger_ctx, resolutions)
    rows = result.get("rows")
    work_units = result.get("work_units")
    if not isinstance(rows, list) or not isinstance(work_units, list) or len(work_units) == 0:
        raise lc.LedgerIOError("self_check_failed", "adapter conversion result is incomplete")
    for row in rows:
        if not isinstance(row, list) or len(row) != len(lc.STANDARD_HEADERS):
            raise lc.LedgerIOError("self_check_failed", "adapter output row does not have 18 columns")
        for cell in row:
            if not isinstance(cell, str):
                raise lc.LedgerIOError("self_check_failed", "adapter output cell must be a string")
            if "\x00" in cell:
                raise lc.LedgerIOError("invalid_char", "output cell contains forbidden NUL byte")
    total_input = 0
    total_output = 0
    total_excluded = 0
    normalized_units = []
    for unit in work_units:
        if not isinstance(unit, dict):
            raise lc.LedgerIOError("self_check_failed", "work unit must be an object")
        for key in ("unit", "input_data_rows", "output_data_rows", "excluded_count", "excluded"):
            if key not in unit:
                raise lc.LedgerIOError("self_check_failed", "work unit is missing required fields")
        unit_name = unit["unit"]
        input_count = unit["input_data_rows"]
        output_count = unit["output_data_rows"]
        excluded_count = unit["excluded_count"]
        excluded_items = unit["excluded"]
        if not isinstance(unit_name, str) or not unit_name.strip():
            raise lc.LedgerIOError("self_check_failed", "work unit name must be a non-empty string")
        for count in (input_count, output_count, excluded_count):
            if not lc.is_strict_int(count) or count < 0:
                raise lc.LedgerIOError("self_check_failed", "work unit counts must be non-negative integers")
        if not isinstance(excluded_items, list) or len(excluded_items) != excluded_count:
            raise lc.LedgerIOError("self_check_failed", "work unit excluded list does not match excluded count")
        if input_count != output_count + excluded_count:
            raise lc.LedgerIOError("row_count_mismatch", "input data rows do not equal output plus excluded rows")
        normalized_excluded = []
        for item in excluded_items:
            if not isinstance(item, dict) or set(item.keys()) != {"source_unit", "source_row", "reason"}:
                raise lc.LedgerIOError("self_check_failed", "excluded item fields are invalid")
            if item["source_unit"] != unit_name:
                raise lc.LedgerIOError("self_check_failed", "excluded item source_unit differs from work unit")
            if not lc.is_strict_int(item["source_row"]) or item["source_row"] <= 0:
                raise lc.LedgerIOError("self_check_failed", "excluded item source_row must be a positive integer")
            if item["reason"] not in lc.EXCLUDE_REASONS:
                raise lc.LedgerIOError("unknown_exclude_reason", "excluded item reason is not in the fixed enum")
            normalized_excluded.append({
                "source_unit": item["source_unit"],
                "source_row": item["source_row"],
                "reason": item["reason"],
            })
        normalized_units.append({
            "unit": unit_name,
            "input_data_rows": input_count,
            "output_data_rows": output_count,
            "excluded_count": excluded_count,
            "excluded": normalized_excluded,
        })
        total_input += input_count
        total_output += output_count
        total_excluded += excluded_count
    if total_input != plan["input_data_rows"]:
        raise lc.LedgerIOError("row_count_mismatch", "work unit input rows do not match source data rows")
    if total_output != len(rows):
        raise lc.LedgerIOError("row_count_mismatch", "work unit output rows do not match converted rows")
    numbered_rows = [(index + 2, list(row)) for index, row in enumerate(rows)]
    lc.ensure_strict_context_members(ledger_ctx, lc.STANDARD_HEADERS, numbered_rows)
    validation = lc.validate_table(lc.STANDARD_HEADERS, numbered_rows, ledger_ctx)
    if not validation.get("ok"):
        first = validation.get("errors", [{}])[0]
        raise lc.LedgerIOError(
            str(first.get("code", "self_check_failed")),
            str(first.get("detail", "adapter output failed strict standard-ledger-v1 validation")),
        )
    total_cents = 0
    for row in rows:
        cents, error_code = lc.parse_decimal_cents(row[4], ledger_ctx["base_decimals"])
        if error_code is not None:
            raise lc.LedgerIOError(error_code, "output amount could not be reconciled")
        total_cents += cents
    dropped = result.get("dropped_legacy_columns", [])
    if not isinstance(dropped, list):
        raise lc.LedgerIOError("self_check_failed", "dropped legacy column summary must be an array")
    return {
        "rows": rows,
        "work_units": normalized_units,
        "input_data_rows": total_input,
        "output_data_rows": total_output,
        "excluded_count": total_excluded,
        "total_amount_cents": total_cents,
        "dropped_legacy_columns": dropped,
    }


def _build_receipt(adapter, plan, source_raw, confirmation_raw, context_raw, result, output_payload, out_format):
    return {
        "schema": ADAPTER_RECEIPT_SCHEMA,
        "tool_version": lc.read_skill_version(),
        "adapter_id": adapter.ADAPTER_ID,
        "adapter_version": adapter.ADAPTER_VERSION,
        "source_version": plan["source_version"],
        "header_sha256": plan["header_sha256"],
        "verdict": "ok",
        "mode": "strict_context",
        "delivery": "final",
        "input_sha256": sha256_hex(source_raw),
        "confirmation_sha256": sha256_hex(confirmation_raw),
        "context_sha256": sha256_hex(context_raw),
        "output_sha256": sha256_hex(output_payload),
        "output_format": out_format,
        "input_data_rows": result["input_data_rows"],
        "output_data_rows": result["output_data_rows"],
        "excluded_count": result["excluded_count"],
        "total_amount_cents": result["total_amount_cents"],
        "work_units": result["work_units"],
        "dropped_legacy_columns": result["dropped_legacy_columns"],
    }


def receipt_bytes(receipt):
    return (json.dumps(receipt, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def compute_run_id(plan, source_raw, confirmation_raw, context_raw, output_payload):
    joined = (
        plan["adapter_id"]
        + "\n"
        + plan["adapter_version"]
        + "\n"
        + sha256_hex(source_raw)
        + sha256_hex(confirmation_raw)
        + sha256_hex(context_raw)
        + sha256_hex(output_payload)
    )
    return sha256_hex(joined.encode("utf-8"))[:16]


def _dir_matches(first_dir, second_dir):
    try:
        first_names = sorted(os.listdir(first_dir))
        second_names = sorted(os.listdir(second_dir))
    except OSError:
        return False
    if first_names != second_names:
        return False
    for name in first_names:
        first_path = os.path.join(first_dir, name)
        second_path = os.path.join(second_dir, name)
        if not (os.path.isfile(first_path) and os.path.isfile(second_path)):
            return False
        try:
            with open(first_path, "rb") as h1, open(second_path, "rb") as h2:
                if h1.read() != h2.read():
                    return False
        except OSError:
            return False
    return True


def _cleanup_receipts(receipt_dir):
    if not os.path.isdir(receipt_dir):
        return
    staging = os.path.join(receipt_dir, "staging")
    if os.path.isdir(staging):
        shutil.rmtree(staging, ignore_errors=True)
    for name in sorted(os.listdir(receipt_dir)):
        full = os.path.join(receipt_dir, name)
        if name == "README":
            continue
        if os.path.isfile(full):
            if name.endswith(".part"):
                try:
                    os.remove(full)
                except OSError:
                    pass
            continue
        if not os.path.isdir(full):
            continue
        receipt_path = os.path.join(full, RECEIPT_FILENAME)
        confirmation_snapshot = os.path.join(full, CONFIRMATION_SNAPSHOT_FILENAME)
        context_snapshot = os.path.join(full, CONTEXT_SNAPSHOT_FILENAME)
        valid = (
            os.path.isfile(receipt_path)
            and os.path.isfile(confirmation_snapshot)
            and os.path.isfile(context_snapshot)
        )
        if valid:
            try:
                with open(receipt_path, "rb") as handle:
                    obj = json.loads(handle.read().decode("utf-8"))
                if not isinstance(obj, dict) or obj.get("schema") != ADAPTER_RECEIPT_SCHEMA:
                    valid = False
            except (OSError, UnicodeDecodeError, ValueError, TypeError):
                valid = False
        if not valid:
            shutil.rmtree(full, ignore_errors=True)


def _cleanup_output_parts(out_dir):
    if not os.path.isdir(out_dir):
        return
    try:
        names = os.listdir(out_dir)
    except OSError:
        return
    for name in names:
        if name.startswith(".rstar-adapter-staging-") and name.endswith(".part"):
            try:
                os.remove(os.path.join(out_dir, name))
            except OSError:
                pass


def _same_path(first, second):
    try:
        return os.path.normcase(os.path.abspath(first)) == os.path.normcase(os.path.abspath(second))
    except (TypeError, ValueError):
        return False


def _ensure_dir_tracked(path):
    created = []
    current = os.path.abspath(path)
    missing = []
    while not os.path.isdir(current):
        if os.path.exists(current):
            raise lc.LedgerIOError("io_error", "output or receipt path component is not a directory")
        missing.append(current)
        parent = os.path.dirname(current)
        if parent == current:
            break
        current = parent
    for target in reversed(missing):
        os.mkdir(target)
        created.append(target)
    return created


def _publish_run(receipt_dir, run_id, out_path, confirmation_raw, context_raw, receipt_raw, output_payload):
    out_abs = os.path.abspath(out_path)
    if os.path.isdir(out_abs):
        raise lc.LedgerIOError("publish_failed", "output path is a directory")
    out_dir = os.path.dirname(out_abs) or "."
    receipt_existed = os.path.isdir(receipt_dir)
    readme_path = os.path.join(receipt_dir, "README")
    readme_existed = os.path.isfile(readme_path)
    created_out_dirs = []
    created_receipt_dirs = []
    tmp_out = None
    stage_dir = None
    published_new_final_dir = None
    backup_dir = None
    final_dir = os.path.join(receipt_dir, run_id)
    try:
        created_out_dirs = _ensure_dir_tracked(out_dir)
        created_receipt_dirs = _ensure_dir_tracked(receipt_dir)
        lc.ensure_receipts_readme(receipt_dir)
        _cleanup_receipts(receipt_dir)
        _cleanup_output_parts(out_dir)
        staging_root = os.path.join(receipt_dir, "staging")
        os.makedirs(staging_root, exist_ok=True)
        stage_dir = os.path.join(staging_root, run_id)
        if os.path.exists(stage_dir):
            shutil.rmtree(stage_dir, ignore_errors=True)
        os.makedirs(stage_dir)
        with open(os.path.join(stage_dir, CONFIRMATION_SNAPSHOT_FILENAME), "wb") as handle:
            handle.write(confirmation_raw)
        with open(os.path.join(stage_dir, CONTEXT_SNAPSHOT_FILENAME), "wb") as handle:
            handle.write(context_raw)
        with open(os.path.join(stage_dir, RECEIPT_FILENAME), "wb") as handle:
            handle.write(receipt_raw)
        for name in (CONFIRMATION_SNAPSHOT_FILENAME, CONTEXT_SNAPSHOT_FILENAME, RECEIPT_FILENAME):
            if not os.path.isfile(os.path.join(stage_dir, name)):
                raise lc.LedgerIOError("publish_failed", "staged adapter receipt files are incomplete")
        tmp_fd, tmp_out = tempfile.mkstemp(prefix=".rstar-adapter-staging-", suffix=".part", dir=out_dir)
        os.close(tmp_fd)
        with open(tmp_out, "wb") as handle:
            handle.write(output_payload)
        if os.path.isdir(final_dir):
            if _dir_matches(final_dir, stage_dir):
                shutil.rmtree(stage_dir, ignore_errors=True)
                stage_dir = None
            else:
                backup_dir = os.path.join(receipt_dir, ".rstar-adapter-backup-" + run_id)
                if os.path.exists(backup_dir):
                    shutil.rmtree(backup_dir, ignore_errors=True)
                os.replace(final_dir, backup_dir)
                os.replace(stage_dir, final_dir)
                stage_dir = None
                published_new_final_dir = final_dir
        else:
            os.replace(stage_dir, final_dir)
            stage_dir = None
            published_new_final_dir = final_dir
        os.replace(tmp_out, out_abs)
        tmp_out = None
        if backup_dir is not None and os.path.isdir(backup_dir):
            shutil.rmtree(backup_dir, ignore_errors=True)
        backup_dir = None
        published_new_final_dir = None
        try:
            if os.path.isdir(staging_root) and len(os.listdir(staging_root)) == 0:
                os.rmdir(staging_root)
        except OSError:
            pass
    except Exception:
        if tmp_out is not None and os.path.exists(tmp_out):
            try:
                os.remove(tmp_out)
            except OSError:
                pass
        if stage_dir is not None and os.path.isdir(stage_dir):
            shutil.rmtree(stage_dir, ignore_errors=True)
        if published_new_final_dir is not None and os.path.isdir(published_new_final_dir):
            shutil.rmtree(published_new_final_dir, ignore_errors=True)
        if backup_dir is not None and os.path.isdir(backup_dir) and not os.path.exists(final_dir):
            try:
                os.replace(backup_dir, final_dir)
            except OSError:
                pass
        if not receipt_existed and os.path.isdir(receipt_dir):
            shutil.rmtree(receipt_dir, ignore_errors=True)
        elif not readme_existed and os.path.isfile(readme_path):
            try:
                os.remove(readme_path)
            except OSError:
                pass
        for directory in reversed(created_out_dirs):
            try:
                os.rmdir(directory)
            except OSError:
                pass
        for directory in reversed(created_receipt_dirs):
            try:
                os.rmdir(directory)
            except OSError:
                pass
        raise


def _cmd_preview(adapter, opts):
    ledger_ctx, context_raw = load_context(opts["context"])
    source_raw = read_raw_file(opts["source"], adapter.MAX_SOURCE_BYTES, "source_unreadable")
    state = adapter.load_source(opts["source"], source_raw, context_raw, ledger_ctx, opts.get("version"))
    _print_plan_summary(adapter, state, state["plan"], include_rows=True)
    return 0


def _cmd_confirm(adapter, opts):
    if _same_path(opts["out"], opts["source"]) or _same_path(opts["out"], opts["context"]):
        raise lc.LedgerIOError("output_conflicts_input", "confirmed plan output must not overwrite source or context")
    ledger_ctx, context_raw = load_context(opts["context"])
    source_raw = read_raw_file(opts["source"], adapter.MAX_SOURCE_BYTES, "source_unreadable")
    state = adapter.load_source(opts["source"], source_raw, context_raw, ledger_ctx, opts.get("version"))
    plan = state["plan"]
    _print_plan_summary(adapter, state, plan, include_rows=True)
    resolutions = _interactive_confirm(plan)
    convert_and_validate(adapter, state, ledger_ctx, resolutions)
    confirmation = _build_confirmation(plan, resolutions)
    raw = (json.dumps(confirmation, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    write_bytes_atomic(opts["out"], raw)
    json_line({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "command": "confirm",
        "adapter_id": plan["adapter_id"],
        "adapter_version": plan["adapter_version"],
        "source_version": plan["source_version"],
        "header_sha256": plan["header_sha256"],
        "mapping_status": "confirmed",
        "confirmations_confirmed": len(resolutions),
        "confirmed_sha256": sha256_hex(raw),
    })
    return 0


def _cmd_run(adapter, opts):
    if (
        _same_path(opts["out"], opts["source"])
        or _same_path(opts["out"], opts["context"])
        or _same_path(opts["out"], opts["confirmed"])
    ):
        raise lc.LedgerIOError("output_conflicts_input", "output artifact must not overwrite source, context or confirmed plan")
    ledger_ctx, context_raw = load_context(opts["context"])
    source_raw = read_raw_file(opts["source"], adapter.MAX_SOURCE_BYTES, "source_unreadable")
    state = adapter.load_source(opts["source"], source_raw, context_raw, ledger_ctx, opts.get("version"))
    plan = state["plan"]
    confirmation, confirmation_raw = load_confirmation(opts["confirmed"])
    resolutions = _validate_confirmation(adapter, plan, confirmation, source_raw, context_raw)
    out_format = format_from_output_path(opts["out"])
    result = convert_and_validate(adapter, state, ledger_ctx, resolutions)
    output_payload = encode_output(result["rows"], out_format)
    receipt = _build_receipt(adapter, plan, source_raw, confirmation_raw, context_raw, result, output_payload, out_format)
    receipt_raw = receipt_bytes(receipt)
    run_id = compute_run_id(plan, source_raw, confirmation_raw, context_raw, output_payload)
    receipt_dir = opts["receipt_dir"] or os.path.join("work", "receipts")
    _publish_run(receipt_dir, run_id, opts["out"], confirmation_raw, context_raw, receipt_raw, output_payload)
    json_line({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "command": "run",
        "adapter_id": plan["adapter_id"],
        "adapter_version": plan["adapter_version"],
        "source_version": plan["source_version"],
        "header_sha256": plan["header_sha256"],
        "verdict": "ok",
        "output_sha256": receipt["output_sha256"],
        "input_data_rows": receipt["input_data_rows"],
        "output_data_rows": receipt["output_data_rows"],
        "excluded_count": receipt["excluded_count"],
        "total_amount_cents": receipt["total_amount_cents"],
    })
    return 0


def _cmd_verify(adapter, opts):
    if not os.path.isfile(opts["artifact"]):
        raise lc.LedgerIOError("artifact_missing", "artifact file does not exist or cannot be read")
    out_format = format_from_output_path(opts["artifact"])
    cap = lc.MAX_CSV_BYTES if out_format == "csv" else lc.MAX_XLSX_ZIP_BYTES
    try:
        with open(opts["artifact"], "rb") as handle:
            artifact_bytes = handle.read(cap + 1)
    except OSError:
        raise lc.LedgerIOError("artifact_missing", "artifact file cannot be read")
    if len(artifact_bytes) > cap:
        raise lc.LedgerIOError("file_too_large", "artifact file exceeds size limit")
    ledger_ctx, context_raw = load_context(opts["context"])
    source_raw = read_raw_file(opts["source"], adapter.MAX_SOURCE_BYTES, "source_unreadable")
    state = adapter.load_source(opts["source"], source_raw, context_raw, ledger_ctx, opts.get("version"))
    plan = state["plan"]
    confirmation, confirmation_raw = load_confirmation(opts["confirmed"])
    resolutions = _validate_confirmation(adapter, plan, confirmation, source_raw, context_raw)
    result = convert_and_validate(adapter, state, ledger_ctx, resolutions)
    output_payload = encode_output(result["rows"], out_format)
    if artifact_bytes != output_payload:
        raise lc.LedgerIOError("artifact_mismatch", "artifact bytes do not match recomputed output")
    receipt = _build_receipt(adapter, plan, source_raw, confirmation_raw, context_raw, result, output_payload, out_format)
    receipt_raw = receipt_bytes(receipt)
    run_id = compute_run_id(plan, source_raw, confirmation_raw, context_raw, output_payload)
    receipt_dir = opts["receipt_dir"] or os.path.join("work", "receipts")
    run_dir = os.path.join(receipt_dir, run_id)
    if not os.path.isdir(run_dir):
        raise lc.LedgerIOError("receipt_missing", "matching adapter receipt directory was not found")
    receipt_path = os.path.join(run_dir, RECEIPT_FILENAME)
    confirmation_snapshot = os.path.join(run_dir, CONFIRMATION_SNAPSHOT_FILENAME)
    context_snapshot = os.path.join(run_dir, CONTEXT_SNAPSHOT_FILENAME)
    if not (os.path.isfile(receipt_path) and os.path.isfile(confirmation_snapshot) and os.path.isfile(context_snapshot)):
        raise lc.LedgerIOError("receipt_incomplete", "adapter receipt directory is incomplete")
    try:
        with open(receipt_path, "rb") as handle:
            receipt_file_raw = handle.read()
        with open(confirmation_snapshot, "rb") as handle:
            confirmation_snapshot_raw = handle.read()
        with open(context_snapshot, "rb") as handle:
            context_snapshot_raw = handle.read()
    except OSError:
        raise lc.LedgerIOError("receipt_unreadable", "adapter receipt files cannot be read")
    if confirmation_snapshot_raw != confirmation_raw or context_snapshot_raw != context_raw:
        raise lc.LedgerIOError("receipt_snapshot_mismatch", "adapter receipt snapshots differ from current confirmation or context")
    if receipt_file_raw != receipt_raw:
        raise lc.LedgerIOError("receipt_mismatch", "adapter receipt bytes do not match recomputed values")
    json_line({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "command": "verify",
        "adapter_id": plan["adapter_id"],
        "adapter_version": plan["adapter_version"],
        "source_version": plan["source_version"],
        "header_sha256": plan["header_sha256"],
        "verdict": "ok",
        "output_sha256": receipt["output_sha256"],
    })
    return 0


def adapter_main(adapter, argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        sys.stdout.write(usage_text())
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        sys.stderr.write(usage_text())
        return 2
    command = opts["command"]
    if not opts["context"]:
        json_line(failure([{"code": "context_required", "detail": "missing required --context"}]))
        return 2
    required = ["source", "context"]
    if command == "confirm":
        required.append("out")
    elif command == "run":
        required.extend(["confirmed", "out"])
    elif command == "verify":
        required.extend(["confirmed", "artifact"])
    for key in required:
        if not opts[key]:
            sys.stderr.write("error: missing required option --" + key.replace("_", "-") + "\n")
            sys.stderr.write(usage_text())
            return 2
    try:
        if command == "preview":
            return _cmd_preview(adapter, opts)
        if command == "confirm":
            return _cmd_confirm(adapter, opts)
        if command == "run":
            return _cmd_run(adapter, opts)
        return _cmd_verify(adapter, opts)
    except lc.LedgerIOError as exc:
        json_line(failure([{"code": exc.code, "detail": exc.detail}]))
        return error_exit_code(exc.code)
    except OSError:
        json_line(failure([{"code": "io_error", "detail": "cannot write output or receipt files"}]))
        return 2
