#!/usr/bin/env python3
# Validate a Rstar rule pack v1 file (Python 3.8+ standard library only).
# Exit codes: 0 valid, 1 content invalid, 2 usage/environment error.

import json
import os
import stat as stat_module
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import MAX_JSON_BYTES, RuleError, parse_error_detail, parse_raw  # noqa: E402
from rule_validate import compile_pack, lint_warnings  # noqa: E402

USAGE = "usage: validate_rule_pack.py <path> [--json] [--lint]"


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
    for arg in argv:
        if arg == "--json":
            as_json = True
        elif arg == "--lint":
            lint = True
        elif arg.startswith("-"):
            return None, None, None, "unknown option"
        elif path is None:
            path = arg
        else:
            return None, None, None, "too many paths"
    if path is None:
        return None, None, None, "missing path"
    return path, as_json, lint, None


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
    path, as_json, lint, usage_error = parse_args(argv)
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

    try:
        value = parse_raw(raw, MAX_JSON_BYTES)
        pack = compile_pack(value)
    except RuleError as exc:
        emit_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    if as_json:
        if lint:
            write_stdout(
                json.dumps(
                    {"ok": True, "warnings": lint_warnings(pack)},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
            )
        else:
            write_stdout(json.dumps({"ok": True}, ensure_ascii=False, separators=(",", ":")))
    elif lint:
        write_stdout(
            json.dumps(
                {"ok": True, "warnings": lint_warnings(pack)},
                ensure_ascii=False,
                separators=(",", ":"),
            )
        )
    else:
        write_stdout("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
