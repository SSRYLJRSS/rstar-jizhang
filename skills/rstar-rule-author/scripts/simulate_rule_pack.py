#!/usr/bin/env python3
# Simulate a Rstar rule pack v1/v2 against fixtures (Python 3.8+ stdlib only).
# Usage: simulate_rule_pack.py --pack <file> (--fixture <file> | --batch <dir|file>)
#        [--overrides <file>] [--json] [--check-expect] [--summary]
# Exit codes: 0 simulated, 1 content invalid or expectation check failed,
# 2 usage/IO/size limit.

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
    prepare_v2_packs,
    simulate_packs,
    simulate_v2_prepared_packs,
)
from rule_validate import compile_pack  # noqa: E402

USAGE = (
    "usage: simulate_rule_pack.py --pack <file> "
    "(--fixture <file> | --batch <dir|file>) [--overrides <file>] "
    "[--json] [--check-expect] [--summary]"
)
MAX_BATCH_CASES = 500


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
    options = {"--pack": None, "--fixture": None, "--batch": None, "--overrides": None}
    flags = {"json": False, "check_expect": False, "summary": False}
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--json":
            flags["json"] = True
            index += 1
        elif arg == "--check-expect":
            flags["check_expect"] = True
            index += 1
        elif arg == "--summary":
            flags["summary"] = True
            index += 1
        elif arg in options:
            if options[arg] is not None:
                return options, flags, "duplicate option " + arg
            if index + 1 >= len(argv):
                return options, flags, "missing value for " + arg
            options[arg] = argv[index + 1]
            index += 2
        else:
            return options, flags, "unknown argument"
    if options["--pack"] is None:
        return options, flags, "missing --pack"
    if options["--fixture"] is not None and options["--batch"] is not None:
        return options, flags, "--fixture and --batch are mutually exclusive"
    if options["--fixture"] is None and options["--batch"] is None:
        return options, flags, "missing --fixture"
    if flags["json"] and flags["summary"]:
        return options, flags, "--json and --summary are mutually exclusive"
    return options, flags, None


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


def discover_batch_files(path):
    try:
        info = os.stat(path)
    except OSError:
        raise EnvError("batch path not found or not readable")
    if stat_module.S_ISDIR(info.st_mode):
        found = []
        try:
            for dirpath, dirnames, filenames in os.walk(path):
                dirnames[:] = sorted(
                    name for name in dirnames if not name.startswith(".")
                )
                for name in sorted(filenames):
                    if name.endswith(".case.json"):
                        full = os.path.join(dirpath, name)
                        rel = os.path.relpath(full, path).replace(os.sep, "/")
                        found.append((rel, full))
        except OSError:
            raise EnvError("batch directory not readable")
        if not found:
            raise EnvError("batch directory has no .case.json files")
        found.sort(key=lambda item: item[0])
        return found
    return [(os.path.basename(path), path)]


def parse_case_file(path):
    raw = read_file_bytes(path, MAX_FIXTURE_BYTES, True)
    value = parse_raw(raw, MAX_FIXTURE_BYTES)
    if not isinstance(value, dict):
        raise RuleError("invalid_json", "fixture", "fixture case must be object")
    if "fixture" not in value:
        raise RuleError("invalid_json", "fixture", "missing fixture object")
    return value


def resolve_overrides(case_value, shared_overrides):
    if shared_overrides is not None:
        return shared_overrides
    if "overrides" in case_value:
        return parse_overrides_value(case_value["overrides"])
    return empty_overrides()


def simulate_case(case_value, is_v2, prepared_packs, compiled, shared_overrides):
    fixture = (
        case_value["fixture"]
        if is_v2
        else parse_fixture_value(case_value["fixture"])
    )
    overrides = resolve_overrides(case_value, shared_overrides)
    if is_v2:
        return simulate_v2_prepared_packs(prepared_packs, fixture, overrides)
    return simulate_packs([(0, compiled)], fixture, overrides)


def plain_json(value):
    if value is None or isinstance(value, (str, bool)):
        return value
    number = ji64(value)
    if number is not None:
        return number
    if isinstance(value, list):
        return [plain_json(item) for item in value]
    if isinstance(value, dict):
        return dict((key, plain_json(item)) for key, item in value.items())
    return value


def expect_mismatch(expected, actual, path="$"):
    """Return the first mismatch path, using subset semantics for objects."""
    if isinstance(expected, dict):
        if not isinstance(actual, dict):
            return path
        for key in expected:
            if key not in actual:
                return path + "." + str(key)
            mismatch = expect_mismatch(expected[key], actual[key], path + "." + str(key))
            if mismatch is not None:
                return mismatch
        return None
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(expected) != len(actual):
            return path
        for index in range(len(expected)):
            mismatch = expect_mismatch(
                expected[index], actual[index], "%s[%d]" % (path, index)
            )
            if mismatch is not None:
                return mismatch
        return None
    if isinstance(expected, bool) or isinstance(actual, bool):
        if type(expected) is not type(actual) or expected != actual:
            return path
        return None
    if expected is None or actual is None:
        return None if expected is actual else path
    if isinstance(expected, int) and isinstance(actual, int):
        return None if expected == actual else path
    if isinstance(expected, str) and isinstance(actual, str):
        return None if expected == actual else path
    return path


