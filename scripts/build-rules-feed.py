#!/usr/bin/env python3
"""Deterministically build rules-feed/v1 from rules-source/official-v1.json.

Standard library only. The source file is the single rule source; generated files
must not be edited by hand.

Usage:
  python scripts/build-rules-feed.py [--out DIR] [--source FILE] [--previous FILE]
"""

import hashlib
import json
import os
import sys

sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKILL_SCRIPTS = os.path.join(ROOT, "skills", "rstar-rule-author", "scripts")
sys.path.insert(0, SKILL_SCRIPTS)

from rule_common import MAX_JSON_BYTES, RuleError, parse_raw  # noqa: E402
from rule_validate import compile_pack, lint_warnings  # noqa: E402

DEFAULT_SOURCE = os.path.join(ROOT, "rules-source", "official-v1.json")
DEFAULT_OUT = os.path.join(ROOT, "rules-feed", "v1")

OFFICIAL_FEED_URLS = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
]
OFFICIAL_URL = OFFICIAL_FEED_URLS[2]
RULES_FEED_USER_AGENT = "Rstar-Android (SSRYLJRSS/rstar-jizhang)"

# Stable release notes: every version built into rules-feed/v1 must have an entry.
RELEASE_NOTES = {
    1: {
        "date": "2026-12-25",
        "lines": [
            "首版官方规则包 `rstar.official`（schema 1，minEngine 1）。",
            "经真实内置 `rstar-autoparse` oracle 逐字段核验：`v1Covered=0`（无全字段等价项）；本包保留的 12 条规则（alipay / mybank 的 a11y 支付成功标准版式）仅作**部分覆盖**与 feed 通道验证（v1 规范禁止空 `apps`），不得作为 77-C0 等价依据。",
            "第三类未等价清单共 case=38 / App=10 / unique scene=29 / unique scene+mode=37（其中零覆盖 case=36 / unique scene=28 / unique scene+mode=35，标准版式部分覆盖 partial=2），等待 owner 确认 A1/A2/A3（不宣称已删除内置规则）。",
            "四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。",
        ],
    },
}

README_TEMPLATE = """# Rstar 官方规则 Feed v1

本目录由 `scripts/build-rules-feed.py` 从 `rules-source/official-v1.json` 确定性生成；**禁止手改**。

## 文件

- `official.json`：官方规则包（`id: rstar.official`，schema 1 / minEngine 1），严格 JSON，≤ 1 MiB。
- `official.sha256`：`<sha256>  official.json` 人工/CI 校验和（**不是签名**）。
- `official.check.json`：仅含 `id` 与 `version` 的检查摘要（≤ 64 KiB）。
- `CHANGELOG.md` / `README.md`：发布说明与本文件。
- `release-assets.sha256`：上述 5 个 Release 资产（同名逐字节一致）的本地校验清单。

## 拉取链（固定顺序）

1. {url1}
2. {url2}
3. {url3}
4. {url4}

App 每次按顺序逐一尝试全部地址（首条成功不提前停止，以发现缓存旧版本/同版本分叉），逐条做严格 v1 校验与 SHA-256 校验，取最高合法版本；同版本不同 SHA-256 判 `official_mirror_inconsistent`；全部合法候选都低于本地版本时按成功 `up_to_date` 处理并保留 last-good，不降级。失败保留本地 last-good 并按退避重试；镜像可能缓存约 12h，不承诺即时生效。

## 请求与隐私

- 仅 `GET` HTTPS；应用显式请求头仅 `User-Agent: {ua}` 与 `Accept: application/json`（不带 App 版本、设备/安装 ID、账户、Cookie、Authorization、Referer 或条件请求头）。
- 第三方 CDN/代理可见 IP 地址、请求时间与该固定 UA；规则检查不会读取账单、账户或截图，也不会把这些内容发送给上述服务。
- 自动检查约每 24 小时一次（前台启动/恢复触发 + 手动检查）；用户可关闭自动更新、关闭联网总开关或撤回规则联网同意。
- `official.sha256` 仅校验和不是签名；目标为发布版不保留整版内置规则作为兜底（当前 77-C 待 owner 确认后执行；排除清单与第三类去向以审计结果/owner 确认为准）。
- 同一批 5 个文件同时发布到默认分支 `rules-feed/v1/**` 与 `rules-feed-v1` Release 资产，内容逐字节一致。
"""


def normalized_source(source_path):
    """Load source as plain Python values preserving key order for deterministic output."""
    with open(source_path, "rb") as handle:
        raw = handle.read()
    pack = None
    try:
        value = parse_raw(raw, MAX_JSON_BYTES)
        pack = compile_pack(value)
    except RuleError as exc:
        raise SystemExit("official source invalid: %s (%s)" % (exc.code, exc.field))
    warnings = lint_warnings(pack)
    if warnings:
        raise SystemExit("official source lint warnings: %s" % json.dumps(warnings, ensure_ascii=False))
    try:
        text = raw.decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise SystemExit("official source invalid_utf8")
    if text.startswith("\ufeff"):
        text = text[1:]
    obj = json.loads(text)
    return obj, pack


