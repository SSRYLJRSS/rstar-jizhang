#!/usr/bin/env python3
# Validate a Rstar standard-ledger-v1 or standard-ledger-v2 CSV/XLSX file
# against a strict rstar-book-context.v1 JSON file (pure stdlib, offline).
# Exit codes: 0 valid, 1 validation/content error, 2 usage/context/IO error.
# Error output is strictly desensitized: never echoes remarks, amounts, names, or paths.

import json
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from ledger_common import (  # noqa: E402
    DEFAULT_MAX_ERRORS,
    LedgerIOError,
    ensure_strict_context_members,
    load_strict_context,
    read_tabular_file_ex,
    validate_table,
)


def _emit_json(result):
    sys.stdout.write(json.dumps(result, ensure_ascii=False, separators=(",", ":")) + "\n")


def _failure(errors, extra=None):
    payload = {
        "ok": False,
        "mode": "strict_context",
        "deliverable": False,
    }
    if extra:
        for key, value in extra.items():
            payload[key] = value
    payload["errors"] = errors
    return payload


def _emit_text(result):
    if result.get("ok"):
        sys.stdout.write("OK (%s, %d rows)\n" % (result.get("format", "unknown"), result.get("rows", 0)))
        return
    errors = result.get("errors", [])
    for err in errors:
        row = "-" if err.get("row") is None else str(err.get("row"))
        col = "-" if err.get("column") is None else str(err.get("column"))
        sys.stderr.write("ERROR %s row=%s col=%s: %s\n" % (err.get("code"), row, col, err.get("detail")))
    total = result.get("total_errors", len(errors))
    if result.get("truncated"):
        sys.stderr.write("... truncated (%d total errors)\n" % total)


def _emit_error_or_json(payload, as_json, missing_context=False):
    if as_json:
        _emit_json(payload)
        return
    err = payload["errors"][0]
    sys.stderr.write("error: %s: %s\n" % (err["code"], err["detail"]))
    if missing_context:
        _print_usage(sys.stderr)


def _parse_args(argv):
    opts = {
        "input": None,
        "json": False,
        "book_base": None,
        "book_decimals": None,
        "ledger_context": None,
        "max_errors": DEFAULT_MAX_ERRORS,
    }
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--json":
            opts["json"] = True
            idx += 1
        elif arg == "--book-base":
            if idx + 1 >= len(argv):
                return None, "missing value for --book-base"
            opts["book_base"] = argv[idx + 1]
            idx += 2
        elif arg == "--book-decimals":
            if idx + 1 >= len(argv):
                return None, "missing value for --book-decimals"
            raw_dec = argv[idx + 1]
            if raw_dec not in ("0", "2"):
                return None, "--book-decimals must be 0 or 2"
            opts["book_decimals"] = int(raw_dec, 10)
            idx += 2
        elif arg == "--ledger-context":
            if idx + 1 >= len(argv):
                return None, "missing value for --ledger-context"
            opts["ledger_context"] = argv[idx + 1]
            idx += 2
        elif arg == "--max-errors":
            if idx + 1 >= len(argv):
                return None, "missing value for --max-errors"
            try:
                val = int(argv[idx + 1], 10)
            except ValueError:
                return None, "--max-errors must be a positive integer"
            if val <= 0 or val > 10000:
                return None, "--max-errors must be between 1 and 10000"
            opts["max_errors"] = val
            idx += 2
        elif arg in ("-h", "--help"):
            return "HELP", None
        elif arg.startswith("-"):
            return None, "unknown option"
        else:
            if opts["input"] is not None:
                return None, "unexpected extra positional argument"
            opts["input"] = arg
            idx += 1
    return opts, None


def _print_usage(stream):
    stream.write(
        "usage: validate_ledger_table.py <file.csv|file.xlsx> "
        "--ledger-context <ctx.json> [--json] [--max-errors N]\n"
    )


def main(argv):
    opts, err = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if err is not None:
        sys.stderr.write("error: " + err + "\n")
        _print_usage(sys.stderr)
        return 2

    as_json = opts["json"]
    if not opts["ledger_context"]:
        payload = _failure([{"code": "context_required", "detail": "missing required --ledger-context"}])
        _emit_error_or_json(payload, as_json, missing_context=True)
        return 2
    if opts["book_base"] is not None or opts["book_decimals"] is not None:
        payload = _failure([{
            "code": "context_option_conflict",
            "detail": "--book-base and --book-decimals cannot be used with strict --ledger-context",
        }])
        _emit_error_or_json(payload, as_json)
        return 2
    if opts["input"] is None:
        sys.stderr.write("error: missing input file path\n")
        _print_usage(sys.stderr)
        return 2

    try:
        ledger_ctx = load_strict_context(opts["ledger_context"])
    except LedgerIOError as exc:
        payload = _failure([{"code": exc.code, "detail": exc.detail}])
        _emit_error_or_json(payload, as_json)
        return 2

    try:
        fmt, _version, header, rows, legacy_flag = read_tabular_file_ex(opts["input"])
    except LedgerIOError as exc:
        exit_code = 2 if exc.code in ("unsupported_extension", "file_not_found", "file_unreadable") else 1
        payload = _failure([{"code": exc.code, "detail": exc.detail}])
        _emit_error_or_json(payload, as_json)
        return exit_code

    if legacy_flag:
        payload = _failure([{
            "code": "legacy_xlsx_six_sheets",
            "detail": "legacy 6-sheet XLSX workbook detected; convert to 18-column standard table first",
        }], extra={"format": fmt})
        if as_json:
            _emit_json(payload)
        else:
            _emit_text(payload)
        return 1

    try:
        ensure_strict_context_members(ledger_ctx, header, rows)
    except LedgerIOError as exc:
        payload = _failure([{"code": exc.code, "detail": exc.detail}])
        _emit_error_or_json(payload, as_json)
        return 2

    result = validate_table(header, rows, ledger_ctx, max_errors=opts["max_errors"])
    payload = {
        "ok": result["ok"],
        "mode": "strict_context",
        "deliverable": bool(result["ok"]),
        "format": fmt,
        "rows": result["rows"],
        "total_errors": result["total_errors"],
        "truncated": result["truncated"],
        "errors": result["errors"],
    }
    if as_json:
        _emit_json(payload)
    else:
        _emit_text(payload)
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
