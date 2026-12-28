#!/usr/bin/env python3
# Self-test for the Rstar standard-ledger-v1/v2 conversion skill.
# Supports both repository root and packaged skill root layouts.
# Pure Python 3.8+ standard library. Zero network, zero third-party deps.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import ast
import base64
import csv
import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import struct
import sys
import tempfile
import warnings
import zipfile
import zlib

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)

import csv_xlsx_convert  # noqa: E402
import ledger_common  # noqa: E402
import validate_ledger_table  # noqa: E402
import build_photo_package  # noqa: E402
import export_photo_package  # noqa: E402
import validate_photo_package  # noqa: E402
import validate_account_init  # noqa: E402
import make_book_context  # noqa: E402
import safe_convert  # noqa: E402
import convert_legacy_common  # noqa: E402
import convert_rstar_legacy_csv  # noqa: E402
import convert_rstar_legacy_xlsx  # noqa: E402
import import_key  # noqa: E402
import materialize_examples  # noqa: E402
import inspect_source  # noqa: E402
import build_ledger_package  # noqa: E402
import validate_ledger_package  # noqa: E402

FORBIDDEN_IMPORTS = frozenset((
    "urllib",
    "http",
    "socket",
    "ssl",
    "ftplib",
    "smtplib",
    "subprocess",
    "requests",
    "httpx",
    "aiohttp",
    "openpyxl",
    "pandas",
    "xlrd",
    "xlwt",
    "xlsxwriter",
    "numpy",
))

MIN_VECTOR_COUNT = 25


class TestFailure(Exception):
    pass


def _assert(cond, msg):
    if not cond:
        raise TestFailure(msg)


def _detect_layout(root):
    repo_spec = os.path.join(root, "docs", "import", "standard-ledger-v1.md")
    skill_dir = os.path.join(root, "skills", "rstar-ledger-converter")
    if os.path.isfile(repo_spec) and os.path.isdir(skill_dir):
        return {
            "mode": "repo",
            "spec_md": repo_spec,
            "spec_sha": os.path.join(root, "docs", "import", "standard-ledger-v1.sha256"),
            "ref_md": os.path.join(skill_dir, "references", "standard-ledger-v1.md"),
            "ref_sha": os.path.join(skill_dir, "references", "standard-ledger-v1.sha256"),
            "v2_spec_md": os.path.join(root, "docs", "import", "standard-ledger-v2.md"),
            "v2_spec_sha": os.path.join(root, "docs", "import", "standard-ledger-v2.sha256"),
            "v2_ref_md": os.path.join(skill_dir, "references", "standard-ledger-v2.md"),
            "v2_ref_sha": os.path.join(skill_dir, "references", "standard-ledger-v2.sha256"),
            "photo_spec_md": os.path.join(root, "docs", "import", "photo-package-v1.md"),
            "photo_spec_sha": os.path.join(root, "docs", "import", "photo-package-v1.sha256"),
            "photo_ref_md": os.path.join(skill_dir, "references", "photo-package-v1.md"),
            "photo_ref_sha": os.path.join(skill_dir, "references", "photo-package-v1.sha256"),
            "photo_v2_spec_md": os.path.join(root, "docs", "import", "photo-package-v2.md"),
            "photo_v2_spec_sha": os.path.join(root, "docs", "import", "photo-package-v2.sha256"),
            "photo_v2_ref_md": os.path.join(skill_dir, "references", "photo-package-v2.md"),
            "photo_v2_ref_sha": os.path.join(skill_dir, "references", "photo-package-v2.sha256"),
            "ledger_package_spec_md": os.path.join(root, "docs", "import", "ledger-package-v1.md"),
            "ledger_package_spec_sha": os.path.join(root, "docs", "import", "ledger-package-v1.sha256"),
            "ledger_package_ref_md": os.path.join(skill_dir, "references", "ledger-package-v1.md"),
            "ledger_package_ref_sha": os.path.join(skill_dir, "references", "ledger-package-v1.sha256"),
            "skill_dir": skill_dir,
        }
    packed_spec = os.path.join(root, "references", "standard-ledger-v1.md")
    if os.path.isfile(packed_spec) and os.path.isdir(os.path.join(root, "scripts")):
        return {
            "mode": "packed",
            "spec_md": packed_spec,
            "spec_sha": os.path.join(root, "references", "standard-ledger-v1.sha256"),
            "ref_md": packed_spec,
            "ref_sha": os.path.join(root, "references", "standard-ledger-v1.sha256"),
            "v2_spec_md": os.path.join(root, "references", "standard-ledger-v2.md"),
            "v2_spec_sha": os.path.join(root, "references", "standard-ledger-v2.sha256"),
            "v2_ref_md": os.path.join(root, "references", "standard-ledger-v2.md"),
            "v2_ref_sha": os.path.join(root, "references", "standard-ledger-v2.sha256"),
            "photo_spec_md": os.path.join(root, "references", "photo-package-v1.md"),
            "photo_spec_sha": os.path.join(root, "references", "photo-package-v1.sha256"),
            "photo_ref_md": os.path.join(root, "references", "photo-package-v1.md"),
            "photo_ref_sha": os.path.join(root, "references", "photo-package-v1.sha256"),
            "photo_v2_spec_md": os.path.join(root, "references", "photo-package-v2.md"),
            "photo_v2_spec_sha": os.path.join(root, "references", "photo-package-v2.sha256"),
            "photo_v2_ref_md": os.path.join(root, "references", "photo-package-v2.md"),
            "photo_v2_ref_sha": os.path.join(root, "references", "photo-package-v2.sha256"),
            "ledger_package_spec_md": os.path.join(root, "references", "ledger-package-v1.md"),
            "ledger_package_spec_sha": os.path.join(root, "references", "ledger-package-v1.sha256"),
            "ledger_package_ref_md": os.path.join(root, "references", "ledger-package-v1.md"),
            "ledger_package_ref_sha": os.path.join(root, "references", "ledger-package-v1.sha256"),
            "skill_dir": root,
        }
    return None


def _run_cli(main_fn, args, stdin_text=None):
    old_out, old_err, old_in = sys.stdout, sys.stderr, sys.stdin
    buf_out, buf_err = io.StringIO(), io.StringIO()
    sys.stdout, sys.stderr = buf_out, buf_err
    if stdin_text is not None:
        sys.stdin = io.StringIO(stdin_text)
    try:
        rc = main_fn(args)
    finally:
        sys.stdout, sys.stderr, sys.stdin = old_out, old_err, old_in
    return rc, buf_out.getvalue(), buf_err.getvalue()


def _example_path(layout, rel):
    parts = rel.replace("\\", "/").split("/")
    if parts and parts[0] == "examples":
        return os.path.join(layout["examples_dir"], *parts[1:])
    return os.path.join(layout["skill_dir"], *parts)


def _sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def _write_json_file(path, obj):
    with open(path, "wb") as handle:
        handle.write((json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))


def _strict_context_fixture():
    return {
        "schema": "rstar-book-context.v1",
        "base_currency": "CNY",
        "currencies": [
            {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            {"code": "USD", "name": "美元", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            {"code": "JPY", "name": "日元", "decimals": 0, "enabled": True, "deleted": False, "decimals_unknown": False},
            {"code": "VND", "name": "越南盾", "decimals": 0, "enabled": True, "deleted": False, "decimals_unknown": False},
            {"code": "EUR", "name": "欧元", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            {"code": "KWD", "name": "科威特第纳尔", "decimals": 3, "enabled": False, "deleted": False, "decimals_unknown": False},
        ],
        "accounts": ["示例银行卡", "示例现金", "示例信用卡"],
        "members": ["示例联系人"],
        "groups": {
            "支出": {"餐饮": ["咖啡", "正餐"], "居住": ["房租"]},
            "收入": {"薪资": ["工资"], "其他收入": ["报销回款"]},
            "借贷": {"借出": []},
        },
    }


def _write_context(path, obj):
    _write_json_file(path, obj)


def _read_spec_sha_text(layout, sha_path, filename):
    if not os.path.exists(sha_path):
        _assert(
            layout["mode"] != "repo",
            "missing spec sha256 file: " + filename,
        )
        return ledger_common.builtin_spec_sha_text(filename), None
    with open(sha_path, "rb") as h:
        sha_bytes = h.read()
    _assert(b"\r" not in sha_bytes, "spec sha256 file must use LF line endings")
    try:
        sha_text = sha_bytes.decode("utf-8")
    except UnicodeDecodeError:
        _assert(False, "spec sha256 file is not UTF-8: " + filename)
    return sha_text, sha_bytes


def test_spec_checksum(layout):
    _assert(
        len(ledger_common.BUILTIN_SPEC_SHA256) == 5,
        "expected five built-in spec digests",
    )
    with open(layout["spec_md"], "rb") as h:
        md_bytes = h.read()
    _assert(b"\r" not in md_bytes, "spec markdown must use LF line endings")
    sha_text, sha_bytes = _read_spec_sha_text(
        layout, layout["spec_sha"], ledger_common.SPEC_FILENAME
    )
    digest = ledger_common.verify_spec_sha(md_bytes, sha_text)
    _assert(digest is not None, "spec markdown sha256 mismatch")
    _assert(
        digest == ledger_common.BUILTIN_SPEC_SHA256[ledger_common.SPEC_FILENAME],
        "spec markdown sha256 differs from built-in expectation",
    )

    # CRLF and modified-content negatives must be rejected.
    crlf_bytes = md_bytes.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_spec_sha(crlf_bytes, sha_text) is None,
        "verify_spec_sha must reject CRLF spec markdown",
    )
    _assert(
        ledger_common.verify_spec_sha(md_bytes + b"\n", sha_text) is None,
        "verify_spec_sha must reject modified spec markdown",
    )

    if layout["mode"] == "repo":
        with open(layout["ref_md"], "rb") as h:
            ref_md = h.read()
        with open(layout["ref_sha"], "rb") as h:
            ref_sha = h.read()
        _assert(ref_md == md_bytes, "references/standard-ledger-v1.md differs from docs/import")
        _assert(ref_sha == sha_bytes, "references/standard-ledger-v1.sha256 differs from docs/import")

    with open(layout["photo_spec_md"], "rb") as h:
        photo_md = h.read()
    _assert(b"\r" not in photo_md, "photo spec markdown must use LF line endings")
    photo_sha_text, photo_sha = _read_spec_sha_text(
        layout, layout["photo_spec_sha"], ledger_common.PHOTO_SPEC_FILENAME
    )
    photo_digest = ledger_common.verify_photo_spec_sha(photo_md, photo_sha_text)
    _assert(photo_digest is not None, "photo spec markdown sha256 mismatch")
    _assert(
        photo_digest == ledger_common.BUILTIN_SPEC_SHA256[ledger_common.PHOTO_SPEC_FILENAME],
        "photo spec markdown sha256 differs from built-in expectation",
    )
    photo_crlf = photo_md.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_photo_spec_sha(photo_crlf, photo_sha_text) is None,
        "verify_photo_spec_sha must reject CRLF spec markdown",
    )
    _assert(
        ledger_common.verify_photo_spec_sha(photo_md + b"\n", photo_sha_text) is None,
        "verify_photo_spec_sha must reject modified spec markdown",
    )
    if layout["mode"] == "repo":
        with open(layout["photo_ref_md"], "rb") as h:
            photo_ref_md = h.read()
        with open(layout["photo_ref_sha"], "rb") as h:
            photo_ref_sha = h.read()
        _assert(photo_ref_md == photo_md, "references/photo-package-v1.md differs from docs/import")
        _assert(photo_ref_sha == photo_sha, "references/photo-package-v1.sha256 differs from docs/import")

    with open(layout["photo_v2_spec_md"], "rb") as h:
        photo_v2_md = h.read()
    _assert(b"\r" not in photo_v2_md, "photo v2 spec markdown must use LF line endings")
    photo_v2_sha_text, photo_v2_sha = _read_spec_sha_text(
        layout, layout["photo_v2_spec_sha"], ledger_common.PHOTO_SPEC_V2_FILENAME
    )
    photo_v2_digest = ledger_common.verify_photo_v2_spec_sha(photo_v2_md, photo_v2_sha_text)
    _assert(photo_v2_digest is not None, "photo v2 spec markdown sha256 mismatch")
    _assert(
        photo_v2_digest == ledger_common.BUILTIN_SPEC_SHA256[ledger_common.PHOTO_SPEC_V2_FILENAME],
        "photo v2 spec markdown sha256 differs from built-in expectation",
    )
    photo_v2_crlf = photo_v2_md.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_photo_v2_spec_sha(photo_v2_crlf, photo_v2_sha_text) is None,
        "verify_photo_v2_spec_sha must reject CRLF spec markdown",
    )
    _assert(
        ledger_common.verify_photo_v2_spec_sha(photo_v2_md + b"\n", photo_v2_sha_text) is None,
        "verify_photo_v2_spec_sha must reject modified spec markdown",
    )
    if layout["mode"] == "repo":
        with open(layout["photo_v2_ref_md"], "rb") as h:
            photo_v2_ref_md = h.read()
        with open(layout["photo_v2_ref_sha"], "rb") as h:
            photo_v2_ref_sha = h.read()
        _assert(photo_v2_ref_md == photo_v2_md, "references/photo-package-v2.md differs from docs/import")
        _assert(photo_v2_ref_sha == photo_v2_sha, "references/photo-package-v2.sha256 differs from docs/import")

    with open(layout["v2_spec_md"], "rb") as h:
        v2_md = h.read()
    _assert(b"\r" not in v2_md, "v2 spec markdown must use LF line endings")
    v2_sha_text, v2_sha = _read_spec_sha_text(
        layout, layout["v2_spec_sha"], ledger_common.SPEC_V2_FILENAME
    )
    v2_digest = ledger_common.verify_v2_spec_sha(v2_md, v2_sha_text)
    _assert(v2_digest is not None, "v2 spec markdown sha256 mismatch")
    _assert(
        v2_digest == ledger_common.BUILTIN_SPEC_SHA256[ledger_common.SPEC_V2_FILENAME],
        "v2 spec markdown sha256 differs from built-in expectation",
    )
    v2_crlf = v2_md.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_v2_spec_sha(v2_crlf, v2_sha_text) is None,
        "verify_v2_spec_sha must reject CRLF spec markdown",
    )
    _assert(
        ledger_common.verify_v2_spec_sha(v2_md + b"\n", v2_sha_text) is None,
        "verify_v2_spec_sha must reject modified spec markdown",
    )
    if layout["mode"] == "repo":
        with open(layout["v2_ref_md"], "rb") as h:
            v2_ref_md = h.read()
        with open(layout["v2_ref_sha"], "rb") as h:
            v2_ref_sha = h.read()
        _assert(v2_ref_md == v2_md, "references/standard-ledger-v2.md differs from docs/import")
        _assert(v2_ref_sha == v2_sha, "references/standard-ledger-v2.sha256 differs from docs/import")

    with open(layout["ledger_package_spec_md"], "rb") as h:
        ledger_package_md = h.read()
    _assert(b"\r" not in ledger_package_md, "ledger package spec markdown must use LF line endings")
    ledger_package_sha_text, ledger_package_sha = _read_spec_sha_text(
        layout,
        layout["ledger_package_spec_sha"],
        ledger_common.LEDGER_PACKAGE_SPEC_FILENAME,
    )
    ledger_package_digest = ledger_common.verify_ledger_package_spec_sha(
        ledger_package_md,
        ledger_package_sha_text,
    )
    _assert(ledger_package_digest is not None, "ledger package spec markdown sha256 mismatch")
    _assert(
        ledger_package_digest
        == ledger_common.BUILTIN_SPEC_SHA256[ledger_common.LEDGER_PACKAGE_SPEC_FILENAME],
        "ledger package spec markdown sha256 differs from built-in expectation",
    )
    ledger_package_crlf = ledger_package_md.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_ledger_package_spec_sha(
            ledger_package_crlf,
            ledger_package_sha_text,
        )
        is None,
        "verify_ledger_package_spec_sha must reject CRLF spec markdown",
    )
    _assert(
        ledger_common.verify_ledger_package_spec_sha(
            ledger_package_md + b"\n",
            ledger_package_sha_text,
        )
        is None,
        "verify_ledger_package_spec_sha must reject modified spec markdown",
    )
    if layout["mode"] == "repo":
        with open(layout["ledger_package_ref_md"], "rb") as h:
            ledger_package_ref_md = h.read()
        with open(layout["ledger_package_ref_sha"], "rb") as h:
            ledger_package_ref_sha = h.read()
        _assert(
            ledger_package_ref_md == ledger_package_md,
            "references/ledger-package-v1.md differs from docs/import",
        )
        _assert(
            ledger_package_ref_sha == ledger_package_sha,
            "references/ledger-package-v1.sha256 differs from docs/import",
        )
    return digest, photo_digest, v2_digest, photo_v2_digest, ledger_package_digest


def test_skill_version_compat(layout):
    _assert(
        ledger_common.BUILTIN_SKILL_VERSION == "2.0.0",
        "built-in fallback skill version must match the current release",
    )
    _assert(
        ledger_common.read_skill_version() == "2.0.0",
        "read_skill_version must resolve 2.0.0 in repo and SkillHub layouts",
    )
    parse_version = ledger_common.parse_skill_frontmatter_version
    _assert(
        parse_version("---\r\nname: probe\r\nversion: \"2.0.0\"\r\n---\r\n") == "2.0.0",
        "frontmatter version parser must accept CRLF and double quotes",
    )
    _assert(
        parse_version("---\nversion: '2.0.0'\n---\n") == "2.0.0",
        "frontmatter version parser must accept single quotes",
    )
    _assert(parse_version("# no frontmatter\n") is None, "frontmatter parser must reject prose-only file")
    tmp = tempfile.mkdtemp(prefix="rstar-version-compat-selftest-")
    try:
        scripts_dir = os.path.join(tmp, "scripts")
        os.makedirs(scripts_dir)
        module_path = os.path.join(scripts_dir, "ledger_common.py")
        shutil.copyfile(
            os.path.join(layout["skill_dir"], "scripts", "ledger_common.py"),
            module_path,
        )
        spec = importlib.util.spec_from_file_location("rstar_ledger_version_probe", module_path)
        _assert(spec is not None and spec.loader is not None, "cannot load version probe module")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _assert(
            module.read_skill_version() == "2.0.0",
            "missing VERSION and SKILL.md must fall back to built-in 2.0.0",
        )
        with open(os.path.join(tmp, "SKILL.md"), "w", encoding="utf-8", newline="") as handle:
            handle.write("---\r\nname: probe\r\nversion: \"2.0.0\"\r\n---\r\n")
        _assert(
            module.read_skill_version() == "2.0.0",
            "missing VERSION must read SKILL.md frontmatter version",
        )
        with open(os.path.join(tmp, "SKILL.md"), "w", encoding="utf-8", newline="") as handle:
            handle.write("---\nname: probe\nversion: 2.3.4\n---\n")
        _assert(
            module.read_skill_version() == "2.3.4",
            "read_skill_version must prefer SKILL.md frontmatter over fallback",
        )
        with open(os.path.join(tmp, "VERSION"), "w", encoding="utf-8", newline="") as handle:
            handle.write("9.8.7\n")
        _assert(
            module.read_skill_version() == "9.8.7",
            "read_skill_version must prefer VERSION over SKILL.md",
        )
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_ast_purity(layout):
    scripts_dir = os.path.join(layout["skill_dir"], "scripts")
    checked = 0
    for name in sorted(os.listdir(scripts_dir)):
        if not name.endswith(".py"):
            continue
        path = os.path.join(scripts_dir, name)
        with open(path, "r", encoding="utf-8") as h:
            tree = ast.parse(h.read(), filename=name)
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    top = alias.name.split(".", 1)[0]
                    _assert(top not in FORBIDDEN_IMPORTS, "forbidden import in %s: %s" % (name, top))
            elif isinstance(node, ast.ImportFrom) and node.module:
                top = node.module.split(".", 1)[0]
                _assert(top not in FORBIDDEN_IMPORTS, "forbidden import in %s: %s" % (name, top))
            elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                _assert(node.func.id != "float", "forbidden float() call in %s" % name)
                _assert(node.func.id != "__import__", "forbidden __import__() call in %s" % name)
            elif isinstance(node, ast.Div):
                _assert(False, "forbidden true division '/' operator in %s" % name)
        checked += 1
    _assert(checked >= 9, "expected at least 9 python scripts")
    return checked


def test_materialize_examples_unit(layout):
    source_script = os.path.join(
        layout["skill_dir"], "scripts", "materialize_examples.py"
    )
    tmp = tempfile.mkdtemp(prefix="rstar-materialize-selftest-")
    try:
        scripts_dir = os.path.join(tmp, "scripts")
        source_examples = os.path.join(tmp, "examples")
        os.makedirs(scripts_dir)
        os.makedirs(source_examples)
        shutil.copyfile(
            source_script, os.path.join(scripts_dir, "materialize_examples.py")
        )
        text_rel = "probe.txt"
        text_bytes = b"synthetic materializer probe\n"
        with open(os.path.join(source_examples, text_rel), "wb") as handle:
            handle.write(text_bytes)
        spec = importlib.util.spec_from_file_location(
            "rstar_materialize_selftest",
            os.path.join(scripts_dir, "materialize_examples.py"),
        )
        _assert(spec is not None and spec.loader is not None, "cannot load materializer unit fixture")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _assert(
            len(module.BINARY_EXAMPLES) == 9,
            "materializer must expose exactly 9 binary fixtures",
        )

        same_first = module.materialize(source_examples)
        _assert(
            same_first["same_dir"] is True and same_first["text_copied"] == 0,
            "same-dir materialization must treat text examples as a no-op",
        )
        _assert(
            same_first["written"] == 9 and same_first["skipped"] == 0,
            "same-dir materialization must write all 9 binaries on first run",
        )
        same_second = module.materialize(source_examples)
        _assert(
            same_second["same_dir"] is True
            and same_second["written"] == 0
            and same_second["skipped"] == 9,
            "same-dir materialization must be idempotent on second run",
        )
        with open(os.path.join(source_examples, text_rel), "rb") as handle:
            _assert(handle.read() == text_bytes, "same-dir materialization changed text example")
        _assert(
            not os.path.exists(os.path.join(source_examples, "examples")),
            "same-dir materialization must not create examples/examples",
        )
        for rel, (expected_sha, expected_size, _encoded) in sorted(
            module.BINARY_EXAMPLES.items()
        ):
            path = os.path.join(source_examples, *rel.split("/"))
            with open(path, "rb") as handle:
                data = handle.read()
            _assert(len(data) == expected_size, "materialized binary size mismatch: " + rel)
            _assert(
                _sha256_bytes(data) == expected_sha,
                "materialized binary sha256 mismatch: " + rel,
            )

        other_examples = os.path.join(tmp, "other-examples")
        other_first = module.materialize(other_examples)
        _assert(
            other_first["same_dir"] is False
            and other_first["text_copied"] == 1
            and other_first["written"] == 10
            and other_first["skipped"] == 0,
            "different-dir materialization must copy text and write 9 binaries",
        )
        with open(os.path.join(other_examples, text_rel), "rb") as handle:
            _assert(handle.read() == text_bytes, "different-dir text example copy mismatch")
        _assert(
            not os.path.exists(os.path.join(other_examples, "examples")),
            "--out is the examples root and must not create examples/examples",
        )
        other_second = module.materialize(other_examples)
        _assert(
            other_second["written"] == 0 and other_second["skipped"] == 10,
            "different-dir materialization must be idempotent",
        )

        with open(os.path.join(other_examples, text_rel), "wb") as handle:
            handle.write(b"different text\n")
        try:
            module.materialize(other_examples)
        except module.MaterializeError:
            pass
        else:
            _assert(False, "materializer must reject conflicting existing text bytes")
        with open(os.path.join(other_examples, text_rel), "wb") as handle:
            handle.write(text_bytes)

        binary_rel = sorted(module.BINARY_EXAMPLES)[0]
        binary_path = os.path.join(other_examples, *binary_rel.split("/"))
        with open(binary_path, "wb") as handle:
            handle.write(b"different binary\n")
        try:
            module.materialize(other_examples)
        except module.MaterializeError:
            pass
        else:
            _assert(False, "materializer must reject conflicting existing binary bytes")
        parsed, error = module.parse_args(["--out", "examples"])
        _assert(parsed == "examples" and error is None, "materializer --out parsing failed")
        _parsed_missing, missing_error = module.parse_args([])
        _assert(missing_error is not None, "materializer must require --out")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 1


def test_templates_and_examples(layout):
    skill_dir = layout["skill_dir"]
    ctx_path = os.path.join(layout["examples_dir"], "sample-ledger-context.json")
    template_ctx = os.path.join(skill_dir, "templates", "book-context.v1.json")
    _assert(os.path.isfile(ctx_path), "missing examples/sample-ledger-context.json")
    _assert(os.path.isfile(template_ctx), "missing templates/book-context.v1.json")
    sample_obj = json.load(open(ctx_path, "r", encoding="utf-8"))
    _assert(sample_obj.get("schema") == "rstar-book-context.v1", "sample context schema missing or wrong")
    codes = [item.get("code") for item in sample_obj.get("currencies", []) if isinstance(item, dict)]
    _assert("KWD" in codes, "sample context must keep the KWD currency entry")
    ledger_common.load_strict_context(ctx_path)
    ledger_common.load_strict_context(template_ctx)

    count = 0
    expected_rows = {
        os.path.join("templates", "standard-ledger-template.csv"): (6, "csv"),
        os.path.join("examples", "sample-ledger.csv"): (9, "csv"),
        os.path.join("examples", "sample-ledger.xlsx"): (9, "xlsx"),
        os.path.join("examples", "sample-ledger-v2.csv"): (7, "csv"),
        os.path.join("examples", "sample-ledger-v2.xlsx"): (7, "xlsx"),
    }
    for rel in (
        os.path.join("templates", "standard-ledger-template.csv"),
        os.path.join("examples", "sample-ledger.csv"),
        os.path.join("examples", "sample-ledger.xlsx"),
        os.path.join("examples", "sample-ledger-v2.csv"),
        os.path.join("examples", "sample-ledger-v2.xlsx"),
    ):
        full = _example_path(layout, rel)
        _assert(os.path.isfile(full), "missing file: " + rel)
        args = [full, "--ledger-context", ctx_path, "--json"]
        rc, out, err = _run_cli(validate_ledger_table.main, args)
        _assert(rc == 0, "validation failed for %s: %s %s" % (rel, out, err))
        rows_count, fmt = expected_rows[rel]
        expected = (
            '{"ok":true,"mode":"strict_context","deliverable":true,"format":"%s","rows":%d,'
            '"total_errors":0,"truncated":false,"errors":[]}\n' % (fmt, rows_count)
        )
        _assert(out == expected, "unexpected strict JSON output for %s: %r" % (rel, out))
        payload = json.loads(out)
        _assert(payload["ok"] is True and payload["mode"] == "strict_context", "expected strict success for " + rel)
        count += 1

    # Assert sample CSV and sample XLSX contain identical headers and rows.
    for csv_rel, xlsx_rel in (
        (("examples", "sample-ledger.csv"), ("examples", "sample-ledger.xlsx")),
        (("examples", "sample-ledger-v2.csv"), ("examples", "sample-ledger-v2.xlsx")),
    ):
        csv_path = _example_path(layout, "/".join(csv_rel))
        xlsx_path = _example_path(layout, "/".join(xlsx_rel))
        _cfmt, chdr, crows, _cleg = ledger_common.read_tabular_file(csv_path)
        _xfmt, xhdr, xrows, _xleg = ledger_common.read_tabular_file(xlsx_path)
        _assert(chdr == xhdr, "sample CSV and XLSX headers differ")
        _assert(
            [cells for _rn, cells in crows] == [cells for _rn, cells in xrows],
            "sample CSV and XLSX row contents differ",
        )
    return count


def test_vectors(layout):
    vec_path = os.path.join(layout["skill_dir"], "test-vectors", "validation-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/validation-cases.json")
    with open(vec_path, "r", encoding="utf-8") as h:
        data = json.load(h)
    cases = data.get("cases", [])
    _assert(len(cases) >= MIN_VECTOR_COUNT, "expected >= %d vectors, got %d" % (MIN_VECTOR_COUNT, len(cases)))

    seen_ids = set()
    for case in cases:
        cid = case["id"]
        _assert(cid not in seen_ids, "duplicate vector id: " + cid)
        seen_ids.add(cid)

        header = tuple(case["header"])
        rows = [(idx + 2, list(r)) for idx, r in enumerate(case["rows"])]
        ctx = ledger_common.normalize_ledger_context(
            case.get("context"),
            case.get("book_base"),
            case.get("book_decimals"),
        )
        res = ledger_common.validate_table(header, rows, ctx)
        expect_ok = bool(case["expect_ok"])
        _assert(
            res["ok"] == expect_ok,
            "vector %s: expected ok=%s, got ok=%s errors=%s" % (cid, expect_ok, res["ok"], res["errors"]),
        )
        expected_codes = case.get("expect_codes", [])
        expected_errors = case.get("expect_errors")
        if expected_errors is not None:
            actual_tuples = sorted((e["code"], e["row"], e["column"]) for e in res["errors"])
            expect_tuples = sorted((e["code"], e["row"], e["column"]) for e in expected_errors)
            _assert(
                actual_tuples == expect_tuples,
                "vector %s: expected errors %s, got %s" % (cid, expect_tuples, actual_tuples),
            )
        elif expected_codes:
            actual_codes = sorted(e["code"] for e in res["errors"])
            _assert(
                actual_codes == sorted(expected_codes),
                "vector %s: expected exact codes %s, got %s" % (cid, sorted(expected_codes), actual_codes),
            )
    return len(cases)


def test_v2_vectors(layout):
    vec_path = os.path.join(layout["skill_dir"], "test-vectors", "v2-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/v2-cases.json")
    with open(vec_path, "r", encoding="utf-8") as h:
        data = json.load(h)
    cases = data.get("cases", [])
    normalization_cases = data.get("normalization_cases", [])
    _assert(len(cases) >= 45, "expected >= 45 v2 vectors, got %d" % len(cases))
    _assert(len(normalization_cases) >= 4, "expected v2 normalization cases")
    ctx = ledger_common.normalize_ledger_context(None)
    seen = set()
    for case in cases:
        cid = case["id"]
        _assert(cid not in seen, "duplicate v2 vector id: " + cid)
        seen.add(cid)
        rows = [(idx + 3, list(r)) for idx, r in enumerate(case["rows"])]
        res = ledger_common.validate_table(
            ledger_common.STANDARD_HEADERS_V2, rows, ctx
        )
        expect_ok = bool(case["expect_ok"])
        _assert(
            res["ok"] == expect_ok,
            "v2 vector %s: expected ok=%s, got ok=%s errors=%s"
            % (cid, expect_ok, res["ok"], res["errors"]),
        )
        if case.get("expect_codes") is not None:
            actual_codes = sorted(e["code"] for e in res["errors"])
            _assert(
                actual_codes == sorted(case["expect_codes"]),
                "v2 vector %s: expected codes %s, got %s"
                % (cid, sorted(case["expect_codes"]), actual_codes),
            )
        for idx, expected_fields in enumerate(case.get("normalize", [])):
            if expected_fields is None:
                continue
            parsed = ledger_common.normalize_v2_row(
                rows[idx][1], base_decimals=ctx["base_decimals"]
            )
            for key, expected_value in expected_fields.items():
                _assert(
                    parsed.get(key) == expected_value,
                    "v2 vector %s normalize[%d].%s expected %r got %r"
                    % (cid, idx, key, expected_value, parsed.get(key)),
                )

    for case in normalization_cases:
        cid = case["id"]
        detail_type = case["detail_type"]
        bx_token = case["bx_state_token"]
        ir_token = case["is_reimburse_token"]
        if detail_type == 2:
            cells = [
                "转账", "2026-08-18 08:30:00", "", "", "100.00", "示例银行卡",
                "示例现金", bx_token, "", "", "", "", "合成残余转账", "", "", "", "", "",
            ]
        elif detail_type == 3:
            cells = [
                "借贷", "2026-08-19 14:20:00", "借出", "", "100.00", "示例现金",
                "", bx_token, "", "", "", "示例联系人", "合成残余借贷", "", "", "", "", "",
            ]
        else:
            cells = [
                "支出", "2026-08-15 10:30:00", "餐饮", "咖啡", "100.00", "示例银行卡",
                "", bx_token, "", "", "", "", "合成报销", "CNY", "", "", "", "",
            ]
        cells += ["普通", ledger_common.make_h2_row_key("b" * 64, 1), "", "", "", "", "", "", "", "", ir_token]
        parsed = ledger_common.normalize_v2_row(cells, base_decimals=2)
        _assert(parsed["bx_state"] == case["expect_bx_state"], "residual bx_state parse: " + cid)
        _assert(
            parsed["bx_state_normalized"] == case["expect_bx_state_normalized"],
            "residual bx_state normalization: " + cid,
        )
        _assert(
            parsed["exported_bx_state"] == case["expect_exported_bx_state"],
            "residual exported_bx_state: " + cid,
        )
        _assert(parsed["is_reimburse"] == case["expect_is_reimburse"], "residual is_reimburse: " + cid)
        _assert(
            parsed["is_reimburse_triggered"] == case["expect_triggered"],
            "residual trigger semantics: " + cid,
        )
        _assert(
            ledger_common.v2_is_reimburse_triggered(
                detail_type,
                case["expect_bx_state"],
                case["expect_is_reimburse"],
            )
            == case["expect_triggered"],
            "v2_is_reimburse_triggered helper: " + cid,
        )
    return len(cases) + len(normalization_cases)


def test_v2_security_and_cli(layout):
    checks = 0
    skill_dir = layout["skill_dir"]
    ctx_path = os.path.join(layout["examples_dir"], "sample-ledger-context.json")
    v2_csv = os.path.join(layout["examples_dir"], "sample-ledger-v2.csv")
    v1_csv = os.path.join(layout["examples_dir"], "sample-ledger.csv")
    tmp = tempfile.mkdtemp(prefix="rstar-v2-selftest-")
    try:
        unknown_csv = os.path.join(tmp, "unknown-v3.csv")
        with open(unknown_csv, "wb") as h:
            h.write(b"#rstar-standard-ledger-v3\n" + ",".join(ledger_common.STANDARD_HEADERS).encode("utf-8") + b"\n")
        try:
            ledger_common.read_csv_bytes(open(unknown_csv, "rb").read())
            _assert(False, "unknown version CSV marker was not rejected")
        except ledger_common.LedgerIOError as exc:
            _assert(exc.code == "standard_ledger_version_unsupported", "unknown version CSV code mismatch")
        checks += 1

        unknown_xlsx = ledger_common.write_xlsx_bytes(
            ledger_common.STANDARD_HEADERS,
            [],
            leading_rows=(("#rstar-standard-ledger-v3",),),
        )
        try:
            ledger_common.read_xlsx_bytes(unknown_xlsx)
            _assert(False, "unknown version XLSX marker was not rejected")
        except ledger_common.LedgerIOError as exc:
            _assert(exc.code == "standard_ledger_version_unsupported", "unknown version XLSX code mismatch")
        checks += 1

        marker_wrong_header = os.path.join(tmp, "marker-wrong-header.csv")
        with open(marker_wrong_header, "wb") as h:
            h.write(("#rstar-standard-ledger-v2\n" + ",".join(ledger_common.STANDARD_HEADERS) + "\n").encode("utf-8"))
        try:
            ledger_common.read_tabular_file(marker_wrong_header)
            _assert(False, "v2 marker with 18-column header was not rejected")
        except ledger_common.LedgerIOError as exc:
            _assert(exc.code == "invalid_header", "v2 marker wrong header code mismatch")
        checks += 1

        header_no_marker = os.path.join(tmp, "header-no-marker.csv")
        with open(header_no_marker, "wb") as h:
            h.write((",".join(ledger_common.STANDARD_HEADERS_V2) + "\n").encode("utf-8"))
        try:
            ledger_common.read_tabular_file(header_no_marker)
            _assert(False, "29-column header without v2 marker was not rejected")
        except ledger_common.LedgerIOError as exc:
            _assert(exc.code == "invalid_header", "29-column header without marker code mismatch")
        checks += 1

        _assert(
            not ledger_common.is_valid_h1_import_key("h1:" + "a" * 64 + "\n"),
            "h1 key regex must reject trailing newline",
        )
        _assert(
            ledger_common.V2_ROW_KEY_RE.match("h2:" + "a" * 64 + "\n") is None,
            "row key regex must reject trailing newline",
        )
        _assert(
            ledger_common.V2_COMBO_KEY_RE.match("c2:" + "a" * 64 + "\n") is None,
            "combo key regex must reject trailing newline",
        )
        _assert(
            not ledger_common._valid_v2_full_datetime("2026-08-15 10:30:00\n"),
            "v2 datetime regex must reject trailing newline",
        )
        try:
            ledger_common.make_h2_row_key("a" * 64 + "\n", 1)
            _assert(False, "row key helper accepted trailing newline source hash")
        except ValueError:
            pass
        checks += 1

        v2_marker_xlsx = ledger_common.write_xlsx_bytes(
            ledger_common.STANDARD_HEADERS_V2,
            [],
            leading_rows=((ledger_common.STANDARD_LEDGER_V2_MARKER,),),
        )
        patched_xlsx = io.BytesIO()
        with zipfile.ZipFile(io.BytesIO(v2_marker_xlsx), "r") as zin, zipfile.ZipFile(patched_xlsx, "w") as zout:
            for info in zin.infolist():
                raw = zin.read(info.filename)
                if info.filename == "xl/worksheets/sheet1.xml":
                    raw = raw.replace(b"</row>", b'<c r="B1"/></row>', 1)
                zout.writestr(info, raw)
        _sheet, marker_version, marker_header, _marker_rows, marker_legacy = ledger_common.read_xlsx_bytes_ex(patched_xlsx.getvalue())
        _assert(
            marker_version == "v2" and marker_header == ledger_common.STANDARD_HEADERS_V2 and not marker_legacy,
            "XLSX v2 marker with trailing empty cell was misclassified",
        )
        checks += 1

        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [unknown_csv, "--ledger-context", ctx_path, "--json"],
        )
        payload = json.loads(out)
        _assert(rc == 1 and payload["errors"][0]["code"] == "standard_ledger_version_unsupported", "unknown version CLI rejection mismatch")
        checks += 1

        expected_v2 = '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}\n'
        rc, out, err = _run_cli(
            validate_ledger_table.main, [v2_csv, "--ledger-context", ctx_path, "--json"]
        )
        _assert(rc == 0 and out == expected_v2, "v2 sample CSV strict CLI output mismatch: %r %r" % (out, err))
        checks += 1

        rc, out, err = _run_cli(validate_ledger_table.main, [v2_csv, "--json"])
        _assert(
            rc == 2
            and out
            == '{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}\n',
            "v2 missing context rejection mismatch",
        )
        checks += 1

        round_xlsx = os.path.join(tmp, "v2-round.xlsx")
        round_csv = os.path.join(tmp, "v2-round.csv")
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", v2_csv, "--out", round_xlsx])
        _assert(rc == 0, "v2 csv->xlsx conversion failed: %s %s" % (out, err))
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", round_xlsx, "--out", round_csv, "--no-bom"])
        _assert(rc == 0, "v2 xlsx->csv conversion failed: %s %s" % (out, err))
        with open(round_csv, "rb") as h:
            round_bytes = h.read()
        _assert(round_bytes.startswith(("#rstar-standard-ledger-v2\n").encode("utf-8")), "v2 roundtrip lost marker row")
        _fmt, version, hdr, rows, legacy = ledger_common.read_tabular_file_ex(round_csv)
        _assert(version == "v2" and hdr == ledger_common.STANDARD_HEADERS_V2 and not legacy, "v2 roundtrip header mismatch")
        _orig_version, _orig_hdr, orig_rows = ledger_common.read_csv_bytes_ex(open(v2_csv, "rb").read())
        _assert(
            [cells for _rn, cells in rows] == [cells for _rn, cells in orig_rows],
            "v2 CSV/XLSX roundtrip changed rows or import keys",
        )
        rc, out, err = _run_cli(
            validate_ledger_table.main, [round_xlsx, "--ledger-context", ctx_path, "--json"]
        )
        _assert(rc == 0 and '"rows":7' in out and '"total_errors":0' in out, "v2 roundtrip validation failed")
        checks += 1

        v1_xlsx = os.path.join(tmp, "v1-round.xlsx")
        v1_csv_out = os.path.join(tmp, "v1-round.csv")
        rc, _out, _err = _run_cli(csv_xlsx_convert.main, ["--in", v1_csv, "--out", v1_xlsx])
        _assert(rc == 0, "v1 csv->xlsx conversion failed")
        rc, _out, _err = _run_cli(csv_xlsx_convert.main, ["--in", v1_xlsx, "--out", v1_csv_out, "--no-bom"])
        _assert(rc == 0, "v1 xlsx->csv conversion failed")
        v1_round_bytes = open(v1_csv_out, "rb").read()
        v1_hdr, _v1_rows = ledger_common.read_csv_bytes(v1_round_bytes)
        _assert(v1_hdr == ledger_common.STANDARD_HEADERS, "v1 conversion header changed")
        _assert(b"h1:" not in v1_round_bytes and "行角色".encode("utf-8") not in v1_round_bytes, "v1 output must not contain h1 or v2 columns")
        checks += 1

        normalized = ledger_common.normalize_order_id('  "Ab-001"  ')
        _assert(normalized == "Ab-001", "order id normalization changed case or quotes")
        _assert(ledger_common.normalize_order_id('  ""  ') is None, "empty normalized order id must not fabricate a key")
        _assert(len(ledger_common.V2_IMPORT_KEY_SOURCES) >= 12, "fixed source_kind enum incomplete")
        expected_key = "h1:" + hashlib.sha256(("wechat\x00Ab-001").encode("utf-8")).hexdigest()
        _assert(ledger_common.make_h1_import_key("wechat", '  "Ab-001"  ') == expected_key, "h1 algorithm mismatch")
        rc, out, err = _run_cli(
            import_key.main, ["make", "--source-kind", "wechat", "--order-id", '  "Ab-001"  ', "--json"]
        )
        payload = json.loads(out)
        _assert(rc == 0 and payload["key"] == expected_key and "Ab-001" not in out, "import_key make CLI mismatch")
        rc, out, err = _run_cli(import_key.main, ["make", "--source-kind", "wechat", "--order-id", "   ", "--json"])
        _assert(rc == 0 and json.loads(out)["key"] is None, "empty order id must yield null key")
        rc, _out, _err = _run_cli(import_key.main, ["make", "--source-kind", "UPPER", "--order-id", "x", "--json"])
        _assert(rc == 2, "invalid source_kind must be rejected")
        rc, out, _err = _run_cli(import_key.main, ["validate", "--value", expected_key, "--json"])
        _assert(rc == 0 and json.loads(out)["valid"] is True, "import_key validate valid failed")
        rc, out, _err = _run_cli(import_key.main, ["validate", "--value", "app_key:SYNTH", "--json"])
        _assert(rc == 1 and json.loads(out)["valid"] is False, "import_key validate plaintext failed")
        checks += 1

        rc, out, err = _run_cli(import_key.main, ["report", "--ledger", v2_csv])
        _assert(rc == 0 and json.loads(out)["issues"] == [], "import_key report clean file mismatch")
        dup_csv = os.path.join(tmp, "v2-dup-import-key.csv")
        _ver, _hdr, orig = ledger_common.read_csv_bytes_ex(open(v2_csv, "rb").read())
        dup_rows = [orig[0][1], list(orig[1][1])]
        dup_rows[1][27] = dup_rows[0][27]
        with open(dup_csv, "wb") as h:
            h.write(
                ledger_common.write_csv_bytes(
                    ledger_common.STANDARD_HEADERS_V2,
                    dup_rows,
                    include_bom=False,
                    leading_rows=((ledger_common.STANDARD_LEDGER_V2_MARKER,),),
                )
            )
        rc, out, err = _run_cli(import_key.main, ["report", "--ledger", dup_csv])
        dup_payload = json.loads(out)
        _assert(rc == 1 and dup_payload["ok"] is False and dup_payload["duplicate_import_key_groups"] == 1, "import_key report duplicate mismatch")
        _assert(
            any(item["code"] == "v2_import_key_duplicate" for item in dup_payload["issues"]),
            "import_key report missing v2_import_key_duplicate",
        )
        _assert(dup_rows[0][27] not in out and "SYNTH-ORDER-1" not in out, "import_key report leaked key or order id")
        checks += 1

        h2_expected = "h2:" + hashlib.sha256(
            ("rstar-ledger-v2-skill-row\x00" + "a" * 64 + ":7").encode("utf-8")
        ).hexdigest()
        _assert(ledger_common.make_h2_row_key("a" * 64, 7) == h2_expected, "h2 deterministic key mismatch")
        c2_key = ledger_common.make_c2_combo_key("synthetic-combo")
        _assert(c2_key.startswith("c2:") and len(c2_key) == 67, "c2 combo key shape mismatch")
        checks += 1

        ledger_fmt, v2_row_count, v2_ordinary = build_photo_package._load_standard_ledger(
            v2_csv, ledger_common.normalize_ledger_context(_strict_context_fixture())
        )
        _assert(
            ledger_fmt == "csv" and v2_row_count == 7 and v2_ordinary == {1, 2, 3, 6, 7},
            "photo build v2 ledger acceptance or ordinary row derivation mismatch",
        )
        checks += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return checks


def _make_xlsx_with_entries(entries):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, body in entries:
            zf.writestr(name, body)
    return buf.getvalue()


def test_xlsx_security_and_legacy():
    minimal_rels = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        b'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        b'</Relationships>'
    )
    minimal_wb = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        b'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        b'<sheets><sheet name="\xe8\xb4\xa6\xe5\x8d\x95" sheetId="1" r:id="rId1"/></sheets>'
        b'</workbook>'
    )

    # 1) External DTD / ENTITY rejected.
    dtd_xml = b'<!DOCTYPE foo [<!ENTITY xxe "boom">]><worksheet/>'
    dtd_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/worksheets/sheet1.xml", dtd_xml),
    ])
    try:
        ledger_common.read_xlsx_bytes(dtd_xlsx)
        raise TestFailure("expected xml_dtd_forbidden")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "xml_dtd_forbidden", "expected xml_dtd_forbidden, got " + exc.code)

    # 2) Unsafe zip path rejected.
    traversal_xlsx = _make_xlsx_with_entries([
        ("../evil.xml", b"<x/>"),
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
    ])
    try:
        ledger_common.read_xlsx_bytes(traversal_xlsx)
        raise TestFailure("expected unsafe_zip_path")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "unsafe_zip_path", "expected unsafe_zip_path, got " + exc.code)

    # 3) Oversized XML entry (>16 MiB) rejected.
    big_xml = b"<worksheet>" + (b" " * (ledger_common.MAX_XML_BYTES + 16)) + b"</worksheet>"
    big_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/worksheets/sheet1.xml", big_xml),
    ])
    try:
        ledger_common.read_xlsx_bytes(big_xlsx)
        raise TestFailure("expected xml_entry_too_large")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "xml_entry_too_large", "expected xml_entry_too_large, got " + exc.code)

    # 4) Legacy 6-sheet XLSX detected.
    legacy_wb = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        b'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        b'<sheets>'
        b'<sheet name="\xe6\x94\xaf\xe5\x87\xba" sheetId="1" r:id="rId1"/>'
        b'<sheet name="\xe6\x94\xb6\xe5\x85\xa5" sheetId="2" r:id="rId2"/>'
        b'<sheet name="\xe8\xbd\xac\xe8\xb4\xa6" sheetId="3" r:id="rId3"/>'
        b'<sheet name="\xe5\x80\x9f\xe8\xb4\xb7" sheetId="4" r:id="rId4"/>'
        b'<sheet name="\xe5\xba\x94\xe4\xbb\x98" sheetId="5" r:id="rId5"/>'
        b'<sheet name="\xe5\xba\x94\xe6\x94\xb6" sheetId="6" r:id="rId6"/>'
        b'</sheets></workbook>'
    )
    legacy_rels = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        + b"".join(
            ('<Relationship Id="rId%d" Type="x" Target="worksheets/sheet%d.xml"/>' % (i, i)).encode("utf-8")
            for i in range(1, 7)
        )
        + b"</Relationships>"
    )
    legacy_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", legacy_wb),
        ("xl/_rels/workbook.xml.rels", legacy_rels),
    ])
    _name, _hdr, _rows, legacy_flag = ledger_common.read_xlsx_bytes(legacy_xlsx)
    _assert(legacy_flag is True, "expected legacy 6-sheet XLSX flag")

    # 5) >50,000 rows rejected in CSV reader.
    hdr_line = ",".join(ledger_common.STANDARD_HEADERS) + "\n"
    row_line = "支出,2026-01-01 00:00:00,餐饮,,1.00,示例现金,,,,,,,,CNY,,,,\n"
    too_many = (hdr_line + (row_line * (ledger_common.MAX_DATA_ROWS + 1))).encode("utf-8")
    try:
        ledger_common.read_csv_bytes(too_many)
        raise TestFailure("expected too_many_rows")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "too_many_rows", "expected too_many_rows, got " + exc.code)

    # 6) sharedStrings.xml support.
    ss_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        + "".join("<si><t>%s</t></si>" % h for h in ledger_common.STANDARD_HEADERS)
        + "<si><t>支出</t></si>"
        + "<si><t>2026-08-15 10:30:00</t></si>"
        + "<si><t>餐饮</t></si>"
        + "<si><t>示例银行卡</t></si>"
        + "<si><t>CNY</t></si>"
        + "</sst>"
    ).encode("utf-8")
    hdr_cells = "".join(
        '<c r="%s1" t="s"><v>%d</v></c>' % (ledger_common._col_letters(i), i)
        for i in range(18)
    )
    data_cells = (
        '<c r="A2" t="s"><v>18</v></c>'
        '<c r="B2" t="s"><v>19</v></c>'
        '<c r="C2" t="s"><v>20</v></c>'
        '<c r="E2"><v>12.50</v></c>'
        '<c r="F2" t="s"><v>21</v></c>'
        '<c r="N2" t="s"><v>22</v></c>'
    )
    sheet_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
        '<row r="1">' + hdr_cells + '</row>'
        '<row r="2">' + data_cells + '</row>'
        '</sheetData></worksheet>'
    ).encode("utf-8")
    ss_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/sharedStrings.xml", ss_xml),
        ("xl/worksheets/sheet1.xml", sheet_xml),
    ])
    sname, shdr, srows, slegacy = ledger_common.read_xlsx_bytes(ss_xlsx)
    _assert(sname == "账单" and not slegacy and shdr == ledger_common.STANDARD_HEADERS, "sharedStrings header failed")
    res = ledger_common.validate_table(shdr, srows, ledger_common.normalize_ledger_context(None))
    _assert(res["ok"] is True, "sharedStrings row validation failed: %s" % (res["errors"],))

    return 6


def test_roundtrip_and_desensitization():
    tmp = tempfile.mkdtemp(prefix="rstar-ledger-selftest-")
    try:
        rows = [
            ["支出", "2026-08-15 10:30:00", "餐饮", "咖啡", "71.23", "示例银行卡", "", "", "", "", "", "", '含逗号,引号"与换行\n第二行\r\n第三行', "USD", "", "", "10.00", "7123"],
            ["应付款", "2026-08-16 09:00:00", "居住", "房租", "3000.00", "示例银行卡", "", "", "", "", "未付", "", "合成房租备注", "CNY", "", "", "", ""],
            ["收入", "2026-08-17 12:00:00", "工作", "报销款", "200.00", "示例现金", "", "已报销", "", "", "", "", "历史收入报销", "CNY", "", "", "", ""],
        ]
        src_csv = os.path.join(tmp, "src.csv")
        mid_xlsx = os.path.join(tmp, "mid.xlsx")
        dst_csv = os.path.join(tmp, "dst.csv")
        with open(src_csv, "wb") as h:
            h.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, rows, include_bom=True))

        # CSV -> XLSX
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", src_csv, "--out", mid_xlsx])
        _assert(rc == 0, "csv->xlsx failed: %s %s" % (out, err))

        # Verify sheet name is '账单' and validates cleanly.
        sname, xhdr, xrows, legacy = ledger_common.read_xlsx_bytes(open(mid_xlsx, "rb").read())
        _assert(sname == "账单" and not legacy and xhdr == ledger_common.STANDARD_HEADERS, "xlsx sheet/header mismatch")
        _assert([r for _rn, r in xrows] == rows, "csv->xlsx cells mismatch")

        # XLSX -> CSV
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", mid_xlsx, "--out", dst_csv])
        _assert(rc == 0, "xlsx->csv failed: %s %s" % (out, err))

        _fmt, chdr, crows, _leg = ledger_common.read_tabular_file(dst_csv)
        _assert(chdr == ledger_common.STANDARD_HEADERS, "xlsx->csv header mismatch")
        _assert([r for _rn, r in crows] == rows, "xlsx->csv cells mismatch")

        # Refuse overwriting input.
        rc, _out, _err = _run_cli(csv_xlsx_convert.main, ["--in", src_csv, "--out", src_csv])
        _assert(rc == 2, "overwrite input should return exit code 2")

        # Desensitization checks: bad row with sentinel values and sentinel path.
        secret_dir = os.path.join(tmp, "SECRET_DIR_MARKER")
        os.makedirs(secret_dir)
        bad_csv = os.path.join(secret_dir, "bad.csv")
        sentinel_note = "SECRET_NOTE_987654"
        sentinel_amt = "999988.77"
        sentinel_acct = "SECRET_BANK_XYZ"
        sentinel_group = "SECRET_GROUP_ABC"
        bad_rows = [
            ["支出", "2026-02-30 10:00:00", sentinel_group, "", "-" + sentinel_amt, sentinel_acct, "", "非法报销", "否", "否", "未付", "张三", sentinel_note, "KWD", "bad", "bad", "1.00", "999"],
        ]
        with open(bad_csv, "wb") as h:
            h.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, bad_rows, include_bom=True))

        ctx_file = os.path.join(secret_dir, "ctx.json")
        _write_context(ctx_file, {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [
                {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            ],
            "accounts": ["正常账户"],
            "groups": {"支出": {"正常大类": []}},
        })

        for extra in ([], ["--json"]):
            rc, out, err = _run_cli(validate_ledger_table.main, [bad_csv, "--ledger-context", ctx_file] + extra)
            combined = out + err
            _assert(rc == 1, "expected validation exit code 1")
            for sentinel in ("SECRET_DIR_MARKER", sentinel_note, sentinel_amt, sentinel_acct, sentinel_group, "张三"):
                _assert(sentinel not in combined, "desensitization leak detected: " + sentinel)

        # Missing file must not echo path.
        missing_path = os.path.join(secret_dir, "MISSING_SECRET_FILE.csv")
        for extra in ([], ["--json"]):
            rc, out, err = _run_cli(
                validate_ledger_table.main,
                [missing_path, "--ledger-context", ctx_file] + extra,
            )
            combined = out + err
            _assert(rc == 2, "expected exit code 2 for missing file")
            _assert("SECRET_DIR_MARKER" not in combined, "path leaked on missing file")
            _assert("MISSING_SECRET_FILE" not in combined, "filename leaked on missing file")

        # The removed nonstandard header escape hatch must be rejected.
        legacy_out = os.path.join(tmp, "legacy_out.xlsx")
        rc, out, err = _run_cli(
            csv_xlsx_convert.main,
            ["--in", src_csv, "--out", legacy_out, "--allow-nonstandard-header"],
        )
        _assert(rc == 2, "allow-nonstandard-header must be rejected with exit code 2")
        _assert("unknown option" in err, "allow-nonstandard-header must fail as unknown option")
        _assert(not os.path.exists(legacy_out), "rejected convert left an output file")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 5


# ---------------------------------------------------------------------------
# photo-package-v1 tests
# ---------------------------------------------------------------------------

PNG_B64 = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ"
    "/pLvAAAAAElFTkSuQmCC"
)
JPG_B64 = (
    "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRof"
    "Hh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAAB"
    "AAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
)
WEBP_B64 = "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"
_BIG_PNG = [None]


def _png_chunk(kind, payload):
    return (
        struct.pack(">I", len(payload))
        + kind
        + payload
        + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)
    )


def _make_png(tag, with_exif=False):
    base = base64.b64decode(PNG_B64)
    # Strip the trailing IEND chunk, insert metadata/text chunks, then re-add IEND.
    end_chunk = base[-12:]
    body = base[:-12]
    body += _png_chunk(b"tEXt", b"Comment\x00" + tag.encode("utf-8"))
    if with_exif:
        body += _png_chunk(b"eXIf", b"II*\x00GPS_SECRET_MARKER")
    return body + end_chunk


def _jpeg_segment(marker, payload):
    return bytes((0xFF, marker)) + struct.pack(">H", len(payload) + 2) + payload


def _make_jpg(tag, with_exif=False):
    base = base64.b64decode(JPG_B64)
    extra = _jpeg_segment(0xFE, b"SYNTH " + tag.encode("utf-8"))
    if with_exif:
        extra += _jpeg_segment(0xE1, b"Exif\x00\x00II*\x00GPS_SECRET_MARKER")
    return base[:2] + extra + base[2:]


def _webp_chunk(fourcc, payload):
    out = fourcc + struct.pack("<I", len(payload)) + payload
    if len(payload) & 1:
        out += b"\x00"
    return out


def _make_webp(tag, with_exif=False):
    base = base64.b64decode(WEBP_B64)
    chunks = []
    index = 12
    while index + 8 <= len(base):
        fourcc = base[index:index + 4]
        size = struct.unpack("<I", base[index + 4:index + 8])[0]
        payload = base[index + 8:index + 8 + size]
        if fourcc != b"VP8X":
            chunks.append((fourcc, payload))
        index += 8 + size + (size & 1)
    flags = 0x0C if with_exif else 0x00
    vp8x = bytes((flags, 0, 0, 0)) + b"\x00\x00\x00\x00\x00\x00"
    body = bytearray(b"WEBP")
    body += _webp_chunk(b"VP8X", vp8x)
    for fourcc, payload in chunks:
        body += _webp_chunk(fourcc, payload)
    body += _webp_chunk(b"JUNK", b"SYNTH " + tag.encode("utf-8"))
    if with_exif:
        body += _webp_chunk(b"EXIF", b"Exif\x00\x00GPS_SECRET_MARKER")
        body += _webp_chunk(b"XMP ", b"http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta/>")
    return b"RIFF" + struct.pack("<I", len(body)) + bytes(body)


def _big_png():
    if _BIG_PNG[0] is None:
        _BIG_PNG[0] = b"\x89PNG\r\n\x1a\n" + (b"\x00" * (ledger_common.PHOTO_MAX_BYTES + 16))
    return _BIG_PNG[0]


def _image_bytes(token, tag):
    if token == "png":
        return _make_png(tag)
    if token == "jpg":
        return _make_jpg(tag)
    if token == "webp":
        return _make_webp(tag)
    if token == "exif_jpg":
        return _make_jpg(tag, with_exif=True)
    if token == "exif_png":
        return _make_png(tag, with_exif=True)
    if token == "exif_webp":
        return _make_webp(tag, with_exif=True)
    if token == "gif":
        return b"GIF89a\x01\x00\x01\x00\x00\x00\x00;"
    if token == "heic":
        return b"\x00\x00\x00\x18ftypheic\x00\x00\x00\x00mif1heic"
    if token == "html_png":
        return b"<html><script>alert(1)</script></html>"
    if token == "svg_png":
        return b"<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>"
    if token == "big":
        return _big_png()
    raise TestFailure("unknown synthetic photo token: " + str(token))


def _materialize_photos(photos_dir, photos):
    for rel, token in sorted(photos.items()):
        full = os.path.join(photos_dir, *rel.split("/"))
        parent = os.path.dirname(full)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        if token == "dir":
            os.makedirs(full, exist_ok=True)
            continue
        with open(full, "wb") as handle:
            handle.write(_image_bytes(token, rel))


def _synthetic_ledger_row(index):
    return [
        "支出",
        "2026-08-15 10:30:00",
        "餐饮",
        "咖啡",
        "12.34",
        "示例银行卡",
        "",
        "",
        "",
        "",
        "",
        "",
        "合成%d" % (index + 1),
        "CNY",
        "",
        "",
        "",
        "",
    ]


def _synthetic_v2_key(token):
    return "h2:" + hashlib.sha256(("rstar-photo-v2-" + token).encode("utf-8")).hexdigest()


def _synthetic_v2_row(index, count):
    row_key = _synthetic_v2_key("row%d" % (index + 1))
    parent_key = _synthetic_v2_key("row1")
    if index == 0:
        base = _synthetic_ledger_row(index)
        extras = ["普通", row_key, "", "", "", "", "", "", "", "", ""]
        return base + extras
    if index == 1 and count >= 2:
        return [
            "支出", "2026-08-15 11:00:00", "", "", "1.00", "示例银行卡",
            "", "", "", "", "", "", "合成退款子单", "", "", "", "", "",
            "退款子单", row_key, parent_key, "", "", "", "", "", "", "", "",
        ]
    if index == 2 and count >= 3:
        base = _synthetic_ledger_row(index)
        extras = ["普通", row_key, "", "", "", "", "", "", "", "", ""]
        return base + extras
    if index == 3 and count >= 4:
        return [
            "支出", "2026-08-15 11:05:00", "", "", "0.50", "示例银行卡",
            "", "", "", "", "", "", "合成退款差额", "", "", "", "", "",
            "退款差额", row_key, parent_key, "", "", "", "", "", "", "", "",
        ]
    base = _synthetic_ledger_row(index)
    extras = ["普通", row_key, "", "", "", "", "", "", "", "", ""]
    return base + extras


def _write_synthetic_ledger(path, count, ledger_format, high_ratio=False, ledger_version="v1"):
    if ledger_version in ("v2", "v3"):
        rows = [_synthetic_v2_row(i, count) for i in range(count)]
        marker = (
            ledger_common.STANDARD_LEDGER_V2_MARKER
            if ledger_version == "v2"
            else "#rstar-standard-ledger-v3"
        )
        if ledger_format == "xlsx":
            data = ledger_common.write_xlsx_bytes(
                ledger_common.STANDARD_HEADERS_V2,
                rows,
                leading_rows=[[marker]],
            )
            if high_ratio:
                data = _inflate_xlsx_for_outer_ratio(data)
            with open(path, "wb") as handle:
                handle.write(data)
        else:
            with open(path, "wb") as handle:
                handle.write(
                    ledger_common.write_csv_bytes(
                        ledger_common.STANDARD_HEADERS_V2,
                        rows,
                        include_bom=True,
                        leading_rows=[[marker]],
                    )
                )
        return
    rows = [_synthetic_ledger_row(i) for i in range(count)]
    if ledger_format == "xlsx":
        data = ledger_common.write_xlsx_bytes(ledger_common.STANDARD_HEADERS, rows)
        if high_ratio:
            data = _inflate_xlsx_for_outer_ratio(data)
        with open(path, "wb") as handle:
            handle.write(data)
    else:
        with open(path, "wb") as handle:
            handle.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, rows, include_bom=True))


def _inflate_xlsx_for_outer_ratio(xlsx_bytes):
    """Store the sheet XML with a large XML comment so the inner xlsx compresses >100:1."""
    entries = []
    with zipfile.ZipFile(io.BytesIO(xlsx_bytes), "r") as archive:
        for info in archive.infolist():
            data = archive.read(info.filename)
            if info.filename.endswith("sheet1.xml") and b"<sheetData>" in data:
                comment = b"<!--" + (b" " * (128 * 1024)) + b"-->"
                data = data.replace(b"<sheetData>", comment + b"<sheetData>", 1)
            entries.append((info.filename, data))
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as archive:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    return buf.getvalue()


def _write_synthetic_mapping(path, rows):
    buf = io.StringIO(newline="")
    writer = csv.writer(buf, lineterminator="\n")
    writer.writerow(ledger_common.PHOTO_BINDING_HEADERS)
    for row in rows:
        writer.writerow(["" if cell is None else str(cell) for cell in row])
    with open(path, "wb") as handle:
        handle.write(buf.getvalue().encode("utf-8"))


def _expand_case_mapping(case):
    def expand_path(path):
        if path == "@missing":
            return "missing.png"
        if path == "@short_missing":
            return "m.png"
        if path == "@long_missing":
            return ("m" * 185) + "0000.png"
        return path

    rows = []
    for row in case.get("mapping", []):
        order = row[2]
        rows.append([row[0], expand_path(row[1]), order])
    repeat = case.get("repeat")
    if repeat:
        count = repeat["count"]
        data_row = repeat.get("row", 1)
        base_path = repeat.get("path", "@short_missing")
        order_null = repeat.get("order_null", False)
        order_start = repeat.get("order_start", 1)
        for i in range(count):
            path = expand_path(base_path)
            order = None if order_null else order_start + i
            rows.append([data_row, path, order])
    for repeat in case.get("repeat_groups", []):
        count = repeat["count"]
        data_row = repeat.get("row", 1)
        base_path = repeat.get("path", "@short_missing")
        order_null = repeat.get("order_null", False)
        order_start = repeat.get("order_start", 1)
        for i in range(count):
            path = expand_path(base_path)
            order = None if order_null else order_start + i
            rows.append([data_row, path, order])
    return rows


def _prepare_inputs(case, work_dir, context_obj=None):
    photos_dir = os.path.join(work_dir, "photos")
    os.makedirs(photos_dir)
    _materialize_photos(photos_dir, case.get("photos", {}))
    ledger_format = case.get("ledger_format", "csv")
    ledger_path = os.path.join(work_dir, "ledger." + ledger_format)
    _write_synthetic_ledger(
        ledger_path,
        case.get("ledger_rows", 1),
        ledger_format,
        high_ratio=case.get("high_ratio", False),
        ledger_version=case.get("ledger_version", "v1"),
    )
    mapping_path = os.path.join(work_dir, "mapping.csv")
    _write_synthetic_mapping(mapping_path, _expand_case_mapping(case))
    ctx_path = os.path.join(work_dir, "context.json")
    _write_context(ctx_path, context_obj if context_obj is not None else _strict_context_fixture())
    return ledger_path, mapping_path, photos_dir, ctx_path


def _read_zip_dict(path):
    entries = {}
    infos = []
    with zipfile.ZipFile(path, "r") as archive:
        for info in archive.infolist():
            data = archive.read(info.filename)
            entries[info.filename] = data
            infos.append((info, data))
    return entries, infos


def _parse_package_photos(entries):
    raw = entries[ledger_common.PHOTO_MANIFEST_FILE].decode("utf-8-sig")
    rows = [row for row in csv.reader(io.StringIO(raw, newline="")) if row]
    _assert(tuple(rows[0]) == ledger_common.PHOTO_PHOTOS_HEADERS, "packaged photos.csv header mismatch")
    return [[int(row[0]), int(row[1]), row[2], row[3]] for row in rows[1:]]


def _project_skip(items, with_index=False):
    out = []
    for item in items:
        if with_index:
            out.append([
                item.get("data_row"),
                item.get("source_order"),
                item.get("source_index"),
                item.get("key"),
                item.get("reason"),
            ])
        else:
            out.append([
                item.get("data_row"),
                item.get("source_order"),
                item.get("key"),
                item.get("reason"),
            ])
    return out


def _assert_no_metadata(entries, label):
    forbidden = (
        b"Exif\x00\x00",
        b"GPS_SECRET_MARKER",
        b"http://ns.adobe.com/xap/1.0/\x00",
        b"eXIf",
    )
    for name, data in entries.items():
        if not name.startswith("photos/"):
            continue
        for marker in forbidden:
            _assert(marker not in data, "metadata marker leaked in %s: %s" % (label, name))


def _exec_build_case(case, work_dir, context_obj=None):
    ledger_path, mapping_path, photos_dir, ctx_path = _prepare_inputs(case, work_dir, context_obj)
    out_path = os.path.join(work_dir, "package.zip")
    args = [
        "--ledger", ledger_path,
        "--mapping", mapping_path,
        "--photos-dir", photos_dir,
        "--ledger-context", ctx_path,
        "--out", out_path,
    ]
    if case.get("strip_metadata"):
        args.append("--strip-metadata")
    rc, out, err = _run_cli(build_photo_package.main, args)
    combined = out + err
    if not case.get("expect_ok", True):
        _assert(rc != 0, "vector %s: expected build failure" % case["id"])
        expected = case.get("expect_error", "")
        if expected:
            _assert(expected in combined, "vector %s: expected error %r, got %r" % (case["id"], expected, combined))
        _assert(not os.path.exists(out_path), "vector %s: failed build left a package" % case["id"])
        return 1
    _assert(rc == 0, "vector %s: build failed: %s" % (case["id"], combined))
    _assert('"mode":"strict_context"' in out, "vector %s: build output lacks strict mode: %s" % (case["id"], out))
    ledger_ctx = ledger_common.load_strict_context(ctx_path)
    result = validate_photo_package.validate_photo_package_file(out_path, ledger_ctx)
    _assert(result["ok"], "vector %s: built package invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(out_path)
    expected_version = case.get("ledger_version", "v1")
    ledger_name = "ledger.csv" if "ledger.csv" in entries else "ledger.xlsx"
    _assert(ledger_name in entries, "vector %s: built package has no ledger" % case["id"])
    if ledger_name == "ledger.csv":
        packed_version, _packed_header, _packed_rows = ledger_common.read_csv_bytes_ex(entries[ledger_name])
    else:
        _sheet, packed_version, _packed_header, _packed_rows, _legacy = ledger_common.read_xlsx_bytes_ex(
            entries[ledger_name]
        )
    _assert(
        packed_version == expected_version,
        "vector %s: packaged ledger version %s expected %s" % (case["id"], packed_version, expected_version),
    )
    with open(ledger_path, "rb") as handle:
        _assert(
            entries[ledger_name] == handle.read(),
            "vector %s: build altered raw ledger bytes" % case["id"],
        )
    photo_rows = _parse_package_photos(entries)
    if "expect_photos_orders" in case:
        actual = [[row[0], row[1]] for row in photo_rows]
        _assert(actual == case["expect_photos_orders"], "vector %s: unexpected photo orders %s" % (case["id"], actual))
    if "expect_photo_count" in case:
        _assert(len(photo_rows) == case["expect_photo_count"], "vector %s: wrong photo count" % case["id"])
    if case.get("expect_same_hash"):
        hashes = set(row[3] for row in photo_rows)
        _assert(len(hashes) == 1, "vector %s: expected reused content hashes" % case["id"])
    if case.get("expect_no_metadata"):
        _assert_no_metadata(entries, case["id"])
    return 1


def _exec_export_case(case, work_dir, context_obj=None):
    ledger_path, mapping_path, photos_dir, ctx_path = _prepare_inputs(case, work_dir, context_obj)
    out_path = os.path.join(work_dir, "export.zip")
    exported_at = case.get("exported_at_ms", 0)
    args = [
        "--ledger", ledger_path,
        "--photos-dir", photos_dir,
        "--mapping", mapping_path,
        "--ledger-context", ctx_path,
        "--out", out_path,
        "--exported-at-ms", str(exported_at),
    ]
    rc, out, err = _run_cli(export_photo_package.main, args)
    combined = out + err
    if not case.get("expect_ok", True):
        _assert(rc != 0, "vector %s: expected export failure" % case["id"])
        expected = case.get("expect_error", "")
        if expected:
            _assert(expected in combined, "vector %s: expected error %r, got %r" % (case["id"], expected, combined))
        _assert(not os.path.exists(out_path), "vector %s: failed export left a package" % case["id"])
        return 1
    _assert(rc == 0, "vector %s: export failed: %s" % (case["id"], combined))
    _assert('"mode":"strict_context"' in out, "vector %s: export output lacks strict mode: %s" % (case["id"], out))
    ledger_ctx = ledger_common.load_strict_context(ctx_path)
    result = validate_photo_package.validate_photo_package_file(out_path, ledger_ctx)
    _assert(result["ok"], "vector %s: exported package invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(out_path)
    photo_rows = _parse_package_photos(entries)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    expected_version = case.get("ledger_version", "v1")
    expected_format = case.get("expect_format", ledger_common.photo_package_format(expected_version))
    _assert(
        manifest.get("format") == expected_format,
        "vector %s: manifest format %s expected %s" % (case["id"], manifest.get("format"), expected_format),
    )
    exported_version, exported_header, exported_rows = ledger_common.read_csv_bytes_ex(entries["ledger.csv"])
    _assert(
        exported_version == expected_version,
        "vector %s: exported ledger version %s expected %s" % (case["id"], exported_version, expected_version),
    )
    expected_header = (
        ledger_common.STANDARD_HEADERS_V2 if expected_version == "v2" else ledger_common.STANDARD_HEADERS
    )
    _assert(exported_header == expected_header, "vector %s: exported ledger header mismatch" % case["id"])
    _assert(
        len(exported_rows) == manifest.get("ledger_rows"),
        "vector %s: exported ledger row count mismatch" % case["id"],
    )
    if expected_version == "v2":
        _assert(
            entries["ledger.csv"].startswith(
                b"\xef\xbb\xbf#rstar-standard-ledger-v2\r\n"
            ),
            "vector %s: v2 exported ledger lacks BOM/marker/CRLF prefix" % case["id"],
        )
    for photo_row in photo_rows:
        _assert(
            photo_row[2].startswith("photos/r%d/" % photo_row[0]),
            "vector %s: photo path directory does not match its data row" % case["id"],
        )
    counts = case.get("expect_counts")
    if counts:
        actual_counts = {
            "photos_included": manifest["photos_included"],
            "missing_count": manifest["missing_count"],
            "unsupported_count": manifest["unsupported_count"],
            "invalid_count": len(manifest["invalid_refs"]),
        }
        for key, expected in counts.items():
            _assert(actual_counts.get(key) == expected, "vector %s: count %s=%s expected %s" % (
                case["id"], key, actual_counts.get(key), expected,
            ))
    if "expect_missing" in case:
        _assert(_project_skip(manifest["missing_photos"]) == case["expect_missing"], "vector %s: missing mismatch %s" % (
            case["id"], _project_skip(manifest["missing_photos"]),
        ))
    if "expect_unsupported" in case:
        _assert(_project_skip(manifest["unsupported_photos"]) == case["expect_unsupported"], "vector %s: unsupported mismatch %s" % (
            case["id"], _project_skip(manifest["unsupported_photos"]),
        ))
    if "expect_invalid" in case:
        _assert(_project_skip(manifest["invalid_refs"], with_index=True) == case["expect_invalid"], "vector %s: invalid mismatch %s" % (
            case["id"], _project_skip(manifest["invalid_refs"], with_index=True),
        ))
    if "expect_photos_orders" in case:
        actual = [[row[0], row[1]] for row in photo_rows]
        _assert(actual == case["expect_photos_orders"], "vector %s: unexpected export orders %s" % (case["id"], actual))
    if case.get("expect_deterministic"):
        out2 = os.path.join(work_dir, "export2.zip")
        args2 = list(args)
        args2[args2.index("--out") + 1] = out2
        rc2, out2_text, err2_text = _run_cli(export_photo_package.main, args2)
        _assert(rc2 == 0, "vector %s: second export failed: %s" % (case["id"], out2_text + err2_text))
        with open(out_path, "rb") as h1, open(out2, "rb") as h2:
            _assert(h1.read() == h2.read(), "vector %s: export is not deterministic" % case["id"])
    if case.get("expect_exported_at_changes_bytes"):
        out3 = os.path.join(work_dir, "export3.zip")
        args3 = list(args)
        args3[args3.index("--out") + 1] = out3
        args3[args3.index("--exported-at-ms") + 1] = str(exported_at + 1)
        rc3, out3_text, err3_text = _run_cli(export_photo_package.main, args3)
        _assert(rc3 == 0, "vector %s: alternate exported_at export failed: %s" % (case["id"], out3_text + err3_text))
        with open(out_path, "rb") as h1, open(out3, "rb") as h2:
            _assert(h1.read() != h2.read(), "vector %s: exported_at_ms did not change output" % case["id"])
    if case.get("expect_photo_bytes_sum"):
        actual_sum = sum(len(data) for name, data in entries.items() if name.startswith("photos/"))
        _assert(manifest["photo_bytes"] == actual_sum, "vector %s: photo_bytes mismatch" % case["id"])
    if case.get("expect_duplicate_photo_bytes"):
        per = len(_image_bytes(case["expect_duplicate_photo_bytes"], "same.png"))
        _assert(
            manifest["photo_bytes"] == per * manifest["photos_included"],
            "vector %s: duplicate photo entries not counted per entry" % case["id"],
        )
    if case.get("expect_no_photos_entries"):
        _assert(not any(name.startswith("photos/") and not name.endswith("/") for name in entries),
                "vector %s: zero-photo package contains photo files" % case["id"])
    if case.get("expect_no_leak"):
        for sentinel in case["expect_no_leak"]:
            raw = sentinel.encode("utf-8")
            for name, data in entries.items():
                _assert(raw not in data, "vector %s: leaked sentinel in %s" % (case["id"], name))
            _assert(sentinel not in combined, "vector %s: leaked sentinel in output" % case["id"])
    return 1


def _zip_entries_raw(path):
    entries = []
    with zipfile.ZipFile(path, "r") as archive:
        for info in archive.infolist():
            entries.append({
                "name": info.filename,
                "data": archive.read(info.filename),
                "compress_type": info.compress_type,
                "external_attr": info.external_attr,
            })
    return entries


def _write_zip_entries_raw(path, entries):
    with zipfile.ZipFile(path, "w") as archive:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            for entry in entries:
                info = zipfile.ZipInfo(entry["name"], date_time=(2020, 1, 1, 0, 0, 0))
                info.compress_type = entry.get("compress_type", zipfile.ZIP_DEFLATED)
                info.create_system = 3
                info.external_attr = entry.get("external_attr", 0o100644 << 16)
                archive.writestr(info, entry["data"])


def _replace_photos_csv_entries(entries, mutate):
    for entry in entries:
        if entry["name"] == ledger_common.PHOTO_MANIFEST_FILE:
            text = entry["data"].decode("utf-8-sig")
            rows = [row for row in csv.reader(io.StringIO(text, newline="")) if row]
            header, body = rows[0], rows[1:]
            body = mutate(body)
            buf = io.StringIO(newline="")
            writer = csv.writer(buf, lineterminator="\n")
            writer.writerow(header)
            for row in body:
                writer.writerow(row)
            entry["data"] = buf.getvalue().encode("utf-8")
            return
    raise TestFailure("photos.csv missing during mutation")


def _mutate_manifest(entries, mutate, raw_override=None):
    for entry in entries:
        if entry["name"] == "export-manifest.json":
            if raw_override is not None:
                entry["data"] = raw_override(entry["data"])
                return
            obj = json.loads(entry["data"].decode("utf-8"))
            mutate(obj)
            entry["data"] = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            return
    raise TestFailure("manifest missing during mutation")


def _set_zip_encrypted_flag(path):
    with open(path, "rb") as handle:
        data = bytearray(handle.read())
    for signature, flag_offset in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
        start = 0
        while True:
            pos = data.find(signature, start)
            if pos < 0:
                break
            flag = data[pos + flag_offset] | 1
            data[pos + flag_offset] = flag
            data[pos + flag_offset + 1] |= 0
            start = pos + 4
    with open(path, "wb") as handle:
        handle.write(bytes(data))


def _corrupt_deflate_member(path, member_name):
    with open(path, "rb") as handle:
        data = bytearray(handle.read())
    target = member_name.encode("utf-8")
    start = 0
    while True:
        pos = data.find(b"PK\x03\x04", start)
        if pos < 0:
            raise TestFailure("deflate target member missing: " + member_name)
        name_len = struct.unpack_from("<H", data, pos + 26)[0]
        extra_len = struct.unpack_from("<H", data, pos + 28)[0]
        method = struct.unpack_from("<H", data, pos + 8)[0]
        name_start = pos + 30
        stored_name = bytes(data[name_start:name_start + name_len])
        if stored_name == target:
            if method != zipfile.ZIP_DEFLATED:
                raise TestFailure("target member is not deflated: " + member_name)
            data_start = name_start + name_len + extra_len
            data[data_start] = 0x07
            with open(path, "wb") as handle:
                handle.write(bytes(data))
            return
        start = pos + 4


def _apply_mutation(base_zip, mutation, work_dir):
    out = os.path.join(work_dir, "mutated.zip")
    entries = _zip_entries_raw(base_zip)
    if mutation == "none":
        shutil.copyfile(base_zip, out)
        return out
    if mutation == "zero-photo-empty-dir-entry":
        entries.append({
            "name": "photos/",
            "data": b"",
            "compress_type": zipfile.ZIP_STORED,
            "external_attr": (0o040755 << 16) | 0x10,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "orphan-photo":
        entries.append({
            "name": "photos/r1/orphan.png",
            "data": _make_png("orphan"),
            "compress_type": zipfile.ZIP_STORED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "duplicate-entry":
        entries.append(dict(entries[0]))
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "case-conflict":
        entries.append({
            "name": "LEDGER.CSV",
            "data": entries[0]["data"],
            "compress_type": zipfile.ZIP_DEFLATED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "path-traversal":
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["name"] = entry["name"].replace("photos/", "photos/../", 1)
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-ledger":
        entries = [e for e in entries if e["name"] not in ("ledger.csv", "ledger.xlsx")]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "multiple-ledgers":
        entries.append({
            "name": "ledger.xlsx",
            "data": b"not-a-real-xlsx",
            "compress_type": zipfile.ZIP_DEFLATED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-photos-csv":
        entries = [e for e in entries if e["name"] != "photos.csv"]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "ledger-invalid":
        for entry in entries:
            if entry["name"] == "ledger.csv":
                text = entry["data"].decode("utf-8-sig")
                entry["data"] = (b"\xef\xbb\xbf" + text.replace("2026-08-15", "2026-13-40", 1).encode("utf-8"))
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "order-gap":
        def mutate_orders(body):
            if len(body) >= 2 and body[0][0] == body[1][0]:
                body[1][1] = str(int(body[1][1]) + 1)
            else:
                raise TestFailure("order-gap mutation needs two photos on one row")
            return body
        _replace_photos_csv_entries(entries, mutate_orders)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "row-out-of-range":
        def mutate_row(body):
            body[0][0] = "99"
            return body
        _replace_photos_csv_entries(entries, mutate_row)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-photo":
        for index, entry in enumerate(entries):
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                del entries[index]
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "hash-mismatch":
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                data = bytearray(entry["data"])
                data[-1] = (data[-1] ^ 0xFF) & 0xFF
                entry["data"] = bytes(data)
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "disguised-html":
        html = b"<html><script>alert(1)</script></html>"
        target = None
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["data"] = html
                target = entry["name"]
                break
        def update_sha(body):
            for row in body:
                if row[2] == target:
                    row[3] = hashlib.sha256(html).hexdigest()
            return body
        _replace_photos_csv_entries(entries, update_sha)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "compression-bomb":
        bomb = b"\x89PNG\r\n\x1a\n" + (b"\x00" * (200 * 1024))
        target = None
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["data"] = bomb
                entry["compress_type"] = zipfile.ZIP_DEFLATED
                target = entry["name"]
                break
        def update_sha(body):
            for row in body:
                if row[2] == target:
                    row[3] = hashlib.sha256(bomb).hexdigest()
            return body
        _replace_photos_csv_entries(entries, update_sha)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "encrypted-entry":
        _write_zip_entries_raw(out, entries)
        _set_zip_encrypted_flag(out)
        return out
    if mutation == "ledger-zero-rows":
        for entry in entries:
            if entry["name"] == ledger_common.PHOTO_MANIFEST_FILE:
                entry["data"] = ledger_common.write_csv_bytes(
                    ledger_common.PHOTO_PHOTOS_HEADERS,
                    [],
                    include_bom=False,
                )
            elif entry["name"] == "ledger.csv":
                entry["data"] = ledger_common.write_csv_bytes(
                    ledger_common.STANDARD_HEADERS,
                    [],
                    include_bom=True,
                    lineterminator="\r\n",
                )
        entries = [
            entry for entry in entries
            if not (entry["name"].startswith("photos/") and not entry["name"].endswith("/"))
        ]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "ledger-bad-deflate":
        for entry in entries:
            if entry["name"] == "ledger.csv":
                entry["compress_type"] = zipfile.ZIP_DEFLATED
                break
        _write_zip_entries_raw(out, entries)
        _corrupt_deflate_member(out, "ledger.csv")
        return out
    if mutation in ("photos-csv-refund-child", "photos-csv-refund-diff-row"):
        target_row = "2" if mutation == "photos-csv-refund-child" else "4"
        def mutate_refund_row(body):
            if not body:
                raise TestFailure("refund-row mutation needs a photos.csv entry")
            body[0][0] = target_row
            return body
        _replace_photos_csv_entries(entries, mutate_refund_row)
        entries = [
            entry for entry in entries
            if not (entry["name"].startswith("photos/") and not entry["name"].endswith("/"))
        ]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "ledger-unknown-version":
        for entry in entries:
            if entry["name"] == "ledger.csv":
                raw = entry["data"]
                had_bom = raw.startswith(b"\xef\xbb\xbf")
                text = raw.decode("utf-8-sig")
                text = text.replace(
                    ledger_common.STANDARD_LEDGER_V2_MARKER,
                    "#rstar-standard-ledger-v3",
                    1,
                )
                entry["data"] = (b"\xef\xbb\xbf" if had_bom else b"") + text.encode("utf-8")
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation in ("manifest-format-v1", "manifest-format-v2"):
        target_format = "photo-package-v1" if mutation == "manifest-format-v1" else "photo-package-v2"
        _mutate_manifest(entries, lambda obj: obj.update({"format": target_format}))
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "manifest-skip-refund-row":
        def mutate_skip_row(obj):
            obj["missing_photos"][0]["data_row"] = 2
        _mutate_manifest(entries, mutate_skip_row)
        _write_zip_entries_raw(out, entries)
        return out
    manifest_mutations = (
        "manifest-5001",
        "manifest-bad-position",
        "manifest-source-order-over-i64",
        "manifest-source-index-over-i64",
        "manifest-missing-field",
        "manifest-extra-field",
        "manifest-nonstrict",
        "manifest-deep-nesting",
        "manifest-over-1mib",
        "manifest-kind-wrong",
        "manifest-key-absolute",
        "manifest-invalid-whole-row",
        "manifest-counts-mismatch",
    )
    if mutation in manifest_mutations:
        if mutation == "manifest-5001":
            def mutate(obj):
                template = dict(obj["missing_photos"][0])
                obj["missing_photos"] = [dict(template) for _ in range(5001)]
                obj["missing_count"] = len(obj["missing_photos"])
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-bad-position":
            def mutate(obj):
                obj["missing_photos"][0]["source_order"] = "1"
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-source-order-over-i64":
            def mutate(obj):
                obj["missing_photos"][0]["source_order"] = ledger_common.I64_MAX + 1
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-source-index-over-i64":
            def mutate(obj):
                obj["missing_photos"][0]["source_index"] = ledger_common.I64_MAX + 1
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-missing-field":
            _mutate_manifest(entries, lambda obj: obj.pop("photo_bytes"))
        elif mutation == "manifest-extra-field":
            _mutate_manifest(entries, lambda obj: obj.update({"extra": 1}))
        elif mutation == "manifest-nonstrict":
            def raw_dup(data):
                text = data.decode("utf-8")
                return text.replace(
                    "\"format\":\"photo-package-v1\"",
                    "\"format\":\"photo-package-v1\",\"format\":\"photo-package-v1\"",
                    1,
                ).encode("utf-8")
            _mutate_manifest(entries, None, raw_override=raw_dup)
        elif mutation == "manifest-deep-nesting":
            def raw_deep(_data):
                return (
                    b'{"format":"photo-package-v1","x":'
                    + (b"[" * 1100)
                    + b"0"
                    + (b"]" * 1100)
                    + b"}"
                )
            _mutate_manifest(entries, None, raw_override=raw_deep)
        elif mutation == "manifest-over-1mib":
            _mutate_manifest(
                entries,
                None,
                raw_override=lambda data: data + (b" " * (ledger_common.PHOTO_MAX_MANIFEST_BYTES + 10)),
            )
        elif mutation == "manifest-kind-wrong":
            _mutate_manifest(entries, lambda obj: obj.update({"kind": "import"}))
        elif mutation == "manifest-key-absolute":
            def mutate(obj):
                obj["missing_photos"][0]["key"] = "/abs/secret.png"
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-invalid-whole-row":
            def mutate(obj):
                obj["invalid_refs"].append(dict(obj["invalid_refs"][0]))
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-counts-mismatch":
            def mutate(obj):
                obj["photos_included"] = obj["photos_included"] + 1
            _mutate_manifest(entries, mutate)
        _write_zip_entries_raw(out, entries)
        return out
    raise TestFailure("unknown validate mutation: " + mutation)


def _make_base_package(case, work_dir, context_obj=None):
    ledger_path, mapping_path, photos_dir, ctx_path = _prepare_inputs(case, work_dir, context_obj)
    out_path = os.path.join(work_dir, "base.zip")
    if case.get("base_kind", "export") == "build":
        args = [
            "--ledger", ledger_path,
            "--mapping", mapping_path,
            "--photos-dir", photos_dir,
            "--ledger-context", ctx_path,
            "--out", out_path,
        ]
        if case.get("strip_metadata"):
            args.append("--strip-metadata")
        rc, out, err = _run_cli(build_photo_package.main, args)
    elif case.get("base_kind") == "xlsx-high-ratio":
        args = [
            "--ledger", ledger_path,
            "--mapping", mapping_path,
            "--photos-dir", photos_dir,
            "--ledger-context", ctx_path,
            "--out", out_path,
        ]
        rc, out, err = _run_cli(build_photo_package.main, args)
    else:
        args = [
            "--ledger", ledger_path,
            "--photos-dir", photos_dir,
            "--mapping", mapping_path,
            "--ledger-context", ctx_path,
            "--out", out_path,
            "--exported-at-ms", str(case.get("exported_at_ms", 0)),
        ]
        rc, out, err = _run_cli(export_photo_package.main, args)
    _assert(rc == 0, "validate base build failed: %s" % (out + err))
    return out_path


def _exec_validate_case(case, work_dir, context_obj=None):
    base_dir = os.path.join(work_dir, "base")
    os.makedirs(base_dir)
    base_zip = _make_base_package(case.get("base", {}), base_dir, context_obj)
    mutated = _apply_mutation(base_zip, case.get("mutation", "none"), work_dir)
    ctx_path = os.path.join(work_dir, "context.json")
    _write_context(ctx_path, context_obj if context_obj is not None else _strict_context_fixture())
    rc, out, err = _run_cli(
        validate_photo_package.main,
        [mutated, "--ledger-context", ctx_path],
    )
    _assert(out.strip() != "", "vector %s: validator produced no JSON" % case["id"])
    result = json.loads(out)
    _assert(result.get("mode") == "strict_context", "vector %s: missing strict mode in %s" % (case["id"], out))
    if case.get("expect_ok"):
        _assert(rc == 0 and result.get("ok") is True, "vector %s: expected valid, got %s" % (case["id"], out))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}\n',
            "vector %s: unexpected success JSON %r" % (case["id"], out),
        )
    else:
        _assert(rc == 1 and result.get("ok") is False, "vector %s: expected invalid, got %s" % (case["id"], out))
        codes = [item.get("code") for item in result.get("errors", [])]
        expected_code = case.get("expect_error_code")
        if expected_code:
            _assert(expected_code in codes, "vector %s: expected code %s, got %s" % (case["id"], expected_code, codes))
        expected_text = case.get("expect_error_contains")
        if expected_text:
            _assert(expected_text in out, "vector %s: expected text %r in %s" % (case["id"], expected_text, out))
    return 1


def _exec_supplement_case(case, _work_dir):
    conflict_rows = 0
    invalid_rows = 0
    for index, raw in enumerate(case["rows"]):
        info = ledger_common.classify_img_json(raw)
        if info["has_valid"]:
            conflict_rows += 1
        if info["has_invalid"]:
            invalid_rows += 1
        if "expect_empty" in case:
            _assert(
                info["empty"] is case["expect_empty"][index],
                "vector %s: row %d empty=%s expected %s" % (
                    case["id"],
                    index,
                    info["empty"],
                    case["expect_empty"][index],
                ),
            )
    _assert(conflict_rows == case["expect_conflict_rows"], "vector %s: conflict_rows %s" % (case["id"], conflict_rows))
    _assert(invalid_rows == case["expect_invalid_img_rows"], "vector %s: invalid_img_rows %s" % (case["id"], invalid_rows))
    return 1


def _exec_display_case(case, _work_dir):
    sentence = case["zh_template"].format(
        n=case["n"],
        position=case["position_zh"],
        filename=case["filename"],
        reason=case["reason_label"],
    )
    _assert(sentence == case["expect_zh"], "vector %s: unexpected frozen sentence %r" % (case["id"], sentence))
    _assert(case.get("forbid_zh", "") not in sentence, "vector %s: forbidden fragment present" % case["id"])
    _assert(case["position_en"] == "Position unknown (photo record damaged)", "vector %s: frozen English position changed" % case["id"])
    return 1


def _exec_fixture_case(case, layout, _work_dir):
    path = _example_path(layout, case["path"])
    _assert(os.path.isfile(path), "vector %s: missing fixture %s" % (case["id"], case["path"]))
    ctx_path = os.path.join(layout["examples_dir"], "sample-ledger-context.json")
    result = validate_photo_package.validate_photo_package_file(path, ledger_common.load_strict_context(ctx_path))
    _assert(result["ok"], "vector %s: fixture invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(path)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    if "exported_at_ms" in case:
        _assert(
            manifest["exported_at_ms"] == case["exported_at_ms"],
            "vector %s: fixture exported_at_ms mismatch" % case["id"],
        )
    counts = case.get("expect_counts")
    if counts:
        actual_counts = {
            "photos_included": manifest["photos_included"],
            "missing_count": manifest["missing_count"],
            "unsupported_count": manifest["unsupported_count"],
            "invalid_count": len(manifest["invalid_refs"]),
        }
        for key, expected in counts.items():
            _assert(
                actual_counts.get(key) == expected,
                "vector %s: count %s=%s expected %s" % (
                    case["id"], key, actual_counts.get(key), expected,
                ),
            )
    return 1


def test_photo_vectors(layout):
    vec_path = os.path.join(layout["skill_dir"], "test-vectors", "photo-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/photo-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    cases = data.get("cases", [])
    strict_context = data.get("strict_context")
    _assert(isinstance(strict_context, dict), "photo-cases.json missing top-level strict_context")
    ledger_common.validate_strict_context(strict_context)
    empty_info = ledger_common.classify_img_json('{"s":[]}')
    _assert(empty_info["empty"] is True, 'classify_img_json must treat {"s":[]} as empty')
    _assert(len(cases) >= 106, "expected >= 106 photo vectors, got %d" % len(cases))
    tmp = tempfile.mkdtemp(prefix="rstar-photo-selftest-")
    try:
        for index, case in enumerate(cases):
            work_dir = os.path.join(tmp, "case-%03d" % index)
            os.makedirs(work_dir)
            kind = case["kind"]
            if kind == "build":
                _exec_build_case(case, work_dir, strict_context)
            elif kind == "export":
                _exec_export_case(case, work_dir, strict_context)
            elif kind == "validate":
                _exec_validate_case(case, work_dir, strict_context)
            elif kind == "supplement":
                _exec_supplement_case(case, work_dir)
            elif kind == "display":
                _exec_display_case(case, work_dir)
            elif kind == "fixture":
                _exec_fixture_case(case, layout, work_dir)
            else:
                raise TestFailure("unknown vector kind: " + str(kind))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return len(cases)


def test_photo_examples(layout):
    skill_dir = layout["skill_dir"]
    template = os.path.join(skill_dir, "templates", "photo-mapping-template.csv")
    mapping = os.path.join(layout["examples_dir"], "photo-mapping-sample.csv")
    photos_dir = os.path.join(layout["examples_dir"], "photos-sample")
    ledger = os.path.join(layout["examples_dir"], "sample-ledger.csv")
    ctx_path = os.path.join(layout["examples_dir"], "sample-ledger-context.json")
    sample_zip = os.path.join(layout["examples_dir"], "photo-package-sample.zip")
    export_sample_zip = os.path.join(layout["examples_dir"], "photo-package-export-sample.zip")
    for path in (template, mapping, ctx_path, sample_zip, export_sample_zip):
        _assert(os.path.isfile(path), "missing photo example file: " + os.path.basename(path))
    for name in ("receipt-1.png", "receipt-2.jpg", "receipt-3.webp"):
        _assert(os.path.isfile(os.path.join(photos_dir, name)), "missing synthetic example image: " + name)
    with open(template, "rb") as handle:
        rows = ledger_common.read_photo_mapping_bytes(handle.read())
    _assert(len(rows) >= 1, "photo mapping template should contain a synthetic row")
    with open(mapping, "rb") as handle:
        rows = ledger_common.read_photo_mapping_bytes(handle.read())
    _assert(len(rows) >= 1, "photo mapping sample should contain rows")
    ledger_ctx = ledger_common.load_strict_context(ctx_path)
    result = validate_photo_package.validate_photo_package_file(sample_zip, ledger_ctx)
    _assert(result["ok"], "examples/photo-package-sample.zip invalid: %s" % (result["errors"],))
    tmp = tempfile.mkdtemp(prefix="rstar-photo-example-")
    try:
        rc, out, err = _run_cli(validate_photo_package.main, [sample_zip, "--ledger-context", ctx_path])
        _assert(rc == 0 and err == "", "sample validate failed: %s %s" % (out, err))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}\n',
            "unexpected sample validate output: %r" % (out,),
        )
        rebuilt = os.path.join(tmp, "rebuilt.zip")
        rc, out, err = _run_cli(build_photo_package.main, [
            "--ledger", ledger,
            "--mapping", mapping,
            "--photos-dir", photos_dir,
            "--ledger-context", ctx_path,
            "--out", rebuilt,
        ])
        _assert(rc == 0, "sample rebuild failed: %s" % (out + err))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}\n',
            "unexpected sample build output: %r" % (out,),
        )
        with open(sample_zip, "rb") as h1, open(rebuilt, "rb") as h2:
            _assert(h1.read() == h2.read(), "examples/photo-package-sample.zip is not reproducible from sources")

        rebuilt_receipt = os.path.join(tmp, "rebuilt-receipt.zip")
        receipt_dir = os.path.join(tmp, "receipts")
        rc, out, err = _run_cli(build_photo_package.main, [
            "--ledger", ledger,
            "--mapping", mapping,
            "--photos-dir", photos_dir,
            "--ledger-context", ctx_path,
            "--out", rebuilt_receipt,
            "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "sample rebuild with receipt failed: %s" % (out + err))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}\n',
            "unexpected sample build receipt output: %r" % (out,),
        )
        with open(rebuilt, "rb") as h1, open(rebuilt_receipt, "rb") as h2:
            _assert(h1.read() == h2.read(), "build receipt altered ZIP bytes")
        _assert(os.path.isfile(os.path.join(receipt_dir, "README")), "build receipt README missing")
        receipt_dirs = [
            name for name in os.listdir(receipt_dir)
            if os.path.isdir(os.path.join(receipt_dir, name))
        ]
        _assert(len(receipt_dirs) == 1, "build receipt run directory missing")
        _assert(
            os.path.isfile(os.path.join(receipt_dir, receipt_dirs[0], "rstar-artifact-receipt.v1.json")),
            "build sidecar receipt file missing",
        )

        exported = os.path.join(tmp, "export.zip")
        rc, out, err = _run_cli(export_photo_package.main, [
            "--ledger", ledger,
            "--photos-dir", photos_dir,
            "--mapping", mapping,
            "--ledger-context", ctx_path,
            "--out", exported,
            "--exported-at-ms", "1766300000000",
        ])
        _assert(rc == 0, "sample export failed: %s" % (out + err))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}\n',
            "unexpected sample export output: %r" % (out,),
        )
        result = validate_photo_package.validate_photo_package_file(exported, ledger_ctx)
        _assert(result["ok"], "sample export invalid: %s" % (result["errors"],))
        with open(export_sample_zip, "rb") as expected_handle, open(exported, "rb") as actual_handle:
            _assert(
                expected_handle.read() == actual_handle.read(),
                "examples/photo-package-export-sample.zip is not reproducible from sources",
            )

        exported_receipt = os.path.join(tmp, "export-receipt.zip")
        export_receipt_dir = os.path.join(tmp, "export-receipts")
        rc, out, err = _run_cli(export_photo_package.main, [
            "--ledger", ledger,
            "--photos-dir", photos_dir,
            "--mapping", mapping,
            "--ledger-context", ctx_path,
            "--out", exported_receipt,
            "--exported-at-ms", "1766300000000",
            "--receipt-dir", export_receipt_dir,
        ])
        _assert(rc == 0, "sample export with receipt failed: %s" % (out + err))
        with open(exported, "rb") as h1, open(exported_receipt, "rb") as h2:
            _assert(h1.read() == h2.read(), "export receipt altered ZIP bytes")
        entries, _infos = _read_zip_dict(exported)
        manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
        _assert(manifest["kind"] == "export" and manifest["exported_at_ms"] == 1766300000000, "sample export manifest fields wrong")
        _assert(manifest["photos_included"] == 4, "sample export should include four photo entries")
        _assert(manifest["photo_bytes"] == 69 + 69 + 160 + 42, "sample export photo_bytes should count repeated entries")

        interop_dir = os.path.join(tmp, "interop-fixture")
        os.makedirs(interop_dir)
        built_interop, interop_ctx = _build_interop_fixture(interop_dir)
        interop_result = validate_photo_package.validate_photo_package_file(
            built_interop,
            ledger_common.load_strict_context(interop_ctx),
        )
        _assert(interop_result["ok"], "interop fixture invalid: %s" % (interop_result["errors"],))
        if layout["mode"] == "repo":
            repo_root = os.path.dirname(os.path.dirname(skill_dir))
            committed_fixture = os.path.join(
                repo_root,
                "crates",
                "rstar-storage",
                "tests",
                "fixtures",
                "photo-package-skill-export-v1.zip",
            )
            _assert(
                os.path.isfile(committed_fixture),
                "missing committed interop fixture: crates/rstar-storage/tests/fixtures/photo-package-skill-export-v1.zip",
            )
            with open(committed_fixture, "rb") as expected_handle, open(built_interop, "rb") as actual_handle:
                _assert(
                    expected_handle.read() == actual_handle.read(),
                    "committed interop fixture differs from deterministic Skill export",
                )
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 5


def _build_interop_fixture(work_dir):
    photos_dir = os.path.join(work_dir, "photos")
    os.makedirs(photos_dir)
    for rel, token in (("second.png", "png"), ("third.webp", "webp")):
        with open(os.path.join(photos_dir, rel), "wb") as handle:
            handle.write(_image_bytes(token, rel))
    rows = [
        [
            "支出", "2026-08-15 10:30:00", "餐饮", "午餐", "12.34", "现金",
            "", "", "", "", "", "", "合成互导一", "CNY", "", "", "", "",
        ],
        [
            "支出", "2026-08-15 11:00:00", "餐饮", "早餐", "5.67", "现金",
            "", "", "", "", "", "", "合成互导二", "CNY", "", "", "", "",
        ],
    ]
    ledger_path = os.path.join(work_dir, "ledger.csv")
    with open(ledger_path, "wb") as handle:
        handle.write(
            ledger_common.write_csv_bytes(
                ledger_common.STANDARD_HEADERS,
                rows,
                include_bom=True,
            )
        )
    mapping_path = os.path.join(work_dir, "mapping.csv")
    _write_synthetic_mapping(mapping_path, [
        [1, "missing.png", 1],
        [1, "second.png", 2],
        [1, "third.webp", 3],
        [2, "", 1],
    ])
    out_path = os.path.join(work_dir, "photo-package-skill-export-v1.zip")
    ctx_path = os.path.join(work_dir, "context.json")
    _write_context(ctx_path, {
        "schema": "rstar-book-context.v1",
        "base_currency": "CNY",
        "currencies": [
            {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
        ],
        "accounts": ["现金"],
        "members": [],
        "groups": {"支出": {"餐饮": ["午餐", "早餐"]}},
    })
    rc, out, err = _run_cli(export_photo_package.main, [
        "--ledger", ledger_path,
        "--photos-dir", photos_dir,
        "--mapping", mapping_path,
        "--ledger-context", ctx_path,
        "--out", out_path,
        "--exported-at-ms", "1766300000000",
    ])
    _assert(rc == 0, "interop fixture export failed: %s" % (out + err))
    entries, _infos = _read_zip_dict(out_path)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    _assert(manifest["photos_included"] == 2, "interop fixture photo count mismatch")
    _assert(manifest["missing_count"] == 1, "interop fixture missing count mismatch")
    _assert(manifest["unsupported_count"] == 0, "interop fixture unsupported count mismatch")
    _assert(len(manifest["invalid_refs"]) == 1, "interop fixture invalid count mismatch")
    _assert(
        manifest["missing_photos"][0]["data_row"] == 1
        and manifest["missing_photos"][0]["source_order"] == 1,
        "interop fixture missing source_order mismatch",
    )
    invalid = manifest["invalid_refs"][0]
    _assert(
        invalid["data_row"] == 2
        and invalid["source_order"] is None
        and invalid["source_index"] is None
        and invalid["key"] == ""
        and invalid["reason"] == "invalid_img_json",
        "interop fixture whole-row invalid vector mismatch",
    )
    return out_path, ctx_path


def _last_json_line(out):
    lines = [line for line in out.splitlines() if line.strip() != ""]
    if not lines:
        raise TestFailure("CLI produced no JSON line")
    try:
        return json.loads(lines[-1])
    except ValueError:
        raise TestFailure("last CLI line is not JSON")


def _strict_sample_row(account="示例银行卡", group="餐饮", category="咖啡", currency="CNY", amount="12.34"):
    return [
        "支出", "2026-08-15 10:30:00", group, category, amount, account,
        "", "", "", "", "", "", "合成行", currency, "", "", "", "",
    ]


def test_strict_context_enforcement(layout):
    sample_csv = os.path.join(layout["examples_dir"], "sample-ledger.csv")
    sample_zip = os.path.join(layout["examples_dir"], "photo-package-sample.zip")
    ctx_fixture = _strict_context_fixture()
    missing_json = (
        '{"ok":false,"mode":"strict_context","deliverable":false,'
        '"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}\n'
    )
    tmp = tempfile.mkdtemp(prefix="rstar-strict-selftest-")
    try:
        # Four commands must fail with exact strict JSON and create no artifact.
        rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv, "--json"])
        _assert(rc == 2 and out == missing_json and err == "", "validate --json missing context mismatch")
        rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv])
        _assert(rc == 2 and out == "", "validate text missing context must exit 2 silently on stdout")
        _assert(
            err.startswith("error: context_required: missing required --ledger-context\n"),
            "validate text missing context stderr mismatch: %r" % (err,),
        )
        _assert("usage: validate_ledger_table.py" in err, "validate text missing context must print usage")
        rc, out, err = _run_cli(validate_photo_package.main, [sample_zip])
        _assert(rc == 2 and out == missing_json, "photo validate missing context mismatch")

        photos_dir = os.path.join(tmp, "photos")
        os.makedirs(photos_dir)
        mapping_path = os.path.join(tmp, "mapping.csv")
        _write_synthetic_mapping(mapping_path, [[1, "a.png", 1]])
        with open(os.path.join(photos_dir, "a.png"), "wb") as handle:
            handle.write(_make_png("a"))
        missing_build = os.path.join(tmp, "missing-build.zip")
        rc, out, err = _run_cli(build_photo_package.main, [
            "--ledger", sample_csv,
            "--mapping", mapping_path,
            "--photos-dir", photos_dir,
            "--out", missing_build,
        ])
        _assert(rc == 2 and out == missing_json, "build missing context mismatch: %r" % (out,))
        _assert(not os.path.exists(missing_build), "failed build missing context left an artifact")
        missing_export = os.path.join(tmp, "missing-export.zip")
        rc, out, err = _run_cli(export_photo_package.main, [
            "--ledger", sample_csv,
            "--photos-dir", photos_dir,
            "--mapping", mapping_path,
            "--out", missing_export,
        ])
        _assert(rc == 2 and out == missing_json, "export missing context mismatch: %r" % (out,))
        _assert(not os.path.exists(missing_export), "failed export missing context left an artifact")

        # Old --book-base escape hatch is rejected, alone or with strict context.
        ctx_path = os.path.join(tmp, "context.json")
        _write_context(ctx_path, ctx_fixture)
        rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv, "--book-base", "CNY", "--json"])
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_required", "book-base alone must fail")
        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [sample_csv, "--ledger-context", ctx_path, "--book-base", "CNY", "--json"],
        )
        _assert(rc == 2, "book-base with strict context must fail")
        _assert(json.loads(out)["errors"][0]["code"] == "context_option_conflict", "book-base conflict code mismatch")
        _assert(json.loads(out)["deliverable"] is False, "book-base conflict must not be deliverable")

        # Structural context errors: exit 2 with stable codes and no ok:true.
        structural_cases = []
        bad = dict(ctx_fixture)
        bad["schema"] = "wrong"
        structural_cases.append((bad, "context_schema_unsupported"))
        bad = dict(ctx_fixture)
        bad["extra"] = 1
        structural_cases.append((bad, "context_unknown_field"))
        bad = dict(ctx_fixture)
        bad.pop("accounts")
        structural_cases.append((bad, "context_incomplete"))
        bad = dict(ctx_fixture)
        bad["accounts"] = ["甲", "甲"]
        structural_cases.append((bad, "context_incomplete"))
        bad = dict(ctx_fixture)
        bad["groups"] = {}
        structural_cases.append((bad, "context_incomplete"))
        bad = dict(ctx_fixture)
        bad["currencies"] = []
        structural_cases.append((bad, "context_incomplete"))
        for index, (obj, expected_code) in enumerate(structural_cases):
            bad_path = os.path.join(tmp, "bad-context-%d.json" % index)
            _write_context(bad_path, obj)
            rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv, "--ledger-context", bad_path, "--json"])
            _assert(rc == 2, "structural context case %d must exit 2" % index)
            payload = json.loads(out)
            _assert(payload["ok"] is False and payload["deliverable"] is False, "structural failure payload mismatch")
            _assert(payload["errors"][0]["code"] == expected_code, "structural context code mismatch: %s" % out)
        invalid_json = os.path.join(tmp, "invalid.json")
        with open(invalid_json, "wb") as handle:
            handle.write(b"{not-json")
        rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv, "--ledger-context", invalid_json, "--json"])
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_invalid_json", "invalid JSON code mismatch")
        missing_ctx = os.path.join(tmp, "does-not-exist.json")
        rc, out, err = _run_cli(validate_ledger_table.main, [sample_csv, "--ledger-context", missing_ctx, "--json"])
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_unreadable", "missing context code mismatch")

        # Strict account/group/category references must reject unknown names.
        missing_refs = [
            (_strict_sample_row(account="不存在账户"), "account_missing", "账户"),
            (_strict_sample_row(group="不存在大类"), "group_missing", "大类"),
            (_strict_sample_row(category="不存在小类"), "category_missing", "小类"),
        ]
        for index, (row, expected_code, expected_column) in enumerate(missing_refs):
            ledger_path = os.path.join(tmp, "refs-%d.csv" % index)
            with open(ledger_path, "wb") as handle:
                handle.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, [row], include_bom=True))
            rc, out, err = _run_cli(
                validate_ledger_table.main,
                [ledger_path, "--ledger-context", ctx_path, "--json"],
            )
            _assert(rc == 1, "unknown reference %d must fail validation" % index)
            payload = json.loads(out)
            errors = payload["errors"]
            _assert(
                any(e["code"] == expected_code and e["column"] == expected_column for e in errors),
                "unknown reference %d expected %s, got %s" % (index, expected_code, errors),
            )

        # Members rule: optional without loan counterparty; required/validated with it.
        loan_no_member = [
            "借贷", "2026-08-19 14:20:00", "借出", "", "200.00", "示例现金",
            "", "", "", "", "", "", "合成借出", "CNY", "", "", "", "",
        ]
        loan_with_member = list(loan_no_member)
        loan_with_member[11] = "示例联系人"
        no_members_ctx = dict(ctx_fixture)
        no_members_ctx.pop("members")
        no_members_path = os.path.join(tmp, "no-members.json")
        _write_context(no_members_path, no_members_ctx)
        loan_no_member_path = os.path.join(tmp, "loan-no-member.csv")
        with open(loan_no_member_path, "wb") as handle:
            handle.write(
                ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, [loan_no_member], include_bom=True)
            )
        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [loan_no_member_path, "--ledger-context", no_members_path, "--json"],
        )
        _assert(rc == 0 and json.loads(out)["ok"] is True, "loan without counterparty may omit members")
        loan_with_member_path = os.path.join(tmp, "loan-with-member.csv")
        with open(loan_with_member_path, "wb") as handle:
            handle.write(
                ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, [loan_with_member], include_bom=True)
            )
        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [loan_with_member_path, "--ledger-context", no_members_path, "--json"],
        )
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_incomplete", "missing members key must fail")
        for members_value, expected_code, expected_rc in (
            ([], "member_missing", 1),
            (["示例联系人", "示例联系人"], "member_ambiguous", 1),
        ):
            member_ctx = dict(ctx_fixture)
            member_ctx["members"] = members_value
            member_path = os.path.join(tmp, "members-%d.json" % expected_rc + str(len(members_value)))
            _write_context(member_path, member_ctx)
            rc, out, err = _run_cli(
                validate_ledger_table.main,
                [loan_with_member_path, "--ledger-context", member_path, "--json"],
            )
            _assert(rc == expected_rc, "member context expected rc %d" % expected_rc)
            payload = json.loads(out)
            codes = [e["code"] for e in payload["errors"]]
            _assert(expected_code in codes, "expected %s in %s" % (expected_code, codes))

        # Currency rows only fail when referenced, with stable codes.
        def _currency_ctx(currency_code, **overrides):
            obj = {
                "schema": "rstar-book-context.v1",
                "base_currency": "CNY",
                "currencies": [
                    {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
                    {"code": currency_code, "name": "外币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
                ],
                "accounts": ["示例银行卡"],
                "members": [],
                "groups": {"支出": {"餐饮": ["咖啡"]}},
            }
            for entry in obj["currencies"]:
                if entry["code"] == currency_code:
                    entry.update(overrides)
            return obj

        def _foreign_row(currency_code):
            row = _strict_sample_row(currency=currency_code)
            row[16] = "10.00"
            row[17] = "7123"
            return row

        for overrides, expected_code in (
            ({"enabled": False}, "currency_disabled"),
            ({"deleted": True}, "currency_unknown"),
            ({"decimals_unknown": True}, "currency_decimals_unsupported"),
            ({"decimals": 3}, "currency_decimals_unsupported"),
        ):
            cur_ctx_path = os.path.join(tmp, "cur-%s.json" % expected_code)
            _write_context(cur_ctx_path, _currency_ctx("USD", **overrides))
            cur_ledger = os.path.join(tmp, "cur-%s.csv" % expected_code)
            with open(cur_ledger, "wb") as handle:
                handle.write(
                    ledger_common.write_csv_bytes(
                        ledger_common.STANDARD_HEADERS,
                        [_foreign_row("USD")],
                        include_bom=True,
                    )
                )
            rc, out, err = _run_cli(
                validate_ledger_table.main,
                [cur_ledger, "--ledger-context", cur_ctx_path, "--json"],
            )
            _assert(rc == 1, "currency case %s must fail row validation" % expected_code)
            codes = [e["code"] for e in json.loads(out)["errors"]]
            _assert(expected_code in codes, "currency case expected %s, got %s" % (expected_code, codes))
        unknown_row = _foreign_row("USD")
        cur_ledger = os.path.join(tmp, "cur-unknown.csv")
        with open(cur_ledger, "wb") as handle:
            handle.write(
                ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, [unknown_row], include_bom=True)
            )
        cur_ctx_path = os.path.join(tmp, "cur-no-usd.json")
        _write_context(cur_ctx_path, {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [
                {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            ],
            "accounts": ["示例银行卡"],
            "members": [],
            "groups": {"支出": {"餐饮": ["咖啡"]}},
        })
        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [cur_ledger, "--ledger-context", cur_ctx_path, "--json"],
        )
        _assert(rc == 1 and "currency_unknown" in [e["code"] for e in json.loads(out)["errors"]], "unknown currency code mismatch")

        # Unused special currencies are allowed in context.
        unused_ctx_path = os.path.join(tmp, "unused-special.json")
        unused_ctx = _currency_ctx("KWD", decimals=3, enabled=False)
        _write_context(unused_ctx_path, unused_ctx)
        cny_ledger = os.path.join(tmp, "cny-only.csv")
        with open(cny_ledger, "wb") as handle:
            handle.write(
                ledger_common.write_csv_bytes(
                    ledger_common.STANDARD_HEADERS,
                    [_strict_sample_row()],
                    include_bom=True,
                )
            )
        rc, out, err = _run_cli(
            validate_ledger_table.main,
            [cny_ledger, "--ledger-context", unused_ctx_path, "--json"],
        )
        _assert(rc == 0 and json.loads(out)["ok"] is True, "unused special currencies must not fail")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 12


def test_make_book_context():
    tmp = tempfile.mkdtemp(prefix="rstar-wizard-selftest-")
    try:
        out_path = os.path.join(tmp, "ctx.json")
        wizard_input = "\n".join([
            "CNY",
            "2",
            "人民币",
            "USD,美元,2,true,false,false",
            "",
            "示例银行卡",
            "示例现金",
            "",
            "支出,餐饮,咖啡;正餐",
            "收入,薪资,工资",
            "",
            "示例联系人",
            "",
        ]) + "\n"
        rc, out, err = _run_cli(make_book_context.main, ["--out", out_path], stdin_text=wizard_input)
        _assert(rc == 0, "wizard failed: %s %s" % (out, err))
        _assert(
            out.endswith('{"ok":true,"mode":"strict_context","deliverable":true,"out":"ctx.json"}\n'),
            "wizard success output mismatch: %r" % (out,),
        )
        ctx = ledger_common.load_strict_context(out_path)
        _assert(ctx["base_code"] == "CNY" and ctx["base_decimals"] == 2, "wizard base currency mismatch")
        _assert("USD" in ctx["currencies_by_code"], "wizard currency missing")
        _assert("示例银行卡" in ctx["accounts"] and "示例现金" in ctx["accounts"], "wizard accounts mismatch")
        _assert("咖啡" in ctx["categories_by_type_group"][(0, "餐饮")], "wizard category missing")
        _assert(ctx["members"].get("示例联系人") == 1, "wizard member missing")

        bad_out = os.path.join(tmp, "bad.json")
        rc, out, err = _run_cli(make_book_context.main, ["--out", bad_out], stdin_text="CNY\n3\n")
        _assert(rc == 1, "wizard invalid decimals must fail")
        _assert("decimals must be 0 or 2" in err, "wizard decimals error missing")
        _assert(not os.path.exists(bad_out), "wizard failure left an output file")

        dup_input = "\n".join([
            "CNY",
            "2",
            "人民币",
            "",
            "示例银行卡",
            "示例银行卡",
            "",
            "支出,餐饮",
            "",
            "",
        ]) + "\n"
        rc, out, err = _run_cli(make_book_context.main, ["--out", bad_out], stdin_text=dup_input)
        _assert(rc == 2, "wizard duplicate account must fail strict validation with exit 2")
        _assert("context_incomplete" in err, "wizard duplicate account error code missing")
        _assert(not os.path.exists(bad_out), "wizard strict failure left an output file")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 4


def test_safe_convert(layout):
    tmp = tempfile.mkdtemp(prefix="rstar-safeconvert-selftest-")
    try:
        ctx_obj = {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [
                {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
            ],
            "accounts": ["示例银行卡"],
            "members": [],
            "groups": {"支出": {"餐饮": ["咖啡"]}},
        }
        ctx_path = os.path.join(tmp, "context.json")
        _write_context(ctx_path, ctx_obj)
        with open(ctx_path, "rb") as handle:
            ctx_raw = handle.read()
        header = ["交易时间", "金额", "方向", "大类", "小类", "账户", "备注"]
        source_rows = [
            ["2026-08-15 10:30:00", "12.34", "支出", "餐饮", "咖啡", "银行卡", "合成一"],
            ["2026-08-15 11:00:00", "5.00", "支出", "餐饮", "咖啡", "银行卡", "合成二"],
            ["2026-08-15 12:00:00", "9.99", "支出", "餐饮", "咖啡", "银行卡", "跳过"],
        ]
        source_path = os.path.join(tmp, "input.csv")
        source_raw = ledger_common.write_csv_bytes(header, source_rows, include_bom=True)
        with open(source_path, "wb") as handle:
            handle.write(source_raw)

        target_columns = {}
        for name in ledger_common.STANDARD_HEADERS:
            target_columns[name] = None
        target_columns.update({
            "类型": "方向",
            "日期": "交易时间",
            "大类": "大类",
            "小类": "小类",
            "金额": "金额",
            "账户": "账户",
            "备注": "备注",
        })
        draft = {
            "schema": "rstar-mapping.v1",
            "mapping_id": "synthetic-mapping",
            "mapping_version": 1,
            "status": "draft",
            "source_format": "csv",
            "source_header_row": 1,
            "source_header_sha256": ledger_common.canonical_header_sha256(tuple(header)),
            "source_file_sha256": _sha256_bytes(source_raw),
            "context_sha256": _sha256_bytes(ctx_raw),
            "target_columns": target_columns,
            "constants": {},
            "ignored_columns": [],
            "enums": {
                "类型": {"支出": "支出", "收入": "收入"},
                "大类": {"餐饮": "餐饮"},
                "小类": {"咖啡": "咖啡"},
                "账户": {"银行卡": "示例银行卡"},
            },
            "amount_strategy": {"mode": "direct"},
            "date_strategy": {"mode": "standard"},
            "exclude_rules": [{"column": "备注", "equals": "跳过", "reason": "user_excluded"}],
            "ambiguities": [],
            "confirmations": [],
        }
        draft_path = os.path.join(tmp, "mapping.draft.json")
        _write_json_file(draft_path, draft)
        confirmed_path = os.path.join(tmp, "mapping.confirmed.json")
        out_path = os.path.join(tmp, "out", "standard.csv")
        receipt_dir = os.path.join(tmp, "receipts")

        # Draft mapping is rejected by run.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1, "draft mapping run must fail")
        _assert(_last_json_line(out)["errors"][0]["code"] == "mapping_not_confirmed", "draft mapping code mismatch")
        _assert(not os.path.exists(out_path), "draft mapping run left an output")
        _assert(not os.path.exists(receipt_dir), "draft mapping run left receipts")

        # Missing context is rejected with strict JSON.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", draft_path,
            "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_required", "safe_convert missing context mismatch")

        # Non-interactive preview is read-only and shows bindings, ambiguities and rows.
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path,
        ])
        _assert(rc == 0, "preview failed: %s %s" % (out, err))
        _assert("status: draft" in out and "ambiguities (0):" in out, "preview missing draft/ambiguity summary")
        _assert("source rows (first 20 of 3):" in out and "mapped output rows (first 20 of 2):" in out, "preview row summary mismatch")
        _assert(not os.path.exists(confirmed_path), "preview must not write confirmed mapping")

        # Confirm is interactive only; --yes is not accepted and abort writes nothing.
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text="CONFIRM\n")
        _assert(rc == 0, "confirm failed: %s %s" % (out, err))
        _assert(_last_json_line(out)["mapping_status"] == "confirmed", "confirm output missing confirmed status")
        _assert(os.path.isfile(confirmed_path), "confirmed mapping not written")

        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", os.path.join(tmp, "no.json"),
        ], stdin_text="no\n")
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "confirmation_aborted", "confirm abort mismatch")
        _assert(not os.path.exists(os.path.join(tmp, "no.json")), "confirm abort left an output")
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", os.path.join(tmp, "yes.json"), "--yes",
        ])
        _assert(rc == 2 and "unknown option --yes" in err, "confirm --yes must be rejected")
        _assert(not os.path.exists(os.path.join(tmp, "yes.json")), "confirm --yes left an output")

        # Run produces deterministic output and receipt; receipt does not alter output bytes.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "safe_convert run failed: %s %s" % (out, err))
        run_payload = json.loads(out)
        _assert(
            run_payload.get("ok") is True
            and run_payload.get("mode") == "strict_context"
            and run_payload.get("deliverable") is True
            and run_payload.get("command") == "run"
            and run_payload.get("verdict") == "ok",
            "run output shape mismatch: %s" % out,
        )
        _assert(
            run_payload.get("input_data_rows") == 3
            and run_payload.get("output_data_rows") == 2
            and run_payload.get("excluded_count") == 1,
            "run row conservation mismatch: %s" % out,
        )
        _assert(os.path.isfile(out_path), "run output missing")
        with open(out_path, "rb") as handle:
            output_raw = handle.read()
        _assert(_sha256_bytes(output_raw) == run_payload.get("output_sha256"), "run output hash mismatch")
        _assert(os.path.isfile(os.path.join(receipt_dir, "README")), "receipt README missing")
        run_dirs = [name for name in os.listdir(receipt_dir) if os.path.isdir(os.path.join(receipt_dir, name))]
        _assert(len(run_dirs) == 1, "expected one receipt run directory")
        run_dir = os.path.join(receipt_dir, run_dirs[0])
        receipt_path = os.path.join(run_dir, "rstar-artifact-receipt.v1.json")
        mapping_snapshot = os.path.join(run_dir, "rstar-mapping.v1.json")
        context_snapshot = os.path.join(run_dir, "book-context.v1.json")
        for path in (receipt_path, mapping_snapshot, context_snapshot):
            _assert(os.path.isfile(path), "receipt file missing: " + os.path.basename(path))
        with open(receipt_path, "rb") as handle:
            receipt_bytes = handle.read()
        receipt_obj = json.loads(receipt_bytes.decode("utf-8"))
        _assert(
            receipt_obj.get("verdict") == "ok"
            and receipt_obj.get("mode") == "strict_context"
            and receipt_obj.get("delivery") == "final"
            and receipt_obj.get("tool_version") == "2.0.0"
            and receipt_obj.get("input_data_rows") == 3
            and receipt_obj.get("output_data_rows") == 2
            and receipt_obj.get("excluded_count") == 1,
            "receipt fields mismatch",
        )

        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "verify failed: %s %s" % (out, err))
        verify_payload = json.loads(out)
        _assert(
            verify_payload.get("ok") is True
            and verify_payload.get("mode") == "strict_context"
            and verify_payload.get("deliverable") is True
            and verify_payload.get("command") == "verify"
            and verify_payload.get("verdict") == "ok"
            and verify_payload.get("output_sha256") == run_payload.get("output_sha256"),
            "verify output mismatch: %s" % out,
        )
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "second run failed")
        with open(out_path, "rb") as handle:
            _assert(handle.read() == output_raw, "repeated run output is not deterministic")
        with open(receipt_path, "rb") as handle:
            _assert(handle.read() == receipt_bytes, "repeated run receipt is not deterministic")

        # Tampered receipt, output, mapping and context must all fail verify.
        with open(receipt_path, "wb") as handle:
            handle.write(receipt_bytes.replace(b'"verdict":"ok"', b'"verdict":"no"', 1))
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1, "tampered receipt must fail verify")
        _assert(_last_json_line(out)["errors"][0]["code"] == "receipt_mismatch", "tampered receipt code mismatch")
        with open(receipt_path, "wb") as handle:
            handle.write(receipt_bytes)

        tampered_out = output_raw + b"\n"
        with open(out_path, "wb") as handle:
            handle.write(tampered_out)
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "artifact_mismatch", "tampered output must fail")
        with open(out_path, "wb") as handle:
            handle.write(output_raw)

        with open(confirmed_path, "rb") as handle:
            confirmed_raw = handle.read()
        with open(confirmed_path, "wb") as handle:
            handle.write(confirmed_raw + b" ")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1, "tampered mapping must fail verify")
        _assert(
            _last_json_line(out)["errors"][0]["code"] in (
                "receipt_snapshot_mismatch",
                "receipt_mismatch",
                "receipt_missing",
            ),
            "tampered mapping code mismatch: %s" % out,
        )
        with open(confirmed_path, "wb") as handle:
            handle.write(confirmed_raw)

        with open(ctx_path, "wb") as handle:
            handle.write(ctx_raw + b" ")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1, "tampered context must fail verify")
        _assert(_last_json_line(out)["errors"][0]["code"] == "mapping_context_mismatch", "tampered context code mismatch")
        with open(ctx_path, "wb") as handle:
            handle.write(ctx_raw)

        # Hand-written receipt with matching snapshots still fails byte compare.
        fake_receipt = receipt_bytes.replace(b'"verdict":"ok"', b'"verdict":"ok","extra":1', 1)
        with open(receipt_path, "wb") as handle:
            handle.write(fake_receipt)
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "receipt_mismatch", "hand-written receipt must fail")
        with open(receipt_path, "wb") as handle:
            handle.write(receipt_bytes)

        # No receipt / old CLI output without receipt must fail verify.
        empty_receipts = os.path.join(tmp, "empty-receipts")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", empty_receipts,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "receipt_missing", "missing receipt must fail")

        # Model-forged confirmation is rejected.
        forged = dict(draft)
        forged["status"] = "confirmed"
        forged["confirmations"] = [{
            "confirmed_by": "model",
            "method": "interactive_confirm",
            "draft_mapping_sha256": "0" * 64,
            "source_file_sha256": draft["source_file_sha256"],
            "source_header_sha256": draft["source_header_sha256"],
            "context_sha256": draft["context_sha256"],
            "ambiguity_resolutions": [],
        }]
        forged_path = os.path.join(tmp, "mapping.forged.json")
        _write_json_file(forged_path, forged)
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", forged_path,
            "--context", ctx_path, "--out", os.path.join(tmp, "forged-out.csv"),
            "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1, "forged confirmation must fail")
        _assert(_last_json_line(out)["errors"][0]["code"] == "mapping_confirmation_mismatch", "forged confirmation code mismatch")

        # Cleanup removes orphan staging/part files and keeps published receipts.
        orphan_dir = os.path.join(receipt_dir, "orphan-run")
        os.makedirs(orphan_dir)
        with open(os.path.join(orphan_dir, "garbage.txt"), "wb") as handle:
            handle.write(b"x")
        with open(os.path.join(receipt_dir, "leftover.part"), "wb") as handle:
            handle.write(b"x")
        staging_dir = os.path.join(receipt_dir, "staging")
        os.makedirs(staging_dir)
        with open(os.path.join(staging_dir, "old.part"), "wb") as handle:
            handle.write(b"x")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "cleanup run failed: %s %s" % (out, err))
        _assert(not os.path.exists(orphan_dir), "orphan receipt dir not cleaned")
        _assert(not os.path.exists(os.path.join(receipt_dir, "leftover.part")), "orphan part file not cleaned")
        _assert(not os.path.exists(staging_dir), "staging dir not cleaned")
        _assert(os.path.isfile(receipt_path), "cleanup removed valid receipt")
        _assert(os.path.isfile(out_path), "cleanup removed published output")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 14


def _read_csv_records(path):
    with open(path, "rb") as handle:
        raw = handle.read()
    text = raw.decode("utf-8-sig")
    return raw, list(csv.reader(io.StringIO(text, newline="")))


def _assert_ledger_error(fn, code, label):
    try:
        fn()
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == code, "%s: expected %s, got %s" % (label, code, exc.code))
        return
    raise TestFailure("%s: expected %s but call succeeded" % (label, code))


def _make_import_context(path, groups=None):
    obj = {
        "schema": "rstar-book-context.v1",
        "base_currency": "CNY",
        "currencies": [
            {"code": "CNY", "name": "人民币", "decimals": 2, "enabled": True, "deleted": False, "decimals_unknown": False},
        ],
        "accounts": ["示例银行卡"],
        "members": [],
        "groups": groups if groups is not None else {"支出": {"餐饮": ["咖啡"]}},
    }
    _write_json_file(path, obj)
    with open(path, "rb") as handle:
        return handle.read()


def _mapping_draft(source_header, source_raw, ctx_raw, bindings, amount_strategy, date_strategy):
    target_columns = {}
    for name in ledger_common.STANDARD_HEADERS:
        target_columns[name] = None
    for target, source in bindings.items():
        target_columns[target] = source
    return {
        "schema": "rstar-mapping.v1",
        "mapping_id": "synthetic-import-normalization",
        "mapping_version": 1,
        "status": "draft",
        "source_format": "csv",
        "source_header_row": 1,
        "source_header_sha256": ledger_common.canonical_header_sha256(tuple(source_header)),
        "source_file_sha256": _sha256_bytes(source_raw),
        "context_sha256": _sha256_bytes(ctx_raw),
        "target_columns": target_columns,
        "constants": {},
        "ignored_columns": [],
        "enums": {},
        "amount_strategy": amount_strategy,
        "date_strategy": date_strategy,
        "exclude_rules": [],
        "ambiguities": [],
        "confirmations": [],
    }


def _make_synthetic_xlsx(sheet_cells, styles_xml=None, date1904=False, rels_extra=b"", raw_sheet=None):
    rels = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        b'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        + rels_extra
        + b'</Relationships>'
    )
    wbpr = b'<workbookPr date1904="1"/>' if date1904 else b""
    wb = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        b'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        + wbpr
        + b'<sheets><sheet name="\xe8\xb4\xa6\xe5\x8d\x95" sheetId="1" r:id="rId1"/></sheets></workbook>'
    )
    if raw_sheet is not None:
        sheet = raw_sheet
    else:
        hdr_cells = "".join(
            '<c r="%s1" t="inlineStr"><is><t>%s</t></is></c>' % (ledger_common._col_letters(i), name)
            for i, name in enumerate(ledger_common.STANDARD_HEADERS)
        )
        sheet = (
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
            '<row r="1">' + hdr_cells + '</row><row r="2">' + sheet_cells + '</row>'
            '</sheetData></worksheet>'
        ).encode("utf-8")
    entries = [
        ("xl/workbook.xml", wb),
        ("xl/_rels/workbook.xml.rels", rels),
        ("xl/worksheets/sheet1.xml", sheet),
    ]
    if styles_xml is not None:
        entries.append(("xl/styles.xml", styles_xml))
    return _make_xlsx_with_entries(entries)


def test_import_source_normalization(layout):
    skill_dir = layout["skill_dir"]
    vec_path = os.path.join(skill_dir, "test-vectors", "import-normalization-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/import-normalization-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    _assert(data.get("schema") == "rstar-import-normalization-cases.v1", "import normalization vector schema mismatch")
    steps = 0

    # Encoding whitelist and strict failure without replacement.
    for case in data.get("encoding_cases", []):
        if case["kind"] == "text":
            raw = case["text"].encode(case["encoding"])
        else:
            raw = bytes.fromhex(case["hex"])
        if case.get("expect_code"):
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "encoding " + case["id"],
            )
        else:
            header, rows = ledger_common.read_csv_bytes(raw)
            _assert(len(rows) == case["expect_rows"], "encoding rows mismatch: " + case["id"])
            _assert(rows[0][1][2] == case["expect_remark"], "encoding remark mismatch: " + case["id"])
        steps += 1

    # Shared date normalization and ambiguity signals.
    for case in data.get("date_cases", []):
        text, status = ledger_common.normalize_source_datetime(case["raw"])
        _assert(status == case["expect_status"], "date case %s status=%s" % (case["id"], status))
        if status == "ok":
            _assert(text == case["expect_text"], "date case %s text=%r" % (case["id"], text))
        steps += 1

    # Exact Excel serial conversion without float.
    for case in data.get("serial_cases", []):
        text, error_code = ledger_common.excel_serial_to_datetime_text(
            case["raw"], date1904=case.get("date1904", False)
        )
        if case.get("expect_error"):
            _assert(error_code == case["expect_error"], "serial case %s code=%s" % (case["id"], error_code))
        else:
            _assert(error_code is None and text == case["expect_text"], "serial case %s text=%r" % (case["id"], text))
        steps += 1

    # Amount normalization is explicit and preserves unconfirmed thousands/signs.
    for case in data.get("amount_cases", []):
        value = ledger_common.normalize_amount_text(
            case["raw"], case.get("strip_symbols", []), case.get("strip_thousands", False)
        )
        _assert(value == case["expect_text"], "amount case %s got %r" % (case["id"], value))
        steps += 1

    # Invalid thousands grouping is preserved and fails strict decimal parsing.
    for case in data.get("invalid_amount_cases", []):
        normalized = ledger_common.normalize_amount_text(
            case["raw"], case.get("strip_symbols", []), case.get("strip_thousands", False)
        )
        _assert(normalized == case["expect_normalized"], "invalid amount case %s normalized=%r" % (case["id"], normalized))
        _cents, error_code = ledger_common.parse_decimal_cents(normalized, 2)
        _assert(error_code == case["expect_code"], "invalid amount case %s code=%s" % (case["id"], error_code))
        steps += 1

    for name, expected in data.get("limit_constants", {}).items():
        _assert(getattr(ledger_common, name) == expected, "limit constant mismatch: " + name)
        steps += 1

    # CSV field and row byte limits.
    _assert_ledger_error(
        lambda: ledger_common.read_csv_bytes(b"a" * (ledger_common.MAX_FIELD_BYTES + 1)),
        "field_too_large",
        "csv field limit",
    )
    steps += 1
    header_line = ",".join(ledger_common.STANDARD_HEADERS)
    big_row = ",".join(["a" * 900000] * 5)
    _assert_ledger_error(
        lambda: ledger_common.read_csv_bytes((header_line + "\n" + big_row + "\n").encode("utf-8")),
        "row_too_large",
        "csv row limit",
    )
    steps += 1

    # Raw CSV record byte counting, wide-record rejection and quoted comma parsing.
    csv_cases = data.get("csv_negative_cases", [])
    _assert(len(csv_cases) >= 3, "expected at least 3 CSV limit vectors")
    for case in csv_cases:
        kind = case["kind"]
        if kind == "comma_overlong":
            raw = (header_line + "\n").encode("utf-8") + b"a" + b"," * ledger_common.MAX_ROW_BYTES
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv " + case["id"],
            )
        elif kind == "empty_fields_wide":
            wide = "," * ledger_common.MAX_COLS_SCAN
            raw = (header_line + "\n" + wide + "\n").encode("utf-8")
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv " + case["id"],
            )
        elif kind == "quoted_commas_ok":
            quoted = '"' + ("," * 300) + '",tail'
            raw = ("a,b\n" + quoted + "\n").encode("utf-8")
            parsed_header, parsed_rows = ledger_common.read_csv_bytes(raw)
            _assert(
                parsed_header == ("a", "b")
                and len(parsed_rows) == 1
                and len(parsed_rows[0][1]) == case["expect_columns"]
                and parsed_rows[0][1][0] == "," * 300,
                "csv quoted commas case mismatch: " + case["id"],
            )
        else:
            raise TestFailure("unknown csv negative vector kind: " + kind)
        steps += 1

    # Missing-items inventory row semantics: skip other row-level errors,
    # enforce members key, and surface duplicate reference ambiguity.
    inventory_cases = data.get("missing_item_cases", [])
    _assert(len(inventory_cases) >= 4, "expected at least 4 missing-item vector cases")

    def _std_row(row_type, group, category, amount, account, currency, member="", orig="", rate=""):
        row = [
            row_type, "2026-08-15 10:00:00", group, category, amount, account,
            "", "", "", "", "", member, "", currency, "", "", orig, rate,
        ]
        return row

    for case in inventory_cases:
        kind = case["kind"]
        currencies = case.get("context_currencies", ["CNY"])
        ctx_obj = {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [
                {
                    "code": code,
                    "name": "合成" + code,
                    "decimals": 2,
                    "enabled": True,
                    "deleted": False,
                    "decimals_unknown": False,
                }
                for code in currencies
            ],
            "accounts": ["示例银行卡"],
            "groups": {"支出": {"餐饮": ["咖啡"]}, "借贷": {"借出": ["借出"]}},
        }
        if kind == "duplicate_member":
            ctx_obj["members"] = [case["member"], case["member"]]
        elif kind == "missing_members_context":
            pass
        else:
            ctx_obj["members"] = []
        ctx_obj_ctx = ledger_common.validate_strict_context(ctx_obj)
        if kind == "supported_missing_currency":
            row = _std_row("支出", "缺大类", "缺小类", "1.00", "缺账户", case["currency"])
            inventory = ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, [(2, row)], ctx_obj_ctx)
            kinds = set(item["kind"] for item in inventory["missing_items"])
            _assert(
                ("currency" in kinds) == case["expect_currency_listed"]
                and ("account" in kinds) == case["expect_account_listed"],
                "missing item supported currency mismatch: " + case["id"],
            )
        elif kind == "snapshot_missing_orig_rate":
            row = _std_row("支出", "餐饮", "咖啡", "1.00", "缺账户", case["currency"])
            inventory = ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, [(2, row)], ctx_obj_ctx)
            _assert(inventory["total_count"] == case["expect_total"], "missing item snapshot skip mismatch: " + case["id"])
        elif kind == "unknown_currency":
            row = _std_row("支出", "餐饮", "咖啡", "1.00", "缺账户", case["currency"])
            inventory = ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, [(2, row)], ctx_obj_ctx)
            _assert(inventory["total_count"] == case["expect_total"], "missing item unknown currency skip mismatch: " + case["id"])
        elif kind == "duplicate_member":
            row = _std_row("借贷", "借出", "借出", "1.00", "示例银行卡", "CNY", member=case["member"])
            inventory = ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, [(2, row)], ctx_obj_ctx)
            _assert(inventory["total_count"] == 1, "duplicate member inventory count mismatch")
            item = inventory["missing_items"][0]
            _assert(
                item["kind"] == "member"
                and item["name"] == case["member"]
                and item["ambiguous"] is case["expect_ambiguous"]
                and item["candidates"] == [case["member"]] * case["expect_candidates"],
                "duplicate member inventory ambiguity mismatch: %s" % item,
            )
        elif kind == "missing_members_context":
            row = _std_row("借贷", "借出", "借出", "1.00", "示例银行卡", "CNY", member=case["member"])
            try:
                ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, [(2, row)], ctx_obj_ctx)
            except ledger_common.LedgerIOError as exc:
                _assert(exc.code == case["expect_code"], "missing members error code mismatch: " + exc.code)
            else:
                raise TestFailure("missing members context should raise context_incomplete")
        else:
            raise TestFailure("unknown missing-item vector kind: " + kind)
        steps += 1

    # Synthetic XLSX numeric date styles and malicious container/XML checks.
    styles_date = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        b'<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="14"/></cellXfs></styleSheet>'
    )
    styles_custom = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        b'<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts>'
        b'<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="164"/></cellXfs></styleSheet>'
    )
    styles_plain = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        b'<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="0"/></cellXfs></styleSheet>'
    )
    date_cells = (
        '<c r="A2" t="inlineStr"><is><t>支出</t></is></c>'
        '<c r="B2" s="1"><v>46249.4375</v></c>'
        '<c r="C2" t="inlineStr"><is><t>餐饮</t></is></c>'
        '<c r="F2" t="inlineStr"><is><t>示例银行卡</t></is></c>'
    )
    for label, styles in (("builtin-date-style", styles_date), ("custom-date-style", styles_custom)):
        payload = _make_synthetic_xlsx(date_cells, styles_xml=styles)
        _sheet, _header, rows, legacy = ledger_common.read_xlsx_bytes(payload)
        _assert(not legacy and rows[0][1][1] == "2026-08-15 10:30:00", label + " mismatch")
        steps += 1
    plain_payload = _make_synthetic_xlsx(
        '<c r="A2" t="inlineStr"><is><t>支出</t></is></c><c r="B2" s="1"><v>12.34</v></c>',
        styles_xml=styles_plain,
    )
    _sheet, _header, rows, _legacy = ledger_common.read_xlsx_bytes(plain_payload)
    _assert(rows[0][1][1] == "12.34", "non-date numeric cell changed")
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_synthetic_xlsx(
                '<c r="A2" t="inlineStr"><is><t>支出</t></is></c><c r="B2" s="1"><v>60</v></c>',
                styles_xml=styles_date,
            )
        ),
        "invalid_date",
        "xlsx serial 60",
    )
    steps += 1
    date1904_payload = _make_synthetic_xlsx(
        '<c r="A2" t="inlineStr"><is><t>支出</t></is></c><c r="B2" s="1"><v>1</v></c>',
        styles_xml=styles_date,
        date1904=True,
    )
    _sheet, _header, rows, _legacy = ledger_common.read_xlsx_bytes(date1904_payload)
    _assert(rows[0][1][1] == "1904-01-02 00:00:00", "xlsx date1904 mismatch")
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_synthetic_xlsx('<c r="A2"><f>1+1</f><v>2</v></c>')
        ),
        "formula_not_allowed",
        "xlsx formula",
    )
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_synthetic_xlsx(date_cells, styles_xml=styles_date, raw_sheet=b'<!DOCTYPE x [<!ENTITY a "b">]><worksheet/>')
        ),
        "xml_dtd_forbidden",
        "xlsx dtd",
    )
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_xlsx_with_entries([
                ("xl/workbook.xml", b"<x/>"),
                ("../evil.xml", b"<x/>"),
                ("xl/_rels/workbook.xml.rels", b"<Relationships/>"),
            ])
        ),
        "unsafe_zip_path",
        "xlsx traversal",
    )
    steps += 1
    rels_extra = (
        b'<Relationship Id="rId9" Type="x" Target="https://example.invalid/a" TargetMode="External"/>'
    )
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(_make_synthetic_xlsx(date_cells, styles_xml=styles_date, rels_extra=rels_extra)),
        "external_link_forbidden",
        "xlsx external link",
    )
    steps += 1
    normal_pairs = _zip_pairs(_make_synthetic_xlsx(date_cells, styles_xml=styles_date))
    dup_payload = _zip_bytes_from_pairs(normal_pairs + [("xl/workbook.xml", normal_pairs[0][1])])
    _assert_ledger_error(lambda: ledger_common.read_xlsx_bytes(dup_payload), "duplicate_zip_entry", "xlsx duplicate entry")
    steps += 1
    many_payload = _zip_bytes_from_pairs(
        normal_pairs + [("junk-%d" % i, b"x") for i in range(ledger_common.MAX_XLSX_ZIP_ENTRIES + 1)]
    )
    _assert_ledger_error(lambda: ledger_common.read_xlsx_bytes(many_payload), "xlsx_too_many_entries", "xlsx entries limit")
    steps += 1
    symlink_buf = io.BytesIO()
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        with zipfile.ZipFile(symlink_buf, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, body in normal_pairs:
                archive.writestr(name, body)
            info = zipfile.ZipInfo("xl/link", date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o120777 << 16
            archive.writestr(info, b"target")
    _assert_ledger_error(lambda: ledger_common.read_xlsx_bytes(symlink_buf.getvalue()), "unsafe_zip_entry", "xlsx symlink")
    steps += 1
    compressed_buf = io.BytesIO()
    with zipfile.ZipFile(compressed_buf, "w", compression=zipfile.ZIP_BZIP2) as archive:
        archive.writestr("xl/workbook.xml", b"<x/>")
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(compressed_buf.getvalue()),
        "unsupported_compression",
        "xlsx unsupported compression",
    )
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"x" * 16),
        "encrypted_file",
        "xlsx OLE encrypted",
    )
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_synthetic_xlsx(
                '<c r="A2" t="inlineStr"><is><t>' + ("a" * (ledger_common.MAX_FIELD_BYTES + 8)) + '</t></is></c>'
            )
        ),
        "field_too_large",
        "xlsx field limit",
    )
    steps += 1
    _assert_ledger_error(
        lambda: ledger_common.read_xlsx_bytes(
            _make_synthetic_xlsx(
                "".join(
                    '<c r="%s2" t="inlineStr"><is><t>%s</t></is></c>'
                    % (ledger_common._col_letters(i), "a" * 900000)
                    for i in range(5)
                )
            )
        ),
        "row_too_large",
        "xlsx row limit",
    )
    steps += 1

    # Encrypted ZIP flag check uses a real temporary file.
    tmp = tempfile.mkdtemp(prefix="rstar-normalization-selftest-")
    try:
        enc_path = os.path.join(tmp, "flagged.xlsx")
        with open(enc_path, "wb") as handle:
            handle.write(_make_synthetic_xlsx(date_cells, styles_xml=styles_date))
        _set_zip_encrypted_flag(enc_path)
        with open(enc_path, "rb") as handle:
            flagged_raw = handle.read()
        _assert_ledger_error(
            lambda: ledger_common.read_xlsx_bytes(flagged_raw),
            "encrypted_zip",
            "xlsx encrypted zip flag",
        )
        steps += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    # Legacy CSV adapter normalizes dates/amounts and asks for confirmation on ambiguity.
    tmp = tempfile.mkdtemp(prefix="rstar-adapter-normalization-selftest-")
    try:
        ctx_path = os.path.join(tmp, "context.json")
        ctx_raw = _make_import_context(ctx_path)
        ledger_ctx = ledger_common.parse_strict_context_bytes(ctx_raw)
        v4_header = list(ledger_common.LEGACY_CSV_V4_HEADER)
        v4_row = [
            "支出", "2026/8/15 10:30", "餐饮", "咖啡", "￥1,234.50", "示例银行卡", "", "", "合成", "", "CNY", "", "", "",
        ]
        v4_bytes = ledger_common.write_csv_bytes(v4_header, [v4_row], include_bom=True)
        v4_path = os.path.join(tmp, "legacy-v4.csv")
        with open(v4_path, "wb") as handle:
            handle.write(v4_bytes)
        state = convert_rstar_legacy_csv.load_source(v4_path, v4_bytes, ctx_raw, ledger_ctx, None)
        result = convert_rstar_legacy_csv.convert(state, ledger_ctx, [])
        _assert(
            result["rows"][0][1] == "2026-08-15 10:30:00" and result["rows"][0][4] == "1234.50",
            "legacy CSV normalization mismatch: %s" % (result["rows"][0],),
        )
        steps += 1
        bad_date_bytes = ledger_common.write_csv_bytes(
            v4_header,
            [["支出", "2026-08-15", "餐饮", "咖啡", "12.34", "示例银行卡", "", "", "合成敏感备注", "", "CNY", "", "", ""]],
            include_bom=True,
        )
        bad_date_path = os.path.join(tmp, "legacy-v4-ambiguous.csv")
        with open(bad_date_path, "wb") as handle:
            handle.write(bad_date_bytes)
        ambiguous_out = os.path.join(tmp, "legacy-v4-ambiguous.confirmed.json")
        rc, out, err = _run_cli(
            convert_rstar_legacy_csv.main,
            ["confirm", "--source", bad_date_path, "--context", ctx_path, "--out", ambiguous_out],
            stdin_text="CONFIRM\n",
        )
        _assert(rc == 1, "legacy ambiguous date confirm should fail")
        _assert(_last_json_line(out)["errors"][0]["code"] == "needs_user_confirmation", "legacy ambiguous date code mismatch")
        error_payload_text = json.dumps(_last_json_line(out), ensure_ascii=False)
        _assert(
            "2026-08-15" not in error_payload_text and "合成敏感备注" not in error_payload_text,
            "legacy ambiguous date error leaked source text",
        )
        _assert(not os.path.exists(ambiguous_out), "legacy ambiguous date left confirmed output")
        steps += 1

        # Legacy six-sheet XLSX normalizes numeric date cells with date style.
        fixture_path = os.path.join(layout["examples_dir"], "legacy-fixtures", "rstar-legacy-6sheet.xlsx")
        with open(fixture_path, "rb") as handle:
            fixture_raw = handle.read()
        pairs = _zip_pairs(fixture_raw)
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(
                body,
                '<c r="A2" t="inlineStr"><is><t xml:space="preserve">2026-08-15 10:30</t></is></c>'.encode("utf-8"),
                '<c r="A2" s="1"><v>46249.4375</v></c>'.encode("utf-8"),
            ),
        )
        pairs.append(("xl/styles.xml", styles_date))
        mutated_xlsx = _zip_bytes_from_pairs(pairs)
        xlsx_path = os.path.join(tmp, "legacy-6sheet-numeric-date.xlsx")
        with open(xlsx_path, "wb") as handle:
            handle.write(mutated_xlsx)
        state = convert_rstar_legacy_xlsx.load_source(xlsx_path, mutated_xlsx, ctx_raw, ledger_ctx, None)
        result = convert_rstar_legacy_xlsx.convert(state, ledger_ctx, [])
        _assert(result["rows"][0][1] == "2026-08-15 10:30:00", "legacy XLSX numeric date normalization mismatch")
        steps += 1

        # Legacy CSV invalid thousands grouping is preserved and fails strict validation.
        for raw_amount in ("1,23", "12,34.56", "1,2,3"):
            _assert(
                convert_rstar_legacy_csv._clean_amount(raw_amount) == raw_amount,
                "legacy CSV invalid thousands was silently cleaned: " + raw_amount,
            )
            try:
                convert_rstar_legacy_csv._ensure_amounts_equal(raw_amount, raw_amount, 2)
            except ledger_common.LedgerIOError as exc:
                _assert(exc.code == "adapter_row_invalid", "legacy invalid thousands code mismatch")
            else:
                raise TestFailure("legacy invalid thousands should fail adapter row parse: " + raw_amount)
        steps += 1
        bad_amount_row = [
            "支出", "2026/8/15 10:30", "餐饮", "咖啡", "1,23", "示例银行卡", "", "", "合成", "", "CNY", "", "", "",
        ]
        bad_amount_bytes = ledger_common.write_csv_bytes(v4_header, [bad_amount_row], include_bom=True)
        bad_amount_path = os.path.join(tmp, "legacy-v4-invalid-thousands.csv")
        with open(bad_amount_path, "wb") as handle:
            handle.write(bad_amount_bytes)
        bad_amount_out = os.path.join(tmp, "legacy-v4-invalid-thousands.confirmed.json")
        rc, out, err = _run_cli(
            convert_rstar_legacy_csv.main,
            ["confirm", "--source", bad_amount_path, "--context", ctx_path, "--out", bad_amount_out],
            stdin_text="CONFIRM\n",
        )
        _assert(rc == 1, "legacy invalid thousands confirm should fail")
        _assert(
            _last_json_line(out)["errors"][0]["code"] == "amount_invalid",
            "legacy invalid thousands confirm code mismatch",
        )
        _assert(not os.path.exists(bad_amount_out), "legacy invalid thousands left confirmed output")
        steps += 1

        # Legacy six-sheet XLSX OLE/encrypted workbook gets encrypted_file + plaintext export hint.
        ole_cases = data.get("legacy_ole_cases", [])
        _assert(len(ole_cases) >= 1, "expected at least 1 legacy OLE vector case")
        for ole_case in ole_cases:
            ole_raw = bytes.fromhex(ole_case["hex"]) + b"x" * 16
            ole_path = os.path.join(tmp, "legacy-ole.xlsx")
            with open(ole_path, "wb") as handle:
                handle.write(ole_raw)
            for label, fn in (
                ("xlsx-reader", lambda: ledger_common.read_xlsx_bytes(ole_raw)),
                (
                    "legacy-adapter",
                    lambda: convert_rstar_legacy_xlsx.load_source(ole_path, ole_raw, ctx_raw, ledger_ctx, None),
                ),
            ):
                try:
                    fn()
                except ledger_common.LedgerIOError as exc:
                    _assert(
                        exc.code == ole_case["expect_code"]
                        and ole_case["expect_detail_contains"] in exc.detail,
                        "legacy OLE %s code/detail mismatch: %s %s" % (label, exc.code, exc.detail),
                    )
                else:
                    raise TestFailure("legacy OLE %s should fail encrypted_file" % label)
            rc, out, err = _run_cli(convert_rstar_legacy_xlsx.main, [
                "preview", "--source", ole_path, "--context", ctx_path,
            ])
            _assert(rc == 1, "legacy OLE preview should fail rc 1")
            payload = _last_json_line(out)
            _assert(
                payload["errors"][0]["code"] == ole_case["expect_code"]
                and ole_case["expect_detail_contains"] in payload["errors"][0]["detail"],
                "legacy OLE preview code/detail mismatch",
            )
            steps += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return steps


def test_missing_items_and_mapping_normalization(layout):
    tmp = tempfile.mkdtemp(prefix="rstar-missing-items-selftest-")
    steps = 0
    try:
        # 1) Auto date + signed amount cleaning runs end-to-end to strict output.
        ctx_path = os.path.join(tmp, "ctx.json")
        ctx_raw = _make_import_context(
            ctx_path,
            {"支出": {"餐饮": ["咖啡"]}, "收入": {"餐饮": ["咖啡"]}},
        )
        source_header = ["类型", "日期", "金额", "大类", "小类", "账户", "备注"]
        source_rows = [
            ["收入", "2026/8/5 9:05", "￥１，２３４．５０", "餐饮", "咖啡", "示例银行卡", "合成 A"],
            ["收入", "2026年8月6日 10时05分", "－５．００", "餐饮", "咖啡", "示例银行卡", "合成 B"],
        ]
        source_raw = ledger_common.write_csv_bytes(source_header, source_rows, include_bom=True)
        source_path = os.path.join(tmp, "auto.csv")
        with open(source_path, "wb") as handle:
            handle.write(source_raw)
        bindings = {
            "类型": "类型",
            "日期": "日期",
            "大类": "大类",
            "小类": "小类",
            "金额": "金额",
            "账户": "账户",
            "备注": "备注",
        }
        draft = _mapping_draft(
            source_header,
            source_raw,
            ctx_raw,
            bindings,
            {"mode": "signed", "negative_type": "支出", "positive_type": "收入", "strip_symbols": ["￥"], "strip_thousands": True},
            {"mode": "auto"},
        )
        draft_path = os.path.join(tmp, "auto.mapping.draft.json")
        _write_json_file(draft_path, draft)
        confirmed_path = os.path.join(tmp, "auto.mapping.confirmed.json")
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text="CONFIRM\n")
        _assert(rc == 0, "auto mapping confirm failed: %s %s" % (out, err))
        out_csv = os.path.join(tmp, "auto.out.csv")
        receipt_dir = os.path.join(tmp, "receipts")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_csv, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "auto mapping run failed: %s %s" % (out, err))
        run_payload = json.loads(out)
        _assert(
            run_payload.get("ok") is True
            and run_payload.get("mode") == "strict_context"
            and run_payload.get("deliverable") is True
            and run_payload.get("verdict") == "ok"
            and run_payload.get("input_data_rows") == 2
            and run_payload.get("output_data_rows") == 2,
            "auto mapping run output shape mismatch: %s" % out,
        )
        _assert("合成" not in out and str(tmp) not in out, "auto mapping run output leaked source/path")
        rc, out, err = _run_cli(validate_ledger_table.main, [
            out_csv, "--ledger-context", ctx_path, "--json",
        ])
        _assert(rc == 0, "normalized output validation failed: %s %s" % (out, err))
        _assert(
            out == '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":2,"total_errors":0,"truncated":false,"errors":[]}\n',
            "normalized output exact JSON mismatch: %r" % out,
        )
        with open(out_csv, "rb") as handle:
            output_raw = handle.read()
        out_header, out_rows = ledger_common.read_csv_bytes(output_raw)
        _assert(out_header == ledger_common.STANDARD_HEADERS, "normalized output header mismatch")
        _assert(b"h1:" not in output_raw, "v1 normalized output must not contain h1 keys")
        cells_a = out_rows[0][1]
        cells_b = out_rows[1][1]
        _assert(
            cells_a[0] == "收入" and cells_a[1] == "2026-08-05 09:05:00" and cells_a[4] == "1234.50",
            "auto mapping row A mismatch: %s" % cells_a,
        )
        _assert(
            cells_b[0] == "支出" and cells_b[1] == "2026-08-06 10:05:00" and cells_b[4] == "5.00",
            "auto mapping row B mismatch: %s" % cells_b,
        )
        steps += 1
        receipt_files = []
        for dirpath, _dirnames, filenames in os.walk(receipt_dir):
            for name in filenames:
                if name == "rstar-artifact-receipt.v1.json":
                    receipt_files.append(os.path.join(dirpath, name))
        _assert(len(receipt_files) == 1, "expected one normalized receipt")
        with open(receipt_files[0], "r", encoding="utf-8") as handle:
            receipt = json.load(handle)
        _assert(
            receipt.get("verdict") == "ok" and receipt.get("mode") == "strict_context",
            "normalized receipt verdict mismatch",
        )
        with open(receipt_files[0], "rb") as handle:
            receipt_raw = handle.read()
        _assert(b"h1:" not in receipt_raw and str(tmp).encode("utf-8") not in receipt_raw, "receipt leaked path/h1")
        steps += 1

        # 2) Ambiguous auto date asks the user instead of guessing a default time.
        amb_header = ["类型", "日期", "金额", "大类", "小类", "账户", "备注"]
        amb_rows = [["支出", "2026-08-15", "88.88", "餐饮", "咖啡", "示例银行卡", "合成敏感备注"]]
        amb_raw = ledger_common.write_csv_bytes(amb_header, amb_rows, include_bom=True)
        amb_path = os.path.join(tmp, "ambiguous.csv")
        with open(amb_path, "wb") as handle:
            handle.write(amb_raw)
        amb_draft = _mapping_draft(
            amb_header,
            amb_raw,
            ctx_raw,
            bindings,
            {"mode": "direct"},
            {"mode": "auto"},
        )
        amb_mapping_path = os.path.join(tmp, "ambiguous.mapping.draft.json")
        _write_json_file(amb_mapping_path, amb_draft)
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", amb_path, "--mapping", amb_mapping_path, "--context", ctx_path,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "needs_user_confirmation", "ambiguous auto date mismatch")
        _assert("2026-08-15" not in out and "88.88" not in out and "合成敏感备注" not in out, "ambiguous error leaked source text")
        steps += 1

        # 3) Missing-item inventory lists names only in explicit local JSON; draft is accepted.
        inv_ctx_path = os.path.join(tmp, "inv-ctx.json")
        inv_ctx_raw = _make_import_context(
            inv_ctx_path,
            {"支出": {"餐饮": ["咖啡"]}, "借贷": {"借出": ["借出"]}},
        )
        inv_header = ["类型", "日期", "大类", "小类", "金额", "账户", "对方账户", "借贷对方", "币种", "备注"]
        inv_rows = [
            ["支出", "2026-08-15 10:00:00", "交通", "公交", "12.34", "缺账户", "", "", "USD", "合成一"],
            ["支出", "2026-08-15 10:01:00", "餐饮", "其他", "1.00", "示例银行卡", "", "", "CNY", "合成二"],
            ["支出", "2026-08-15 10:02:00", "交通", "其他", "2.00", "示例银行卡", "", "", "CNY", "合成三"],
            ["借贷", "2026-08-15 10:03:00", "借出", "借出", "3.00", "示例银行卡", "", "缺成员", "CNY", "合成四"],
            ["支出", "2026-13-40 10:04:00", "交通", "公交", "4.00", "坏行账户", "", "", "CNY", "合成坏行"],
        ]
        inv_source_raw = ledger_common.write_csv_bytes(inv_header, inv_rows, include_bom=True)
        inv_source_path = os.path.join(tmp, "missing.csv")
        with open(inv_source_path, "wb") as handle:
            handle.write(inv_source_raw)
        inv_bindings = {
            "类型": "类型",
            "日期": "日期",
            "大类": "大类",
            "小类": "小类",
            "金额": "金额",
            "账户": "账户",
            "对方账户": "对方账户",
            "借贷对方": "借贷对方",
            "币种": "币种",
            "备注": "备注",
        }
        inv_draft = _mapping_draft(
            inv_header,
            inv_source_raw,
            inv_ctx_raw,
            inv_bindings,
            {"mode": "direct"},
            {"mode": "standard"},
        )
        inv_draft["source_file_sha256"] = _sha256_bytes(inv_source_raw)
        inv_draft["context_sha256"] = _sha256_bytes(inv_ctx_raw)
        inv_mapping_path = os.path.join(tmp, "missing.mapping.draft.json")
        _write_json_file(inv_mapping_path, inv_draft)
        inv_out = os.path.join(tmp, "missing-items.json")
        entries_before = set(os.listdir(tmp))
        rc, out, err = _run_cli(safe_convert.main, [
            "missing-items", "--source", inv_source_path, "--mapping", inv_mapping_path,
            "--context", inv_ctx_path, "--out", inv_out,
        ])
        _assert(rc == 0, "missing-items command failed: %s %s" % (out, err))
        summary = json.loads(out)
        _assert(
            summary.get("ok") is True
            and summary.get("mode") == "strict_context"
            and summary.get("deliverable") is True
            and summary.get("command") == "missing-items"
            and summary.get("total_errors") == 0
            and summary.get("missing_item_count") == 7,
            "missing-items summary mismatch: %s" % out,
        )
        for leaked in ("缺账户", "交通", "公交", "缺成员", "坏行账户", "99.99", str(tmp)):
            _assert(leaked not in out, "missing-items summary leaked name/path: " + leaked)
        entries_after = set(os.listdir(tmp))
        _assert(entries_after - entries_before == {"missing-items.json"}, "missing-items command wrote unexpected files/receipts")
        with open(inv_out, "rb") as handle:
            inv_raw = handle.read()
        _assert(summary.get("output_sha256") == _sha256_bytes(inv_raw), "missing-items output hash mismatch")
        inventory = json.loads(inv_raw.decode("utf-8"))
        _assert(
            inventory.get("ok") is True
            and inventory.get("mode") == "strict_context"
            and inventory.get("deliverable") is True
            and inventory.get("command") == "missing-items"
            and inventory.get("total_errors") == 0
            and inventory.get("missing_item_count") == 7
            and inventory.get("missing_items_truncated") is False,
            "missing-items inventory shape mismatch",
        )
        _assert(len(inventory["missing_items"]) == 7, "missing-items list length mismatch")
        required_fields = set(json.load(open(
            os.path.join(layout["skill_dir"], "test-vectors", "import-normalization-cases.json"),
            "r",
            encoding="utf-8",
        )).get("missing_item_required_fields", []))
        _assert(required_fields, "missing-item required field vector missing")
        by_key = {}
        for item in inventory["missing_items"]:
            _assert(required_fields <= set(item.keys()), "missing item lacks required fields: %s" % sorted(item.keys()))
            _assert(item["ambiguous"] is False and item["candidates"] == [], "synthetic missing item must not be ambiguous")
            by_key[(item["kind"], item["name"], item["detail_type"], item["parent_group_name"])] = item
        _assert(("account", "缺账户", 0, "") in by_key, "missing account not listed")
        _assert(("group", "交通", 0, "") in by_key, "missing group not listed")
        _assert(("category", "公交", 0, "交通") in by_key, "missing category not listed")
        _assert(("category", "其他", 0, "餐饮") in by_key, "missing category under 餐饮 not listed")
        _assert(("category", "其他", 0, "交通") in by_key, "missing category under 交通 not listed")
        _assert(("member", "缺成员", 0, "") in by_key, "missing member not listed")
        _assert(("currency", "USD", 0, "") in by_key, "missing currency not listed")
        _assert(("account", "坏行账户", 0, "") not in by_key, "core-invalid row leaked into missing items")
        conflict_a = by_key[("category", "其他", 0, "餐饮")]
        conflict_b = by_key[("category", "其他", 0, "交通")]
        _assert(
            conflict_a["name_conflict"] is True
            and conflict_b["name_conflict"] is True
            and conflict_a["conflicting_parent_groups"] == ["交通", "餐饮"]
            and conflict_b["conflicting_parent_groups"] == ["交通", "餐饮"],
            "category name_conflict inventory mismatch",
        )
        json_currency = by_key[("currency", "USD", 0, "")]
        _assert(
            json_currency["suggested_actions"] == ["map_existing"] and json_currency["create_defaults"] is None,
            "currency item should only allow map_existing",
        )
        _assert(
            by_key[("account", "缺账户", 0, "")]["referenced_rows"] == [2]
            and by_key[("group", "交通", 0, "")]["referenced_rows"] == [2, 4],
            "missing item referenced rows mismatch",
        )
        steps += 1

        # Draft missing-items inventory also works without --out on stdout as explicit local JSON.
        rc, out, err = _run_cli(safe_convert.main, [
            "missing-items", "--source", inv_source_path, "--mapping", inv_mapping_path, "--context", inv_ctx_path,
        ])
        _assert(rc == 0, "stdout missing-items failed: %s %s" % (out, err))
        stdout_inventory = json.loads(out)
        _assert(
            stdout_inventory.get("ok") is True and len(stdout_inventory.get("missing_items", [])) == 7,
            "stdout missing-items inventory mismatch",
        )
        steps += 1

        # Preview/confirm enforce strict context validation just like run and write nothing on rejection.
        inv_confirmed = os.path.join(tmp, "missing.mapping.confirmed.json")
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", inv_source_path, "--mapping", inv_mapping_path, "--context", inv_ctx_path,
        ])
        _assert(rc == 1, "missing-items draft preview should be rejected: %s %s" % (out, err))
        _assert(
            _last_json_line(out)["errors"][0]["code"] == "group_missing",
            "missing-items draft preview code mismatch: %s" % out,
        )
        for leaked in ("缺账户", "交通", "公交", "其他", "缺成员", "12.34", str(tmp)):
            _assert(leaked not in out, "missing-items preview error leaked name/amount/path: " + leaked)
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", inv_source_path, "--mapping", inv_mapping_path,
            "--context", inv_ctx_path, "--out", inv_confirmed,
        ], stdin_text="CONFIRM\n")
        _assert(rc == 1, "missing-items draft confirm should be rejected: %s %s" % (out, err))
        _assert(
            _last_json_line(out)["errors"][0]["code"] == "group_missing",
            "missing-items draft confirm code mismatch: %s" % out,
        )
        _assert(not os.path.exists(inv_confirmed), "rejected missing-items confirm wrote confirmed mapping")
        for leaked in ("缺账户", "交通", "公交", "其他", "缺成员", "12.34", str(tmp)):
            _assert(leaked not in out, "missing-items confirm error leaked name/amount/path: " + leaked)
        steps += 1

        # A confirmed mapping still rejects missing items at run with no output or receipts.
        inv_confirmed_obj = json.loads(json.dumps(inv_draft))
        inv_confirmed_obj["status"] = "confirmed"
        inv_confirmed_obj["confirmations"] = [{
            "confirmed_by": "local_user",
            "method": "interactive_confirm",
            "draft_mapping_sha256": safe_convert._draft_mapping_sha256(inv_draft),
            "source_file_sha256": inv_draft["source_file_sha256"],
            "source_header_sha256": inv_draft["source_header_sha256"],
            "context_sha256": inv_draft["context_sha256"],
            "ambiguity_resolutions": [],
        }]
        _write_json_file(inv_confirmed, inv_confirmed_obj)
        bad_out = os.path.join(tmp, "should-not-exist.csv")
        bad_receipts = os.path.join(tmp, "missing-receipts")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", inv_source_path, "--mapping", inv_confirmed,
            "--context", inv_ctx_path, "--out", bad_out, "--receipt-dir", bad_receipts,
        ])
        _assert(rc == 1, "missing items run should be rejected")
        _assert(_last_json_line(out)["errors"][0]["code"] in ("group_missing", "account_missing"), "missing items run code mismatch")
        for leaked in ("缺账户", "交通", "公交", "其他", "缺成员", "12.34", str(tmp)):
            _assert(leaked not in out, "missing items run error leaked name/amount/path: " + leaked)
        _assert(not os.path.exists(bad_out) and not os.path.exists(bad_receipts), "missing items run left output/receipts")
        steps += 1

        # Preview/confirm also reject missing account/category/member and invalid amount/date.
        std_header = list(ledger_common.STANDARD_HEADERS)
        std_bindings = dict((name, name) for name in std_header)

        def _std_row_18(row_type, date_text, group, cat, amount, account, member="", currency="CNY"):
            row = [""] * len(ledger_common.STANDARD_HEADERS)
            row[0] = row_type
            row[1] = date_text
            row[2] = group
            row[3] = cat
            row[4] = amount
            row[5] = account
            row[11] = member
            row[13] = currency
            return row

        def _reject_preview_confirm(label, row, groups, expected_code, amount_strategy, leak):
            local_src = ledger_common.write_csv_bytes(std_header, [row], include_bom=True)
            local_src_path = os.path.join(tmp, "neg-" + label + ".csv")
            with open(local_src_path, "wb") as handle:
                handle.write(local_src)
            local_ctx_path = os.path.join(tmp, "neg-" + label + "-ctx.json")
            local_ctx_raw = _make_import_context(local_ctx_path, groups)
            local_draft = _mapping_draft(
                std_header,
                local_src,
                local_ctx_raw,
                std_bindings,
                amount_strategy,
                {"mode": "standard"},
            )
            local_mapping_path = os.path.join(tmp, "neg-" + label + ".draft.json")
            _write_json_file(local_mapping_path, local_draft)
            rc, out, err = _run_cli(safe_convert.main, [
                "preview", "--source", local_src_path, "--mapping", local_mapping_path,
                "--context", local_ctx_path,
            ])
            _assert(rc == 1, "%s preview should be rejected: %s %s" % (label, out, err))
            _assert(
                _last_json_line(out)["errors"][0]["code"] == expected_code,
                "%s preview code mismatch: %s" % (label, out),
            )
            _assert(leak not in out and str(tmp) not in out, "%s preview error leaked name/amount/path" % label)
            local_confirmed = os.path.join(tmp, "neg-" + label + ".confirmed.json")
            rc, out, err = _run_cli(safe_convert.main, [
                "confirm", "--source", local_src_path, "--mapping", local_mapping_path,
                "--context", local_ctx_path, "--out", local_confirmed,
            ], stdin_text="CONFIRM\n")
            _assert(rc == 1, "%s confirm should be rejected: %s %s" % (label, out, err))
            _assert(
                _last_json_line(out)["errors"][0]["code"] == expected_code,
                "%s confirm code mismatch: %s" % (label, out),
            )
            _assert(not os.path.exists(local_confirmed), "%s rejected confirm wrote mapping" % label)
            _assert(leak not in out and str(tmp) not in out, "%s confirm error leaked name/amount/path" % label)
            return 1

        default_groups = {"支出": {"餐饮": ["咖啡"]}}
        steps += _reject_preview_confirm(
            "missing-account",
            _std_row_18("支出", "2026-08-15 10:00:00", "餐饮", "咖啡", "12.34", "缺账户"),
            default_groups,
            "account_missing",
            {"mode": "direct"},
            "缺账户",
        )
        steps += _reject_preview_confirm(
            "missing-category",
            _std_row_18("支出", "2026-08-15 10:00:00", "餐饮", "缺分类", "12.34", "示例银行卡"),
            default_groups,
            "category_missing",
            {"mode": "direct"},
            "缺分类",
        )
        steps += _reject_preview_confirm(
            "missing-member",
            _std_row_18("借贷", "2026-08-15 10:00:00", "借出", "借出", "12.34", "示例银行卡", member="缺成员"),
            {"借贷": {"借出": ["借出"]}},
            "member_missing",
            {"mode": "direct"},
            "缺成员",
        )
        steps += _reject_preview_confirm(
            "invalid-amount-thousands",
            _std_row_18("支出", "2026-08-15 10:00:00", "餐饮", "咖啡", "1,23", "示例银行卡"),
            default_groups,
            "amount_invalid",
            {"mode": "direct", "strip_thousands": True},
            "1,23",
        )
        steps += _reject_preview_confirm(
            "invalid-date",
            _std_row_18("支出", "2026-02-30 10:00:00", "餐饮", "咖啡", "12.34", "示例银行卡"),
            default_groups,
            "invalid_date",
            {"mode": "direct"},
            "2026-02-30",
        )

        # missing-items CLI mirrors strict context member rules and duplicate ambiguity.
        cny_entry = {
            "code": "CNY",
            "name": "人民币",
            "decimals": 2,
            "enabled": True,
            "deleted": False,
            "decimals_unknown": False,
        }

        def _inventory_cli_draft(label, row, ctx_obj):
            src = ledger_common.write_csv_bytes(std_header, [row], include_bom=True)
            src_path_local = os.path.join(tmp, "inv-cli-" + label + ".csv")
            with open(src_path_local, "wb") as handle:
                handle.write(src)
            ctx_path_local = os.path.join(tmp, "inv-cli-" + label + "-ctx.json")
            _write_json_file(ctx_path_local, ctx_obj)
            with open(ctx_path_local, "rb") as handle:
                ctx_bytes_local = handle.read()
            draft_local = _mapping_draft(
                std_header,
                src,
                ctx_bytes_local,
                std_bindings,
                {"mode": "direct"},
                {"mode": "standard"},
            )
            mapping_path_local = os.path.join(tmp, "inv-cli-" + label + ".draft.json")
            _write_json_file(mapping_path_local, draft_local)
            return src_path_local, mapping_path_local, ctx_path_local

        missing_members_ctx = {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [cny_entry],
            "accounts": ["示例银行卡"],
            "groups": {"借贷": {"借出": ["借出"]}},
        }
        mm_src, mm_map, mm_ctx = _inventory_cli_draft(
            "missing-members",
            _std_row_18("借贷", "2026-08-15 10:00:00", "借出", "借出", "12.34", "示例银行卡", member="缺成员"),
            missing_members_ctx,
        )
        rc, out, err = _run_cli(safe_convert.main, [
            "missing-items", "--source", mm_src, "--mapping", mm_map, "--context", mm_ctx,
        ])
        _assert(rc == 2, "missing-items missing members context should fail rc 2: %s %s" % (out, err))
        _assert(
            _last_json_line(out)["errors"][0]["code"] == "context_incomplete",
            "missing-items missing members context code mismatch: %s" % out,
        )
        dup_ctx = dict(missing_members_ctx)
        dup_ctx["members"] = ["重复成员", "重复成员"]
        dup_src, dup_map, dup_ctx_path = _inventory_cli_draft(
            "duplicate-member",
            _std_row_18("借贷", "2026-08-15 10:00:00", "借出", "借出", "12.34", "示例银行卡", member="重复成员"),
            dup_ctx,
        )
        rc, out, err = _run_cli(safe_convert.main, [
            "missing-items", "--source", dup_src, "--mapping", dup_map, "--context", dup_ctx_path,
        ])
        _assert(rc == 0, "missing-items duplicate member should succeed: %s %s" % (out, err))
        dup_inventory = json.loads(out)
        dup_items = dup_inventory.get("missing_items", [])
        _assert(
            len(dup_items) == 1
            and dup_items[0]["kind"] == "member"
            and dup_items[0]["name"] == "重复成员"
            and dup_items[0]["ambiguous"] is True
            and dup_items[0]["candidates"] == ["重复成员", "重复成员"],
            "missing-items duplicate member inventory mismatch: %s" % out,
        )
        steps += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return steps


def test_import_vectors_extra(layout):
    skill_dir = layout["skill_dir"]
    vec_path = os.path.join(skill_dir, "test-vectors", "import-vectors-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/import-vectors-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    _assert(data.get("schema") == "rstar-import-vectors-cases.v1", "import vectors schema mismatch")
    steps = 0

    # GBK/GB18030 acceptance, UTF-8 BOM and strict invalid-byte rejection.
    for case in data.get("encoding_cases", []):
        if case["kind"] == "text":
            raw = case["text"].encode(case["encoding"])
        elif case["kind"] == "hex":
            raw = bytes.fromhex(case["hex"])
        else:
            raise TestFailure("unknown encoding vector kind: " + case["kind"])
        if case.get("expect_code"):
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "encoding vector " + case["id"],
            )
        else:
            _header, rows = ledger_common.read_csv_bytes(raw)
            _assert(len(rows) == case["expect_rows"], "encoding vector rows mismatch: " + case["id"])
            _assert(rows[0][1][2] == case["expect_remark"], "encoding vector remark mismatch: " + case["id"])
            _assert("\ufffd" not in "".join(rows[0][1]), "encoding vector produced replacement character: " + case["id"])
        steps += 1

    # Invalid bytes must not leak source markers or local paths through CLI errors.
    tmp = tempfile.mkdtemp(prefix="rstar-import-vectors-leak-")
    try:
        ctx_path = os.path.join(tmp, "ctx.json")
        ctx_raw = _make_import_context(ctx_path)
        marker = "SYNTHETIC_ORDER_LEAK_7Q"
        raw_bad = (
            '类型,日期,备注\n支出,2026-08-15 10:30:00,"合成'.encode("utf-8")
            + b"\xff"
            + marker.encode("ascii")
            + b'"\n'
        )
        src_path = os.path.join(tmp, "invalid-bytes.csv")
        with open(src_path, "wb") as handle:
            handle.write(raw_bad)
        leak_header = ["类型", "日期", "备注"]
        leak_draft = _mapping_draft(
            leak_header,
            raw_bad,
            ctx_raw,
            {"类型": "类型", "日期": "日期", "备注": "备注"},
            {"mode": "direct"},
            {"mode": "standard"},
        )
        draft_path = os.path.join(tmp, "invalid-bytes.mapping.draft.json")
        _write_json_file(draft_path, leak_draft)
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", src_path, "--mapping", draft_path, "--context", ctx_path,
        ])
        _assert(rc == 1, "invalid byte preview should fail rc 1: %s %s" % (out, err))
        _assert(
            _last_json_line(out)["errors"][0]["code"] == "invalid_utf8",
            "invalid byte preview code mismatch: " + out,
        )
        combined = out + err
        _assert(marker not in combined and tmp not in combined, "invalid byte error leaked source marker or path")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    steps += 1

    # Common date text formats, invalid calendar values and ambiguity signals.
    for case in data.get("date_cases", []):
        text, status = ledger_common.normalize_source_datetime(case["raw"])
        _assert(status == case["expect_status"], "date vector %s status=%s" % (case["id"], status))
        if status == "ok":
            _assert(text == case["expect_text"], "date vector %s text=%r" % (case["id"], text))
        else:
            _assert(text is None, "non-ok date vector returned text: " + case["id"])
        steps += 1

    # Exact Excel serial boundaries, fractions and non-date/out-of-range failures.
    for case in data.get("serial_cases", []):
        text, error_code = ledger_common.excel_serial_to_datetime_text(
            case["raw"], date1904=case.get("date1904", False)
        )
        if case.get("expect_error"):
            _assert(
                error_code == case["expect_error"] and text is None,
                "serial vector %s code=%s text=%r" % (case["id"], error_code, text),
            )
        else:
            _assert(error_code is None and text == case["expect_text"], "serial vector %s text=%r" % (case["id"], text))
        steps += 1

    # XLSX numeric date styles and plain numbers stay deterministic.
    for case in data.get("xlsx_date_style_cases", []):
        style_kind = case["style_kind"]
        if style_kind == "builtin":
            styles = (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                '<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="%d"/></cellXfs>'
                '</styleSheet>' % case["num_fmt_id"]
            ).encode("utf-8")
        elif style_kind == "custom":
            styles = (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                '<numFmts count="1"><numFmt numFmtId="164" formatCode="%s"/></numFmts>'
                '<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="164"/></cellXfs>'
                '</styleSheet>' % case["format_code"]
            ).encode("utf-8")
        elif style_kind == "plain":
            styles = (
                b'<?xml version="1.0" encoding="UTF-8"?>'
                b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                b'<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="0"/></cellXfs>'
                b'</styleSheet>'
            )
        else:
            raise TestFailure("unknown xlsx date style kind: " + style_kind)
        cells = (
            '<c r="A2" t="inlineStr"><is><t>支出</t></is></c>'
            '<c r="B2" s="1"><v>%s</v></c>' % case["serial"]
        )
        payload = _make_synthetic_xlsx(cells, styles_xml=styles, date1904=case.get("date1904", False))
        if case.get("expect_error"):
            _assert_ledger_error(
                lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                case["expect_error"],
                "xlsx date style " + case["id"],
            )
        else:
            _sheet, _header, rows, _legacy = ledger_common.read_xlsx_bytes(payload)
            _assert(rows[0][1][1] == case["expect_text"], "xlsx date style mismatch: " + case["id"])
        steps += 1

    # Amount cleaning legal/illegal groupings, symbols, signs and fullwidth digits.
    for case in data.get("amount_cases", []):
        value = ledger_common.normalize_amount_text(
            case["raw"], case.get("strip_symbols", []), case.get("strip_thousands", False)
        )
        _assert(value == case["expect_text"], "amount vector %s got %r" % (case["id"], value))
        steps += 1

    for case in data.get("amount_parse_error_cases", []):
        normalized = ledger_common.normalize_amount_text(
            case["raw"], case.get("strip_symbols", []), case.get("strip_thousands", False)
        )
        _assert(normalized == case["expect_normalized"], "parse amount vector %s normalized=%r" % (case["id"], normalized))
        cents, error_code = ledger_common.parse_decimal_cents(normalized, 2)
        _assert(
            cents is None and error_code == case["expect_code"],
            "parse amount vector %s code=%s cents=%r" % (case["id"], error_code, cents),
        )
        steps += 1

    # CSV raw record, column, field, row and file caps.
    header_line = ",".join(ledger_common.STANDARD_HEADERS)
    for case in data.get("csv_limit_cases", []):
        kind = case["kind"]
        if kind == "quoted_escape_overlong":
            quoted = '"' + ('""' * (ledger_common.MAX_ROW_BYTES // 2 + 16)) + '"'
            _assert(len(quoted) + 1 > ledger_common.MAX_ROW_BYTES, "quoted escape vector must exceed raw record limit")
            raw = (header_line + "\n" + quoted + "\n").encode("utf-8")
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv vector " + case["id"],
            )
        elif kind == "wide_nonempty":
            cols = case["columns"]
            wide_header = ",".join("h%d" % i for i in range(cols))
            wide_row = ",".join("v%d" % i for i in range(cols))
            raw = (wide_header + "\n" + wide_row + "\n").encode("utf-8")
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv vector " + case["id"],
            )
        elif kind == "wide_ok":
            cols = case["columns"]
            wide_header = ",".join("h%d" % i for i in range(cols))
            wide_row = ",".join("v%d" % i for i in range(cols))
            raw = (wide_header + "\n" + wide_row + "\n").encode("utf-8")
            parsed_header, parsed_rows = ledger_common.read_csv_bytes(raw)
            _assert(
                len(parsed_header) == cols and len(parsed_rows) == 1 and len(parsed_rows[0][1]) == cols,
                "csv wide boundary vector mismatch: " + case["id"],
            )
        elif kind == "field_utf8_bytes_over":
            field = "中" * (ledger_common.MAX_FIELD_BYTES // 3 + 8)
            _assert(
                len(field) < ledger_common.MAX_FIELD_BYTES
                and len(field.encode("utf-8")) > ledger_common.MAX_FIELD_BYTES,
                "multibyte field vector must exceed byte limit without exceeding char count",
            )
            raw = ("a,b\n" + field + ",x\n").encode("utf-8")
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv vector " + case["id"],
            )
        elif kind == "too_many_rows":
            row_line = ",".join(["1"] * len(ledger_common.STANDARD_HEADERS))
            raw = (header_line + "\n" + (row_line + "\n") * case["rows"]).encode("utf-8")
            _assert_ledger_error(
                lambda raw=raw: ledger_common.read_csv_bytes(raw),
                case["expect_code"],
                "csv vector " + case["id"],
            )
        elif kind == "file_over_small_threshold":
            old_csv_cap = ledger_common.MAX_CSV_BYTES
            try:
                ledger_common.MAX_CSV_BYTES = case["threshold"]
                payload = (b"x" * (case["threshold"] + 1))
                _assert_ledger_error(
                    lambda payload=payload: ledger_common.read_csv_bytes(payload),
                    case["expect_code"],
                    "csv vector " + case["id"],
                )
            finally:
                ledger_common.MAX_CSV_BYTES = old_csv_cap
        elif kind == "xlsx_file_over_small_threshold":
            payload = _make_synthetic_xlsx('<c r="A2" t="inlineStr"><is><t>合成</t></is></c>')
            _assert(len(payload) > case["threshold"], "xlsx payload must exceed small threshold")
            old_xlsx_cap = ledger_common.MAX_XLSX_ZIP_BYTES
            try:
                ledger_common.MAX_XLSX_ZIP_BYTES = case["threshold"]
                _assert_ledger_error(
                    lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                    case["expect_code"],
                    "csv/xlsx vector " + case["id"],
                )
            finally:
                ledger_common.MAX_XLSX_ZIP_BYTES = old_xlsx_cap
        else:
            raise TestFailure("unknown csv limit vector kind: " + kind)
        steps += 1

    # Malicious XLSX small zip-bomb budgets, wide columns, UTF-16 DTD and shared formula.
    for case in data.get("xlsx_security_cases", []):
        kind = case["kind"]
        if kind == "xml_entry_over_small_threshold":
            styles = (
                b'<?xml version="1.0" encoding="UTF-8"?>'
                b'<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                b'<cellXfs count="2"><xf numFmtId="0"/><xf numFmtId="0"/></cellXfs>'
                + (b" " * case.get("padding", 0))
                + b"</styleSheet>"
            )
            payload = _make_synthetic_xlsx('<c r="A2" t="inlineStr"><is><t>abc</t></is></c>', styles_xml=styles)
            _assert(len(payload) < case["threshold"], "compressed styles payload must stay below small XML threshold")
            old_xml_cap = ledger_common.MAX_XML_BYTES
            try:
                ledger_common.MAX_XML_BYTES = case["threshold"]
                _assert_ledger_error(
                    lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                    case["expect_code"],
                    "xlsx security vector " + case["id"],
                )
            finally:
                ledger_common.MAX_XML_BYTES = old_xml_cap
        elif kind == "cumulative_xml_small_threshold":
            payload = _make_synthetic_xlsx('<c r="A2" t="inlineStr"><is><t>abc</t></is></c>')
            old_total_xml = ledger_common.MAX_TOTAL_XML_BYTES
            try:
                ledger_common.MAX_TOTAL_XML_BYTES = case["threshold"]
                _assert_ledger_error(
                    lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                    case["expect_code"],
                    "xlsx security vector " + case["id"],
                )
            finally:
                ledger_common.MAX_TOTAL_XML_BYTES = old_total_xml
        elif kind == "wide_column":
            payload = _make_synthetic_xlsx(
                '<c r="A2" t="inlineStr"><is><t>支出</t></is></c>'
                '<c r="%s" t="inlineStr"><is><t>x</t></is></c>' % case["cell_ref"]
            )
            _assert_ledger_error(
                lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                case["expect_code"],
                "xlsx security vector " + case["id"],
            )
        elif kind == "utf16_dtd":
            raw_sheet = '<!DOCTYPE foo [<!ENTITY xxe "boom">]><worksheet/>'.encode("utf-16")
            payload = _make_synthetic_xlsx("", raw_sheet=raw_sheet)
            _assert_ledger_error(
                lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                case["expect_code"],
                "xlsx security vector " + case["id"],
            )
        elif kind == "formula_shared":
            raw_sheet = (
                b'<?xml version="1.0" encoding="UTF-8"?>'
                b'<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
                b'<sheetData><row r="1"><c r="A1"><f t="shared" ref="A1:A2" si="0">1+1</f><v>2</v></c>'
                b'</row></sheetData></worksheet>'
            )
            payload = _make_synthetic_xlsx("", raw_sheet=raw_sheet)
            _assert_ledger_error(
                lambda payload=payload: ledger_common.read_xlsx_bytes(payload),
                case["expect_code"],
                "xlsx security vector " + case["id"],
            )
        else:
            raise TestFailure("unknown xlsx security vector kind: " + kind)
        steps += 1

    # Missing-item row filtering: foreign snapshots, disabled/unsupported/unknown
    # currency skip the row; missing group/category, repeated account refs and
    # duplicate member occurrences are reported deterministically.
    for case in data.get("missing_item_filter_cases", []):
        kind = case["kind"]
        currencies = [
            {
                "code": code,
                "name": "合成" + code,
                "decimals": 2,
                "enabled": True,
                "deleted": False,
                "decimals_unknown": False,
            }
            for code in case.get("context_currencies", ["CNY"])
        ]
        if kind == "disabled_currency":
            currencies.append({
                "code": "KWD",
                "name": "合成KWD",
                "decimals": 2,
                "enabled": False,
                "deleted": False,
                "decimals_unknown": False,
            })
        elif kind == "unsupported_decimals_currency":
            currencies.append({
                "code": "KWD",
                "name": "合成KWD",
                "decimals": 3,
                "enabled": True,
                "deleted": False,
                "decimals_unknown": False,
            })
        ctx_obj = {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": currencies,
            "accounts": ["示例银行卡"],
            "members": [],
            "groups": {"支出": {"餐饮": ["咖啡"]}, "借贷": {"借出": ["借出"]}},
        }
        if kind == "duplicate_member_three":
            ctx_obj["members"] = [case["member"]] * case["expect_candidates"]
        ctx = ledger_common.validate_strict_context(ctx_obj)

        def _filter_row(
            row_type="支出", group="餐饮", category="咖啡", amount="1.00",
            account="缺账户", currency="CNY", member="", orig="", rate="",
        ):
            return [
                row_type, "2026-08-15 10:00:00", group, category, amount, account,
                "", "", "", "", "", member, "", currency, "", "", orig, rate,
            ]

        if kind == "snapshot_orig_only":
            rows = [(2, _filter_row(currency="USD", orig="", rate="7000"))]
        elif kind == "snapshot_rate_only":
            rows = [(2, _filter_row(currency="USD", orig="10.00", rate=""))]
        elif kind == "snapshot_rate_mismatch":
            rows = [(2, _filter_row(currency="USD", amount="1.00", orig="10.00", rate="7000"))]
        elif kind in ("disabled_currency", "unsupported_decimals_currency"):
            rows = [(2, _filter_row(currency="KWD"))]
        elif kind == "unknown_currency_code":
            rows = [(2, _filter_row(currency=case["currency"]))]
        elif kind == "missing_group_and_category":
            rows = [(2, _filter_row(group="缺大类", category="缺小类", account="缺账户"))]
        elif kind == "repeated_missing_account":
            rows = [(2, _filter_row(account="缺账户")), (3, _filter_row(account="缺账户"))]
        elif kind == "duplicate_member_three":
            rows = [(2, _filter_row(
                row_type="借贷", group="借出", category="借出",
                account="示例银行卡", member=case["member"],
            ))]
        else:
            raise TestFailure("unknown missing-item filter kind: " + kind)

        inventory = ledger_common.build_missing_items(ledger_common.STANDARD_HEADERS, rows, ctx)
        if kind == "missing_group_and_category":
            items = inventory["missing_items"]
            _assert(inventory["total_count"] == case["expect_total"], "missing group/category total mismatch: " + case["id"])
            _assert(
                set(item["kind"] for item in items) == set(case["expect_kinds"]),
                "missing group/category kinds mismatch: " + case["id"],
            )
            cat_items = [item for item in items if item["kind"] == "category"]
            _assert(
                len(cat_items) == 1 and cat_items[0]["parent_group_name"] == case["expect_category_parent"],
                "missing category parent mismatch: " + case["id"],
            )
        elif kind == "repeated_missing_account":
            item = inventory["missing_items"][0]
            _assert(
                inventory["total_count"] == case["expect_total"]
                and item["kind"] == "account"
                and item["reference_count"] == case["expect_reference_count"]
                and item["referenced_rows"] == case["expect_rows"],
                "repeated missing account mismatch: " + case["id"],
            )
        elif kind == "duplicate_member_three":
            item = inventory["missing_items"][0]
            _assert(
                inventory["total_count"] == 1
                and item["kind"] == "member"
                and item["name"] == case["member"]
                and item["ambiguous"] is True
                and item["candidates"] == [case["member"]] * case["expect_candidates"],
                "duplicate member three-occurrence mismatch: " + case["id"],
            )
        else:
            _assert(
                inventory["total_count"] == case["expect_total"] and inventory["missing_items"] == [],
                "row-filter skipped case mismatch: " + case["id"],
            )
        steps += 1

    return steps


def test_import_vectors_cli(layout):
    skill_dir = layout["skill_dir"]
    vec_path = os.path.join(skill_dir, "test-vectors", "import-vectors-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    _assert(data.get("schema") == "rstar-import-vectors-cases.v1", "import vectors schema mismatch")
    std_header = list(ledger_common.STANDARD_HEADERS)
    std_bindings = dict((name, name) for name in std_header)
    steps = 0
    tmp = tempfile.mkdtemp(prefix="rstar-import-vectors-cli-")
    try:
        # 1) Full missing-items inventory JSON: exact counts/items, only explicit
        # file written, summary and errors never echo names/paths.
        for case in data.get("missing_items_expected_cases", []):
            case_dir = os.path.join(tmp, "inventory-" + case["id"])
            os.makedirs(case_dir)
            ctx_path = os.path.join(case_dir, "context.json")
            _write_json_file(ctx_path, case["context"])
            with open(ctx_path, "rb") as handle:
                ctx_raw = handle.read()
            src_raw = ledger_common.write_csv_bytes(std_header, case["rows"], include_bom=True)
            src_path = os.path.join(case_dir, "source.csv")
            with open(src_path, "wb") as handle:
                handle.write(src_raw)
            draft = _mapping_draft(
                std_header, src_raw, ctx_raw, std_bindings,
                {"mode": "direct"}, {"mode": "standard"},
            )
            draft_path = os.path.join(case_dir, "mapping.draft.json")
            _write_json_file(draft_path, draft)
            out_path = os.path.join(case_dir, "missing-items.json")
            entries_before = set(os.listdir(case_dir))
            rc, out, err = _run_cli(safe_convert.main, [
                "missing-items", "--source", src_path, "--mapping", draft_path,
                "--context", ctx_path, "--out", out_path,
            ])
            _assert(rc == 0, "missing-items expected case failed: %s %s %s" % (case["id"], out, err))
            entries_after = set(os.listdir(case_dir))
            _assert(
                entries_after - entries_before == {"missing-items.json"},
                "missing-items wrote unexpected files: " + case["id"],
            )
            summary = _last_json_line(out)
            expected_total = sum(case["expected_counts"].values())
            _assert(
                summary.get("ok") is True
                and summary.get("mode") == "strict_context"
                and summary.get("deliverable") is True
                and summary.get("command") == "missing-items"
                and summary.get("total_errors") == 0
                and summary.get("missing_item_count") == expected_total
                and summary.get("missing_items_truncated") is False,
                "missing-items summary mismatch: %s" % out,
            )
            for leaked in ("缺账户", "缺小类A", "缺小类B", "缺成员", "合成库存", str(tmp)):
                _assert(leaked not in out and leaked not in err, "missing-items summary leaked name/path: " + leaked)
            with open(out_path, "rb") as handle:
                inventory_raw = handle.read()
            _assert(summary.get("output_sha256") == _sha256_bytes(inventory_raw), "missing-items output hash mismatch")
            _assert(b"h1:" not in inventory_raw, "missing-items inventory must not contain h1 keys")
            inventory = json.loads(inventory_raw.decode("utf-8"))
            _assert(
                inventory.get("schema") == "rstar-missing-items.v1"
                and inventory.get("ok") is True
                and inventory.get("mode") == "strict_context"
                and inventory.get("deliverable") is True
                and inventory.get("command") == "missing-items"
                and inventory.get("mapping_status") == "draft"
                and inventory.get("source_format") == "csv"
                and inventory.get("total_errors") == 0
                and inventory.get("input_data_rows") == len(case["rows"])
                and inventory.get("output_data_rows") == len(case["rows"])
                and inventory.get("excluded_count") == 0
                and inventory.get("missing_item_count") == expected_total
                and inventory.get("missing_item_counts") == case["expected_counts"]
                and inventory.get("missing_items_truncated") is False,
                "missing-items inventory shape mismatch: " + case["id"],
            )
            _assert(
                inventory.get("missing_items") == case["expected_items"],
                "missing-items expected items mismatch: " + case["id"],
            )
            steps += 1

        # 2) Ambiguous auto dates need explicit user confirmation; preview and
        # confirm both fail without writing outputs or echoing source values.
        for case in data.get("needs_user_confirmation_cases", []):
            case_dir = os.path.join(tmp, "confirm-" + case["id"])
            os.makedirs(case_dir)
            ctx_path = os.path.join(case_dir, "context.json")
            ctx_raw = _make_import_context(ctx_path, {"支出": {"餐饮": ["咖啡"]}})
            row = [
                "支出", case["date_text"], "餐饮", "咖啡", "12.34", "示例银行卡",
                "", "", "", "", "", "", "合成待确认", "CNY", "", "", "", "",
            ]
            src_raw = ledger_common.write_csv_bytes(std_header, [row], include_bom=True)
            src_path = os.path.join(case_dir, "source.csv")
            with open(src_path, "wb") as handle:
                handle.write(src_raw)
            draft = _mapping_draft(
                std_header, src_raw, ctx_raw, std_bindings,
                {"mode": "direct"}, {"mode": "auto"},
            )
            draft_path = os.path.join(case_dir, "mapping.draft.json")
            _write_json_file(draft_path, draft)
            confirmed_path = os.path.join(case_dir, "mapping.confirmed.json")
            rc, out, err = _run_cli(safe_convert.main, [
                "preview", "--source", src_path, "--mapping", draft_path, "--context", ctx_path,
            ])
            _assert(rc == 1, "ambiguous date preview should fail: %s %s" % (out, err))
            _assert(
                _last_json_line(out)["errors"][0]["code"] == case["expect_code"],
                "ambiguous date preview code mismatch: " + case["id"],
            )
            _assert(
                case["date_text"] not in out and case["date_text"] not in err
                and str(tmp) not in (out + err),
                "ambiguous date preview leaked source/path: " + case["id"],
            )
            rc, out, err = _run_cli(safe_convert.main, [
                "confirm", "--source", src_path, "--mapping", draft_path,
                "--context", ctx_path, "--out", confirmed_path,
            ], stdin_text="CONFIRM\n")
            _assert(rc == 1, "ambiguous date confirm should fail: %s %s" % (out, err))
            _assert(
                _last_json_line(out)["errors"][0]["code"] == case["expect_code"],
                "ambiguous date confirm code mismatch: " + case["id"],
            )
            _assert(
                case["date_text"] not in out and case["date_text"] not in err
                and str(tmp) not in (out + err),
                "ambiguous date confirm leaked source/path: " + case["id"],
            )
            _assert(not os.path.exists(confirmed_path), "ambiguous date confirm wrote output: " + case["id"])
            _assert(
                set(os.listdir(case_dir)) == {"context.json", "source.csv", "mapping.draft.json"},
                "ambiguous date confirm left unexpected files: " + case["id"],
            )
            steps += 1

        # 3) Signed/direct amount policies: valid rows confirm+run+validate+verify;
        # invalid groupings fail deterministically without silent cleanup or output.
        for case in data.get("amount_policy_cases", []):
            case_dir = os.path.join(tmp, "amount-" + case["id"])
            os.makedirs(case_dir)
            ctx_path = os.path.join(case_dir, "context.json")
            ctx_raw = _make_import_context(
                ctx_path,
                {"支出": {"餐饮": ["咖啡"]}, "收入": {"餐饮": ["咖啡"]}},
            )
            row = [
                case["source_type"], "2026-08-15 10:00:00", "餐饮", "咖啡",
                case["raw_amount"], "示例银行卡", "", "", "", "", "", "",
                "合成金额策略", "CNY", "", "", "", "",
            ]
            src_raw = ledger_common.write_csv_bytes(std_header, [row], include_bom=True)
            src_path = os.path.join(case_dir, "source.csv")
            with open(src_path, "wb") as handle:
                handle.write(src_raw)
            draft = _mapping_draft(
                std_header, src_raw, ctx_raw, std_bindings,
                case["amount_strategy"], {"mode": "standard"},
            )
            draft_path = os.path.join(case_dir, "mapping.draft.json")
            _write_json_file(draft_path, draft)
            confirmed_path = os.path.join(case_dir, "mapping.confirmed.json")
            if case["expect_ok"]:
                rc, out, err = _run_cli(safe_convert.main, [
                    "preview", "--source", src_path, "--mapping", draft_path, "--context", ctx_path,
                ])
                _assert(rc == 0, "amount policy preview failed: %s %s %s" % (case["id"], out, err))
                rc, out, err = _run_cli(safe_convert.main, [
                    "confirm", "--source", src_path, "--mapping", draft_path,
                    "--context", ctx_path, "--out", confirmed_path,
                ], stdin_text="CONFIRM\n")
                _assert(rc == 0, "amount policy confirm failed: %s %s %s" % (case["id"], out, err))
                _assert(
                    _last_json_line(out).get("mapping_status") == "confirmed",
                    "amount policy confirm status mismatch: " + case["id"],
                )
                out_csv = os.path.join(case_dir, "out.csv")
                receipts = os.path.join(case_dir, "receipts")
                rc, out, err = _run_cli(safe_convert.main, [
                    "run", "--source", src_path, "--mapping", confirmed_path,
                    "--context", ctx_path, "--out", out_csv, "--receipt-dir", receipts,
                ])
                _assert(rc == 0, "amount policy run failed: %s %s %s" % (case["id"], out, err))
                run_payload = _last_json_line(out)
                _assert(
                    run_payload.get("ok") is True
                    and run_payload.get("mode") == "strict_context"
                    and run_payload.get("deliverable") is True
                    and run_payload.get("verdict") == "ok"
                    and run_payload.get("input_data_rows") == 1
                    and run_payload.get("output_data_rows") == 1
                    and run_payload.get("excluded_count") == 0,
                    "amount policy run payload mismatch: " + case["id"],
                )
                with open(out_csv, "rb") as handle:
                    out_raw = handle.read()
                _assert(
                    run_payload.get("output_sha256") == _sha256_bytes(out_raw),
                    "amount policy output hash mismatch: " + case["id"],
                )
                _assert(b"h1:" not in out_raw, "amount policy output contains h1: " + case["id"])
                out_header, out_rows = ledger_common.read_csv_bytes(out_raw)
                _assert(
                    tuple(out_header) == ledger_common.STANDARD_HEADERS and len(out_rows) == 1,
                    "amount policy output shape mismatch: " + case["id"],
                )
                cells = out_rows[0][1]
                _assert(
                    len(cells) == len(ledger_common.STANDARD_HEADERS)
                    and cells[0] == case["expect_type"]
                    and cells[4] == case["expect_amount"],
                    "amount policy output row mismatch: %s -> %s" % (case["id"], cells),
                )
                rc, out, err = _run_cli(validate_ledger_table.main, [
                    out_csv, "--ledger-context", ctx_path, "--json",
                ])
                _assert(rc == 0, "amount policy strict validation failed: %s %s" % (out, err))
                val_payload = _last_json_line(out)
                _assert(
                    val_payload.get("ok") is True
                    and val_payload.get("mode") == "strict_context"
                    and val_payload.get("deliverable") is True
                    and val_payload.get("format") == "csv"
                    and val_payload.get("rows") == 1
                    and val_payload.get("total_errors") == 0
                    and val_payload.get("errors") == [],
                    "amount policy validation payload mismatch: " + case["id"],
                )
                rc, out, err = _run_cli(safe_convert.main, [
                    "verify", "--source", src_path, "--mapping", confirmed_path,
                    "--context", ctx_path, "--artifact", out_csv, "--receipt-dir", receipts,
                ])
                _assert(rc == 0, "amount policy verify failed: %s %s" % (out, err))
                verify_payload = _last_json_line(out)
                _assert(
                    verify_payload.get("ok") is True
                    and verify_payload.get("mode") == "strict_context"
                    and verify_payload.get("deliverable") is True
                    and verify_payload.get("verdict") == "ok"
                    and verify_payload.get("output_sha256") == run_payload.get("output_sha256"),
                    "amount policy verify payload mismatch: " + case["id"],
                )
            else:
                expected_code = case["expect_code"]
                rc, out, err = _run_cli(safe_convert.main, [
                    "preview", "--source", src_path, "--mapping", draft_path, "--context", ctx_path,
                ])
                _assert(rc == 1, "invalid amount preview should fail: %s %s %s" % (case["id"], out, err))
                _assert(
                    _last_json_line(out)["errors"][0]["code"] == expected_code,
                    "invalid amount preview code mismatch: " + case["id"],
                )
                _assert(
                    case["raw_amount"] not in out and case["raw_amount"] not in err
                    and str(tmp) not in (out + err),
                    "invalid amount preview leaked value/path: " + case["id"],
                )
                rc, out, err = _run_cli(safe_convert.main, [
                    "confirm", "--source", src_path, "--mapping", draft_path,
                    "--context", ctx_path, "--out", confirmed_path,
                ], stdin_text="CONFIRM\n")
                _assert(rc == 1, "invalid amount confirm should fail: %s %s %s" % (case["id"], out, err))
                _assert(
                    _last_json_line(out)["errors"][0]["code"] == expected_code,
                    "invalid amount confirm code mismatch: " + case["id"],
                )
                _assert(
                    case["raw_amount"] not in out and case["raw_amount"] not in err
                    and str(tmp) not in (out + err),
                    "invalid amount confirm leaked value/path: " + case["id"],
                )
                _assert(not os.path.exists(confirmed_path), "invalid amount confirm wrote mapping: " + case["id"])
                _assert(
                    set(os.listdir(case_dir)) == {"context.json", "source.csv", "mapping.draft.json"},
                    "invalid amount left unexpected files: " + case["id"],
                )
            steps += 1

        # 4) Formula-looking text (= + - @) roundtrips through v1 CSV/XLSX as
        # literal cell text: strict validation/verify pass, no formula tags, no h1.
        rt = data.get("formula_roundtrip")
        _assert(isinstance(rt, dict), "missing formula_roundtrip vectors")
        fixture_path = _example_path(layout, rt["fixture"])
        _assert(os.path.isfile(fixture_path), "missing formula expected CSV fixture")
        with open(fixture_path, "rb") as handle:
            fixture_raw = handle.read()
        expected_raw = ledger_common.write_csv_bytes(
            ledger_common.STANDARD_HEADERS, rt["rows"], include_bom=True
        )
        _assert(fixture_raw == expected_raw, "formula fixture is not exact expected v1 CSV bytes")
        _assert(b"h1:" not in fixture_raw, "formula fixture contains h1:")
        all_cells = [cell for row in rt["rows"] for cell in row]
        for prefix in rt["formula_prefixes"]:
            _assert(
                any(cell.startswith(prefix) for cell in all_cells),
                "formula vector missing prefix: " + prefix,
            )
        case_dir = os.path.join(tmp, "formula-roundtrip")
        os.makedirs(case_dir)
        ctx_path = os.path.join(case_dir, "context.json")
        _write_json_file(ctx_path, rt["context"])
        with open(ctx_path, "rb") as handle:
            ctx_raw = handle.read()
        src_path = os.path.join(case_dir, "source.csv")
        with open(src_path, "wb") as handle:
            handle.write(fixture_raw)
        draft = _mapping_draft(
            std_header, fixture_raw, ctx_raw, std_bindings,
            {"mode": "direct"}, {"mode": "standard"},
        )
        draft_path = os.path.join(case_dir, "mapping.draft.json")
        _write_json_file(draft_path, draft)
        confirmed_path = os.path.join(case_dir, "mapping.confirmed.json")
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", src_path, "--mapping", draft_path, "--context", ctx_path,
        ])
        _assert(rc == 0, "formula preview failed: %s %s" % (out, err))
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", src_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text="CONFIRM\n")
        _assert(rc == 0, "formula confirm failed: %s %s" % (out, err))

        csv_out = os.path.join(case_dir, "formula.out.csv")
        csv_receipts = os.path.join(case_dir, "receipts-csv")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", src_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", csv_out, "--receipt-dir", csv_receipts,
        ])
        _assert(rc == 0, "formula CSV run failed: %s %s" % (out, err))
        csv_run = _last_json_line(out)
        _assert(
            csv_run.get("ok") is True
            and csv_run.get("mode") == "strict_context"
            and csv_run.get("deliverable") is True
            and csv_run.get("verdict") == "ok"
            and csv_run.get("input_data_rows") == len(rt["rows"])
            and csv_run.get("output_data_rows") == len(rt["rows"])
            and csv_run.get("excluded_count") == 0,
            "formula CSV run payload mismatch: " + out,
        )
        with open(csv_out, "rb") as handle:
            csv_out_raw = handle.read()
        _assert(csv_out_raw == fixture_raw, "formula CSV roundtrip bytes differ from expected fixture")
        _assert(csv_run.get("output_sha256") == _sha256_bytes(csv_out_raw), "formula CSV output hash mismatch")
        _assert(b"h1:" not in csv_out_raw, "formula CSV output contains h1:")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", src_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", csv_out, "--receipt-dir", csv_receipts,
        ])
        _assert(rc == 0, "formula CSV verify failed: %s %s" % (out, err))
        csv_verify = _last_json_line(out)
        _assert(
            csv_verify.get("ok") is True
            and csv_verify.get("mode") == "strict_context"
            and csv_verify.get("deliverable") is True
            and csv_verify.get("verdict") == "ok"
            and csv_verify.get("output_sha256") == csv_run.get("output_sha256"),
            "formula CSV verify payload mismatch: " + out,
        )
        rc, out, err = _run_cli(validate_ledger_table.main, [
            csv_out, "--ledger-context", ctx_path, "--json",
        ])
        _assert(rc == 0, "formula CSV strict validation failed: %s %s" % (out, err))
        val_csv = _last_json_line(out)
        _assert(
            val_csv.get("ok") is True
            and val_csv.get("mode") == "strict_context"
            and val_csv.get("deliverable") is True
            and val_csv.get("format") == "csv"
            and val_csv.get("rows") == len(rt["rows"])
            and val_csv.get("total_errors") == 0
            and val_csv.get("errors") == [],
            "formula CSV validation payload mismatch: " + out,
        )

        xlsx_out = os.path.join(case_dir, "formula.out.xlsx")
        xlsx_receipts = os.path.join(case_dir, "receipts-xlsx")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", src_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", xlsx_out, "--receipt-dir", xlsx_receipts,
        ])
        _assert(rc == 0, "formula XLSX run failed: %s %s" % (out, err))
        xlsx_run = _last_json_line(out)
        _assert(
            xlsx_run.get("ok") is True
            and xlsx_run.get("mode") == "strict_context"
            and xlsx_run.get("deliverable") is True
            and xlsx_run.get("verdict") == "ok"
            and xlsx_run.get("input_data_rows") == len(rt["rows"])
            and xlsx_run.get("output_data_rows") == len(rt["rows"])
            and xlsx_run.get("excluded_count") == 0,
            "formula XLSX run payload mismatch: " + out,
        )
        with open(xlsx_out, "rb") as handle:
            xlsx_raw = handle.read()
        _assert(xlsx_run.get("output_sha256") == _sha256_bytes(xlsx_raw), "formula XLSX output hash mismatch")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", src_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", xlsx_out, "--receipt-dir", xlsx_receipts,
        ])
        _assert(rc == 0, "formula XLSX verify failed: %s %s" % (out, err))
        xlsx_verify = _last_json_line(out)
        _assert(
            xlsx_verify.get("ok") is True
            and xlsx_verify.get("mode") == "strict_context"
            and xlsx_verify.get("deliverable") is True
            and xlsx_verify.get("verdict") == "ok"
            and xlsx_verify.get("output_sha256") == xlsx_run.get("output_sha256"),
            "formula XLSX verify payload mismatch: " + out,
        )
        rc, out, err = _run_cli(validate_ledger_table.main, [
            xlsx_out, "--ledger-context", ctx_path, "--json",
        ])
        _assert(rc == 0, "formula XLSX strict validation failed: %s %s" % (out, err))
        val_xlsx = _last_json_line(out)
        _assert(
            val_xlsx.get("ok") is True
            and val_xlsx.get("mode") == "strict_context"
            and val_xlsx.get("deliverable") is True
            and val_xlsx.get("format") == "xlsx"
            and val_xlsx.get("rows") == len(rt["rows"])
            and val_xlsx.get("total_errors") == 0
            and val_xlsx.get("errors") == [],
            "formula XLSX validation payload mismatch: " + out,
        )
        sheet_name, xlsx_header, xlsx_rows, legacy_flag = ledger_common.read_xlsx_bytes(xlsx_raw)
        _assert(
            legacy_flag is False
            and sheet_name == ledger_common.STANDARD_SHEET_NAME
            and tuple(xlsx_header) == ledger_common.STANDARD_HEADERS
            and len(xlsx_rows) == len(rt["rows"]),
            "formula XLSX roundtrip shape mismatch",
        )
        got_rows = [cells for _row_num, cells in xlsx_rows]
        _assert(got_rows == rt["rows"], "formula XLSX roundtrip rows differ from expected")
        with zipfile.ZipFile(io.BytesIO(xlsx_raw), "r") as archive:
            for info in archive.infolist():
                blob = archive.read(info)
                _assert(b"h1:" not in blob, "formula XLSX XML contains h1: " + info.filename)
                _assert(
                    re.search(rb"<f(?=[\s>/])", blob) is None,
                    "formula XLSX XML contains formula tag: " + info.filename,
                )
        for receipts_dir in (csv_receipts, xlsx_receipts):
            receipt_files = []
            for dirpath, _dirnames, filenames in os.walk(receipts_dir):
                for name in filenames:
                    if name == "rstar-artifact-receipt.v1.json":
                        receipt_files.append(os.path.join(dirpath, name))
            _assert(len(receipt_files) == 1, "formula roundtrip expected one receipt per output")
            with open(receipt_files[0], "rb") as handle:
                receipt_raw = handle.read()
            _assert(
                b"h1:" not in receipt_raw and str(tmp).encode("utf-8") not in receipt_raw,
                "formula receipt leaked h1/path",
            )
            receipt = json.loads(receipt_raw.decode("utf-8"))
            _assert(
                receipt.get("verdict") == "ok" and receipt.get("mode") == "strict_context",
                "formula receipt verdict mismatch",
            )
        steps += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return steps


def test_mapping_flow(layout):
    skill_dir = layout["skill_dir"]
    examples_dir = layout["examples_dir"]
    tmp = tempfile.mkdtemp(prefix="rstar-mapping-flow-selftest-")
    try:
        source_path = os.path.join(examples_dir, "third-party-synthetic", "qianji.csv")
        draft_path = os.path.join(examples_dir, "third-party-synthetic", "qianji.mapping.draft.json")
        ctx_path = os.path.join(examples_dir, "sample-ledger-context.json")
        with open(draft_path, "r", encoding="utf-8") as handle:
            draft = json.load(handle)
        _assert(draft.get("status") == "draft" and draft.get("confirmations") == [], "example draft must be draft without confirmations")
        _assert(draft.get("source_header_row") == 2, "example draft must point at header row 2 after synthetic preamble")
        with open(source_path, "rb") as handle:
            source_raw = handle.read()
        source_records = list(csv.reader(io.StringIO(source_raw.decode("utf-8-sig"), newline="")))
        source_header = tuple(cell.strip() for cell in source_records[1])
        with open(ctx_path, "rb") as handle:
            ctx_raw = handle.read()
        _assert(draft.get("source_header_sha256") == ledger_common.canonical_header_sha256(source_header), "example draft header hash must match source")
        _assert(draft.get("source_file_sha256") == _sha256_bytes(source_raw), "example draft source hash must match source")
        _assert(draft.get("context_sha256") == _sha256_bytes(ctx_raw), "example draft context hash must match context")
        ambiguities = draft.get("ambiguities", [])
        _assert(len(ambiguities) == 5, "example draft should carry all synthetic ambiguities")

        # Read-only preview shows every ambiguity and the first rows, writes nothing.
        rc, preview, err = _run_cli(safe_convert.main, [
            "preview", "--source", source_path, "--mapping", draft_path, "--context", ctx_path,
        ])
        _assert(rc == 0, "example preview failed: %s %s" % (preview, err))
        _assert("ambiguities (%d):" % len(ambiguities) in preview, "preview missing ambiguity count")
        for item in ambiguities:
            _assert(item["id"] in preview and item["question"] in preview, "preview missing ambiguity detail")
            _assert(item["draft_choice"] in preview, "preview missing draft choice")
            for candidate in item["candidates"]:
                _assert(candidate in preview, "preview missing candidate")
        _assert("source rows (first 20 of 2):" in preview, "preview missing source rows summary")
        _assert("mapped output rows (first 20 of 1):" in preview, "preview missing mapped rows summary")

        confirmed_path = os.path.join(tmp, "mapping.confirmed.json")
        out_path = os.path.join(tmp, "out", "standard.csv")
        receipt_dir = os.path.join(tmp, "receipts")

        # Draft cannot run and leaves no artifact or receipt.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_not_confirmed", "draft run should be rejected")
        _assert(not os.path.exists(out_path) and not os.path.exists(receipt_dir), "draft run must not leave output or receipts")

        # Choosing a candidate that differs from draft_choice aborts without confirming.
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text="2\n")
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_ambiguity_requires_new_draft", "differences from draft_choice must abort")
        _assert(not os.path.exists(confirmed_path), "aborted confirm wrote a confirmed mapping")

        # Final CONFIRM is still required after resolving every ambiguity.
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text=("1\n" * len(ambiguities)) + "no\n")
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "confirmation_aborted", "declined final CONFIRM must abort")
        _assert(not os.path.exists(confirmed_path), "declined confirm wrote a confirmed mapping")

        # Explicit per-ambiguity confirmation generates the confirmed mapping.
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", source_path, "--mapping", draft_path,
            "--context", ctx_path, "--out", confirmed_path,
        ], stdin_text=("1\n" * len(ambiguities)) + "CONFIRM\n")
        _assert(rc == 0, "example confirm failed: %s %s" % (out, err))
        confirm_payload = _last_json_line(out)
        _assert(
            confirm_payload.get("mapping_status") == "confirmed"
            and confirm_payload.get("ambiguities_confirmed") == len(ambiguities),
            "confirm output mismatch: %s" % out,
        )
        _assert(os.path.isfile(confirmed_path), "confirmed mapping not written")
        with open(confirmed_path, "r", encoding="utf-8") as handle:
            confirmed_obj = json.load(handle)
        _assert(confirmed_obj.get("status") == "confirmed", "confirmed status missing")
        _assert(len(confirmed_obj.get("confirmations", [])) == 1, "confirmation record missing")
        record = confirmed_obj["confirmations"][0]
        _assert(
            record.get("method") == "interactive_confirm"
            and record.get("draft_mapping_sha256") == safe_convert._draft_mapping_sha256(draft),
            "confirmation record hashes mismatch",
        )
        resolutions = record.get("ambiguity_resolutions", [])
        _assert(len(resolutions) == len(ambiguities), "confirmation must resolve every ambiguity")
        expected_ids = [item["id"] for item in ambiguities]
        _assert([item["id"] for item in resolutions] == expected_ids, "resolution order/ids mismatch")
        for item, resolution in zip(ambiguities, resolutions):
            _assert(resolution["choice"] == item["draft_choice"], "resolution choice mismatch")

        # Run twice: output bytes and receipt bytes are deterministic.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "example run failed: %s %s" % (out, err))
        run_payload = _last_json_line(out)
        _assert(
            run_payload.get("ok") is True
            and run_payload.get("mode") == "strict_context"
            and run_payload.get("deliverable") is True
            and run_payload.get("verdict") == "ok"
            and run_payload.get("input_data_rows") == 2
            and run_payload.get("output_data_rows") == 1
            and run_payload.get("excluded_count") == 1,
            "example run output mismatch: %s" % out,
        )
        with open(out_path, "rb") as handle:
            output_raw = handle.read()
        _assert(_sha256_bytes(output_raw) == run_payload.get("output_sha256"), "example output hash mismatch")
        run_dirs = [name for name in os.listdir(receipt_dir) if os.path.isdir(os.path.join(receipt_dir, name))]
        _assert(len(run_dirs) == 1, "expected one example receipt directory")
        receipt_path = os.path.join(receipt_dir, run_dirs[0], "rstar-artifact-receipt.v1.json")
        with open(receipt_path, "rb") as handle:
            receipt_raw = handle.read()
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "second example run failed")
        with open(out_path, "rb") as handle:
            _assert(handle.read() == output_raw, "example run bytes are not deterministic")
        with open(receipt_path, "rb") as handle:
            _assert(handle.read() == receipt_raw, "example receipt bytes are not deterministic")

        # Verify recomputes and checks the receipt.
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 0, "example verify failed: %s %s" % (out, err))
        verify_payload = _last_json_line(out)
        _assert(
            verify_payload.get("ok") is True
            and verify_payload.get("mode") == "strict_context"
            and verify_payload.get("deliverable") is True
            and verify_payload.get("verdict") == "ok"
            and verify_payload.get("output_sha256") == run_payload.get("output_sha256"),
            "example verify output mismatch: %s" % out,
        )
        out_header, out_rows = ledger_common.read_csv_bytes(output_raw)
        _assert(tuple(out_header) == ledger_common.STANDARD_HEADERS and len(out_rows) == 1, "example output table shape mismatch")
        _assert(out_rows[0][1][:5] == ["支出", "2026-08-21 08:30:00", "餐饮", "咖啡", "12.00"], "example output row mismatch")

        # Negative: tampered receipt / missing receipt / tampered artifact.
        with open(receipt_path, "wb") as handle:
            handle.write(receipt_raw.replace(b'"verdict":"ok"', b'"verdict":"bad"', 1))
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "receipt_mismatch", "tampered receipt must fail")
        with open(receipt_path, "wb") as handle:
            handle.write(receipt_raw)
        empty_receipts = os.path.join(tmp, "empty-receipts")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", empty_receipts,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "receipt_missing", "missing receipt must fail")
        with open(out_path, "wb") as handle:
            handle.write(output_raw + b"\n")
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", source_path, "--mapping", confirmed_path,
            "--context", ctx_path, "--artifact", out_path, "--receipt-dir", receipt_dir,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "artifact_mismatch", "tampered artifact must fail")
        with open(out_path, "wb") as handle:
            handle.write(output_raw)

        # Negative: confirmed mapping missing ambiguity resolutions.
        for missing_resolutions, expected_code in (
            ([], "mapping_ambiguity_unconfirmed"),
            ([{"id": ambiguities[0]["id"], "choice": ambiguities[0]["draft_choice"]}], "mapping_ambiguity_unconfirmed"),
            ([{"id": item["id"], "choice": item["candidates"][-1] if item["candidates"][-1] != item["draft_choice"] else item["candidates"][0]} for item in ambiguities], "mapping_ambiguity_mismatch"),
        ):
            forged = json.loads(json.dumps(confirmed_obj))
            forged["confirmations"][0]["ambiguity_resolutions"] = missing_resolutions
            forged_path = os.path.join(tmp, "mapping.unresolved.json")
            _write_json_file(forged_path, forged)
            forged_out = os.path.join(tmp, "forged-out.csv")
            forged_receipts = os.path.join(tmp, "forged-receipts")
            rc, out, err = _run_cli(safe_convert.main, [
                "run", "--source", source_path, "--mapping", forged_path,
                "--context", ctx_path, "--out", forged_out, "--receipt-dir", forged_receipts,
            ])
            _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == expected_code, "unresolved ambiguity mismatch: %s" % out)
            _assert(not os.path.exists(forged_out) and not os.path.exists(forged_receipts), "unresolved ambiguity left artifacts")

        # Negative: semantic tamper after confirmation.
        tampered = json.loads(json.dumps(confirmed_obj))
        tampered["enums"]["小类"]["早餐"] = "正餐"
        tampered_path = os.path.join(tmp, "mapping.tampered.json")
        _write_json_file(tampered_path, tampered)
        tampered_out = os.path.join(tmp, "tampered.csv")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", tampered_path,
            "--context", ctx_path, "--out", tampered_out,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_confirmation_mismatch", "tampered mapping must fail run")
        _assert(not os.path.exists(tampered_out), "tampered mapping left output")

        # Negative: header fingerprint mismatch / altered source header.
        bad_header_draft = json.loads(json.dumps(draft))
        bad_header_draft["source_header_sha256"] = "0" * 64
        bad_header_path = os.path.join(tmp, "mapping.bad-header.json")
        _write_json_file(bad_header_path, bad_header_draft)
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", bad_header_path,
            "--context", ctx_path, "--out", os.path.join(tmp, "bad-header.csv"),
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_header_hash_mismatch", "bad header hash must fail")
        altered_source = os.path.join(tmp, "altered-source.csv")
        with open(altered_source, "wb") as handle:
            handle.write(source_raw.replace("时间,类型".encode("utf-8"), "交易时间,交易类型".encode("utf-8"), 1))
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", altered_source, "--mapping", confirmed_path,
            "--context", ctx_path, "--out", os.path.join(tmp, "altered.csv"),
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_header_hash_mismatch", "altered source header must fail")

        # Negative: missing strict context on preview/run.
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", source_path, "--mapping", confirmed_path,
            "--out", os.path.join(tmp, "no-ctx.csv"),
        ])
        _assert(rc == 2 and json.loads(out)["errors"][0]["code"] == "context_required", "missing context must fail with context_required")

        # Negative: missing source_header_row.
        missing_row = json.loads(json.dumps(draft))
        del missing_row["source_header_row"]
        missing_row_path = os.path.join(tmp, "mapping.missing-header-row.json")
        _write_json_file(missing_row_path, missing_row)
        rc, out, err = _run_cli(safe_convert.main, [
            "preview", "--source", source_path, "--mapping", missing_row_path, "--context", ctx_path,
        ])
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_incomplete", "missing source_header_row must fail")

        # Second synthetic flow: WeChat fixture exercises constants, symbol cleanup and refund exclusion.
        wx_source = os.path.join(examples_dir, "third-party-synthetic", "wechat-pay.csv")
        wx_draft = os.path.join(examples_dir, "third-party-synthetic", "wechat-pay.mapping.draft.json")
        with open(wx_draft, "r", encoding="utf-8") as handle:
            wx_draft_obj = json.load(handle)
        rc, preview, err = _run_cli(safe_convert.main, [
            "preview", "--source", wx_source, "--mapping", wx_draft, "--context", ctx_path,
        ])
        _assert(rc == 0, "wechat preview failed: %s %s" % (preview, err))
        _assert("ambiguities (%d):" % len(wx_draft_obj["ambiguities"]) in preview, "wechat preview missing ambiguities")
        wx_confirmed = os.path.join(tmp, "wechat.confirmed.json")
        rc, out, err = _run_cli(safe_convert.main, [
            "confirm", "--source", wx_source, "--mapping", wx_draft,
            "--context", ctx_path, "--out", wx_confirmed,
        ], stdin_text=("1\n" * len(wx_draft_obj["ambiguities"])) + "CONFIRM\n")
        _assert(rc == 0, "wechat confirm failed: %s %s" % (out, err))
        wx_out = os.path.join(tmp, "wechat-out", "standard.csv")
        wx_receipts = os.path.join(tmp, "wechat-receipts")
        rc, out, err = _run_cli(safe_convert.main, [
            "run", "--source", wx_source, "--mapping", wx_confirmed,
            "--context", ctx_path, "--out", wx_out, "--receipt-dir", wx_receipts,
        ])
        _assert(rc == 0, "wechat run failed: %s %s" % (out, err))
        wx_payload = _last_json_line(out)
        _assert(
            wx_payload.get("input_data_rows") == 2
            and wx_payload.get("output_data_rows") == 1
            and wx_payload.get("excluded_count") == 1,
            "wechat row conservation mismatch",
        )
        rc, out, err = _run_cli(safe_convert.main, [
            "verify", "--source", wx_source, "--mapping", wx_confirmed,
            "--context", ctx_path, "--artifact", wx_out, "--receipt-dir", wx_receipts,
        ])
        _assert(rc == 0, "wechat verify failed: %s %s" % (out, err))
        with open(wx_out, "rb") as handle:
            wx_output_raw = handle.read()
        wx_header, wx_rows = ledger_common.read_csv_bytes(wx_output_raw)
        _assert(tuple(wx_header) == ledger_common.STANDARD_HEADERS and len(wx_rows) == 1, "wechat output shape mismatch")
        wx_row = wx_rows[0][1]
        _assert(
            wx_row[:6] == ["支出", "2026-08-15 09:10:00", "餐饮", "咖啡", "12.34", "示例现金"]
            and wx_row[12] == "合成备注",
            "wechat mapped row mismatch: %s" % wx_row,
        )
        wx_run_dirs = [name for name in os.listdir(wx_receipts) if os.path.isdir(os.path.join(wx_receipts, name))]
        _assert(len(wx_run_dirs) == 1, "expected one wechat receipt directory")
        with open(os.path.join(wx_receipts, wx_run_dirs[0], "rstar-artifact-receipt.v1.json"), "r", encoding="utf-8") as handle:
            wx_receipt = json.load(handle)
        _assert(wx_receipt["work_units"][0]["excluded"][0]["reason"] == "refund", "wechat refund exclusion missing from receipt")

        # Preview caps source and mapped rows at 20.
        many_header = ["时间", "类型", "分类", "二级分类", "金额", "账户", "备注", "标签"]
        many_rows = [
            ["2026-08-21 08:30:00", "支出", "餐饮", "早餐", "12.00", "示例现金", "合成%d" % (index + 1), "标签"]
            for index in range(25)
        ]
        many_raw = ledger_common.write_csv_bytes(many_header, many_rows, include_bom=True)
        many_source = os.path.join(tmp, "many.csv")
        with open(many_source, "wb") as handle:
            handle.write(many_raw)
        many_draft = json.loads(json.dumps(draft))
        many_draft["source_header_row"] = 1
        many_draft["source_file_sha256"] = _sha256_bytes(many_raw)
        many_draft["ambiguities"] = []
        many_draft["confirmations"] = []
        many_draft_path = os.path.join(tmp, "many.draft.json")
        _write_json_file(many_draft_path, many_draft)
        rc, preview, err = _run_cli(safe_convert.main, [
            "preview", "--source", many_source, "--mapping", many_draft_path, "--context", ctx_path,
        ])
        _assert(rc == 0, "25-row preview failed: %s %s" % (preview, err))
        _assert("source rows (first 20 of 25):" in preview, "preview must cap source rows at 20")
        _assert("mapped output rows (first 20 of 25):" in preview, "preview must cap output rows at 20")
        _assert("source row 2:" in preview and "source row 22:" not in preview, "preview source row cap mismatch")
        _assert("output row 20:" in preview and "output row 21:" not in preview, "preview output row cap mismatch")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 24


def test_third_party_header_vectors(layout):
    skill_dir = layout["skill_dir"]
    vec_path = os.path.join(skill_dir, "test-vectors", "third-party-header-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    cases = data.get("cases", [])
    _assert(len(cases) == 8, "expected 8 third-party header vectors")
    sources = set(case.get("source") for case in cases)
    expected_sources = {"微信支付", "支付宝", "美团", "京东", "银行对账单", "钱迹", "鲨鱼记账", "随手记"}
    _assert(sources == expected_sources, "third-party header vectors must cover 8 sources")
    for case in cases:
        fixture = os.path.join(skill_dir, case["fixture"])
        _assert(os.path.isfile(fixture), "missing third-party fixture: " + case["fixture"])
        if case.get("format") == "csv":
            _raw, records = _read_csv_records(fixture)
            header_index = int(case.get("preamble_rows", 0))
            header = [cell.strip() for cell in records[header_index]]
            _assert(header == list(case["headers"]), "fixture header differs from vector headers: " + case["id"])
            all_headers = set(header)
        else:
            with open(fixture, "r", encoding="utf-8") as handle:
                fixture_obj = json.load(handle)
            actual_sheets = dict((sheet["name"], list(sheet["headers"])) for sheet in fixture_obj.get("sheets", []))
            expected_sheets = case.get("headers_by_sheet", {})
            _assert(set(actual_sheets) == set(expected_sheets), "fixture sheets differ from vector: " + case["id"])
            for name, headers in expected_sheets.items():
                _assert(actual_sheets[name] == list(headers), "fixture sheet headers differ: " + case["id"])
            all_headers = set()
            for headers in expected_sheets.values():
                all_headers.update(headers)
        _assert(
            set(case.get("bindings", {})) == set(ledger_common.STANDARD_HEADERS),
            "vector bindings must cover all 18 target columns: " + case["id"],
        )
        ignored = case.get("ignored_columns", [])
        ignored_names = set()
        for item in ignored:
            column = item.get("column")
            _assert(column in all_headers, "ignored column is not in fixture headers: " + case["id"])
            _assert(column not in ignored_names, "duplicate ignored column: " + case["id"])
            _assert(isinstance(item.get("reason"), str) and item["reason"].strip() != "", "ignored column needs a reason")
            ignored_names.add(column)
            for binding_value in case.get("bindings", {}).values():
                _assert(
                    not (
                        binding_value == column
                        or binding_value.startswith(column + "（")
                        or binding_value.startswith(column + "/")
                        or binding_value.startswith(column + " ")
                    ),
                    "column is both bound and ignored in vector %s: %s" % (case["id"], column),
                )
        bindings_text = list(case.get("bindings", {}).values())
        for column in all_headers:
            if column in ignored_names:
                continue
            _assert(
                any(column in value for value in bindings_text),
                "fixture header column is neither bound nor ignored in vector %s: %s" % (case["id"], column),
            )
    bank = next(case for case in cases if case["id"] == "bank-statement-synthetic-minimal")
    _assert("币种" in bank["bindings"], "bank vector must keep 币种 binding")
    _assert("币种" not in set(item["column"] for item in bank["ignored_columns"]), "bank vector 币种 must not be both bound and ignored")
    shouji = next(case for case in cases if case["id"] == "shouji-synthetic-minimal")
    _assert("成员" not in set(item["column"] for item in shouji["ignored_columns"]), "shouji vector 成员 must not be both bound and ignored")
    mapping_cases_path = os.path.join(skill_dir, "test-vectors", "mapping-cases.json")
    _assert(os.path.isfile(mapping_cases_path), "missing mapping-cases.json")
    with open(mapping_cases_path, "r", encoding="utf-8") as handle:
        mapping_cases = json.load(handle)
    _assert(len(mapping_cases.get("positive", [])) >= 1, "mapping cases need a positive flow")
    expected_negative = {
        "draft-direct-run",
        "tampered-confirmed-mapping",
        "unconfirmed-ambiguity",
        "header-fingerprint-mismatch",
        "missing-strict-context",
        "bad-receipt",
    }
    actual_negative = set(case.get("id") for case in mapping_cases.get("negative", []))
    _assert(expected_negative <= actual_negative, "mapping cases missing required negative samples")
    return 10


def _zip_pairs(raw):
    with zipfile.ZipFile(io.BytesIO(raw), "r") as archive:
        return [(info.filename, archive.read(info.filename)) for info in archive.infolist()]


def _zip_bytes_from_pairs(pairs):
    buf = io.BytesIO()
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, body in pairs:
                archive.writestr(name, body)
    return buf.getvalue()


def _zip_entry(pairs, name):
    for entry_name, body in pairs:
        if entry_name == name:
            return body
    raise TestFailure("missing zip entry: " + name)


def _zip_replace(pairs, name, transform):
    out = []
    replaced = False
    for entry_name, body in pairs:
        if entry_name == name and not replaced:
            out.append((entry_name, transform(body)))
            replaced = True
        else:
            out.append((entry_name, body))
    _assert(replaced, "zip entry not replaced: " + name)
    return out


def _must_replace_bytes(data, old, new):
    _assert(old in data, "mutation target text missing")
    return data.replace(old, new, 1)


def _mutate_csv_bytes(raw, mutation):
    if mutation == "bad_account_row":
        return _must_replace_bytes(raw, "示例银行卡".encode("utf-8"), "不存在账户".encode("utf-8"))
    text = raw.decode("utf-8-sig")
    lines = text.split("\n")
    header_cells = lines[0].split(",")
    if mutation == "append_header_column":
        lines[0] = lines[0] + ",extra"
    elif mutation == "remove_last_header_column":
        lines[0] = ",".join(header_cells[:-1])
    elif mutation == "rename_last_header_column":
        header_cells[-1] = "汇率X"
        lines[0] = ",".join(header_cells)
    elif mutation == "replace_header_unknown":
        lines[0] = "A,B,C"
    else:
        raise TestFailure("unknown csv mutation: " + mutation)
    return "\n".join(lines).encode("utf-8")


def _mutate_xlsx_bytes(raw, mutation):
    if mutation == "not_a_zip":
        return b"not an xlsx zip archive"
    if mutation == "oversized_xml":
        pairs = _zip_pairs(raw)
        big = b"<worksheet>" + (b" " * (ledger_common.MAX_XML_BYTES + 16)) + b"</worksheet>"
        pairs = _zip_replace(pairs, "xl/worksheets/sheet1.xml", lambda _body: big)
        return _zip_bytes_from_pairs(pairs)
    if mutation == "duplicate_zip_entry":
        pairs = _zip_pairs(raw)
        pairs.append(("xl/workbook.xml", _zip_entry(pairs, "xl/workbook.xml")))
        return _zip_bytes_from_pairs(pairs)
    if mutation == "too_many_zip_entries":
        pairs = _zip_pairs(raw)
        for index in range(1020):
            pairs.append(("junk-" + str(index), b"x"))
        return _zip_bytes_from_pairs(pairs)
    pairs = _zip_pairs(raw)
    if mutation == "remove_sheet_receivable":
        pairs = _zip_replace(
            pairs,
            "xl/workbook.xml",
            lambda body: _must_replace_bytes(
                body,
                '<sheet name="应收" sheetId="6" r:id="rId6"/>'.encode("utf-8"),
                b"",
            ),
        )
    elif mutation == "add_extra_sheet":
        pairs = _zip_replace(
            pairs,
            "xl/workbook.xml",
            lambda body: _must_replace_bytes(
                body,
                b"</sheets>",
                '<sheet name="Sheet7" sheetId="7" r:id="rId7"/></sheets>'.encode("utf-8"),
            ),
        )
        pairs = _zip_replace(
            pairs,
            "xl/_rels/workbook.xml.rels",
            lambda body: _must_replace_bytes(
                body,
                b"</Relationships>",
                (
                    '<Relationship Id="rId7" '
                    'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
                    'Target="worksheets/sheet7.xml"/></Relationships>'
                ).encode("utf-8"),
            ),
        )
    elif mutation == "duplicate_sheet_name":
        pairs = _zip_replace(
            pairs,
            "xl/workbook.xml",
            lambda body: _must_replace_bytes(
                body,
                '<sheet name="收入" sheetId="2" r:id="rId2"/>'.encode("utf-8"),
                '<sheet name="支出" sheetId="2" r:id="rId2"/>'.encode("utf-8"),
            ),
        )
    elif mutation == "rename_xlsx_header":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(body, ">金额<".encode("utf-8"), ">amount<".encode("utf-8")),
        )
    elif mutation == "remove_xlsx_header_cell":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(
                body,
                '<c r="J1" t="inlineStr"><is><t xml:space="preserve">收付</t></is></c>'.encode("utf-8"),
                b"",
            ),
        )
    elif mutation == "add_xlsx_header_cell":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(
                body,
                b"</row>",
                (
                    '<c r="K1" t="inlineStr"><is><t xml:space="preserve">额外</t></is></c></row>'
                ).encode("utf-8"),
            ),
        )
    elif mutation == "add_xlsx_row_cell":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(
                body,
                b"</row><row r=\"3\">",
                (
                    '<c r="K2" t="inlineStr"><is><t xml:space="preserve">多余</t></is></c>'
                    '</row><row r="3">'
                ).encode("utf-8"),
            ),
        )
    elif mutation == "add_formula":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: _must_replace_bytes(
                body,
                b"</sheetData>",
                b'<row r="99"><c r="A99"><f>1+1</f><v>2</v></c></row></sheetData>',
            ),
        )
    elif mutation == "add_dtd":
        pairs = _zip_replace(
            pairs,
            "xl/worksheets/sheet1.xml",
            lambda body: b'<!DOCTYPE foo [<!ENTITY xxe "boom">]>' + body,
        )
    elif mutation == "add_unsafe_zip_path":
        pairs.append(("../evil.xml", b"<x/>"))
    else:
        raise TestFailure("unknown xlsx mutation: " + mutation)
    return _zip_bytes_from_pairs(pairs)


def _negative_failure(out, rc, expected_rc, expected_code, label):
    _assert(rc == expected_rc, "negative %s: expected rc %d, got %d out=%r" % (label, expected_rc, rc, out))
    _assert(out.strip() != "", "negative %s: expected JSON failure output" % label)
    payload = _last_json_line(out)
    _assert(
        payload.get("ok") is False and payload.get("mode") == "strict_context" and payload.get("deliverable") is False,
        "negative %s: failure payload shape mismatch: %s" % (label, out),
    )
    codes = [item.get("code") for item in payload.get("errors", [])]
    _assert(
        expected_code in codes,
        "negative %s: expected code %s, got %s" % (label, expected_code, codes),
    )


def test_legacy_adapters(layout):
    skill_dir = layout["skill_dir"]
    vec_path = os.path.join(skill_dir, "test-vectors", "legacy-adapter-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/legacy-adapter-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    _assert(data.get("schema") == "rstar-legacy-adapter-cases.v1", "legacy adapter vector schema mismatch")
    ctx_rel = data.get("strict_context", "examples/sample-ledger-context.json")
    ctx_path = _example_path(layout, ctx_rel)
    _assert(os.path.isfile(ctx_path), "missing legacy adapter strict context fixture")
    with open(ctx_path, "rb") as handle:
        ctx_raw = handle.read()
    ledger_ctx = ledger_common.parse_strict_context_bytes(ctx_raw)

    headers = data.get("headers", {})
    expected_header_keys = {
        "legacy_csv_v1",
        "legacy_csv_v2",
        "legacy_csv_v3",
        "legacy_csv_v4",
        "legacy_six_sheet_xlsx",
    }
    _assert(set(headers.keys()) == expected_header_keys, "legacy adapter vector header keys mismatch")
    for header_key, spec in headers.items():
        columns = tuple(spec["columns"])
        _assert(
            ledger_common.canonical_header_sha256(columns) == spec["header_sha256"],
            "legacy adapter vector header fingerprint mismatch: " + header_key,
        )
    _assert(len(headers["legacy_six_sheet_xlsx"]["sheets"]) == 6, "six-sheet vector must name six sheets")
    _assert(
        tuple(headers["legacy_csv_v4"]["columns"]) == tuple(ledger_common.LEGACY_CSV_V4_HEADER)
        and tuple(headers["legacy_csv_v1"]["columns"]) == tuple(ledger_common.LEGACY_CSV_V1_HEADER)
        and tuple(headers["legacy_csv_v2"]["columns"]) == tuple(ledger_common.LEGACY_CSV_V2_HEADER)
        and tuple(headers["legacy_csv_v3"]["columns"]) == tuple(ledger_common.LEGACY_CSV_V3_HEADER),
        "legacy CSV vector headers differ from ledger_common constants",
    )
    _assert(
        convert_rstar_legacy_csv.ADAPTER_ID == "legacy-rstar-csv"
        and convert_rstar_legacy_csv.ADAPTER_VERSION == "1.0.0"
        and convert_rstar_legacy_csv.HEADER_FINGERPRINTS["v4"] == headers["legacy_csv_v4"]["header_sha256"]
        and convert_rstar_legacy_csv.HEADER_FINGERPRINTS["v1"] == headers["legacy_csv_v1"]["header_sha256"]
        and convert_rstar_legacy_csv.HEADER_FINGERPRINTS["v2"] == headers["legacy_csv_v2"]["header_sha256"]
        and convert_rstar_legacy_csv.HEADER_FINGERPRINTS["v3"] == headers["legacy_csv_v3"]["header_sha256"],
        "legacy CSV adapter metadata/fingerprints mismatch",
    )
    _assert(
        convert_rstar_legacy_xlsx.ADAPTER_ID == "legacy-rstar-6sheet-xlsx"
        and convert_rstar_legacy_xlsx.ADAPTER_VERSION == "1.0.0"
        and convert_rstar_legacy_xlsx.SHEET_HEADER_FINGERPRINT == headers["legacy_six_sheet_xlsx"]["header_sha256"]
        and tuple(convert_rstar_legacy_xlsx.SHEET_ORDER) == tuple(headers["legacy_six_sheet_xlsx"]["sheets"])
        and tuple(convert_rstar_legacy_xlsx.SHEET_HEADER) == tuple(headers["legacy_six_sheet_xlsx"]["columns"]),
        "legacy six-sheet XLSX adapter metadata/fingerprints mismatch",
    )
    scripts_dir = os.path.join(skill_dir, "scripts")
    _assert(
        not any(name.startswith("convert_xiaoxing") for name in os.listdir(scripts_dir)),
        "no convert_xiaoxing fixed adapter script is shipped",
    )

    tmp = tempfile.mkdtemp(prefix="rstar-legacy-adapter-selftest-")
    positive = {}
    steps = 0
    try:
        cases = data.get("cases", [])
        _assert(len(cases) >= 10, "expected at least 10 legacy adapter positive vectors")
        _assert(
            set(case["adapter"] for case in cases) == {"legacy-rstar-csv", "legacy-rstar-6sheet-xlsx"},
            "legacy adapter vectors must cover both fixed adapters",
        )
        seen_ids = set()
        canceled_tested = {}
        for index, case in enumerate(cases):
            cid = case["id"]
            _assert(cid not in seen_ids, "duplicate legacy adapter case id: " + cid)
            seen_ids.add(cid)
            module = convert_rstar_legacy_csv if case["adapter"] == "legacy-rstar-csv" else convert_rstar_legacy_xlsx
            _assert(module is not None, "unknown adapter in vector: " + case["adapter"])
            src_rel = case["source"]
            exp_rel = case["expected_csv"]
            src_path = _example_path(layout, src_rel)
            exp_path = _example_path(layout, exp_rel)
            _assert(os.path.isfile(src_path), "missing legacy fixture: " + src_rel)
            _assert(os.path.isfile(exp_path), "missing legacy expected output: " + exp_rel)
            with open(src_path, "rb") as handle:
                source_raw = handle.read()
            with open(exp_path, "rb") as handle:
                expected_raw = handle.read()
            _assert(_sha256_bytes(source_raw) == case["source_sha256"], "fixture sha mismatch: " + cid)
            _assert(_sha256_bytes(expected_raw) == case["expected_sha256"], "expected output sha mismatch: " + cid)
            _assert(module.ADAPTER_ID == case["adapter"], "vector adapter id mismatch: " + cid)
            _assert(module.ADAPTER_VERSION == case["adapter_version"], "vector adapter version mismatch: " + cid)

            # Direct loader check: plan fields, fingerprints, confirmations and prompt metadata.
            state = module.load_source(src_path, source_raw, ctx_raw, ledger_ctx, None)
            plan = state["plan"]
            _assert(
                plan["schema"] == "rstar-adapter-plan.v1"
                and plan["adapter_id"] == case["adapter"]
                and plan["adapter_version"] == case["adapter_version"]
                and plan["source_version"] == case["source_version"]
                and plan["header_sha256"] == case["header_sha256"]
                and plan["source_file_sha256"] == case["source_sha256"]
                and plan["context_sha256"] == _sha256_bytes(ctx_raw)
                and plan["input_data_rows"] == case["input_data_rows"],
                "adapter plan mismatch: " + cid,
            )
            _assert(
                [item["id"] for item in plan["confirmations"]] == case["confirmation_ids"],
                "adapter plan confirmation ids mismatch: " + cid,
            )
            for item in plan["confirmations"]:
                _assert(
                    item.get("candidates") and item["draft_choice"] in item["candidates"],
                    "adapter plan confirmation candidates invalid: " + cid,
                )

            # Read-only preview prints plan and confirmations; writes no files.
            rc, out, err = _run_cli(module.main, [
                "preview", "--source", src_path, "--context", ctx_path,
            ])
            _assert(rc == 0, "legacy preview failed for %s: %s %s" % (cid, out, err))
            _assert("adapter_id: " + case["adapter"] in out, "preview missing adapter id: " + cid)
            _assert("header_sha256: " + case["header_sha256"] in out, "preview missing header hash: " + cid)
            _assert(
                "confirmations (%d):" % len(case["confirmation_ids"]) in out,
                "preview confirmation count mismatch: " + cid,
            )
            for item in plan["confirmations"]:
                _assert(
                    item["id"] in out and item["topic"] in out and item["draft_choice"] in out,
                    "preview missing confirmation detail: " + cid,
                )
            steps += 1

            # Cancel candidate must abort confirmation and write nothing.
            if plan["confirmations"] and not canceled_tested.get(case["adapter"]):
                first_item = plan["confirmations"][0]
                _assert(
                    convert_legacy_common.CANCEL_CHOICE in first_item["candidates"],
                    "adapter confirmation must offer cancel candidate: " + cid,
                )
                cancel_answer = str(first_item["candidates"].index(convert_legacy_common.CANCEL_CHOICE) + 1) + "\n"
                cancel_path = os.path.join(tmp, "cancel-" + case["adapter"] + ".json")
                rc, out, err = _run_cli(module.main, [
                    "confirm", "--source", src_path, "--context", ctx_path, "--out", cancel_path,
                ], stdin_text=cancel_answer)
                _assert(rc == 1, "adapter cancel must fail rc 1 for %s: %s" % (cid, out))
                _assert(_last_json_line(out)["errors"][0]["code"] == "needs_user_confirmation", "adapter cancel code mismatch")
                _assert(not os.path.exists(cancel_path), "adapter cancel wrote confirmed file")
                canceled_tested[case["adapter"]] = True
                steps += 1

            work_dir = os.path.join(tmp, "pos-%03d" % index)
            os.makedirs(work_dir)
            confirmed_path = os.path.join(work_dir, "confirmed.json")
            rc, out, err = _run_cli(module.main, [
                "confirm", "--source", src_path, "--context", ctx_path, "--out", confirmed_path,
            ], stdin_text=case["interactive_input"])
            _assert(rc == 0, "legacy confirm failed for %s: %s %s" % (cid, out, err))
            confirm_payload = _last_json_line(out)
            _assert(
                confirm_payload.get("ok") is True
                and confirm_payload.get("mode") == "strict_context"
                and confirm_payload.get("deliverable") is True
                and confirm_payload.get("command") == "confirm"
                and confirm_payload.get("adapter_id") == case["adapter"]
                and confirm_payload.get("source_version") == case["source_version"]
                and confirm_payload.get("header_sha256") == case["header_sha256"]
                and confirm_payload.get("mapping_status") == "confirmed"
                and confirm_payload.get("confirmations_confirmed") == len(case["confirmation_ids"]),
                "confirm output mismatch for %s: %s" % (cid, out),
            )
            _assert(os.path.isfile(confirmed_path), "confirmed adapter file missing: " + cid)
            with open(confirmed_path, "rb") as handle:
                confirmed_raw = handle.read()
            confirmed_obj = json.loads(confirmed_raw.decode("utf-8"))
            _assert(
                confirmed_obj.get("schema") == "rstar-adapter-confirmation.v1"
                and confirmed_obj.get("status") == "confirmed"
                and confirmed_obj.get("adapter_id") == case["adapter"]
                and confirmed_obj.get("adapter_version") == case["adapter_version"]
                and confirmed_obj.get("source_version") == case["source_version"]
                and confirmed_obj.get("header_sha256") == case["header_sha256"]
                and confirmed_obj.get("source_file_sha256") == case["source_sha256"]
                and confirmed_obj.get("context_sha256") == _sha256_bytes(ctx_raw)
                and confirmed_obj.get("draft_plan_sha256") == convert_legacy_common.plan_hash(plan)
                and confirmed_obj.get("method") == "interactive_confirm"
                and confirmed_obj.get("confirmed_by") == "local_user",
                "confirmed adapter metadata mismatch: " + cid,
            )
            _assert(
                confirmed_obj.get("resolutions") == case["resolutions"],
                "confirmed resolutions mismatch: " + cid,
            )
            steps += 1

            out_csv = os.path.join(work_dir, "out", "standard.csv")
            receipt_dir = os.path.join(work_dir, "receipts")
            rc, out, err = _run_cli(module.main, [
                "run", "--source", src_path, "--confirmed", confirmed_path,
                "--context", ctx_path, "--out", out_csv, "--receipt-dir", receipt_dir,
            ])
            _assert(rc == 0, "legacy run failed for %s: %s %s" % (cid, out, err))
            run_payload = _last_json_line(out)
            _assert(
                run_payload.get("ok") is True
                and run_payload.get("mode") == "strict_context"
                and run_payload.get("deliverable") is True
                and run_payload.get("command") == "run"
                and run_payload.get("adapter_id") == case["adapter"]
                and run_payload.get("adapter_version") == case["adapter_version"]
                and run_payload.get("source_version") == case["source_version"]
                and run_payload.get("header_sha256") == case["header_sha256"]
                and run_payload.get("verdict") == "ok"
                and run_payload.get("output_sha256") == case["expected_sha256"]
                and run_payload.get("input_data_rows") == case["input_data_rows"]
                and run_payload.get("output_data_rows") == case["output_data_rows"]
                and run_payload.get("excluded_count") == case["excluded_count"]
                and run_payload.get("total_amount_cents") == case["total_amount_cents"],
                "run output mismatch for %s: %s" % (cid, out),
            )
            with open(out_csv, "rb") as handle:
                output_raw = handle.read()
            _assert(output_raw == expected_raw, "run bytes differ from expected fixture: " + cid)
            _assert(
                _sha256_bytes(output_raw) == run_payload.get("output_sha256"),
                "run output hash mismatch: " + cid,
            )
            out_header, out_rows = ledger_common.read_csv_bytes(output_raw)
            _assert(tuple(out_header) == ledger_common.STANDARD_HEADERS, "run output header mismatch: " + cid)
            _assert(len(out_rows) == case["output_data_rows"], "run output row count mismatch: " + cid)
            validation = ledger_common.validate_table(out_header, out_rows, ledger_ctx)
            _assert(validation["ok"], "run output failed validation for %s: %s" % (cid, validation["errors"]))

            _assert(os.path.isfile(os.path.join(receipt_dir, "README")), "adapter receipt README missing: " + cid)
            run_dirs = [
                name for name in os.listdir(receipt_dir)
                if os.path.isdir(os.path.join(receipt_dir, name))
            ]
            _assert(len(run_dirs) == 1, "expected one adapter receipt run dir for %s" % cid)
            run_dir = os.path.join(receipt_dir, run_dirs[0])
            receipt_path = os.path.join(run_dir, "rstar-adapter-receipt.v1.json")
            confirmation_snapshot = os.path.join(run_dir, "rstar-adapter-confirmation.v1.json")
            context_snapshot = os.path.join(run_dir, "book-context.v1.json")
            for snapshot_path in (receipt_path, confirmation_snapshot, context_snapshot):
                _assert(os.path.isfile(snapshot_path), "adapter receipt file missing: " + os.path.basename(snapshot_path))
            with open(receipt_path, "rb") as handle:
                receipt_raw = handle.read()
            receipt_obj = json.loads(receipt_raw.decode("utf-8"))
            expected_units = list(convert_rstar_legacy_xlsx.SHEET_ORDER) if case["adapter"] == "legacy-rstar-6sheet-xlsx" else ["main"]
            _assert(
                receipt_obj.get("schema") == "rstar-adapter-receipt.v1"
                and receipt_obj.get("tool_version") == "2.0.0"
                and receipt_obj.get("adapter_id") == case["adapter"]
                and receipt_obj.get("adapter_version") == case["adapter_version"]
                and receipt_obj.get("source_version") == case["source_version"]
                and receipt_obj.get("header_sha256") == case["header_sha256"]
                and receipt_obj.get("verdict") == "ok"
                and receipt_obj.get("mode") == "strict_context"
                and receipt_obj.get("delivery") == "final"
                and receipt_obj.get("input_sha256") == case["source_sha256"]
                and receipt_obj.get("confirmation_sha256") == _sha256_bytes(confirmed_raw)
                and receipt_obj.get("context_sha256") == _sha256_bytes(ctx_raw)
                and receipt_obj.get("output_sha256") == case["expected_sha256"]
                and receipt_obj.get("output_format") == "csv"
                and receipt_obj.get("input_data_rows") == case["input_data_rows"]
                and receipt_obj.get("output_data_rows") == case["output_data_rows"]
                and receipt_obj.get("excluded_count") == case["excluded_count"]
                and receipt_obj.get("total_amount_cents") == case["total_amount_cents"]
                and receipt_obj.get("dropped_legacy_columns") == case["dropped_legacy_columns"]
                and [unit["unit"] for unit in receipt_obj.get("work_units", [])] == expected_units,
                "adapter receipt mismatch for %s: %s" % (cid, receipt_raw.decode("utf-8", "replace")),
            )
            with open(confirmation_snapshot, "rb") as handle:
                _assert(handle.read() == confirmed_raw, "confirmation snapshot mismatch: " + cid)
            with open(context_snapshot, "rb") as handle:
                _assert(handle.read() == ctx_raw, "context snapshot mismatch: " + cid)

            rc, out, err = _run_cli(module.main, [
                "verify", "--source", src_path, "--confirmed", confirmed_path,
                "--context", ctx_path, "--artifact", out_csv, "--receipt-dir", receipt_dir,
            ])
            _assert(rc == 0, "legacy verify failed for %s: %s %s" % (cid, out, err))
            verify_payload = _last_json_line(out)
            _assert(
                verify_payload.get("ok") is True
                and verify_payload.get("mode") == "strict_context"
                and verify_payload.get("deliverable") is True
                and verify_payload.get("command") == "verify"
                and verify_payload.get("adapter_id") == case["adapter"]
                and verify_payload.get("adapter_version") == case["adapter_version"]
                and verify_payload.get("source_version") == case["source_version"]
                and verify_payload.get("header_sha256") == case["header_sha256"]
                and verify_payload.get("verdict") == "ok"
                and verify_payload.get("output_sha256") == case["expected_sha256"],
                "verify output mismatch for %s: %s" % (cid, out),
            )

            # Deterministic replay to another output path and receipt snapshot bytes.
            out_csv2 = os.path.join(work_dir, "out2", "standard-2.csv")
            rc, out, err = _run_cli(module.main, [
                "run", "--source", src_path, "--confirmed", confirmed_path,
                "--context", ctx_path, "--out", out_csv2, "--receipt-dir", receipt_dir,
            ])
            _assert(rc == 0, "second legacy run failed for %s: %s %s" % (cid, out, err))
            with open(out_csv2, "rb") as handle:
                _assert(handle.read() == output_raw, "adapter output not deterministic: " + cid)
            with open(receipt_path, "rb") as handle:
                _assert(handle.read() == receipt_raw, "adapter receipt not deterministic: " + cid)
            run_dirs_after = [
                name for name in os.listdir(receipt_dir)
                if os.path.isdir(os.path.join(receipt_dir, name))
            ]
            _assert(run_dirs_after == run_dirs, "same confirmed replay created a duplicate receipt run dir: " + cid)
            rc, out, err = _run_cli(module.main, [
                "verify", "--source", src_path, "--confirmed", confirmed_path,
                "--context", ctx_path, "--artifact", out_csv2, "--receipt-dir", receipt_dir,
            ])
            _assert(rc == 0, "verify second output failed for %s: %s %s" % (cid, out, err))

            # Orphan cleanup on one case: staging/part/orphan dirs are removed, valid receipt remains.
            if index == 0:
                orphan_dir = os.path.join(receipt_dir, "orphan-run")
                os.makedirs(orphan_dir)
                with open(os.path.join(orphan_dir, "garbage.txt"), "wb") as handle:
                    handle.write(b"x")
                with open(os.path.join(receipt_dir, "leftover.part"), "wb") as handle:
                    handle.write(b"x")
                staging_dir = os.path.join(receipt_dir, "staging")
                os.makedirs(staging_dir)
                with open(os.path.join(staging_dir, "old.part"), "wb") as handle:
                    handle.write(b"x")
                output_staging_part = os.path.join(os.path.dirname(out_csv), ".rstar-adapter-staging-old.part")
                with open(output_staging_part, "wb") as handle:
                    handle.write(b"x")
                rc, out, err = _run_cli(module.main, [
                    "run", "--source", src_path, "--confirmed", confirmed_path,
                    "--context", ctx_path, "--out", out_csv, "--receipt-dir", receipt_dir,
                ])
                _assert(rc == 0, "adapter cleanup run failed: %s %s" % (out, err))
                _assert(not os.path.exists(orphan_dir), "adapter cleanup left orphan receipt dir")
                _assert(not os.path.exists(os.path.join(receipt_dir, "leftover.part")), "adapter cleanup left part file")
                _assert(not os.path.exists(staging_dir), "adapter cleanup left staging dir")
                _assert(not os.path.exists(output_staging_part), "adapter cleanup left output staging part")
                _assert(os.path.isfile(receipt_path), "adapter cleanup removed valid receipt")
                _assert(os.path.isfile(out_csv), "adapter cleanup removed published output")
                steps += 1

            # Both adapters can emit standard 18-column XLSX artifacts too (sheet 账单).
            if cid in ("csv-v4-normal", "xlsx-6sheet-normal"):
                out_xlsx = os.path.join(work_dir, "out-xlsx", "standard.xlsx")
                receipt_dir_xlsx = os.path.join(work_dir, "receipts-xlsx")
                rc, out, err = _run_cli(module.main, [
                    "run", "--source", src_path, "--confirmed", confirmed_path,
                    "--context", ctx_path, "--out", out_xlsx, "--receipt-dir", receipt_dir_xlsx,
                ])
                _assert(rc == 0, "legacy xlsx output run failed for %s: %s %s" % (cid, out, err))
                with open(out_xlsx, "rb") as handle:
                    xlsx_payload = handle.read()
                sheet_name, xlsx_header, xlsx_rows, xlsx_legacy = ledger_common.read_xlsx_bytes(xlsx_payload)
                _assert(
                    sheet_name == ledger_common.STANDARD_SHEET_NAME
                    and xlsx_header == ledger_common.STANDARD_HEADERS
                    and not xlsx_legacy,
                    "legacy adapter xlsx output shape mismatch: " + cid,
                )
                _assert(
                    [cells for _rn, cells in xlsx_rows] == [cells for _rn, cells in out_rows],
                    "legacy adapter xlsx output rows differ from csv: " + cid,
                )
                rc, out, err = _run_cli(module.main, [
                    "verify", "--source", src_path, "--confirmed", confirmed_path,
                    "--context", ctx_path, "--artifact", out_xlsx, "--receipt-dir", receipt_dir_xlsx,
                ])
                _assert(rc == 0, "legacy xlsx verify failed: %s %s" % (out, err))
                xlsx_run_dirs = [
                    name for name in os.listdir(receipt_dir_xlsx)
                    if os.path.isdir(os.path.join(receipt_dir_xlsx, name))
                ]
                _assert(len(xlsx_run_dirs) == 1, "expected one xlsx receipt dir for " + cid)
                with open(os.path.join(receipt_dir_xlsx, xlsx_run_dirs[0], "rstar-adapter-receipt.v1.json"), "r", encoding="utf-8") as handle:
                    xlsx_receipt = json.load(handle)
                _assert(
                    xlsx_receipt.get("output_format") == "xlsx"
                    and xlsx_receipt.get("output_sha256") == _sha256_bytes(xlsx_payload),
                    "legacy xlsx receipt mismatch: " + cid,
                )
                steps += 1

            positive[cid] = {
                "source_path": src_path,
                "source_raw": source_raw,
                "confirmed_path": confirmed_path,
                "confirmed_raw": confirmed_raw,
                "confirmed_obj": confirmed_obj,
                "out_path": out_csv,
                "output_raw": output_raw,
                "receipt_dir": receipt_dir,
                "receipt_path": receipt_path,
                "receipt_raw": receipt_raw,
                "confirmation_snapshot": confirmation_snapshot,
            }
            steps += 1

        negative_cases = data.get("negative_cases", [])
        _assert(len(negative_cases) >= 40, "expected at least 40 legacy adapter negative vectors")
        neg_seen = set()
        for index, desc in enumerate(negative_cases):
            label = desc["id"]
            _assert(label not in neg_seen, "duplicate legacy adapter negative id: " + label)
            neg_seen.add(label)
            adapter_id = desc["adapter"]
            module = convert_rstar_legacy_xlsx if adapter_id == convert_rstar_legacy_xlsx.ADAPTER_ID else convert_rstar_legacy_csv
            base_id = desc.get("base_case")
            if not base_id:
                base_id = "xlsx-6sheet-normal" if adapter_id == convert_rstar_legacy_xlsx.ADAPTER_ID else "csv-v4-normal"
            base = positive[base_id]
            action = desc["action"]
            mutation = desc.get("mutation", "same")
            expected_rc = desc.get("expect_rc", 1)
            expected_code = desc.get("expect_code")
            neg_dir = os.path.join(tmp, "neg-%03d" % index)
            os.makedirs(neg_dir)
            guard_out = None
            guard_receipts = None

            source_path = base["source_path"]
            source_raw = base["source_raw"]
            if mutation != "same":
                if adapter_id == convert_rstar_legacy_xlsx.ADAPTER_ID:
                    if mutation in ("xls_extension", "csv_extension"):
                        ext = ".xls" if mutation == "xls_extension" else ".csv"
                        source_path = os.path.join(neg_dir, "fixture" + ext)
                        source_raw = base["source_raw"]
                    elif mutation == "encrypted_entry":
                        enc_path = os.path.join(neg_dir, "encrypted.xlsx")
                        with open(enc_path, "wb") as handle:
                            handle.write(base["source_raw"])
                        _set_zip_encrypted_flag(enc_path)
                        with open(enc_path, "rb") as handle:
                            source_raw = handle.read()
                        source_path = os.path.join(neg_dir, "mutation.xlsx")
                    else:
                        source_raw = _mutate_xlsx_bytes(base["source_raw"], mutation)
                        source_path = os.path.join(neg_dir, "mutation.xlsx")
                    with open(source_path, "wb") as handle:
                        handle.write(source_raw)
                else:
                    source_raw = _mutate_csv_bytes(base["source_raw"], mutation)
                    source_path = os.path.join(neg_dir, "mutation.csv")
                    with open(source_path, "wb") as handle:
                        handle.write(source_raw)
            elif action in ("preview", "confirm", "run-draft", "run-truncated", "run-bad-output-ext"):
                if not os.path.isfile(source_path):
                    source_path = os.path.join(neg_dir, "source" + (".xlsx" if adapter_id == convert_rstar_legacy_xlsx.ADAPTER_ID else ".csv"))
                    with open(source_path, "wb") as handle:
                        handle.write(source_raw)

            if action == "preview":
                args = ["preview", "--source", source_path]
                if not desc.get("omit_context"):
                    args += ["--context", ctx_path]
                if desc.get("version"):
                    args += ["--version", desc["version"]]
                rc, out, err = _run_cli(module.main, args)
                _negative_failure(out, rc, expected_rc, expected_code, label)
            elif action == "confirm":
                # Unknown option --yes style rejection: no JSON, stderr usage, no output file.
                out_path = os.path.join(neg_dir, "no-confirm.json")
                guard_out = out_path
                rc, out, err = _run_cli(module.main, [
                    "confirm", "--source", source_path, "--context", ctx_path,
                    "--out", out_path, "--yes",
                ])
                _assert(rc == expected_rc, "negative %s: expected rc %d, got %d" % (label, expected_rc, rc))
                _assert(desc.get("expect_error_contains", "") in err, "negative %s: stderr mismatch: %r" % (label, err))
                _assert(not os.path.exists(out_path), "negative %s: rejected option wrote output" % label)
            elif action == "confirm-cancel":
                out_path = os.path.join(neg_dir, "aborted.json")
                guard_out = out_path
                rc, out, err = _run_cli(module.main, [
                    "confirm", "--source", source_path, "--context", ctx_path, "--out", out_path,
                ], stdin_text="no\n")
                _negative_failure(out, rc, expected_rc, expected_code, label)
                _assert(not os.path.exists(out_path), "negative %s: aborted confirm left output" % label)
            elif action == "run-bad-row":
                out_path = os.path.join(neg_dir, "bad-row-confirmed.json")
                guard_out = out_path
                rc, out, err = _run_cli(module.main, [
                    "confirm", "--source", source_path, "--context", ctx_path, "--out", out_path,
                ], stdin_text="CONFIRM\n")
                _negative_failure(out, rc, expected_rc, expected_code, label)
                _assert(not os.path.exists(out_path), "negative %s: invalid row wrote confirmed file" % label)
            elif action.startswith("run-"):
                out_ext = ".txt" if action == "run-bad-output-ext" else ".csv"
                out_path = os.path.join(neg_dir, "out" + out_ext)
                receipt_dir = os.path.join(neg_dir, "receipts")
                guard_out = out_path
                guard_receipts = receipt_dir
                confirmed_path = base["confirmed_path"]
                context_path_use = ctx_path
                if action == "run-draft":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    obj["status"] = "draft"
                    confirmed_path = os.path.join(neg_dir, "draft.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-truncated":
                    confirmed_path = os.path.join(neg_dir, "truncated.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write(b'{"schema":"rstar-adapter-confirmation.v1"')
                elif action == "run-source-changed":
                    source_path = os.path.join(neg_dir, "changed.csv")
                    with open(source_path, "wb") as handle:
                        handle.write(base["source_raw"] + b"\n")
                elif action == "run-context-changed":
                    context_path_use = os.path.join(neg_dir, "changed-context.json")
                    with open(context_path_use, "wb") as handle:
                        handle.write(ctx_raw + b" ")
                elif action == "run-drop-resolution":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    _assert(len(obj.get("resolutions", [])) >= 1, "drop-resolution base needs a resolution")
                    obj["resolutions"] = obj["resolutions"][:-1]
                    confirmed_path = os.path.join(neg_dir, "dropped.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-cancel-resolution":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    _assert(len(obj.get("resolutions", [])) >= 1, "cancel-resolution base needs a resolution")
                    obj["resolutions"][0]["choice"] = convert_legacy_common.CANCEL_CHOICE
                    confirmed_path = os.path.join(neg_dir, "cancelled.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-invalid-choice":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    _assert(len(obj.get("resolutions", [])) >= 1, "invalid-choice base needs a resolution")
                    obj["resolutions"][0]["choice"] = "未列出的候选"
                    confirmed_path = os.path.join(neg_dir, "invalid-choice.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-version-mismatch":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    obj["adapter_version"] = "0.0.0"
                    confirmed_path = os.path.join(neg_dir, "version-mismatch.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-header-hash-mismatch":
                    obj = json.loads(json.dumps(base["confirmed_obj"]))
                    obj["header_sha256"] = "0" * 64
                    confirmed_path = os.path.join(neg_dir, "header-hash-mismatch.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
                elif action == "run-duplicate-key":
                    compact = json.dumps(base["confirmed_obj"], ensure_ascii=False, separators=(",", ":"))
                    _assert('"status":"confirmed"' in compact, "duplicate-key mutation target missing")
                    compact = compact.replace(
                        '"status":"confirmed"',
                        '"status":"confirmed","status":"confirmed"',
                        1,
                    )
                    confirmed_path = os.path.join(neg_dir, "duplicate-key.json")
                    with open(confirmed_path, "wb") as handle:
                        handle.write(compact.encode("utf-8"))
                elif action == "run-bad-output-ext":
                    confirmed_path = base["confirmed_path"]
                elif action == "run-bad-row":
                    raise TestFailure("run-bad-row must be handled separately")
                else:
                    raise TestFailure("unknown negative run action: " + action)
                rc, out, err = _run_cli(module.main, [
                    "run", "--source", source_path, "--confirmed", confirmed_path,
                    "--context", context_path_use, "--out", out_path, "--receipt-dir", receipt_dir,
                ])
                _negative_failure(out, rc, expected_rc, expected_code, label)
                _assert(not os.path.exists(out_path), "negative %s: failed run left output" % label)
                _assert(not os.path.exists(receipt_dir), "negative %s: failed run left receipts" % label)
            elif action.startswith("verify-"):
                artifact_path = base["out_path"]
                receipt_dir_use = base["receipt_dir"]
                if action == "verify-missing-receipt":
                    receipt_dir_use = os.path.join(neg_dir, "empty-receipts")
                elif action == "verify-tampered-artifact":
                    with open(artifact_path, "wb") as handle:
                        handle.write(base["output_raw"] + b"\n")
                elif action == "verify-tampered-receipt":
                    with open(base["receipt_path"], "wb") as handle:
                        handle.write(base["receipt_raw"].replace(b'"verdict":"ok"', b'"verdict":"no"', 1))
                elif action == "verify-tampered-snapshot":
                    with open(base["confirmation_snapshot"], "wb") as handle:
                        handle.write(base["confirmed_raw"] + b" ")
                try:
                    rc, out, err = _run_cli(module.main, [
                        "verify", "--source", base["source_path"], "--confirmed", base["confirmed_path"],
                        "--context", ctx_path, "--artifact", artifact_path, "--receipt-dir", receipt_dir_use,
                    ])
                    _negative_failure(out, rc, expected_rc, expected_code, label)
                finally:
                    if action == "verify-tampered-artifact":
                        with open(artifact_path, "wb") as handle:
                            handle.write(base["output_raw"])
                    elif action == "verify-tampered-receipt":
                        with open(base["receipt_path"], "wb") as handle:
                            handle.write(base["receipt_raw"])
                    elif action == "verify-tampered-snapshot":
                        with open(base["confirmation_snapshot"], "wb") as handle:
                            handle.write(base["confirmed_raw"])
            else:
                raise TestFailure("unknown negative action: " + action)
            if guard_out is not None:
                _assert(not os.path.exists(guard_out), "negative %s: guard output exists" % label)
            if guard_receipts is not None:
                _assert(not os.path.exists(guard_receipts), "negative %s: guard receipt dir exists" % label)
            steps += 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return steps


def _account_issue_pairs(issues):
    pairs = []
    for item in issues:
        _assert(isinstance(item, dict), "account issue must be an object")
        _assert(
            list(item.keys()) == ["line", "code", "reason"],
            "account issue keys/order mismatch: %r" % (list(item.keys()),),
        )
        _assert(
            isinstance(item["line"], int) and not isinstance(item["line"], bool) and item["line"] >= 0,
            "account issue line must be a non-negative integer",
        )
        _assert(
            isinstance(item["code"], str) and item["code"] != "",
            "account issue code must be a non-empty string",
        )
        _assert(
            isinstance(item["reason"], str) and item["reason"] != "",
            "account issue reason must be a non-empty string",
        )
        pairs.append({"line": item["line"], "code": item["code"]})
    return pairs


def test_account_init(layout):
    skill_dir = layout["skill_dir"]
    ref_path = os.path.join(skill_dir, "references", "rstar-account-init-v1.md")
    _assert(os.path.isfile(ref_path), "missing references/rstar-account-init-v1.md")
    with open(ref_path, "rb") as handle:
        ref_bytes = handle.read()
    _assert(b"\r" not in ref_bytes, "references/rstar-account-init-v1.md must use LF")
    if layout["mode"] == "repo":
        repo_root = os.path.dirname(os.path.dirname(skill_dir))
        doc_path = os.path.join(repo_root, "docs", "import", "rstar-account-init-v1.md")
        with open(doc_path, "rb") as handle:
            doc_bytes = handle.read()
        _assert(
            ref_bytes == doc_bytes,
            "references/rstar-account-init-v1.md differs from docs/import",
        )
    _assert(
        validate_account_init.FORMAT_VERSION == "rstar-account-init-v1",
        "account init format version mismatch",
    )
    _assert(
        validate_account_init.FILE_MARKER == "#rstar-account-init-v1",
        "account init marker mismatch",
    )
    _assert(
        validate_account_init.HEADER_LINE
        == "名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产",
        "account init header mismatch",
    )
    _assert(
        validate_account_init.MAX_FILE_BYTES == 64 * 1024 * 1024,
        "account init 64 MiB limit mismatch",
    )
    _assert(validate_account_init.MAX_DATA_ROWS == 2000, "account init row limit mismatch")

    template_path = os.path.join(skill_dir, "templates", "rstar-account-init-v1.csv")
    _assert(os.path.isfile(template_path), "missing templates/rstar-account-init-v1.csv")
    for ctx_rel in (
        os.path.join("templates", "book-context.v1.json"),
        os.path.join("examples", "sample-ledger-context.json"),
    ):
        ctx_obj = ledger_common.load_strict_context(_example_path(layout, ctx_rel.replace(os.sep, "/")))
        result = validate_account_init.validate_account_init_file(template_path, ctx_obj)
        _assert(
            result["ok"] is True
            and result["total"] == 8
            and result["valid_rows"] == 8
            and result["invalid_rows"] == 0
            and result["issues"] == [],
            "account init template failed validation with " + ctx_rel,
        )

    vec_path = os.path.join(skill_dir, "test-vectors", "account-init-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/account-init-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    _assert(
        data.get("schema") == "rstar-account-init-vectors-v1",
        "account-init-cases.json schema mismatch",
    )
    contexts = data.get("contexts")
    _assert(isinstance(contexts, dict), "account-init-cases.json missing contexts")
    for ctx_name, ctx_data in contexts.items():
        ledger_common.validate_strict_context(ctx_data)
    cases = data.get("cases", [])
    _assert(len(cases) >= 35, "expected >= 35 account init vectors, got %d" % len(cases))
    seen_ids = set()
    tmp = tempfile.mkdtemp(prefix="rstar-account-init-selftest-")
    try:
        input_path = os.path.join(tmp, "input-sensitive-SECRET.csv")
        ctx_path = os.path.join(tmp, "ctx-sensitive-SECRET.json")
        for index, case in enumerate(cases):
            cid = case["id"]
            _assert(cid not in seen_ids, "duplicate account vector id: " + cid)
            seen_ids.add(cid)
            _assert(
                not (case.get("input_missing") and case.get("input_directory")),
                "vector %s cannot be both missing and a directory" % cid,
            )
            if os.path.isdir(input_path):
                shutil.rmtree(input_path)
            elif os.path.lexists(input_path):
                os.remove(input_path)
            if case.get("input_directory"):
                os.makedirs(input_path)
            elif not case.get("input_missing"):
                if "content_source" in case:
                    source_rel = case["content_source"].split("/")
                    source_path = _example_path(layout, "/".join(source_rel))
                    with open(source_path, "rb") as handle:
                        payload_bytes = handle.read()
                elif "content_base64" in case:
                    payload_bytes = base64.b64decode(case["content_base64"])
                else:
                    _assert("content" in case, "vector %s missing content" % cid)
                    payload_bytes = case["content"].encode("utf-8")
                with open(input_path, "wb") as handle:
                    handle.write(payload_bytes)
            args = [input_path]
            if not case.get("omit_context"):
                if case.get("context_missing_file"):
                    if os.path.isfile(ctx_path):
                        os.remove(ctx_path)
                elif "raw_context" in case:
                    with open(ctx_path, "wb") as handle:
                        handle.write(case["raw_context"].encode("utf-8"))
                else:
                    ctx_name = case.get("context", "cny")
                    _assert(ctx_name in contexts, "vector %s unknown context" % cid)
                    with open(ctx_path, "wb") as handle:
                        handle.write(
                            (
                                json.dumps(
                                    contexts[ctx_name],
                                    ensure_ascii=False,
                                    separators=(",", ":"),
                                )
                                + "\n"
                            ).encode("utf-8")
                        )
                args.extend(["--ledger-context", ctx_path])
            args.extend(case.get("extra_args", []))
            args.append("--json")
            override = case.get("override_max_file_bytes")
            if override is not None:
                saved_limit = validate_account_init.MAX_FILE_BYTES
                validate_account_init.MAX_FILE_BYTES = override
            try:
                rc, out, err = _run_cli(validate_account_init.main, args)
            finally:
                if override is not None:
                    validate_account_init.MAX_FILE_BYTES = saved_limit
            _assert(rc == case["expect_rc"], "vector %s rc=%d expected %d: %s" % (cid, rc, case["expect_rc"], out + err))
            _assert(err == "", "vector %s unexpected stderr: %r" % (cid, err))
            lines = out.splitlines()
            _assert(len(lines) == 1, "vector %s output must be one JSON line" % cid)
            try:
                result = json.loads(lines[0])
            except ValueError:
                raise TestFailure("vector %s output is not JSON" % cid)
            _assert(
                list(result.keys())
                == ["ok", "format_version", "total", "valid_rows", "invalid_rows", "issues"],
                "vector %s JSON keys/order mismatch" % cid,
            )
            _assert(
                result["format_version"] == "rstar-account-init-v1",
                "vector %s format_version mismatch" % cid,
            )
            _assert(
                result["ok"] is case["expect_ok"],
                "vector %s ok mismatch" % cid,
            )
            for key in ("total", "valid_rows", "invalid_rows"):
                if key in case:
                    _assert(
                        result[key] == case[key],
                        "vector %s %s=%r expected %r" % (cid, key, result[key], case[key]),
                    )
            _assert(
                result["valid_rows"] + result["invalid_rows"] == result["total"],
                "vector %s valid+invalid != total" % cid,
            )
            issues = result["issues"]
            _assert(isinstance(issues, list) and len(issues) <= 200, "vector %s issues invalid count" % cid)
            pairs = _account_issue_pairs(issues)
            if "expect_issues" in case:
                _assert(
                    pairs == case["expect_issues"],
                    "vector %s issues=%r expected %r" % (cid, pairs, case["expect_issues"]),
                )
            if "expect_issue_count" in case:
                _assert(
                    len(issues) == case["expect_issue_count"],
                    "vector %s issue count=%d expected %d" % (cid, len(issues), case["expect_issue_count"]),
                )
            if "expect_first_issue" in case:
                _assert(
                    pairs and pairs[0] == case["expect_first_issue"],
                    "vector %s first issue mismatch" % cid,
                )
            if "expect_last_issue" in case:
                _assert(
                    pairs and pairs[-1] == case["expect_last_issue"],
                    "vector %s last issue mismatch" % cid,
                )
            combined = out + err
            for forbidden in (input_path, ctx_path, os.path.basename(input_path), os.path.basename(ctx_path)):
                _assert(
                    forbidden not in combined,
                    "vector %s echoed sensitive path" % cid,
                )
            for token in case.get("forbidden", []):
                _assert(
                    token not in combined,
                    "vector %s echoed sensitive value" % cid,
                )

        # Minimal CLI behavior outside the vectors: usage, IO, non-JSON.
        rc, out, err = _run_cli(validate_account_init.main, ["--help"])
        _assert(rc == 0 and "validate_account_init.py" in out and err == "", "account init --help failed")
        rc, out, err = _run_cli(validate_account_init.main, ["--unknown-option"])
        _assert(
            rc == 2
            and out == ""
            and "error: unknown option" in err
            and "usage: validate_account_init.py" in err,
            "account init unknown option failed",
        )
        rc, out, err = _run_cli(validate_account_init.main, ["--json", "--unknown-option"])
        _assert(
            rc == 2 and out == "" and "error: unknown option" in err,
            "account init usage error with --json must stay on stderr",
        )
        valid_ctx_path = os.path.join(layout["examples_dir"], "sample-ledger-context.json")
        rc, out, err = _run_cli(
            validate_account_init.main, [template_path, "--ledger-context"]
        )
        _assert(
            rc == 2
            and out == ""
            and "error: missing value for --ledger-context" in err,
            "account init missing option value failed",
        )
        rc, out, err = _run_cli(
            validate_account_init.main,
            [
                template_path,
                "--ledger-context",
                valid_ctx_path,
                "--ledger-context",
                valid_ctx_path,
                "--json",
            ],
        )
        _assert(
            rc == 2
            and out == ""
            and "error: duplicate option --ledger-context" in err,
            "account init duplicate option failed",
        )
        rc, out, err = _run_cli(
            validate_account_init.main, [template_path, "--book-decimals", "3", "--json"]
        )
        _assert(
            rc == 2
            and out == ""
            and "error: --book-decimals must be 0 or 2" in err,
            "account init bad legacy decimal option failed",
        )
        rc, out, err = _run_cli(
            validate_account_init.main, ["--ledger-context", valid_ctx_path, "--json"]
        )
        _assert(
            rc == 2 and out == "" and "missing input file path" in err,
            "account init missing input failed",
        )
        expected_io_issue = {
            "line": 0,
            "code": "CSV_ERR:io",
            "reason": "读取账户初始化包失败",
        }
        missing_io_path = os.path.join(tmp, "missing-io-SECRET.csv")
        rc, out, err = _run_cli(
            validate_account_init.main,
            [missing_io_path, "--ledger-context", valid_ctx_path, "--json"],
        )
        _assert(
            rc == 2 and err == "" and len(out.splitlines()) == 1,
            "account init missing file IO must exit 2 with single-line JSON",
        )
        io_payload = json.loads(out)
        _assert(
            list(io_payload.keys())
            == ["ok", "format_version", "total", "valid_rows", "invalid_rows", "issues"]
            and io_payload["ok"] is False
            and io_payload["format_version"] == "rstar-account-init-v1"
            and io_payload["total"] == 0
            and io_payload["valid_rows"] == 0
            and io_payload["invalid_rows"] == 0
            and io_payload["issues"] == [expected_io_issue],
            "account init missing file IO JSON mismatch",
        )
        _assert(
            missing_io_path not in out
            and os.path.basename(missing_io_path) not in out,
            "account init missing file IO echoed path",
        )
        rc, out, err = _run_cli(
            validate_account_init.main,
            [missing_io_path, "--ledger-context", valid_ctx_path],
        )
        _assert(
            rc == 2
            and out == ""
            and err.startswith("ERROR line=0 CSV_ERR:io: ")
            and missing_io_path not in err
            and os.path.basename(missing_io_path) not in err,
            "account init missing file non-JSON IO output mismatch",
        )
        dir_io_path = os.path.join(tmp, "dir-io-SECRET")
        os.makedirs(dir_io_path)
        rc, out, err = _run_cli(
            validate_account_init.main,
            [dir_io_path, "--ledger-context", valid_ctx_path, "--json"],
        )
        _assert(
            rc == 2 and err == "" and len(out.splitlines()) == 1,
            "account init directory IO must exit 2 with single-line JSON",
        )
        dir_io_payload = json.loads(out)
        _assert(
            dir_io_payload["ok"] is False
            and dir_io_payload["total"] == 0
            and dir_io_payload["issues"] == [expected_io_issue],
            "account init directory IO JSON mismatch",
        )
        _assert(
            dir_io_path not in out and os.path.basename(dir_io_path) not in out,
            "account init directory IO echoed path",
        )
        rc, out, err = _run_cli(
            validate_account_init.main, [template_path, "--ledger-context", valid_ctx_path]
        )
        _assert(
            rc == 0
            and out == "OK rstar-account-init-v1 total=8 valid_rows=8 invalid_rows=0\n"
            and err == "",
            "account init non-JSON success output mismatch",
        )
        rc, out, err = _run_cli(validate_account_init.main, [template_path])
        _assert(
            rc == 2
            and out == ""
            and "context_required" in err
            and "usage: validate_account_init.py" in err,
            "account init non-JSON missing context output mismatch",
        )
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return len(cases)


def test_ledger_packages(layout):
    tmp = tempfile.mkdtemp(prefix="rstar-ledger-package-selftest-")
    cases = []
    try:
        context = {
            "schema": "rstar-book-context.v1",
            "base_currency": "CNY",
            "currencies": [
                {
                    "code": "CNY",
                    "name": "人民币",
                    "decimals": 2,
                    "enabled": True,
                    "deleted": False,
                    "decimals_unknown": False,
                },
            ],
            "accounts": ["示例银行卡", "示例现金"],
            "members": [],
            "groups": {
                "支出": {"餐饮": ["咖啡"]},
                "收入": {"薪资": ["工资"]},
                "借贷": {"借出": []},
            },
        }
        context_path = os.path.join(tmp, "book-context.v1.json")
        _write_json_file(context_path, context)
        context_raw = open(context_path, "rb").read()

        header = ["交易时间", "方向", "大类", "小类", "金额", "账户", "对方账户", "备注"]
        source_rows = [
            ["2026-08-15 10:30:00", "支出", "餐饮", "咖啡", "12.34", "示例银行卡", "", "合成一"],
            ["2026-08-15 11:00:00", "收入", "薪资", "工资", "5.00", "示例银行卡", "", "合成二"],
            ["2026-08-15 12:00:00", "转账", "", "", "7.00", "示例银行卡", "示例现金", "合成三"],
            ["2026-08-15 13:00:00", "借贷", "借出", "", "3.00", "示例银行卡", "示例现金", "合成四"],
            ["2026-08-15 14:00:00", "支出", "餐饮", "咖啡", "9.99", "示例银行卡", "", "跳过"],
        ]
        source_path = os.path.join(tmp, "source.csv")
        source_raw = ledger_common.write_csv_bytes(header, source_rows, include_bom=True)
        with open(source_path, "wb") as handle:
            handle.write(source_raw)

        def mapping_draft_for(raw, source_header, source_format="csv"):
            target_columns = {}
            for name in ledger_common.STANDARD_HEADERS:
                target_columns[name] = None
            target_columns.update({
                "类型": "方向",
                "日期": "交易时间",
                "大类": "大类",
                "小类": "小类",
                "金额": "金额",
                "账户": "账户",
                "对方账户": "对方账户",
                "备注": "备注",
            })
            return {
                "schema": ledger_common.PKG_MAPPING_SCHEMA,
                "mapping_id": "synthetic-package-mapping",
                "mapping_version": 1,
                "status": "draft",
                "source_format": source_format,
                "source_header_row": 1,
                "source_file_sha256": _sha256_bytes(raw),
                "source_header_sha256": ledger_common.canonical_header_sha256(tuple(source_header)),
                "context_sha256": _sha256_bytes(context_raw),
                "target_columns": target_columns,
                "constants": {},
                "ignored_columns": [],
                "enums": {
                    "类型": {
                        "支出": "支出",
                        "收入": "收入",
                        "转账": "转账",
                        "借贷": "借贷",
                    },
                },
                "amount_strategy": {"mode": "direct"},
                "date_strategy": {"mode": "standard"},
                "exclude_rules": [
                    {"column": "备注", "equals": "跳过", "reason": "user_excluded"},
                ],
                "ambiguities": [],
                "missing_fields_declared": [],
                "inferred_fields": [],
            }

        mapping_draft = mapping_draft_for(source_raw, header)
        mapping_draft_path = os.path.join(tmp, "ledger-package.mapping.draft.json")
        mapping_confirmed_path = os.path.join(tmp, "ledger-package.mapping.confirmed.json")
        _write_json_file(mapping_draft_path, mapping_draft)

        accounts_draft = {
            "schema": ledger_common.PKG_ACCOUNTS_SCHEMA,
            "accounts_version": 1,
            "status": "draft",
            "source_file_sha256": _sha256_bytes(source_raw),
            "context_sha256": _sha256_bytes(context_raw),
            "accounts": [
                {
                    "name": "示例现金",
                    "type": "现金",
                    "icon": "",
                    "currency": "CNY",
                    "opening_balance": "",
                    "credit_limit": "",
                    "billing_day": "",
                    "repay_day": "",
                    "include_in_net": "是",
                },
                {
                    "name": "示例信用卡",
                    "type": "信用卡",
                    "icon": "",
                    "currency": "CNY",
                    "opening_balance": "",
                    "credit_limit": "",
                    "billing_day": "",
                    "repay_day": "",
                    "include_in_net": "是",
                },
            ],
            "missing_fields_declared": ["account_opening", "account_credit_limit"],
        }
        accounts_draft_path = os.path.join(tmp, "ledger-package.accounts.draft.json")
        accounts_confirmed_path = os.path.join(tmp, "ledger-package.accounts.confirmed.json")
        _write_json_file(accounts_draft_path, accounts_draft)

        class _TtyInput(io.StringIO):
            def isatty(self):
                return True

        def run_with_tty(main_fn, args, text):
            old_stdin = sys.stdin
            sys.stdin = _TtyInput(text)
            try:
                return _run_cli(main_fn, args)
            finally:
                sys.stdin = old_stdin

        def rewrite_zip(raw, mutate=None):
            with zipfile.ZipFile(io.BytesIO(raw), "r") as archive:
                entries = []
                for name in archive.namelist():
                    data = archive.read(name)
                    if mutate is not None:
                        data = mutate(name, data)
                    entries.append((name, data, name.startswith("photos/")))
            out = io.BytesIO()
            with zipfile.ZipFile(out, "w") as archive:
                for name, data, is_photo in entries:
                    info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
                    info.compress_type = zipfile.ZIP_STORED if is_photo else zipfile.ZIP_DEFLATED
                    info.create_system = 3
                    info.external_attr = 0o100644 << 16
                    archive.writestr(info, data)
            return out.getvalue()

        def zip_entries(raw):
            with zipfile.ZipFile(io.BytesIO(raw), "r") as archive:
                return [(name, archive.read(name)) for name in archive.namelist()]

        def build_zip_entries(entries):
            out = io.BytesIO()
            with zipfile.ZipFile(out, "w") as archive:
                for name, data in entries:
                    is_dir = name.endswith("/")
                    info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
                    info.compress_type = zipfile.ZIP_DEFLATED
                    info.create_system = 3
                    info.external_attr = (0o040755 if is_dir else 0o100644) << 16
                    archive.writestr(info, data)
            return out.getvalue()

        def rewrite_manifest_bytes(raw, mutate):
            def mutate_manifest(name, data):
                if name != "manifest.json":
                    return data
                obj = json.loads(data.decode("utf-8"))
                mutate(obj)
                return ledger_common.pkg_json_bytes(obj)

            return rewrite_zip(raw, mutate_manifest)

        def add_zip_entries(raw, additions):
            entries = zip_entries(raw)
            entries.extend(additions)
            return build_zip_entries(entries)

        def package_with_padded_photos_csv(raw, photos_csv_bytes):
            entries = zip_entries(raw)
            manifest = json.loads(dict(entries)["manifest.json"].decode("utf-8"))
            manifest["contents"]["photos_manifest"] = "photos.csv"
            manifest["stats"]["photos_included"] = 0
            manifest["stats"]["photo_bytes"] = 0
            manifest_bytes = ledger_common.pkg_json_bytes(manifest)
            out_entries = []
            for name, data in entries:
                if name == "photos.csv" or name.startswith("photos/"):
                    continue
                if name == "manifest.json":
                    data = manifest_bytes
                out_entries.append((name, data))
            out_entries.append(("photos.csv", photos_csv_bytes))
            return build_zip_entries(out_entries)

        # confirm-package rejects non-TTY and --yes before writing anything.
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", mapping_draft_path,
                "--context", context_path,
                "--out", mapping_confirmed_path,
            ],
            stdin_text="CONFIRM\n",
        )
        payload = _last_json_line(out)
        _assert(rc == 2 and payload["error_code"] == "non_interactive_rejected",
                "confirm-package non-TTY rejection mismatch")
        _assert(not os.path.exists(mapping_confirmed_path), "non-TTY confirmation wrote a mapping")
        cases.append("non_interactive_rejected")

        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package", "--yes",
                "--source", source_path,
                "--draft", mapping_draft_path,
                "--context", context_path,
                "--out", mapping_confirmed_path,
            ],
            "CONFIRM\n",
        )
        _assert(rc == 2 and _last_json_line(out)["error_code"] == "non_interactive_rejected",
                "confirm-package --yes rejection mismatch")
        _assert(not os.path.exists(mapping_confirmed_path), "--yes confirmation wrote a mapping")

        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", mapping_draft_path,
                "--context", context_path,
                "--out", mapping_confirmed_path,
            ],
            "no\n",
        )
        _assert(rc == 1 and _last_json_line(out)["error_code"] == "confirmation_aborted",
                "confirm-package fixed-word rejection mismatch")

        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", mapping_draft_path,
                "--context", context_path,
                "--out", mapping_confirmed_path,
                "--accounts-draft", accounts_draft_path,
                "--accounts-out", accounts_confirmed_path,
            ],
            "CONFIRM\n",
        )
        payload = _last_json_line(out)
        _assert(rc == 0 and payload["ok"] and payload["schema"] == ledger_common.PKG_MAPPING_SCHEMA,
                "confirm-package success mismatch")
        confirmed_mapping = json.loads(open(mapping_confirmed_path, encoding="utf-8").read())
        confirmed_accounts = json.loads(open(accounts_confirmed_path, encoding="utf-8").read())
        _assert(
            confirmed_mapping["status"] == "confirmed"
            and confirmed_mapping["confirmed"] is True
            and confirmed_mapping["mapping_sha256"]
            == ledger_common.canonical_pkg_hash(confirmed_mapping, "mapping_sha256")
            and confirmed_mapping["mapping_sha256"] == payload["mapping_sha256"],
            "confirmed package mapping fields or hash mismatch",
        )
        _assert(
            confirmed_accounts["status"] == "confirmed"
            and confirmed_accounts["confirmed"] is True
            and confirmed_accounts["accounts_sha256"]
            == ledger_common.canonical_pkg_hash(confirmed_accounts, "accounts_sha256"),
            "confirmed package accounts fields or hash mismatch",
        )
        cases.append("confirm_package_tty")

        # Old and new schemas do not cross the command boundary.
        old_schema_path = os.path.join(tmp, "old-schema.json")
        _write_json_file(old_schema_path, {"schema": "rstar-mapping.v1"})
        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", old_schema_path,
                "--context", context_path,
                "--out", os.path.join(tmp, "old-confirmed.json"),
            ],
            "CONFIRM\n",
        )
        _assert(rc == 1 and _last_json_line(out)["error_code"] == "mapping_schema_unsupported",
                "confirm-package accepted the old mapping schema")
        old_compatible_new = {}
        for key in (
            "schema", "mapping_id", "mapping_version", "status", "source_format",
            "source_header_row", "source_header_sha256", "source_file_sha256",
            "context_sha256", "target_columns", "constants", "ignored_columns",
            "enums", "amount_strategy", "date_strategy", "exclude_rules", "ambiguities",
        ):
            old_compatible_new[key] = mapping_draft[key]
        old_compatible_new["schema"] = ledger_common.PKG_MAPPING_SCHEMA
        old_compatible_new["confirmations"] = []
        new_schema_for_old = os.path.join(tmp, "new-schema-for-old.json")
        _write_json_file(new_schema_for_old, old_compatible_new)
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "run",
                "--source", source_path,
                "--mapping", new_schema_for_old,
                "--context", context_path,
                "--out", os.path.join(tmp, "must-not-exist.csv"),
            ],
        )
        _assert(rc == 1 and _last_json_line(out)["errors"][0]["code"] == "mapping_schema_unsupported",
                "legacy run accepted the package mapping schema")
        cases.append("schema_isolation")

        # Unconfirmed draft cannot build.
        draft_build_pkg = os.path.join(tmp, "draft-build.zip")
        draft_build_receipt = os.path.join(tmp, "draft-build.receipt.json")
        rc, out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", source_path,
                "--mapping", mapping_draft_path,
                "--context", context_path,
                "--out", draft_build_pkg,
                "--receipt", draft_build_receipt,
            ],
        )
        _assert(rc == 1 and _last_json_line(out)["error_code"] == "mapping_unconfirmed",
                "build accepted an unconfirmed mapping")
        _assert(not os.path.exists(draft_build_pkg), "unconfirmed build left a package")
        cases.append("mapping_unconfirmed")

        # Fabricated category and account opening are rejected.
        fabricated_mapping = json.loads(json.dumps(mapping_draft))
        fabricated_mapping["missing_fields_declared"] = ["category"]
        fabricated_mapping["constants"] = {"大类": "餐饮"}
        fabricated_mapping["target_columns"]["大类"] = None
        fabricated_mapping["target_columns"]["小类"] = None
        fabricated_mapping["ignored_columns"] = [
            {"column": "大类", "reason": "declared_missing"},
            {"column": "小类", "reason": "declared_missing"},
        ]
        fabricated_mapping_path = os.path.join(tmp, "fabricated-mapping.json")
        _write_json_file(fabricated_mapping_path, fabricated_mapping)
        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", fabricated_mapping_path,
                "--context", context_path,
                "--out", os.path.join(tmp, "fabricated-confirmed.json"),
            ],
            "CONFIRM\n",
        )
        _assert(rc == 1 and _last_json_line(out)["error_code"] == "fabricated_field_rejected",
                "fabricated category was not rejected")
        fabricated_accounts = json.loads(json.dumps(accounts_draft))
        fabricated_accounts["accounts"][0]["opening_balance"] = "0.00"
        fabricated_accounts_path = os.path.join(tmp, "fabricated-accounts.json")
        _write_json_file(fabricated_accounts_path, fabricated_accounts)
        rc, out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", source_path,
                "--draft", mapping_draft_path,
                "--context", context_path,
                "--out", os.path.join(tmp, "fabricated-account-confirmed.json"),
                "--accounts-draft", fabricated_accounts_path,
                "--accounts-out", os.path.join(tmp, "fabricated-account-confirmed.json.accounts"),
            ],
            "CONFIRM\n",
        )
        _assert(rc == 1 and _last_json_line(out)["error_code"] == "fabricated_field_rejected",
                "fabricated account opening was not rejected")
        cases.append("fabricated_field_rejected")

        # Build with accounts and photos, then verify deterministic bytes.
        photos_dir = os.path.join(tmp, "photos-input", "0001")
        os.makedirs(photos_dir)
        photo_bytes = base64.b64decode(PNG_B64)
        with open(os.path.join(photos_dir, "synthetic.png"), "wb") as handle:
            handle.write(photo_bytes)
        package_path = os.path.join(tmp, "ledger-package-1.zip")
        receipt_path = os.path.join(tmp, "ledger-package-receipt.v1.json")
        build_args = [
            "--source", source_path,
            "--mapping", mapping_confirmed_path,
            "--context", context_path,
            "--accounts", accounts_confirmed_path,
            "--photos-dir", os.path.join(tmp, "photos-input"),
            "--out", package_path,
            "--receipt", receipt_path,
        ]
        rc, out, _err = _run_cli(build_ledger_package.main, build_args)
        build_payload = _last_json_line(out)
        _assert(
            rc == 0
            and build_payload["stats"]["account_rows"] == 2
            and build_payload["stats"]["ledger_rows"] == 4
            and build_payload["stats"]["photos_included"] == 1
            and build_payload["type_totals_cents"] == {
                "total_expense_cents": 1234,
                "total_income_cents": 500,
                "total_transfer_cents": 700,
                "total_loan_cents": 300,
            },
            "package build stats or totals mismatch",
        )
        receipt = json.loads(open(receipt_path, encoding="utf-8").read())
        _assert(
            receipt["schema"] == ledger_common.PKG_RECEIPT_SCHEMA
            and receipt["row_counts"] == {"source_rows": 5, "output_rows": 4, "excluded_rows": 1}
            and receipt["confirmed_mapping_sha256"] == confirmed_mapping["mapping_sha256"]
            and receipt["confirmed_accounts_sha256"] == confirmed_accounts["accounts_sha256"]
            and "manifest.json" in receipt["members_sha256"]
            and "accounts.csv" in receipt["members_sha256"]
            and "ledger.csv" in receipt["members_sha256"]
            and "photos.csv" in receipt["members_sha256"],
            "receipt fields or member hashes mismatch",
        )
        package_path_2 = os.path.join(tmp, "ledger-package-2.zip")
        receipt_path_2 = os.path.join(tmp, "ledger-package-receipt-2.v1.json")
        build_args_2 = list(build_args)
        build_args_2[build_args_2.index("--out") + 1] = package_path_2
        build_args_2[build_args_2.index("--receipt") + 1] = receipt_path_2
        rc, _out, _err = _run_cli(build_ledger_package.main, build_args_2)
        _assert(rc == 0, "deterministic second build failed")
        _assert(
            open(package_path, "rb").read() == open(package_path_2, "rb").read()
            and open(receipt_path, "rb").read() == open(receipt_path_2, "rb").read(),
            "package ZIP or receipt is not deterministic across reruns",
        )
        cases.append("deterministic_build")

        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", package_path])
        validate_payload = json.loads(out)
        _assert(
            rc == 0
            and validate_payload["ok"]
            and validate_payload["format"] == ledger_common.LEDGER_PACKAGE_FORMAT
            and validate_payload["stats"]["photos_included"] == 1,
            "standalone package validation failed",
        )
        cases.append("validate_unified_package")

        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", source_path,
                "--mapping", mapping_confirmed_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--package", package_path,
                "--receipt", receipt_path,
            ],
        )
        verify_payload = _last_json_line(out)
        _assert(
            rc == 0
            and verify_payload["ok"]
            and verify_payload["checks"] == {
                "source_file_sha256": True,
                "confirmed_mapping_sha256": True,
                "package_zip_sha256": True,
                "members_sha256": True,
                "row_counts": True,
                "type_totals_cents": True,
            },
            "verify-package success checks mismatch",
        )
        cases.append("verify_package_success")

        # Receipt row/amount edits and member edits have distinct stable codes.
        row_receipt = json.loads(json.dumps(receipt))
        row_receipt["row_counts"]["output_rows"] += 1
        row_receipt_path = os.path.join(tmp, "row-mismatch.receipt.json")
        _write_json_file(row_receipt_path, row_receipt)
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", source_path,
                "--mapping", mapping_confirmed_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--package", package_path,
                "--receipt", row_receipt_path,
            ],
        )
        payload = _last_json_line(out)
        _assert(rc == 1 and payload["error_code"] == "artifact_row_count_mismatch"
                and payload["checks"]["row_counts"] is False,
                "receipt row mismatch code or checks mismatch")
        cases.append("artifact_row_count_mismatch")

        amount_receipt = json.loads(json.dumps(receipt))
        amount_receipt["type_totals_cents"]["total_expense_cents"] += 1
        amount_receipt_path = os.path.join(tmp, "amount-mismatch.receipt.json")
        _write_json_file(amount_receipt_path, amount_receipt)
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", source_path,
                "--mapping", mapping_confirmed_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--package", package_path,
                "--receipt", amount_receipt_path,
            ],
        )
        payload = _last_json_line(out)
        _assert(rc == 1 and payload["error_code"] == "artifact_amount_mismatch"
                and payload["checks"]["type_totals_cents"] is False,
                "receipt amount mismatch code or checks mismatch")
        cases.append("artifact_amount_mismatch")

        raw_package = open(package_path, "rb").read()
        tampered_package_path = os.path.join(tmp, "tampered-member.zip")

        def mutate_manifest(name, data):
            if name != "manifest.json":
                return data
            obj = json.loads(data.decode("utf-8"))
            obj["created_at_ms"] += 1
            return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")

        with open(tampered_package_path, "wb") as handle:
            handle.write(rewrite_zip(raw_package, mutate_manifest))
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", source_path,
                "--mapping", mapping_confirmed_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--package", tampered_package_path,
                "--receipt", receipt_path,
            ],
        )
        payload = _last_json_line(out)
        _assert(
            rc == 1
            and payload["error_code"] == "artifact_mismatch"
            and payload["checks"]["members_sha256"] is False
            and payload["checks"]["package_zip_sha256"] is False,
            "tampered package member did not produce artifact_mismatch",
        )
        consistent_package_path = os.path.join(tmp, "consistent-tamper.zip")
        consistent_receipt_path = os.path.join(tmp, "consistent-tamper.receipt.json")

        def mutate_ledger_note(name, data):
            if name != "ledger.csv":
                return data
            return data.replace("合成一".encode("utf-8"), "合成甲".encode("utf-8"), 1)

        consistent_package = rewrite_zip(raw_package, mutate_ledger_note)
        with open(consistent_package_path, "wb") as handle:
            handle.write(consistent_package)
        with zipfile.ZipFile(io.BytesIO(consistent_package), "r") as archive:
            consistent_files = {
                name: archive.read(name)
                for name in archive.namelist()
            }
        consistent_receipt = json.loads(json.dumps(receipt))
        consistent_receipt["package_zip_sha256"] = _sha256_bytes(consistent_package)
        consistent_receipt["members_sha256"] = ledger_common.pkg_member_sha_map(consistent_files)
        _write_json_file(consistent_receipt_path, consistent_receipt)
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", source_path,
                "--mapping", mapping_confirmed_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--package", consistent_package_path,
                "--receipt", consistent_receipt_path,
            ],
        )
        payload = _last_json_line(out)
        _assert(
            rc == 1
            and payload["error_code"] == "artifact_mismatch"
            and all(payload["checks"].values()),
            "consistent package and receipt rewrite was not rejected by content recomputation",
        )
        cases.append("artifact_mismatch")

        bad_stats_path = os.path.join(tmp, "bad-stats.zip")

        def mutate_stats(name, data):
            if name != "manifest.json":
                return data
            obj = json.loads(data.decode("utf-8"))
            obj["stats"]["ledger_rows"] += 1
            return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")

        with open(bad_stats_path, "wb") as handle:
            handle.write(rewrite_zip(raw_package, mutate_stats))
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", bad_stats_path])
        payload = json.loads(out)
        _assert(
            rc == 1
            and not payload["ok"]
            and any("invalid_manifest" in item["code"] for item in payload["errors"]),
            "standalone validator accepted manifest stats mismatch",
        )
        cases.append("validate_manifest_stats")

        # Top-level layout is a whitelist; directories must be supplied too.
        for label, additions in (
            ("extra.txt", [("extra.txt", b"extra")]),
            (".DS_Store", [(".DS_Store", b"junk")]),
            ("export-manifest.json", [("export-manifest.json", b"{}")]),
        ):
            bad_layout_path = os.path.join(tmp, "bad-layout-" + label)
            with open(bad_layout_path, "wb") as handle:
                handle.write(add_zip_entries(raw_package, additions))
            rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", bad_layout_path])
            payload = json.loads(out)
            _assert(
                rc == 1
                and len(payload["errors"]) == 1
                and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:invalid_package_layout",
                "standalone validator accepted an extra top-level file",
            )
        cases.append("invalid_layout_extra_file")

        bad_layout_dir_path = os.path.join(tmp, "bad-layout-dir.zip")
        with open(bad_layout_dir_path, "wb") as handle:
            handle.write(add_zip_entries(raw_package, [("__MACOSX/", b"")]))
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", bad_layout_dir_path])
        payload = json.loads(out)
        _assert(
            rc == 1
            and len(payload["errors"]) == 1
            and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:invalid_package_layout",
            "standalone validator accepted a forbidden top-level directory",
        )
        empty_photos_dir_path = os.path.join(tmp, "empty-photos-dir.zip")
        with open(empty_photos_dir_path, "wb") as handle:
            handle.write(add_zip_entries(raw_package, [("photos/", b"")]))
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", empty_photos_dir_path])
        _assert(rc == 0 and json.loads(out)["ok"], "empty photos directory was not accepted")
        cases.append("invalid_layout_top_dir")

        raw_manifest_bytes = dict(zip_entries(raw_package))["manifest.json"]
        wrapper_path = os.path.join(tmp, "bad-layout-wrapper.zip")
        with open(wrapper_path, "wb") as handle:
            handle.write(
                add_zip_entries(
                    raw_package,
                    [
                        ("bundle/", b""),
                        ("bundle/manifest.json", raw_manifest_bytes),
                    ],
                )
            )
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", wrapper_path])
        payload = json.loads(out)
        _assert(
            rc == 1
            and len(payload["errors"]) == 1
            and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:invalid_package_layout",
            "standalone validator accepted a wrapper directory",
        )
        cases.append("invalid_layout_wrapper")

        # Future package formats report the dedicated stable code without writing.
        unsupported_path = os.path.join(tmp, "unsupported-version.zip")
        with open(unsupported_path, "wb") as handle:
            handle.write(
                rewrite_manifest_bytes(
                    raw_package,
                    lambda obj: obj.__setitem__("format", "rstar-ledger-package-v2"),
                )
            )
        before_version_check = set(os.listdir(tmp))
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", unsupported_path])
        payload = json.loads(out)
        _assert(
            rc == 1
            and len(payload["errors"]) == 1
            and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:package_version_unsupported"
            and set(os.listdir(tmp)) == before_version_check,
            "future package format did not return package_version_unsupported",
        )
        cases.append("package_version_unsupported")

        # Omitted members must omit their keys rather than declaring null.
        accounts_only_mapping = json.loads(json.dumps(confirmed_mapping))
        accounts_only_mapping["exclude_rules"] = [
            {"column": "方向", "equals": row_type, "reason": "user_excluded"}
            for row_type in ("支出", "收入", "转账", "借贷")
        ]
        accounts_only_mapping["mapping_sha256"] = ledger_common.canonical_pkg_hash(
            accounts_only_mapping, "mapping_sha256"
        )
        accounts_only_mapping_path = os.path.join(tmp, "accounts-only.mapping.json")
        _write_json_file(accounts_only_mapping_path, accounts_only_mapping)
        accounts_only_pkg = os.path.join(tmp, "accounts-only.zip")
        accounts_only_receipt = os.path.join(tmp, "accounts-only.receipt.json")
        rc, out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", source_path,
                "--mapping", accounts_only_mapping_path,
                "--context", context_path,
                "--accounts", accounts_confirmed_path,
                "--out", accounts_only_pkg,
                "--receipt", accounts_only_receipt,
            ],
        )
        payload = _last_json_line(out)
        _assert(
            rc == 0
            and payload["stats"]["account_rows"] == 2
            and payload["stats"]["ledger_rows"] == 0,
            "accounts-only package build failed",
        )
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", accounts_only_pkg])
        _assert(rc == 0 and json.loads(out)["ok"], "accounts-only package validation failed")
        accounts_only_raw = open(accounts_only_pkg, "rb").read()
        accounts_only_bad_path = os.path.join(tmp, "accounts-only-null-member.zip")
        with open(accounts_only_bad_path, "wb") as handle:
            handle.write(
                rewrite_manifest_bytes(
                    accounts_only_raw,
                    lambda obj: obj["contents"].update(
                        {"ledger_file": None, "ledger_format": None}
                    ),
                )
            )
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", accounts_only_bad_path])
        payload = json.loads(out)
        _assert(
            rc == 1
            and any(
                item["code"] == "LEDGER_PKG_ERR:invalid_manifest"
                for item in payload["errors"]
            ),
            "omitted ledger member was accepted with explicit null keys",
        )
        cases.append("contents_omitted_member")

        # No ledger member: photos.csv with any mapping is invalid_manifest in step 4.
        no_ledger_photos_csv = ledger_common.write_csv_bytes(
            ledger_common.PHOTO_PHOTOS_HEADERS,
            [["1", "1", "photos/0001/missing.png", "0" * 64]],
            include_bom=False,
        )
        no_ledger_entries = []
        for name, data in zip_entries(accounts_only_raw):
            if name == "manifest.json":
                obj = json.loads(data.decode("utf-8"))
                obj["contents"]["photos_manifest"] = "photos.csv"
                data = ledger_common.pkg_json_bytes(obj)
            no_ledger_entries.append((name, data))
        no_ledger_entries.append(("photos.csv", no_ledger_photos_csv))
        no_ledger_photos_path = os.path.join(tmp, "no-ledger-photos-mapping.zip")
        with open(no_ledger_photos_path, "wb") as handle:
            handle.write(build_zip_entries(no_ledger_entries))
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", no_ledger_photos_path],
        )
        payload = json.loads(out)
        _assert(
            rc == 1
            and len(payload["errors"]) >= 1
            and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:invalid_manifest",
            "no-ledger photos.csv mapping did not fail first as invalid_manifest",
        )
        cases.append("no_ledger_photos_csv_mapping")

        # Conversion and export audit validate their complete element schemas.
        conversion_mutators = (
            lambda obj: obj["conversion"].__setitem__("missing_fields_declared", [123]),
            lambda obj: obj["conversion"].__setitem__("missing_fields_declared", ["unknown_field"]),
            lambda obj: obj["conversion"].__setitem__(
                "missing_fields_declared", ["category", "category"]
            ),
            lambda obj: obj["conversion"].__setitem__(
                "missing_fields_declared", ["category"] * 33
            ),
            lambda obj: obj["conversion"].__setitem__("inferred_count", "1"),
            lambda obj: obj["conversion"].pop("source_kind"),
        )
        for index, mutate in enumerate(conversion_mutators):
            bad_conversion_path = os.path.join(tmp, "bad-conversion-%d.zip" % index)
            with open(bad_conversion_path, "wb") as handle:
                handle.write(rewrite_manifest_bytes(raw_package, mutate))
            rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", bad_conversion_path])
            payload = json.loads(out)
            _assert(
                rc == 1
                and any(
                    item["code"] == "LEDGER_PKG_ERR:invalid_manifest"
                    for item in payload["errors"]
                ),
                "standalone validator accepted an invalid conversion field",
            )
        cases.append("conversion_schema")

        def make_export_manifest(obj):
            obj["kind"] = "export"
            obj.pop("conversion", None)
            obj["export_audit"] = {
                "missing_count": 0,
                "unsupported_count": 0,
                "missing_photos": [],
                "unsupported_photos": [],
                "invalid_refs": [],
            }

        export_raw = rewrite_manifest_bytes(raw_package, make_export_manifest)
        export_path = os.path.join(tmp, "valid-export.zip")
        with open(export_path, "wb") as handle:
            handle.write(export_raw)
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", export_path])
        _assert(rc == 0 and json.loads(out)["ok"], "valid export package validation failed")

        def skip_item(
            reason,
            data_row=1,
            key="synthetic.jpg",
            source_order=1,
            source_index=0,
        ):
            return {
                "data_row": data_row,
                "source_order": source_order,
                "source_index": source_index,
                "detail_id": None,
                "source_batch_id": 0,
                "key": key,
                "reason": reason,
            }

        def set_audit_wrong_count(obj):
            obj["export_audit"]["missing_count"] = 1

        def set_audit_bad_reason(obj):
            obj["export_audit"]["missing_count"] = 1
            obj["export_audit"]["missing_photos"] = [skip_item("unsupported_format")]

        def set_audit_bad_row(obj):
            obj["export_audit"]["missing_count"] = 1
            obj["export_audit"]["missing_photos"] = [skip_item("missing_file", data_row=99)]

        def set_audit_bad_key(obj):
            obj["export_audit"]["invalid_refs"] = [
                skip_item("invalid_img_json", key="not-empty")
            ]

        def set_audit_empty_key(obj):
            obj["export_audit"]["missing_count"] = 1
            obj["export_audit"]["missing_photos"] = [skip_item("missing_file", key="")]

        def set_audit_over_limit(obj):
            obj["export_audit"]["missing_count"] = 5001
            obj["export_audit"]["missing_photos"] = [
                skip_item("missing_file") for _index in range(5001)
            ]

        export_mutators = (
            set_audit_wrong_count,
            set_audit_bad_reason,
            set_audit_bad_row,
            set_audit_bad_key,
            set_audit_empty_key,
            set_audit_over_limit,
        )
        valid_audit_path = os.path.join(tmp, "valid-export-audit-item.zip")
        with open(valid_audit_path, "wb") as handle:
            handle.write(
                rewrite_manifest_bytes(
                    export_raw,
                    lambda obj: obj["export_audit"].update(
                        {
                            "missing_count": 1,
                            "missing_photos": [skip_item("missing_file")],
                        }
                    ),
                )
            )
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", valid_audit_path])
        _assert(rc == 0 and json.loads(out)["ok"], "valid export audit skip item was rejected")
        for index, mutate in enumerate(export_mutators):
            bad_audit_path = os.path.join(tmp, "bad-export-audit-%d.zip" % index)
            with open(bad_audit_path, "wb") as handle:
                handle.write(rewrite_manifest_bytes(export_raw, mutate))
            rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", bad_audit_path])
            payload = json.loads(out)
            _assert(
                rc == 1
                and any(
                    item["code"] == "LEDGER_PKG_ERR:invalid_manifest"
                    for item in payload["errors"]
                ),
                "standalone validator accepted an invalid export_audit",
            )
        cases.append("export_audit_schema")

        # Whole-row invalid_img_json requires both positions to be null.
        def invalid_img_json_fixed_vector(obj):
            obj["export_audit"]["invalid_refs"] = [
                skip_item(
                    "invalid_img_json",
                    key="",
                    source_order=None,
                    source_index=None,
                )
            ]

        invalid_img_json_path = os.path.join(tmp, "valid-invalid-img-json-vector.zip")
        with open(invalid_img_json_path, "wb") as handle:
            handle.write(rewrite_manifest_bytes(export_raw, invalid_img_json_fixed_vector))
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", invalid_img_json_path],
        )
        _assert(
            rc == 0 and json.loads(out)["ok"],
            "valid invalid_img_json fixed vector was rejected",
        )
        invalid_img_json_mutators = (
            lambda obj: obj["export_audit"].update(
                {"invalid_refs": [skip_item("invalid_img_json", key="")]}
            ),
            lambda obj: obj["export_audit"].update(
                {
                    "invalid_refs": [
                        skip_item(
                            "invalid_img_json",
                            key="",
                            source_order=None,
                            source_index=0,
                        )
                    ]
                }
            ),
        )
        for index, mutate in enumerate(invalid_img_json_mutators):
            bad_invalid_img_json_path = os.path.join(
                tmp,
                "bad-invalid-img-json-vector-%d.zip" % index,
            )
            with open(bad_invalid_img_json_path, "wb") as handle:
                handle.write(rewrite_manifest_bytes(export_raw, mutate))
            rc, out, _err = _run_cli(
                validate_ledger_package.main,
                ["--input", bad_invalid_img_json_path],
            )
            payload = json.loads(out)
            _assert(
                rc == 1
                and any(
                    item["code"] == "LEDGER_PKG_ERR:invalid_manifest"
                    for item in payload["errors"]
                ),
                "invalid_img_json with non-null positions was accepted",
            )
        cases.append("export_audit_invalid_img_json_vector")

        # inspect_source covers CSV, XLSX, and ZIP without leaking the input path.
        rc, out, _err = _run_cli(inspect_source.main, ["--input", source_path])
        payload = json.loads(out)
        _assert(
            rc == 0
            and payload["source_kind"] == "csv"
            and payload["encoding"] == "utf-8-sig"
            and payload["columns"] == header
            and payload["sample_shape"]["data_rows"] == 5
            and tmp not in out,
            "inspect_source CSV output or privacy mismatch",
        )
        xlsx_path = os.path.join(tmp, "source.xlsx")
        with open(xlsx_path, "wb") as handle:
            handle.write(ledger_common.write_xlsx_bytes(header, source_rows))
        rc, out, _err = _run_cli(inspect_source.main, ["--input", xlsx_path])
        payload = json.loads(out)
        _assert(rc == 0 and payload["source_kind"] == "xlsx", "inspect_source XLSX support mismatch")
        rc, out, _err = _run_cli(inspect_source.main, ["--input", package_path])
        payload = json.loads(out)
        _assert(
            rc == 0
            and payload["source_kind"] == "zip"
            and payload["photo_hints"]["has_photos"] is True
            and payload["photo_hints"]["photo_count"] == 1,
            "inspect_source ZIP photo hints mismatch",
        )
        cases.append("inspect_source_formats")

        # zip-slip is rejected before any content processing.
        slip_path = os.path.join(tmp, "zip-slip-source.zip")
        with zipfile.ZipFile(slip_path, "w") as archive:
            archive.writestr("../escape.csv", b"a,b\n1,2\n")
        rc, out, _err = _run_cli(inspect_source.main, ["--input", slip_path])
        payload = json.loads(out)
        _assert(rc == 2 and payload["error_code"] == "unsafe_path", "inspect_source zip-slip mismatch")
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", slip_path])
        payload = json.loads(out)
        _assert(
            rc == 2 and any("unsafe_path" in item["code"] for item in payload["errors"]),
            "validate_ledger_package zip-slip mismatch",
        )
        cases.append("zip_slip")

        # A no-photo ZIP source falls back to the local photo directory.
        no_photo_zip_path = os.path.join(tmp, "source-without-photos.zip")
        with zipfile.ZipFile(no_photo_zip_path, "w") as archive:
            archive.writestr("bill.csv", source_raw)
        no_photo_zip_raw = open(no_photo_zip_path, "rb").read()
        no_photo_draft = mapping_draft_for(no_photo_zip_raw, header, source_format="zip")
        no_photo_draft_path = os.path.join(tmp, "no-photo.mapping.draft.json")
        no_photo_confirmed_path = os.path.join(tmp, "no-photo.mapping.confirmed.json")
        _write_json_file(no_photo_draft_path, no_photo_draft)
        rc, _out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", no_photo_zip_path,
                "--draft", no_photo_draft_path,
                "--context", context_path,
                "--out", no_photo_confirmed_path,
            ],
            "CONFIRM\n",
        )
        _assert(rc == 0, "no-photo ZIP mapping confirmation failed")
        no_photo_pkg = os.path.join(tmp, "no-photo-source-package.zip")
        no_photo_receipt = os.path.join(tmp, "no-photo-source-receipt.json")
        rc, out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", no_photo_zip_path,
                "--mapping", no_photo_confirmed_path,
                "--context", context_path,
                "--photos-dir", os.path.join(tmp, "photos-input"),
                "--out", no_photo_pkg,
                "--receipt", no_photo_receipt,
            ],
        )
        payload = _last_json_line(out)
        _assert(
            rc == 0
            and payload["stats"]["photos_included"] == 1
            and payload["stats"]["included_photo_bytes"] == len(photo_bytes),
            "no-photo ZIP did not fall back to --photos-dir",
        )
        no_photo_receipt_obj = json.loads(open(no_photo_receipt, encoding="utf-8").read())
        _assert(
            "photos.csv" in no_photo_receipt_obj["members_sha256"]
            and any(name.startswith("photos/") for name in no_photo_receipt_obj["members_sha256"]),
            "no-photo ZIP fallback omitted photo members",
        )
        with zipfile.ZipFile(no_photo_pkg, "r") as archive:
            no_photo_manifest = json.loads(archive.read("manifest.json").decode("utf-8"))
        _assert(
            no_photo_manifest["contents"].get("photos_manifest") == "photos.csv"
            and no_photo_manifest["stats"]["photos_included"] == 1
            and no_photo_manifest["stats"]["photo_bytes"] == len(photo_bytes),
            "no-photo ZIP fallback manifest stats mismatch",
        )
        rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", no_photo_pkg])
        _assert(rc == 0 and json.loads(out)["ok"], "no-photo ZIP fallback package validation failed")
        cases.append("no_photo_zip_with_photos_dir")

        # A ZIP source with photos works directly and conflicts with --photos-dir.
        zip_source_path = os.path.join(tmp, "source-with-photos.zip")
        with zipfile.ZipFile(zip_source_path, "w") as archive:
            archive.writestr("bill.csv", source_raw)
            archive.writestr("photos/r1/1.png", photo_bytes)
        zip_source_raw = open(zip_source_path, "rb").read()
        zip_mapping_draft = mapping_draft_for(zip_source_raw, header, source_format="zip")
        zip_mapping_draft_path = os.path.join(tmp, "zip.mapping.draft.json")
        zip_mapping_confirmed_path = os.path.join(tmp, "zip.mapping.confirmed.json")
        _write_json_file(zip_mapping_draft_path, zip_mapping_draft)
        rc, _out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", zip_source_path,
                "--draft", zip_mapping_draft_path,
                "--context", context_path,
                "--out", zip_mapping_confirmed_path,
            ],
            "CONFIRM\n",
        )
        _assert(rc == 0, "ZIP source mapping confirmation failed")
        zip_pkg = os.path.join(tmp, "zip-source-package.zip")
        zip_receipt = os.path.join(tmp, "zip-source-receipt.json")
        rc, out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", zip_source_path,
                "--mapping", zip_mapping_confirmed_path,
                "--context", context_path,
                "--out", zip_pkg,
                "--receipt", zip_receipt,
            ],
        )
        _assert(rc == 0 and _last_json_line(out)["stats"]["photos_included"] == 1,
                "source ZIP photos were not packaged")
        rc, out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", zip_source_path,
                "--mapping", zip_mapping_confirmed_path,
                "--context", context_path,
                "--photos-dir", os.path.join(tmp, "photos-input"),
                "--out", os.path.join(tmp, "conflict.zip"),
                "--receipt", os.path.join(tmp, "conflict.json"),
            ],
        )
        _assert(rc == 2 and _last_json_line(out)["error_code"] == "conflicting_photo_sources",
                "ZIP photos and --photos-dir conflict mismatch")
        cases.append("conflicting_photo_sources")

        # Declaring photos_manifest without photos.csv is invalid_manifest before orphan_photo.
        zip_package_raw = open(zip_pkg, "rb").read()
        missing_photos_csv_entries = [
            (name, data)
            for name, data in zip_entries(zip_package_raw)
            if name != "photos.csv"
        ]
        missing_photos_csv_path = os.path.join(tmp, "photos-manifest-missing-csv.zip")
        with open(missing_photos_csv_path, "wb") as handle:
            handle.write(build_zip_entries(missing_photos_csv_entries))
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", missing_photos_csv_path],
        )
        payload = json.loads(out)
        _assert(
            rc == 1
            and len(payload["errors"]) >= 1
            and payload["errors"][0]["code"] == "LEDGER_PKG_ERR:invalid_manifest",
            "missing photos.csv did not fail first as invalid_manifest",
        )
        cases.append("photos_manifest_missing_csv")

        # A source ZIP photo rewrite must be rejected even when package and receipt agree.
        with zipfile.ZipFile(io.BytesIO(zip_package_raw), "r") as archive:
            zip_package_files = {
                name: archive.read(name)
                for name in archive.namelist()
            }
        old_photo_path = next(
            name for name in zip_package_files if name.startswith("photos/")
        )
        rewritten_photo = _make_png("coherent-source-rewrite")
        old_photo_sha = _sha256_bytes(photo_bytes)
        new_photo_sha = _sha256_bytes(rewritten_photo)

        def mutate_coherent_source_photo(name, data):
            if name == "manifest.json":
                obj = json.loads(data.decode("utf-8"))
                obj["stats"]["photo_bytes"] = len(rewritten_photo)
                return ledger_common.pkg_json_bytes(obj)
            if name == "photos.csv":
                lines = data.splitlines(keepends=True)
                for index, line in enumerate(lines):
                    body = line.rstrip(b"\r\n")
                    if body.endswith(old_photo_sha.encode("ascii")):
                        line_ending = line[len(body):]
                        lines[index] = (
                            body[: -len(old_photo_sha)]
                            + new_photo_sha.encode("ascii")
                            + line_ending
                        )
                return b"".join(lines)
            if name == old_photo_path:
                return rewritten_photo
            return data

        coherent_source_pkg = rewrite_zip(zip_package_raw, mutate_coherent_source_photo)
        coherent_source_pkg_path = os.path.join(tmp, "coherent-source-photo-rewrite.zip")
        with open(coherent_source_pkg_path, "wb") as handle:
            handle.write(coherent_source_pkg)
        coherent_source_files = {
            name: data
            for name, data in zip_entries(coherent_source_pkg)
        }
        coherent_source_receipt = json.loads(open(zip_receipt, encoding="utf-8").read())
        coherent_source_receipt["package_zip_sha256"] = _sha256_bytes(coherent_source_pkg)
        coherent_source_receipt["members_sha256"] = ledger_common.pkg_member_sha_map(
            coherent_source_files
        )
        coherent_source_receipt_path = os.path.join(
            tmp, "coherent-source-photo-rewrite.receipt.json"
        )
        _write_json_file(coherent_source_receipt_path, coherent_source_receipt)
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", coherent_source_pkg_path],
        )
        _assert(
            rc == 0 and json.loads(out)["ok"],
            "coherent photo rewrite package was not valid: " + out,
        )
        rc, out, _err = _run_cli(
            safe_convert.main,
            [
                "verify-package",
                "--source", zip_source_path,
                "--mapping", zip_mapping_confirmed_path,
                "--context", context_path,
                "--package", coherent_source_pkg_path,
                "--receipt", coherent_source_receipt_path,
            ],
        )
        payload = _last_json_line(out)
        _assert(
            rc == 1
            and payload["error_code"] == "artifact_mismatch"
            and all(payload["checks"].values()),
            "coherent source ZIP photo rewrite was not rejected by source recomputation",
        )
        cases.append("source_zip_photo_rewrite")

        # Missing category/time remain blank/date-only instead of being fabricated.
        gap_header = ["日期", "类型", "金额", "账户"]
        gap_rows = [["2026-08-15", "支出", "1.00", "示例银行卡"]]
        gap_source_path = os.path.join(tmp, "gap.csv")
        gap_source_raw = ledger_common.write_csv_bytes(gap_header, gap_rows, include_bom=True)
        with open(gap_source_path, "wb") as handle:
            handle.write(gap_source_raw)
        gap_targets = {}
        for name in ledger_common.STANDARD_HEADERS:
            gap_targets[name] = None
        gap_targets.update({
            "日期": "日期",
            "类型": "类型",
            "金额": "金额",
            "账户": "账户",
        })
        gap_mapping = {
            "schema": ledger_common.PKG_MAPPING_SCHEMA,
            "mapping_id": "synthetic-missing-fields",
            "mapping_version": 1,
            "status": "draft",
            "source_format": "csv",
            "source_header_row": 1,
            "source_file_sha256": _sha256_bytes(gap_source_raw),
            "source_header_sha256": ledger_common.canonical_header_sha256(tuple(gap_header)),
            "context_sha256": _sha256_bytes(context_raw),
            "target_columns": gap_targets,
            "constants": {},
            "ignored_columns": [],
            "enums": {},
            "amount_strategy": {"mode": "direct"},
            "date_strategy": {"mode": "date_only"},
            "exclude_rules": [],
            "ambiguities": [],
            "missing_fields_declared": ["category", "time"],
            "inferred_fields": [],
        }
        gap_draft_path = os.path.join(tmp, "gap.draft.json")
        gap_confirmed_path = os.path.join(tmp, "gap.confirmed.json")
        _write_json_file(gap_draft_path, gap_mapping)
        rc, _out, _err = run_with_tty(
            safe_convert.main,
            [
                "confirm-package",
                "--source", gap_source_path,
                "--draft", gap_draft_path,
                "--context", context_path,
                "--out", gap_confirmed_path,
            ],
            "CONFIRM\n",
        )
        _assert(rc == 0, "explicit missing category/time mapping failed confirmation")
        gap_pkg = os.path.join(tmp, "gap.zip")
        gap_receipt = os.path.join(tmp, "gap-receipt.json")
        rc, _out, _err = _run_cli(
            build_ledger_package.main,
            [
                "--source", gap_source_path,
                "--mapping", gap_confirmed_path,
                "--context", context_path,
                "--out", gap_pkg,
                "--receipt", gap_receipt,
            ],
        )
        _assert(rc == 0, "explicit missing category/time package build failed")
        with zipfile.ZipFile(gap_pkg, "r") as archive:
            gap_version, gap_out_header, gap_out_rows = ledger_common.read_csv_bytes_ex(
                archive.read("ledger.csv")
            )
        _assert(
            gap_version == "v1"
            and gap_out_header == ledger_common.STANDARD_HEADERS
            and gap_out_rows[0][1][1] == "2026-08-15"
            and gap_out_rows[0][1][2] == ""
            and gap_out_rows[0][1][3] == "",
            "missing category/time were fabricated instead of left explicit",
        )
        cases.append("explicit_missing_fields")

        # Unified photos.csv uses an exact 8 MiB cap; legacy packages keep 1 MiB.
        photos_csv_header = ledger_common.write_csv_bytes(
            ledger_common.PHOTO_PHOTOS_HEADERS,
            [],
            include_bom=False,
        )
        exact_photos_csv = photos_csv_header + b"\n" * (
            ledger_common.PKG_PHOTOS_CSV_MAX_BYTES - len(photos_csv_header)
        )
        oversized_photos_csv = exact_photos_csv + b"\n"
        exact_photos_pkg = package_with_padded_photos_csv(raw_package, exact_photos_csv)
        oversized_photos_pkg = package_with_padded_photos_csv(
            raw_package, oversized_photos_csv
        )
        exact_photos_pkg_path = os.path.join(tmp, "photos-csv-8mib-boundary.zip")
        oversized_photos_pkg_path = os.path.join(tmp, "photos-csv-over-8mib.zip")
        with open(exact_photos_pkg_path, "wb") as handle:
            handle.write(exact_photos_pkg)
        with open(oversized_photos_pkg_path, "wb") as handle:
            handle.write(oversized_photos_pkg)
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", exact_photos_pkg_path],
        )
        _assert(rc == 0 and json.loads(out)["ok"], "photos.csv exact 8 MiB boundary was rejected")
        rc, out, _err = _run_cli(
            validate_ledger_package.main,
            ["--input", oversized_photos_pkg_path],
        )
        payload = json.loads(out)
        _assert(
            rc == 2
            and any(
                item["code"] == "LEDGER_PKG_ERR:file_too_large"
                for item in payload["errors"]
            ),
            "photos.csv above 8 MiB did not return file_too_large",
        )
        _assert(
            ledger_common.read_pkg_photos_csv(
                exact_photos_csv,
                max_bytes=ledger_common.PKG_PHOTOS_CSV_MAX_BYTES,
            )
            == [],
            "photos.csv parser rejected exact 8 MiB input",
        )
        parser_rejected = False
        try:
            ledger_common.read_pkg_photos_csv(
                oversized_photos_csv,
                max_bytes=ledger_common.PKG_PHOTOS_CSV_MAX_BYTES,
            )
        except ledger_common.LedgerIOError as exc:
            parser_rejected = exc.code == "file_too_large"
        _assert(parser_rejected, "photos.csv parser accepted more than 8 MiB")
        legacy_large_photos = build_zip_entries([
            ("ledger.csv", b"x"),
            ("photos.csv", b"x" * (2 * 1024 * 1024)),
        ])
        legacy_rejected = False
        try:
            ledger_common.inspect_zip_bytes(legacy_large_photos)
        except ledger_common.LedgerIOError as exc:
            legacy_rejected = exc.code == "file_too_large"
        _assert(
            legacy_rejected,
            "legacy photo-package photos.csv 1 MiB cap changed",
        )
        cases.append("photos_csv_boundary")

        # Legacy photo-package validation remains supported by the new validator.
        legacy_dir = tempfile.mkdtemp(prefix="rstar-ledger-legacy-selftest-")
        try:
            materialize_examples.materialize(legacy_dir)
            legacy_pkg = os.path.join(legacy_dir, "photo-package-sample.zip")
            rc, out, _err = _run_cli(validate_ledger_package.main, ["--input", legacy_pkg])
            payload = json.loads(out)
            _assert(
                rc == 0
                and payload["ok"]
                and payload["format"] == ledger_common.PHOTO_PACKAGE_FORMAT,
                "legacy photo-package validation through new validator failed",
            )
        finally:
            shutil.rmtree(legacy_dir, ignore_errors=True)
        cases.append("legacy_photo_package")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return len(cases)


def main(argv):
    root = os.getcwd()
    idx = 0
    while idx < len(argv):
        if argv[idx] == "--root":
            if idx + 1 >= len(argv):
                sys.stderr.write("error: missing value for --root\n")
                return 2
            root = argv[idx + 1]
            idx += 2
        elif argv[idx] in ("-h", "--help"):
            sys.stdout.write("usage: self_test.py [--root <repo-or-skill-root>]\n")
            return 0
        else:
            sys.stderr.write("error: unknown option\n")
            return 2

    layout = _detect_layout(root)
    if layout is None:
        sys.stderr.write("error: cannot detect repo root or packaged skill root\n")
        return 2

    examples_tmp = tempfile.mkdtemp(prefix="rstar-examples-selftest-")
    layout["examples_dir"] = examples_tmp
    try:
        try:
            materialize_examples.materialize(examples_tmp)
        except materialize_examples.MaterializeError as exc:
            sys.stderr.write("FAIL: " + str(exc) + "\n")
            return 1
        try:
            (
                digest,
                photo_digest,
                v2_digest,
                photo_v2_digest,
                ledger_package_digest,
            ) = test_spec_checksum(layout)
            test_skill_version_compat(layout)
            n_scripts = test_ast_purity(layout)
            test_materialize_examples_unit(layout)
            n_samples = test_templates_and_examples(layout)
            n_vectors = test_vectors(layout) + test_v2_vectors(layout)
            n_security = (
                test_xlsx_security_and_legacy()
                + test_import_source_normalization(layout)
                + test_import_vectors_extra(layout)
                + test_v2_security_and_cli(layout)
            )
            n_rt = test_roundtrip_and_desensitization()
            n_strict = test_strict_context_enforcement(layout)
            n_wizard = test_make_book_context()
            n_safe = (
                test_safe_convert(layout)
                + test_mapping_flow(layout)
                + test_third_party_header_vectors(layout)
                + test_missing_items_and_mapping_normalization(layout)
                + test_import_vectors_cli(layout)
            )
            n_legacy = test_legacy_adapters(layout)
            n_photo_examples = test_photo_examples(layout)
            n_photo_vectors = test_photo_vectors(layout)
            n_account_vectors = test_account_init(layout)
            n_ledger_packages = test_ledger_packages(layout)
        except TestFailure as exc:
            sys.stderr.write("FAIL: " + str(exc) + "\n")
            return 1
        except Exception as exc:
            sys.stderr.write("ERROR: unexpected test exception: %s\n" % type(exc).__name__)
            return 1
    finally:
        shutil.rmtree(examples_tmp, ignore_errors=True)

    sys.stdout.write("standard-ledger-v1.md sha256: %s\n" % digest)
    sys.stdout.write("photo-package-v1.md sha256: %s\n" % photo_digest)
    sys.stdout.write("photo-package-v2.md sha256: %s\n" % photo_v2_digest)
    sys.stdout.write("standard-ledger-v2.md sha256: %s\n" % v2_digest)
    sys.stdout.write("ledger-package-v1.md sha256: %s\n" % ledger_package_digest)
    sys.stdout.write(
        "self_test (%s): PASS (scripts=%d, samples=%d, vectors=%d, security=%d, roundtrip_privacy=%d, strict_context=%d, wizard=%d, safe_convert=%d, legacy_adapters=%d, photo_examples=%d, photo_vectors=%d, account_vectors=%d, ledger_packages=%d)\n"
        % (
            layout["mode"],
            n_scripts,
            n_samples,
            n_vectors,
            n_security,
            n_rt,
            n_strict,
            n_wizard,
            n_safe,
            n_legacy,
            n_photo_examples,
            n_photo_vectors,
            n_account_vectors,
            n_ledger_packages,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
