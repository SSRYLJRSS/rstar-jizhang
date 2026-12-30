#!/usr/bin/env python3
# Self-test for the Rstar rule pack v1/v2 specifications, examples, shared
# vectors, Skill templates and synthetic fixtures.
# Supports both repository root and packaged skill root layouts.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import ast
import base64
import hashlib
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile
import zlib

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import collect_evidence  # noqa: E402
import evidence_lab as lab  # noqa: E402
import make_fixture  # noqa: E402
import rule_validate  # noqa: E402
import simulate_rule_pack  # noqa: E402
import validate_rule_pack  # noqa: E402
import verify_rule_evidence  # noqa: E402
from rule_common import (  # noqa: E402
    BUILTIN_SPEC_SHA256,
    MAX_JSON_BYTES,
    RuleError,
    builtin_spec_sha_text,
    ji64,
    parse_fixture_text,
    parse_raw,
    verify_spec_sha,
    verify_spec_sha_named,
)
from rule_sim import (  # noqa: E402
    empty_overrides,
    parse_fixture_value,
    parse_overrides_value,
    simulate_packs,
    simulate_v2_packs,
)
from rule_validate import (  # noqa: E402
    compile_pack,
    compile_v2_pack,
    is_allowed_v2_pkg_spec,
    is_allowed_v2_pkg_spec_for_mode,
    lint_warnings,
)

FLOORS = {"validation": 80, "simulate": 40, "override": 15}

REQUIRED_VALIDATION = (
    "valid-minimal",
    "valid-full",
    "valid-multi-version",
    "valid-builtin-scene-declared",
    "json5-comment",
    "json5-single-quote",
    "json5-unquoted-key",
    "json5-trailing-comma",
    "zip-gzip-magic",
    "zip-magic",
    "invalid-utf8",
    "depth-32-ok",
    "depth-33-reject",
    "string-4096-ok",
    "string-4097-reject",
    "collection-2000-ok",
    "collection-2001-reject",
    "exponent-reject",
    "duplicate-key",
    "duplicate-key-unicode-escape",
    "lone-surrogate-reject",
    "unknown-top",
    "unknown-app",
    "unknown-scene",
    "unknown-rule",
    "unknown-version",
    "unknown-when",
    "unknown-condition",
    "unknown-pair",
    "unknown-extract-field",
    "unknown-extract-prop",
    "unknown-emit",
    "unknown-examples-item",
    "removed-app-modes",
    "removed-app-icon",
    "removed-rule-modes",
    "removed-emit-item",
    "removed-emit-channel",
    "unsupported-schema",
    "min-engine-too-new",
    "too-many-apps",
    "too-many-rules",
    "empty-rules",
    "duplicate-rule-id-pack",
    "duplicate-scene-id",
    "rule-scene-unresolved-builtin-without-declaration",
    "rule-scene-wrong-app",
    "version-null-reject",
    "version-empty-object-reject",
    "version-negative-code-reject",
    "version-min-gt-max-reject",
    "when-empty-object-ok",
    "pagekind-invalid-reject",
    "condition-text-and-pair-reject",
    "extract-take-invalid-enum",
    "extract-take-non-string",
    "extract-label-non-string",
    "extract-now-take-forbidden",
    "extract-null-reject",
    "emit-type-dynamic-reject",
    "emit-type-literal-ok",
    "emit-template-unclosed",
    "emit-template-unknown-var",
    "emit-template-var-without-extract",
    "emit-template-whitespace-reject",
    "emit-template-optional-var",
    "emit-template-now-optional-reject",
    "emit-template-extra-close",
    "emit-template-literal-spaces-ok",
    "examples-object-ok",
    "examples-unknown-field-reject",
    "control-char-any-string-reject",
    "overlong-name-reject-no-truncate",
    "url-outer-space-reject",
    "label-trim-store",
    "order-unknown-before-schema",
    "order-schema-before-missing-id",
    "order-app0-before-app1",
    "order-unknown-before-missing-required",
    "number-leading-zero-reject",
    "number-negative-leading-zero-reject",
    "number-negative-zero-ok",
    "number-plus-reject",
    "number-1-0-ok",
    "order-top-author-before-supporturi",
    "emit-template-empty-string-reject",
)

REQUIRED_SIMULATE = (
    "a11y-basic-expense",
    "a11y-version-exact-wins",
    "a11y-version-prefix-longest",
    "a11y-version-codes-range",
    "a11y-version-tie-declaration",
    "a11y-version-mixed-constraint",
    "a11y-unknown-version-generic-fallback",
    "a11y-no-match-no-generic",
    "a11y-manual-group-skips-version",
    "a11y-manual-group-missing-mode",
    "a11y-manual-group-condition-fail-no-fallback",
    "a11y-ignore-version-wins-manual",
    "a11y-manual-group-stale-fallback-auto",
    "a11y-scene-disabled-blocks",
    "a11y-mode-disabled-blocks",
    "a11y-own-ui-gate",
    "a11y-ignored-page-gate",
    "a11y-pagekind-output-only",
    "a11y-label-substring-sameline",
    "a11y-amount-negative-rounding",
    "a11y-time-utc8-leap",
    "a11y-order-id-rule-priority",
    "a11y-order-id-invalid-fallback",
    "a11y-currency-ignored",
    "notice-empty-title-body-ok",
    "notice-all-empty-reject",
    "notice-deny-status",
    "notice-deny-marketing",
    "notice-paid-keyword-overrides-marketing",
    "notice-version-group",
    "ocr-version-name-code-match",
    "ocr-unknown-version-generic-only",
    "ocr-currency-default-cny-mismatch-non-cny",
    "ocr-currency-custom-match",
    "ocr-list-page-reject",
    "ocr-unsupported-package",
    "multi-pack-order-imported-at-id",
    "version-unknown-diagnostic-true",
    "version-unknown-diagnostic-false",
    "ocr-currency-invalid-iso",
    "version-unknown-cross-mode-false",
    "a11y-empty-texts-reject",
    "a11y-all-whitespace-reject",
    "a11y-when-empty-now-still-rejects-empty",
    "emit-note-empty-falls-to-merchant",
    "emit-orderid-empty-falls-to-extract",
    "emit-orderid-invalid-sanitize-fail-fallback",
    "ocr-currency-whitespace-reject",
    "ocr-currency-missing-default-cny",
    "ocr-currency-empty-template-defaults-cny",
    "extract-string-whitespace-ok",
    "time-i64-plus-leading-zero-ok",
    "time-year-0000-leap-ok",
    "time-invalid-0000-02-30-reject",
)

REQUIRED_OVERRIDE = (
    "parse-ignore-version",
    "parse-version-group-scoped",
    "parse-duplicate-section",
    "parse-invalid-value",
    "parse-mixed-ignore-keys",
    "parse-orphan-scene",
    "parse-unknown-section-on-version",
    "write-preserve-version-on-ignore-toggle",
    "write-preserve-version-on-scene-toggle",
    "write-clear-version-auto",
    "write-set-version-group",
    "write-preserve-other-app-version-section",
    "write-preserve-orphans-and-comments",
    "write-omit-auto",
    "write-preserve-stale-id",
)

SUITE_REQUIRED = {
    "validation": REQUIRED_VALIDATION,
    "simulate": REQUIRED_SIMULATE,
    "override": REQUIRED_OVERRIDE,
}
SUITE_FILES = {
    "validation": "validation-cases.json",
    "simulate": "simulate-cases.json",
    "override": "override-cases.json",
}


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


def fail_and_exit(message):
    write_stdout("FAIL " + message)
    sys.exit(1)


def is_kebab_id(case_id):
    if not isinstance(case_id, str) or case_id == "":
        return False
    if case_id.startswith("-") or case_id.endswith("-") or "--" in case_id:
        return False
    for ch in case_id:
        if not (("a" <= ch <= "z") or ("0" <= ch <= "9") or ch == "-"):
            return False
    return True


def find_root(explicit):
    if explicit is not None:
        if not os.path.isdir(explicit):
            write_stderr("error: root directory not found")
            sys.exit(2)
        kind = classify_root(explicit)
        if kind is None:
            write_stderr("error: root is neither a repo root nor a skill root")
            sys.exit(2)
        return explicit, kind

    script_dir = os.path.dirname(os.path.abspath(__file__)) if "__file__" in globals() else os.getcwd()
    candidates = []
    seen = set()

    def add(directory):
        if directory and directory not in seen:
            seen.add(directory)
            candidates.append(directory)

    cwd = os.getcwd()
    add(cwd)
    # Ancestors of cwd.
    cur = cwd
    while True:
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        add(parent)
        cur = parent
    # Script directory and its ancestors (helps when invoked from another cwd).
    add(script_dir)
    parent = os.path.dirname(script_dir)
    add(parent)
    cur = script_dir
    while True:
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        add(parent)
        cur = parent
    for directory in candidates:
        kind = classify_root(directory)
        if kind is not None:
            return directory, kind
    write_stderr("error: could not detect repo root or skill root; pass --root <dir>")
    sys.exit(2)


def classify_root(directory):
    repo_rules = os.path.join(directory, "docs", "rules")
    if os.path.isfile(os.path.join(repo_rules, "rule-pack-v1.md")) and os.path.isfile(
        os.path.join(repo_rules, "rule-pack-v1.sha256")
    ):
        return "repo"
    refs = os.path.join(directory, "references")
    ref_md = os.path.isfile(os.path.join(refs, "rule-pack-v1.md"))
    ref_sha = os.path.isfile(os.path.join(refs, "rule-pack-v1.sha256"))
    v2_md = os.path.isfile(os.path.join(directory, "v2", "rule-pack-v2.md"))
    if ref_md and (ref_sha or v2_md):
        return "skill"
    return None


def read_file_bytes(path, missing_code):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        fail_and_exit("file: " + missing_code)


def load_vector_file(root, kind, suite):
    vectors_dir = (
        os.path.join(root, "docs", "rules", "test-vectors")
        if kind == "repo"
        else os.path.join(root, "test-vectors")
    )
    path = os.path.join(vectors_dir, SUITE_FILES[suite])
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except OSError:
        fail_and_exit(suite + ": vector_missing")
    if len(raw) > MAX_JSON_BYTES:
        fail_and_exit(suite + ": file_too_large")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        fail_and_exit(suite + ": invalid_utf8")
    try:
        value = parse_fixture_text(text, relaxed_string_limit=(suite == "validation"))
    except RuleError as exc:
        fail_and_exit(suite + ": " + exc.code)
    if not isinstance(value, dict):
        fail_and_exit(suite + ": envelope")
    if ji64(value.get("vectorSchema")) != 1:
        fail_and_exit(suite + ": vectorSchema")
    if value.get("suite") != suite:
        fail_and_exit(suite + ": suite")
    if value.get("spec") != "rule-pack-v1":
        fail_and_exit(suite + ": spec")
    cases = value.get("cases")
    if not isinstance(cases, list):
        fail_and_exit(suite + ": cases")
    if len(cases) < FLOORS[suite]:
        fail_and_exit(suite + ": case_count_below_floor")
    seen = set()
    for index, case in enumerate(cases):
        if not isinstance(case, dict):
            fail_and_exit(suite + ": case_not_object_" + str(index))
        case_id = case.get("id")
        if not is_kebab_id(case_id):
            fail_and_exit(suite + ": invalid_case_id_" + str(index))
        if case_id in seen:
            fail_and_exit(suite + ": duplicate_id_" + case_id)
        seen.add(case_id)
    for required_id in SUITE_REQUIRED[suite]:
        if required_id not in seen:
            fail_and_exit(suite + ": missing_required_id_" + required_id)
    return cases