def compare_case_expect(case_value, result):
    if "expect" not in case_value:
        return None, "$.expect"
    mismatch = expect_mismatch(
        plain_json(case_value["expect"]), plain_json(result)
    )
    return mismatch is None, mismatch


def fixture_meta(case_value, result):
    raw_fixture = case_value.get("fixture")
    package = ""
    mode = ""
    if isinstance(raw_fixture, dict):
        if isinstance(raw_fixture.get("package"), str):
            package = raw_fixture["package"]
        if isinstance(raw_fixture.get("mode"), str):
            mode = raw_fixture["mode"]
    expected = case_value.get("expect")
    scene = None
    positive = None
    if isinstance(expected, dict):
        if isinstance(expected.get("sceneId"), str):
            scene = expected["sceneId"]
        if isinstance(expected.get("outcome"), str):
            positive = expected["outcome"] == "matched"
    if scene is None and isinstance(case_value.get("scene"), str):
        scene = case_value["scene"]
    if scene is None and isinstance(result, dict) and isinstance(result.get("sceneId"), str):
        scene = result["sceneId"]
    if positive is None and isinstance(result, dict):
        positive = result.get("outcome") == "matched"
    if scene is None:
        scene = "（无场景）"
    if positive is None:
        positive = False
    overrides = case_value.get("overrides")
    if not isinstance(overrides, dict):
        overrides = {}
    return {
        "package": package,
        "mode": mode,
        "scene": scene,
        "positive": positive,
        "overrides": overrides,
    }


def make_record(rel_name, case_value, result, check_expect, check_summary=False):
    record = {
        "file": rel_name,
        "id": case_value.get("id") if isinstance(case_value.get("id"), str) else rel_name,
        "ok": True,
        "error": None,
        "expectOk": None,
        "expectPath": None,
        "result": result,
    }
    if case_value is not None:
        meta = fixture_meta(case_value, result)
        record["package"] = meta["package"]
        record["mode"] = meta["mode"]
        record["scene"] = meta["scene"]
        record["positive"] = meta["positive"]
    if case_value is not None and "expect" in case_value:
        ok, path = compare_case_expect(case_value, result)
        record["expectOk"] = ok
        record["expectPath"] = None if ok else path
        if not ok and (check_expect or check_summary):
            record["ok"] = False
    elif check_expect:
        record["ok"] = False
        record["expectOk"] = False
        record["expectPath"] = "$.expect"
        record["error"] = {
            "code": "missing_expect",
            "path": "expect",
            "detail": "fixture case has no expect object",
        }
    return record


def app_display_name(pack_value, is_v2, package):
    if not package:
        return "（未知应用）"
    if is_v2 and isinstance(pack_value, dict):
        apps = pack_value.get("apps")
        if isinstance(apps, list):
            for app in apps:
                if not isinstance(app, dict):
                    continue
                specs = app.get("packageNames")
                if not isinstance(specs, list):
                    continue
                matched = False
                for spec in specs:
                    if not isinstance(spec, str):
                        continue
                    if spec == package or (spec.endswith(".") and package.startswith(spec)):
                        matched = True
                        break
                if matched:
                    name = app.get("name")
                    if isinstance(name, str) and name and name != package:
                        return name + " · " + package
                    return package
    return package


def markdown_cell(text):
    return str(text).replace("|", "\\|").replace("\n", " ").replace("\r", " ")