def validate_source(obj, pack):
    if pack["id"] != "rstar.official":
        raise SystemExit("official source id must be rstar.official")
    if pack["schema"] != 1:
        raise SystemExit("official source schema must be 1")
    if pack["min_engine"] > 1:
        raise SystemExit("official source minEngine must be 0 or 1")
    version = pack["version"]
    if not isinstance(version, int) or version <= 0:
        raise SystemExit("official source version must be a positive integer")
    if obj.get("checkUpdateUrl") != "official.check.json":
        raise SystemExit("official source checkUpdateUrl must be official.check.json")
    if "v1export" in obj.get("id", "").lower() or "v1export" in obj.get("name", "").lower():
        raise SystemExit("official source must not be a v1export sample")
    if version not in RELEASE_NOTES:
        raise SystemExit("CHANGELOG.md missing entry for version %d" % version)
    return version


def build_changelog(version):
    lines = ["# Official Rules Feed Changelog", ""]
    for ver in sorted(RELEASE_NOTES, reverse=True):
        if ver > version:
            continue
        entry = RELEASE_NOTES[ver]
        lines.append("## %d — %s" % (ver, entry["date"]))
        for item in entry["lines"]:
            lines.append("- %s" % item)
        lines.append("")
    return "\n".join(lines).rstrip("\n") + "\n"


def render_files(obj, version):
    official_bytes = (
        json.dumps(obj, ensure_ascii=False, indent=2, separators=(",", ": ")) + "\n"
    ).encode("utf-8")
    sha = hashlib.sha256(official_bytes).hexdigest()
    official_sha = ("%s  official.json\n" % sha).encode("utf-8")
    check_obj = {"id": obj["id"], "version": version}
    check_bytes = (
        json.dumps(check_obj, ensure_ascii=False, separators=(",", ":")) + "\n"
    ).encode("utf-8")
    changelog_bytes = build_changelog(version).encode("utf-8")
    readme = README_TEMPLATE.format(
        url1=OFFICIAL_FEED_URLS[0],
        url2=OFFICIAL_FEED_URLS[1],
        url3=OFFICIAL_FEED_URLS[2],
        url4=OFFICIAL_FEED_URLS[3],
        ua=RULES_FEED_USER_AGENT,
    )
    readme_bytes = readme.encode("utf-8")
    files = {
        "official.json": official_bytes,
        "official.sha256": official_sha,
        "official.check.json": check_bytes,
        "CHANGELOG.md": changelog_bytes,
        "README.md": readme_bytes,
    }
    manifest_lines = []
    for name in ("official.json", "official.sha256", "official.check.json", "CHANGELOG.md", "README.md"):
        manifest_lines.append("%s  %s" % (hashlib.sha256(files[name]).hexdigest(), name))
    files["release-assets.sha256"] = ("\n".join(manifest_lines) + "\n").encode("utf-8")
    return files


def check_previous(version, official_bytes, previous_path):
    if not previous_path or not os.path.exists(previous_path):
        return
    with open(previous_path, "rb") as handle:
        prev_raw = handle.read()
    try:
        prev_obj = json.loads(prev_raw.decode("utf-8"))
    except Exception:
        raise SystemExit("previous official.json is not valid JSON: %s" % previous_path)
    prev_version = prev_obj.get("version")
    if not isinstance(prev_version, int):
        raise SystemExit("previous official.json missing integer version")
    if version < prev_version:
        raise SystemExit("version_regressed: source %d < previous %d" % (version, prev_version))
    if version == prev_version and official_bytes != prev_raw:
        raise SystemExit("version_not_advanced: source version %d content differs from previous" % version)


def main(argv):
    out_dir = DEFAULT_OUT
    source_path = DEFAULT_SOURCE
    previous_path = None
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--out", "--source", "--previous"):
            if i + 1 >= len(argv):
                sys.stderr.write("missing value for %s\n" % arg)
                return 2
            value = argv[i + 1]
            if arg == "--out":
                out_dir = value
            elif arg == "--source":
                source_path = value
            else:
                previous_path = value
            i += 2
        else:
            sys.stderr.write("unknown argument: %s\n" % arg)
            return 2
    obj, pack = normalized_source(source_path)
    version = validate_source(obj, pack)
    files = render_files(obj, version)
    if previous_path is None:
        candidate = os.path.join(out_dir, "official.json")
        if os.path.exists(candidate):
            previous_path = candidate
    check_previous(version, files["official.json"], previous_path)
    os.makedirs(out_dir, exist_ok=True)
    for name, data in files.items():
        with open(os.path.join(out_dir, name), "wb") as handle:
            handle.write(data)
    sys.stdout.write("built rules-feed v%s in %s\n" % (version, out_dir))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