def check_spec_sha(root, kind):
    if kind == "repo":
        md_path = os.path.join(root, "docs", "rules", "rule-pack-v1.md")
        sha_path = os.path.join(root, "docs", "rules", "rule-pack-v1.sha256")
    else:
        md_path = os.path.join(root, "references", "rule-pack-v1.md")
        sha_path = os.path.join(root, "references", "rule-pack-v1.sha256")
    try:
        with open(md_path, "rb") as handle:
            md_bytes = handle.read()
    except OSError:
        fail_and_exit("spec: missing_md")
    if os.path.exists(sha_path):
        try:
            with open(sha_path, "rb") as handle:
                sha_text = handle.read().decode("utf-8")
        except (OSError, UnicodeDecodeError):
            fail_and_exit("spec: invalid_sha_file")
    else:
        if kind == "repo":
            fail_and_exit("spec: invalid_sha_file")
        sha_text = builtin_spec_sha_text("rule-pack-v1.md")
    verified = verify_spec_sha(md_bytes, sha_text)
    if verified is None:
        tokens = sha_text.strip().split()
        if tokens and len(tokens[0]) == 64 and tokens[0] == tokens[0].lower():
            fail_and_exit("spec: sha256_mismatch")
        fail_and_exit("spec: invalid_sha_file")
    if verified != BUILTIN_SPEC_SHA256["rule-pack-v1.md"]:
        fail_and_exit("spec: sha256_mismatch")
    return verified


def assert_builtin_spec_compat(root, kind):
    if sorted(BUILTIN_SPEC_SHA256.keys()) != ["rule-pack-v1.md", "rule-pack-v2.md"]:
        fail_and_exit("builtin-spec: keys")
    for filename, digest in sorted(BUILTIN_SPEC_SHA256.items()):
        if len(digest) != 64 or digest != digest.lower():
            fail_and_exit("builtin-spec: bad_digest")
        for ch in digest:
            if ch not in "0123456789abcdef":
                fail_and_exit("builtin-spec: bad_digest")
        sha_text = builtin_spec_sha_text(filename)
        if "\r" in sha_text or not sha_text.endswith("\n"):
            fail_and_exit("builtin-spec: bad_text")
        if verify_spec_sha_named(b"probe\n", sha_text, filename) is not None:
            fail_and_exit("builtin-spec: accepted_wrong_md")
        if verify_spec_sha_named(b"probe\r\n", sha_text, filename) is not None:
            fail_and_exit("builtin-spec: accepted_crlf_md")
        wrong = "0" * 64 + "  " + filename + "\n"
        if verify_spec_sha_named(b"probe\n", wrong, filename) is not None:
            fail_and_exit("builtin-spec: accepted_wrong_digest")
    if kind == "repo":
        sha_paths = {
            "rule-pack-v1.md": os.path.join(root, "docs", "rules", "rule-pack-v1.sha256"),
            "rule-pack-v2.md": os.path.join(root, "docs", "rules", "v2", "rule-pack-v2.sha256"),
        }
    else:
        sha_paths = {
            "rule-pack-v1.md": os.path.join(root, "references", "rule-pack-v1.sha256"),
            "rule-pack-v2.md": os.path.join(root, "v2", "rule-pack-v2.sha256"),
        }
    for filename, sha_path in sorted(sha_paths.items()):
        if os.path.isfile(sha_path):
            try:
                with open(sha_path, "rb") as handle:
                    actual_text = handle.read().decode("utf-8")
            except (OSError, UnicodeDecodeError):
                fail_and_exit("builtin-spec: unreadable_sha_file")
            if actual_text != builtin_spec_sha_text(filename):
                fail_and_exit("builtin-spec: sha_file_mismatch")
    tmp = tempfile.mkdtemp(prefix="rstar-skillhub-layout-selftest-")
    try:
        refs = os.path.join(tmp, "references")
        v2 = os.path.join(tmp, "v2")
        os.makedirs(refs)
        os.makedirs(v2)
        with open(os.path.join(refs, "rule-pack-v1.md"), "wb") as handle:
            handle.write(b"probe-v1\n")
        with open(os.path.join(v2, "rule-pack-v2.md"), "wb") as handle:
            handle.write(b"probe-v2\n")
        if classify_root(tmp) != "skill":
            fail_and_exit("builtin-spec: skillhub_layout_not_skill_root")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def run_validation_cases(cases):
    for case in cases:
        case_id = case["id"]
        input_b64 = case.get("inputBase64")
        if not isinstance(input_b64, str):
            fail_and_exit("validation " + case_id + ": inputBase64")
        expect = case.get("expect")
        if not isinstance(expect, dict):
            fail_and_exit("validation " + case_id + ": expect")
        expect_ok = expect.get("ok")
        if not isinstance(expect_ok, bool):
            fail_and_exit("validation " + case_id + ": expect_ok")
        expect_code_raw = expect.get("code")
        if expect_code_raw is not None:
            if not isinstance(expect_code_raw, str):
                fail_and_exit("validation " + case_id + ": expect_code")
            expect_code = expect_code_raw
        else:
            expect_code = None
        expect_field = expect.get("field")
        if not isinstance(expect_field, str):
            expect_field = None
        try:
            raw = base64.b64decode(input_b64.encode("ascii"), validate=True)
        except Exception:
            fail_and_exit("validation " + case_id + ": invalid_base64")
        actual_ok = True
        actual_code = None
        actual_field = None
        try:
            value = parse_raw(raw, MAX_JSON_BYTES)
            compile_pack(value)
        except RuleError as exc:
            actual_ok = False
            actual_code = exc.code
            actual_field = exc.field
        if actual_ok != expect_ok:
            fail_and_exit(
                "validation "
                + case_id
                + ": expected="
                + ("ok" if expect_ok else str(expect_code))
                + " actual="
                + ("ok" if actual_ok else str(actual_code))
            )
        if actual_ok:
            if expect_code is not None:
                fail_and_exit("validation " + case_id + ": expected=ok actual=ok_code_nonnull")
        else:
            if expect_code is None or actual_code != expect_code:
                fail_and_exit(
                    "validation "
                    + case_id
                    + ": expected="
                    + str(expect_code)
                    + " actual="
                    + str(actual_code)
                )
            if expect_field is not None and actual_field != expect_field:
                fail_and_exit("validation " + case_id + ": field_mismatch")


def _expect_str(value, allow_null):
    if value is None:
        return None if allow_null else _INVALID
    if isinstance(value, str):
        return value
    return _INVALID


class _Invalid(object):
    pass


_INVALID = _Invalid()


def compare_draft(case_id, expected, actual):
    if expected is None:
        if actual is not None:
            fail_and_exit("simulate " + case_id + ": draft.expected_null")
        return
    if not isinstance(expected, dict):
        fail_and_exit("simulate " + case_id + ": draft.expect_shape")
    if actual is None:
        fail_and_exit("simulate " + case_id + ": draft.missing")
    kind = _expect_str(expected.get("kind"), False)
    if kind is _INVALID or actual["kind"] != kind:
        fail_and_exit("simulate " + case_id + ": draft.kind")
    for key, actual_key in (
        ("amountCents", "amountCents"),
        ("occurredAtMs", "occurredAtMs"),
    ):
        number = ji64(expected.get(key))
        if number is None or actual[actual_key] != number:
            fail_and_exit("simulate " + case_id + ": draft." + key)
    for key in ("note", "merchant", "accountName", "targetAccountName", "categoryName"):
        text = _expect_str(expected.get(key), False)
        if text is _INVALID or actual[key] != text:
            fail_and_exit("simulate " + case_id + ": draft." + key)
    for key in ("orderId", "currency"):
        text = _expect_str(expected.get(key), True)
        if text is _INVALID or actual[key] != text:
            fail_and_exit("simulate " + case_id + ": draft." + key)


def compare_sim_result(case_id, expected, actual):
    if not isinstance(expected, dict):
        fail_and_exit("simulate " + case_id + ": expect_shape")
    for key in ("matchedPackId", "matchedRuleId", "sceneId", "blocked", "reason"):
        wanted = _expect_str(expected.get(key), True)
        if wanted is _INVALID or actual[key] != wanted:
            if key == "reason":
                fail_and_exit(
                    "simulate "
                    + case_id
                    + ": reason expected="
                    + str(wanted)
                    + " actual="
                    + str(actual[key])
                )
            fail_and_exit("simulate " + case_id + ": " + key)
    page = _expect_str(expected.get("page"), False)
    if page is _INVALID or actual["page"] != page:
        fail_and_exit("simulate " + case_id + ": page")
    version_unknown = expected.get("versionUnknown")
    if not isinstance(version_unknown, bool) or actual["versionUnknown"] != version_unknown:
        fail_and_exit("simulate " + case_id + ": versionUnknown")
    if "draft" not in expected:
        fail_and_exit("simulate " + case_id + ": draft.missing_expect")
    compare_draft(case_id, expected.get("draft"), actual.get("draft"))


def run_simulate_cases(cases):
    for case in cases:
        case_id = case["id"]
        packs_raw = case.get("packs")
        if not isinstance(packs_raw, list):
            fail_and_exit("simulate " + case_id + ": packs")
        compiled = []
        for entry in packs_raw:
            if not isinstance(entry, dict):
                fail_and_exit("simulate " + case_id + ": pack_entry")
            imported = ji64(entry.get("importedAtMs"))
            if imported is None:
                imported = 0
            pack_value = entry.get("pack")
            if not isinstance(pack_value, dict):
                fail_and_exit("simulate " + case_id + ": pack_value")
            try:
                pack = compile_pack(pack_value)
            except RuleError as exc:
                fail_and_exit("simulate " + case_id + ": pack_" + exc.code)
            compiled.append((imported, pack))
        compiled.sort(key=lambda item: (item[0], item[1]["id"]))
        if "fixture" not in case:
            fail_and_exit("simulate " + case_id + ": fixture_missing")
        try:
            fixture = parse_fixture_value(case["fixture"])
            if "overrides" in case:
                overrides = parse_overrides_value(case["overrides"])
            else:
                overrides = empty_overrides()
        except RuleError as exc:
            fail_and_exit("simulate " + case_id + ": " + exc.code)
        if "expect" not in case:
            fail_and_exit("simulate " + case_id + ": expect_missing")
        result = simulate_packs(compiled, fixture, overrides)
        compare_sim_result(case_id, case["expect"], result)


