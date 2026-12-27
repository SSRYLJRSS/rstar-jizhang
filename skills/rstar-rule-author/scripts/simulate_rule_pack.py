#!/usr/bin/env python3
# Simulate a Rstar rule pack v1 against a fixture (Python 3.8+ stdlib only).
# Usage: simulate_rule_pack.py --pack <file> --fixture <file> [--overrides <file>] [--json]
# Exit codes: 0 simulated (including no match), 1 content invalid, 2 usage/IO/size limit.

import json
import os
import stat as stat_module
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import (  # noqa: E402
    MAX_FIXTURE_BYTES,
    MAX_JSON_BYTES,
    RuleError,
    ji64,
    parse_error_detail,
    parse_raw,
)
from rule_sim import (  # noqa: E402
    empty_overrides,
    parse_fixture_value,
    parse_overrides_value,
    simulate_packs,
    simulate_v2_packs,
)
from rule_validate import compile_pack, compile_v2_pack  # noqa: E402

USAGE = "usage: simulate_rule_pack.py --pack <file> --fixture <file> [--overrides <file>] [--json]"


class EnvError(Exception):
    pass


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


def parse_args(argv):
    options = {"--pack": None, "--fixture": None, "--overrides": None}
    as_json = False
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--json":
            as_json = True
            index += 1
        elif arg in options:
            if options[arg] is not None:
                return None, False, "duplicate option " + arg
            if index + 1 >= len(argv):
                return None, False, "missing value for " + arg
            options[arg] = argv[index + 1]
            index += 2
        else:
            return None, False, "unknown argument"
    if options["--pack"] is None:
        return None, False, "missing --pack"
    if options["--fixture"] is None:
        return None, False, "missing --fixture"
    return options, as_json, None


def read_file_bytes(path, max_bytes, size_is_env_error):
    try:
        info = os.stat(path)
    except OSError:
        raise EnvError("input file not found or not readable")
    if stat_module.S_ISDIR(info.st_mode):
        raise EnvError("input path is a directory")
    if info.st_size > max_bytes:
        if size_is_env_error:
            raise EnvError("input file exceeds size limit")
        raise RuleError("file_too_large", None, parse_error_detail("file_too_large"))
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise EnvError("input file not readable")


def emit_content_error(code, field, detail, as_json):
    err = {
        "code": code,
        "path": field if field not in (None, "") else None,
        "detail": detail,
    }
    if as_json:
        write_stdout(
            json.dumps({"ok": False, "errors": [err]}, ensure_ascii=False, separators=(",", ":"))
        )
    else:
        if err["path"] is None:
            write_stdout("%s: %s" % (code, detail))
        else:
            write_stdout("%s: %s: %s" % (code, err["path"], detail))


def main(argv):
    options, as_json, usage_error = parse_args(argv)
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2

    try:
        pack_raw = read_file_bytes(options["--pack"], MAX_JSON_BYTES, False)
        fixture_raw = read_file_bytes(options["--fixture"], MAX_FIXTURE_BYTES, True)
        overrides_raw = None
        if options["--overrides"] is not None:
            overrides_raw = read_file_bytes(options["--overrides"], MAX_FIXTURE_BYTES, True)
    except EnvError as exc:
        write_stderr("error: " + str(exc))
        return 2
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    try:
        pack_value = parse_raw(pack_raw, MAX_JSON_BYTES)
        schema_value = (
            pack_value.get("schema") if isinstance(pack_value, dict) else None
        )
        is_v2 = ji64(schema_value) == 2 or (
            isinstance(schema_value, int)
            and not isinstance(schema_value, bool)
            and schema_value == 2
        )
        if is_v2:
            compile_v2_pack(pack_value)
            compiled = None
        else:
            compiled = compile_pack(pack_value)
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    try:
        fixture_value = parse_raw(fixture_raw, MAX_FIXTURE_BYTES)
        if not isinstance(fixture_value, dict):
            raise RuleError("invalid_json", "fixture", "fixture case must be object")
        if "fixture" not in fixture_value:
            raise RuleError("invalid_json", "fixture", "missing fixture object")
        fixture = (
            fixture_value["fixture"]
            if is_v2
            else parse_fixture_value(fixture_value["fixture"])
        )

        if overrides_raw is not None:
            overrides_value = parse_raw(overrides_raw, MAX_FIXTURE_BYTES)
            if not isinstance(overrides_value, dict):
                raise RuleError("invalid_json", "overrides", "overrides must be object")
            overrides = parse_overrides_value(overrides_value)
        elif "overrides" in fixture_value:
            overrides = parse_overrides_value(fixture_value["overrides"])
        else:
            overrides = empty_overrides()
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    try:
        if is_v2:
            result = simulate_v2_packs(
                [(0, pack_value)], fixture, overrides
            )
        else:
            result = simulate_packs([(0, compiled)], fixture, overrides)
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1
    if as_json:
        write_stdout(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    else:
        write_stdout(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
