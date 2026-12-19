#!/usr/bin/env python3
# Validate a Rstar standard-ledger-v1 CSV or XLSX file (pure stdlib, offline).
# Exit codes: 0 valid, 1 validation/content error, 2 usage/IO error.
# Error output is strictly desensitized: never echoes remarks, amounts, names, or paths.

import json
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from ledger_common import (  # noqa: E402
    DEFAULT_MAX_ERRORS,
    LedgerIOError,
    make_issue,
    normalize_ledger_context,
    read_tabular_file,
    validate_table,
)

MAX_CONTEXT_BYTES = 4 * 1024 * 1024


def _emit(result, as_json, stream=None):
    if stream is None:
        stream = sys.stdout
    if as_json:
        stream.write(json.dumps(result, ensure_ascii=False, separators=(",", ":")) + "\n")
        return
    if result.get("ok"):
        stream.write("OK (%s, %d rows)\n" % (result.get("format", "unknown"), result.get("rows", 0)))
        return
    errors = result.get("errors", [])
    for err in errors:
        row = "-" if err.get("row") is None else str(err.get("row"))
        col = "-" if err.get("column") is None else str(err.get("column"))
        stream.write("ERROR %s row=%s col=%s: %s\n" % (err.get("code"), row, col, err.get("detail")))
    total = result.get("total_errors", len(errors))
    if result.get("truncated"):
        stream.write("... truncated (%d total errors)\n" % total)


def _load_context(path):
    if not os.path.isfile(path):
        raise LedgerIOError("context_not_found", "ledger context file does not exist")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_CONTEXT_BYTES + 1)
    except OSError:
        raise LedgerIOError("context_unreadable", "ledger context file cannot be read")
    if len(raw) > MAX_CONTEXT_BYTES:
        raise LedgerIOError("context_too_large", "ledger context file exceeds size limit")
    try:
        text = raw.decode("utf-8-sig")
        data = json.loads(text)
    except (UnicodeDecodeError, ValueError):
        raise LedgerIOError("invalid_context", "ledger context must be valid UTF-8 JSON")
    return data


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
    if opts["input"] is None:
        return None, "missing input file path"
    return opts, None


def _print_usage(stream):
    stream.write(
        "usage: validate_ledger_table.py <file.csv|file.xlsx> "
        "[--json] [--book-base ISO] [--book-decimals 0|2] "
        "[--ledger-context ctx.json] [--max-errors N]\n"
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
    try:
        raw_ctx = _load_context(opts["ledger_context"]) if opts["ledger_context"] else None
        ledger_ctx = normalize_ledger_context(raw_ctx, opts["book_base"], opts["book_decimals"])
    except LedgerIOError as exc:
        out = {
            "ok": False,
            "format": "unknown",
            "rows": 0,
            "total_errors": 1,
            "truncated": False,
            "errors": [make_issue(exc.code, None, None, exc.detail)],
        }
        _emit(out, as_json, sys.stdout if as_json else sys.stderr)
        return 2

    try:
        fmt, header, rows, legacy_flag = read_tabular_file(opts["input"])
    except LedgerIOError as exc:
        exit_code = 2 if exc.code in ("unsupported_extension", "file_not_found", "file_unreadable") else 1
        out = {
            "ok": False,
            "format": "unknown",
            "rows": 0,
            "total_errors": 1,
            "truncated": False,
            "errors": [make_issue(exc.code, None, None, exc.detail)],
        }
        _emit(out, as_json, sys.stdout if as_json else sys.stderr)
        return exit_code

    if legacy_flag:
        out = {
            "ok": False,
            "format": fmt,
            "rows": 0,
            "total_errors": 1,
            "truncated": False,
            "errors": [
                make_issue(
                    "legacy_xlsx_six_sheets",
                    None,
                    None,
                    "legacy 6-sheet XLSX workbook detected; convert to 18-column standard table first",
                )
            ],
        }
        _emit(out, as_json)
        return 1

    result = validate_table(header, rows, ledger_ctx, max_errors=opts["max_errors"])
    result = {
        "ok": result["ok"],
        "format": fmt,
        "rows": result["rows"],
        "total_errors": result["total_errors"],
        "truncated": result["truncated"],
        "errors": result["errors"],
    }
    _emit(result, as_json)
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
