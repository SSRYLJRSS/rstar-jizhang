#!/usr/bin/env python3
"""Deterministically build rules-feed/v1 and rules-feed/v2 from rules-source/.

Standard library only. The source files are the single rule sources; generated
files must not be edited by hand.

Usage:
  python scripts/build-rules-feed.py [--feed v1|v2] [--out DIR] [--source FILE] [--previous FILE]
  python scripts/build-rules-feed.py --check
"""

import hashlib
import json
import os
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS_DIR = os.path.join(ROOT, "scripts")
SKILL_SCRIPTS = os.path.join(ROOT, "skills", "rstar-rule-author", "scripts")
for path in (SCRIPTS_DIR, SKILL_SCRIPTS):
    if path not in sys.path:
        sys.path.insert(0, path)

from rule_common import (  # noqa: E402
    MAX_JSON_BYTES as V2_MAX_JSON_BYTES,
    RuleError as V2RuleError,
    parse_raw as parse_v2_raw,
)
from rule_validate import compile_v2_pack  # noqa: E402
from rule_v1_legacy import (  # noqa: E402
    MAX_JSON_BYTES,
    RuleError,
    compile_pack,
    lint_warnings,
    parse_raw,
)

DEFAULT_SOURCE = os.path.join(ROOT, "rules-source", "official-v1.json")
DEFAULT_OUT = os.path.join(ROOT, "rules-feed", "v1")
DEFAULT_SOURCE_V2 = os.path.join(ROOT, "rules-source", "official-v2.json")
DEFAULT_OUT_V2 = os.path.join(ROOT, "rules-feed", "v2")
MAX_RULES_PER_PACK = 200
TARGET_V2_BYTES = 300 * 1024