def check_override_shapes(cases):
    for case in cases:
        case_id = case["id"]
        kind = case.get("kind")
        expect = case.get("expect")
        if not isinstance(expect, dict):
            fail_and_exit("override " + case_id + ": expect")
        if kind == "parse":
            if not isinstance(case.get("input"), str):
                fail_and_exit("override " + case_id + ": input")
            if not isinstance(expect.get("loaded"), bool):
                fail_and_exit("override " + case_id + ": expect.loaded")
            warnings = expect.get("warnings")
            if not isinstance(warnings, list) or not all(isinstance(x, str) for x in warnings):
                fail_and_exit("override " + case_id + ": expect.warnings")
            apps = expect.get("apps")
            if not isinstance(apps, list):
                fail_and_exit("override " + case_id + ": expect.apps")
            for item in apps:
                if (
                    not isinstance(item, dict)
                    or not isinstance(item.get("pkgSpec"), str)
                    or not isinstance(item.get("ignoreVersion"), bool)
                ):
                    fail_and_exit("override " + case_id + ": expect.apps.item")
            scenes = expect.get("scenes")
            if not isinstance(scenes, list):
                fail_and_exit("override " + case_id + ": expect.scenes")
            for item in scenes:
                if (
                    not isinstance(item, dict)
                    or not isinstance(item.get("pkgSpec"), str)
                    or not isinstance(item.get("sceneId"), str)
                    or not (
                        item.get("enabled") is None or isinstance(item.get("enabled"), bool)
                    )
                    or not isinstance(item.get("modesOff"), list)
                    or not all(
                        isinstance(mode, str) and mode in ("a11y", "notice", "ocr")
                        for mode in item.get("modesOff")
                    )
                ):
                    fail_and_exit("override " + case_id + ": expect.scenes.item")
            groups = expect.get("versionGroups")
            if not isinstance(groups, list):
                fail_and_exit("override " + case_id + ": expect.versionGroups")
            for item in groups:
                if (
                    not isinstance(item, dict)
                    or not isinstance(item.get("appKey"), str)
                    or not isinstance(item.get("groupId"), str)
                ):
                    fail_and_exit("override " + case_id + ": expect.versionGroups.item")
        elif kind == "write":
            if not isinstance(case.get("existing"), str):
                fail_and_exit("override " + case_id + ": existing")
            args = case.get("args")
            if not isinstance(args, dict):
                fail_and_exit("override " + case_id + ": args")
            if not isinstance(args.get("overrideKeys"), list) or not all(
                isinstance(x, str) for x in args.get("overrideKeys")
            ):
                fail_and_exit("override " + case_id + ": args.overrideKeys")
            if not isinstance(args.get("ignoreVersion"), bool):
                fail_and_exit("override " + case_id + ": args.ignoreVersion")
            if not isinstance(args.get("scenes"), dict):
                fail_and_exit("override " + case_id + ": args.scenes")
            if not (
                args.get("appKey") is None or isinstance(args.get("appKey"), str)
            ):
                fail_and_exit("override " + case_id + ": args.appKey")
            if not (
                args.get("versionGroup") is None or isinstance(args.get("versionGroup"), str)
            ):
                fail_and_exit("override " + case_id + ": args.versionGroup")
            if not isinstance(expect.get("ok"), bool):
                fail_and_exit("override " + case_id + ": expect.ok")
            if expect["ok"]:
                if not isinstance(expect.get("content"), str):
                    fail_and_exit("override " + case_id + ": expect.content")
            else:
                if not isinstance(expect.get("error"), str):
                    fail_and_exit("override " + case_id + ": expect.error")
            if "injectFailure" in case and not (
                case["injectFailure"] is None or isinstance(case["injectFailure"], str)
            ):
                fail_and_exit("override " + case_id + ": injectFailure")
        else:
            fail_and_exit("override " + case_id + ": kind")


def run_examples(root, kind):
    if kind == "repo":
        examples_dir = os.path.join(root, "docs", "rules", "examples")
    else:
        examples_dir = os.path.join(root, "examples")
    try:
        names = sorted(
            name for name in os.listdir(examples_dir) if name.endswith(".json")
        )
    except OSError:
        fail_and_exit("examples: directory_missing")
    if not names:
        fail_and_exit("examples: empty")
    count = 0
    for name in names:
        path = os.path.join(examples_dir, name)
        try:
            with open(path, "rb") as handle:
                raw = handle.read()
        except OSError:
            fail_and_exit("example " + name + ": missing")
        try:
            value = parse_raw(raw, MAX_JSON_BYTES)
            compile_pack(value)
        except RuleError as exc:
            fail_and_exit("example " + name + ": " + exc.code)
        count += 1
    return count


FORBIDDEN_IMPORT_ROOTS = (
    "urllib",
    "http",
    "socket",
    "ssl",
    "subprocess",
    "requests",
    "httpx",
    "aiohttp",
    "ftplib",
    "smtplib",
    "imaplib",
    "poplib",
    "telnetlib",
    "xmlrpc",
    "asyncio",
    "multiprocessing",
    "webbrowser",
    "datetime",
    "locale",
)
FORBIDDEN_CALL_NAMES = ("float", "eval", "exec", "compile", "__import__")
FORBIDDEN_OS_CALLS = (
    "system",
    "popen",
    "execv",
    "execve",
    "spawnv",
    "spawnve",
)


def purity_violations(source):
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return ["syntax_error"]
    violations = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                root = alias.name.split(".")[0]
                if root in FORBIDDEN_IMPORT_ROOTS:
                    violations.append("import:" + root)
        elif isinstance(node, ast.ImportFrom):
            root = (node.module or "").split(".")[0]
            if root in FORBIDDEN_IMPORT_ROOTS:
                violations.append("import_from:" + root)
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id in FORBIDDEN_CALL_NAMES:
                violations.append("call:" + node.func.id)
            elif (
                isinstance(node.func, ast.Attribute)
                and isinstance(node.func.value, ast.Name)
                and node.func.value.id == "os"
                and node.func.attr in FORBIDDEN_OS_CALLS
            ):
                violations.append("call:os." + node.func.attr)
        elif isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            violations.append("true_division")
        elif isinstance(node, ast.AugAssign) and isinstance(node.op, ast.Div):
            violations.append("true_division")
        elif isinstance(node, ast.Constant) and isinstance(node.value, float):
            violations.append("float_literal")
    return sorted(set(violations))


def assert_script_purity():
    scripts_dir = os.path.dirname(os.path.abspath(__file__))
    names = sorted(name for name in os.listdir(scripts_dir) if name.endswith(".py"))
    if not names:
        fail_and_exit("purity: no scripts found")
    for name in names:
        path = os.path.join(scripts_dir, name)
        try:
            with open(path, "r", encoding="utf-8") as handle:
                source = handle.read()
        except OSError:
            fail_and_exit("purity: unreadable script " + name)
        if purity_violations(source):
            fail_and_exit("purity: forbidden construct in " + name)
    probes = (
        "import subprocess\n",
        "import socket\n",
        "import urllib.request\n",
        "import requests\n",
        "x = float('1')\n",
        "y = 1 / 2\n",
        "eval('1')\n",
        "import os\nos.system('echo nope')\n",
    )
    for probe in probes:
        if not purity_violations(probe):
            fail_and_exit("purity negative was not rejected")


def _xml_escape(text):
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def _png_chunk(kind, data):
    return (
        len(data).to_bytes(4, "big")
        + kind
        + data
        + (zlib.crc32(kind + data) & 0xFFFFFFFF).to_bytes(4, "big")
    )


def _make_png(width, height):
    row = b"\x00" + b"\x00" * width
    raw = row * height
    ihdr = (
        width.to_bytes(4, "big")
        + height.to_bytes(4, "big")
        + bytes((8, 0, 0, 0, 0))
    )
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(raw, 9))
        + _png_chunk(b"IEND", b"")
    )


def _write_bytes(path, data):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "wb") as handle:
        handle.write(data)


def _write_json(path, value):
    _write_bytes(path, lab.dump_pretty_bytes(value))


def _write_synthetic_raw(raw_dir, manifest):
    os.makedirs(raw_dir)
    app = manifest["app"]
    package_txt = (
        "Packages:\n"
        "  Package [" + app["package"] + "] (synthetic):\n"
        "    versionCode=" + str(app["versionCode"]) + " minSdk=24 targetSdk=28\n"
        "    versionName=" + app["versionName"] + "\n"
    )
    _write_bytes(
        os.path.join(raw_dir, manifest["rawFiles"]["package"]),
        package_txt.encode("utf-8"),
    )
    scenarios = {}
    for scenario in manifest["scenarios"]:
        scenarios[scenario["scenario_id"]] = scenario

    pay = scenarios["pay_success"]
    pay_nodes = []
    for index, text in enumerate(pay["page_texts"]):
        pay_nodes.append(
            '<node index="' + str(index) + '" text="' + _xml_escape(text)
            + '" package="' + app["package"] + '" bounds="[0,'
            + str(index * 40) + '][1080,' + str(index * 40 + 40) + ']" />'
        )
    pay_xml = (
        "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>"
        '<hierarchy rotation="0">'
        + "".join(pay_nodes)
        + "</hierarchy>"
    )
    _write_bytes(
        os.path.join(raw_dir, manifest["rawFiles"]["payWindow"]),
        pay_xml.encode("utf-8"),
    )

    notice = scenarios["notice_success"]
    notices_txt = (
        "Current Notification Manager state:\n"
        "  Notification List:\n"
        "    NotificationRecord(0x00000001: pkg=" + app["package"]
        + " user=UserHandle{0} id=9401 tag=null)\n"
        "      extras={\n"
        "          android.title=String (" + notice["notification"]["title"] + ")\n"
        "          android.text=String (" + notice["notification"]["body"] + ")\n"
        "      }\n"
    )
    _write_bytes(
        os.path.join(raw_dir, manifest["rawFiles"]["notices"]),
        notices_txt.encode("utf-8"),
    )

    ocr = scenarios["ocr_demo"]
    ocr_nodes = []
    for index, line in enumerate(ocr["ocr"]["lines"]):
        bounds = (
            "[" + str(line["left"]) + "," + str(line["top"]) + "]["
            + str(line["right"]) + "," + str(line["bottom"]) + "]"
        )
        ocr_nodes.append(
            '<node index="' + str(index) + '" text="' + _xml_escape(line["text"])
            + '" package="' + app["package"] + '" bounds="' + bounds + '" />'
        )
    ocr_xml = (
        "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>"
        '<hierarchy rotation="0">'
        + "".join(ocr_nodes)
        + "</hierarchy>"
    )
    _write_bytes(
        os.path.join(raw_dir, manifest["rawFiles"]["ocrWindow"]),
        ocr_xml.encode("utf-8"),
    )
    image = ocr["ocr"]["image"]
    _write_bytes(
        os.path.join(raw_dir, manifest["rawFiles"]["ocrImage"]),
        _make_png(image["width"], image["height"]),
    )


def _run_cli(module, argv):
    old_out = sys.stdout
    old_err = sys.stderr
    out = io.StringIO()
    err = io.StringIO()
    try:
        sys.stdout = out
        sys.stderr = err
        try:
            code = module.main(argv)
        except SystemExit as exc:
            code = exc.code if isinstance(exc.code, int) else 1
    finally:
        sys.stdout = old_out
        sys.stderr = old_err
    return code, out.getvalue(), err.getvalue()


def _collect_all(raw_dir, work_dir):
    evidence_dir = os.path.join(work_dir, "evidence")
    fixtures_dir = os.path.join(work_dir, "fixtures")
    reports = {}
    for scenario_id, out_name in (
        ("pay_success", "pay.json"),
        ("notice_success", "notice.json"),
        ("ocr_demo", "ocr.json"),
    ):
        code, out, err = _run_cli(
            collect_evidence,
            [
                "--input",
                raw_dir,
                "--out",
                os.path.join(evidence_dir, out_name),
                "--fixtures-dir",
                fixtures_dir,
                "--scenario",
                scenario_id,
            ],
        )
        if code != 0:
            fail_and_exit("evidence collect " + scenario_id + ": " + err.strip())
        reports[scenario_id] = json.loads(out)
    return reports


