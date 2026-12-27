#!/usr/bin/env python3
# Build the SkillHub variant of a Rstar skill by reusing the GitHub release packagers
# (stdlib only, deterministic output). The repository source file is SKILL.source.md
# and is written into every package as root SKILL.md; SkillHub frontmatter is injected
# only into the generated SkillHub copy, never into the repository source file.

import copy
import hashlib
import importlib.util
import json
import os
import posixpath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.parse
import zipfile

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(SCRIPT_DIR)
DISTRIBUTION_PATH = os.path.join(SCRIPT_DIR, "skill-distribution.json")
CAPABILITIES_PATH = os.path.join(SCRIPT_DIR, "skill-capabilities.json")
QUICKSTART_SRC = os.path.join(REPO_ROOT, "docs", "skills", "quick-start.md")
LICENSE_SRC = os.path.join(REPO_ROOT, "LICENSE")
GITHUB_BLOB = "https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/"
GITHUB_SKILL_REPOS = "https://github.com/SSRYLJRSS/"

SLUG_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
SEMVER_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
SEMVER_LITERAL_RE = re.compile(
    r"(?<![0-9A-Za-z._-])(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?![0-9A-Za-z._-])"
)
MARKDOWN_LINK_RE = re.compile(r"\]\(([^)\s]+)\)")
REFERENCE_DEF_RE = re.compile(r"^[ \t]{0,3}\[([^\]]+)\]:[ \t]*(?:<([^>\n]+)>|(\S+))")
ZIP_DATE = (2020, 1, 1, 0, 0, 0)

SOURCE_SKILL_NAME = "SKILL.source.md"
PACKAGE_SKILL_NAME = "SKILL.md"

# Single shared SkillHub compliance policy: 42 binary/extensions that the
# SkillHub GitHub import rejects or silently skips, plus .keystore, matched
# case-insensitively, alongside the repository's own secret/VCS exclusions.
SKILLHUB_FORBIDDEN_EXTENSIONS = (
    ".exe",
    ".dll",
    ".so",
    ".dylib",
    ".bin",
    ".dat",
    ".zip",
    ".tar",
    ".gz",
    ".bz2",
    ".rar",
    ".7z",
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".bmp",
    ".ico",
    ".webp",
    ".mp3",
    ".mp4",
    ".avi",
    ".mov",
    ".wav",
    ".flac",
    ".pdf",
    ".doc",
    ".docx",
    ".xls",
    ".xlsx",
    ".ppt",
    ".pptx",
    ".class",
    ".jar",
    ".war",
    ".o",
    ".a",
    ".lib",
    ".pyc",
    ".pyo",
    ".wasm",
    ".DS_Store",
    ".keystore",
)
SKILLHUB_JUNK_BASENAMES = ("_meta.json", "thumbs.db", ".ds_store")
SKILLHUB_FORBIDDEN_BASENAMES = (".git", ".env", ".npmrc", ".netrc", "__pycache__")
SKILLHUB_MAX_FILES = 200
SKILLHUB_MAX_BYTES = 10485760

SKILL_MD_MAX_BYTES = 32768
SKILL_MD_MAX_LINES = 500
DESCRIPTION_MAX_CHARS = 1024
COMPATIBILITY_MAX_CHARS = 500
SOURCE_FRONTMATTER_KEYS = ("name", "description", "compatibility")
CANONICAL_THIRD_PARTY_SOURCES = (
    "微信支付",
    "支付宝",
    "美团",
    "京东",
    "银行对账单",
    "钱迹",
    "鲨鱼记账",
    "随手记",
)

SKILLS = {
    "rule-author": {
        "skill_dir": "skills/rstar-rule-author",
        "packager": "package_rule_skill",
    },
    "ledger-converter": {
        "skill_dir": "skills/rstar-ledger-converter",
        "packager": "package_import_skill",
    },
}

PLATFORM_FRONTMATTER_KEYS = (
    "slug",
    "version",
    "displayName",
    "summary",
    "license",
    "homepage",
    "tags",
)

USAGE = (
    "usage: package_skillhub.py --skill <rule-author|ledger-converter> [--out <dir>] [--zip <zip>] [--meta <json>]\n"
    "       package_skillhub.py --check [--meta <json>]"
)


class SkillHubError(Exception):
    pass


def read_bytes(path, what):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise SkillHubError(what + " is missing or unreadable")


def read_text(path, what):
    data = read_bytes(path, what)
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise SkillHubError(what + " is not valid UTF-8")


def write_bytes(path, data):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "wb") as handle:
        handle.write(data)


def load_distribution(path=None):
    text = read_text(path or DISTRIBUTION_PATH, "skill-distribution.json")
    try:
        parsed = json.loads(text)
    except ValueError:
        raise SkillHubError("skill-distribution.json is not valid JSON")
    if not isinstance(parsed, dict) or not isinstance(parsed.get("skills"), dict):
        raise SkillHubError("skill-distribution.json must contain a skills object")
    return parsed


def read_version_exact(skill_key):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    raw = read_bytes(
        os.path.join(REPO_ROOT, SKILLS[skill_key]["skill_dir"], "VERSION"), "VERSION"
    )
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise SkillHubError("VERSION is not valid UTF-8")
    version = text.strip()
    if text != version + "\n":
        raise SkillHubError("VERSION must be exactly <version> followed by one LF newline")
    return version


def is_valid_slug(value):
    return (
        isinstance(value, str)
        and 2 <= len(value) <= 128
        and SLUG_RE.match(value) is not None
    )


def is_valid_semver(value):
    return isinstance(value, str) and SEMVER_RE.match(value) is not None


def metadata_for(distribution, skill_key):
    skills = distribution.get("skills")
    if not isinstance(skills, dict) or skill_key not in skills:
        raise SkillHubError("missing distribution entry for " + skill_key)
    meta = skills[skill_key]
    if not isinstance(meta, dict):
        raise SkillHubError("distribution entry must be an object: " + skill_key)
    return meta


def validate_metadata(skill_key, meta, version_text):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    if not isinstance(meta, dict):
        raise SkillHubError("metadata must be an object")
    required = (
        "slug",
        "displayName",
        "version",
        "license",
        "homepage",
        "tags",
        "summary",
        "skillDir",
        "entry",
        "file",
    )
    for key in required:
        if key not in meta:
            raise SkillHubError("metadata missing field: " + key)
    slug = meta["slug"]
    if not is_valid_slug(slug):
        raise SkillHubError("slug must be kebab-case, 2-128 chars")
    expected_dir = SKILLS[skill_key]["skill_dir"]
    if meta["skillDir"] != expected_dir:
        raise SkillHubError("skillDir must be " + expected_dir)
    if slug != os.path.basename(expected_dir):
        raise SkillHubError(
            "slug must match skill directory name: " + os.path.basename(expected_dir)
        )
    if meta["entry"] != "SKILL.md":
        raise SkillHubError("entry must be SKILL.md")
    version = meta["version"]
    if not is_valid_semver(version):
        raise SkillHubError("version must be SemVer MAJOR.MINOR.PATCH")
    if version != version_text:
        raise SkillHubError(
            "version does not match VERSION file (metadata=%s, VERSION=%s)"
            % (version, version_text)
        )
    display = meta["displayName"]
    if not isinstance(display, str) or not display.strip() or "\n" in display:
        raise SkillHubError("displayName must be a non-empty single line")
    if meta["license"] != "LicenseRef-MITNC-1.0":
        raise SkillHubError("license must be LicenseRef-MITNC-1.0")
    homepage = meta["homepage"]
    if not isinstance(homepage, str) or not homepage.startswith("https://"):
        raise SkillHubError("homepage must be an https URL")
    summary = meta["summary"]
    if not isinstance(summary, str) or not summary.strip() or "\n" in summary:
        raise SkillHubError("summary must be a non-empty single line")
    tags = meta["tags"]
    if (
        not isinstance(tags, list)
        or not tags
        or any(
            not isinstance(tag, str) or not tag.strip() or "\n" in tag for tag in tags
        )
    ):
        raise SkillHubError("tags must be a non-empty list of single-line strings")
    expected_file = slug + "-skill-" + version + ".zip"
    if meta["file"] != expected_file:
        raise SkillHubError("file must be " + expected_file)
    return meta


def _require_exact_keys(obj, expected, what):
    if not isinstance(obj, dict):
        raise SkillHubError(what + " must be an object")
    if set(obj.keys()) != set(expected):
        raise SkillHubError(what + " keys must be exactly: " + ", ".join(expected))
    return obj


def _require_single_line(value, what, max_chars=None):
    if not isinstance(value, str) or not value.strip() or "\n" in value or "\r" in value:
        raise SkillHubError(what + " must be a non-empty single-line string")
    if max_chars is not None and len(value) > max_chars:
        raise SkillHubError(what + " exceeds %d chars" % max_chars)
    return value


def _require_string_list(value, what):
    if not isinstance(value, list) or not value:
        raise SkillHubError(what + " must be a non-empty list")
    for item in value:
        _require_single_line(item, what + " item")
    return value


