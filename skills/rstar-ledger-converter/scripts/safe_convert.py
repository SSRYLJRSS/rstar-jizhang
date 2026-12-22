#!/usr/bin/env python3
# Deterministic converter and final verifier for user-confirmed rstar-mapping.v1
# files against a strict rstar-book-context.v1 JSON file.
# Pure Python 3.8+ standard library, zero network, zero subprocess.
# Subcommands: run, verify, confirm (local interactive confirmation only).

import datetime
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

MAPPING_SCHEMA = "rstar-mapping.v1"
RECEIPT_SCHEMA = "rstar-artifact-receipt.v1"
RECEIPT_FILENAME = "rstar-artifact-receipt.v1.json"
MAPPING_SNAPSHOT_FILENAME = "rstar-mapping.v1.json"
CONTEXT_SNAPSHOT_FILENAME = "book-context.v1.json"
MAX_MAPPING_BYTES = 4 * 1024 * 1024
HEX64_RE = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
REQUIRED_TARGETS = ("类型", "日期", "大类", "金额", "账户")
MAPPING_REQUIRED_KEYS = (
    "schema",
    "mapping_id",
    "mapping_version",
    "status",
    "source_format",
    "source_header_sha256",
    "source_file_sha256",
    "context_sha256",
    "target_columns",
    "ignored_columns",
    "enums",
    "amount_strategy",
    "date_strategy",
    "exclude_rules",
    "ambiguities",
    "confirmations",
)
MAPPING_ALLOWED_KEYS = frozenset(MAPPING_REQUIRED_KEYS)
CONFIRMATION_KEYS = frozenset((
    "confirmed_by",
    "method",
    "draft_mapping_sha256",
    "source_file_sha256",
    "source_header_sha256",
    "context_sha256",
))
EXCLUDE_RULE_KEYS = frozenset(("column", "equals", "reason"))


class _DuplicateKey(Exception):
    pass


def _print_usage(stream):
    stream.write(
        "usage: safe_convert.py run --source <src.csv|src.xlsx> --mapping <confirmed.json> "
        "--context <book-context.v1.json> --out <out.csv|out.xlsx> [--receipt-dir <dir>]\n"
        "       safe_convert.py verify --source <src.csv|src.xlsx> --mapping <confirmed.json> "
        "--context <book-context.v1.json> --artifact <out.csv|out.xlsx> [--receipt-dir <dir>]\n"
        "       safe_convert.py confirm --source <src.csv|src.xlsx> --mapping <draft.json> "
        "--context <book-context.v1.json> --out <confirmed.json>\n"
    )