def emit_summary(records, pack_value, is_v2):
    groups = {}
    order = []
    for record in records:
        package = record.get("package") or "（未知应用）"
        mode = record.get("mode") or "（未知方式）"
        scene = record.get("scene") or "（无场景）"
        key = (package, mode, scene)
        if key not in groups:
            groups[key] = {
                "pos_pass": 0,
                "pos_total": 0,
                "neg_pass": 0,
                "neg_total": 0,
            }
            order.append(key)
        row = groups[key]
        result = record.get("result")
        positive = record.get("positive")
        if not isinstance(positive, bool):
            positive = isinstance(result, dict) and result.get("outcome") == "matched"
        passed = record.get("ok") and record.get("expectOk") is not False
        if positive:
            row["pos_total"] += 1
            if passed:
                row["pos_pass"] += 1
        else:
            row["neg_total"] += 1
            if passed:
                row["neg_pass"] += 1
    lines = [
        "| 应用 | 方式 | 场景 | 正例 | 反例 | 结果 |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    failed = 0
    for key in order:
        package, mode, scene = key
        row = groups[key]
        row_passed = (
            row["pos_pass"] == row["pos_total"] and row["neg_pass"] == row["neg_total"]
        )
        if not row_passed:
            failed += 1
        pos_text = "%d/%d 通过" % (row["pos_pass"], row["pos_total"])
        neg_text = "%d/%d 通过" % (row["neg_pass"], row["neg_total"])
        lines.append(
            "| %s | %s | %s | %s | %s | %s |"
            % (
                markdown_cell(app_display_name(pack_value, is_v2, package)),
                markdown_cell(mode),
                markdown_cell(scene),
                pos_text,
                neg_text,
                "通过" if row_passed else "失败",
            )
        )
    if not order:
        lines.append("| （无用例） | - | - | 0/0 | 0/0 | 无 |")
    lines.append("")
    lines.append("共 %d 例，失败 %d 组。" % (len(records), failed))
    return "\n".join(lines)


def main(argv):
    options, flags, usage_error = parse_args(argv)
    as_json = flags["json"]
    check_expect = flags["check_expect"]
    summary = flags["summary"]
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2

    fixture_raw = None
    try:
        pack_raw = read_file_bytes(options["--pack"], MAX_JSON_BYTES, False)
        if options["--batch"] is None:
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

    batch_entries = None
    if options["--batch"] is not None:
        try:
            batch_entries = discover_batch_files(options["--batch"])
        except EnvError as exc:
            write_stderr("error: " + str(exc))
            return 2
        if len(batch_entries) > MAX_BATCH_CASES:
            write_stderr(
                "error: batch has %d cases, exceeds limit %d"
                % (len(batch_entries), MAX_BATCH_CASES)
            )
            return 2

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
            prepared_packs = prepare_v2_packs([(0, pack_value)])
            compiled = None
        else:
            prepared_packs = None
            compiled = compile_pack(pack_value)
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    shared_overrides = None
    try:
        if overrides_raw is not None:
            overrides_value = parse_raw(overrides_raw, MAX_FIXTURE_BYTES)
            if not isinstance(overrides_value, dict):
                raise RuleError("invalid_json", "overrides", "overrides must be object")
            shared_overrides = parse_overrides_value(overrides_value)
    except RuleError as exc:
        emit_content_error(exc.code, exc.field, exc.detail, as_json)
        return 1

    if options["--batch"] is None:
        try:
            case_value = parse_raw(fixture_raw, MAX_FIXTURE_BYTES)
            if not isinstance(case_value, dict):
                raise RuleError("invalid_json", "fixture", "fixture case must be object")
            if "fixture" not in case_value:
                raise RuleError("invalid_json", "fixture", "missing fixture object")
            result = simulate_case(
                case_value, is_v2, prepared_packs, compiled, shared_overrides
            )
        except RuleError as exc:
            emit_content_error(exc.code, exc.field, exc.detail, as_json)
            return 1

        if summary:
            record = make_record(
                os.path.basename(options["--fixture"]),
                case_value,
                result,
                check_expect,
                check_summary=True,
            )
            write_stdout(emit_summary([record], pack_value, is_v2))
            if not record["ok"]:
                return 1
            return 0

        if as_json:
            write_stdout(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
        else:
            write_stdout(json.dumps(result, ensure_ascii=False, indent=2))
        if check_expect:
            if "expect" not in case_value:
                write_stderr("error: fixture case has no expect")
                return 1
            ok, path = compare_case_expect(case_value, result)
            if not ok:
                write_stderr("error: expect mismatch at " + str(path))
                return 1
        return 0

    records = []
    failed = 0
    for rel_name, full_path in batch_entries:
        try:
            case_value = parse_case_file(full_path)
        except EnvError as exc:
            write_stderr("error: " + rel_name + ": " + str(exc))
            return 2
        except RuleError as exc:
            record = {
                "file": rel_name,
                "id": rel_name,
                "ok": False,
                "error": {
                    "code": exc.code,
                    "path": exc.field if exc.field not in (None, "") else None,
                    "detail": exc.detail,
                },
                "expectOk": None,
                "expectPath": None,
                "result": None,
            }
            records.append(record)
            failed += 1
            continue
        try:
            result = simulate_case(
                case_value, is_v2, prepared_packs, compiled, shared_overrides
            )
        except RuleError as exc:
            record = {
                "file": rel_name,
                "id": case_value.get("id") if isinstance(case_value.get("id"), str) else rel_name,
                "ok": False,
                "error": {
                    "code": exc.code,
                    "path": exc.field if exc.field not in (None, "") else None,
                    "detail": exc.detail,
                },
                "expectOk": None,
                "expectPath": None,
                "result": None,
            }
            records.append(record)
            failed += 1
            continue
        record = make_record(
            rel_name, case_value, result, check_expect, check_summary=summary
        )
        if not record["ok"]:
            failed += 1
        records.append(record)

    if summary:
        write_stdout(emit_summary(records, pack_value, is_v2))
    else:
        output = {
            "ok": failed == 0,
            "checkedExpect": bool(check_expect),
            "total": len(records),
            "failed": failed,
            "cases": records,
        }
        if as_json:
            write_stdout(json.dumps(output, ensure_ascii=False, separators=(",", ":")))
        else:
            write_stdout(json.dumps(output, ensure_ascii=False, indent=2))
    return 1 if failed > 0 else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
