#!/usr/bin/env python3
# Self-test for the Rstar rule pack v2 specification, examples, shared
# vectors, Skill templates and synthetic fixtures.
# Supports both repository root and packaged skill root layouts.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import ast
import base64
import io
import json
import os
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import make_fixture  # noqa: E402
import rule_validate  # noqa: E402
import simulate_rule_pack  # noqa: E402
import validate_rule_pack  # noqa: E402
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
    simulate_v2_packs,
)
from rule_validate import (  # noqa: E402
    compile_v2_pack,
    is_allowed_v2_pkg_spec,
    is_allowed_v2_pkg_spec_for_mode,
)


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
    if os.path.isfile(
        os.path.join(directory, "docs", "rules", "v2", "rule-pack-v2.md")
    ):
        return "repo"
    if os.path.isfile(os.path.join(directory, "v2", "rule-pack-v2.md")):
        return "skill"
    return None


def read_file_bytes(path, missing_code):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        fail_and_exit("file: " + missing_code)


def _v2_paths(root, kind):
    v2_dir = _v2_dir(root, kind)
    return {
        "dir": v2_dir,
        "md": os.path.join(v2_dir, "rule-pack-v2.md"),
        "sha": os.path.join(v2_dir, "rule-pack-v2.sha256"),
    }


def check_spec_sha(root, kind):
    paths = _v2_paths(root, kind)
    try:
        with open(paths["md"], "rb") as handle:
            md_bytes = handle.read()
    except OSError:
        fail_and_exit("spec: missing_md")
    if os.path.exists(paths["sha"]):
        try:
            with open(paths["sha"], "rb") as handle:
                sha_text = handle.read().decode("utf-8")
        except (OSError, UnicodeDecodeError):
            fail_and_exit("spec: invalid_sha_file")
    else:
        if kind == "repo":
            fail_and_exit("spec: invalid_sha_file")
        sha_text = builtin_spec_sha_text("rule-pack-v2.md")
    verified = verify_spec_sha(md_bytes, sha_text)
    if verified is None:
        tokens = sha_text.strip().split()
        if tokens and len(tokens[0]) == 64 and tokens[0] == tokens[0].lower():
            fail_and_exit("spec: sha256_mismatch")
        fail_and_exit("spec: invalid_sha_file")
    if verified != BUILTIN_SPEC_SHA256["rule-pack-v2.md"]:
        fail_and_exit("spec: sha256_mismatch")
    return verified


def assert_builtin_spec_compat(root, kind):
    if sorted(BUILTIN_SPEC_SHA256.keys()) != ["rule-pack-v2.md"]:
        fail_and_exit("builtin-spec: keys")
    digest = BUILTIN_SPEC_SHA256["rule-pack-v2.md"]
    if len(digest) != 64 or digest != digest.lower():
        fail_and_exit("builtin-spec: bad_digest")
    for ch in digest:
        if ch not in "0123456789abcdef":
            fail_and_exit("builtin-spec: bad_digest")
    sha_text = builtin_spec_sha_text("rule-pack-v2.md")
    if "\r" in sha_text or not sha_text.endswith("\n"):
        fail_and_exit("builtin-spec: bad_text")
    if verify_spec_sha_named(b"probe\n", sha_text, "rule-pack-v2.md") is not None:
        fail_and_exit("builtin-spec: accepted_wrong_md")
    if verify_spec_sha(b"probe\r\n", sha_text) is not None:
        fail_and_exit("builtin-spec: accepted_crlf_md")
    if verify_spec_sha(b"probe\n", sha_text) is not None:
        fail_and_exit("builtin-spec: accepted_wrong_md")
    wrong = "0" * 64 + "  rule-pack-v2.md\n"
    if verify_spec_sha(b"probe\n", wrong) is not None:
        fail_and_exit("builtin-spec: accepted_wrong_digest")
    sha_path = _v2_paths(root, kind)["sha"]
    if os.path.isfile(sha_path):
        try:
            with open(sha_path, "rb") as handle:
                actual_text = handle.read().decode("utf-8")
        except (OSError, UnicodeDecodeError):
            fail_and_exit("builtin-spec: unreadable_sha_file")
        if actual_text != builtin_spec_sha_text("rule-pack-v2.md"):
            fail_and_exit("builtin-spec: sha_file_mismatch")
    tmp = tempfile.mkdtemp(prefix="rstar-skillhub-layout-selftest-")
    try:
        v2 = os.path.join(tmp, "v2")
        os.makedirs(v2)
        with open(os.path.join(v2, "rule-pack-v2.md"), "wb") as handle:
            handle.write(b"probe-v2\n")
        if classify_root(tmp) != "skill":
            fail_and_exit("builtin-spec: skillhub_layout_not_skill_root")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    legacy = tempfile.mkdtemp(prefix="rstar-legacy-only-layout-selftest-")
    try:
        refs = os.path.join(legacy, "references")
        os.makedirs(refs)
        legacy_name = "rule-pack-" + "v1.md"
        with open(os.path.join(refs, legacy_name), "wb") as handle:
            handle.write(b"probe-old\n")
        if classify_root(legacy) is not None:
            fail_and_exit("builtin-spec: legacy_only_layout_still_accepted")
    finally:
        shutil.rmtree(legacy, ignore_errors=True)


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