OFFICIAL_FEED_URLS = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v1/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v1/official.json",
]
OFFICIAL_FEED_URLS_V2 = [
    "https://cdn.jsdelivr.net/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://cdn.jsdmirror.com/gh/SSRYLJRSS/rstar-jizhang@main/rules-feed/v2/official.json",
    "https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
    "https://gh-proxy.com/https://raw.githubusercontent.com/SSRYLJRSS/rstar-jizhang/main/rules-feed/v2/official.json",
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

# Stable release notes: every version built into rules-feed/v2 must have an entry.
RELEASE_NOTES_V2 = {
    2: {
        "date": "2026-12-26",
        "lines": [
            "首版 v2 官方规则包 `rstar.official`（schema 2，minEngine 2，version 2）：10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1。",
            "经 `scripts/audit-v2-expressiveness.py` 三方审计：在 77-A 同源 38 条合成基准用例上 Built-in oracle == Rust v2 == Python v2 模拟器逐字段零差异（`v2Covered=38`、`partial=0`、`excluded=0`；`draft=29`、`emptyDraft=2`、`noMatch=7`）。",
            "其中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 在基准合成输入下为非草稿/错误码路径；正向 OCR 抽取及长尾分支回归留待 V2-5（`official-feed-golden-v2.json`）。",
            "客户端活跃 URL 仍指向 v1，切换与 consent v2 留待 V2-6；本版本不发布 Release、不执行 77-C 内置删除。",
            "四镜像链顺序固定：jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy；只发 GET，应用显式请求头仅固定 User-Agent 与 Accept。",
        ],
    },
    3: {
        "date": "2026-12-26",
        "lines": [
            "规则修复版（schema 2，minEngine 2，version 3）：仍为 10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1；对应 V2-5 修复清单的 37 项差异落地规则侧改动，涵盖微信账单详情与退款闸门、OCR 失败页探针/几何排序/尾随箭头与金额误入商户过滤、京东/美团/抖音/云闪付/数字人民币/支付宝长尾等，并对全部 OCR `select(source:\"ocr.lines\")` 显式启用 `sort:\"ocrRows\"`。",
            "回归证据：38/38 基准表达力三方审计（Built-in oracle == Rust v2 == Python v2 模拟器，`v2Covered=38`、`partial=0`、`excluded=0`、三方零差异）；191/191 合成黄金全分支回放（`official-feed-golden-v2.json`，基线 `b2586fc9`，Rust v2 引擎逐字段匹配内置期望）。两类用例均为合成数据，覆盖面有限，不代表所有真实页面。",
            "体积与形状：规则包 304,862 bytes（< 300 KiB），38 条规则逐条编译实测 selectors ≤ 64 / steps ≤ 192 / branch ≤ 16；`official.check.json` 仅含 `{id, version: 3}`。",
            "边界不变：schema 2 / minEngine 2 与 v1 冻结文件不动；客户端活跃 URL 仍指向 v1，未切默认、未删内置、未发布 Release；四镜像链顺序固定，应用仅发 GET 并固定 User-Agent 与 Accept。",
        ],
    },
    4: {
        "date": "2026-12-29",
        "lines": [
            "2.0 收尾配套刷新版（schema 2，minEngine 2，version 4）：规则条数与内容与 v3 完全一致，仍为 10 个应用 / 29 个场景 / 38 条规则，apps 顺序保留 alipay=0、mybank=1，仅刷新版本号。",
            "经全部本地门禁与覆盖审计：`bash scripts/check-rules-feed.sh`、`bash scripts/gate.sh` 全绿，38/38 基准表达力三方审计与 191/191 合成黄金回放保持通过（用例均为合成数据，覆盖面有限，不代表所有真实页面）。",
            "体积与形状：规则包 304,862 bytes（< 300 KiB），`official.check.json` 仅含 `{id, version: 4}`。",
            "边界不变：schema 2 / minEngine 2 与 v1 冻结文件不动；四镜像链顺序固定（jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy），应用仅发 GET 并固定 User-Agent 与 Accept；未创建 GitHub Release。",
        ],
    },
    5: {
        "date": "2027-01-01",
        "lines": [
            "官方规则源收敛版（schema 2，minEngine 2，version 5，ADR-0112）：4 个应用 / 15 个场景 / 41 条规则，仅保留支付宝（7）、微信（27）、京东（4）、美团与大众点评（3）；合并 v3 微信/支付宝 OCR 与通知规则并复用 catalog 规范 sceneId，微信旧版 6 条 a11y 以 codes.max 3239 限定 <8.0.81、无约束组承载 17 条 v3 OCR + 2 条旧英文 OCR（去 8.0. 版本锁）+ 2 条 v3 通知，修复京东/美团 4 条通知合成示例，删除 6 个应用及 14 张未引用 defs 表 + 2 项未引用 defs 值。",
            "配套引擎通知闸门（ADR-0112）：保留 NOTIF_DENY_STATUS 全部 28 词，仅对新增 NOTIF_RECEIVE_STRONG（已成功收款/收款成功/收款到账）定向豁免「转入」与营销词；共享模拟向量 202 → 210 条（新增 3 放行 + 5 拦截），Rust 与 Python 逐字等价。",
            "体积与形状：规则包 186,202 bytes（< 300 KiB），`official.check.json` 仅含 `{id, version: 5}`；`ocr.lines` 带 `sort:\"ocrRows\"` 共 65 处。",
            "边界不变：schema 2 / minEngine 2 与 v1 冻结文件不动；四镜像链顺序固定（jsDelivr → jsdmirror → GitHub raw（canonical）→ gh-proxy），应用仅发 GET 并固定 User-Agent 与 Accept；未创建 GitHub Release。",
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


README_TEMPLATE_V2 = """# Rstar 官方规则 Feed v2

本目录由 `scripts/build-rules-feed.py --feed v2` 从 `rules-source/official-v2.json` 确定性生成；**禁止手改**。

## 文件

- `official.json`：官方规则包（`id: rstar.official`，schema 2 / minEngine 2），严格紧凑 JSON，目标 < 300 KiB、硬上限 1 MiB、规则 ≤ 200。
- `official.sha256`：`<sha256>  official.json` 人工/CI 校验和（**不是签名**）。
- `official.check.json`：仅含 `id` 与 `version` 的检查摘要（≤ 64 KiB）。
- `CHANGELOG.md` / `README.md`：发布说明与本文件。
- `release-assets.sha256`：上述 5 个 Release 资产（同名逐字节一致）的本地校验清单。

## 拉取链（固定顺序）

1. {url1}
2. {url2}
3. {url3}
4. {url4}

App 每次按顺序逐一尝试全部地址（首条成功不提前停止，以发现缓存旧版本/同版本分叉），逐条做严格 schema 校验与 SHA-256 校验，取最高合法版本；同版本不同 SHA-256 判 `official_mirror_inconsistent`；全部合法候选都低于本地版本时按成功 `up_to_date` 处理并保留 last-good，不降级。失败保留本地 last-good 并按退避重试；镜像可能缓存约 12h，不承诺即时生效。

## 请求与隐私

- 仅 `GET` HTTPS；应用显式请求头仅 `User-Agent: {ua}` 与 `Accept: application/json`（不带 App 版本、设备/安装 ID、账户、Cookie、Authorization、Referer 或条件请求头）。
- 第三方 CDN/代理可见 IP 地址、请求时间与该固定 UA；规则检查不会读取账单、账户或截图，也不会把这些内容发送给上述服务。
- 自动检查约每 24 小时一次（前台启动/恢复触发 + 手动检查）；用户可关闭自动更新、关闭联网总开关或撤回规则联网同意。
- `official.sha256` 仅校验和不是签名；当前客户端默认源仍指向 `rules-feed/v1`（V2-6 切换），且 77-C 尚未执行（需先完成 V2-5 golden、V2-6/V2-6S 与发布门禁）。
- 同一批 5 个文件计划同时发布到默认分支 `rules-feed/v2/**` 与 `rules-feed-v2` Release 资产，内容逐字节一致。
"""


def normalized_source(source_path, feed="v1"):
    """Load source as plain Python values preserving key order for deterministic output."""
    with open(source_path, "rb") as handle:
        raw = handle.read()
    pack = None
    try:
        if feed == "v2":
            value = parse_v2_raw(raw, V2_MAX_JSON_BYTES)
            compile_v2_pack(value)
        else:
            value = parse_raw(raw, MAX_JSON_BYTES)
            pack = compile_pack(value)
    except (RuleError, V2RuleError) as exc:
        raise SystemExit("official source invalid: %s (%s)" % (exc.code, exc.field))
    if feed == "v1":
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
    if feed == "v2":
        pack = {
            "id": obj.get("id"),
            "schema": obj.get("schema"),
            "version": obj.get("version"),
            "min_engine": obj.get("minEngine"),
        }
    return obj, pack


def validate_source(obj, pack, feed="v1"):
    if pack["id"] != "rstar.official":
        raise SystemExit("official source id must be rstar.official")
    if feed == "v2":
        if pack["schema"] != 2:
            raise SystemExit("official v2 source schema must be 2")
        if pack["min_engine"] != 2:
            raise SystemExit("official v2 source minEngine must be 2")
        version = pack["version"]
        if not isinstance(version, int) or version < 2:
            raise SystemExit("official v2 source version must be an integer >= 2")
        apps = obj.get("apps") or []
        rule_count = sum(len(app.get("rules") or []) for app in apps)
        if rule_count > MAX_RULES_PER_PACK:
            raise SystemExit("official v2 source rule count %d exceeds %d" % (rule_count, MAX_RULES_PER_PACK))
        notes = RELEASE_NOTES_V2
    else:
        if pack["schema"] != 1:
            raise SystemExit("official source schema must be 1")
        if pack["min_engine"] > 1:
            raise SystemExit("official source minEngine must be 0 or 1")
        version = pack["version"]
        if not isinstance(version, int) or version <= 0:
            raise SystemExit("official source version must be a positive integer")
        notes = RELEASE_NOTES
    if obj.get("checkUpdateUrl") != "official.check.json":
        raise SystemExit("official source checkUpdateUrl must be official.check.json")
    if "v1export" in obj.get("id", "").lower() or "v1export" in obj.get("name", "").lower():
        raise SystemExit("official source must not be a v1export sample")
    if version not in notes:
        raise SystemExit("CHANGELOG.md missing entry for version %d" % version)
    return version


def build_changelog(version, notes=None):
    if notes is None:
        notes = RELEASE_NOTES
    lines = ["# Official Rules Feed Changelog", ""]
    for ver in sorted(notes, reverse=True):
        if ver > version:
            continue
        entry = notes[ver]
        lines.append("## %d — %s" % (ver, entry["date"]))
        for item in entry["lines"]:
            lines.append("- %s" % item)
        lines.append("")
    return "\n".join(lines).rstrip("\n") + "\n"


def render_files(obj, version, feed="v1"):
    if feed == "v2":
        # Compact JSON keeps official-v2 under the 300 KiB target (1 MiB hard cap).
        official_bytes = (
            json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n"
        ).encode("utf-8")
        if len(official_bytes) > MAX_JSON_BYTES:
            raise SystemExit("official v2 output exceeds 1 MiB hard cap: %d" % len(official_bytes))
        notes = RELEASE_NOTES_V2
        urls = OFFICIAL_FEED_URLS_V2
        template = README_TEMPLATE_V2
    else:
        official_bytes = (
            json.dumps(obj, ensure_ascii=False, indent=2, separators=(",", ": ")) + "\n"
        ).encode("utf-8")
        notes = RELEASE_NOTES
        urls = OFFICIAL_FEED_URLS
        template = README_TEMPLATE
    sha = hashlib.sha256(official_bytes).hexdigest()
    official_sha = ("%s  official.json\n" % sha).encode("utf-8")
    check_obj = {"id": obj["id"], "version": version}
    check_bytes = (
        json.dumps(check_obj, ensure_ascii=False, separators=(",", ":")) + "\n"
    ).encode("utf-8")
    changelog_bytes = build_changelog(version, notes).encode("utf-8")
    readme = template.format(
        url1=urls[0],
        url2=urls[1],
        url3=urls[2],
        url4=urls[3],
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


def verify_feed_dir(feed, source_path, feed_dir):
    obj, pack = normalized_source(source_path, feed=feed)
    version = validate_source(obj, pack, feed=feed)
    files = render_files(obj, version, feed=feed)
    with tempfile.TemporaryDirectory() as tmp:
        for name, data in files.items():
            with open(os.path.join(tmp, name), "wb") as handle:
                handle.write(data)
        for name in files:
            repo_path = os.path.join(feed_dir, name)
            if not os.path.exists(repo_path):
                raise SystemExit("missing feed file: %s" % repo_path)
            with open(repo_path, "rb") as handle:
                committed = handle.read()
            if committed != files[name]:
                raise SystemExit("feed file differs from deterministic output: %s" % repo_path)
    return version, len(files["official.json"]), hashlib.sha256(files["official.json"]).hexdigest()


def main(argv):
    feed = "v1"
    out_dir = None
    source_path = None
    previous_path = None
    check_mode = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--check":
            check_mode = True
            i += 1
        elif arg in ("--feed", "--out", "--source", "--previous"):
            if i + 1 >= len(argv):
                sys.stderr.write("missing value for %s\n" % arg)
                return 2
            value = argv[i + 1]
            if arg == "--feed":
                if value not in ("v1", "v2"):
                    sys.stderr.write("invalid --feed value (expected v1 or v2): %s\n" % value)
                    return 2
                feed = value
            elif arg == "--out":
                out_dir = value
            elif arg == "--source":
                source_path = value
            else:
                previous_path = value
            i += 2
        else:
            sys.stderr.write("unknown argument: %s\n" % arg)
            return 2

    if check_mode:
        v1_ver, v1_bytes, v1_sha = verify_feed_dir("v1", DEFAULT_SOURCE, DEFAULT_OUT)
        v2_ver, v2_bytes, v2_sha = verify_feed_dir("v2", DEFAULT_SOURCE_V2, DEFAULT_OUT_V2)
        sys.stdout.write(
            "rules-feed check ok: v1 (version=%d, %d bytes, sha256=%s), v2 (version=%d, %d bytes, sha256=%s)\n"
            % (v1_ver, v1_bytes, v1_sha, v2_ver, v2_bytes, v2_sha)
        )
        return 0

    if source_path is None:
        source_path = DEFAULT_SOURCE_V2 if feed == "v2" else DEFAULT_SOURCE
    if out_dir is None:
        out_dir = DEFAULT_OUT_V2 if feed == "v2" else DEFAULT_OUT

    obj, pack = normalized_source(source_path, feed=feed)
    version = validate_source(obj, pack, feed=feed)
    files = render_files(obj, version, feed=feed)
    if previous_path is None:
        candidate = os.path.join(out_dir, "official.json")
        if os.path.exists(candidate):
            previous_path = candidate
    check_previous(version, files["official.json"], previous_path)
    os.makedirs(out_dir, exist_ok=True)
    for name, data in files.items():
        with open(os.path.join(out_dir, name), "wb") as handle:
            handle.write(data)
    sys.stdout.write("built rules-feed %s v%s in %s (%d bytes)\n" % (feed, version, out_dir, len(files["official.json"])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