def _require_bool_map(value, expected, what):
    _require_exact_keys(value, tuple(expected.keys()), what)
    for key, expected_value in expected.items():
        actual = value[key]
        if type(actual) is not bool or actual != expected_value:
            raise SkillHubError(
                what + " field must be " + str(expected_value).lower() + ": " + key
            )
    return value


def validate_capabilities(manifest):
    _require_exact_keys(manifest, ("schema", "skills"), "skill-capabilities.json")
    if type(manifest["schema"]) is not int or manifest["schema"] != 1:
        raise SkillHubError("skill-capabilities.json schema must be 1")
    skills = manifest["skills"]
    _require_exact_keys(
        skills, ("rule-author", "ledger-converter"), "skill-capabilities.json skills"
    )

    rule = _require_exact_keys(
        skills["rule-author"],
        ("compatibility", "sources", "capabilities", "limitations", "boundaries"),
        "capabilities rule-author",
    )
    _require_single_line(
        rule["compatibility"], "rule-author compatibility", COMPATIBILITY_MAX_CHARS
    )
    for key in ("sources", "capabilities", "limitations"):
        _require_string_list(rule[key], "rule-author " + key)
    _require_bool_map(
        rule["boundaries"],
        {
            "synthetic_data_only": True,
            "real_bills_allowed": False,
            "network_access": False,
            "script_spawns_adb": False,
        },
        "rule-author boundaries",
    )

    conv = _require_exact_keys(
        skills["ledger-converter"],
        (
            "compatibility",
            "fixed_adapters",
            "pending_fixed_adapters",
            "third_party_sources",
            "paths",
            "capabilities",
            "limitations",
            "boundaries",
        ),
        "capabilities ledger-converter",
    )
    _require_single_line(
        conv["compatibility"], "ledger-converter compatibility", COMPATIBILITY_MAX_CHARS
    )
    for key in ("capabilities", "limitations"):
        _require_string_list(conv[key], "ledger-converter " + key)

    fixed = conv["fixed_adapters"]
    if not isinstance(fixed, list) or not fixed:
        raise SkillHubError("ledger-converter fixed_adapters must be a non-empty list")
    fixed_ids = []
    for entry in fixed:
        _require_exact_keys(entry, ("id", "label"), "ledger-converter fixed adapter")
        fixed_ids.append(_require_single_line(entry["id"], "fixed adapter id"))
        _require_single_line(entry["label"], "fixed adapter label")
    if fixed_ids != ["legacy-rstar-csv", "legacy-rstar-6sheet-xlsx"]:
        raise SkillHubError(
            "ledger-converter fixed_adapters must be exactly legacy-rstar-csv and legacy-rstar-6sheet-xlsx"
        )

    pending = conv["pending_fixed_adapters"]
    if not isinstance(pending, list):
        raise SkillHubError("ledger-converter pending_fixed_adapters must be a list")
    for entry in pending:
        _require_exact_keys(entry, ("id", "label", "condition"), "pending fixed adapter")
        _require_single_line(entry["id"], "pending adapter id")
        _require_single_line(entry["label"], "pending adapter label")
        _require_single_line(entry["condition"], "pending adapter condition")

    third = _require_string_list(
        conv["third_party_sources"], "ledger-converter third_party_sources"
    )
    if tuple(third) != CANONICAL_THIRD_PARTY_SOURCES:
        raise SkillHubError(
            "ledger-converter third_party_sources must be exactly the 8 approved sources in canonical order"
        )

    paths = conv["paths"]
    if not isinstance(paths, list) or len(paths) != 2:
        raise SkillHubError("ledger-converter paths must contain exactly two paths")
    path_by_id = {}
    for path in paths:
        if not isinstance(path, dict) or "id" not in path:
            raise SkillHubError("ledger-converter path must be an object with id")
        pid = _require_single_line(path["id"], "path id")
        if pid in path_by_id:
            raise SkillHubError("duplicate ledger-converter path: " + pid)
        path_by_id[pid] = path
    if set(path_by_id) != {"fixed_adapter", "third_party_mapping"}:
        raise SkillHubError("ledger-converter paths must be fixed_adapter and third_party_mapping")
    fixed_path = _require_exact_keys(
        path_by_id["fixed_adapter"],
        ("id", "label", "adapters", "requires"),
        "fixed_adapter path",
    )
    _require_single_line(fixed_path["label"], "fixed_adapter label")
    if fixed_path["adapters"] != fixed_ids:
        raise SkillHubError("fixed_adapter path adapters must match fixed_adapters")
    if fixed_path["requires"] != ["adapter_evidence", "synthetic_fixtures"]:
        raise SkillHubError(
            "fixed_adapter path requires must be adapter_evidence and synthetic_fixtures"
        )
    mapped_path = _require_exact_keys(
        path_by_id["third_party_mapping"],
        ("id", "label", "sources", "requires"),
        "third_party_mapping path",
    )
    _require_single_line(mapped_path["label"], "third_party_mapping label")
    if mapped_path["sources"] != third:
        raise SkillHubError("third_party_mapping path sources must match third_party_sources")
    if mapped_path["requires"] != [
        "header_explanation",
        "mapping_draft",
        "user_confirmation",
        "script_replay",
    ]:
        raise SkillHubError(
            "third_party_mapping path requires header_explanation, mapping_draft, user_confirmation and script_replay"
        )
    _require_bool_map(
        conv["boundaries"],
        {
            "app_direct_third_party_import": False,
            "model_writes_final_ledger": False,
            "guess_ambiguous_values": False,
            "network_access": False,
            "requires_strict_context": True,
            "synthetic_examples_only": True,
        },
        "ledger-converter boundaries",
    )
    return manifest


def load_capabilities(path=None):
    text = read_text(path or CAPABILITIES_PATH, "skill-capabilities.json")
    try:
        parsed = json.loads(text)
    except ValueError:
        raise SkillHubError("skill-capabilities.json is not valid JSON")
    return validate_capabilities(parsed)


def render_description(skill_key, manifest):
    row = validate_capabilities(manifest)["skills"][skill_key]
    if skill_key == "ledger-converter":
        fixed = "、".join(entry["label"] for entry in row["fixed_adapters"])
        pending = "".join(
            entry["label"] + entry["condition"] + "。"
            for entry in row["pending_fixed_adapters"]
        )
        third = "、".join(row["third_party_sources"])
        return (
            "把第三方账单和旧版 Rstar 导出转换为冻结的 18 列 standard-ledger-v1 CSV/XLSX，"
            "支持 29 列 standard-ledger-v2 离线校验、无损互转与 h1: 导入键生成，"
            "并提供 photo-package-v1 与 photo-package-v2 图文包的导入制作、导出制作与离线校验，"
            "以及 rstar-account-init-v1 账户初始化包模板与离线校验（只处理账户实体，不导流水、不写账本、"
            "不支持多币种；本地离线、Python 3.8+ 零依赖）。两条路径：固定适配器（有版本与合成夹具）自动转换"
            + fixed
            + "；"
            + pending
            + third
            + " 共 "
            + str(len(row["third_party_sources"]))
            + " 类第三方来源在 Skill 内提供逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；"
            "模型只提草案，不确定即问用户，不猜歧义或编造未出现列；App 不做第三方直导。"
        )
    if skill_key == "rule-author":
        caps = "；".join(row["capabilities"])
        return (
            "按冻结的 rule-pack-v1 / v2 规范编写、校验、模拟并本地打包 R星记账规则包（"
            + caps
            + "）。仅使用测试设备与合成数据，不接触真实账单、截图或令牌；"
            "离线 Python 3.8+ 零依赖脚本，不自动安装或调用 adb。"
            "Use when authoring or updating a rule pack (v1 or v2), checking strict JSON validation errors, "
            "simulating a11y/notice/OCR rules with synthetic fixtures, or troubleshooting rule imports and updates."
        )
    raise SkillHubError("unknown skill key: " + str(skill_key))


def render_capability_list(skill_key, manifest):
    row = validate_capabilities(manifest)["skills"][skill_key]
    if skill_key == "ledger-converter":
        fixed = "、".join(entry["label"] for entry in row["fixed_adapters"])
        pending = "；".join(
            entry["label"] + entry["condition"]
            for entry in row["pending_fixed_adapters"]
        )
        third = "、".join(row["third_party_sources"])
        caps = "；".join(row["capabilities"])
        limits = "；".join(row["limitations"])
        return "\n".join(
            [
                "- 固定适配器（有版本与合成夹具）：自动转换"
                + fixed
                + ("；" + pending if pending else "")
                + "。",
                "- 第三方 "
                + str(len(row["third_party_sources"]))
                + " 类（逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；App 不做第三方直导）："
                + third
                + "。",
                "- 能力：" + caps + "。",
                "- 限制：" + limits + "。",
            ]
        )
    if skill_key == "rule-author":
        sources = "；".join(row["sources"])
        caps = "；".join(row["capabilities"])
        limits = "；".join(row["limitations"])
        return "\n".join(
            [
                "- 支持来源：" + sources + "。",
                "- 能力：" + caps + "。",
                "- 限制：" + limits + "。",
            ]
        )
    raise SkillHubError("unknown skill key: " + str(skill_key))