def _write_bytes(path, data):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "wb") as handle:
        handle.write(data)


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
        fail_and_exit("v2-validation: directory_missing")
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
        fail_and_exit("v2-simulate: directory_missing")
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
        fail_and_exit("v2-examples: directory_missing")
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
    if len(template_names) < 4:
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

        code, _out, err = _run_cli(
            validate_rule_pack, [good_path, "--schema", "2"]
        )
        if code != 2 or "unknown option" not in err:
            fail_and_exit("tool-layer: validate must reject removed --schema option")
        code, _out, err = _run_cli(
            validate_rule_pack, [good_path, "--schema=2", "--human"]
        )
        if code != 2 or "未知选项" not in err:
            fail_and_exit("tool-layer: validate must reject removed --schema= option")

        legacy = _tool_v2_pack()
        legacy["schema"] = 1
        legacy_path = os.path.join(work, "legacy.pack.json")
        _tool_write_json(legacy_path, legacy)
        code, out, err = _run_cli(
            validate_rule_pack, [legacy_path, "--json"]
        )
        if (
            code != 1
            or err != ""
            or "unsupported_schema" not in out
            or '"path":"schema"' not in out
        ):
            fail_and_exit(
                "tool-layer: validate must reject schema 1 as unsupported_schema"
            )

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

        retired_pack = _tool_v2_pack()
        retired_pack["apps"][0]["rules"][0]["version"] = {"codes": {"max": 3239}}
        retired_path = os.path.join(work, "retired.pack.json")
        _tool_write_json(retired_path, retired_pack)
        code, out, _err = _run_cli(
            validate_rule_pack, [retired_path, "--json", "--lint"]
        )
        if code != 0 or json.loads(out)["warnings"] != []:
            fail_and_exit("tool-layer: codes.max-only retirement group must not warn")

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

        code, out, err = _run_cli(
            simulate_rule_pack,
            ["--pack", legacy_path, "--fixture", a11y_path, "--json"],
        )
        if (
            code != 1
            or err != ""
            or "unsupported_schema" not in out
            or '"path":"schema"' not in out
        ):
            fail_and_exit(
                "tool-layer: simulate must reject schema 1 as unsupported_schema"
            )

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
            index += 1
        else:
            write_stderr("usage: self_test.py [--root <dir>] [--v2]")
            return 2
    root, kind = find_root(explicit_root)
    assert_script_purity()
    assert_builtin_spec_compat(root, kind)
    check_spec_sha(root, kind)
    run_v2_validation_if_present(root, kind)
    run_v2_simulation_if_present(root, kind)
    run_v2_examples_and_skill_assets(root, kind)
    assert_tool_layer_self_tests()
    write_stdout("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
