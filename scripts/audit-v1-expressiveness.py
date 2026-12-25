#!/usr/bin/env python3
"""Audit v1 rule-pack expressiveness against the real Rust built-in baseline.

Standard library only. Executes the real `rstar-autoparse` oracle test
(`crates/rstar-autoparse/tests/expressiveness_oracle.rs`, covering a11y/notice/OCR)
and reuses the shared skill validator/simulator modules so validation and
evaluation semantics are the frozen v1 ones.

Usage:
  python scripts/audit-v1-expressiveness.py --check
  python scripts/audit-v1-expressiveness.py --write
  python scripts/audit-v1-expressiveness.py --check-official-coverage
"""

import json
import os
import subprocess
import sys

sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKILL_SCRIPTS = os.path.join(ROOT, "skills", "rstar-rule-author", "scripts")
sys.path.insert(0, SKILL_SCRIPTS)

from rule_common import MAX_JSON_BYTES, RuleError, parse_raw  # noqa: E402
from rule_sim import parse_fixture_value, simulate_packs  # noqa: E402
from rule_validate import compile_pack, lint_warnings  # noqa: E402

CASES_PATH = os.path.join(ROOT, "rules-source", "expressiveness-cases.json")
RESULT_PATH = os.path.join(ROOT, "rules-source", "expressiveness-audit-result.json")
OFFICIAL_SRC_PATH = os.path.join(ROOT, "rules-source", "official-v1.json")
REPORT_PATH = os.path.join(ROOT, "docs", "reports", "v1-expressiveness-audit.md")

DECISION_ID = "third-77-A-001"
CONFIRMED_BY = "owner Q77-2=A (2026-12-21); A1/A2/A3 third-category pending owner confirmation"
CONFIRMED_AT = "2026-12-21"
AUDIT_COMPLETED_AT = "2026-12-25"

EXPECTED_APPS = 10
EXPECTED_SCENES = 29


