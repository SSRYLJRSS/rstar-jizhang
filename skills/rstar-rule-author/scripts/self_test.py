#!/usr/bin/env python3
# Self-test for the Rstar rule pack v1 specification, examples and shared vectors.
# Supports both repository root and packaged skill root layouts.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import base64
import os
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import (  # noqa: E402
    MAX_JSON_BYTES,
    RuleError,
    ji64,
    parse_fixture_text,
    parse_raw,
    verify_spec_sha,
)
from rule_sim import (  # noqa: E402
    empty_overrides,
    parse_fixture_value,
    parse_overrides_value,
    simulate_packs,
)
from rule_validate import compile_pack  # noqa: E402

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
    if os.path.isfile(os.path.join(refs, "rule-pack-v1.md")) and os.path.isfile(
        os.path.join(refs, "rule-pack-v1.sha256")
    ):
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
    try:
        with open(sha_path, "rb") as handle:
            sha_text = handle.read().decode("utf-8")
    except (OSError, UnicodeDecodeError):
        fail_and_exit("spec: invalid_sha_file")
    verified, _normalized = verify_spec_sha(md_bytes, sha_text)
    if verified is None:
        tokens = sha_text.strip().split()
        if tokens and len(tokens[0]) == 64 and tokens[0] == tokens[0].lower():
            fail_and_exit("spec: sha256_mismatch")
        fail_and_exit("spec: invalid_sha_file")
    return verified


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


def main(argv):
    explicit_root = None
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--root":
            if index + 1 >= len(argv) or explicit_root is not None:
                write_stderr("usage: self_test.py [--root <dir>]")
                return 2
            explicit_root = argv[index + 1]
            index += 2
        else:
            write_stderr("usage: self_test.py [--root <dir>]")
            return 2
    root, kind = find_root(explicit_root)
    digest = check_spec_sha(root, kind)

    validation_cases = load_vector_file(root, kind, "validation")
    run_validation_cases(validation_cases)

    simulate_cases = load_vector_file(root, kind, "simulate")
    run_simulate_cases(simulate_cases)

    override_cases = load_vector_file(root, kind, "override")
    check_override_shapes(override_cases)

    example_count = run_examples(root, kind)

    write_stdout("rule-pack-v1.md sha256: " + digest)
    write_stdout("validation: %d cases" % len(validation_cases))
    write_stdout("simulate: %d cases" % len(simulate_cases))
    write_stdout("override: %d cases (envelope only)" % len(override_cases))
    write_stdout("examples: %d" % example_count)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
