#!/usr/bin/env python3
"""Rule pack v2 cross-engine parity checker (Rust vs Python).

Currently supports `--validation` (V2-1). Runs `cargo test -p rstar-autoparse
--test v2_validation` with `RSTAR_V2_PARITY_DUMP`, runs the independent Python
validator in `skills/rstar-rule-author/scripts/`, and asserts exact parity on
`(ok, code, field)` across every vector case (including legacy v1 rejections).
"""

import base64
import json
import os
import subprocess
import sys
import tempfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKILL_SCRIPTS = os.path.join(REPO_ROOT, "skills", "rstar-rule-author", "scripts")
VEC_PATH = os.path.join(
    REPO_ROOT, "docs", "rules", "v2", "test-vectors", "validation-cases.json"
)
VEC_DIR = os.path.dirname(VEC_PATH)

sys.dont_write_bytecode = True
sys.path.insert(0, SKILL_SCRIPTS)

from rule_common import MAX_JSON_BYTES, RuleError, ji64, parse_raw  # noqa: E402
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


def main(argv):
    if argv != ["--validation"]:
        print("usage: check-rule-v2-parity.py --validation", file=sys.stderr)
        return 2
    return check_validation()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