def assert_skill_md_budget(text, label="SKILL.md"):
    data = text.encode("utf-8")
    line_count = len(text.splitlines())
    if len(data) > SKILL_MD_MAX_BYTES:
        raise SkillHubError(
            label
            + " exceeds UTF-8 byte budget: "
            + str(len(data))
            + " > "
            + str(SKILL_MD_MAX_BYTES)
        )
    if line_count > SKILL_MD_MAX_LINES:
        raise SkillHubError(
            label
            + " exceeds line budget: "
            + str(line_count)
            + " > "
            + str(SKILL_MD_MAX_LINES)
        )
    return len(data), line_count


def split_frontmatter(text):
    if not text.startswith("---\n"):
        raise SkillHubError("SKILL.md must start with a frontmatter block")
    end = text.find("\n---\n", 4)
    if end < 0:
        raise SkillHubError("SKILL.md frontmatter is not terminated")
    return text[4:end].splitlines(), text[end + 5 :]


def parse_frontmatter_fields(text):
    lines, _body = split_frontmatter(text)
    fields = {}
    for line in lines:
        if not line.strip():
            continue
        if ":" not in line:
            raise SkillHubError("invalid frontmatter line (missing colon)")
        key, raw = line.split(":", 1)
        key = key.strip()
        if not key:
            raise SkillHubError("invalid frontmatter line (empty key)")
        if key in fields:
            raise SkillHubError("duplicate frontmatter field: " + key)
        raw = raw.strip()
        if raw.startswith('"') or raw.startswith("["):
            try:
                value = json.loads(raw)
            except ValueError:
                raise SkillHubError(
                    "invalid JSON-style frontmatter value for " + key
                )
        else:
            value = raw
        fields[key] = value
    return fields


def _expected_skill_name(skill_key):
    return os.path.basename(SKILLS[skill_key]["skill_dir"])


def _validate_source_field_values(skill_key, fields):
    name = fields.get("name")
    if not isinstance(name, str) or not name.strip() or "\n" in name or "\r" in name:
        raise SkillHubError("source SKILL.md missing frontmatter name")
    if len(name) > 64 or SLUG_RE.match(name) is None:
        raise SkillHubError("source SKILL.md name must be lowercase kebab-case, 1-64 chars")
    if name != _expected_skill_name(skill_key):
        raise SkillHubError("source SKILL.md name must match skill directory name")
    desc = fields.get("description")
    if not isinstance(desc, str) or not desc.strip() or "\n" in desc or "\r" in desc:
        raise SkillHubError("source SKILL.md missing frontmatter description")
    if len(desc) > DESCRIPTION_MAX_CHARS:
        raise SkillHubError("source SKILL.md description exceeds %d chars" % DESCRIPTION_MAX_CHARS)
    comp = fields.get("compatibility")
    if not isinstance(comp, str) or not comp.strip() or "\n" in comp or "\r" in comp:
        raise SkillHubError("source SKILL.md missing frontmatter compatibility")
    if len(comp) > COMPATIBILITY_MAX_CHARS:
        raise SkillHubError("source SKILL.md compatibility exceeds %d chars" % COMPATIBILITY_MAX_CHARS)
    return name, desc, comp


def assert_source_frontmatter(text, skill_key):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    fields = parse_frontmatter_fields(text)
    for key in PLATFORM_FRONTMATTER_KEYS:
        if key in fields:
            raise SkillHubError("source SKILL.md must not contain platform field: " + key)
    if "license" in fields:
        raise SkillHubError("source SKILL.md must not contain license (SkillHub-injected only)")
    unknown = sorted(set(fields) - set(SOURCE_FRONTMATTER_KEYS))
    if unknown:
        raise SkillHubError("source SKILL.md has unknown frontmatter field: " + unknown[0])
    for key in SOURCE_FRONTMATTER_KEYS:
        if key not in fields:
            raise SkillHubError("source SKILL.md missing frontmatter " + key)
    _validate_source_field_values(skill_key, fields)
    return fields


def validate_source_skill_md(skill_key, text, manifest, meta, version):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    fields = assert_source_frontmatter(text, skill_key)
    row = validate_capabilities(manifest)["skills"][skill_key]
    if fields["compatibility"] != row["compatibility"]:
        raise SkillHubError("SKILL.md compatibility differs from skill-capabilities.json")
    expected_desc = render_description(skill_key, manifest)
    if fields["description"] != expected_desc:
        raise SkillHubError("SKILL.md description differs from capability manifest")
    semver = SEMVER_LITERAL_RE.search(text)
    if semver:
        raise SkillHubError(
            "SKILL.md must not hardcode SemVer (single source VERSION): " + semver.group(0)
        )
    support_list = render_capability_list(skill_key, manifest)
    if support_list not in text:
        raise SkillHubError("SKILL.md capability list differs from capability manifest")
    if fields["name"] != meta["slug"]:
        raise SkillHubError("SKILL.md name must match distribution slug")
    assert_skill_md_budget(text, "SKILL.md")
    return fields


def validate_skillhub_skill_md(skill_key, text, meta, version, manifest):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    fields = parse_frontmatter_fields(text)
    allowed = set(SOURCE_FRONTMATTER_KEYS) | set(PLATFORM_FRONTMATTER_KEYS)
    unknown = sorted(set(fields) - allowed)
    if unknown:
        raise SkillHubError("SkillHub SKILL.md has unknown frontmatter field: " + unknown[0])
    for key in SOURCE_FRONTMATTER_KEYS:
        if key not in fields:
            raise SkillHubError("SkillHub SKILL.md missing frontmatter " + key)
    _validate_source_field_values(skill_key, fields)
    row = validate_capabilities(manifest)["skills"][skill_key]
    if fields["compatibility"] != row["compatibility"]:
        raise SkillHubError("SkillHub SKILL.md compatibility differs from skill-capabilities.json")
    if fields["description"] != render_description(skill_key, manifest):
        raise SkillHubError("SkillHub SKILL.md description differs from capability manifest")
    for key in PLATFORM_FRONTMATTER_KEYS:
        if key not in fields:
            raise SkillHubError("SkillHub SKILL.md missing frontmatter " + key)
        if fields[key] != meta[key]:
            raise SkillHubError("SkillHub SKILL.md platform field mismatch: " + key)
    if not is_valid_slug(fields["slug"]):
        raise SkillHubError("SkillHub SKILL.md slug is invalid")
    if fields["version"] != version or not is_valid_semver(fields["version"]):
        raise SkillHubError("SkillHub SKILL.md version is invalid")
    if fields["name"] != meta["slug"]:
        raise SkillHubError("SkillHub SKILL.md name must match slug")
    if fields["license"] != "LicenseRef-MITNC-1.0":
        raise SkillHubError("SkillHub SKILL.md license must be LicenseRef-MITNC-1.0")
    assert_skill_md_budget(text, "SkillHub SKILL.md")
    return fields


def inject_skillhub_frontmatter(text, meta, version, skill_key):
    assert_source_frontmatter(text, skill_key)
    lines, body = split_frontmatter(text)
    generated = [
        "slug: " + meta["slug"],
        "version: " + version,
        "displayName: " + json.dumps(meta["displayName"], ensure_ascii=False),
        "summary: " + json.dumps(meta["summary"], ensure_ascii=False),
        "license: " + meta["license"],
        "homepage: " + meta["homepage"],
        "tags: " + json.dumps(meta["tags"], ensure_ascii=False),
    ]
    kept = [line for line in lines if line.strip() != ""]
    return "---\n" + "\n".join(kept + generated) + "\n---\n" + body


def rewrite_source_skill_links(text, package_rel_path):
    """Rewrite markdown links to a source SKILL.source.md into package SKILL.md links."""
    package_rel_path = package_rel_path.replace(os.sep, "/")
    package_rel_dir = posixpath.dirname(package_rel_path)

    def replace(match):
        target = match.group(1)
        if target.startswith(("http://", "https://", "mailto:", "tel:", "#")):
            return match.group(0)
        path, sep, fragment = target.partition("#")
        suffix = (sep + fragment) if sep else ""
        if posixpath.basename(path) != SOURCE_SKILL_NAME:
            return match.group(0)
        new_target = posixpath.relpath(PACKAGE_SKILL_NAME, package_rel_dir or ".") + suffix
        return "](" + new_target + ")"

    return MARKDOWN_LINK_RE.sub(replace, text)


