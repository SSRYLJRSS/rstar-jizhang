#!/usr/bin/env python3
"""Rule pack v2 cross-engine parity checker (Rust vs Python).

Supports `--validation` (V2-1), `--simulate` (V2-2 I7) and `--all`.
`--validation` runs `cargo test -p rstar-autoparse --test v2_validation` with
`RSTAR_V2_PARITY_DUMP`, runs the independent Python validator in
`skills/rstar-rule-author/scripts/`, and asserts exact parity on
`(ok, code, field)` across every vector case (including legacy v1 rejections).
`--simulate` runs `cargo test -p rstar-autoparse v2_simulate_parity` with
`RSTAR_V2_SIM_PARITY_DUMP` and asserts strict `expect == Rust == Python`
equality on every simulate vector.
"""

import base64
import json
import os
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKILL_SCRIPTS = os.path.join(REPO_ROOT, "skills", "rstar-rule-author", "scripts")
VEC_PATH = os.path.join(
    REPO_ROOT, "docs", "rules", "v2", "test-vectors", "validation-cases.json"
)
VEC_DIR = os.path.dirname(VEC_PATH)
SIM_PATH = os.path.join(
    REPO_ROOT, "docs", "rules", "v2", "test-vectors", "simulate-cases.json"
)

sys.path.insert(0, SKILL_SCRIPTS)

from rule_common import MAX_JSON_BYTES, RuleError, ji64, parse_raw  # noqa: E402
from rule_sim import simulate_v2_packs  # noqa: E402
from rule_validate import compile_pack, compile_v2_pack  # noqa: E402


def run_python_case(case):
    parser = case.get("parser", "v2")
    if "rawBase64" in case:
        raw = base64.b64decode(case["rawBase64"].encode("ascii"), validate=True)
    elif "input" in case:
        path = os.path.normpath(os.path.join(VEC_DIR, case["input"]))
        with open(path, "rb") as handle:
            raw = handle.read()
    else:
        raw = json.dumps(
            case["sample"], ensure_ascii=False, separators=(",", ":")
        ).encode("utf-8")

    try:
        parsed = parse_raw(raw, MAX_JSON_BYTES)
        if parser == "v1-legacy":
            compile_pack(parsed)
        elif isinstance(parsed, dict) and ji64(parsed.get("schema")) == 2:
            compile_v2_pack(parsed)
        else:
            compile_pack(parsed)
        return {"ok": True, "code": None, "field": None}
    except RuleError as exc:
        return {"ok": False, "code": exc.code, "field": exc.field}


