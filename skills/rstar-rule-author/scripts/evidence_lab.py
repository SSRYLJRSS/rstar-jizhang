# Shared pure helpers for the synthetic Rstar Skill Lab evidence loop.
# Python 3.8+ standard library only. No network, no subprocess, no float,
# no true division, no eval/exec; self_test.py enforces these rules via AST.

import copy
import hashlib
import json
import os
import re
import xml.etree.ElementTree as ET
import zlib

SCENARIOS_SCHEMA = "rstar-skill-lab-scenarios.v1"
EVIDENCE_SCHEMA = "rstar-evidence.v1"
EXPECTATIONS_SCHEMA = "rstar-rule-expectations.v1"
FIXTURE_SCHEMA = "rstar-rule-fixture.v1"
COLLECTOR_VERSION = "1.0.0"

MAX_PACKAGE_BYTES = 1024 * 1024
MAX_XML_BYTES = 2 * 1024 * 1024
MAX_NOTICES_BYTES = 4 * 1024 * 1024
MAX_PNG_BYTES = 16 * 1024 * 1024
MAX_MANIFEST_BYTES = 1024 * 1024
MAX_JSON_BYTES = 2 * 1024 * 1024

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
BOUNDS_RE = re.compile(r"^\[(-?[0-9]+),(-?[0-9]+)\]\[(-?[0-9]+),(-?[0-9]+)\]$")
PACKAGE_LINE_RE = re.compile(r"^Package \[([^\]]+)\]")
VERSION_CODE_RE = re.compile(r"^versionCode=([0-9]+)\b")
VERSION_NAME_RE = re.compile(r"^versionName=(\S+)\b")

EXPECTED_KEYS = (
    "matchedPackId",
    "matchedRuleId",
    "matchedScene",
    "page",
    "blocked",
    "reason",
    "versionUnknown",
    "draft",
)
DRAFT_KEYS = (
    "kind",
    "amountCents",
    "occurredAtMs",
    "note",
    "merchant",
    "accountName",
    "targetAccountName",
    "categoryName",
    "orderId",
    "currency",
)
PATCH_KEYS = (
    "mode",
    "activity",
    "versionName",
    "versionCode",
    "ledgerCurrency",
    "nowMs",
    "texts",
    "lines",
    "remove_texts",
    "replace_text",
    "append_texts",
)

# Fixed branch matrix required by plan §2.4.5; the read-only manifest must
# declare all of these or collector/verify refuse to proceed.
REQUIRED_BRANCHES = (
    "pay_when_activity_missing",
    "pay_when_activity_excluded",
    "pay_when_text_missing",
    "pay_when_text_extra_still_matches",
    "pay_when_any_missing",
    "pay_when_none_hit",
    "pay_when_pair_label_missing",
    "pay_when_pair_same_line_missing",
    "pay_when_pair_next_line_missing",
    "pay_pagekind_override_billdetail",
    "pay_version_prefix_longest_1_0_1",
    "pay_version_prefix_1_0_2",
    "pay_version_codes_match",
    "pay_version_excluded_code",
    "pay_version_unknown_generic",
    "pay_manual_group_codes_skips_version",
    "pay_manual_group_stale_fallback",
    "pay_manual_group_missing_mode",
    "pay_ignore_version_first_rule",
    "pay_scene_disabled_blocked",
    "pay_mode_disabled_blocked",
    "pay_a11y_ignores_ledger_currency",
    "pay_extract_amount_missing",
    "pay_extract_merchant_missing",
    "pay_optional_orderid_missing",
    "pay_optional_orderid_empty",
    "pay_optional_time_missing",
    "pay_emit_template_failed",
    "pay_emit_amount_invalid",
    "pay_emit_orderid_sanitize_failed",
    "pay_pagekind_probe_extract_amount_missing",
    "pay_prefix_extract_amount_missing",
    "notice_notification_gate_reject",
    "notice_extract_amount_missing",
    "notice_optional_orderid_missing",
    "notice_emit_orderid_sanitize_failed",
    "notice_ledger_currency_ignored",
    "ocr_list_page",
    "ocr_empty_lines",
    "ocr_currency_mismatch",
    "ocr_currency_invalid",
    "ocr_extract_amount_missing",
    "ocr_extract_merchant_missing",
    "ocr_optional_orderid_missing",
    "ocr_optional_time_missing",
    "ocr_emit_orderid_sanitize_failed",
    "ocr_invalid_currency_extract_amount_missing",
)


class LabError(Exception):
    """Stable evidence/verification error; details never include raw values."""

    def __init__(self, code, detail, exit_code=1):
        Exception.__init__(self, code + ": " + detail)
        self.code = code
        self.detail = detail
        self.exit_code = exit_code


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def is_hex64(value):
    return isinstance(value, str) and HEX64_RE.match(value) is not None


def script_dir():
    return os.path.dirname(os.path.abspath(__file__))