def adapt_quickstart(text, skill_key):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    # Normalize working-tree line endings so Windows/macOS/Linux checkouts
    # produce identical QUICKSTART.md bytes.
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    own_dir = os.path.basename(SKILLS[skill_key]["skill_dir"])
    is_rule = skill_key == "rule-author"
    is_converter = skill_key == "ledger-converter"
    converter_refs = os.path.join(
        REPO_ROOT, "skills", "rstar-ledger-converter", "references"
    )

    def rewrite(target):
        if target.startswith(("http://", "https://", "mailto:", "tel:", "#")):
            return target
        if target.startswith("/"):
            raise SkillHubError("absolute markdown link in quick-start: " + target)
        path, sep, fragment = target.partition("#")
        suffix = (sep + fragment) if sep else ""
        if not path:
            return target
        if path.startswith("../../skills/"):
            rest = path[len("../../skills/") :]
            if rest.startswith(own_dir + "/"):
                local = rest[len(own_dir) + 1 :]
                if local == SOURCE_SKILL_NAME:
                    local = PACKAGE_SKILL_NAME
                return local + suffix
            if rest.endswith("/" + SOURCE_SKILL_NAME):
                other_dir = rest.split("/", 1)[0]
                return (
                    GITHUB_SKILL_REPOS
                    + other_dir
                    + "/blob/main/"
                    + PACKAGE_SKILL_NAME
                    + suffix
                )
            return GITHUB_BLOB + path[len("../../") :] + suffix
        if path.startswith("../rules/"):
            rest = path[len("../rules/") :]
            if is_rule:
                if rest in ("rule-pack-v1.md", "rule-pack-v1.sha256"):
                    return "references/" + rest + suffix
                if rest.startswith("v2/"):
                    return rest + suffix
                if rest.startswith("examples/"):
                    return rest + suffix
                if rest.startswith("test-vectors/"):
                    return rest + suffix
            return GITHUB_BLOB + "docs/rules/" + rest + suffix
        if path.startswith("../import/"):
            rest = path[len("../import/") :]
            if is_converter:
                if rest in ("standard-ledger-v1.md", "standard-ledger-v1.sha256"):
                    return "references/" + rest + suffix
                if os.path.isfile(os.path.join(converter_refs, rest)):
                    return "references/" + rest + suffix
            return GITHUB_BLOB + "docs/import/" + rest + suffix
        if path.startswith("../maintenance/"):
            return (
                GITHUB_BLOB
                + "docs/maintenance/"
                + path[len("../maintenance/") :]
                + suffix
            )
        if path.startswith("../../scripts/"):
            return GITHUB_BLOB + path[len("../../") :] + suffix
        raise SkillHubError("unsupported relative link in quick-start: " + target)

    adapted = MARKDOWN_LINK_RE.sub(
        lambda match: "](" + rewrite(match.group(1)) + ")", text
    )
    if SOURCE_SKILL_NAME in adapted:
        raise SkillHubError("adapted quick-start still references " + SOURCE_SKILL_NAME)
    return adapted


def _self_check_link_rewrites():
    rewritten = rewrite_source_skill_links(
        "见 [说明](../SKILL.source.md#top) 与 [教程](guide.md)。", "references/photo-workflow.md"
    )
    if rewritten != "见 [说明](../SKILL.md#top) 与 [教程](guide.md)。":
        raise SkillHubError("source SKILL link rewrite self-check failed: " + rewritten)
    sample = (
        "[own](../../skills/rstar-rule-author/SKILL.source.md)"
        " [other](../../skills/rstar-ledger-converter/SKILL.source.md)"
        " [guide](../../skills/rstar-rule-author/references/onboarding.md)"
    )
    adapted = adapt_quickstart(sample, "rule-author")
    if (
        "[own](SKILL.md)" not in adapted
        or "[other](https://github.com/SSRYLJRSS/rstar-ledger-converter/blob/main/SKILL.md)" not in adapted
        or "SKILL.source.md" in adapted
    ):
        raise SkillHubError("adapt_quickstart source link mapping self-check failed: " + adapted)


def _is_link_or_reparse(path, entry_stat):
    reparse_flag = getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)
    file_attributes = getattr(entry_stat, "st_file_attributes", 0)
    is_junction = getattr(os.path, "isjunction", None)
    return (
        stat.S_ISLNK(entry_stat.st_mode)
        or os.path.islink(path)
        or bool(reparse_flag and (file_attributes & reparse_flag))
        or (is_junction is not None and is_junction(path))
    )


def _skillhub_name_error(name, rel):
    lower = name.lower()
    if lower in SKILLHUB_JUNK_BASENAMES:
        return "junk basename not allowed in SkillHub package: " + rel
    if lower.startswith("._"):
        return "junk basename prefix ._ not allowed in SkillHub package: " + rel
    if lower == "__macosx":
        return "junk directory __MACOSX not allowed in SkillHub package: " + rel
    if lower in SKILLHUB_FORBIDDEN_BASENAMES:
        return "forbidden entry in SkillHub package: " + rel
    if lower.startswith(".env."):
        return "forbidden entry in SkillHub package (.env.*): " + rel
    for ext in SKILLHUB_FORBIDDEN_EXTENSIONS:
        if lower.endswith(ext.lower()):
            return (
                "forbidden binary/extension %s not allowed in SkillHub package: %s"
                % (ext, rel)
            )
    if lower == SOURCE_SKILL_NAME.lower():
        return "source file %s must not appear in SkillHub package: %s" % (
            SOURCE_SKILL_NAME,
            rel,
        )
    return None


def _skillhub_relative_path_error(rel):
    if (
        not isinstance(rel, str)
        or not rel
        or rel.startswith("/")
        or "\\" in rel
        or any(part in ("", ".", "..") for part in rel.split("/"))
    ):
        return "unsafe path in SkillHub package: " + str(rel)
    return None


def validate_skillhub_tree(
    root,
    skill_key=None,
    meta=None,
    manifest=None,
    version=None,
    require_frontmatter=True,
):
    """Shared SkillHub GitHub-import compliance check for a package/staging tree.

    Enforces the 42 forbidden binary extensions plus .keystore (case-insensitive),
    junk basenames/directories, VCS/secret exclusions, no symlinks/junctions,
    safe relative paths, strict UTF-8 without NUL, no zero-byte files, file and
    byte limits, root SKILL.md/frontmatter requirements and no SKILL.source.md
    residue. Errors name the offending path or count.
    """
    root = os.path.abspath(root)
    if not os.path.isdir(root):
        raise SkillHubError("SkillHub package root is missing: " + root)
    try:
        root_stat = os.lstat(root)
    except OSError:
        raise SkillHubError("cannot inspect SkillHub package root: " + root)
    if _is_link_or_reparse(root, root_stat) or not stat.S_ISDIR(root_stat.st_mode):
        raise SkillHubError("SkillHub package root must be a real directory: " + root)
    files = {}
    total_bytes = 0
    file_count = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
        if rel_dir == ".":
            rel_dir = ""
        for name in sorted(dirnames):
            rel = name if not rel_dir else rel_dir + "/" + name
            full = os.path.join(dirpath, name)
            path_error = _skillhub_relative_path_error(rel)
            if path_error is not None:
                raise SkillHubError(path_error)
            error = _skillhub_name_error(name, rel)
            if error is not None:
                raise SkillHubError(error)
            try:
                entry_stat = os.lstat(full)
            except OSError:
                raise SkillHubError("cannot inspect SkillHub package entry: " + rel)
            if _is_link_or_reparse(full, entry_stat):
                raise SkillHubError("symlink/junction not allowed in SkillHub package: " + rel)
            if not stat.S_ISDIR(entry_stat.st_mode):
                raise SkillHubError("unsupported directory entry in SkillHub package: " + rel)
        for name in sorted(filenames):
            rel = name if not rel_dir else rel_dir + "/" + name
            full = os.path.join(dirpath, name)
            path_error = _skillhub_relative_path_error(rel)
            if path_error is not None:
                raise SkillHubError(path_error)
            error = _skillhub_name_error(name, rel)
            if error is not None:
                raise SkillHubError(error)
            try:
                entry_stat = os.lstat(full)
            except OSError:
                raise SkillHubError("cannot inspect SkillHub package entry: " + rel)
            if _is_link_or_reparse(full, entry_stat):
                raise SkillHubError("symlink/junction not allowed in SkillHub package: " + rel)
            if not stat.S_ISREG(entry_stat.st_mode):
                raise SkillHubError("unsupported file type in SkillHub package: " + rel)
            file_count += 1
            if file_count > SKILLHUB_MAX_FILES:
                raise SkillHubError(
                    "SkillHub package exceeds %d files (at %s)" % (SKILLHUB_MAX_FILES, rel)
                )
            data = read_bytes(full, rel)
            if len(data) == 0:
                raise SkillHubError("zero-byte file not allowed in SkillHub package: " + rel)
            total_bytes += len(data)
            if total_bytes > SKILLHUB_MAX_BYTES:
                raise SkillHubError(
                    "SkillHub package exceeds %d bytes (at %s)" % (SKILLHUB_MAX_BYTES, rel)
                )
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError:
                raise SkillHubError("file is not valid UTF-8 in SkillHub package: " + rel)
            if "\x00" in text:
                raise SkillHubError("NUL byte not allowed in SkillHub package: " + rel)
            if SOURCE_SKILL_NAME.lower() in text.lower():
                raise SkillHubError(
                    "SkillHub package must not reference %s: %s" % (SOURCE_SKILL_NAME, rel)
                )
            files[rel] = text
    if PACKAGE_SKILL_NAME not in files:
        raise SkillHubError("package root is missing " + PACKAGE_SKILL_NAME)
    skill_text = files[PACKAGE_SKILL_NAME]
    if not skill_text.strip():
        raise SkillHubError("package " + PACKAGE_SKILL_NAME + " is empty")
    if require_frontmatter:
        fields = parse_frontmatter_fields(skill_text)
        allowed = set(SOURCE_FRONTMATTER_KEYS) | set(PLATFORM_FRONTMATTER_KEYS)
        unknown = sorted(set(fields) - allowed)
        if unknown:
            raise SkillHubError("SKILL.md has unknown frontmatter field: " + unknown[0])
        for key in ("name", "slug", "description", "version", "displayName"):
            value = fields.get(key)
            if not isinstance(value, str) or not value.strip():
                raise SkillHubError("SKILL.md missing or empty frontmatter field: " + key)
        if "\n" in fields["displayName"] or "\r" in fields["displayName"]:
            raise SkillHubError("SKILL.md displayName must be a single line")
        name = fields["name"]
        if len(name) > 64 or SLUG_RE.match(name) is None:
            raise SkillHubError(
                "SKILL.md name must be lowercase kebab-case, 1-64 chars: " + str(name)
            )
        if fields["name"] != fields["slug"]:
            raise SkillHubError("SKILL.md name must match slug")
        description = fields["description"]
        if "\n" in description or "\r" in description:
            raise SkillHubError("SKILL.md description must be a single line")
        if len(description) > DESCRIPTION_MAX_CHARS:
            raise SkillHubError(
                "SKILL.md description exceeds %d chars: %s"
                % (DESCRIPTION_MAX_CHARS, fields["description"])
            )
        if not is_valid_slug(fields["slug"]):
            raise SkillHubError("SKILL.md slug is invalid: " + str(fields["slug"]))
        if not is_valid_semver(fields["version"]):
            raise SkillHubError(
                "SKILL.md version must be SemVer MAJOR.MINOR.PATCH: " + str(fields["version"])
            )
        if fields.get("license") != "LicenseRef-MITNC-1.0":
            raise SkillHubError("SKILL.md license must be LicenseRef-MITNC-1.0")
        if "compatibility" in fields:
            compatibility = fields["compatibility"]
            if (
                not isinstance(compatibility, str)
                or not compatibility.strip()
                or "\n" in compatibility
                or "\r" in compatibility
                or len(compatibility) > COMPATIBILITY_MAX_CHARS
            ):
                raise SkillHubError("SKILL.md compatibility is invalid")
        if "summary" in fields:
            summary = fields["summary"]
            if not isinstance(summary, str) or not summary.strip() or "\n" in summary or "\r" in summary:
                raise SkillHubError("SKILL.md summary must be a non-empty single line")
        if "homepage" in fields:
            homepage = fields["homepage"]
            if not isinstance(homepage, str) or not homepage.startswith("https://"):
                raise SkillHubError("SKILL.md homepage must be an https URL")
        if "tags" in fields:
            tags = fields["tags"]
            if (
                not isinstance(tags, list)
                or not tags
                or any(
                    not isinstance(tag, str) or not tag.strip() or "\n" in tag or "\r" in tag
                    for tag in tags
                )
            ):
                raise SkillHubError("SKILL.md tags must be a non-empty list of single-line strings")
    if skill_key is not None:
        if meta is None or manifest is None or version is None:
            raise SkillHubError(
                "validate_skillhub_tree requires meta, manifest and version with skill_key"
            )
        validate_skillhub_skill_md(skill_key, skill_text, meta, version, manifest)
    return {"files": file_count, "bytes": total_bytes}


