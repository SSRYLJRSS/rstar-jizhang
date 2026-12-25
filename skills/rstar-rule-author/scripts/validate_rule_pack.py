#!/usr/bin/env python3
# Validate a Rstar rule pack v1 file (Python 3.8+ standard library only).
# Exit codes: 0 valid, 1 content invalid, 2 usage/environment error.

import json
import os
import stat as stat_module
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import MAX_JSON_BYTES, RuleError, ji64, parse_error_detail, parse_raw  # noqa: E402
from rule_validate import compile_pack, compile_v2_pack, lint_warnings  # noqa: E402

USAGE = "usage: validate_rule_pack.py <path> [--schema <1|2>] [--json] [--lint]"


def write_stdout(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stdout, "buffer"):
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    else:
        sys.stdout.write(text + "\n")


def write_stderr(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stderr, "buffer"):
        sys.stderr.buffer.write(data)
        sys.stderr.buffer.flush()
    else:
        sys.stderr.write(text + "\n")


def error_object(code, field, detail):
    path_value = field if field not in (None, "") else None
    return {"code": code, "path": path_value, "detail": detail}


def parse_args(argv):
    path = None
    as_json = False
    lint = False
    schema_mode = None
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--json":
            as_json = True
            index += 1
        elif arg == "--lint":
            lint = True
            index += 1
        elif arg == "--schema":
            if index + 1 >= len(argv) or schema_mode is not None:
                return None, None, None, None, "invalid --schema option"
            val = argv[index + 1]
            if val not in ("1", "2"):
                return None, None, None, None, "--schema must be 1 or 2"
            schema_mode = int(val)
            index += 2
        elif arg.startswith("--schema="):
            if schema_mode is not None:
                return None, None, None, None, "duplicate --schema option"
            val = arg[len("--schema=") :]
            if val not in ("1", "2"):
                return None, None, None, None, "--schema must be 1 or 2"
            schema_mode = int(val)
            index += 1
        elif arg.startswith("-"):
            return None, None, None, None, "unknown option"
        elif path is None:
            path = arg
            index += 1
        else:
            return None, None, None, None, "too many paths"
    if path is None:
        return None, None, None, None, "missing path"
    return path, as_json, lint, schema_mode, None


def emit_error(code, field, detail, as_json):
    err = error_object(code, field, detail)
    if as_json:
        write_stdout(json.dumps({"ok": False, "errors": [err]}, ensure_ascii=False, separators=(",", ":")))
    else:
        path_value = err["path"]
        if path_value is None:
            write_stdout("%s: %s" % (code, detail))
        else:
            write_stdout("%s: %s: %s" % (code, path_value, detail))


def main(argv):
    path, as_json, lint, schema_mode, usage_error = parse_args(argv)
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2

    try:
        info = os.stat(path)
    except OSError:
        write_stderr("error: input file not found or not readable")
        return 2
    if stat_module.S_ISDIR(info.st_mode):
        write_stderr("error: input path is a directory")
        return 2
    if info.st_size > MAX_JSON_BYTES:
        emit_error("file_too_large", None, parse_error_detail("file_too_large"), as_json)
        return 1
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except OSError:
        write_stderr("error: input file not readable")
        return 2

    is_v2 = False
    try:
        value = parse_raw(raw, MAX_JSON_BYTES)
        if schema_mode == 2:
            is_v2 = True
            pack = compile_v2_pack(value)
        elif schema_mode == 1:
            pack = compile_pack(value)
        elif isinstance(value, dict) and ji64(value.get("schema")) == 2:
            is_v2 = True
            pack = compile_v2_pack(value)
        else:
            pack = compile_pack(value)
    except RuleError as exc:
        emit_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    if as_json:
        if lint:
            warnings = [] if is_v2 else lint_warnings(pack)
            write_stdout(
                json.dumps(
                    {"ok": True, "warnings": warnings},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
            )
        else:
            write_stdout(json.dumps({"ok": True}, ensure_ascii=False, separators=(",", ":")))
    elif lint:
        warnings = [] if is_v2 else lint_warnings(pack)
        write_stdout(
            json.dumps(
                {"ok": True, "warnings": warnings},
                ensure_ascii=False,
                separators=(",", ":"),
            )
        )
    else:
        write_stdout("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
