#!/usr/bin/env python3
# Offline helper for standard-ledger-v2 h1 import keys and duplicate reports.
# Pure Python 3.8+ standard library, zero network, zero subprocess, zero float.
# Output never echoes raw order ids or full import key values in reports.

import json
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402


def _emit(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")


def _parse_args(argv):
    if not argv:
        return None, "missing subcommand"
    command = argv[0]
    if command in ("-h", "--help"):
        return "HELP", None
    opts = {"command": command, "json": False}
    idx = 1
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--json":
            opts["json"] = True
            idx += 1
        elif arg in ("--source-kind", "--order-id", "--value", "--ledger"):
            if idx + 1 >= len(argv):
                return None, "missing value for " + arg
            opts[arg[2:].replace("-", "_")] = argv[idx + 1]
            idx += 2
        elif arg in ("-h", "--help"):
            return "HELP", None
        else:
            return None, "unknown option"
    if command not in ("make", "validate", "report"):
        return None, "unknown subcommand"
    return opts, None


def _usage(stream):
    stream.write(
        "usage: import_key.py make --source-kind <kind> --order-id <text> [--json]\n"
        "       import_key.py validate --value <h1:...> [--json]\n"
        "       import_key.py report --ledger <v2.csv|v2.xlsx>\n"
    )


def _cmd_make(opts):
    source_kind = opts.get("source_kind")
    if source_kind is None or opts.get("order_id") is None:
        sys.stderr.write("error: make requires --source-kind and --order-id\n")
        _usage(sys.stderr)
        return 2
    if source_kind not in lc.V2_IMPORT_KEY_SOURCES:
        if opts["json"]:
            _emit({"ok": False, "errors": [{"code": "source_kind_invalid", "detail": "source kind is not in the fixed lowercase enum"}]})
        else:
            sys.stderr.write("error: source_kind_invalid: source kind is not in the fixed lowercase enum\n")
        return 2
    key = lc.make_h1_import_key(source_kind, opts["order_id"])
    if opts["json"]:
        _emit({"ok": True, "source_kind": source_kind, "key": key})
    else:
        sys.stdout.write((key if key is not None else "NULL") + "\n")
    return 0


def _cmd_validate(opts):
    value = opts.get("value")
    if value is None:
        sys.stderr.write("error: validate requires --value\n")
        _usage(sys.stderr)
        return 2
    valid = lc.is_valid_h1_import_key(value)
    if opts["json"]:
        _emit({"ok": valid, "valid": valid})
    else:
        sys.stdout.write("valid\n" if valid else "invalid\n")
    return 0 if valid else 1


def _cmd_report(opts):
    path = opts.get("ledger")
    if path is None:
        sys.stderr.write("error: report requires --ledger\n")
        _usage(sys.stderr)
        return 2
    try:
        _fmt, version, header, rows, legacy_flag = lc.read_tabular_file_ex(path)
    except lc.LedgerIOError as exc:
        code = 2 if exc.code in ("unsupported_extension", "file_not_found", "file_unreadable") else 1
        _emit({"ok": False, "errors": [{"code": exc.code, "detail": exc.detail}]})
        return code
    if legacy_flag or version != "v2" or header != lc.STANDARD_HEADERS_V2:
        _emit({"ok": False, "errors": [{"code": "invalid_header", "detail": "duplicate report requires standard-ledger-v2 input"}]})
        return 1
    import_first = {}
    import_duplicates = {}
    key_first = {}
    key_duplicates = {}
    for row_num, cells in rows:
        if len(cells) != len(lc.STANDARD_HEADERS_V2):
            continue
        import_key = cells[27].strip()
        if lc.is_valid_h1_import_key(import_key):
            if import_key in import_first:
                import_duplicates.setdefault(import_key, [import_first[import_key]]).append(row_num)
            else:
                import_first[import_key] = row_num
        row_key = cells[19].strip()
        if lc.V2_ROW_KEY_RE.match(row_key) is not None:
            if row_key in key_first:
                key_duplicates.setdefault(row_key, [key_first[row_key]]).append(row_num)
            else:
                key_first[row_key] = row_num
    issues = []
    for rows_list in import_duplicates.values():
        issues.append({"code": "v2_import_key_duplicate", "rows": rows_list})
    for rows_list in key_duplicates.values():
        issues.append({"code": "v2_row_key_duplicate", "rows": rows_list})
    issues.sort(key=lambda item: (item["code"], item["rows"]))
    payload = {
        "ok": len(issues) == 0,
        "duplicate_import_key_groups": len(import_duplicates),
        "duplicate_row_key_groups": len(key_duplicates),
        "issues": issues,
        "truncated": False,
    }
    _emit(payload)
    return 0 if len(issues) == 0 else 1


def main(argv):
    opts, err = _parse_args(argv)
    if opts == "HELP":
        _usage(sys.stdout)
        return 0
    if err is not None:
        sys.stderr.write("error: " + err + "\n")
        _usage(sys.stderr)
        return 2
    if opts["command"] == "make":
        return _cmd_make(opts)
    if opts["command"] == "validate":
        return _cmd_validate(opts)
    return _cmd_report(opts)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