def _parse_args(argv):
    if not argv:
        return None, "missing subcommand"
    command = argv[0]
    if command in ("-h", "--help"):
        return "HELP", None
    if command not in ("run", "verify", "confirm"):
        return None, "unknown subcommand"
    opts = {
        "command": command,
        "source": None,
        "mapping": None,
        "context": None,
        "out": None,
        "artifact": None,
        "receipt_dir": None,
    }
    allowed = {
        "run": ("source", "mapping", "context", "out", "receipt_dir"),
        "verify": ("source", "mapping", "context", "artifact", "receipt_dir"),
        "confirm": ("source", "mapping", "context", "out"),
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


def _json_line(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")


def _failure(errors):
    return {
        "ok": False,
        "mode": "strict_context",
        "deliverable": False,
        "errors": errors,
    }


def _error_code_for_exit(code):
    if code.startswith("context_"):
        return 2
    if code in ("unsupported_extension", "source_unreadable", "mapping_unreadable"):
        return 2
    return 1


def _sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def _read_source(path):
    fmt = lc.detect_format(path)
    if fmt is None:
        raise lc.LedgerIOError("unsupported_extension", "source must be a .csv or .xlsx file")
    if not os.path.isfile(path):
        raise lc.LedgerIOError("source_unreadable", "source file does not exist or cannot be read")
    cap = lc.MAX_CSV_BYTES if fmt == "csv" else lc.MAX_XLSX_ZIP_BYTES
    try:
        with open(path, "rb") as handle:
            raw = handle.read(cap + 1)
    except OSError:
        raise lc.LedgerIOError("source_unreadable", "source file cannot be read")
    if len(raw) > cap:
        raise lc.LedgerIOError("file_too_large", "source file exceeds size limit")
    if fmt == "csv":
        header, rows = lc.read_csv_bytes(raw)
        legacy_flag = False
    else:
        _sheet, header, rows, legacy_flag = lc.read_xlsx_bytes(raw)
    if legacy_flag:
        raise lc.LedgerIOError("legacy_xlsx_six_sheets", "legacy 6-sheet XLSX is not accepted")
    return fmt, raw, header, rows


def _read_context(path):
    if not isinstance(path, str) or path == "" or not os.path.isfile(path):
        raise lc.LedgerIOError("context_unreadable", "ledger context file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(lc.BOOK_CONTEXT_MAX_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("context_unreadable", "ledger context file cannot be read")
    ctx = lc.parse_strict_context_bytes(raw)
    return ctx, raw


def _parse_strict_json_mapping(raw):
    if len(raw) > MAX_MAPPING_BYTES:
        raise lc.LedgerIOError("mapping_invalid", "mapping file exceeds size limit")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise lc.LedgerIOError("mapping_invalid", "mapping must be strict UTF-8 JSON")

    def _pairs(items):
        obj = {}
        for key, value in items:
            if key in obj:
                raise _DuplicateKey()
            obj[key] = value
        return obj

    def _reject_constant(_token):
        raise ValueError("invalid_constant")

    try:
        return json.loads(text, object_pairs_hook=_pairs, parse_constant=_reject_constant)
    except _DuplicateKey:
        raise lc.LedgerIOError("mapping_duplicate_target", "mapping JSON contains duplicate key")
    except (ValueError, TypeError, RecursionError):
        raise lc.LedgerIOError("mapping_invalid", "mapping must be strict UTF-8 JSON")


def _load_mapping(path):
    if not isinstance(path, str) or path == "" or not os.path.isfile(path):
        raise lc.LedgerIOError("mapping_unreadable", "mapping file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_MAPPING_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("mapping_unreadable", "mapping file cannot be read")
    return _parse_strict_json_mapping(raw), raw


def _draft_mapping_sha256(mapping):
    base = {}
    for key, value in mapping.items():
        if key in ("status", "confirmations"):
            continue
        base[key] = value
    raw = json.dumps(base, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return _sha256_hex(raw)


def _validate_amount_strategy(strategy):
    if not isinstance(strategy, dict):
        raise lc.LedgerIOError("mapping_invalid", "amount_strategy must be an object")
    mode = strategy.get("mode")
    if mode == "direct":
        if set(strategy.keys()) != {"mode"}:
            raise lc.LedgerIOError("mapping_invalid", "direct amount_strategy only accepts mode")
        return
    if mode == "signed":
        for key in strategy:
            if key not in ("mode", "negative_type", "positive_type"):
                raise lc.LedgerIOError("mapping_invalid", "unknown signed amount_strategy field")
        for key in ("negative_type", "positive_type"):
            if key in strategy:
                value = strategy[key]
                if not isinstance(value, str) or value not in lc.VALID_TYPES:
                    raise lc.LedgerIOError("mapping_invalid", "signed amount type must be a valid ledger type")
        return
    raise lc.LedgerIOError("mapping_invalid", "amount_strategy mode must be direct or signed")


def _validate_date_strategy(strategy):
    if not isinstance(strategy, dict):
        raise lc.LedgerIOError("mapping_invalid", "date_strategy must be an object")
    mode = strategy.get("mode")
    if mode == "standard":
        if set(strategy.keys()) != {"mode"}:
            raise lc.LedgerIOError("mapping_invalid", "standard date_strategy only accepts mode")
        return
    if mode == "strptime":
        if set(strategy.keys()) != {"mode", "format"}:
            raise lc.LedgerIOError("mapping_invalid", "strptime date_strategy requires only mode and format")
        fmt = strategy.get("format")
        if not isinstance(fmt, str) or fmt == "":
            raise lc.LedgerIOError("mapping_invalid", "date_strategy format must be a non-empty string")
        return
    raise lc.LedgerIOError("mapping_invalid", "date_strategy mode must be standard or strptime")


def _validate_mapping(mapping, fmt, header, source_raw, context_raw, require_confirmed):
    if not isinstance(mapping, dict):
        raise lc.LedgerIOError("mapping_invalid", "mapping must be a JSON object")
    for key in mapping:
        if key not in MAPPING_ALLOWED_KEYS:
            raise lc.LedgerIOError("mapping_unknown_field", "unknown mapping field")
    for key in MAPPING_REQUIRED_KEYS:
        if key not in mapping:
            raise lc.LedgerIOError("mapping_incomplete", "missing required mapping field: " + key)
    if mapping.get("schema") != MAPPING_SCHEMA:
        raise lc.LedgerIOError("mapping_schema_unsupported", "mapping schema must be " + MAPPING_SCHEMA)
    mapping_id = mapping.get("mapping_id")
    if not isinstance(mapping_id, str) or not mapping_id.strip():
        raise lc.LedgerIOError("mapping_invalid", "mapping_id must be a non-empty string")
    mapping_version = mapping.get("mapping_version")
    if not lc.is_strict_int(mapping_version) or mapping_version <= 0:
        raise lc.LedgerIOError("mapping_invalid", "mapping_version must be a positive integer")
    status = mapping.get("status")
    if status not in ("draft", "confirmed"):
        raise lc.LedgerIOError("mapping_invalid", "mapping status must be draft or confirmed")
    source_format = mapping.get("source_format")
    if source_format not in ("csv", "xlsx"):
        raise lc.LedgerIOError("mapping_invalid", "source_format must be csv or xlsx")
    if source_format != fmt:
        raise lc.LedgerIOError("mapping_source_format_mismatch", "source_format does not match source file")

    for key in ("source_header_sha256", "source_file_sha256", "context_sha256"):
        value = mapping.get(key)
        if not isinstance(value, str) or not HEX64_RE.match(value):
            raise lc.LedgerIOError("mapping_invalid", key + " must be 64 lowercase hex characters")

    if len(set(header)) != len(header):
        raise lc.LedgerIOError("mapping_invalid", "source header contains duplicate column names")
    if mapping["source_header_sha256"] != lc.canonical_header_sha256(header):
        raise lc.LedgerIOError("mapping_header_hash_mismatch", "mapping source_header_sha256 differs from source header")
    if mapping["source_file_sha256"] != _sha256_hex(source_raw):
        raise lc.LedgerIOError("mapping_source_mismatch", "mapping source_file_sha256 differs from source bytes")
    if mapping["context_sha256"] != _sha256_hex(context_raw):
        raise lc.LedgerIOError("mapping_context_mismatch", "mapping context_sha256 differs from strict context bytes")

    target_columns = mapping.get("target_columns")
    if not isinstance(target_columns, dict):
        raise lc.LedgerIOError("mapping_invalid", "target_columns must be an object")
    if set(target_columns.keys()) != set(lc.STANDARD_HEADERS):
        raise lc.LedgerIOError("mapping_missing_target", "target_columns must contain exactly the 18 standard columns")
    header_set = set(header)
    bound_sources = {}
    for target in lc.STANDARD_HEADERS:
        source_column = target_columns[target]
        if source_column is None:
            continue
        if not isinstance(source_column, str) or source_column == "":
            raise lc.LedgerIOError("mapping_invalid", "target column binding must be a source column name or null")
        if source_column not in header_set:
            raise lc.LedgerIOError("mapping_unbound_column", "bound source column does not exist in source header")
        if source_column in bound_sources:
            raise lc.LedgerIOError("mapping_duplicate_target", "source column is bound to more than one target")
        bound_sources[source_column] = target
    for target in REQUIRED_TARGETS:
        if target_columns.get(target) is None:
            raise lc.LedgerIOError("mapping_missing_target", "required target column must be bound: " + target)

    ignored_columns = mapping.get("ignored_columns")
    if not isinstance(ignored_columns, list):
        raise lc.LedgerIOError("mapping_invalid", "ignored_columns must be an array")
    ignored = set()
    for item in ignored_columns:
        if not isinstance(item, dict) or set(item.keys()) != {"column", "reason"}:
            raise lc.LedgerIOError("mapping_invalid", "ignored column entries require only column and reason")
        column = item.get("column")
        reason = item.get("reason")
        if not isinstance(column, str) or column == "":
            raise lc.LedgerIOError("mapping_invalid", "ignored column name must be a non-empty string")
        if not isinstance(reason, str) or not reason.strip():
            raise lc.LedgerIOError("mapping_invalid", "ignored column reason must be a non-empty string")
        if column not in header_set:
            raise lc.LedgerIOError("mapping_unbound_column", "ignored column does not exist in source header")
        if column in ignored or column in bound_sources:
            raise lc.LedgerIOError("mapping_duplicate_target", "source column is both bound and ignored or repeated")
        ignored.add(column)
    for column in header:
        if column not in bound_sources and column not in ignored:
            raise lc.LedgerIOError("mapping_unbound_column", "a source column is neither bound nor ignored")

    enums = mapping.get("enums")
    if not isinstance(enums, dict):
        raise lc.LedgerIOError("mapping_invalid", "enums must be an object")
    for target, table in enums.items():
        if target not in lc.STANDARD_HEADERS or not isinstance(table, dict):
            raise lc.LedgerIOError("mapping_invalid", "enum tables must map standard target columns to objects")
        for key, value in table.items():
            if not isinstance(key, str) or not isinstance(value, str):
                raise lc.LedgerIOError("mapping_invalid", "enum keys and values must be strings")
    _validate_amount_strategy(mapping.get("amount_strategy"))
    _validate_date_strategy(mapping.get("date_strategy"))

    exclude_rules = mapping.get("exclude_rules")
    if not isinstance(exclude_rules, list):
        raise lc.LedgerIOError("mapping_invalid", "exclude_rules must be an array")
    for rule in exclude_rules:
        if not isinstance(rule, dict) or set(rule.keys()) != EXCLUDE_RULE_KEYS:
            raise lc.LedgerIOError("mapping_invalid", "exclude rule requires only column, equals and reason")
        column = rule.get("column")
        equals = rule.get("equals")
        reason = rule.get("reason")
        if not isinstance(column, str) or column not in header_set:
            raise lc.LedgerIOError("mapping_unbound_column", "exclude rule column does not exist in source header")
        if not isinstance(equals, str):
            raise lc.LedgerIOError("mapping_invalid", "exclude rule equals must be a string")
        if not isinstance(reason, str) or reason not in lc.EXCLUDE_REASONS:
            raise lc.LedgerIOError("unknown_exclude_reason", "exclude rule reason is not in the fixed enum")

    if not isinstance(mapping.get("ambiguities"), list):
        raise lc.LedgerIOError("mapping_invalid", "ambiguities must be an array")
    confirmations = mapping.get("confirmations")
    if not isinstance(confirmations, list):
        raise lc.LedgerIOError("mapping_invalid", "confirmations must be an array")
    for record in confirmations:
        if not isinstance(record, dict) or set(record.keys()) != CONFIRMATION_KEYS:
            raise lc.LedgerIOError("mapping_invalid", "confirmation record fields do not match the schema")
        for key in CONFIRMATION_KEYS:
            if not isinstance(record.get(key), str) or record.get(key) == "":
                raise lc.LedgerIOError("mapping_invalid", "confirmation fields must be non-empty strings")
        for key in ("draft_mapping_sha256", "source_file_sha256", "source_header_sha256", "context_sha256"):
            if not HEX64_RE.match(record[key]):
                raise lc.LedgerIOError("mapping_invalid", "confirmation hash fields must be 64 lowercase hex")

    if require_confirmed:
        if status != "confirmed" or len(confirmations) == 0:
            raise lc.LedgerIOError("mapping_not_confirmed", "mapping is draft; local user confirmation is required")
        draft_hash = _draft_mapping_sha256(mapping)
        mismatch_code = "mapping_not_confirmed"
        matched = False
        for record in confirmations:
            if record["draft_mapping_sha256"] != draft_hash:
                mismatch_code = "mapping_confirmation_mismatch"
                continue
            if record["source_file_sha256"] != mapping["source_file_sha256"]:
                mismatch_code = "mapping_source_mismatch"
                continue
            if record["source_header_sha256"] != mapping["source_header_sha256"]:
                mismatch_code = "mapping_header_hash_mismatch"
                continue
            if record["context_sha256"] != mapping["context_sha256"]:
                mismatch_code = "mapping_context_mismatch"
                continue
            matched = True
            break
        if not matched:
            raise lc.LedgerIOError(mismatch_code, "mapping confirmation does not match current mapping or inputs")
    return status


def _convert_rows(mapping, header, source_rows, ledger_ctx):
    target_columns = mapping["target_columns"]
    enums = mapping["enums"]
    amount_strategy = mapping["amount_strategy"]
    date_strategy = mapping["date_strategy"]
    exclude_rules = mapping["exclude_rules"]
    column_index = {}
    for index, name in enumerate(header):
        column_index[name] = index
    output_rows = []
    excluded = []
    for source_row, cells in source_rows:
        if len(cells) != len(header):
            raise lc.LedgerIOError("column_count_mismatch", "source row column count does not match source header")
        excluded_reason = None
        for rule in exclude_rules:
            cell = cells[column_index[rule["column"]]]
            if cell.strip() == rule["equals"]:
                excluded_reason = rule["reason"]
                break
        if excluded_reason is not None:
            excluded.append({
                "source_unit": "main",
                "source_row": source_row,
                "reason": excluded_reason,
            })
            continue
        values = []
        for target in lc.STANDARD_HEADERS:
            source_column = target_columns[target]
            raw_value = cells[column_index[source_column]] if source_column is not None else ""
            table = enums.get(target)
            if table is not None:
                key = raw_value.strip()
                if key == "":
                    value = table.get("", "")
                else:
                    if key not in table:
                        raise lc.LedgerIOError("mapping_unknown_enum", "source value is not in the confirmed enum table")
                    value = table[key]
            else:
                value = raw_value
            values.append(value)
        for index in range(len(values)):
            if index != 12:
                values[index] = values[index].strip()
        if date_strategy["mode"] == "strptime":
            raw_date = values[1]
            try:
                parsed = datetime.datetime.strptime(raw_date, date_strategy["format"])
            except ValueError:
                raise lc.LedgerIOError("invalid_date", "source date does not match mapping date format")
            values[1] = parsed.strftime("%Y-%m-%d %H:%M:%S")
        if amount_strategy["mode"] == "signed":
            raw_amount = values[4]
            negative_type = amount_strategy.get("negative_type", "支出")
            positive_type = amount_strategy.get("positive_type", "收入")
            if raw_amount.startswith("-"):
                values[4] = raw_amount[1:]
                values[0] = negative_type
            elif raw_amount.startswith("+"):
                values[4] = raw_amount[1:]
                values[0] = positive_type
            else:
                values[4] = raw_amount
                values[0] = positive_type
        output_rows.append(values)

    numbered = [(index + 2, row) for index, row in enumerate(output_rows)]
    lc.ensure_strict_context_members(ledger_ctx, lc.STANDARD_HEADERS, numbered)
    result = lc.validate_table(lc.STANDARD_HEADERS, numbered, ledger_ctx)
    if not result.get("ok"):
        first = result.get("errors", [{}])[0]
        raise lc.LedgerIOError(
            str(first.get("code", "invalid_row")),
            str(first.get("detail", "row validation failed")),
        )
    input_count = len(source_rows)
    output_count = len(output_rows)
    excluded_count = len(excluded)
    if input_count != output_count + excluded_count:
        raise lc.LedgerIOError("row_count_mismatch", "input data rows do not equal output plus excluded rows")
    total_cents = 0
    for row in output_rows:
        cents, error_code = lc.parse_decimal_cents(row[4], ledger_ctx["base_decimals"])
        if error_code is not None:
            raise lc.LedgerIOError(error_code, "output amount could not be reconciled")
        total_cents += cents
    return output_rows, excluded, input_count, output_count, excluded_count, total_cents


def _format_from_output_path(path):
    lower = path.lower()
    if lower.endswith(".csv"):
        return "csv"
    if lower.endswith(".xlsx"):
        return "xlsx"
    raise lc.LedgerIOError("unsupported_extension", "output artifact must be .csv or .xlsx")


def _encode_output(rows, out_format):
    if out_format == "csv":
        return lc.write_csv_bytes(lc.STANDARD_HEADERS, rows, include_bom=True)
    if out_format == "xlsx":
        return lc.write_xlsx_bytes(lc.STANDARD_HEADERS, rows, sheet_name=lc.STANDARD_SHEET_NAME)
    raise lc.LedgerIOError("unsupported_extension", "output artifact must be .csv or .xlsx")


def _build_receipt(
    mapping,
    mapping_raw,
    context_raw,
    source_raw,
    output_payload,
    out_format,
    input_count,
    output_count,
    excluded_count,
    total_cents,
    excluded,
):
    return {
        "schema": RECEIPT_SCHEMA,
        "tool_version": lc.read_skill_version(),
        "mapping_id": mapping["mapping_id"],
        "mapping_version": mapping["mapping_version"],
        "verdict": "ok",
        "mode": "strict_context",
        "delivery": "final",
        "input_sha256": _sha256_hex(source_raw),
        "mapping_sha256": _sha256_hex(mapping_raw),
        "context_sha256": _sha256_hex(context_raw),
        "output_sha256": _sha256_hex(output_payload),
        "output_format": out_format,
        "input_data_rows": input_count,
        "output_data_rows": output_count,
        "excluded_count": excluded_count,
        "total_amount_cents": total_cents,
        "work_units": [{
            "unit": "main",
            "input_data_rows": input_count,
            "output_data_rows": output_count,
            "excluded_count": excluded_count,
            "excluded": excluded,
        }],
    }


def _receipt_bytes(receipt):
    return (json.dumps(receipt, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def _run_id(source_raw, mapping_raw, context_raw, output_payload):
    joined = (
        _sha256_hex(source_raw)
        + _sha256_hex(mapping_raw)
        + _sha256_hex(context_raw)
        + _sha256_hex(output_payload)
    )
    return _sha256_hex(joined.encode("ascii"))[:16]


def _compute_run(source_path, mapping_path, context_path, out_format):
    ledger_ctx, context_raw = _read_context(context_path)
    fmt, source_raw, header, source_rows = _read_source(source_path)
    mapping, mapping_raw = _load_mapping(mapping_path)
    _validate_mapping(mapping, fmt, header, source_raw, context_raw, require_confirmed=True)
    output_rows, excluded, input_count, output_count, excluded_count, total_cents = _convert_rows(
        mapping, header, source_rows, ledger_ctx,
    )
    output_payload = _encode_output(output_rows, out_format)
    receipt = _build_receipt(
        mapping,
        mapping_raw,
        context_raw,
        source_raw,
        output_payload,
        out_format,
        input_count,
        output_count,
        excluded_count,
        total_cents,
        excluded,
    )
    receipt_raw = _receipt_bytes(receipt)
    run_id = _run_id(source_raw, mapping_raw, context_raw, output_payload)
    return {
        "ctx": ledger_ctx,
        "context_raw": context_raw,
        "mapping": mapping,
        "mapping_raw": mapping_raw,
        "output_payload": output_payload,
        "output_rows": output_rows,
        "receipt": receipt,
        "receipt_raw": receipt_raw,
        "run_id": run_id,
    }


def _write_bytes_atomic(path, raw):
    parent = os.path.dirname(os.path.abspath(path)) or "."
    if not os.path.isdir(parent):
        os.makedirs(parent)
    tmp_path = None
    try:
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".rstar-receipt-", suffix=".part", dir=parent)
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
        mapping_snapshot = os.path.join(full, MAPPING_SNAPSHOT_FILENAME)
        context_snapshot = os.path.join(full, CONTEXT_SNAPSHOT_FILENAME)
        valid = (
            os.path.isfile(receipt_path)
            and os.path.isfile(mapping_snapshot)
            and os.path.isfile(context_snapshot)
        )
        if valid:
            try:
                with open(receipt_path, "rb") as handle:
                    obj = json.loads(handle.read().decode("utf-8"))
                if not isinstance(obj, dict) or obj.get("schema") != RECEIPT_SCHEMA:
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
        if name.startswith(".rstar-staging-") and name.endswith(".part"):
            try:
                os.remove(os.path.join(out_dir, name))
            except OSError:
                pass


def _validate_output_payload(payload, out_format, ledger_ctx):
    if out_format == "csv":
        header, rows = lc.read_csv_bytes(payload)
        legacy_flag = False
    else:
        _sheet, header, rows, legacy_flag = lc.read_xlsx_bytes(payload)
    if legacy_flag or header != lc.STANDARD_HEADERS:
        raise lc.LedgerIOError("self_check_failed", "recomputed output header is invalid")
    lc.ensure_strict_context_members(ledger_ctx, header, rows)
    result = lc.validate_table(header, rows, ledger_ctx)
    if not result.get("ok"):
        first = result.get("errors", [{}])[0]
        raise lc.LedgerIOError("self_check_failed", "recomputed output failed strict validation: " + str(first.get("code")))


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


def _publish_run(receipt_dir, run_id, out_path, run):
    out_abs = os.path.abspath(out_path)
    out_dir = os.path.dirname(out_abs) or "."
    if not os.path.isdir(out_dir):
        os.makedirs(out_dir)
    lc.ensure_receipts_readme(receipt_dir)
    _cleanup_receipts(receipt_dir)
    _cleanup_output_parts(out_dir)
    staging_root = os.path.join(receipt_dir, "staging")
    os.makedirs(staging_root, exist_ok=True)
    stage_dir = os.path.join(staging_root, run_id)
    if os.path.exists(stage_dir):
        shutil.rmtree(stage_dir, ignore_errors=True)
    os.makedirs(stage_dir)
    tmp_out = None
    try:
        with open(os.path.join(stage_dir, MAPPING_SNAPSHOT_FILENAME), "wb") as handle:
            handle.write(run["mapping_raw"])
        with open(os.path.join(stage_dir, CONTEXT_SNAPSHOT_FILENAME), "wb") as handle:
            handle.write(run["context_raw"])
        with open(os.path.join(stage_dir, RECEIPT_FILENAME), "wb") as handle:
            handle.write(run["receipt_raw"])
        _validate_output_payload(run["output_payload"], run["receipt"]["output_format"], run["ctx"])
        # Validate staged snapshots and receipt before publishing.
        for name in (MAPPING_SNAPSHOT_FILENAME, CONTEXT_SNAPSHOT_FILENAME, RECEIPT_FILENAME):
            if not os.path.isfile(os.path.join(stage_dir, name)):
                raise lc.LedgerIOError("publish_failed", "staged receipt files are incomplete")
        tmp_fd, tmp_out = tempfile.mkstemp(prefix=".rstar-staging-", suffix=".part", dir=out_dir)
        os.close(tmp_fd)
        with open(tmp_out, "wb") as handle:
            handle.write(run["output_payload"])
        # Publish output first, then atomically switch the complete receipt directory.
        os.replace(tmp_out, out_abs)
        tmp_out = None
        final_dir = os.path.join(receipt_dir, run_id)
        if os.path.isdir(final_dir):
            if _dir_matches(final_dir, stage_dir):
                shutil.rmtree(stage_dir, ignore_errors=True)
            else:
                shutil.rmtree(final_dir, ignore_errors=True)
                os.replace(stage_dir, final_dir)
        else:
            os.replace(stage_dir, final_dir)
        try:
            if os.path.isdir(staging_root) and len(os.listdir(staging_root)) == 0:
                os.rmdir(staging_root)
        except OSError:
            pass
    finally:
        if tmp_out is not None and os.path.exists(tmp_out):
            try:
                os.remove(tmp_out)
            except OSError:
                pass
        if os.path.isdir(stage_dir):
            shutil.rmtree(stage_dir, ignore_errors=True)


def _verify_run(source_path, mapping_path, context_path, artifact_path, receipt_dir):
    if not os.path.isfile(artifact_path):
        raise lc.LedgerIOError("artifact_missing", "artifact file does not exist or cannot be read")
    out_format = _format_from_output_path(artifact_path)
    cap = lc.MAX_CSV_BYTES if out_format == "csv" else lc.MAX_XLSX_ZIP_BYTES
    try:
        with open(artifact_path, "rb") as handle:
            artifact_bytes = handle.read(cap + 1)
    except OSError:
        raise lc.LedgerIOError("artifact_missing", "artifact file cannot be read")
    if len(artifact_bytes) > cap:
        raise lc.LedgerIOError("file_too_large", "artifact file exceeds size limit")
    run = _compute_run(source_path, mapping_path, context_path, out_format)
    if artifact_bytes != run["output_payload"]:
        raise lc.LedgerIOError("artifact_mismatch", "artifact bytes do not match recomputed output")
    run_dir = os.path.join(receipt_dir, run["run_id"])
    receipt_path = os.path.join(run_dir, RECEIPT_FILENAME)
    mapping_snapshot = os.path.join(run_dir, MAPPING_SNAPSHOT_FILENAME)
    context_snapshot = os.path.join(run_dir, CONTEXT_SNAPSHOT_FILENAME)
    if not os.path.isdir(run_dir):
        raise lc.LedgerIOError("receipt_missing", "matching receipt directory was not found")
    if not (os.path.isfile(receipt_path) and os.path.isfile(mapping_snapshot) and os.path.isfile(context_snapshot)):
        raise lc.LedgerIOError("receipt_incomplete", "receipt directory is incomplete")
    try:
        with open(receipt_path, "rb") as handle:
            receipt_raw = handle.read()
        with open(mapping_snapshot, "rb") as handle:
            mapping_snapshot_raw = handle.read()
        with open(context_snapshot, "rb") as handle:
            context_snapshot_raw = handle.read()
    except OSError:
        raise lc.LedgerIOError("receipt_unreadable", "receipt files cannot be read")
    if mapping_snapshot_raw != run["mapping_raw"] or context_snapshot_raw != run["context_raw"]:
        raise lc.LedgerIOError("receipt_snapshot_mismatch", "receipt snapshots differ from current mapping or context")
    if receipt_raw != run["receipt_raw"]:
        raise lc.LedgerIOError("receipt_mismatch", "receipt bytes do not match recomputed values")
    return run


def _print_preview(mapping, output_rows, input_count, output_count, excluded_count):
    sys.stdout.write("Mapping review preview (local only; do not upload real data):\n")
    for target in lc.STANDARD_HEADERS:
        source_column = mapping["target_columns"][target]
        sys.stdout.write("  %s <- %s\n" % (target, source_column if source_column is not None else "(empty)"))
    for item in mapping["ignored_columns"]:
        sys.stdout.write("  ignored: %s (%s)\n" % (item["column"], item["reason"]))
    if mapping["ambiguities"]:
        sys.stdout.write("  ambiguities: " + json.dumps(mapping["ambiguities"], ensure_ascii=False) + "\n")
    sys.stdout.write("  rows: input=%d output=%d excluded=%d\n" % (input_count, output_count, excluded_count))
    for index, row in enumerate(output_rows[:20]):
        sys.stdout.write("  row %d: %s\n" % (index + 1, json.dumps(row, ensure_ascii=False)))


def _confirm_mapping(source_path, mapping_path, context_path, out_path):
    ledger_ctx, context_raw = _read_context(context_path)
    fmt, source_raw, header, source_rows = _read_source(source_path)
    mapping, _mapping_raw = _load_mapping(mapping_path)
    _validate_mapping(mapping, fmt, header, source_raw, context_raw, require_confirmed=False)
    if mapping["status"] != "draft" or mapping["confirmations"]:
        raise lc.LedgerIOError("mapping_not_draft", "only a draft mapping without confirmations can be confirmed")
    output_rows, _excluded, input_count, output_count, excluded_count, _total = _convert_rows(
        mapping, header, source_rows, ledger_ctx,
    )
    _print_preview(mapping, output_rows, input_count, output_count, excluded_count)
    sys.stdout.write("Type CONFIRM to write the confirmed mapping: ")
    sys.stdout.flush()
    try:
        answer = input().strip()
    except EOFError:
        raise lc.LedgerIOError("confirmation_aborted", "confirmation input ended")
    sys.stdout.write("\n")
    if answer != "CONFIRM":
        raise lc.LedgerIOError("confirmation_aborted", "user did not confirm mapping")
    confirmed = {}
    for key, value in mapping.items():
        confirmed[key] = value
    confirmed["status"] = "confirmed"
    confirmed["confirmations"] = [{
        "confirmed_by": "local_user",
        "method": "interactive_confirm",
        "draft_mapping_sha256": _draft_mapping_sha256(mapping),
        "source_file_sha256": _sha256_hex(source_raw),
        "source_header_sha256": lc.canonical_header_sha256(header),
        "context_sha256": _sha256_hex(context_raw),
    }]
    _validate_mapping(confirmed, fmt, header, source_raw, context_raw, require_confirmed=True)
    raw = (json.dumps(confirmed, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    _write_bytes_atomic(out_path, raw)
    return _sha256_hex(raw)


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _print_usage(sys.stderr)
        return 2
    command = opts["command"]
    if not opts["context"]:
        _json_line(_failure([{"code": "context_required", "detail": "missing required --context"}]))
        return 2
    required = ["source", "mapping", "context"]
    if command == "verify":
        required.append("artifact")
    else:
        required.append("out")
    for key in required:
        if not opts[key]:
            sys.stderr.write("error: missing required option --" + key.replace("_", "-") + "\n")
            _print_usage(sys.stderr)
            return 2
    receipt_dir = opts["receipt_dir"] or os.path.join("work", "receipts")
    try:
        if command == "run":
            run = _compute_run(opts["source"], opts["mapping"], opts["context"], _format_from_output_path(opts["out"]))
            _publish_run(receipt_dir, run["run_id"], opts["out"], run)
            receipt = run["receipt"]
            _json_line({
                "ok": True,
                "mode": "strict_context",
                "deliverable": True,
                "command": "run",
                "verdict": "ok",
                "output_sha256": receipt["output_sha256"],
                "input_data_rows": receipt["input_data_rows"],
                "output_data_rows": receipt["output_data_rows"],
                "excluded_count": receipt["excluded_count"],
            })
            return 0
        if command == "verify":
            run = _verify_run(
                opts["source"],
                opts["mapping"],
                opts["context"],
                opts["artifact"],
                receipt_dir,
            )
            _json_line({
                "ok": True,
                "mode": "strict_context",
                "deliverable": True,
                "command": "verify",
                "verdict": "ok",
                "output_sha256": run["receipt"]["output_sha256"],
            })
            return 0
        mapping_sha = _confirm_mapping(opts["source"], opts["mapping"], opts["context"], opts["out"])
        _json_line({
            "ok": True,
            "mode": "strict_context",
            "deliverable": True,
            "command": "confirm",
            "mapping_status": "confirmed",
            "mapping_sha256": mapping_sha,
        })
        return 0
    except lc.LedgerIOError as exc:
        _json_line(_failure([{"code": exc.code, "detail": exc.detail}]))
        return _error_code_for_exit(exc.code)
    except OSError:
        _json_line(_failure([{"code": "io_error", "detail": "cannot write output or receipt files"}]))
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