_SKILLHUB_MINIMAL_SKILL_MD = (
    "---\n"
    'name: rstar-demo\n'
    'description: "synthetic compliance fixture"\n'
    'compatibility: "Python 3.8+"\n'
    "slug: rstar-demo\n"
    "version: 1.0.0\n"
    'displayName: "Demo"\n'
    'summary: "synthetic"\n'
    "license: LicenseRef-MITNC-1.0\n"
    "homepage: https://example.invalid\n"
    'tags: ["demo"]\n'
    "---\n"
    "\n"
    "# Demo\n"
)


def _self_check_skillhub_tree():
    stage = tempfile.mkdtemp(prefix="rstar-skillhub-compliance-selftest-")

    def make_tree(files=(), skill_text=_SKILLHUB_MINIMAL_SKILL_MD):
        root = os.path.join(stage, "pkg")
        if os.path.isdir(root):
            shutil.rmtree(root)
        os.makedirs(root)
        if skill_text is not None:
            write_bytes(os.path.join(root, PACKAGE_SKILL_NAME), skill_text.encode("utf-8"))
        for rel, data in files:
            write_bytes(os.path.join(root, *rel.split("/")), data)
        return root

    def expect_reject(label, root):
        try:
            validate_skillhub_tree(root)
        except SkillHubError:
            return
        raise SkillHubError("SkillHub compliance self-test accepted invalid case: " + label)

    def expect_accept(label, root):
        try:
            validate_skillhub_tree(root)
        except SkillHubError as exc:
            raise SkillHubError(
                "SkillHub compliance self-test rejected valid case: " + label + ": " + str(exc)
            )

    try:
        expect_accept(
            "valid chinese utf-8 + base64 text package",
            make_tree(
                [
                    (
                        "references/中文说明.md",
                        ("# 中文说明\n\n合成 base64 文本：" + "QUJDRA==" * 16 + "\n").encode("utf-8"),
                    )
                ]
            ),
        )
        for bad_rel in ("../escape.txt", "references\\bad.txt", "/absolute.txt"):
            if _skillhub_relative_path_error(bad_rel) is None:
                raise SkillHubError(
                    "SkillHub compliance self-test accepted unsafe relpath: " + bad_rel
                )

        for ext in SKILLHUB_FORBIDDEN_EXTENSIONS:
            for variant in (ext, ext.upper(), ext.lower()):
                root = make_tree([("references/fixture" + variant, b"plain text\n")])
                expect_reject("forbidden extension " + variant, root)
            root = make_tree([("references/nested/deep/file" + ext.lower(), b"plain text\n")])
            expect_reject("nested forbidden extension " + ext, root)

        for name in ("_meta.json", "_META.JSON", "Thumbs.db", "thumbs.DB", ".DS_Store", ".ds_store", "._resource", "._x"):
            root = make_tree([("references/" + name, b"text\n")])
            expect_reject("junk basename " + name, root)
        root = make_tree()
        os.makedirs(os.path.join(root, "__MACOSX"))
        expect_reject("__MACOSX directory", root)
        for name in (".git", ".env", ".env.local", ".ENV.PROD", ".npmrc", ".netrc", "__pycache__", "__PYCACHE__", "stale.pyc"):
            root = make_tree([("references/" + name, b"text\n")])
            expect_reject("forbidden name " + name, root)

        root = make_tree([("references/bad-utf8.txt", b"abc\xff\xfe")])
        expect_reject("invalid utf-8", root)
        root = make_tree([("references/nul.txt", b"abc\x00def")])
        expect_reject("NUL byte", root)
        root = make_tree([("references/empty.txt", b"")])
        expect_reject("zero-byte file", root)
        expect_reject("missing SKILL.md", make_tree(skill_text=None))
        expect_reject("empty SKILL.md", make_tree(skill_text=""))
        expect_reject("whitespace-only SKILL.md", make_tree(skill_text="   \n"))
        root = make_tree([(SOURCE_SKILL_NAME, _SKILLHUB_MINIMAL_SKILL_MD.encode("utf-8"))])
        expect_reject("root SKILL.source.md residual", root)
        root = make_tree([("references/" + SOURCE_SKILL_NAME, b"text\n")])
        expect_reject("nested SKILL.source.md residual", root)
        root = make_tree([("references/" + SOURCE_SKILL_NAME.upper(), b"text\n")])
        expect_reject("uppercase SKILL.source.md residual", root)
        root = make_tree([("references/guide.md", ("See " + SOURCE_SKILL_NAME + "\n").encode("utf-8"))])
        expect_reject("reference to SKILL.source.md", root)
        for field, line, replacement in (
            ("slug", "slug: rstar-demo", "slug: Bad_Slug"),
            ("short slug", "slug: rstar-demo", "slug: a"),
            ("long slug", "slug: rstar-demo", "slug: " + "a" * 129),
            ("version", "version: 1.0.0", "version: 1.0"),
            ("displayName", 'displayName: "Demo"', 'displayName: ""'),
            ("displayName multiline", 'displayName: "Demo"', 'displayName: "Demo\\nBad"'),
            ("description", 'description: "synthetic compliance fixture"', "description:"),
            (
                "description too long",
                'description: "synthetic compliance fixture"',
                "description: " + "x" * (DESCRIPTION_MAX_CHARS + 1),
            ),
            ("name", "name: rstar-demo", 'name: ""'),
            ("name invalid", "name: rstar-demo", "name: Rstar_Demo"),
        ):
            root = make_tree(skill_text=_SKILLHUB_MINIMAL_SKILL_MD.replace(line, replacement))
            expect_reject("bad frontmatter " + field, root)

        filler = [("f%03d.txt" % i, b"x\n") for i in range(199)]
        expect_accept("exactly 200 files", make_tree(filler))
        filler.append(("f199.txt", b"x\n"))
        expect_reject("201 files", make_tree(filler))

        skill_bytes = _SKILLHUB_MINIMAL_SKILL_MD.encode("utf-8")
        exact_bytes = b"a" * (SKILLHUB_MAX_BYTES - len(skill_bytes))
        expect_accept("exactly 10 MiB", make_tree([("blob.txt", exact_bytes)]))
        expect_reject("over 10 MiB", make_tree([("blob.txt", exact_bytes + b"a")]))

        link_root = make_tree()
        link_path = os.path.join(link_root, "references", "linked.txt")
        os.makedirs(os.path.dirname(link_path))
        try:
            os.symlink(os.path.join(link_root, PACKAGE_SKILL_NAME), link_path)
        except (OSError, NotImplementedError):
            pass
        else:
            expect_reject("symlink", link_root)
        reparse_root = make_tree([("reparse-probe", b"text\n")])
        real_lstat = os.lstat
        had_reparse_attr = hasattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT")

        class ReparseStat(object):
            def __init__(self, inner):
                self.st_mode = inner.st_mode
                self.st_file_attributes = getattr(inner, "st_file_attributes", 0) | 0x400

        def fake_lstat(path, *args, **kwargs):
            inner = real_lstat(path, *args, **kwargs)
            if os.path.basename(os.path.normpath(path)) == "reparse-probe":
                return ReparseStat(inner)
            return inner

        if not had_reparse_attr:
            stat.FILE_ATTRIBUTE_REPARSE_POINT = 0x400
        os.lstat = fake_lstat
        try:
            expect_reject("reparse point via lstat attributes", reparse_root)
        finally:
            os.lstat = real_lstat
            if not had_reparse_attr and hasattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT"):
                del stat.FILE_ATTRIBUTE_REPARSE_POINT
        return True
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def copy_tree_files(src_dir, dst_dir, transform=None, skip_names=(), error_cls=SkillHubError):
    # Recursively copy regular files in name order. Symlinks, junctions and
    # other reparse points or special files are rejected so a package can never
    # pull in host-only content silently. Junction detection cannot rely on
    # os.path.isjunction because that API only exists on Python 3.12+; lstat
    # file attributes are available on Windows for Python 3.8+.
    if not os.path.isdir(src_dir):
        raise error_cls("required source directory is missing")
    copied = 0
    def walk(src, dst, rel_prefix):
        nonlocal copied
        for name in sorted(os.listdir(src)):
            src_path = os.path.join(src, name)
            rel = rel_prefix + name
            try:
                entry_stat = os.lstat(src_path)
            except OSError:
                raise error_cls("cannot inspect skill package entry: " + rel)
            if _is_link_or_reparse(src_path, entry_stat):
                raise error_cls("symlink/junction not allowed in skill package: " + rel)
            if stat.S_ISDIR(entry_stat.st_mode):
                if name == "__pycache__" or name in skip_names:
                    continue
                walk(src_path, os.path.join(dst, name), rel + "/")
                continue
            if not stat.S_ISREG(entry_stat.st_mode):
                raise error_cls("unsupported file type in skill package: " + rel)
            if name.endswith(".pyc"):
                continue
            try:
                data = read_bytes(src_path, rel)
            except SkillHubError as exc:
                raise error_cls(str(exc))
            if transform is not None and name.endswith(".md"):
                try:
                    text = data.decode("utf-8")
                except UnicodeDecodeError:
                    raise error_cls("markdown file is not valid UTF-8: " + rel)
                data = transform(text, rel).encode("utf-8")
            write_bytes(os.path.join(dst, name), data)
            copied += 1

    walk(src_dir, dst_dir, "")
    return copied