def _verify_cli(pack_path, evidence_dir, fixtures_dir, receipt_dir):
    return _run_cli(
        verify_rule_evidence,
        [
            "--pack",
            pack_path,
            "--evidence",
            evidence_dir,
            "--fixtures",
            fixtures_dir,
            "--receipt-dir",
            receipt_dir,
        ],
    )


def _copy_work_dir(source, target):
    os.makedirs(target)
    shutil.copytree(os.path.join(source, "evidence"), os.path.join(target, "evidence"))
    shutil.copytree(os.path.join(source, "fixtures"), os.path.join(target, "fixtures"))


def _expect_verify_failure(base_work, pack_path, label, mutate, expected_code=None):
    root = tempfile.mkdtemp(prefix="rstar-evidence-negative-")
    try:
        work = os.path.join(root, "work")
        _copy_work_dir(base_work, work)
        mutate(work)
        receipt_dir = os.path.join(work, "receipts")
        code, out, err = _verify_cli(
            pack_path,
            os.path.join(work, "evidence"),
            os.path.join(work, "fixtures"),
            receipt_dir,
        )
        if code == 0:
            fail_and_exit("evidence negative accepted: " + label)
        if "Traceback" in err:
            fail_and_exit("evidence negative traceback: " + label)
        if expected_code is not None:
            if code != 1:
                fail_and_exit("evidence negative exit code: " + label)
            if "error: " + expected_code + ":" not in err:
                fail_and_exit("evidence negative code: " + label)
        receipt = os.path.join(receipt_dir, verify_rule_evidence.RECEIPT_NAME)
        if os.path.exists(receipt):
            fail_and_exit("evidence negative wrote receipt: " + label)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def _expect_collector_failure(raw_dir, work_dir, scenario_id, label, expected_code=None):
    evidence_dir = os.path.join(work_dir, "evidence")
    fixtures_dir = os.path.join(work_dir, "fixtures")
    out_name = scenario_id + ".json"
    code, _out, err = _run_cli(
        collect_evidence,
        [
            "--input",
            raw_dir,
            "--out",
            os.path.join(evidence_dir, out_name),
            "--fixtures-dir",
            fixtures_dir,
            "--scenario",
            scenario_id,
        ],
    )
    if code == 0:
        fail_and_exit("collector negative accepted: " + label)
    if "Traceback" in err:
        fail_and_exit("collector negative traceback: " + label)
    if expected_code is not None and ("error: " + expected_code + ":") not in err:
        fail_and_exit("collector negative code: " + label)
    if os.path.exists(os.path.join(evidence_dir, out_name)):
        fail_and_exit("collector negative wrote evidence: " + label)
    if os.path.exists(os.path.join(evidence_dir, scenario_id + ".expectations.json")):
        fail_and_exit("collector negative wrote expectations: " + label)
    if os.path.isdir(fixtures_dir):
        for name in os.listdir(fixtures_dir):
            if name.startswith(scenario_id + ".") and name.endswith(".fixture.json"):
                fail_and_exit("collector negative wrote fixture: " + label)


def _copy_raw(raw_dir, target):
    shutil.copytree(raw_dir, target)


def assert_evidence_self_tests():
    assert_script_purity()
    manifest, _manifest_raw, scenarios_sha256 = lab.load_manifest()
    pack_path = lab.canonical_pack_path()
    pack_raw = read_file_bytes(pack_path, "evidence_pack_missing")
    try:
        pack = compile_pack(parse_raw(pack_raw, MAX_JSON_BYTES))
    except RuleError as exc:
        fail_and_exit("evidence pack: " + exc.code)
    if pack["id"] != manifest["rulePackId"]:
        fail_and_exit("evidence pack id mismatch")
    if lint_warnings(pack):
        fail_and_exit("evidence pack has lint warnings")
    code, out, _err = _run_cli(validate_rule_pack, [pack_path, "--lint"])
    if code != 0 or out.strip() != '{"ok":true,"warnings":[]}':
        fail_and_exit("evidence pack lint output changed")

    root = tempfile.mkdtemp(prefix="rstar-evidence-selftest-")
    try:
        raw_dir = os.path.join(root, "raw")
        _write_synthetic_raw(raw_dir, manifest)
        work_dir = os.path.join(root, "work")
        reports = _collect_all(raw_dir, work_dir)
        out_names = {
            "pay_success": "pay.json",
            "notice_success": "notice.json",
            "ocr_demo": "ocr.json",
        }
        for scenario in manifest["scenarios"]:
            scenario_id = scenario["scenario_id"]
            report = reports[scenario_id]
            if report.get("ok") is not True:
                fail_and_exit("evidence collector report " + scenario_id)
            evidence_path = os.path.join(
                work_dir, "evidence", out_names[scenario_id]
            )
            if not os.path.isfile(evidence_path):
                fail_and_exit("evidence file missing " + scenario_id)
            expectations_path = os.path.join(
                work_dir, "evidence", scenario_id + ".expectations.json"
            )
            if not os.path.isfile(expectations_path):
                fail_and_exit("expectations missing " + scenario_id)
            evidence_raw = read_file_bytes(evidence_path, "evidence_missing")
            expectations = lab.parse_json_bytes(
                read_file_bytes(expectations_path, "expectations_missing"),
                "expectations_invalid",
            )
            if expectations["evidence_sha256"] != lab.sha256_hex(evidence_raw):
                fail_and_exit("expectations evidence hash " + scenario_id)
            if expectations["scenarios_sha256"] != scenarios_sha256:
                fail_and_exit("expectations scenarios hash " + scenario_id)
            if report["cleanup_required"] != scenario["raw_files"]:
                fail_and_exit("collector cleanup list " + scenario_id)
            if not report["fixtures"] or not report["retained"]:
                fail_and_exit("collector retention report " + scenario_id)
        receipt_dir = os.path.join(work_dir, "receipts")
        code, out, err = _verify_cli(
            pack_path,
            os.path.join(work_dir, "evidence"),
            os.path.join(work_dir, "fixtures"),
            receipt_dir,
        )
        if code != 0:
            fail_and_exit("evidence verify: " + err.strip())
        verify_report = json.loads(out)
        if (
            verify_report.get("ok") is not True
            or verify_report.get("verdict") != "ok"
            or verify_report.get("scenarios") != 3
            or verify_report.get("branches") != len(manifest["branches"]) + 3
        ):
            fail_and_exit("evidence verify report")
        receipt_path = os.path.join(receipt_dir, verify_rule_evidence.RECEIPT_NAME)
        receipt_raw = read_file_bytes(receipt_path, "evidence_receipt_missing")
        receipt = lab.parse_json_bytes(receipt_raw, "evidence_receipt_invalid")
        if receipt.get("verdict") != "ok":
            fail_and_exit("evidence receipt verdict")
        if len(receipt.get("matrix", [])) != len(manifest["branches"]) + 3:
            fail_and_exit("evidence receipt matrix")

        # Deterministic collector + verifier replay: same raw bytes, same outputs.
        raw_dir_2 = os.path.join(root, "raw2")
        _copy_raw(raw_dir, raw_dir_2)
        work_dir_2 = os.path.join(root, "work2")
        _collect_all(raw_dir_2, work_dir_2)
        for scenario in manifest["scenarios"]:
            scenario_id = scenario["scenario_id"]
            for rel in (
                os.path.join("evidence", out_names[scenario_id]),
                os.path.join("evidence", scenario_id + ".expectations.json"),
            ):
                if read_file_bytes(os.path.join(work_dir, rel), "det_missing") != read_file_bytes(
                    os.path.join(work_dir_2, rel), "det_missing"
                ):
                    fail_and_exit("collector determinism " + scenario_id)
        for name in sorted(os.listdir(os.path.join(work_dir, "fixtures"))):
            if read_file_bytes(
                os.path.join(work_dir, "fixtures", name), "det_missing"
            ) != read_file_bytes(
                os.path.join(work_dir_2, "fixtures", name), "det_missing"
            ):
                fail_and_exit("fixture determinism " + name)
        code, out, err = _verify_cli(
            pack_path,
            os.path.join(work_dir, "evidence"),
            os.path.join(work_dir, "fixtures"),
            receipt_dir,
        )
        if code != 0:
            fail_and_exit("evidence verify repeat: " + err.strip())
        receipt_raw_2 = read_file_bytes(receipt_path, "evidence_receipt_missing")
        if receipt_raw != receipt_raw_2:
            fail_and_exit("verification receipt determinism")

        # Collector negative cases.
        raw_missing = os.path.join(root, "raw-missing")
        _copy_raw(raw_dir, raw_missing)
        os.remove(os.path.join(raw_missing, manifest["rawFiles"]["payWindow"]))
        _expect_collector_failure(
            raw_missing,
            os.path.join(root, "neg-missing"),
            "pay_success",
            "missing raw file",
        )

        raw_version = os.path.join(root, "raw-version")
        _copy_raw(raw_dir, raw_version)
        package_path = os.path.join(raw_version, manifest["rawFiles"]["package"])
        package_text = read_file_bytes(package_path, "raw_missing").decode("utf-8")
        package_text = package_text.replace("versionName=1.0.0", "versionName=1.0.1")
        _write_bytes(package_path, package_text.encode("utf-8"))
        _expect_collector_failure(
            raw_version,
            os.path.join(root, "neg-version"),
            "pay_success",
            "package version mismatch",
        )

        raw_page = os.path.join(root, "raw-page")
        _copy_raw(raw_dir, raw_page)
        pay_path = os.path.join(raw_page, manifest["rawFiles"]["payWindow"])
        pay_text = read_file_bytes(pay_path, "raw_missing").decode("utf-8")
        pay_text = pay_text.replace('text="支付成功"', 'text="支付失败"')
        _write_bytes(pay_path, pay_text.encode("utf-8"))
        _expect_collector_failure(
            raw_page,
            os.path.join(root, "neg-page"),
            "pay_success",
            "page text mismatch",
        )

        raw_notice = os.path.join(root, "raw-notice")
        _copy_raw(raw_dir, raw_notice)
        notices_path = os.path.join(raw_notice, manifest["rawFiles"]["notices"])
        notices_text = read_file_bytes(notices_path, "raw_missing").decode("utf-8")
        notices_text = notices_text.replace(
            "android.title=String (88.80)", "android.title=String (88.81)"
        )
        _write_bytes(notices_path, notices_text.encode("utf-8"))
        _expect_collector_failure(
            raw_notice,
            os.path.join(root, "neg-notice"),
            "notice_success",
            "notification title mismatch",
        )

        raw_notice_pkg = os.path.join(root, "raw-notice-pkg")
        _copy_raw(raw_dir, raw_notice_pkg)
        notices_path = os.path.join(raw_notice_pkg, manifest["rawFiles"]["notices"])
        notices_text = read_file_bytes(notices_path, "raw_missing").decode("utf-8")
        notices_text = notices_text.replace(
            "pkg=" + manifest["app"]["package"] + " ",
            "pkg=" + manifest["app"]["package"] + ".real ",
        )
        _write_bytes(notices_path, notices_text.encode("utf-8"))
        _expect_collector_failure(
            raw_notice_pkg,
            os.path.join(root, "neg-notice-pkg"),
            "notice_success",
            "notification extended package",
            "notice_mismatch",
        )

        raw_ocr = os.path.join(root, "raw-ocr")
        _copy_raw(raw_dir, raw_ocr)
        ocr_xml_path = os.path.join(raw_ocr, manifest["rawFiles"]["ocrWindow"])
        ocr_xml_text = read_file_bytes(ocr_xml_path, "raw_missing").decode("utf-8")
        ocr_xml_text = ocr_xml_text.replace("[40,140][160,200]", "[41,140][160,200]")
        _write_bytes(ocr_xml_path, ocr_xml_text.encode("utf-8"))
        _expect_collector_failure(
            raw_ocr,
            os.path.join(root, "neg-ocr-bounds"),
            "ocr_demo",
            "OCR bounds mismatch",
        )

        raw_png = os.path.join(root, "raw-png")
        _copy_raw(raw_dir, raw_png)
        image = None
        for scenario in manifest["scenarios"]:
            if scenario["scenario_id"] == "ocr_demo":
                image = scenario["ocr"]["image"]
        _write_bytes(
            os.path.join(raw_png, manifest["rawFiles"]["ocrImage"]),
            _make_png(image["width"] + 1, image["height"]),
        )
        _expect_collector_failure(
            raw_png,
            os.path.join(root, "neg-png"),
            "ocr_demo",
            "PNG dimensions mismatch",
        )

        # Verify negative cases: hand-written / tampered expectations, evidence,
        # fixtures, missing files, CLI expectations override, wrong pack.
        def mutate_handwritten_expectations(work):
            _write_json(
                os.path.join(work, "evidence", "pay_success.expectations.json"),
                {
                    "schema": "rstar-rule-expectations.v1",
                    "scenario_id": "pay_success",
                    "evidence_sha256": "0" * 64,
                    "scenarios_sha256": scenarios_sha256,
                    "expected": {},
                    "branches": {},
                },
            )

        _expect_verify_failure(
            work_dir,
            pack_path,
            "hand-written expectations",
            mutate_handwritten_expectations,
        )

        def mutate_expectations_hash(work):
            path = os.path.join(work, "evidence", "pay_success.expectations.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "expectations_missing"), "expectations_invalid"
            )
            value["evidence_sha256"] = "0" * 64
            _write_json(path, value)

        _expect_verify_failure(
            work_dir, pack_path, "expectations evidence hash", mutate_expectations_hash
        )

        def mutate_scenarios_hash(work):
            path = os.path.join(work, "evidence", "ocr_demo.expectations.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "expectations_missing"), "expectations_invalid"
            )
            value["scenarios_sha256"] = "0" * 64
            _write_json(path, value)

        _expect_verify_failure(
            work_dir, pack_path, "expectations scenarios hash", mutate_scenarios_hash
        )

        def mutate_expected_value(work):
            path = os.path.join(work, "evidence", "pay_success.expectations.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "expectations_missing"), "expectations_invalid"
            )
            value["expected"]["draft"]["amountCents"] = 1235
            _write_json(path, value)

        _expect_verify_failure(
            work_dir, pack_path, "expectations expected value", mutate_expected_value
        )

        def mutate_branch_expected(work):
            path = os.path.join(work, "evidence", "pay_success.expectations.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "expectations_missing"), "expectations_invalid"
            )
            value["branches"]["pay_when_text_extra_still_matches"]["draft"]["amountCents"] = 1235
            _write_json(path, value)

        _expect_verify_failure(
            work_dir, pack_path, "expectations branch value", mutate_branch_expected
        )

        def mutate_missing_expectations(work):
            os.remove(os.path.join(work, "evidence", "ocr_demo.expectations.json"))

        _expect_verify_failure(
            work_dir, pack_path, "missing expectations", mutate_missing_expectations
        )

        def mutate_evidence_bytes(work):
            path = os.path.join(work, "evidence", "pay.json")
            _write_bytes(path, read_file_bytes(path, "evidence_missing") + b"\n")

        _expect_verify_failure(
            work_dir, pack_path, "tampered evidence", mutate_evidence_bytes
        )

        def mutate_malformed_evidence(work):
            path = os.path.join(work, "evidence", "pay.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "evidence_missing"), "evidence_invalid"
            )
            del value["texts"]
            _write_json(path, value)

        _expect_verify_failure(
            work_dir,
            pack_path,
            "malformed evidence",
            mutate_malformed_evidence,
            "evidence_invalid",
        )

        def mutate_missing_evidence(work):
            os.remove(os.path.join(work, "evidence", "notice.json"))

        _expect_verify_failure(
            work_dir, pack_path, "missing evidence", mutate_missing_evidence
        )

        def mutate_fixture_value(work):
            path = os.path.join(work, "fixtures", "pay_success.positive.fixture.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "fixture_missing"), "fixture_invalid"
            )
            value["fixture"]["texts"][0] = "SYNTHETIC-TAMPERED"
            _write_json(path, value)

        _expect_verify_failure(
            work_dir, pack_path, "tampered fixture", mutate_fixture_value
        )

        def mutate_fixture_derived_hash(work):
            path = os.path.join(work, "fixtures", "ocr_demo.positive.fixture.json")
            value = lab.parse_json_bytes(
                read_file_bytes(path, "fixture_missing"), "fixture_invalid"
            )
            value["derived_from_evidence_sha256"] = "0" * 64
            _write_json(path, value)

        _expect_verify_failure(
            work_dir,
            pack_path,
            "fixture derived hash",
            mutate_fixture_derived_hash,
        )

        def mutate_missing_fixture(work):
            os.remove(
                os.path.join(work, "fixtures", "notice_success.positive.fixture.json")
            )

        _expect_verify_failure(
            work_dir, pack_path, "missing fixture", mutate_missing_fixture
        )

        def mutate_extra_fixture(work):
            _write_json(
                os.path.join(work, "fixtures", "pay_success.extra.fixture.json"),
                {"schema": lab.FIXTURE_SCHEMA},
            )

        _expect_verify_failure(
            work_dir, pack_path, "unexpected fixture", mutate_extra_fixture
        )

        wrong_pack_value = json.loads(pack_raw.decode("utf-8"))
        wrong_pack_value["apps"][0]["rules"][0]["emit"]["note"] = "SYNTHETIC-WRONG-NOTE"
        wrong_pack_path = os.path.join(root, "wrong-pack.json")
        _write_json(wrong_pack_path, wrong_pack_value)
        code, _out, _err = _verify_cli(
            wrong_pack_path,
            os.path.join(work_dir, "evidence"),
            os.path.join(work_dir, "fixtures"),
            os.path.join(root, "wrong-pack-receipts"),
        )
        if code == 0:
            fail_and_exit("verify accepted wrong pack output")

        code, _out, _err = _run_cli(
            verify_rule_evidence,
            [
                "--pack",
                pack_path,
                "--evidence",
                os.path.join(work_dir, "evidence"),
                "--fixtures",
                os.path.join(work_dir, "fixtures"),
                "--receipt-dir",
                os.path.join(root, "expectations-arg-receipts"),
                "--expectations",
                os.path.join(work_dir, "evidence", "pay_success.expectations.json"),
            ],
        )
        if code != 2:
            fail_and_exit("verify accepted --expectations option")
    finally:
        shutil.rmtree(root, ignore_errors=True)