def skill_root():
    return os.path.dirname(script_dir())


def fixtures_root():
    return os.path.join(skill_root(), "fixtures", "android-rstar-skill-lab")


def scenarios_manifest_path():
    return os.path.join(fixtures_root(), "scenarios.v1.json")


def canonical_pack_path():
    return os.path.join(fixtures_root(), "rules", "lab-pack.json")


def dump_pretty_bytes(value):
    text = json.dumps(value, ensure_ascii=False, indent=2, sort_keys=False)
    return (text + "\n").encode("utf-8")


def _reject_duplicate_pairs(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("duplicate key")
        out[key] = value
    return out


def _reject_float(token):
    raise ValueError("float unsupported")


def _reject_constant(token):
    raise ValueError("non-finite number unsupported")


def parse_json_bytes(raw, code):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise LabError(code, "invalid UTF-8")
    if "\ufeff" in text:
        raise LabError(code, "BOM not allowed")
    try:
        return json.loads(
            text,
            object_pairs_hook=_reject_duplicate_pairs,
            parse_float=_reject_float,
            parse_constant=_reject_constant,
        )
    except (ValueError, TypeError):
        raise LabError(code, "invalid strict JSON")


def read_bytes_limited(path, max_bytes, missing_code, large_code):
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            raise LabError(missing_code, "required file missing")
        size = os.path.getsize(path)
    except OSError:
        raise LabError(missing_code, "required file unreadable")
    if size > max_bytes:
        raise LabError(large_code, "file exceeds size limit")
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise LabError(missing_code, "required file unreadable")


def read_json_file(path, code, max_bytes=MAX_JSON_BYTES):
    raw = read_bytes_limited(path, max_bytes, code + "_missing", code + "_too_large")
    return raw, parse_json_bytes(raw, code)


def _parse_bounds(text):
    if not isinstance(text, str):
        return None
    match = BOUNDS_RE.match(text)
    if match is None:
        return None
    left = int(match.group(1))
    top = int(match.group(2))
    right = int(match.group(3))
    bottom = int(match.group(4))
    if left < 0 or top < 0 or right < left or bottom < top:
        return None
    return {"left": left, "top": top, "right": right, "bottom": bottom}


def _check_expected(expected, label):
    if not isinstance(expected, dict):
        raise LabError("manifest_invalid", label + " expected must be object")
    if set(expected.keys()) != set(EXPECTED_KEYS):
        raise LabError("manifest_invalid", label + " expected keys")
    for key in ("matchedPackId", "matchedRuleId", "matchedScene", "blocked", "reason"):
        value = expected[key]
        if value is not None and not isinstance(value, str):
            raise LabError("manifest_invalid", label + " expected." + key)
    if not isinstance(expected["page"], str) or expected["page"] == "":
        raise LabError("manifest_invalid", label + " expected.page")
    if not isinstance(expected["versionUnknown"], bool):
        raise LabError("manifest_invalid", label + " expected.versionUnknown")
    draft = expected["draft"]
    if draft is None:
        return
    if not isinstance(draft, dict) or set(draft.keys()) != set(DRAFT_KEYS):
        raise LabError("manifest_invalid", label + " expected.draft keys")
    if not isinstance(draft["kind"], str):
        raise LabError("manifest_invalid", label + " expected.draft.kind")
    for key in ("amountCents", "occurredAtMs"):
        if not is_int(draft[key]):
            raise LabError("manifest_invalid", label + " expected.draft." + key)
    for key in ("note", "merchant", "accountName", "targetAccountName", "categoryName"):
        if not isinstance(draft[key], str):
            raise LabError("manifest_invalid", label + " expected.draft." + key)
    for key in ("orderId", "currency"):
        value = draft[key]
        if value is not None and not isinstance(value, str):
            raise LabError("manifest_invalid", label + " expected.draft." + key)


def _check_patch(patch, label):
    if not isinstance(patch, dict):
        raise LabError("manifest_invalid", label + " patch")
    for key in patch:
        if key not in PATCH_KEYS:
            raise LabError("manifest_invalid", label + " patch key")
    for key in ("mode", "activity", "versionName", "ledgerCurrency"):
        if key in patch and not isinstance(patch[key], str):
            raise LabError("manifest_invalid", label + " patch." + key)
    for key in ("versionCode", "nowMs"):
        if key in patch and not is_int(patch[key]):
            raise LabError("manifest_invalid", label + " patch." + key)
    if "mode" in patch and patch["mode"] not in ("a11y", "notice", "ocr"):
        raise LabError("manifest_invalid", label + " patch.mode")
    for key in ("texts", "remove_texts", "append_texts"):
        if key in patch:
            value = patch[key]
            if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
                raise LabError("manifest_invalid", label + " patch." + key)
    if "replace_text" in patch:
        value = patch["replace_text"]
        if (
            not isinstance(value, dict)
            or set(value.keys()) != set(("from", "to"))
            or not isinstance(value["from"], str)
            or not isinstance(value["to"], str)
        ):
            raise LabError("manifest_invalid", label + " patch.replace_text")
    if "lines" in patch:
        _check_lines(patch["lines"], label + " patch.lines")


def _check_lines(lines, label):
    if not isinstance(lines, list):
        raise LabError("manifest_invalid", label + " must be array")
    for index, line in enumerate(lines):
        if not isinstance(line, dict):
            raise LabError("manifest_invalid", label + "[" + str(index) + "]")
        if set(line.keys()) != set(
            ("text", "left", "top", "right", "bottom", "confPermille")
        ):
            raise LabError("manifest_invalid", label + "[" + str(index) + "] keys")
        if not isinstance(line["text"], str) or line["text"] == "":
            raise LabError("manifest_invalid", label + "[" + str(index) + "].text")
        for key in ("left", "top", "right", "bottom", "confPermille"):
            if not is_int(line[key]):
                raise LabError("manifest_invalid", label + "[" + str(index) + "]." + key)
        if (
            line["left"] < 0
            or line["top"] < 0
            or line["right"] < line["left"]
            or line["bottom"] < line["top"]
        ):
            raise LabError("manifest_invalid", label + "[" + str(index) + "] bounds")
        if line["confPermille"] < 0 or line["confPermille"] > 1000:
            raise LabError(
                "manifest_invalid", label + "[" + str(index) + "].confPermille"
            )


def _check_overrides(overrides, label):
    if not isinstance(overrides, dict):
        raise LabError("manifest_invalid", label + " overrides")
    for key in overrides:
        if key not in ("ignoreVersionPackages", "versionGroups", "scenes"):
            raise LabError("manifest_invalid", label + " overrides key")
    if "ignoreVersionPackages" in overrides:
        value = overrides["ignoreVersionPackages"]
        if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
            raise LabError("manifest_invalid", label + " overrides.ignoreVersionPackages")
    if "versionGroups" in overrides:
        value = overrides["versionGroups"]
        if not isinstance(value, dict) or not all(
            isinstance(key, str) and isinstance(item, str) for key, item in value.items()
        ):
            raise LabError("manifest_invalid", label + " overrides.versionGroups")
    if "scenes" in overrides:
        value = overrides["scenes"]
        if not isinstance(value, dict):
            raise LabError("manifest_invalid", label + " overrides.scenes")
        for pkg, scene_map in value.items():
            if not isinstance(pkg, str) or not isinstance(scene_map, dict):
                raise LabError("manifest_invalid", label + " overrides.scenes")
            for scene_id, entry in scene_map.items():
                if not isinstance(scene_id, str) or not isinstance(entry, dict):
                    raise LabError("manifest_invalid", label + " overrides.scenes")
                for key in entry:
                    if key not in ("enabled", "modesOff"):
                        raise LabError(
                            "manifest_invalid", label + " overrides.scenes." + key
                        )
                if "enabled" in entry and not (
                    entry["enabled"] is None or isinstance(entry["enabled"], bool)
                ):
                    raise LabError("manifest_invalid", label + " overrides.scenes.enabled")
                if "modesOff" in entry:
                    modes = entry["modesOff"]
                    if not isinstance(modes, list) or not all(
                        isinstance(mode, str) and mode in ("a11y", "notice", "ocr")
                        for mode in modes
                    ):
                        raise LabError(
                            "manifest_invalid", label + " overrides.scenes.modesOff"
                        )


def validate_manifest(value):
    if not isinstance(value, dict):
        raise LabError("manifest_invalid", "root must be object")
    if value.get("schema") != SCENARIOS_SCHEMA:
        raise LabError("manifest_invalid", "schema")
    for key in (
        "app",
        "rulePackId",
        "canonicalRulePack",
        "nowMs",
        "ledgerCurrency",
        "rawFiles",
        "scenarios",
        "branches",
    ):
        if key not in value:
            raise LabError("manifest_invalid", "missing " + key)
    app = value["app"]
    if not isinstance(app, dict) or set(app.keys()) != set(
        ("package", "versionName", "versionCode")
    ):
        raise LabError("manifest_invalid", "app")
    if not isinstance(app["package"], str) or not isinstance(app["versionName"], str):
        raise LabError("manifest_invalid", "app strings")
    if not is_int(app["versionCode"]):
        raise LabError("manifest_invalid", "app.versionCode")
    if not isinstance(value["rulePackId"], str) or not isinstance(
        value["canonicalRulePack"], str
    ):
        raise LabError("manifest_invalid", "rule pack metadata")
    if not is_int(value["nowMs"]):
        raise LabError("manifest_invalid", "nowMs")
    if not isinstance(value["ledgerCurrency"], str):
        raise LabError("manifest_invalid", "ledgerCurrency")
    raw_files = value["rawFiles"]
    if not isinstance(raw_files, dict) or set(raw_files.keys()) != set(
        ("package", "payWindow", "notices", "ocrWindow", "ocrImage")
    ):
        raise LabError("manifest_invalid", "rawFiles")
    if not all(isinstance(item, str) and item for item in raw_files.values()):
        raise LabError("manifest_invalid", "rawFiles names")
    scenarios = value["scenarios"]
    if not isinstance(scenarios, list) or len(scenarios) != 3:
        raise LabError("manifest_invalid", "scenarios")
    seen_scenarios = set()
    for scenario in scenarios:
        if not isinstance(scenario, dict):
            raise LabError("manifest_invalid", "scenario")
        scenario_id = scenario.get("scenario_id")
        if not isinstance(scenario_id, str) or scenario_id == "" or scenario_id in seen_scenarios:
            raise LabError("manifest_invalid", "scenario_id")
        seen_scenarios.add(scenario_id)
        mode = scenario.get("mode")
        if mode not in ("a11y", "notice", "ocr"):
            raise LabError("manifest_invalid", scenario_id + " mode")
        if not isinstance(scenario.get("activity"), str) or scenario["activity"] == "":
            raise LabError("manifest_invalid", scenario_id + " activity")
        scenario_raw = scenario.get("raw_files")
        if not isinstance(scenario_raw, list) or scenario_raw != list(
            value["rawFiles"][key]
            for key in (
                ("package", "payWindow")
                if mode == "a11y"
                else ("package", "notices")
                if mode == "notice"
                else ("package", "ocrWindow", "ocrImage")
            )
        ):
            raise LabError("manifest_invalid", scenario_id + " raw_files")
        if mode == "a11y":
            texts = scenario.get("page_texts")
            if not isinstance(texts, list) or not texts or not all(
                isinstance(item, str) and item != "" for item in texts
            ):
                raise LabError("manifest_invalid", scenario_id + " page_texts")
        elif mode == "notice":
            notification = scenario.get("notification")
            if (
                not isinstance(notification, dict)
                or set(notification.keys()) != set(("title", "body"))
                or not isinstance(notification["title"], str)
                or not isinstance(notification["body"], str)
                or notification["body"] == ""
            ):
                raise LabError("manifest_invalid", scenario_id + " notification")
        else:
            ocr = scenario.get("ocr")
            if not isinstance(ocr, dict):
                raise LabError("manifest_invalid", scenario_id + " ocr")
            image = ocr.get("image")
            if (
                not isinstance(image, dict)
                or set(image.keys()) != set(("format", "width", "height"))
                or image["format"] != "png"
                or not is_int(image["width"])
                or image["width"] <= 0
                or not is_int(image["height"])
                or image["height"] <= 0
            ):
                raise LabError("manifest_invalid", scenario_id + " ocr.image")
            if ocr.get("confidence_source") != "synthetic-fixture":
                raise LabError("manifest_invalid", scenario_id + " confidence_source")
            _check_lines(ocr.get("lines"), scenario_id + " ocr.lines")
            if not ocr["lines"]:
                raise LabError("manifest_invalid", scenario_id + " ocr.lines empty")
        _check_expected(scenario.get("expected"), scenario_id)
    if set(seen_scenarios) != set(("pay_success", "notice_success", "ocr_demo")):
        raise LabError("manifest_invalid", "scenario ids")
    branches = value["branches"]
    if not isinstance(branches, list):
        raise LabError("manifest_invalid", "branches")
    seen_branches = set()
    for branch in branches:
        if not isinstance(branch, dict):
            raise LabError("manifest_invalid", "branch")
        branch_id = branch.get("branch_id")
        if not isinstance(branch_id, str) or branch_id == "" or branch_id in seen_branches:
            raise LabError("manifest_invalid", "branch_id")
        seen_branches.add(branch_id)
        if branch.get("scenario_id") not in seen_scenarios:
            raise LabError("manifest_invalid", branch_id + " scenario_id")
        if not isinstance(branch.get("description"), str) or branch["description"] == "":
            raise LabError("manifest_invalid", branch_id + " description")
        _check_patch(branch.get("patch"), branch_id)
        _check_overrides(branch.get("overrides", {}), branch_id)
        _check_expected(branch.get("expected"), branch_id)
    missing_required = [bid for bid in REQUIRED_BRANCHES if bid not in seen_branches]
    if missing_required:
        raise LabError("manifest_invalid", "missing required branch " + missing_required[0])
    return value


def load_manifest():
    path = scenarios_manifest_path()
    raw = read_bytes_limited(
        path,
        MAX_MANIFEST_BYTES,
        "scenarios_missing",
        "scenarios_too_large",
    )
    value = parse_json_bytes(raw, "scenarios_invalid")
    validate_manifest(value)
    return value, raw, sha256_hex(raw)


def scenario_by_id(manifest, scenario_id):
    for scenario in manifest["scenarios"]:
        if scenario["scenario_id"] == scenario_id:
            return scenario
    return None


def branches_for_scenario(manifest, scenario_id):
    return [
        branch for branch in manifest["branches"] if branch["scenario_id"] == scenario_id
    ]


def _copy_lines(lines):
    out = []
    for line in lines:
        out.append(
            {
                "text": line["text"],
                "left": line["left"],
                "top": line["top"],
                "right": line["right"],
                "bottom": line["bottom"],
                "confPermille": line["confPermille"],
            }
        )
    return out


def base_fixture_from_evidence(manifest, scenario, evidence):
    mode = scenario["mode"]
    texts = []
    lines = []
    if mode == "a11y":
        texts = list(evidence["texts"])
    elif mode == "notice":
        texts = [evidence["notification"]["title"], evidence["notification"]["body"]]
    else:
        lines = _copy_lines(evidence["lines"])
    return {
        "mode": mode,
        "package": manifest["app"]["package"],
        "activity": scenario["activity"],
        "versionName": manifest["app"]["versionName"],
        "versionCode": manifest["app"]["versionCode"],
        "nowMs": manifest["nowMs"],
        "texts": texts,
        "lines": lines,
        "ledgerCurrency": manifest["ledgerCurrency"],
    }


def apply_patch(fixture, patch):
    result = copy.deepcopy(fixture)
    for key in ("mode", "activity", "versionName", "versionCode", "ledgerCurrency", "nowMs"):
        if key in patch:
            result[key] = patch[key]
    if "texts" in patch:
        result["texts"] = list(patch["texts"])
    if "lines" in patch:
        result["lines"] = _copy_lines(patch["lines"])
    if "remove_texts" in patch:
        removals = patch["remove_texts"]
        result["texts"] = [
            item for item in result["texts"] if item not in removals
        ]
    if "replace_text" in patch:
        source = patch["replace_text"]["from"]
        target = patch["replace_text"]["to"]
        replaced = False
        texts = []
        for item in result["texts"]:
            if item == source:
                texts.append(target)
                replaced = True
            else:
                texts.append(item)
        if not replaced:
            raise LabError("fixture_patch_failed", "replace_text source not found")
        result["texts"] = texts
    if "append_texts" in patch:
        result["texts"].extend(patch["append_texts"])
    return result


def build_fixture_record(
    manifest, scenario, evidence, evidence_sha256, branch=None
):
    base = base_fixture_from_evidence(manifest, scenario, evidence)
    if branch is None:
        branch_id = "positive"
        fixture = base
        overrides = {}
    else:
        branch_id = branch["branch_id"]
        fixture = apply_patch(base, branch["patch"])
        overrides = copy.deepcopy(branch.get("overrides", {}))
    return {
        "schema": FIXTURE_SCHEMA,
        "scenario_id": scenario["scenario_id"],
        "branch_id": branch_id,
        "synthetic": True,
        "derived_from_evidence_sha256": evidence_sha256,
        "fixture": fixture,
        "overrides": overrides,
    }


def fixture_filename(scenario_id, branch_id):
    return scenario_id + "." + branch_id + ".fixture.json"


def expected_fixture_records(manifest, scenario, evidence, evidence_sha256):
    records = [
        (
            fixture_filename(scenario["scenario_id"], "positive"),
            build_fixture_record(manifest, scenario, evidence, evidence_sha256, None),
        )
    ]
    for branch in branches_for_scenario(manifest, scenario["scenario_id"]):
        records.append(
            (
                fixture_filename(scenario["scenario_id"], branch["branch_id"]),
                build_fixture_record(
                    manifest, scenario, evidence, evidence_sha256, branch
                ),
            )
        )
    return records


def build_expectations(manifest, scenario, evidence_sha256, scenarios_sha256):
    branches = {}
    for branch in branches_for_scenario(manifest, scenario["scenario_id"]):
        branches[branch["branch_id"]] = copy.deepcopy(branch["expected"])
    return {
        "schema": EXPECTATIONS_SCHEMA,
        "scenario_id": scenario["scenario_id"],
        "evidence_sha256": evidence_sha256,
        "scenarios_sha256": scenarios_sha256,
        "expected": copy.deepcopy(scenario["expected"]),
        "branches": branches,
    }


def parse_package_txt(raw, manifest):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise LabError("package_txt_invalid", "package dump is not UTF-8")
    lines = text.splitlines()
    wanted = manifest["app"]["package"]
    start = -1
    for index, line in enumerate(lines):
        stripped = line.strip()
        match = PACKAGE_LINE_RE.match(stripped)
        if match is not None and match.group(1) == wanted:
            start = index
            break
    if start < 0:
        raise LabError("package_mismatch", "synthetic package block not found")
    version_code = None
    version_name = None
    for line in lines[start + 1 :]:
        stripped = line.strip()
        if PACKAGE_LINE_RE.match(stripped) is not None:
            break
        match = VERSION_CODE_RE.match(stripped)
        if match is not None and version_code is None:
            version_code = int(match.group(1))
            continue
        match = VERSION_NAME_RE.match(stripped)
        if match is not None and version_name is None:
            version_name = match.group(1)
            continue
    if version_code != manifest["app"]["versionCode"]:
        raise LabError("version_mismatch", "versionCode differs from scenario manifest")
    if version_name != manifest["app"]["versionName"]:
        raise LabError("version_mismatch", "versionName differs from scenario manifest")
    return {"versionName": version_name, "versionCode": version_code}


def _parse_ui_xml(raw, expected_package):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise LabError("xml_invalid", "uiautomator XML is not UTF-8")
    upper = text.upper()
    if "<!DOCTYPE" in upper or "<!ENTITY" in upper:
        raise LabError("xml_invalid", "DTD/entity declarations are not allowed")
    try:
        root = ET.fromstring(raw)
    except Exception:
        raise LabError("xml_invalid", "uiautomator XML is not well-formed")
    if root.tag != "hierarchy":
        raise LabError("xml_invalid", "uiautomator root is not hierarchy")
    nodes = []
    for node in root.iter("node"):
        if node.attrib.get("package") != expected_package:
            continue
        value = node.attrib.get("text", "")
        if value == "":
            continue
        nodes.append(
            {
                "text": value,
                "bounds": node.attrib.get("bounds", ""),
            }
        )
    if not nodes:
        raise LabError("page_mismatch", "no synthetic package text nodes found")
    return nodes


def validate_page_xml(raw, manifest, scenario):
    nodes = _parse_ui_xml(raw, manifest["app"]["package"])
    texts = [item["text"] for item in nodes]
    if texts != scenario["page_texts"]:
        raise LabError("page_text_mismatch", "page texts/order differ from scenario manifest")
    return list(texts)


def validate_ocr_xml(raw, manifest, scenario):
    nodes = _parse_ui_xml(raw, manifest["app"]["package"])
    expected = scenario["ocr"]["lines"]
    if len(nodes) != len(expected):
        raise LabError("ocr_lines_mismatch", "OCR line count differs from scenario manifest")
    lines = []
    for index, node in enumerate(nodes):
        bounds = _parse_bounds(node["bounds"])
        if bounds is None:
            raise LabError("ocr_bounds_invalid", "OCR node bounds malformed")
        spec = expected[index]
        if node["text"] != spec["text"]:
            raise LabError("ocr_lines_mismatch", "OCR line text/order differs")
        if (
            bounds["left"] != spec["left"]
            or bounds["top"] != spec["top"]
            or bounds["right"] != spec["right"]
            or bounds["bottom"] != spec["bottom"]
        ):
            raise LabError("ocr_bounds_mismatch", "OCR line bounds differ from manifest")
        lines.append(
            {
                "text": node["text"],
                "left": bounds["left"],
                "top": bounds["top"],
                "right": bounds["right"],
                "bottom": bounds["bottom"],
                "confPermille": spec["confPermille"],
            }
        )
    return lines


def validate_png(raw, manifest, scenario):
    if len(raw) < 33 or raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise LabError("png_invalid", "screenshot is not a PNG")
    position = 8
    width = None
    height = None
    seen_ihdr = False
    seen_iend = False
    while position < len(raw):
        if position + 12 > len(raw):
            raise LabError("png_invalid", "truncated PNG chunk")
        length = int.from_bytes(raw[position : position + 4], "big")
        chunk_type = raw[position + 4 : position + 8]
        data_start = position + 8
        data_end = data_start + length
        if data_end + 4 > len(raw):
            raise LabError("png_invalid", "PNG chunk exceeds file")
        data = raw[data_start:data_end]
        crc_expected = int.from_bytes(raw[data_end : data_end + 4], "big")
        crc_actual = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
        if crc_actual != crc_expected:
            raise LabError("png_invalid", "PNG chunk CRC mismatch")
        if not seen_ihdr:
            if chunk_type != b"IHDR" or length != 13:
                raise LabError("png_invalid", "first PNG chunk must be IHDR")
            width = int.from_bytes(data[0:4], "big")
            height = int.from_bytes(data[4:8], "big")
            bit_depth = data[8]
            color_type = data[9]
            compression = data[10]
            filter_method = data[11]
            interlace = data[12]
            if width <= 0 or height <= 0:
                raise LabError("png_invalid", "PNG dimensions invalid")
            if bit_depth not in (1, 2, 4, 8, 16):
                raise LabError("png_invalid", "PNG bit depth invalid")
            if color_type not in (0, 2, 3, 4, 6):
                raise LabError("png_invalid", "PNG color type invalid")
            if compression != 0 or filter_method != 0 or interlace not in (0, 1):
                raise LabError("png_invalid", "PNG header fields invalid")
            seen_ihdr = True
        elif chunk_type == b"IEND":
            if length != 0:
                raise LabError("png_invalid", "PNG IEND must be empty")
            seen_iend = True
            position = data_end + 4
            break
        position = data_end + 4
    if not seen_ihdr or not seen_iend or position != len(raw):
        raise LabError("png_invalid", "PNG structure incomplete")
    image = scenario["ocr"]["image"]
    if width != image["width"] or height != image["height"]:
        raise LabError("png_dimensions_mismatch", "screenshot dimensions differ from manifest")
    return {"format": "png", "width": width, "height": height}


def _extract_notification_value(line):
    stripped = line.strip()
    for prefix in ("android.title=", "android.text="):
        if stripped.startswith(prefix):
            rest = stripped[len(prefix) :]
            open_index = rest.find("(")
            if open_index < 0 or not rest.endswith(")"):
                return None
            return rest[open_index + 1 : -1]
    return None


def validate_notices_txt(raw, manifest, scenario):
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise LabError("notices_invalid", "notification dump is not UTF-8")
    wanted = manifest["app"]["package"]
    expected_title = scenario["notification"]["title"]
    expected_body = scenario["notification"]["body"]
    lines = text.splitlines()
    records = []
    index = 0
    while index < len(lines):
        header = lines[index]
        pkg_match = re.search(r"(?:^|\s)pkg=([^\s)]+)", header)
        if (
            "NotificationRecord(" in header
            and pkg_match is not None
            and pkg_match.group(1) == wanted
        ):
            block_title = None
            block_text = None
            cursor = index + 1
            while cursor < len(lines) and cursor < index + 400:
                current = lines[cursor]
                if "NotificationRecord(" in current:
                    break
                stripped = current.strip()
                if stripped.startswith("android.title=") and block_title is None:
                    block_title = _extract_notification_value(current)
                elif stripped.startswith("android.text=") and block_text is None:
                    block_text = _extract_notification_value(current)
                cursor += 1
            records.append((block_title, block_text))
            index = cursor
            continue
        index += 1
    for title, body in records:
        if title == expected_title and body == expected_body:
            return {"title": title, "body": body}
    raise LabError("notice_mismatch", "notification title/body differs from scenario manifest")


def validate_raw_and_build_evidence(manifest, scenario, input_dir, scenarios_sha256):
    if not os.path.isdir(input_dir):
        raise LabError("input_missing", "input directory not readable", 2)
    raw_names = scenario["raw_files"]
    raws = {}
    raw_files = []
    for name in raw_names:
        path = os.path.join(input_dir, name)
        if name == manifest["rawFiles"]["package"]:
            data = read_bytes_limited(
                path, MAX_PACKAGE_BYTES, "raw_missing", "raw_too_large"
            )
        elif name in (
            manifest["rawFiles"]["payWindow"],
            manifest["rawFiles"]["ocrWindow"],
        ):
            data = read_bytes_limited(path, MAX_XML_BYTES, "raw_missing", "raw_too_large")
        elif name == manifest["rawFiles"]["notices"]:
            data = read_bytes_limited(
                path, MAX_NOTICES_BYTES, "raw_missing", "raw_too_large"
            )
        else:
            data = read_bytes_limited(path, MAX_PNG_BYTES, "raw_missing", "raw_too_large")
        raws[name] = data
        raw_files.append({"name": name, "sha256": sha256_hex(data)})

    package_info = parse_package_txt(raws[manifest["rawFiles"]["package"]], manifest)
    evidence = {
        "schema": EVIDENCE_SCHEMA,
        "collector_version": COLLECTOR_VERSION,
        "synthetic": True,
        "scenario_id": scenario["scenario_id"],
        "mode": scenario["mode"],
        "package": manifest["app"]["package"],
        "versionName": package_info["versionName"],
        "versionCode": package_info["versionCode"],
        "activity": scenario["activity"],
        "scenarios_sha256": scenarios_sha256,
        "raw_files": raw_files,
    }
    mode = scenario["mode"]
    if mode == "a11y":
        evidence["texts"] = validate_page_xml(
            raws[manifest["rawFiles"]["payWindow"]], manifest, scenario
        )
    elif mode == "notice":
        evidence["notification"] = validate_notices_txt(
            raws[manifest["rawFiles"]["notices"]], manifest, scenario
        )
    else:
        evidence["ocr_image"] = validate_png(
            raws[manifest["rawFiles"]["ocrImage"]], manifest, scenario
        )
        evidence["confidence_source"] = "synthetic-fixture"
        evidence["lines"] = validate_ocr_xml(
            raws[manifest["rawFiles"]["ocrWindow"]], manifest, scenario
        )
    return evidence


def _validate_evidence_lines(lines, manifest, scenario):
    expected = scenario["ocr"]["lines"]
    if not isinstance(lines, list) or len(lines) != len(expected):
        raise LabError("evidence_invalid", "evidence lines differ from manifest")
    for index, line in enumerate(lines):
        if not isinstance(line, dict):
            raise LabError("evidence_invalid", "evidence line shape")
        spec = expected[index]
        if set(line.keys()) != set(
            ("text", "left", "top", "right", "bottom", "confPermille")
        ):
            raise LabError("evidence_invalid", "evidence line keys")
        for key in ("left", "top", "right", "bottom", "confPermille"):
            if not is_int(line[key]) or line[key] != spec[key]:
                raise LabError("evidence_invalid", "evidence line coordinate mismatch")
        if line["text"] != spec["text"]:
            raise LabError("evidence_invalid", "evidence line text mismatch")


def validate_evidence(manifest, scenario, evidence, scenarios_sha256):
    if not isinstance(evidence, dict):
        raise LabError("evidence_invalid", "evidence root must be object")
    mode = scenario["mode"]
    common = {
        "schema",
        "collector_version",
        "synthetic",
        "scenario_id",
        "mode",
        "package",
        "versionName",
        "versionCode",
        "activity",
        "scenarios_sha256",
        "raw_files",
    }
    if mode == "a11y":
        allowed = common | {"texts"}
    elif mode == "notice":
        allowed = common | {"notification"}
    else:
        allowed = common | {"lines", "ocr_image", "confidence_source"}
    if set(evidence.keys()) != allowed:
        raise LabError("evidence_invalid", "evidence keys differ from schema")
    if (
        evidence["schema"] != EVIDENCE_SCHEMA
        or evidence["collector_version"] != COLLECTOR_VERSION
        or evidence["synthetic"] is not True
        or evidence["scenario_id"] != scenario["scenario_id"]
        or evidence["mode"] != mode
        or evidence["package"] != manifest["app"]["package"]
        or evidence["versionName"] != manifest["app"]["versionName"]
        or evidence["versionCode"] != manifest["app"]["versionCode"]
        or evidence["activity"] != scenario["activity"]
        or evidence["scenarios_sha256"] != scenarios_sha256
    ):
        raise LabError("evidence_invalid", "evidence metadata differs from manifest")
    raw_files = evidence["raw_files"]
    if not isinstance(raw_files, list) or len(raw_files) != len(scenario["raw_files"]):
        raise LabError("evidence_invalid", "evidence raw_files shape")
    for index, name in enumerate(scenario["raw_files"]):
        entry = raw_files[index]
        if (
            not isinstance(entry, dict)
            or set(entry.keys()) != set(("name", "sha256"))
            or entry["name"] != name
            or not is_hex64(entry["sha256"])
        ):
            raise LabError("evidence_invalid", "evidence raw file hash entry")
    if mode == "a11y":
        if evidence["texts"] != scenario["page_texts"]:
            raise LabError("evidence_invalid", "evidence texts differ from manifest")
    elif mode == "notice":
        notification = evidence["notification"]
        expected = scenario["notification"]
        if (
            not isinstance(notification, dict)
            or set(notification.keys()) != set(("title", "body"))
            or notification["title"] != expected["title"]
            or notification["body"] != expected["body"]
        ):
            raise LabError("evidence_invalid", "evidence notification differs from manifest")
    else:
        image = scenario["ocr"]["image"]
        ocr_image = evidence["ocr_image"]
        if (
            not isinstance(ocr_image, dict)
            or set(ocr_image.keys()) != set(("format", "width", "height"))
            or ocr_image["format"] != "png"
            or ocr_image["width"] != image["width"]
            or ocr_image["height"] != image["height"]
        ):
            raise LabError("evidence_invalid", "evidence image differs from manifest")
        if evidence["confidence_source"] != "synthetic-fixture":
            raise LabError("evidence_invalid", "evidence confidence_source")
        _validate_evidence_lines(evidence["lines"], manifest, scenario)


def compare_expected(label, expected, actual):
    if set(actual.keys()) != set(EXPECTED_KEYS):
        raise LabError("expectation_mismatch", label + " actual shape")
    for key in EXPECTED_KEYS:
        if key == "draft":
            continue
        if actual[key] != expected[key]:
            raise LabError(
                "expectation_mismatch", label + " field " + key + " differs"
            )
    if expected["draft"] is None:
        if actual["draft"] is not None:
            raise LabError("expectation_mismatch", label + " draft must be null")
        return
    if actual["draft"] is None:
        raise LabError("expectation_mismatch", label + " draft missing")
    if set(actual["draft"].keys()) != set(DRAFT_KEYS):
        raise LabError("expectation_mismatch", label + " draft shape")
    for key in DRAFT_KEYS:
        if actual["draft"][key] != expected["draft"][key]:
            raise LabError(
                "expectation_mismatch", label + " draft." + key + " differs"
            )


def expected_from_sim(actual):
    return {
        "matchedPackId": actual["matchedPackId"],
        "matchedRuleId": actual["matchedRuleId"],
        "matchedScene": actual["sceneId"],
        "page": actual["page"],
        "blocked": actual["blocked"],
        "reason": actual["reason"],
        "versionUnknown": actual["versionUnknown"],
        "draft": actual["draft"],
    }