def check_validation():
    with open(VEC_PATH, "r", encoding="utf-8") as handle:
        doc = json.load(handle)
    cases = doc["cases"]

    fd, dump_path = tempfile.mkstemp(prefix="rstar-v2-parity-", suffix=".json")
    os.close(fd)
    try:
        env = dict(os.environ)
        env["RSTAR_V2_PARITY_DUMP"] = dump_path
        proc = subprocess.run(
            ["cargo", "test", "-p", "rstar-autoparse", "--test", "v2_validation"],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if proc.returncode != 0:
            print("FAIL: cargo test v2_validation failed")
            print(proc.stdout)
            print(proc.stderr)
            return 1
        with open(dump_path, "r", encoding="utf-8") as handle:
            rust_rows = {row["id"]: row for row in json.load(handle)}
    finally:
        if os.path.exists(dump_path):
            os.remove(dump_path)

    mismatches = []
    for case in cases:
        cid = case["id"]
        exp = case["expect"]
        py = run_python_case(case)
        rs = rust_rows.get(cid)
        if rs is None:
            mismatches.append(f"{cid}: missing from Rust parity dump")
            continue
        exp_t = (exp["ok"], exp.get("code"), exp.get("field"))
        py_t = (py["ok"], py["code"], py["field"])
        rs_t = (rs["ok"], rs["code"], rs["field"])
        if py_t != exp_t or rs_t != exp_t or py_t != rs_t:
            mismatches.append(
                f"{cid}: expect={exp_t} rust={rs_t} python={py_t}"
            )

    if mismatches:
        print(f"FAIL: {len(mismatches)} parity mismatches:")
        for line in mismatches:
            print("  " + line)
        return 1

    print(f"check-rule-v2-parity --validation: PASS ({len(cases)} cases, Rust == Python == expect)")
    return 0


def _strict_diff(left, right, path):
    if left is None or right is None:
        if left is right:
            return None
        return (path, left, right)
    if isinstance(left, bool) or isinstance(right, bool):
        if type(left) is not type(right) or left != right:
            return (path, left, right)
        return None
    if isinstance(left, int) and isinstance(right, int):
        if left != right:
            return (path, left, right)
        return None
    if isinstance(left, str) and isinstance(right, str):
        if left != right:
            return (path, left, right)
        return None
    if isinstance(left, list) and isinstance(right, list):
        if len(left) != len(right):
            return (path, left, right)
        for index, (left_item, right_item) in enumerate(zip(left, right)):
            diff = _strict_diff(
                left_item, right_item, "%s[%d]" % (path, index)
            )
            if diff is not None:
                return diff
        return None
    if isinstance(left, dict) and isinstance(right, dict):
        if set(left.keys()) != set(right.keys()):
            return (
                path + ".<keys>",
                sorted(left.keys()),
                sorted(right.keys()),
            )
        for key in sorted(left.keys()):
            diff = _strict_diff(left[key], right[key], path + "." + key)
            if diff is not None:
                return diff
        return None
    return (path, left, right)


def _format_value(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def check_simulate():
    with open(SIM_PATH, "r", encoding="utf-8") as handle:
        doc = json.load(handle)
    if (
        doc.get("vectorSchema") != 2
        or doc.get("suite") != "simulate"
        or doc.get("spec") != "rule-pack-v2"
    ):
        print("FAIL: simulate-cases.json envelope mismatch")
        return 1
    cases = doc.get("cases")
    if not isinstance(cases, list):
        print("FAIL: simulate-cases.json cases must be an array")
        return 1

    fd, dump_path = tempfile.mkstemp(
        prefix="rstar-v2-sim-parity-", suffix=".json"
    )
    os.close(fd)
    try:
        env = dict(os.environ)
        env["RSTAR_V2_SIM_PARITY_DUMP"] = dump_path
        proc = subprocess.run(
            ["cargo", "test", "-p", "rstar-autoparse", "v2_simulate_parity"],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if proc.returncode != 0:
            print("FAIL: cargo test v2_simulate_parity failed")
            print(proc.stdout)
            print(proc.stderr)
            return 1
        try:
            with open(dump_path, "r", encoding="utf-8") as handle:
                dump_rows = json.load(handle)
        except (OSError, ValueError) as exc:
            print(
                "FAIL: Rust simulate parity dump unreadable: %s" % exc
            )
            return 1
    finally:
        if os.path.exists(dump_path):
            os.remove(dump_path)

    if not isinstance(dump_rows, list):
        print("FAIL: Rust simulate parity dump must be a JSON array")
        return 1
    rust_rows = {}
    for row in dump_rows:
        if isinstance(row, dict) and isinstance(row.get("id"), str):
            rust_rows[row["id"]] = row.get("result")

    mismatches = []
    for case in cases:
        cid = case.get("id")
        expected = case.get("expect")
        if not isinstance(cid, str) or expected is None:
            mismatches.append(
                (cid, "$", "invalid case", None, None)
            )
            continue
        try:
            python = simulate_v2_packs(
                case.get("packs"),
                case.get("fixture"),
                case.get("overrides"),
                preferred_pack_id=case.get("preferredPackId"),
                ruleset=case.get("ruleset"),
            )
        except RuleError as exc:
            mismatches.append(
                (cid, "$", "python raised RuleError", exc.code, expected)
            )
            continue
        if cid not in rust_rows:
            mismatches.append(
                (cid, "$", "missing from Rust dump", None, expected)
            )
            continue
        rust = rust_rows[cid]
        diff = _strict_diff(expected, rust, "$")
        if diff is not None:
            mismatches.append((cid, diff[0], "expect vs rust", diff[1], diff[2]))
            continue
        diff = _strict_diff(expected, python, "$")
        if diff is not None:
            mismatches.append(
                (cid, diff[0], "expect vs python", diff[1], diff[2])
            )
            continue
        diff = _strict_diff(rust, python, "$")
        if diff is not None:
            mismatches.append(
                (cid, diff[0], "rust vs python", diff[1], diff[2])
            )

    if mismatches:
        print(
            "FAIL: %d simulate parity mismatches (first: caseId=%s path=%s)"
            % (len(mismatches), mismatches[0][0], mismatches[0][1])
        )
        for cid, path, label, left, right in mismatches[:20]:
            print(
                "  %s [%s] %s: left=%s right=%s"
                % (
                    cid,
                    path,
                    label,
                    _format_value(left),
                    _format_value(right),
                )
            )
        if len(mismatches) > 20:
            print(
                "  ... %d more mismatches omitted" % (len(mismatches) - 20)
            )
        return 1

    print(
        f"check-rule-v2-parity --simulate: PASS ({len(cases)} simulate cases, Rust == Python == expect)"
    )
    return 0


def main(argv):
    if argv == ["--validation"]:
        return check_validation()
    if argv == ["--simulate"]:
        return check_simulate()
    if argv == ["--all"]:
        validation_status = check_validation()
        if validation_status != 0:
            return validation_status
        return check_simulate()
    if argv == []:
        print(
            "usage: check-rule-v2-parity.py --validation | --simulate | --all",
            file=sys.stderr,
        )
        return 2
    print(
        "usage: check-rule-v2-parity.py --validation | --simulate | --all",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