def _v2_dir(root, kind):
    if kind == "repo":
        return os.path.join(root, "docs", "rules", "v2")
    return os.path.join(root, "v2")


def _skill_dir(root, kind):
    if kind == "repo":
        return os.path.join(root, "skills", "rstar-rule-author")
    return root


def run_v2_validation_if_present(root, kind):
    v2_dir = _v2_dir(root, kind)
    if not os.path.isdir(v2_dir):
        return None
    vec_path = os.path.join(v2_dir, "test-vectors", "validation-cases.json")
    if not os.path.isfile(vec_path):
        fail_and_exit("v2-validation: vector_missing")
    md_path = os.path.join(v2_dir, "rule-pack-v2.md")
    sha_path = os.path.join(v2_dir, "rule-pack-v2.sha256")
    try:
        with open(md_path, "rb") as handle:
            md_bytes = handle.read()
    except OSError:
        fail_and_exit("v2-spec: unreadable")
    if os.path.exists(sha_path):
        try:
            with open(sha_path, "rb") as handle:
                sha_text = handle.read().decode("utf-8")
        except (OSError, UnicodeDecodeError):
            fail_and_exit("v2-spec: unreadable")
    else:
        if kind == "repo":
            fail_and_exit("v2-spec: unreadable")
        sha_text = builtin_spec_sha_text("rule-pack-v2.md")
    v2_digest = verify_spec_sha_named(md_bytes, sha_text, "rule-pack-v2.md")
    if v2_digest is None:
        fail_and_exit("v2-spec: sha256_mismatch")
    if v2_digest != BUILTIN_SPEC_SHA256["rule-pack-v2.md"]:
        fail_and_exit("v2-spec: sha256_mismatch")
    try:
        with open(vec_path, "rb") as handle:
            raw_vec = handle.read()
        vec_doc = json.loads(raw_vec.decode("utf-8"))
    except Exception:
        fail_and_exit("v2-validation: vector_unreadable")
    if vec_doc.get("vectorSchema") != 2 or vec_doc.get("suite") != "validation":
        fail_and_exit("v2-validation: envelope")
    cases = vec_doc.get("cases")
    if not isinstance(cases, list) or len(cases) < 60:
        fail_and_exit("v2-validation: case_count_below_floor")
    seen = set()
    for case in cases:
        cid = case.get("id")
        if not is_kebab_id(cid) or cid in seen:
            fail_and_exit("v2-validation: invalid_or_dup_id_" + str(cid))
        seen.add(cid)
        parser = case.get("parser", "v2")
        expect = case.get("expect") or {}
        if "rawBase64" in case:
            raw_bytes = base64.b64decode(case["rawBase64"].encode("ascii"), validate=True)
        elif "input" in case:
            in_path = os.path.normpath(os.path.join(os.path.dirname(vec_path), case["input"]))
            with open(in_path, "rb") as handle:
                raw_bytes = handle.read()
        else:
            raw_bytes = json.dumps(case["sample"], ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        actual_ok = True
        actual_code = None
        actual_field = None
        try:
            parsed = parse_raw(raw_bytes, MAX_JSON_BYTES)
            compile_v2_pack(parsed)
        except RuleError as exc:
            actual_ok = False
            actual_code = exc.code
            actual_field = exc.field
        if actual_ok != expect.get("ok"):
            fail_and_exit("v2-validation " + cid + ": ok_mismatch")
        if not actual_ok:
            if actual_code != expect.get("code"):
                fail_and_exit(
                    "v2-validation " + cid + ": code expected=" + str(expect.get("code")) + " actual=" + str(actual_code)
                )
            exp_field = expect.get("field")
            if exp_field is not None and actual_field != exp_field:
                fail_and_exit(
                    "v2-validation " + cid + ": field expected=" + str(exp_field) + " actual=" + str(actual_field)
                )
    p1_path = os.path.join(v2_dir, "test-vectors", "p1-package-spec-cases.json")
    if not os.path.isfile(p1_path):
        fail_and_exit("v2-p1-package: vector_missing")
    try:
        with open(p1_path, "rb") as handle:
            p1_doc = json.loads(handle.read().decode("utf-8"))
    except Exception:
        fail_and_exit("v2-p1-package: vector_unreadable")
    p1_cases = p1_doc.get("cases")
    if not isinstance(p1_cases, list) or len(p1_cases) != 18:
        fail_and_exit("v2-p1-package: case_count")
    for case in p1_cases:
        cid = case.get("id")
        spec = case.get("spec")
        if is_allowed_v2_pkg_spec(spec) != case.get("base"):
            fail_and_exit("v2-p1-package " + str(cid) + ": base")
        for mode in ("a11y", "notice", "ocr"):
            if is_allowed_v2_pkg_spec_for_mode(spec, mode) != case.get(mode):
                fail_and_exit("v2-p1-package " + str(cid) + ": " + mode)
    limit_raw = _v2_package_limit_raw
    try:
        compile_v2_pack(parse_raw(limit_raw(100), MAX_JSON_BYTES))
    except RuleError:
        fail_and_exit("v2-package-limit: 100 rejected")
    try:
        compile_v2_pack(parse_raw(limit_raw(101), MAX_JSON_BYTES))
    except RuleError as exc:
        if exc.code != "invalid_json" or exc.field != "apps":
            fail_and_exit("v2-package-limit: 101 wrong error")
    else:
        fail_and_exit("v2-package-limit: 101 accepted")
    try:
        compile_v2_pack(parse_raw(_v2_mode_prefix_raw("example.a11y.prefix", ("a11y",)), MAX_JSON_BYTES))
    except RuleError:
        fail_and_exit("v2-mixed-mode: a11y prefix rejected")
    for second_mode in ("notice", "ocr"):
        try:
            compile_v2_pack(
                parse_raw(
                    _v2_mode_prefix_raw("example.mixed." + second_mode, ("a11y", second_mode)),
                    MAX_JSON_BYTES,
                )
            )
        except RuleError as exc:
            if exc.code != "invalid_json" or exc.field != "apps[0].packageNames":
                fail_and_exit("v2-mixed-mode " + second_mode + ": wrong error")
        else:
            fail_and_exit("v2-mixed-mode " + second_mode + ": accepted")
    return (v2_digest, len(cases))


def _v2_package_limit_raw(count):
    apps = []
    index = 0
    while index < count:
        take = min(20, count - index)
        pkgs = ",".join(
            '"com.example.pkg%03d"' % (index + offset) for offset in range(take)
        )
        app_index = len(apps)
        apps.append(
            '{"packageNames":[%s],"scenes":[{"id":"scene%d","name":"S%d"}],'
            '"rules":[{"id":"rule%d","mode":"a11y","scene":"scene%d","when":{},'
            '"steps":[],"emit":{"type":"expense","empty":true}}]}'
            % (pkgs, app_index, app_index, app_index, app_index)
        )
        index += take
    return (
        '{"schema":2,"id":"example.package.limit","name":"P","version":1,'
        '"minEngine":2,"apps":[%s]}' % ",".join(apps)
    ).encode("utf-8")


def _v2_mode_prefix_raw(pack_id, modes):
    rules = []
    for index, mode in enumerate(modes):
        emit = (
            '"type":"expense","currency":"CNY","timeFallback":"reject","empty":true'
            if mode == "ocr"
            else '"type":"expense","empty":true'
        )
        rules.append(
            '{"id":"rule%d","mode":"%s","scene":"scene0","when":{},"steps":[],'
            '"emit":{%s}}' % (index, mode, emit)
        )
    return (
        '{"schema":2,"id":"%s","name":"P","version":1,"minEngine":2,'
        '"apps":[{"packageNames":["com.example."],"scenes":[{"id":"scene0","name":"S"}],'
        '"rules":[%s]}]}' % (pack_id, ",".join(rules))
    ).encode("utf-8")


def _v2_plain_json(value):
    if value is None or isinstance(value, (str, bool)):
        return value
    number = ji64(value)
    if number is not None:
        return number
    if isinstance(value, list):
        return [_v2_plain_json(item) for item in value]
    if isinstance(value, dict):
        return {key: _v2_plain_json(item) for key, item in value.items()}
    return value


def _v2_strict_equal(expected, actual, path="$"):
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
    if isinstance(expected, list) and isinstance(actual, list):
        if len(expected) != len(actual):
            return path
        for index, (left, right) in enumerate(zip(expected, actual)):
            mismatch = _v2_strict_equal(
                left, right, "%s[%d]" % (path, index)
            )
            if mismatch is not None:
                return mismatch
        return None
    if isinstance(expected, dict) and isinstance(actual, dict):
        if set(expected.keys()) != set(actual.keys()):
            return path
        for key in expected:
            mismatch = _v2_strict_equal(
                expected[key], actual[key], path + "." + key
            )
            if mismatch is not None:
                return mismatch
        return None
    return path


def run_v2_simulation_if_present(root, kind):
    v2_dir = _v2_dir(root, kind)
    if not os.path.isdir(v2_dir):
        return None
    path = os.path.join(
        v2_dir,
        "test-vectors",
        "simulate-cases.json",
    )
    if not os.path.isfile(path):
        fail_and_exit("v2-simulate: vector_missing")
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except OSError:
        fail_and_exit("v2-simulate: unreadable")
    if len(raw) > MAX_JSON_BYTES:
        fail_and_exit("v2-simulate: file_too_large")
    try:
        doc = parse_fixture_text(
            raw.decode("utf-8"), relaxed_string_limit=True
        )
    except (UnicodeDecodeError, RuleError):
        fail_and_exit("v2-simulate: vector_unreadable")
    if not isinstance(doc, dict):
        fail_and_exit("v2-simulate: envelope")
    if (
        ji64(doc.get("vectorSchema")) != 2
        or doc.get("suite") != "simulate"
        or doc.get("spec") != "rule-pack-v2"
    ):
        fail_and_exit("v2-simulate: envelope")
    cases = doc.get("cases")
    if not isinstance(cases, list):
        fail_and_exit("v2-simulate: cases")
    seen = set()
    for index, case in enumerate(cases):
        if not isinstance(case, dict):
            fail_and_exit("v2-simulate: case_not_object_" + str(index))
        case_id = case.get("id")
        if not is_kebab_id(case_id) or case_id in seen:
            fail_and_exit(
                "v2-simulate: invalid_or_dup_id_" + str(case_id)
            )
        seen.add(case_id)
        if "packs" not in case or "fixture" not in case or "expect" not in case:
            fail_and_exit("v2-simulate " + case_id + ": missing_input")
        try:
            actual = simulate_v2_packs(
                case.get("packs"),
                case.get("fixture"),
                case.get("overrides"),
                preferred_pack_id=case.get("preferredPackId"),
                ruleset=case.get("ruleset"),
            )
        except RuleError as exc:
            fail_and_exit(
                "v2-simulate " + case_id + ": " + exc.code
            )
        expected = _v2_plain_json(case.get("expect"))
        mismatch = _v2_strict_equal(expected, actual)
        if mismatch is not None:
            fail_and_exit(
                "v2-simulate " + case_id + ": mismatch_at_" + mismatch
            )
    return len(cases)


def run_v2_examples_and_skill_assets(root, kind):
    v2_dir = _v2_dir(root, kind)
    if not os.path.isdir(v2_dir):
        return (0, 0, 0)
    examples_dir = os.path.join(v2_dir, "examples")
    try:
        example_names = sorted(
            name for name in os.listdir(examples_dir) if name.endswith(".json")
        )
    except OSError:
        fail_and_exit("v2-examples: directory_missing")
    if len(example_names) < 2:
        fail_and_exit("v2-examples: case_count_below_floor")
    for name in example_names:
        path = os.path.join(examples_dir, name)
        try:
            with open(path, "rb") as handle:
                raw = handle.read()
            value = parse_raw(raw, MAX_JSON_BYTES)
            compile_v2_pack(value)
        except OSError:
            fail_and_exit("v2-example " + name + ": missing")
        except RuleError as exc:
            fail_and_exit("v2-example " + name + ": " + exc.code)

    skill_dir = _skill_dir(root, kind)
    templates_dir = os.path.join(skill_dir, "templates")
    try:
        template_names = sorted(
            name
            for name in os.listdir(templates_dir)
            if name.startswith("v2-") and name.endswith(".json")
        )
    except OSError:
        fail_and_exit("v2-templates: directory_missing")
    if len(template_names) < 2:
        fail_and_exit("v2-templates: case_count_below_floor")
    template_packs = {}
    for name in template_names:
        path = os.path.join(templates_dir, name)
        try:
            with open(path, "rb") as handle:
                raw = handle.read()
            value = parse_raw(raw, MAX_JSON_BYTES)
            compile_v2_pack(value)
        except OSError:
            fail_and_exit("v2-template " + name + ": missing")
        except RuleError as exc:
            fail_and_exit("v2-template " + name + ": " + exc.code)
        template_packs[name] = value

    fixtures_dir = os.path.join(skill_dir, "fixtures", "v2")
    try:
        fixture_names = sorted(
            name for name in os.listdir(fixtures_dir) if name.endswith(".json")
        )
    except OSError:
        fail_and_exit("v2-fixtures: directory_missing")
    if len(fixture_names) < 2:
        fail_and_exit("v2-fixtures: case_count_below_floor")
    for name in fixture_names:
        path = os.path.join(fixtures_dir, name)
        try:
            with open(path, "rb") as handle:
                raw = handle.read()
            case = parse_raw(raw, MAX_JSON_BYTES)
        except OSError:
            fail_and_exit("v2-fixture " + name + ": missing")
        except RuleError as exc:
            fail_and_exit("v2-fixture " + name + ": " + exc.code)
        if not isinstance(case, dict):
            fail_and_exit("v2-fixture " + name + ": envelope")
        template_name = case.get("template")
        if not isinstance(template_name, str) or template_name not in template_packs:
            fail_and_exit("v2-fixture " + name + ": template")
        fixture = case.get("fixture")
        expect = case.get("expect")
        overrides = case.get("overrides", {})
        if not isinstance(fixture, dict) or not isinstance(expect, dict):
            fail_and_exit("v2-fixture " + name + ": envelope")
        if not isinstance(overrides, dict):
            fail_and_exit("v2-fixture " + name + ": overrides")
        try:
            actual = simulate_v2_packs(
                [(0, template_packs[template_name])],
                fixture,
                overrides,
            )
        except RuleError as exc:
            fail_and_exit("v2-fixture " + name + ": " + exc.code)
        mismatch = _v2_strict_equal(_v2_plain_json(expect), actual)
        if mismatch is not None:
            fail_and_exit("v2-fixture " + name + ": mismatch_at_" + mismatch)
    return (len(example_names), len(template_names), len(fixture_names))


def test_keystore_fixture(root, kind):
    # The synthetic lab keystore is embedded as base64 in build_apk.py; verify
    # the decoded bytes match the original SHA-256/size and that a corrupted
    # constant is rejected, without needing an Android SDK or JDK.
    skill_dir = _skill_dir(root, kind)
    script_path = os.path.join(
        skill_dir, "fixtures", "android-rstar-skill-lab", "build_apk.py"
    )
    if not os.path.isfile(script_path):
        fail_and_exit("keystore: build_apk_missing")
    legacy_path = os.path.join(
        skill_dir, "fixtures", "android-rstar-skill-lab", "lab-debug.keystore"
    )
    if os.path.lexists(legacy_path):
        fail_and_exit("keystore: binary_file_present")
    spec = importlib.util.spec_from_file_location("rstar_lab_build_apk", script_path)
    if spec is None or spec.loader is None:
        fail_and_exit("keystore: build_apk_unloadable")
    module = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(module)
    except Exception:
        fail_and_exit("keystore: build_apk_load_failed")
    try:
        data = module.decode_keystore_bytes()
    except module.BuildError:
        fail_and_exit("keystore: decode_failed")
    if len(data) != module.KEYSTORE_SIZE:
        fail_and_exit("keystore: size_mismatch")
    if hashlib.sha256(data).hexdigest() != module.KEYSTORE_SHA256:
        fail_and_exit("keystore: sha_mismatch")
    encoded = base64.b64encode(data).decode("ascii")
    corrupted = ("A" if encoded[0] != "A" else "B") + encoded[1:]
    try:
        module.decode_keystore_base64(corrupted)
    except module.BuildError:
        pass
    else:
        fail_and_exit("keystore: corrupted_constant_not_rejected")
    try:
        module.decode_keystore_base64("not-base64!")
    except module.BuildError:
        pass
    else:
        fail_and_exit("keystore: invalid_base64_not_rejected")
    return 1


def _tool_v2_pack():
    return {
        "schema": 2,
        "id": "tool.v2.pack",
        "name": "工具层测试包",
        "version": 1,
        "minEngine": 2,
        "apps": [
            {
                "packageNames": ["com.tencent.mm"],
                "name": "测试应用",
                "scenes": [{"id": "tool.v2.scene", "name": "测试场景"}],
                "rules": [
                    {
                        "id": "tool.v2.a11y",
                        "name": "测试规则",
                        "mode": "a11y",
                        "scene": "tool.v2.scene",
                        "when": {
                            "all": [
                                {
                                    "source": "a11y.texts",
                                    "op": "contains",
                                    "text": "支付成功",
                                }
                            ]
                        },
                        "steps": [
                            {
                                "op": "extract",
                                "as": "amount",
                                "source": "a11y.texts",
                                "kind": "builtinMoney",
                                "required": True,
                            }
                        ],
                        "emit": {
                            "type": "expense",
                            "amount": "{amount}",
                            "pageKind": "PaySuccess",
                            "sourcePolicy": "default",
                        },
                        "examples": [
                            {"name": "合成示例", "texts": ["支付成功", "¥12.34"]}
                        ],
                    }
                ],
            }
        ],
    }


def _tool_write_json(path, value):
    data = (
        json.dumps(value, ensure_ascii=False, indent=2) + "\n"
    ).encode("utf-8")
    _write_bytes(path, data)


def _tool_has_cjk(text):
    for ch in text:
        if 0x4E00 <= ord(ch) <= 0x9FFF:
            return True
    return False


def assert_tool_layer_self_tests():
    work = tempfile.mkdtemp(prefix="rstar-tool-layer-")
    try:
        good_pack = _tool_v2_pack()
        good_path = os.path.join(work, "good.pack.json")
        _tool_write_json(good_path, good_pack)

        code, out, err = _run_cli(validate_rule_pack, [good_path, "--json"])
        if code != 0 or out != '{"ok":true}\n' or err != "":
            fail_and_exit("tool-layer: validate default ok output changed")
        code, out, err = _run_cli(
            validate_rule_pack, [good_path, "--json", "--lint"]
        )
        if code != 0 or out != '{"ok":true,"warnings":[]}\n':
            fail_and_exit("tool-layer: validate clean lint output changed")

        bad = _tool_v2_pack()
        bad["apps"][0]["packageNames"] = ["com.cxincx.rstar"]
        bad_path = os.path.join(work, "bad.pack.json")
        _tool_write_json(bad_path, bad)
        expected_single = (
            '{"ok":false,"errors":[{"code":"invalid_json",'
            '"path":"apps[0].packageNames","detail":"packageName not allowed"}]}\n'
        )
        code, out, err = _run_cli(validate_rule_pack, [bad_path, "--json"])
        if code != 1 or out != expected_single or err != "":
            fail_and_exit("tool-layer: validate single error json changed")
        code, out, err = _run_cli(
            validate_rule_pack, [bad_path, "--json", "--all-errors"]
        )
        if code != 1 or out != expected_single:
            fail_and_exit("tool-layer: validate all-errors single error differs")

        code, out, err = _run_cli(validate_rule_pack, [bad_path, "--human"])
        if (
            code != 1
            or "校验失败" not in out
            or "apps[0].packageNames" not in out
            or "\x1b[" in out
            or "{" in out
        ):
            fail_and_exit("tool-layer: validate human output invalid")
        code, _out, err = _run_cli(
            validate_rule_pack, [bad_path, "--human", "--json"]
        )
        if code != 2 or "不能同时使用" not in err:
            fail_and_exit("tool-layer: validate --human/--json exclusion missing")
        code, _out, err = _run_cli(validate_rule_pack, ["--human"])
        if code != 2 or "错误" not in err:
            fail_and_exit("tool-layer: validate human usage error not Chinese")
        code, _out, err = _run_cli(validate_rule_pack, ["--bogus", "--human"])
        if (
            code != 2
            or "未知选项" not in err
            or "用法：" not in err
            or "error: unknown option" in err
        ):
            fail_and_exit("tool-layer: --human after unknown option not Chinese")
        code, out, _err = _run_cli(validate_rule_pack, [good_path, "--human"])
        if code != 0 or "校验通过" not in out:
            fail_and_exit("tool-layer: validate human success output invalid")

        multi = _tool_v2_pack()
        multi["apps"][0]["rules"] = [
            {
                "id": "r1",
                "mode": "a11y",
                "scene": "tool.v2.scene",
                "when": {},
            },
            {"id": "r2", "mode": "bad", "scene": "nope", "when": {}},
        ]
        multi_path = os.path.join(work, "multi.pack.json")
        _tool_write_json(multi_path, multi)
        code, out, _err = _run_cli(validate_rule_pack, [multi_path, "--json"])
        if code != 1:
            fail_and_exit("tool-layer: multi-error default should fail")
        first_error = json.loads(out)["errors"][0]
        code, out, _err = _run_cli(
            validate_rule_pack, [multi_path, "--json", "--all-errors"]
        )
        if code != 1:
            fail_and_exit("tool-layer: multi-error all-errors should fail")
        errors = json.loads(out)["errors"]
        if len(errors) < 3 or errors[0] != first_error:
            fail_and_exit("tool-layer: all-errors collection mismatch")
        paths = set(err["path"] for err in errors)
        if (
            "apps[0].rules[0].emit" not in paths
            or "apps[0].rules[1].mode" not in paths
            or "apps[0].rules[1].scene" not in paths
        ):
            fail_and_exit("tool-layer: all-errors missing independent errors")

        tail_order = _tool_v2_pack()
        tail_order["author"] = "   "
        tail_order["supportUri"] = " https://example.invalid/help"
        tail_order_path = os.path.join(work, "tail-order.pack.json")
        _tool_write_json(tail_order_path, tail_order)
        code, out, _err = _run_cli(validate_rule_pack, [tail_order_path, "--json"])
        if code != 1:
            fail_and_exit("tool-layer: author/supportUri default check failed")
        order_first = json.loads(out)["errors"][0]
        code, out, _err = _run_cli(
            validate_rule_pack,
            [tail_order_path, "--json", "--all-errors"],
        )
        order_errors = json.loads(out)["errors"]
        if (
            code != 1
            or len(order_errors) != 2
            or order_errors[0] != order_first
            or order_errors[0]["path"] != "author"
            or order_errors[1]["path"] != "supportUri"
        ):
            fail_and_exit("tool-layer: all-errors top-level order mismatch")

        many = _tool_v2_pack()
        many["apps"][0]["rules"] = [
            {
                "id": "r%d" % index,
                "mode": "a11y",
                "scene": "tool.v2.scene",
                "when": {},
            }
            for index in range(60)
        ]
        many_path = os.path.join(work, "many.pack.json")
        _tool_write_json(many_path, many)
        code, out, _err = _run_cli(
            validate_rule_pack, [many_path, "--json", "--all-errors"]
        )
        if code != 1 or len(json.loads(out)["errors"]) != 50:
            fail_and_exit("tool-layer: all-errors 50 cap failed")

        lint_pack = _tool_v2_pack()
        del lint_pack["apps"][0]["name"]
        lint_rule = lint_pack["apps"][0]["rules"][0]
        del lint_rule["examples"]
        lint_rule["when"] = {}
        lint_rule["version"] = {"names": {"prefix": "8.0."}}
        lint_path = os.path.join(work, "lint.pack.json")
        _tool_write_json(lint_path, lint_pack)
        code, out, _err = _run_cli(
            validate_rule_pack, [lint_path, "--json", "--lint"]
        )
        if code != 0:
            fail_and_exit("tool-layer: v2 lint must not change exit code")
        warnings = json.loads(out)["warnings"]
        codes = [item["code"] for item in warnings]
        if sorted(codes) != sorted(
            [
                "missing_examples",
                "no_positive_when",
                "missing_app_name",
                "missing_generic_version",
            ]
        ):
            fail_and_exit("tool-layer: v2 lint codes mismatch: %r" % (codes,))
        expected_lint_paths = {
            "missing_app_name": "apps[0].name",
            "no_positive_when": "apps[0].rules[0].when",
            "missing_examples": "apps[0].rules[0].examples",
            "missing_generic_version": "apps[0].rules[0].version",
        }
        for warning in warnings:
            if warning["path"] != expected_lint_paths[warning["code"]]:
                fail_and_exit("tool-layer: v2 lint path mismatch")
            if not _tool_has_cjk(warning["detail"]):
                fail_and_exit("tool-layer: v2 lint detail must be Chinese")
        code, out, _err = _run_cli(
            validate_rule_pack, [lint_path, "--human", "--lint"]
        )
        if (
            code != 0
            or "校验通过" not in out
            or "missing_generic_version" not in out
        ):
            fail_and_exit("tool-layer: v2 lint human output invalid")

        fixtures_dir = os.path.join(work, "fixtures")
        os.makedirs(fixtures_dir)
        a11y_path = os.path.join(fixtures_dir, "a11y.case.json")
        notice_path = os.path.join(fixtures_dir, "notice.case.json")
        ocr_path = os.path.join(fixtures_dir, "ocr.case.json")
        code, _out, err = _run_cli(
            make_fixture,
            [
                "--mode",
                "a11y",
                "--package",
                "com.tencent.mm",
                "--out",
                a11y_path,
                "--expect",
                "matched",
                "--scene",
                "tool.v2.scene",
            ],
        )
        if code != 0 or err != "" or os.path.getsize(a11y_path) > 256 * 1024:
            fail_and_exit("tool-layer: make_fixture a11y failed")
        code, _out, err = _run_cli(
            make_fixture,
            [
                "--mode",
                "notice",
                "--package",
                "com.tencent.mm",
                "--out",
                notice_path,
                "--expect",
                "no_match",
                "--scene",
                "tool.v2.scene",
            ],
        )
        if code != 0 or err != "":
            fail_and_exit("tool-layer: make_fixture notice failed")
        code, _out, err = _run_cli(
            make_fixture,
            [
                "--mode",
                "ocr",
                "--package",
                "com.tencent.mm",
                "--out",
                ocr_path,
                "--expect",
                "no_match",
                "--scene",
                "tool.v2.scene",
            ],
        )
        if code != 0 or err != "" or os.path.getsize(ocr_path) > 256 * 1024:
            fail_and_exit("tool-layer: make_fixture ocr failed")
        with open(ocr_path, "r", encoding="utf-8") as handle:
            ocr_case = json.load(handle)
        ocr_lines = ocr_case["fixture"]["lines"]
        if ocr_case["synthetic"] is not True or len(ocr_lines) < 2:
            fail_and_exit("tool-layer: make_fixture ocr shape invalid")
        previous_top = -1
        for line in ocr_lines:
            for key in ("text",):
                if key not in line:
                    fail_and_exit("tool-layer: make_fixture ocr line missing text")
            for key in ("left", "top", "right", "bottom", "confPermille"):
                if not isinstance(line.get(key), int):
                    fail_and_exit("tool-layer: make_fixture ocr coordinates missing")
            if line["top"] <= previous_top or line["bottom"] <= line["top"]:
                fail_and_exit("tool-layer: make_fixture ocr coordinates invalid")
            previous_top = line["top"]
        code, _out, err = _run_cli(
            make_fixture,
            [
                "--mode",
                "ocr",
                "--package",
                "com.tencent.mm",
                "--out",
                os.path.join(work, "too-long.case.json"),
                "--text",
                "x" * 3000,
            ],
        )
        if code == 0:
            fail_and_exit("tool-layer: make_fixture must reject oversized text")
        for label, extra_args in (
            (
                "package-without-dot",
                [
                    "--mode",
                    "a11y",
                    "--package",
                    "framework",
                    "--out",
                    os.path.join(work, "no-dot.case.json"),
                ],
            ),
            (
                "lowercase-currency",
                [
                    "--mode",
                    "a11y",
                    "--package",
                    "com.tencent.mm",
                    "--out",
                    os.path.join(work, "bad-currency.case.json"),
                    "--ledger-currency",
                    "cny",
                ],
            ),
            (
                "duplicate-option",
                [
                    "--mode",
                    "a11y",
                    "--package",
                    "com.tencent.mm",
                    "--out",
                    os.path.join(work, "duplicate.case.json"),
                    "--version-code",
                    "1",
                    "--version-code",
                    "2",
                ],
            ),
        ):
            code, _out, _err = _run_cli(make_fixture, extra_args)
            if code == 0:
                fail_and_exit("tool-layer: make_fixture must reject " + label)

        pack_path = os.path.join(work, "pack.json")
        _tool_write_json(pack_path, _tool_v2_pack())
        code, out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--fixture", a11y_path, "--json"],
        )
        if code != 0 or err != "":
            fail_and_exit("tool-layer: simulate single fixture failed")
        result = json.loads(out)
        result_keys = [
            "outcome",
            "matchedPackId",
            "matchedRuleId",
            "sceneId",
            "page",
            "blocked",
            "versionUnknown",
            "draft",
            "hints",
            "ocrDiag",
            "reasonCode",
            "reasonText",
            "budgetExceeded",
        ]
        if list(result.keys()) != result_keys:
            fail_and_exit("tool-layer: simulate 13-field output shape changed")
        if out != json.dumps(result, ensure_ascii=False, separators=(",", ":")) + "\n":
            fail_and_exit("tool-layer: simulate compact json changed")
        code, _out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--fixture", a11y_path, "--json", "--check-expect"],
        )
        if code != 0 or err != "":
            fail_and_exit("tool-layer: simulate single check-expect failed")

        mismatch_dir = os.path.join(work, "mismatch")
        os.makedirs(mismatch_dir)
        mismatch_path = os.path.join(mismatch_dir, "notice.case.json")
        with open(notice_path, "r", encoding="utf-8") as handle:
            notice_case = json.load(handle)
        notice_case["expect"] = {"outcome": "matched"}
        _tool_write_json(mismatch_path, notice_case)
        code, _out, err = _run_cli(
            simulate_rule_pack,
            [
                "--pack",
                pack_path,
                "--fixture",
                mismatch_path,
                "--json",
                "--check-expect",
            ],
        )
        if code != 1 or "expect mismatch" not in err:
            fail_and_exit("tool-layer: simulate single expect mismatch not caught")
        code, _out, err = _run_cli(
            simulate_rule_pack,
            [
                "--pack",
                pack_path,
                "--fixture",
                mismatch_path,
                "--summary",
            ],
        )
        if code != 1 or "失败" not in _out:
            fail_and_exit("tool-layer: single summary mismatch exit failed")

        bad_pack = _tool_v2_pack()
        bad_pack["apps"][0]["packageNames"] = ["com.cxincx.rstar"]
        bad_pack_path = os.path.join(work, "bad-pack.json")
        _tool_write_json(bad_pack_path, bad_pack)
        code, out, err = _run_cli(
            simulate_rule_pack,
            [
                "--pack",
                bad_pack_path,
                "--fixture",
                os.path.join(work, "missing.case.json"),
                "--json",
            ],
        )
        if (
            code != 2
            or out != ""
            or "input file not found or not readable" not in err
        ):
            fail_and_exit("tool-layer: simulate fixture IO precedence changed")

        original_compile_v2 = rule_validate.compile_v2_pack
        compile_calls = [0]

        def counting_compile_v2(value):
            compile_calls[0] += 1
            return original_compile_v2(value)

        rule_validate.compile_v2_pack = counting_compile_v2
        try:
            code, out, err = _run_cli(
                simulate_rule_pack,
                [
                    "--pack",
                    pack_path,
                    "--batch",
                    fixtures_dir,
                    "--check-expect",
                    "--json",
                ],
            )
        finally:
            rule_validate.compile_v2_pack = original_compile_v2
        if code != 0 or err != "":
            fail_and_exit("tool-layer: simulate batch check-expect failed")
        if compile_calls[0] != 1:
            fail_and_exit(
                "tool-layer: batch compiled v2 pack %d times" % compile_calls[0]
            )
        batch = json.loads(out)
        if (
            batch.get("ok") is not True
            or batch.get("checkedExpect") is not True
            or batch.get("total") != 3
            or batch.get("failed") != 0
            or len(batch.get("cases", [])) != 3
        ):
            fail_and_exit("tool-layer: simulate batch json shape invalid")
        batch_modes = sorted(item["mode"] for item in batch["cases"])
        if batch_modes != ["a11y", "notice", "ocr"]:
            fail_and_exit("tool-layer: simulate batch mixed modes failed")
        for item in batch["cases"]:
            if item.get("expectOk") is not True or item.get("ok") is not True:
                fail_and_exit("tool-layer: simulate batch case expectation failed")
        single_results = {}
        for path in (a11y_path, notice_path, ocr_path):
            single_code, single_out, single_err = _run_cli(
                simulate_rule_pack,
                ["--pack", pack_path, "--fixture", path, "--json"],
            )
            if single_code != 0 or single_err != "":
                fail_and_exit("tool-layer: simulate single comparison failed")
            single_results[os.path.basename(path)] = json.loads(single_out)
        for item in batch["cases"]:
            expected_result = single_results.get(item["file"])
            if expected_result is None or item.get("result") != expected_result:
                fail_and_exit("tool-layer: batch result differs from single run")

        code, out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--batch", fixtures_dir, "--summary"],
        )
        if code != 0 or err != "":
            fail_and_exit("tool-layer: simulate summary failed")
        for token in (
            "| 应用 | 方式 | 场景 | 正例 | 反例 | 结果 |",
            "com.tencent.mm",
            "a11y",
            "notice",
            "ocr",
            "1/1 通过",
        ):
            if token not in out:
                fail_and_exit("tool-layer: simulate summary missing token")

        code, out, _err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--batch", mismatch_dir, "--json"],
        )
        if code != 0 or json.loads(out)["cases"][0]["expectOk"] is not False:
            fail_and_exit("tool-layer: batch without check-expect exit semantics")
        code, out, _err = _run_cli(
            simulate_rule_pack,
            [
                "--pack",
                pack_path,
                "--batch",
                mismatch_dir,
                "--check-expect",
                "--json",
            ],
        )
        if code != 1 or json.loads(out)["failed"] != 1:
            fail_and_exit("tool-layer: batch check-expect mismatch exit failed")
        code, out, _err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--batch", mismatch_dir, "--summary"],
        )
        if code != 1 or "失败" not in out:
            fail_and_exit("tool-layer: batch summary mismatch exit failed")

        many_dir = os.path.join(work, "many-cases")
        os.makedirs(many_dir)
        tiny = b'{"fixture":{}}'
        for index in range(501):
            _write_bytes(
                os.path.join(many_dir, "c%03d.case.json" % index), tiny
            )
        code, _out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--batch", many_dir, "--json"],
        )
        if code != 2 or "500" not in err:
            fail_and_exit("tool-layer: batch case count limit not enforced")

        big_dir = os.path.join(work, "big-case")
        os.makedirs(big_dir)
        _write_bytes(
            os.path.join(big_dir, "big.case.json"), b" " * (2 * 1024 * 1024 + 1)
        )
        code, _out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", pack_path, "--batch", big_dir, "--json"],
        )
        if code != 2 or "size limit" not in err:
            fail_and_exit("tool-layer: batch single file size limit not enforced")
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main(argv):
    explicit_root = None
    show_v2 = False
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--root":
            if index + 1 >= len(argv) or explicit_root is not None:
                write_stderr("usage: self_test.py [--root <dir>] [--v2]")
                return 2
            explicit_root = argv[index + 1]
            index += 2
        elif arg == "--v2":
            show_v2 = True
            index += 1
        else:
            write_stderr("usage: self_test.py [--root <dir>] [--v2]")
            return 2
    root, kind = find_root(explicit_root)
    assert_builtin_spec_compat(root, kind)
    digest = check_spec_sha(root, kind)

    validation_cases = load_vector_file(root, kind, "validation")
    run_validation_cases(validation_cases)

    simulate_cases = load_vector_file(root, kind, "simulate")
    run_simulate_cases(simulate_cases)

    override_cases = load_vector_file(root, kind, "override")
    check_override_shapes(override_cases)

    example_count = run_examples(root, kind)

    assert_evidence_self_tests()

    v2_info = run_v2_validation_if_present(root, kind)
    v2_sim_info = run_v2_simulation_if_present(root, kind)
    run_v2_examples_and_skill_assets(root, kind)
    test_keystore_fixture(root, kind)
    assert_tool_layer_self_tests()

    write_stdout("rule-pack-v1.md sha256: " + digest)
    write_stdout("validation: %d cases" % len(validation_cases))
    write_stdout("simulate: %d cases" % len(simulate_cases))
    write_stdout("override: %d cases (envelope only)" % len(override_cases))
    write_stdout("examples: %d" % example_count)
    if show_v2 and v2_info is not None:
        write_stdout("rule-pack-v2.md sha256: " + v2_info[0])
        write_stdout("v2-validation: %d cases" % v2_info[1])
    if show_v2 and v2_sim_info is not None:
        write_stdout("v2-simulate: %d cases" % v2_sim_info)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
