#!/usr/bin/env python3
"""Audit v1 rule-pack expressiveness against the built-in rule baseline.

Standard library only. Reuses the shared skill validator/simulator modules
(`skills/rstar-rule-author/scripts/rule_common.py`, `rule_validate.py`,
`rule_sim.py`) so validation and evaluation semantics are the frozen v1 ones.

Usage:
  python scripts/audit-v1-expressiveness.py --check
  python scripts/audit-v1-expressiveness.py --write
  python scripts/audit-v1-expressiveness.py --check-official-coverage
"""

import json
import os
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
        if cls not in ("covered", "excluded"):
            raise SystemExit("%s invalid classification" % case_id)
        if cls == "covered" and v1cls != "组合可行":
            raise SystemExit("%s covered must be v1Class=组合可行" % case_id)
        if cls == "excluded" and v1cls != "无法表达":
            raise SystemExit("%s excluded must be v1Class=无法表达" % case_id)
        if not isinstance(case.get("fixture"), dict) or not isinstance(case.get("expect"), dict):
            raise SystemExit("%s missing fixture/expect" % case_id)
        if not isinstance(case.get("reasons"), list) or not case["reasons"]:
            raise SystemExit("%s missing reasons" % case_id)
        if not isinstance(case.get("v1Gaps"), list) or not case["v1Gaps"]:
            raise SystemExit("%s missing v1Gaps" % case_id)
        if cls == "covered":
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


def simulate_case(compiled, case):
    raw = json.dumps({"fixture": case["fixture"]}, ensure_ascii=False).encode("utf-8")
    fixture_value = parse_raw(raw, MAX_JSON_BYTES)
    fixture = parse_fixture_value(fixture_value["fixture"])
    # Fixtures only carry the frozen fixture shape; no overrides are used.
    return simulate_packs([(0, compiled)], fixture, empty_overrides())


def empty_overrides():
    from rule_sim import empty_overrides as impl

    return impl()


def compare_covered(case, result):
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


def validate_official_coverage(pack, cases, result):
    covered = [c for c in cases if c["classification"] == "covered"]
    excluded = [c for c in cases if c["classification"] == "excluded"]
    covered_keys = set()
    for case in covered:
        app_matches = [
            app
            for app in pack["apps"]
            if set(app["package_names"] if "package_names" in app else [])
            == set(case["packageNames"])
        ]
        # compile_pack normalizes key names to Python snake_case in some places;
        # fall back to the raw source for field lookup if needed.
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
                covered_keys.add((tuple(sorted(case["packageNames"])), case["sceneId"], case["mode"], rule_id))
    # No official rule may exist outside the declared v1Covered mapping.
    for app in pack["apps"]:
        pkgs = tuple(sorted(app["package_names"]))
        for rule in app["rules"]:
            key = (pkgs, rule["scene"], rule["mode"], rule["id"])
            if key not in covered_keys:
                raise SystemExit("official rule not covered by v1Covered: %s" % rule["id"])
    # Excluded items must not have an official rule for the same scene+mode
    # (unless another covered entry covers that exact pair, which would be a
    # classification conflict).
    covered_pairs = {(c["sceneId"], c["mode"]) for c in covered}
    excluded_result = {item["id"]: item for item in result.get("excludedOrMinimalEngine", [])}
    for case in excluded:
        pair = (case["sceneId"], case["mode"])
        if pair in covered_pairs:
            raise SystemExit("case %s is excluded but scene+mode is covered" % case["caseId"])
        entry = excluded_result.get(case["caseId"])
        if entry is None or entry.get("decisionId") != DECISION_ID:
            raise SystemExit("%s missing decisionId %s" % (case["caseId"], DECISION_ID))
        for app in pack["apps"]:
            for rule in app["rules"]:
                if rule["scene"] == case["sceneId"] and rule["mode"] == case["mode"]:
                    raise SystemExit(
                        "excluded case %s matched by official rule %s" % (case["caseId"], rule["id"])
                    )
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
    options = decision.get("options")
    if not isinstance(options, list) or [o.get("id") for o in options] != ["A1", "A2", "A3"]:
        raise SystemExit("third category must list A1/A2/A3 options")
    for option in options:
        if not option.get("cost") or not option.get("impact"):
            raise SystemExit("option %s missing cost/impact" % option.get("id"))
    if not result.get("confirmedBy") or not result.get("confirmedAt"):
        raise SystemExit("result missing confirmedBy/confirmedAt")