def list_package_files(root):
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for filename in sorted(filenames):
            full = os.path.join(dirpath, filename)
            files.append(os.path.relpath(full, root).replace(os.sep, "/"))
    return sorted(files)


def write_deterministic_zip(root, top_name, zip_path):
    entries = list_package_files(root)
    parent = os.path.dirname(zip_path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for rel in entries:
            data = read_bytes(os.path.join(root, *rel.split("/")), rel)
            info = zipfile.ZipInfo(top_name + "/" + rel, date_time=ZIP_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    return hashlib.sha256(read_bytes(zip_path, "zip output")).hexdigest()


def recompute_sha256sums(root):
    lines = []
    for rel in list_package_files(root):
        if rel == "SHA256SUMS":
            continue
        data = read_bytes(os.path.join(root, *rel.split("/")), rel)
        lines.append(hashlib.sha256(data).hexdigest() + "  " + rel)
    write_bytes(
        os.path.join(root, "SHA256SUMS"), ("\n".join(lines) + "\n").encode("utf-8")
    )
    return len(lines)


def verify_sha256sums(root):
    entries = {}
    text = read_text(os.path.join(root, "SHA256SUMS"), "SHA256SUMS")
    for line in text.splitlines():
        if line == "":
            continue
        match = re.match(r"^([0-9a-f]{64})  (.+)$", line)
        if not match:
            raise SkillHubError("malformed SHA256SUMS line")
        digest, rel = match.group(1), match.group(2)
        if rel in entries:
            raise SkillHubError("duplicate SHA256SUMS entry: " + rel)
        if rel.startswith("/") or "\\" in rel or ".." in rel.split("/"):
            raise SkillHubError("unsafe SHA256SUMS path: " + rel)
        entries[rel] = digest
    actual = set(list_package_files(root)) - {"SHA256SUMS"}
    if set(entries) != actual:
        raise SkillHubError("SHA256SUMS file set mismatch")
    for rel, digest in entries.items():
        data = read_bytes(os.path.join(root, *rel.split("/")), rel)
        if hashlib.sha256(data).hexdigest() != digest:
            raise SkillHubError("SHA256SUMS digest mismatch for " + rel)
    return len(entries)


def _inline_link_targets(text):
    targets = []
    index = 0
    length = len(text)
    while True:
        pos = text.find("](", index)
        if pos < 0:
            break
        cursor = pos + 2
        while cursor < length and text[cursor] in " \t":
            cursor += 1
        if cursor < length and text[cursor] == "<":
            end = text.find(">", cursor + 1)
            if end >= 0:
                targets.append(text[cursor + 1 : end])
                index = end + 1
                continue
            index = cursor + 1
            continue
        start = cursor
        depth = 0
        while cursor < length:
            ch = text[cursor]
            if ch == "\\" and cursor + 1 < length:
                cursor += 2
                continue
            if ch == "(":
                depth += 1
            elif ch == ")":
                if depth == 0:
                    break
                depth -= 1
            elif ch in " \t\n\r" and depth == 0:
                break
            cursor += 1
        if cursor > start:
            targets.append(text[start:cursor])
        index = max(cursor + 1, pos + 2)
    return targets


def markdown_link_targets(text):
    # Controlled docs are checked for inline links (including <path with spaces>)
    # and reference definitions. Raw HTML href, bare autolinks and shortcut
    # reference uses are outside this validator; external URL schemes are
    # skipped only when resolving, never treated as package-local files.
    targets = _inline_link_targets(text)
    for line in text.splitlines():
        match = REFERENCE_DEF_RE.match(line)
        if match:
            targets.append(match.group(2) or match.group(3))
    return targets


# Verbatim docs/import spec copies whose relative links intentionally point to
# repository docs that are not shipped inside the skill package. Their links are
# still checked at the docs/import source path by check-import-skill.sh.
VERBATIM_REPO_LINK_DOCS = (
    "references/rstar-account-init-v1.md",
    "v2/rule-pack-v2.md",
)


def verify_markdown_links(root):
    root_abs = os.path.abspath(root)
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for filename in sorted(filenames):
            if not filename.endswith(".md"):
                continue
            path = os.path.join(dirpath, filename)
            text = read_text(path, "markdown file")
            rel_doc = os.path.relpath(path, root).replace(os.sep, "/")
            if rel_doc in VERBATIM_REPO_LINK_DOCS:
                continue
            for target in markdown_link_targets(text):
                if target.startswith(("#", "http://", "https://", "mailto:", "tel:", "data:")):
                    continue
                if target.startswith("/"):
                    raise SkillHubError("absolute markdown link in " + rel_doc)
                target_path = target.split("#", 1)[0]
                if not target_path:
                    continue
                decoded = urllib.parse.unquote(target_path)
                resolved = os.path.abspath(
                    os.path.join(os.path.dirname(path), decoded)
                )
                if not (
                    resolved == root_abs or resolved.startswith(root_abs + os.sep)
                ):
                    raise SkillHubError(
                        "markdown link escapes package in " + rel_doc + ": " + target
                    )
                if not os.path.exists(resolved):
                    raise SkillHubError(
                        "broken markdown link in " + rel_doc + ": " + target
                    )


def _self_check_markdown_links():
    stage = tempfile.mkdtemp(prefix="rstar-mdlinks-")
    try:
        with open(os.path.join(stage, "a b.md"), "w", encoding="utf-8", newline="\n") as handle:
            handle.write("# nested\n")
        good = "\n".join(
            [
                "[inline](<a b.md>)",
                "[encoded](a%20b.md)",
                "[ref text][ref]",
                "",
                "[ref]: a%20b.md",
            ]
        )
        with open(os.path.join(stage, "good.md"), "w", encoding="utf-8", newline="\n") as handle:
            handle.write(good)
        verify_markdown_links(stage)
        bad_cases = [
            ("reference", "[x][ref]\n\n[ref]: missing.md\n"),
            ("encoded", "[x](missing%20file.md)\n"),
            ("angle", "[x](<missing file.md>)\n"),
        ]
        for label, text in bad_cases:
            path = os.path.join(stage, "bad-" + label + ".md")
            with open(path, "w", encoding="utf-8", newline="\n") as handle:
                handle.write(text)
            try:
                verify_markdown_links(stage)
            except SkillHubError:
                os.remove(path)
                continue
            raise SkillHubError(
                "markdown link validator accepted broken " + label + " link"
            )
        return True
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def run_self_test(root):
    script = os.path.join(root, "scripts", "self_test.py")
    if not os.path.isfile(script):
        raise SkillHubError("packaged skill has no scripts/self_test.py")
    result = subprocess.run(
        [sys.executable, script, "--root", root],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        encoding="utf-8",
        errors="replace",
    )
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if result.returncode != 0:
        tail = "\n".join(lines[-5:])
        raise SkillHubError("packaged self_test failed: " + tail)
    return lines[-1] if lines else "PASS"


def load_packager(skill_key):
    module_name = SKILLS[skill_key]["packager"]
    path = os.path.join(SCRIPT_DIR, module_name + ".py")
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise SkillHubError("cannot load packager: " + module_name)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def build_skillhub(skill_key, out_dir=None, zip_path=None, meta_path=None):
    if skill_key not in SKILLS:
        raise SkillHubError("unknown skill key: " + str(skill_key))
    distribution = load_distribution(meta_path)
    manifest = load_capabilities()
    version = read_version_exact(skill_key)
    meta = validate_metadata(
        skill_key,
        metadata_for(distribution, skill_key),
        version,
    )
    packager = load_packager(skill_key)
    stage = tempfile.mkdtemp(prefix="rstar-skillhub-")
    try:
        root, _digest, _file_count = packager.build_package(stage)

        skill_md_path = os.path.join(root, "SKILL.md")
        skill_md = read_text(skill_md_path, "SKILL.md")
        validate_source_skill_md(skill_key, skill_md, manifest, meta, version)
        injected = inject_skillhub_frontmatter(skill_md, meta, version, skill_key)
        validate_skillhub_skill_md(skill_key, injected, meta, version, manifest)
        write_bytes(skill_md_path, injected.encode("utf-8"))

        repo_license = read_bytes(LICENSE_SRC, "LICENSE")
        if read_bytes(os.path.join(root, "LICENSE"), "LICENSE") != repo_license:
            raise SkillHubError("LICENSE copy differs from repository LICENSE")
        quick_source = adapt_quickstart(
            read_text(QUICKSTART_SRC, "quick-start.md"), skill_key
        )
        if (
            read_text(os.path.join(root, "QUICKSTART.md"), "QUICKSTART.md")
            != quick_source
        ):
            raise SkillHubError(
                "QUICKSTART.md differs from adapted docs/skills/quick-start.md"
            )
        if not os.path.isfile(os.path.join(root, "README.md")):
            raise SkillHubError("README.md missing from release package")

        sources_path = os.path.join(root, "references", "SOURCES.md")
        sources_text = read_text(sources_path, "references/SOURCES.md")
        sources_text = (
            sources_text.rstrip("\n")
            + "\n\n## SkillHub 变体\n\n"
            + "本目录由 `scripts/package_skillhub.py` 在发布包副本上生成：仅在此副本的 `SKILL.md` frontmatter 注入 "
            + "`slug`/`version`/`displayName`/`summary`/`license`/`homepage`/`tags`（仓库源说明文件不含平台字段），"
            + "并按最终内容重算 `SHA256SUMS`。\n"
        )
        write_bytes(sources_path, sources_text.encode("utf-8"))

        recompute_sha256sums(root)
        verify_sha256sums(root)
        verify_markdown_links(root)
        self_test_line = run_self_test(root)
        compliance = validate_skillhub_tree(
            root, skill_key=skill_key, meta=meta, manifest=manifest, version=version
        )

        explicit_out = out_dir is not None
        if out_dir is None:
            out_dir = os.path.join(REPO_ROOT, "dist", "skillhub", meta["slug"])
        out_dir = os.path.abspath(out_dir)
        if out_dir in (os.path.abspath(REPO_ROOT), os.path.abspath(os.getcwd())):
            raise SkillHubError("refusing to replace repository root or cwd")
        if zip_path is None:
            if explicit_out:
                zip_path = out_dir + ".zip"
            else:
                zip_path = os.path.join(
                    REPO_ROOT,
                    "dist",
                    "skillhub",
                    meta["slug"] + "-skillhub-" + meta["version"] + ".zip",
                )
        zip_path = os.path.abspath(zip_path)
        if zip_path == out_dir or zip_path.startswith(out_dir + os.sep):
            raise SkillHubError("zip output must be outside the SkillHub directory")
        if zip_path in (os.path.abspath(REPO_ROOT), os.path.abspath(os.getcwd())):
            raise SkillHubError("refusing to overwrite repository root or cwd as zip")
        if os.path.exists(out_dir):
            if os.path.isdir(out_dir):
                shutil.rmtree(out_dir)
            else:
                os.remove(out_dir)
        parent = os.path.dirname(out_dir)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        shutil.copytree(root, out_dir)
        zip_sha256 = write_deterministic_zip(root, meta["slug"], zip_path)
        return {
            "skill": skill_key,
            "slug": meta["slug"],
            "version": meta["version"],
            "out": out_dir,
            "zip": zip_path,
            "zip_sha256": zip_sha256,
            "files": len(list_package_files(out_dir)),
            "tree_files": compliance["files"],
            "tree_bytes": compliance["bytes"],
            "self_test": self_test_line,
        }
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def _replace_frontmatter_field(text, key, new_line):
    lines, body = split_frontmatter(text)
    out = []
    found = False
    for line in lines:
        if ":" in line and line.split(":", 1)[0].strip() == key:
            found = True
            if new_line is not None:
                out.append(new_line)
        else:
            out.append(line)
    if new_line is not None and not found:
        out.append(new_line)
    return "---\n" + "\n".join(out) + "\n---\n" + body


def _self_check_capabilities(manifest):
    def expect_reject(label, mutate):
        bad = copy.deepcopy(manifest)
        mutate(bad)
        try:
            validate_capabilities(bad)
        except SkillHubError:
            return
        raise SkillHubError("capability manifest self-test accepted invalid case: " + label)

    for source in CANONICAL_THIRD_PARTY_SOURCES:
        def drop_source(m, source=source):
            row = m["skills"]["ledger-converter"]
            row["third_party_sources"] = [s for s in row["third_party_sources"] if s != source]
        expect_reject("missing third-party source " + source, drop_source)

    def drop_path(m, pid):
        row = m["skills"]["ledger-converter"]
        row["paths"] = [p for p in row["paths"] if p["id"] != pid]

    expect_reject("missing fixed_adapter path", lambda m: drop_path(m, "fixed_adapter"))
    expect_reject("missing third_party_mapping path", lambda m: drop_path(m, "third_party_mapping"))

    def drop_require(m, req):
        for path in m["skills"]["ledger-converter"]["paths"]:
            if path["id"] == "third_party_mapping":
                path["requires"] = [r for r in path["requires"] if r != req]

    for req in ("header_explanation", "mapping_draft", "user_confirmation", "script_replay"):
        expect_reject("third_party_mapping missing require " + req, lambda m, req=req: drop_require(m, req))

    def drop_fixed_adapter(m, adapter_id):
        row = m["skills"]["ledger-converter"]
        row["fixed_adapters"] = [a for a in row["fixed_adapters"] if a["id"] != adapter_id]

    expect_reject(
        "missing legacy-rstar-csv fixed adapter",
        lambda m: drop_fixed_adapter(m, "legacy-rstar-csv"),
    )
    expect_reject(
        "missing legacy-rstar-6sheet-xlsx fixed adapter",
        lambda m: drop_fixed_adapter(m, "legacy-rstar-6sheet-xlsx"),
    )
    expect_reject(
        "app direct third-party import",
        lambda m: m["skills"]["ledger-converter"]["boundaries"].__setitem__(
            "app_direct_third_party_import", True
        ),
    )
    expect_reject(
        "model writes final ledger",
        lambda m: m["skills"]["ledger-converter"]["boundaries"].__setitem__(
            "model_writes_final_ledger", True
        ),
    )
    expect_reject(
        "strict context bypass",
        lambda m: m["skills"]["ledger-converter"]["boundaries"].__setitem__(
            "requires_strict_context", False
        ),
    )
    expect_reject(
        "rule-author real bills allowed",
        lambda m: m["skills"]["rule-author"]["boundaries"].__setitem__(
            "real_bills_allowed", True
        ),
    )
    expect_reject(
        "rule-author network access",
        lambda m: m["skills"]["rule-author"]["boundaries"].__setitem__(
            "network_access", True
        ),
    )
    expect_reject(
        "empty compatibility",
        lambda m: m["skills"]["rule-author"].__setitem__("compatibility", ""),
    )
    expect_reject("unknown manifest key", lambda m: m.__setitem__("extra", 1))

    desc = render_description("ledger-converter", manifest)
    for source in CANONICAL_THIRD_PARTY_SOURCES:
        if source not in desc:
            raise SkillHubError("capability manifest description missing third-party source: " + source)
    for token in (
        "固定适配器",
        "旧 Rstar CSV",
        "旧 6 表 XLSX",
        "mapping 草案",
        "用户确认",
        "脚本重放",
        "App 不做第三方直导",
    ):
        if token not in desc:
            raise SkillHubError("capability manifest description missing required path/limit: " + token)
    rule_desc = render_description("rule-author", manifest)
    if "adb" not in rule_desc:
        raise SkillHubError("capability manifest rule-author description missing adb compatibility")


def _self_check_metadata(skill_key, text, manifest, meta, version):
    def expect_reject(label, bad_text):
        try:
            validate_source_skill_md(skill_key, bad_text, manifest, meta, version)
        except SkillHubError:
            return
        raise SkillHubError("metadata self-test accepted invalid case: " + label + " (" + skill_key + ")")

    desc = render_description(skill_key, manifest)
    bad_desc = desc + " App 可直接导入第三方账单。"
    expect_reject(
        "description mismatch",
        _replace_frontmatter_field(
            text, "description", "description: " + json.dumps(bad_desc, ensure_ascii=False)
        ),
    )
    expect_reject(
        "unknown frontmatter field",
        _replace_frontmatter_field(text, "extra", "extra: value"),
    )
    expect_reject(
        "source platform field",
        _replace_frontmatter_field(text, "slug", "slug: " + meta["slug"]),
    )
    expect_reject(
        "source license field",
        _replace_frontmatter_field(text, "license", "license: LicenseRef-MITNC-1.0"),
    )
    expect_reject(
        "missing compatibility",
        _replace_frontmatter_field(text, "compatibility", None),
    )
    expect_reject(
        "empty compatibility",
        _replace_frontmatter_field(text, "compatibility", 'compatibility: ""'),
    )
    expect_reject("hardcoded semver", text + "\n版本 9.9.9\n")
    support_list = render_capability_list(skill_key, manifest)
    if support_list not in text:
        raise SkillHubError("self-test precondition: capability list missing from " + skill_key)
    mutated_support = text.replace(
        support_list, support_list.replace("限制：", "限制（篡改）：", 1)
    )
    expect_reject("capability list mismatch", mutated_support)
    expect_reject("line budget", text + ("\n" * (SKILL_MD_MAX_LINES + 1)))
    expect_reject("byte budget", text + "x" * (SKILL_MD_MAX_BYTES + 1))

    injected = inject_skillhub_frontmatter(text, meta, version, skill_key)
    validate_skillhub_skill_md(skill_key, injected, meta, version, manifest)

    def expect_hub_reject(label, bad_text):
        try:
            validate_skillhub_skill_md(skill_key, bad_text, meta, version, manifest)
        except SkillHubError:
            return
        raise SkillHubError("SkillHub metadata self-test accepted invalid case: " + label + " (" + skill_key + ")")

    expect_hub_reject(
        "missing injected slug",
        _replace_frontmatter_field(injected, "slug", None),
    )
    expect_hub_reject(
        "unknown frontmatter field",
        _replace_frontmatter_field(injected, "extra", "extra: value"),
    )
    expect_hub_reject(
        "compatibility mismatch",
        _replace_frontmatter_field(injected, "compatibility", 'compatibility: "wrong"'),
    )
    expect_hub_reject(
        "SkillHub line budget",
        injected + ("\n" * (SKILL_MD_MAX_LINES + 1)),
    )


def run_check(meta_path=None):
    distribution = load_distribution(meta_path)
    manifest = load_capabilities()
    _self_check_capabilities(manifest)
    _self_check_markdown_links()
    _self_check_link_rewrites()
    _self_check_skillhub_tree()
    skills = distribution.get("skills")
    if set(skills.keys()) != set(SKILLS.keys()):
        raise SkillHubError(
            "skill-distribution.json must define exactly: "
            + ", ".join(sorted(SKILLS))
        )
    quick_source = read_text(QUICKSTART_SRC, "docs/skills/quick-start.md")
    lines = []
    work_dir = tempfile.mkdtemp(prefix="rstar-skillhub-check-")
    try:
        for skill_key in ("rule-author", "ledger-converter"):
            version = read_version_exact(skill_key)
            meta = validate_metadata(
                skill_key, metadata_for(distribution, skill_key), version
            )
            skill_md = read_text(
                os.path.join(
                    REPO_ROOT, SKILLS[skill_key]["skill_dir"], SOURCE_SKILL_NAME
                ),
                SOURCE_SKILL_NAME,
            )
            validate_source_skill_md(skill_key, skill_md, manifest, meta, version)
            _self_check_metadata(skill_key, skill_md, manifest, meta, version)
            size, line_count = assert_skill_md_budget(skill_md)
            row = manifest["skills"][skill_key]
            extra = ""
            if skill_key == "ledger-converter":
                extra = " fixed_adapters=%d third_party=%d" % (
                    len(row["fixed_adapters"]),
                    len(row["third_party_sources"]),
                )
            lines.append(
                "%s %s (%s) SKILL.md %d bytes/%d lines%s"
                % (skill_key, version, meta["file"], size, line_count, extra)
            )
            adapt_quickstart(quick_source, skill_key)
            variant_out = os.path.join(work_dir, meta["slug"])
            variant_zip = os.path.join(work_dir, meta["slug"] + "-skillhub.zip")
            built = build_skillhub(
                skill_key, out_dir=variant_out, zip_path=variant_zip, meta_path=meta_path
            )
            lines.append(
                "skillhub %s: %d files, %d bytes, compliance ok, self_test ok"
                % (skill_key, built["tree_files"], built["tree_bytes"])
            )
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
    if not os.path.isfile(LICENSE_SRC):
        raise SkillHubError("LICENSE is missing")
    lines.append("markdown links: inline/angle/reference/percent-encoded ok")
    lines.append("capability manifest: 8 third-party sources and 2 paths verified")
    lines.append("skillhub compliance: 42 extensions + keystore, limits and negatives ok")
    return lines


def parse_args(argv):
    options = {"skill": None, "out": None, "zip": None, "meta": None}
    check = False
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--check":
            check = True
            index += 1
        elif arg in ("--skill", "--out", "--zip", "--meta"):
            if index + 1 >= len(argv):
                return None, "missing value for " + arg
            name = arg[2:]
            if options[name] is not None:
                return None, "duplicate option " + arg
            options[name] = argv[index + 1]
            index += 2
        else:
            return None, "unknown argument " + arg
    if check:
        if (
            options["skill"] is not None
            or options["out"] is not None
            or options["zip"] is not None
        ):
            return None, "--check cannot be combined with --skill, --out or --zip"
        return {"check": True, "meta": options["meta"]}, None
    if options["skill"] is None:
        return None, "--skill is required"
    if options["skill"] not in SKILLS:
        return None, "--skill must be rule-author or ledger-converter"
    return {
        "check": False,
        "skill": options["skill"],
        "out": options["out"],
        "zip": options["zip"],
        "meta": options["meta"],
    }, None


def main(argv):
    args, usage_error = parse_args(argv)
    if usage_error is not None:
        sys.stderr.write("error: " + usage_error + "\n")
        sys.stderr.write(USAGE + "\n")
        return 2
    try:
        if args["check"]:
            for line in run_check(args["meta"]):
                sys.stdout.write("skill metadata: " + line + "\n")
            sys.stdout.write("check: ok\n")
            return 0
        result = build_skillhub(args["skill"], args["out"], args["zip"], args["meta"])
    except SkillHubError as exc:
        sys.stderr.write("error: " + str(exc) + "\n")
        return 1
    except OSError:
        sys.stderr.write("error: cannot write SkillHub package\n")
        return 2
    def display_path(path):
        try:
            return os.path.relpath(path, REPO_ROOT).replace(os.sep, "/")
        except ValueError:
            return path

    rel_out = display_path(result["out"])
    rel_zip = display_path(result["zip"])
    sys.stdout.write("slug: " + result["slug"] + "\n")
    sys.stdout.write("version: " + result["version"] + "\n")
    sys.stdout.write("files: %d\n" % result["files"])
    sys.stdout.write("self_test: " + result["self_test"] + "\n")
    sys.stdout.write("out: " + rel_out + "\n")
    sys.stdout.write("zip: " + rel_zip + "\n")
    sys.stdout.write("zip sha256: " + result["zip_sha256"] + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