def read_json(path):
    with open(path, "rb") as handle:
        raw = handle.read()
    if len(raw) > MAX_JSON_BYTES:
        raise SystemExit("file_too_large: %s" % path)
    try:
        text = raw.decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise SystemExit("invalid_utf8: %s" % path)
    if text.startswith("\ufeff"):
        text = text[1:]
    return json.loads(text)


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def run_rust_oracle():
    """Run real rstar-autoparse built-in oracle (a11y/notice/OCR) and return map."""
    env = os.environ.copy()
    env["RSTAR_ORACLE_DUMP"] = "1"
    proc = subprocess.run(
        [
            "cargo",
            "test",
            "-p",
            "rstar-autoparse",
            "--test",
            "expressiveness_oracle",
            "--",
            "--nocapture",
        ],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        sys.stderr.write("FAIL real Rust built-in oracle failed (exit %d)\n" % proc.returncode)
        if proc.stdout:
            sys.stderr.write(proc.stdout[-4000:] + "\n")
        if proc.stderr:
            sys.stderr.write(proc.stderr[-4000:] + "\n")
        raise SystemExit(1)
    oracle = {}
    for line in proc.stdout.splitlines():
        if line.startswith("ORACLE_JSON:"):
            obj = json.loads(line[len("ORACLE_JSON:"):])
            oracle[obj["caseId"]] = obj["expect"]
    return oracle


def load_cases():
    doc = read_json(CASES_PATH)
    if not isinstance(doc, dict):
        raise SystemExit("cases file must be an object")
    if doc.get("schemaVersion") != 1 or doc.get("spec") != "rule-pack-v1":
        raise SystemExit("cases schemaVersion/spec mismatch")
    cases = doc.get("cases")
    if not isinstance(cases, list) or not cases:
        raise SystemExit("cases list missing")
    ids = set()
    apps = set()
    scenes = set()
    for index, case in enumerate(cases):
        if not isinstance(case, dict):
            raise SystemExit("case[%d] is not an object" % index)
        case_id = case.get("caseId")
        if not isinstance(case_id, str) or not case_id or case_id in ids:
            raise SystemExit("case[%d] invalid/duplicate caseId" % index)
        ids.add(case_id)
        apps.add(case.get("appKey"))
        scenes.add(case.get("sceneId"))
        cls = case.get("classification")
        v1cls = case.get("v1Class")
        is_partial = bool(case.get("partialOfficialV1"))
        if cls not in ("covered", "excluded"):
            raise SystemExit("%s invalid classification" % case_id)
        if cls == "covered" and v1cls != "组合可行":
            raise SystemExit("%s covered must be v1Class=组合可行" % case_id)
        if cls == "excluded":
            if is_partial and v1cls != "部分覆盖":
                raise SystemExit("%s partial excluded must be v1Class=部分覆盖" % case_id)
            if not is_partial and v1cls != "无法表达":
                raise SystemExit("%s excluded must be v1Class=无法表达" % case_id)
        if not isinstance(case.get("fixture"), dict) or not isinstance(case.get("expect"), dict):
            raise SystemExit("%s missing fixture/expect" % case_id)
        if not isinstance(case.get("reasons"), list) or not case["reasons"]:
            raise SystemExit("%s missing reasons" % case_id)
        if not isinstance(case.get("v1Gaps"), list) or not case["v1Gaps"]:
            raise SystemExit("%s missing v1Gaps" % case_id)
        if cls == "covered" or is_partial:
            rules = case.get("officialRuleIds")
            if not isinstance(rules, list) or not rules:
                raise SystemExit("%s missing officialRuleIds" % case_id)
            if not case.get("combination") or not case.get("risk"):
                raise SystemExit("%s missing combination/risk" % case_id)
    if len(apps) != EXPECTED_APPS:
        raise SystemExit("expected %d apps, found %d" % (EXPECTED_APPS, len(apps)))
    if len(scenes) != EXPECTED_SCENES:
        raise SystemExit("expected %d scenes, found %d" % (EXPECTED_SCENES, len(scenes)))
    return doc, cases


def load_official_source():
    with open(OFFICIAL_SRC_PATH, "rb") as handle:
        raw = handle.read()
    value = parse_raw(raw, MAX_JSON_BYTES)
    try:
        pack = compile_pack(value)
    except RuleError as exc:
        raise SystemExit("official-v1.json invalid: %s" % exc.code)
    warnings = lint_warnings(pack)
    if warnings:
        raise SystemExit("official-v1.json lint warnings: %s" % json.dumps(warnings, ensure_ascii=False))
    if pack["id"] != "rstar.official":
        raise SystemExit("official-v1.json id must be rstar.official")
    return value, pack


def simulate_fixture(compiled, fixture_dict):
    raw = json.dumps({"fixture": fixture_dict}, ensure_ascii=False).encode("utf-8")
    fixture_value = parse_raw(raw, MAX_JSON_BYTES)
    fixture = parse_fixture_value(fixture_value["fixture"])
    return simulate_packs([(0, compiled)], fixture, empty_overrides())


def simulate_case(compiled, case):
    return simulate_fixture(compiled, case["fixture"])


def empty_overrides():
    from rule_sim import empty_overrides as impl

    return impl()


def compare_match(case, result):
    exp = case["expect"]
    problems = []
    if result.get("matchedPackId") != "rstar.official":
        problems.append("matchedPackId=%r" % (result.get("matchedPackId"),))
    if result.get("matchedRuleId") not in case["officialRuleIds"]:
        problems.append("matchedRuleId=%r" % (result.get("matchedRuleId"),))
    if result.get("sceneId") != exp.get("sceneId"):
        problems.append("sceneId=%r expected %r" % (result.get("sceneId"), exp.get("sceneId")))
    if result.get("page") != exp.get("page"):
        problems.append("page=%r expected %r" % (result.get("page"), exp.get("page")))
    if result.get("draft") != exp.get("draft"):
        problems.append("draft mismatch: %r != %r" % (result.get("draft"), exp.get("draft")))
    if result.get("blocked") is not None:
        problems.append("blocked=%r" % (result.get("blocked"),))
    return problems


def verify_partial_counterexamples(compiled, case):
    """Prove why partialOfficialV1 cases are NOT full-semantics equivalent."""
    base = case["fixture"]
    problems = []

    def sim_texts(texts):
        fx = dict(base)
        fx["texts"] = texts
        return simulate_fixture(compiled, fx)

    # 1) 余额 normalization mismatch: built-in emits 支付宝, v1 emits 余额.
    r1 = sim_texts(["支付成功", "¥23.45", "交易方式", "余额", "完成"])
    if not r1.get("draft") or r1["draft"].get("accountName") != "余额":
        problems.append("counterexample 1 unexpected: %r" % (r1.get("draft"),))

    # 2) 元 suffix mismatch: built-in parses 2345, v1 fails to parse.
    r2 = sim_texts(["支付成功", "¥23.45元", "交易方式", "支付宝余额", "完成"])
    if r2.get("draft") is not None:
        problems.append("counterexample 2 unexpectedly matched: %r" % (r2.get("draft"),))

    # 3) refund/pending marker mismatch: built-in rejects, v1 still emits draft.
    for word in ("退款金额", "处理中"):
        r3 = sim_texts(["支付成功", "¥23.45", "交易方式", "支付宝余额", "完成", word])
        if r3.get("draft") is None:
            problems.append("counterexample 3 (%s) no longer diverges" % word)

    # 4) 支付方式 alone: built-in rejects, v1 still emits draft.
    r4 = sim_texts(["支付成功", "¥23.45", "支付方式", "支付宝余额", "完成"])
    if r4.get("draft") is None:
        problems.append("counterexample 4 (支付方式) no longer diverges")

    # 5) substring match: built-in rejects 订单支付成功通知, v1 matches.
    r5 = sim_texts(["订单支付成功通知", "¥23.45", "交易方式", "支付宝余额", "完成"])
    if r5.get("draft") is None:
        problems.append("counterexample 5 (substring) no longer diverges")

    return problems


def validate_official_coverage(pack, cases, result):
    covered = [c for c in cases if c["classification"] == "covered"]
    partial = [c for c in cases if c.get("partialOfficialV1")]
    excluded = [c for c in cases if c["classification"] == "excluded"]
    zero_cov = [c for c in excluded if not c.get("partialOfficialV1")]

    declared_keys = set()
    for case in covered + partial:
        app_matches = [
            app
            for app in pack["apps"]
            if set(app["package_names"] if "package_names" in app else [])
            == set(case["packageNames"])
        ]
        if not app_matches:
            raise SystemExit("%s: no official app with packageNames %r" % (case["caseId"], case["packageNames"]))
        for app in app_matches:
            scene_ids = {s["id"] for s in app["scenes"]}
            if case["sceneId"] not in scene_ids:
                raise SystemExit("%s: scene %s not declared" % (case["caseId"], case["sceneId"]))
            by_id = {r["id"]: r for r in app["rules"]}
            for rule_id in case["officialRuleIds"]:
                rule = by_id.get(rule_id)
                if rule is None:
                    raise SystemExit("%s: official rule %s missing" % (case["caseId"], rule_id))
                if rule["mode"] != case["mode"] or rule["scene"] != case["sceneId"]:
                    raise SystemExit("%s: official rule %s mode/scene mismatch" % (case["caseId"], rule_id))
                declared_keys.add((tuple(sorted(case["packageNames"])), case["sceneId"], case["mode"], rule_id))

    # Every rule in official-v1.json must be declared in v1Covered or partialOfficialV1.
    for app in pack["apps"]:
        pkgs = tuple(sorted(app["package_names"]))
        for rule in app["rules"]:
            key = (pkgs, rule["scene"], rule["mode"], rule["id"])
            if key not in declared_keys:
                raise SystemExit("official rule not mapped to v1Covered/partialCoverage: %s" % rule["id"])

    # Zero-coverage excluded items must never be matched by any official rule.
    declared_pairs = {(c["sceneId"], c["mode"]) for c in covered + partial}
    excluded_result = {item["id"]: item for item in result.get("excludedOrMinimalEngine", [])}
    for case in excluded:
        entry = excluded_result.get(case["caseId"])
        if entry is None or entry.get("decisionId") != DECISION_ID:
            raise SystemExit("%s missing decisionId %s" % (case["caseId"], DECISION_ID))
    for case in zero_cov:
        pair = (case["sceneId"], case["mode"])
        if pair in declared_pairs:
            raise SystemExit("zero-coverage excluded case %s shares scene+mode with official rule" % case["caseId"])
        for app in pack["apps"]:
            for rule in app["rules"]:
                if rule["scene"] == case["sceneId"] and rule["mode"] == case["mode"]:
                    raise SystemExit(
                        "zero-coverage excluded case %s matched by official rule %s" % (case["caseId"], rule["id"])
                    )

    partial_result = result.get("partialCoverage", [])
    if [item.get("id") for item in partial_result] != [c["caseId"] for c in partial]:
        raise SystemExit("partialCoverage list mismatch")

    decisions = result.get("thirdCategoryDecisions")
    if not isinstance(decisions, list) or not decisions:
        raise SystemExit("result missing thirdCategoryDecisions")
    decision = decisions[0]
    if decision.get("id") != DECISION_ID or decision.get("status") != "pending_owner_confirmation":
        raise SystemExit("third category decision must be pending_owner_confirmation")
    affected = decision.get("affectedCaseIds")
    excluded_ids = [c["caseId"] for c in excluded]
    if affected != excluded_ids:
        raise SystemExit("third category affectedCaseIds mismatch")

    # Verify exact B3 counts in summary and thirdCategoryDecisions.
    expected_counts = compute_counts(cases)
    summary = result.get("summary", {})
    for key in (
        "caseCount",
        "appCount",
        "sceneCount",
        "sceneModeCount",
        "coveredCount",
        "partialCoverageCount",
        "excludedCount",
        "zeroCoverageCount",
    ):
        if summary.get(key) != expected_counts[key]:
            raise SystemExit("summary.%s mismatch: %r != %r" % (key, summary.get(key), expected_counts[key]))
    for key in (
        "affectedAppCount",
        "affectedCaseCount",
        "affectedSceneCount",
        "affectedSceneModeCount",
        "zeroCoverageCaseCount",
        "zeroCoverageSceneCount",
        "zeroCoverageSceneModeCount",
        "partialCoverageCaseCount",
    ):
        if decision.get(key) != expected_counts[key]:
            raise SystemExit("decision.%s mismatch: %r != %r" % (key, decision.get(key), expected_counts[key]))

    options = decision.get("options")
    if not isinstance(options, list) or [o.get("id") for o in options] != ["A1", "A2", "A3"]:
        raise SystemExit("third category must list A1/A2/A3 options")
    for option in options:
        if not option.get("cost") or not option.get("impact"):
            raise SystemExit("option %s missing cost/impact" % option.get("id"))
    if not result.get("confirmedBy") or not result.get("confirmedAt"):
        raise SystemExit("result missing confirmedBy/confirmedAt")


def compute_counts(cases):
    covered = [c for c in cases if c["classification"] == "covered"]
    excluded = [c for c in cases if c["classification"] == "excluded"]
    partial = [c for c in excluded if c.get("partialOfficialV1")]
    zero_cov = [c for c in excluded if not c.get("partialOfficialV1")]
    return {
        "caseCount": len(cases),
        "appCount": len({c["appKey"] for c in cases}),
        "sceneCount": len({c["sceneId"] for c in cases}),
        "sceneModeCount": len({(c["sceneId"], c["mode"]) for c in cases}),
        "coveredCount": len(covered),
        "partialCoverageCount": len(partial),
        "excludedCount": len(excluded),
        "zeroCoverageCount": len(zero_cov),
        "affectedAppCount": len({c["appKey"] for c in excluded}),
        "affectedCaseCount": len(excluded),
        "affectedSceneCount": len({c["sceneId"] for c in excluded}),
        "affectedSceneModeCount": len({(c["sceneId"], c["mode"]) for c in excluded}),
        "zeroCoverageCaseCount": len(zero_cov),
        "zeroCoverageSceneCount": len({c["sceneId"] for c in zero_cov}),
        "zeroCoverageSceneModeCount": len({(c["sceneId"], c["mode"]) for c in zero_cov}),
        "partialCoverageCaseCount": len(partial),
    }


def build_result(cases):
    covered = []
    partial = []
    excluded = []
    for case in cases:
        if case["classification"] == "covered":
            covered.append(
                {
                    "id": case["caseId"],
                    "appKey": case["appKey"],
                    "packageNames": case["packageNames"],
                    "sceneId": case["sceneId"],
                    "mode": case["mode"],
                    "classification": case["v1Class"],
                    "builtinRuleId": case["builtinRuleId"],
                    "officialRuleIds": case["officialRuleIds"],
                    "combination": case["combination"],
                    "risk": case["risk"],
                    "notes": case["reasons"],
                }
            )
        else:
            is_partial = bool(case.get("partialOfficialV1"))
            item = {
                "id": case["caseId"],
                "appKey": case["appKey"],
                "packageNames": case["packageNames"],
                "sceneId": case["sceneId"],
                "mode": case["mode"],
                "builtinRuleId": case["builtinRuleId"],
                "classification": case["v1Class"],
                "partialOfficialV1": is_partial,
                "reasons": case["reasons"],
                "v1Gaps": case["v1Gaps"],
                "builtinRefs": case["builtinRefs"],
                "decisionId": DECISION_ID,
            }
            if is_partial:
                item["officialRuleIds"] = case["officialRuleIds"]
                item["risk"] = case["risk"]
                partial.append(
                    {
                        "id": case["caseId"],
                        "appKey": case["appKey"],
                        "packageNames": case["packageNames"],
                        "sceneId": case["sceneId"],
                        "mode": case["mode"],
                        "builtinRuleId": case["builtinRuleId"],
                        "officialRuleIds": case["officialRuleIds"],
                        "combination": case["combination"],
                        "risk": case["risk"],
                        "reason": case["reasons"][0],
                    }
                )
            excluded.append(item)

    counts = compute_counts(cases)
    excluded_ids = [item["id"] for item in excluded]
    decision = {
        "id": DECISION_ID,
        "status": "pending_owner_confirmation",
        "question": "Q77-2 A1/A2/A3 third-category confirmation required before 77-C built-in removal",
        "affectedAppCount": counts["affectedAppCount"],
        "affectedCaseCount": counts["affectedCaseCount"],
        "affectedSceneCount": counts["affectedSceneCount"],
        "affectedSceneModeCount": counts["affectedSceneModeCount"],
        "zeroCoverageCaseCount": counts["zeroCoverageCaseCount"],
        "zeroCoverageSceneCount": counts["zeroCoverageSceneCount"],
        "zeroCoverageSceneModeCount": counts["zeroCoverageSceneModeCount"],
        "partialCoverageCaseCount": counts["partialCoverageCaseCount"],
        "affectedCaseIds": excluded_ids,
        "note": (
            "Q77-2=A remains recorded (no full built-in fallback in release); real Rust built-in "
            "oracle shows 0/38 full-semantics equivalent items in v1 (2 standard-layout partial "
            "coverage items + 36 zero-coverage items). 77-C is paused until owner confirms A1/A2/A3."
        ),
        "options": [
            {
                "id": "A1",
                "title": "升级规则包版本并新增 v1 无法表达的声明式原语（先改 ADR/冻结规范，升级后重跑审计/77-C0）",
                "cost": (
                    "需要新 ADR 与 rule-pack-v2 规范/三端实现/校验器/模拟器/向量与 Skill 副本同步；"
                    "覆盖全部 %d 个 case（%d App / %d 唯一 scene / %d 唯一 scene+mode）。"
                    % (
                        counts["affectedCaseCount"],
                        counts["affectedAppCount"],
                        counts["affectedSceneCount"],
                        counts["affectedSceneModeCount"],
                    )
                ),
                "impact": "77-C0 与 77-C 延后到 v2 规范与重跑审计完成；能实现全量 38/38 声明式等价承接。",
            },
            {
                "id": "A2",
                "title": "保留最小系统规则引擎仅承接排除清单（不是整版内置兜底）",
                "cost": (
                    "在 Rust 侧为未等价的 %d 个 case（%d App / %d 唯一 scene / %d 唯一 scene+mode，"
                    "其中 %d 个零覆盖 case / %d 唯一 scene / %d 唯一 scene+mode，%d 个仅部分覆盖）"
                    "保留命令式判定/提取代码并另立 ADR。"
                    % (
                        counts["affectedCaseCount"],
                        counts["affectedAppCount"],
                        counts["affectedSceneCount"],
                        counts["affectedSceneModeCount"],
                        counts["zeroCoverageCaseCount"],
                        counts["zeroCoverageSceneCount"],
                        counts["zeroCoverageSceneModeCount"],
                        counts["partialCoverageCaseCount"],
                    )
                ),
                "impact": "长期双轨成本高，且与 Q77-2 A 目标存在偏离，需 owner 明确接受。",
            },
            {
                "id": "A3",
                "title": "缩小官方包首发覆盖，明确列出不自动记账或仅部分覆盖的 App/场景与影响",
                "cost": (
                    "v1 条件下无等价项（v1Covered=%d）；仅 %d 个标准版式部分覆盖项"
                    "（alipay/mybank a11y pay_success），其余 %d 个零覆盖 case（%d App / %d 唯一 scene / %d 唯一 scene+mode）"
                    "在删除内置后不自动记账，全部 %d 个 case（%d App / %d 唯一 scene / %d 唯一 scene+mode）"
                    "均需在 UI/发布说明告知影响。"
                    % (
                        counts["coveredCount"],
                        counts["partialCoverageCaseCount"],
                        counts["zeroCoverageCaseCount"],
                        counts["affectedAppCount"],
                        counts["zeroCoverageSceneCount"],
                        counts["zeroCoverageSceneModeCount"],
                        counts["affectedCaseCount"],
                        counts["affectedAppCount"],
                        counts["affectedSceneCount"],
                        counts["affectedSceneModeCount"],
                    )
                ),
                "impact": "实现成本最低、忠实 v1 冻结，但自动记账覆盖大幅下降，须 owner 确认。",
            },
        ],
        "recommendedOption": "A3",
    }
    summary = {
        "engineVersion": 1,
        "caseCount": counts["caseCount"],
        "appCount": counts["appCount"],
        "sceneCount": counts["sceneCount"],
        "sceneModeCount": counts["sceneModeCount"],
        "coveredCount": counts["coveredCount"],
        "partialCoverageCount": counts["partialCoverageCount"],
        "excludedCount": counts["excludedCount"],
        "zeroCoverageCount": counts["zeroCoverageCount"],
        "hasThirdCategory": bool(excluded),
        "thirdCategoryStatus": "pending_owner_confirmation" if excluded else "none",
    }
    return {
        "schemaVersion": 1,
        "auditVersion": 1,
        "spec": "rule-pack-v1",
        "auditCompletedAt": AUDIT_COMPLETED_AT,
        "confirmedBy": CONFIRMED_BY,
        "confirmedAt": CONFIRMED_AT,
        "ownerDecision": {
            "question": "Q77-2",
            "selected": "A",
            "recordedAt": "2026-12-21",
            "meaning": "按审计结果删内置；不在发布版保留整版内置兜底；出现无法表达时停下交 owner 确认 A1/A2/A3，不自动降级为保留整版内置。",
        },
        "summary": summary,
        "v1Covered": covered,
        "partialCoverage": partial,
        "excludedOrMinimalEngine": excluded,
        "thirdCategoryDecisions": [decision],
    }


def check_report(cases):
    if not os.path.exists(REPORT_PATH):
        raise SystemExit("audit report missing: %s" % os.path.relpath(REPORT_PATH, ROOT))
    with open(REPORT_PATH, "r", encoding="utf-8") as handle:
        text = handle.read()
    counts = compute_counts(cases)
    required = [
        "Q77-2",
        "A1",
        "A2",
        "A3",
        "pending_owner_confirmation",
        "无法表达",
        "部分覆盖",
        "case=%d" % counts["affectedCaseCount"],
        "App=%d" % counts["affectedAppCount"],
        "unique scene=%d" % counts["affectedSceneCount"],
        "unique scene+mode=%d" % counts["affectedSceneModeCount"],
        "case=%d" % counts["zeroCoverageCaseCount"],
        "unique scene=%d" % counts["zeroCoverageSceneCount"],
        "unique scene+mode=%d" % counts["zeroCoverageSceneModeCount"],
        "v1Covered=%d" % counts["coveredCount"],
        "partial=%d" % counts["partialCoverageCaseCount"],
        "expressiveness_oracle.rs",
    ]
    for token in required:
        if token not in text:
            raise SystemExit("audit report missing required token/count: %s" % token)
    for case in cases:
        if case["appKey"] not in text:
            raise SystemExit("audit report missing appKey: %s" % case["appKey"])
        if case["sceneId"] not in text:
            raise SystemExit("audit report missing sceneId: %s" % case["sceneId"])
        if case["builtinRuleId"] not in text:
            raise SystemExit("audit report missing builtinRuleId: %s" % case["builtinRuleId"])


def main(argv):
    if len(argv) > 1 or (argv and argv[0] not in ("--check", "--write", "--check-official-coverage")):
        sys.stderr.write("usage: audit-v1-expressiveness.py [--check|--write|--check-official-coverage]\n")
        return 2
    mode = argv[0] if argv else "--check"
    _, cases = load_cases()
    _, pack = load_official_source()
    oracle = run_rust_oracle()
    if len(oracle) != len(cases):
        sys.stderr.write("FAIL oracle returned %d cases, expected %d\n" % (len(oracle), len(cases)))
        return 1

    failures = []
    for case in cases:
        cid = case["caseId"]
        if cid not in oracle:
            failures.append("%s: missing from Rust built-in oracle" % cid)
            continue
        if oracle[cid] != case["expect"]:
            failures.append("%s: expect mismatch vs Rust built-in oracle" % cid)
            continue
        result = simulate_case(pack, case)
        if case["classification"] == "covered":
            problems = compare_match(case, result)
            if problems:
                failures.append("%s: %s" % (cid, "; ".join(problems)))
        elif case.get("partialOfficialV1"):
            problems = compare_match(case, result)
            problems.extend(verify_partial_counterexamples(pack, case))
            if problems:
                failures.append("%s (partial): %s" % (cid, "; ".join(problems)))
        else:
            if result.get("draft") is not None:
                failures.append(
                    "%s: zero-coverage excluded case unexpectedly matched %s"
                    % (cid, result.get("matchedRuleId"))
                )
    if failures:
        for line in failures:
            sys.stderr.write("FAIL %s\n" % line)
        return 1

    if mode == "--write":
        generated = build_result(cases)
        validate_official_coverage(pack, cases, generated)
        check_report(cases)
        with open(RESULT_PATH, "wb") as handle:
            handle.write(json_bytes(generated))
        sys.stdout.write("wrote %s\n" % os.path.relpath(RESULT_PATH, ROOT))
        return 0
    if not os.path.exists(RESULT_PATH):
        sys.stderr.write("FAIL result file missing: rules-source/expressiveness-audit-result.json\n")
        return 1
    with open(RESULT_PATH, "rb") as handle:
        committed_raw = handle.read()
    generated_raw = json_bytes(build_result(cases))
    if committed_raw != generated_raw:
        sys.stderr.write("FAIL expressiveness-audit-result.json does not match deterministic script output\n")
        return 1
    committed = read_json(RESULT_PATH)
    validate_official_coverage(pack, cases, committed)
    if mode != "--check-official-coverage":
        check_report(cases)
    counts = committed["summary"]
    sys.stdout.write(
        "audit ok: %d cases (%d apps / %d scenes / %d scene+mode), %d v1Covered, %d partial, %d zero-coverage excluded, third category=%s\n"
        % (
            counts["caseCount"],
            counts["appCount"],
            counts["sceneCount"],
            counts["sceneModeCount"],
            counts["coveredCount"],
            counts["partialCoverageCount"],
            counts["zeroCoverageCount"],
            counts["thirdCategoryStatus"],
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