def build_result(cases):
    covered = []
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
            excluded.append(
                {
                    "id": case["caseId"],
                    "appKey": case["appKey"],
                    "packageNames": case["packageNames"],
                    "sceneId": case["sceneId"],
                    "mode": case["mode"],
                    "builtinRuleId": case["builtinRuleId"],
                    "classification": case["v1Class"],
                    "reasons": case["reasons"],
                    "v1Gaps": case["v1Gaps"],
                    "builtinRefs": case["builtinRefs"],
                    "decisionId": DECISION_ID,
                }
            )
    excluded_ids = [item["id"] for item in excluded]
    decision = {
        "id": DECISION_ID,
        "status": "pending_owner_confirmation",
        "question": "Q77-2 A1/A2/A3 third-category confirmation required before 77-C built-in removal",
        "affectedAppCount": len({item["appKey"] for item in excluded}),
        "affectedSceneModeCount": len(excluded),
        "affectedCaseIds": excluded_ids,
        "note": "Q77-2=A remains recorded (no full built-in fallback in release); because 无法表达 items exist, 77-C is paused until the owner selects one of A1/A2/A3 per scope below.",
        "options": [
            {
                "id": "A1",
                "title": "升级规则包版本并新增 v1 无法表达的声明式原语（先改 ADR/冻结规范，升级后重跑审计/77-C0）",
                "cost": "需要新 ADR 与 rule-pack-v2 规范/三端实现/校验器/模拟器/向量与 Skill 副本同步，工作量大且破坏 v1 冻结；新增原语至少包括节点数量/首节点/下标偏移、前后缀与子串数字提取、字符替换/split/清洗、activity 子串族、OCR 版式位置/置信度、通知正文子串金额/商户提取与输出映射。",
                "impact": "77-C0 与 77-C 延后到 v2 规范与重跑审计完成；旧订阅包与已装官方包需兼容迁移；不建议在 77-A 当期直接走。",
            },
            {
                "id": "A2",
                "title": "保留最小系统规则引擎仅承接排除清单（不是整版内置兜底）",
                "cost": "在 Rust 侧仅为 excluded 的 10 App/27 场景/36 规则条目保留命令式判定/提取代码（OR 更小：按 App/场景裁剪不保留整版），另立 ADR 写明保留边界/退出条件；测试/文档需同时维护 v1 官方包与最小引擎两套规则与 goldens，长期双轨成本最高。",
                "impact": "77-C 不能删除 excluded 相关 Rust 规则、catalog 元数据与对应 fixtures；只删除 v1Covered 对应的内置分支；离线首启仍有最小引擎兜底（对 excluded 场景），与 Q77-2 A 的“不保留内置兜底”目标存在偏离，需 owner 明确接受。",
            },
            {
                "id": "A3",
                "title": "缩小官方包首发覆盖，明确列出不自动记账的 App/场景与影响（UI/发布说明告知）",
                "cost": "官方包首版只覆盖 v1Covered（alipay/mybank a11y pay_success 标准版式）；excluded 的 27 场景在 77-C 删除内置后不自动记账，需在订阅页/发布说明/离线首启 UI 明示影响并给出手动记账指引；用户覆盖感下降，但实现成本最低、忠实 v1 冻结与 Q77-2 A。",
                "impact": "77-C 按审计结果删除 v1Covered 对应内置实现与其余 excluded 内置实现（不再保留整版内置），并在 UI/发布说明明确哪些 App/场景不自动记账；这是与 Q77-2 A 最一致的建议路径，仍须 owner 确认。",
            },
        ],
        "recommendedOption": "A3",
    }
    summary = {
        "engineVersion": 1,
        "caseCount": len(cases),
        "appCount": len({c["appKey"] for c in cases}),
        "sceneCount": len({c["sceneId"] for c in cases}),
        "coveredCount": len(covered),
        "excludedCount": len(excluded),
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
        "excludedOrMinimalEngine": excluded,
        "thirdCategoryDecisions": [decision],
    }


def check_report(cases):
    if not os.path.exists(REPORT_PATH):
        raise SystemExit("audit report missing: %s" % os.path.relpath(REPORT_PATH, ROOT))
    with open(REPORT_PATH, "r", encoding="utf-8") as handle:
        text = handle.read()
    required = ["Q77-2", "A1", "A2", "A3", "pending", "无法表达"]
    for token in required:
        if token not in text:
            raise SystemExit("audit report missing token: %s" % token)
    for case in cases:
        if case["appKey"] not in text:
            raise SystemExit("audit report missing appKey: %s" % case["appKey"])
        if case["sceneId"] not in text:
            raise SystemExit("audit report missing sceneId: %s" % case["sceneId"])


def main(argv):
    if len(argv) > 1 or (argv and argv[0] not in ("--check", "--write", "--check-official-coverage")):
        sys.stderr.write("usage: audit-v1-expressiveness.py [--check|--write|--check-official-coverage]\n")
        return 2
    mode = argv[0] if argv else "--check"
    doc, cases = load_cases()
    _, pack = load_official_source()
    compiled = pack
    failures = []
    for case in cases:
        result = simulate_case(compiled, case)
        if case["classification"] == "covered":
            problems = compare_covered(case, result)
            if problems:
                failures.append("%s: %s" % (case["caseId"], "; ".join(problems)))
        else:
            if result.get("draft") is not None:
                failures.append(
                    "%s: excluded case unexpectedly matched %s"
                    % (case["caseId"], result.get("matchedRuleId"))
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
        "audit ok: %d cases (%d apps / %d scenes), %d v1Covered, %d excluded, third category=%s\n"
        % (
            counts["caseCount"],
            counts["appCount"],
            counts["sceneCount"],
            counts["coveredCount"],
            counts["excludedCount"],
            counts["thirdCategoryStatus"],
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
