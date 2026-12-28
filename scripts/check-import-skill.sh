#!/usr/bin/env bash
# 账单转换 Skill（standard-ledger-v1/v2 + photo-package-v1/v2 + rstar-account-init-v1）门禁：
# 1) 定位可用 Python 3.8+；
# 2) 先按固定不可变摘要断言 docs/import/standard-ledger-v1.md/.sha256、standard-ledger-v2.md/.sha256、photo-package-v1.md/.sha256 与 photo-package-v2.md/.sha256，再做四份冻结规范副本及非冻结 rstar-account-init-v1.md 副本 cmp 与校验和验证；
# 3) 静态检查 skills/rstar-ledger-converter/**/*.md 相对链接（内联/尖括号/引用式定义/URL 编码）及 Python 语法；
# 4) 连续打包两次断言 zip 原始字节确定；用临时嵌套文件/符号链接验证递归复制与拒绝特殊项；
# 5) 解压后断言顶层、全量源/包字节对应、不允许额外文件与内容篡改负例、SHA256SUMS、包内链接、规范 sha256；
#    包内只含文本（无 9 个二进制/无 keystore/SKILL.source.md 残留），再在解压包根同目录物化一次并连续跑两次验幂等；
# 6) package_skillhub.py 生成确定性目录与 ZIP：两次 ZIP 原始字节 cmp、解压后校验
#    frontmatter/必填字段/版本/SHA256SUMS/包内链接/self_test、metadata 负例；
# 7) CRLF 规范 md 负例必须被 verify_spec_sha / verify_v2_spec_sha / verify_photo_spec_sha / verify_photo_v2_spec_sha 与 self_test 拒绝；
# 8) 在受控临时目录物化 9 个合成二进制示例（校验 SHA-256 与仓库无生成二进制）后校验模板/v1/v2 示例/photo 示例，校验 import_key.py 与账户初始化模板/context 缺失负例；运行仓库根与解压包内 self_test.py。
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-import-skill: 不在 git 仓库里"
  exit 2
}

PY_CMD=()
for cand in "python3" "python" "py -3"; do
  if [ "$cand" = "py -3" ]; then
    if command -v py >/dev/null 2>&1 && py -3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      PY_CMD=(py -3)
      break
    fi
  else
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      PY_CMD=("$cand")
      break
    fi
  fi
done

if [ "${#PY_CMD[@]}" -eq 0 ]; then
  echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
  exit 1
fi
echo "check-import-skill: python = ${PY_CMD[*]} ($("${PY_CMD[@]}" -c 'import sys; print(sys.version.split()[0])'))"

mkdir -p target
WORK_DIR=$(mktemp -d target/rstar-import-skill-check.XXXXXX 2>/dev/null || true)
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
  echo "FAIL: 无法创建临时目录"
  exit 1
fi
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

fail() {
  echo "FAIL: $*"
  exit 1
}

SKILL_DIR="skills/rstar-ledger-converter"
VERSION_FILE="$SKILL_DIR/VERSION"
[ -f "$VERSION_FILE" ] || fail "缺少 $VERSION_FILE"
SKILL_VERSION=$(tr -d '\r\n' < "$VERSION_FILE")
printf '%s\n' "$SKILL_VERSION" | grep -Eqx '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' \
  || fail "VERSION 不是 SemVer MAJOR.MINOR.PATCH：$SKILL_VERSION"

# 1) 冻结基线：固定摘要不来自可同时改动的工作树文件。
echo "== frozen baseline (docs/import/standard-ledger-v1.*)"
"${PY_CMD[@]}" - <<'PY' || fail "docs/import 冻结基线被改动"
import hashlib, sys

FROZEN = {
    "docs/import/standard-ledger-v1.md": "6776d8b669deb7ba533a8be4fe1dd5de90b055b09524a3097866927e789ef1bc",
    "docs/import/standard-ledger-v1.sha256": "30cedc764943cc989c3d3b82a3b24296005a2066a097e27ef2be4b5c678edd1b",
    "docs/import/standard-ledger-v2.md": "1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900",
    "docs/import/standard-ledger-v2.sha256": "baa37f7e90422a9f104741ee86b3a0fb5499342c765c1497afb2daab80f3b4dd",
    "docs/import/photo-package-v1.md": "86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7",
    "docs/import/photo-package-v1.sha256": "1b62aa94f6e76129a153a7bf7263df5a22fa06a410385352ee19563f3621e885",
    "docs/import/photo-package-v2.md": "d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387",
    "docs/import/photo-package-v2.sha256": "6c96fb2fa6294491d5c01edfddf52c63a2e487d584c8a56ca501a47b83a7b253",
}
FROZEN_LEDGER_PACKAGE = {
    "docs/import/ledger-package-v1.md": "b6f826a974d3ddfa8685af97ceb623932e0bf75c813d61fc4939fc807d842685",
    "docs/import/ledger-package-v1.sha256": "f53122c31c64b359aae664a53427a4eae43dc22b53dddd7234db47b0228a01f8",
}
for rel, expected in sorted(FROZEN.items()):
    try:
        with open(rel, "rb") as handle:
            actual = hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        print("FAIL: 缺少冻结基线文件 " + rel)
        sys.exit(1)
    if actual != expected:
        print("FAIL: " + rel + " 摘要偏离冻结基线")
        sys.exit(1)
print("frozen baseline: 8 files ok")
for rel, expected in sorted(FROZEN_LEDGER_PACKAGE.items()):
    try:
        with open(rel, "rb") as handle:
            actual = hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        print("FAIL: 缺少统一包冻结规范 " + rel)
        sys.exit(1)
    if actual != expected:
        print("FAIL: " + rel + " 摘要偏离统一包冻结规范")
        sys.exit(1)
print("ledger-package-v1 frozen baseline: 2 files ok")
PY

# 2) 规范副本逐字节一致 + .gitattributes 固定 LF
echo "== spec copy cmp and gitattributes"
tr -d '\r' < .gitattributes | grep -Fxq 'docs/import/** -text' \
  || fail ".gitattributes 缺少 docs/import/** -text"
cmp -s "docs/import/standard-ledger-v1.md" "$SKILL_DIR/references/standard-ledger-v1.md" \
  || fail "references/standard-ledger-v1.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/standard-ledger-v1.sha256" "$SKILL_DIR/references/standard-ledger-v1.sha256" \
  || fail "references/standard-ledger-v1.sha256 与 docs/import 副本字节不一致"
cmp -s "docs/import/photo-package-v1.md" "$SKILL_DIR/references/photo-package-v1.md" \
  || fail "references/photo-package-v1.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/photo-package-v1.sha256" "$SKILL_DIR/references/photo-package-v1.sha256" \
  || fail "references/photo-package-v1.sha256 与 docs/import 副本字节不一致"
cmp -s "docs/import/photo-package-v2.md" "$SKILL_DIR/references/photo-package-v2.md" \
  || fail "references/photo-package-v2.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/photo-package-v2.sha256" "$SKILL_DIR/references/photo-package-v2.sha256" \
  || fail "references/photo-package-v2.sha256 与 docs/import 副本字节不一致"
cmp -s "docs/import/standard-ledger-v2.md" "$SKILL_DIR/references/standard-ledger-v2.md" \
  || fail "references/standard-ledger-v2.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/standard-ledger-v2.sha256" "$SKILL_DIR/references/standard-ledger-v2.sha256" \
  || fail "references/standard-ledger-v2.sha256 与 docs/import 副本字节不一致"
cmp -s "docs/import/rstar-account-init-v1.md" "$SKILL_DIR/references/rstar-account-init-v1.md" \
  || fail "references/rstar-account-init-v1.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/ledger-package-v1.md" "$SKILL_DIR/references/ledger-package-v1.md" \
  || fail "references/ledger-package-v1.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/ledger-package-v1.sha256" "$SKILL_DIR/references/ledger-package-v1.sha256" \
  || fail "references/ledger-package-v1.sha256 与 docs/import 副本字节不一致"
"${PY_CMD[@]}" - <<'PY' || fail "photo-package-v1 规范校验和验证失败"
import os, sys
sys.path.insert(0, os.path.join(os.getcwd(), "skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_photo_spec_sha

md = open("docs/import/photo-package-v1.md", "rb").read()
sha_text = open("docs/import/photo-package-v1.sha256", "r", encoding="utf-8").read()
digest = verify_photo_spec_sha(md, sha_text)
if digest is None:
    print("FAIL: docs/import/photo-package-v1.md 校验和不匹配或包含 CRLF")
    sys.exit(1)
print("photo-package-v1.md sha256: " + digest)
PY
"${PY_CMD[@]}" - <<'PY' || fail "photo-package-v2 规范校验和验证失败"
import os, sys
sys.path.insert(0, os.path.join(os.getcwd(), "skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_photo_v2_spec_sha

md = open("docs/import/photo-package-v2.md", "rb").read()
sha_text = open("docs/import/photo-package-v2.sha256", "r", encoding="utf-8").read()
digest = verify_photo_v2_spec_sha(md, sha_text)
if digest is None:
    print("FAIL: docs/import/photo-package-v2.md 校验和不匹配或包含 CRLF")
    sys.exit(1)
print("photo-package-v2.md sha256: " + digest)
PY
"${PY_CMD[@]}" - <<'PY' || fail "standard-ledger-v2 规范校验和验证失败"
import os, sys
sys.path.insert(0, os.path.join(os.getcwd(), "skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_v2_spec_sha

md = open("docs/import/standard-ledger-v2.md", "rb").read()
sha_text = open("docs/import/standard-ledger-v2.sha256", "r", encoding="utf-8").read()
digest = verify_v2_spec_sha(md, sha_text)
if digest is None:
    print("FAIL: docs/import/standard-ledger-v2.md 校验和不匹配或包含 CRLF")
    sys.exit(1)
print("standard-ledger-v2.md sha256: " + digest)
PY
"${PY_CMD[@]}" - <<'PY' || fail "ledger-package-v1 规范校验和验证失败"
import os, sys
sys.path.insert(0, os.path.join(os.getcwd(), "skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_ledger_package_spec_sha

md = open("docs/import/ledger-package-v1.md", "rb").read()
sha_text = open("docs/import/ledger-package-v1.sha256", "r", encoding="utf-8").read()
digest = verify_ledger_package_spec_sha(md, sha_text)
if digest is None:
    print("FAIL: docs/import/ledger-package-v1.md 校验和不匹配或包含 CRLF")
    sys.exit(1)
print("ledger-package-v1.md sha256: " + digest)
PY
echo "spec copy cmp: ok"

# 3) Markdown 相对链接检查 + Python 语法检查
echo "== markdown links and python syntax"
"${PY_CMD[@]}" - <<'PY' || fail "markdown 链接或 Python 语法检查失败"
import ast, os, sys, urllib.parse

sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub

skill_dir = os.path.join("skills", "rstar-ledger-converter")
violations = []
for dirpath, _dirnames, filenames in os.walk(skill_dir):
    for name in sorted(filenames):
        if not name.endswith(".md"):
            continue
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, os.getcwd()).replace(os.sep, "/")
        text = open(path, encoding="utf-8").read()
        for target in package_skillhub.markdown_link_targets(text):
            if target.startswith(("#", "http://", "https://", "mailto:", "tel:", "data:")):
                continue
            if target.startswith("/"):
                violations.append(path.replace(os.sep, "/") + " -> " + target)
                continue
            target_path = target.split("#", 1)[0]
            if not target_path:
                continue
            base_dir = dirpath
            if rel == "skills/rstar-ledger-converter/references/rstar-account-init-v1.md":
                # This reference is a byte-identical docs/import spec copy; its
                # links point at repository docs, so resolve them at the source.
                base_dir = os.path.join("docs", "import")
            resolved = os.path.normpath(os.path.join(base_dir, urllib.parse.unquote(target_path)))
            if not os.path.exists(resolved):
                violations.append(path.replace(os.sep, "/") + " -> " + target)
if violations:
    for item in violations:
        print("  " + item)
    sys.exit(1)

py_files = [os.path.join("scripts", "package_import_skill.py")]
scripts_dir = os.path.join(skill_dir, "scripts")
for name in sorted(os.listdir(scripts_dir)):
    if name.endswith(".py"):
        py_files.append(os.path.join(scripts_dir, name))
for path in py_files:
    src = open(path, "r", encoding="utf-8").read()
    ast.parse(src, filename=path)
print("markdown links and python syntax: ok (%d py files)" % len(py_files))
PY

# 3b) 首启/排障文档断言（不依赖 Bash；精确 JSON 形状与无续行命令）。
echo "== onboarding and troubleshooting docs"
"${PY_CMD[@]}" - <<'PY' || fail "首启/排障文档断言失败"
import os, sys

sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub

skill_md = open("skills/rstar-ledger-converter/SKILL.source.md", encoding="utf-8").read()
onboarding = open("skills/rstar-ledger-converter/references/onboarding.md", encoding="utf-8").read()
troubleshooting = open("skills/rstar-ledger-converter/references/troubleshooting.md", encoding="utf-8").read()
quick = open("docs/skills/quick-start.md", encoding="utf-8").read()

def require(condition, message):
    if not condition:
        print("FAIL: " + message)
        sys.exit(1)

require("## 0. 第一次使用" in skill_md, "SKILL.source.md missing 0. 第一次使用")
links = package_skillhub.markdown_link_targets(skill_md)
require("references/onboarding.md" in links, "SKILL.source.md must link references/onboarding.md")
require("references/troubleshooting.md" in links, "SKILL.source.md must link references/troubleshooting.md")
require(all("QUICKSTART.md" not in target for target in links), "source SKILL.source.md must not link QUICKSTART.md")
require("materialize_examples.py --out examples" in skill_md, "SKILL.source.md must mention materialize_examples.py --out examples")
require("QUICKSTART.md" in onboarding, "onboarding.md must explain packaged QUICKSTART.md")
for snippet in (
    "materialize_examples.py --out examples",
    "scripts=18",
    "ledger_packages=30",
    "同一目录",
    "幂等",
    "make_book_context.py",
    "mapping.draft.json",
    "mapping.confirmed.json",
    "safe_convert.py verify",
    "missing-items",
    "needs_user_confirmation",
    "--ledger-context",
    "--context",
    "8 类",
    "standard-ledger-v2.md",
    "photo-package-v2.md",
    "photo_row_not_allowed",
    "sample-ledger-v2.csv",
    "import_key.py",
    "standard_ledger_version_unsupported",
    "v2_import_key_duplicate",
    "v2_combo_invalid",
    "rstar-account-init-v1.md",
    "validate_account_init.py",
    "rstar-account-init-v1.csv",
    "account_vectors=119",
    "beginner-guide.md",
    "ledger-package-v1.md",
    "inspect_source.py",
    "safe_convert.py confirm-package",
    "build_ledger_package.py",
    "validate_ledger_package.py",
    "verify-package",
    "rstar-ledger-package-mapping.v1",
    "ledger-package.mapping.draft.json",
    "ledger-package.mapping.confirmed.json",
    "ledger-package.accounts.draft.json",
    "ledger-package.accounts.confirmed.json",
    "rstar-ledger-package-receipt.v1",
    "non_interactive_rejected",
    "mapping_unconfirmed",
    "fabricated_field_rejected",
    "conflicting_photo_sources",
    "artifact_row_count_mismatch",
    "artifact_amount_mismatch",
    "artifact_mismatch",
    "CSV_ERR:io",
    "CSV_ERR:account_init_version_unsupported",
    "account_dup_in_file",
    "account_opening_invalid",
    "FX_ERR:currency_invalid",
    '{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}',
    '{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}',
    "standard-ledger-v2.md sha256: 1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900",
    "photo-package-v2.md sha256: d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387",
    '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}',
    '{"ok":false,"mode":"strict_context","deliverable":false,"errors":[{"code":"context_required","detail":"missing required --ledger-context"}]}',
):
    require(snippet in onboarding, "onboarding.md missing: " + snippet)
for snippet in (
    "context_required",
    "context_option_conflict",
    "mapping_not_confirmed",
    "mapping_ambiguity_requires_new_draft",
    "PHOTO_PKG_ERR",
    "PHOTO_PKG_ERR:photo_row_not_allowed",
    "photo-package-v2.md",
    "rstar-account-init-v1.md",
    "ledger-package-v1.md",
    "mapping_unconfirmed",
    "mapping_schema_unsupported",
    "non_interactive_rejected",
    "confirmation_aborted",
    "fabricated_field_rejected",
    "conflicting_photo_sources",
    "artifact_row_count_mismatch",
    "artifact_amount_mismatch",
    "artifact_mismatch",
    "rstar-account-init-v1.csv",
    "validate_account_init.py",
    "CSV_ERR:io",
    "CSV_ERR:account_init_version_unsupported",
    "CSV_ERR:invalid_header",
    "CSV_ERR:invalid_csv",
    "account_dup_in_file",
    "account_opening_invalid",
    "account_limit_invalid",
    "account_billing_date_invalid",
    "account_repay_date_invalid",
    "account_field_not_allowed",
    "include_in_net_invalid",
    "account_ambiguous",
    "account_export_duplicate_name",
    "FX_ERR:currency_invalid",
    '{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}',
    '{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}',
    "needs_user_confirmation",
    "missing-items",
    "unsupported_encoding",
    "formula_not_allowed",
    "external_link_forbidden",
    "xlsx_too_many_entries",
    "too_many_columns",
    "field_too_large",
    "standard_ledger_version_unsupported",
    "v2_combo_invalid",
    "v2_import_key_duplicate",
    "v2_refund_sign_invalid",
    "v2_row_role_invalid",
    "import_key.py",
):
    require(snippet in troubleshooting, "troubleshooting.md missing: " + snippet)
source_mappings = open("skills/rstar-ledger-converter/references/source-mappings.md", encoding="utf-8").read()
for snippet in ('"mode":"auto"', "rstar-missing-items.v1", "unsupported_encoding", "external_link_forbidden", "too_many_columns", "ambiguous:true", "standard-ledger-v2.md", "import_key.py", "standard_ledger_version_unsupported", "rstar-account-init-v1.md", "validate_account_init.py", "account_export_duplicate_name"):
    require(snippet in source_mappings, "source-mappings.md missing: " + snippet)
for snippet in (
    "materialize_examples.py --out examples",
    "scripts=18",
    "ledger_packages=30",
    '{"ok":true,"warnings":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}',
    "standard-ledger-v2",
    "photo-package-v2",
    "photo_row_not_allowed",
    "import_key.py",
    "rstar-account-init-v1",
    "validate_account_init.py",
    "rstar-account-init-v1.csv",
    "account_vectors=119",
    "ledger-package-v1",
    "inspect_source.py",
    "safe_convert.py confirm-package",
    "build_ledger_package.py",
    "validate_ledger_package.py",
    "verify-package",
    "non_interactive_rejected",
    "mapping_unconfirmed",
    "conflicting_photo_sources",
    "account_export_duplicate_name",
    '{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"command":"build","photos":4}',
    '{"ok":true,"mode":"strict_context","deliverable":true,"command":"export","included":4,"missing":0,"unsupported":0,"invalid":0}',
):
    require(snippet in quick, "quick-start.md missing: " + snippet)
for rel in (
    "skills/rstar-ledger-converter/SKILL.source.md",
    "skills/rstar-ledger-converter/references/onboarding.md",
    "skills/rstar-ledger-converter/references/troubleshooting.md",
    "skills/rstar-ledger-converter/references/photo-workflow.md",
    "docs/skills/quick-start.md",
):
    text = open(rel, encoding="utf-8").read()
    require(
        not any(line.rstrip().endswith("\\") for line in text.splitlines()),
        rel + " contains POSIX backslash line continuation",
    )
print("onboarding and troubleshooting docs: ok")
PY

# 3) 连续打包两次并断言字节 SHA-256 完全一致（确定性打包）
ZIP_FILE="$WORK_DIR/rstar-ledger-converter-skill-$SKILL_VERSION.zip"
ZIP_FILE_2="$WORK_DIR/rstar-ledger-converter-skill-$SKILL_VERSION-check2.zip"
UNPACK_DIR="$WORK_DIR/unpack"
echo "== package import skill (determinism check)"
OUTPUT=$("${PY_CMD[@]}" scripts/package_import_skill.py --out "$ZIP_FILE") || fail "打包失败（第 1 次）"
printf '%s\n' "$OUTPUT"
"${PY_CMD[@]}" scripts/package_import_skill.py --out "$ZIP_FILE_2" >/dev/null || fail "打包失败（第 2 次）"
cmp -s "$ZIP_FILE" "$ZIP_FILE_2" || fail "两次打包产物字节不一致（非确定性）"
echo "package determinism: ok"
"${PY_CMD[@]}" - "$SKILL_VERSION" <<'PY' || fail "默认 zip 文件名未按 VERSION 生成"
import os, sys
sys.path.insert(0, "scripts")
import package_import_skill

expected = "dist/rstar-ledger-converter-skill-" + sys.argv[1] + ".zip"
actual = package_import_skill.default_out_rel(sys.argv[1]).replace(os.sep, "/")
if actual != expected:
    print("FAIL: " + actual + " != " + expected)
    sys.exit(1)
print("default zip name: " + actual)
PY

# 4) 递归复制与特殊文件负例（临时副本，不改仓库）。
echo "== recursive copy and symlink negative"
"${PY_CMD[@]}" - "$WORK_DIR" <<'PY' || fail "递归复制/符号链接负例失败"
import hashlib, os, shutil, stat, sys

work_dir = sys.argv[1]
sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_import_skill as packager

tmp_skill = os.path.join(work_dir, "nested-skill-src")
shutil.copytree("skills/rstar-ledger-converter", tmp_skill)
nested_dir = os.path.join(tmp_skill, "templates", "nested", "deep")
os.makedirs(nested_dir)
nested_rel = "templates/nested/deep/extra.txt"
with open(os.path.join(nested_dir, "extra.txt"), "wb") as handle:
    handle.write(b"nested-converter-fixture\n")

stage = os.path.join(work_dir, "nested-stage")
os.makedirs(stage)
original = packager.SKILL_SRC
try:
    packager.SKILL_SRC = tmp_skill
    root, _digest, _count = packager.build_package(stage)
finally:
    packager.SKILL_SRC = original
nested_packaged = os.path.join(root, *nested_rel.split("/"))
if not os.path.isfile(nested_packaged):
    print("FAIL: nested file missing from package: " + nested_rel)
    sys.exit(1)
if open(nested_packaged, "rb").read() != b"nested-converter-fixture\n":
    print("FAIL: nested file bytes changed")
    sys.exit(1)
sums = open(os.path.join(root, "SHA256SUMS"), encoding="utf-8").read().splitlines()
expected_line = hashlib.sha256(b"nested-converter-fixture\n").hexdigest() + "  " + nested_rel
if expected_line not in sums:
    print("FAIL: nested file missing from SHA256SUMS")
    sys.exit(1)

link_src = os.path.join(tmp_skill, "templates", "link-probe.txt")
link_target = os.path.join(tmp_skill, "templates", "standard-ledger-template.csv")
have_link = False
junction_created = False
try:
    os.symlink(link_target, link_src)
    have_link = True
except (OSError, NotImplementedError):
    pass
if not have_link and os.name == "nt":
    import subprocess
    junction_src = os.path.join(tmp_skill, "templates", "junction-probe")
    junction_target = os.path.join(tmp_skill, "templates", "nested")
    result = subprocess.run(
        [
            "cmd",
            "/c",
            "mklink",
            "/J",
            os.path.normpath(junction_src),
            os.path.normpath(junction_target),
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        link_src = junction_src
        have_link = True
        junction_created = True
if have_link:
    dst = os.path.join(work_dir, "symlink-out")
    saved_isjunction = getattr(os.path, "isjunction", None)
    if junction_created and saved_isjunction is not None:
        # Simulate Python 3.8-3.11, where os.path.isjunction does not exist:
        # the lstat reparse-attribute check alone must reject the junction.
        del os.path.isjunction
    try:
        try:
            packager.copy_tree_files(os.path.join(tmp_skill, "templates"), dst)
        except packager.PackageError as exc:
            if "not allowed in skill package" not in str(exc):
                print("FAIL: symlink rejection message is unstable: " + str(exc))
                sys.exit(1)
            print("recursive copy: nested file included; symlink/junction rejected")
        else:
            print("FAIL: symlink/junction in skill tree was not rejected")
            sys.exit(1)
    finally:
        if junction_created and saved_isjunction is not None:
            os.path.isjunction = saved_isjunction
else:
    print("recursive copy: nested file included; symlink/junction test skipped (not permitted on host)")

# Always exercise the lstat reparse-attribute branch, even when the host
# cannot create symlinks/junctions: force lstat to report a reparse point.
probe_root = os.path.join(work_dir, "reparse-source")
os.makedirs(os.path.join(probe_root, "reparse-probe"))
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
    try:
        packager.copy_tree_files(probe_root, os.path.join(work_dir, "reparse-out"))
    except packager.PackageError as exc:
        if "not allowed in skill package" not in str(exc):
            print("FAIL: reparse rejection message is unstable: " + str(exc))
            sys.exit(1)
        print("recursive copy: reparse point rejected via lstat attributes")
    else:
        print("FAIL: reparse point was not rejected via lstat")
        sys.exit(1)
finally:
    os.lstat = real_lstat
    if not had_reparse_attr and hasattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT"):
        del stat.FILE_ATTRIBUTE_REPARSE_POINT
PY

# 5) 解压并校验 zip 结构、SHA256SUMS、包内链接与规范 sha
echo "== verify zip"
"${PY_CMD[@]}" - "$ZIP_FILE" "$UNPACK_DIR" <<'PY' || fail "zip 校验失败"
import hashlib, os, re, shutil, sys, zipfile

zip_path, unpack_dir = sys.argv[1], sys.argv[2]
TOP = "rstar-ledger-converter"

def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)

with zipfile.ZipFile(zip_path) as archive:
    names = archive.namelist()
    top_level = set()
    for name in names:
        if "\\" in name or name.startswith("/") or ".." in name.split("/"):
            fail("unsafe zip path")
        if not name.startswith(TOP + "/"):
            fail("zip top-level entry is not " + TOP + "/")
        rest = name[len(TOP) + 1 :]
        if rest == "" or rest.endswith("/"):
            fail("unexpected directory entry")
        top_level.add(name.split("/", 1)[0])
    if top_level != {TOP}:
        fail("zip top-level set mismatch")
    contents = dict((name, archive.read(name)) for name in names)

pkg_root = os.path.abspath(os.path.join(unpack_dir, TOP))
os.makedirs(pkg_root, exist_ok=True)
for name, data in contents.items():
    rest = name[len(TOP) + 1 :]
    dest = os.path.join(pkg_root, *rest.split("/"))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as dst:
        dst.write(data)

required = [
    "SKILL.md",
    "VERSION",
    "LICENSE",
    "README.md",
    "QUICKSTART.md",
    "SHA256SUMS",
    "references/standard-ledger-v1.md",
    "references/standard-ledger-v1.sha256",
    "references/standard-ledger-v2.md",
    "references/standard-ledger-v2.sha256",
    "references/photo-package-v1.md",
    "references/photo-package-v1.sha256",
    "references/photo-package-v2.md",
    "references/photo-package-v2.sha256",
    "references/ledger-package-v1.md",
    "references/ledger-package-v1.sha256",
    "references/rstar-account-init-v1.md",
    "references/photo-workflow.md",
    "references/book-context-v1.md",
    "references/onboarding.md",
    "references/beginner-guide.md",
    "references/troubleshooting.md",
    "references/source-mappings.md",
    "references/third-party-headers/README.md",
    "references/third-party-headers/wechat-pay.md",
    "references/third-party-headers/alipay.md",
    "references/third-party-headers/meituan.md",
    "references/third-party-headers/jd.md",
    "references/third-party-headers/bank-statement.md",
    "references/third-party-headers/qianji.md",
    "references/third-party-headers/shayu.md",
    "references/third-party-headers/shouji.md",
    "references/SOURCES.md",
    "templates/standard-ledger-template.csv",
    "templates/book-context.v1.json",
    "templates/photo-mapping-template.csv",
    "templates/rstar-account-init-v1.csv",
    "examples/sample-ledger.csv",
    "examples/sample-ledger-v2.csv",
    "examples/sample-ledger-context.json",
    "examples/photo-mapping-sample.csv",
    "examples/legacy-fixtures/rstar-v4-normal.csv",
    "examples/legacy-fixtures/rstar-v4-normal.expected.csv",
    "examples/legacy-fixtures/rstar-legacy-6sheet.expected.csv",
    "examples/legacy-fixtures/rstar-legacy-6sheet-refund.expected.csv",
    "examples/third-party-synthetic/README.md",
    "examples/third-party-synthetic/wechat-pay.mapping.draft.json",
    "examples/third-party-synthetic/qianji.mapping.draft.json",
    "test-vectors/validation-cases.json",
    "test-vectors/photo-cases.json",
    "test-vectors/v2-cases.json",
    "test-vectors/account-init-cases.json",
    "test-vectors/legacy-adapter-cases.json",
    "test-vectors/third-party-header-cases.json",
    "test-vectors/mapping-cases.json",
    "test-vectors/import-normalization-cases.json",
    "scripts/ledger_common.py",
    "scripts/validate_ledger_table.py",
    "scripts/csv_xlsx_convert.py",
    "scripts/import_key.py",
    "scripts/make_book_context.py",
    "scripts/safe_convert.py",
    "scripts/convert_legacy_common.py",
    "scripts/convert_rstar_legacy_csv.py",
    "scripts/convert_rstar_legacy_xlsx.py",
    "scripts/build_photo_package.py",
    "scripts/export_photo_package.py",
    "scripts/validate_photo_package.py",
    "scripts/validate_account_init.py",
    "scripts/inspect_source.py",
    "scripts/build_ledger_package.py",
    "scripts/validate_ledger_package.py",
    "scripts/materialize_examples.py",
    "scripts/self_test.py",
]
for rel in required:
    if not os.path.isfile(os.path.join(pkg_root, *rel.split("/"))):
        fail("missing packaged file " + rel)

sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub  # noqa: E402

class PackageMismatch(Exception):
    pass

def expect(condition, message):
    if not condition:
        raise PackageMismatch(message)

def collect_tree(src_dir, dst_prefix, expected, transform=None):
    for dirpath, dirnames, filenames in os.walk(src_dir):
        dirnames[:] = sorted(name for name in dirnames if name != "__pycache__")
        for name in sorted(filenames):
            if name.endswith(".pyc"):
                continue
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, src_dir).replace(os.sep, "/")
            data = open(full, "rb").read()
            if transform is not None and name.endswith(".md"):
                data = transform(data.decode("utf-8"), rel).encode("utf-8")
            expected[dst_prefix + rel] = data

def expected_converter_package_files():
    expected = {}
    collect_tree(
        "skills/rstar-ledger-converter/references",
        "references/",
        expected,
        transform=lambda text, rel: package_skillhub.rewrite_source_skill_links(
            text, "references/" + rel
        ),
    )
    collect_tree("skills/rstar-ledger-converter/templates", "templates/", expected)
    collect_tree("skills/rstar-ledger-converter/examples", "examples/", expected)
    collect_tree("skills/rstar-ledger-converter/test-vectors", "test-vectors/", expected)
    collect_tree("skills/rstar-ledger-converter/scripts", "scripts/", expected)
    expected["references/standard-ledger-v1.md"] = open("docs/import/standard-ledger-v1.md", "rb").read()
    expected["references/standard-ledger-v1.sha256"] = open("docs/import/standard-ledger-v1.sha256", "rb").read()
    expected["references/photo-package-v1.md"] = open("docs/import/photo-package-v1.md", "rb").read()
    expected["references/photo-package-v1.sha256"] = open("docs/import/photo-package-v1.sha256", "rb").read()
    expected["references/photo-package-v2.md"] = open("docs/import/photo-package-v2.md", "rb").read()
    expected["references/photo-package-v2.sha256"] = open("docs/import/photo-package-v2.sha256", "rb").read()
    expected["references/standard-ledger-v2.md"] = open("docs/import/standard-ledger-v2.md", "rb").read()
    expected["references/standard-ledger-v2.sha256"] = open("docs/import/standard-ledger-v2.sha256", "rb").read()
    expected["references/ledger-package-v1.md"] = open("docs/import/ledger-package-v1.md", "rb").read()
    expected["references/ledger-package-v1.sha256"] = open("docs/import/ledger-package-v1.sha256", "rb").read()
    expected["references/rstar-account-init-v1.md"] = open("docs/import/rstar-account-init-v1.md", "rb").read()
    skill_source = open(
        "skills/rstar-ledger-converter/SKILL.source.md", encoding="utf-8"
    ).read()
    expected["SKILL.md"] = package_skillhub.rewrite_source_skill_links(
        skill_source, "SKILL.md"
    ).encode("utf-8")
    expected["VERSION"] = open("skills/rstar-ledger-converter/VERSION", "rb").read()
    expected["LICENSE"] = open("LICENSE", "rb").read()
    try:
        quick = package_skillhub.adapt_quickstart(
            open("docs/skills/quick-start.md", encoding="utf-8").read(), "ledger-converter"
        )
    except package_skillhub.SkillHubError as exc:
        raise PackageMismatch("quick-start link adaptation failed: " + str(exc))
    expected["QUICKSTART.md"] = quick.encode("utf-8")
    return expected

def verify_package_contents(root):
    expected = expected_converter_package_files()
    generated = {"README.md", "references/SOURCES.md", "SHA256SUMS"}
    actual = set()
    for dirpath, _dirnames, filenames in os.walk(root):
        for filename in filenames:
            full = os.path.join(dirpath, filename)
            actual.add(os.path.relpath(full, root).replace(os.sep, "/"))
    expected_set = set(expected) | generated
    extra = sorted(actual - expected_set)
    missing = sorted(expected_set - actual)
    expect(
        not extra and not missing,
        "packaged file set differs from expected sources: extra=%s missing=%s"
        % (extra, missing),
    )
    for rel, data in sorted(expected.items()):
        with open(os.path.join(root, *rel.split("/")), "rb") as handle:
            actual_data = handle.read()
        if actual_data != data:
            raise PackageMismatch("packaged file differs from source: " + rel)
    for rel in sorted(generated):
        full = os.path.join(root, *rel.split("/"))
        expect(
            os.path.isfile(full) and os.path.getsize(full) > 0,
            "missing or empty generated file: " + rel,
        )
        if rel == "references/SOURCES.md":
            sources_text = open(full, encoding="utf-8").read()
            expect(
                "SKILL.source.md" not in sources_text,
                "SOURCES.md must not mention the repository source file name",
            )
            expect(
                "SKILL.md" in sources_text and "打包时改名为包内入口" in sources_text,
                "SOURCES.md must document the source-to-package SKILL.md mapping",
            )

try:
    verify_package_contents(pkg_root)
except (PackageMismatch, package_skillhub.SkillHubError) as exc:
    fail(str(exc))
try:
    package_skillhub.validate_skillhub_tree(pkg_root, require_frontmatter=False)
except package_skillhub.SkillHubError as exc:
    fail("包内文本/禁止文件合规检查失败：" + str(exc))

neg_root = os.path.join(unpack_dir, "extra-file-negative")
if os.path.isdir(neg_root):
    shutil.rmtree(neg_root)
shutil.copytree(pkg_root, neg_root)
with open(os.path.join(neg_root, "unexpected-extra.txt"), "wb") as handle:
    handle.write(b"extra\n")
os.makedirs(os.path.join(neg_root, "unexpected-dir"))
with open(os.path.join(neg_root, "unexpected-dir", "extra2.txt"), "wb") as handle:
    handle.write(b"extra-2\n")
try:
    verify_package_contents(neg_root)
except PackageMismatch:
    pass
else:
    fail("negative extra file in package was not rejected")
os.remove(os.path.join(neg_root, "unexpected-extra.txt"))
os.remove(os.path.join(neg_root, "unexpected-dir", "extra2.txt"))
os.rmdir(os.path.join(neg_root, "unexpected-dir"))
tampered = os.path.join(neg_root, "templates", "standard-ledger-template.csv")
with open(tampered, "ab") as handle:
    handle.write(b"\n")
try:
    verify_package_contents(neg_root)
except PackageMismatch:
    print("negative package content: extra file and modified file rejected")
else:
    fail("negative modified file in package was not rejected")

compliance_neg = os.path.join(unpack_dir, "compliance-negative")
if os.path.isdir(compliance_neg):
    shutil.rmtree(compliance_neg)
shutil.copytree(pkg_root, compliance_neg)
for neg_kind, neg_rel, neg_bytes in (
    ("keystore", "references/probe.keystore", b"not-a-real-key\n"),
    ("xlsx", "examples/extra.xlsx", b"PK\x03\x04text-lookalike\n"),
    ("source-skill", "SKILL.source.md", b"---\nname: x\n---\n"),
    ("source-link", "references/guide.md", b"[x](../SKILL.source.md)\n"),
    ("empty-file", "references/empty.md", b""),
):
    target = os.path.join(compliance_neg, *neg_rel.split("/"))
    parent = os.path.dirname(target)
    if not os.path.isdir(parent):
        os.makedirs(parent)
    with open(target, "wb") as handle:
        handle.write(neg_bytes)
    try:
        package_skillhub.validate_skillhub_tree(compliance_neg, require_frontmatter=False)
    except package_skillhub.SkillHubError:
        pass
    else:
        fail("compliance negative was not rejected: " + neg_kind)
    os.remove(target)
print("package content compliance and negatives: ok")

actual_files = set()
for dirpath, _dirnames, filenames in os.walk(pkg_root):
    for filename in filenames:
        full = os.path.join(dirpath, filename)
        actual_files.add(os.path.relpath(full, pkg_root).replace(os.sep, "/"))

entries = {}
with open(os.path.join(pkg_root, "SHA256SUMS"), encoding="utf-8") as handle:
    for line in handle.read().splitlines():
        if line == "":
            continue
        match = re.match(r"^([0-9a-f]{64})  (.+)$", line)
        if not match:
            fail("malformed SHA256SUMS line")
        digest, rel = match.group(1), match.group(2)
        if rel in entries:
            fail("duplicate SHA256SUMS entry")
        entries[rel] = digest
if set(entries.keys()) != (actual_files - {"SHA256SUMS"}):
    fail("SHA256SUMS file set mismatch")
for rel, digest in entries.items():
    data = open(os.path.join(pkg_root, *rel.split("/")), "rb").read()
    if hashlib.sha256(data).hexdigest() != digest:
        fail("SHA256SUMS mismatch for " + rel)

# Package markdown links resolve strictly inside pkg_root
try:
    package_skillhub.verify_markdown_links(pkg_root)
except package_skillhub.SkillHubError as exc:
    fail(str(exc))

sys.path.insert(0, os.path.join(pkg_root, "scripts"))
from ledger_common import verify_ledger_package_spec_sha, verify_photo_spec_sha, verify_photo_v2_spec_sha, verify_spec_sha, verify_v2_spec_sha  # noqa: E402

md_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v1.md"), "rb").read()
sha_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v1.sha256"), "rb").read()
if b"\r" in md_bytes or b"\r" in sha_bytes:
    fail("packaged spec must use LF line endings")
digest = verify_spec_sha(md_bytes, sha_bytes.decode("utf-8"))
if digest is None:
    fail("packaged spec sha256 mismatch")
photo_md_bytes = open(os.path.join(pkg_root, "references", "photo-package-v1.md"), "rb").read()
photo_sha_bytes = open(os.path.join(pkg_root, "references", "photo-package-v1.sha256"), "rb").read()
if b"\r" in photo_md_bytes or b"\r" in photo_sha_bytes:
    fail("packaged photo spec must use LF line endings")
photo_digest = verify_photo_spec_sha(photo_md_bytes, photo_sha_bytes.decode("utf-8"))
if photo_digest is None:
    fail("packaged photo spec sha256 mismatch")
photo_v2_md_bytes = open(os.path.join(pkg_root, "references", "photo-package-v2.md"), "rb").read()
photo_v2_sha_bytes = open(os.path.join(pkg_root, "references", "photo-package-v2.sha256"), "rb").read()
if b"\r" in photo_v2_md_bytes or b"\r" in photo_v2_sha_bytes:
    fail("packaged photo v2 spec must use LF line endings")
photo_v2_digest = verify_photo_v2_spec_sha(photo_v2_md_bytes, photo_v2_sha_bytes.decode("utf-8"))
if photo_v2_digest is None:
    fail("packaged photo v2 spec sha256 mismatch")
v2_md_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v2.md"), "rb").read()
v2_sha_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v2.sha256"), "rb").read()
if b"\r" in v2_md_bytes or b"\r" in v2_sha_bytes:
    fail("packaged v2 spec must use LF line endings")
v2_digest = verify_v2_spec_sha(v2_md_bytes, v2_sha_bytes.decode("utf-8"))
if v2_digest is None:
    fail("packaged v2 spec sha256 mismatch")
ledger_package_md_bytes = open(os.path.join(pkg_root, "references", "ledger-package-v1.md"), "rb").read()
ledger_package_sha_bytes = open(os.path.join(pkg_root, "references", "ledger-package-v1.sha256"), "rb").read()
if b"\r" in ledger_package_md_bytes or b"\r" in ledger_package_sha_bytes:
    fail("packaged ledger package spec must use LF line endings")
ledger_package_digest = verify_ledger_package_spec_sha(
    ledger_package_md_bytes,
    ledger_package_sha_bytes.decode("utf-8"),
)
if ledger_package_digest is None:
    fail("packaged ledger package spec sha256 mismatch")
print("verify zip: ok (files=%d, spec_sha=%s, photo_spec_sha=%s, photo_v2_spec_sha=%s, v2_spec_sha=%s, ledger_package_spec_sha=%s)" % (len(names), digest, photo_digest, photo_v2_digest, v2_digest, ledger_package_digest))
PY

PACKED_ROOT="$UNPACK_DIR/rstar-ledger-converter"
cmp -s "$PACKED_ROOT/references/standard-ledger-v1.md" "docs/import/standard-ledger-v1.md" \
  || fail "包内规范 md 与 docs/import/standard-ledger-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/standard-ledger-v1.sha256" "docs/import/standard-ledger-v1.sha256" \
  || fail "包内 sha 文件与 docs/import/standard-ledger-v1.sha256 字节不一致"
cmp -s "$PACKED_ROOT/references/photo-package-v1.md" "docs/import/photo-package-v1.md" \
  || fail "包内 photo-package-v1.md 与 docs/import/photo-package-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/photo-package-v1.sha256" "docs/import/photo-package-v1.sha256" \
  || fail "包内 photo-package-v1.sha256 与 docs/import/photo-package-v1.sha256 字节不一致"
cmp -s "$PACKED_ROOT/references/photo-package-v2.md" "docs/import/photo-package-v2.md" \
  || fail "包内 photo-package-v2.md 与 docs/import/photo-package-v2.md 字节不一致"
cmp -s "$PACKED_ROOT/references/photo-package-v2.sha256" "docs/import/photo-package-v2.sha256" \
  || fail "包内 photo-package-v2.sha256 与 docs/import/photo-package-v2.sha256 字节不一致"
cmp -s "$PACKED_ROOT/references/standard-ledger-v2.md" "docs/import/standard-ledger-v2.md" \
  || fail "包内 standard-ledger-v2.md 与 docs/import/standard-ledger-v2.md 字节不一致"
cmp -s "$PACKED_ROOT/references/standard-ledger-v2.sha256" "docs/import/standard-ledger-v2.sha256" \
  || fail "包内 standard-ledger-v2.sha256 与 docs/import/standard-ledger-v2.sha256 字节不一致"
cmp -s "$PACKED_ROOT/references/rstar-account-init-v1.md" "docs/import/rstar-account-init-v1.md" \
  || fail "包内 rstar-account-init-v1.md 与 docs/import/rstar-account-init-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/ledger-package-v1.md" "docs/import/ledger-package-v1.md" \
  || fail "包内 ledger-package-v1.md 与 docs/import/ledger-package-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/ledger-package-v1.sha256" "docs/import/ledger-package-v1.sha256" \
  || fail "包内 ledger-package-v1.sha256 与 docs/import/ledger-package-v1.sha256 字节不一致"

echo "== materialize unpacked examples (same-dir, twice)"
"${PY_CMD[@]}" "$PACKED_ROOT/scripts/materialize_examples.py" --out "$PACKED_ROOT/examples" \
  || fail "解压包同目录物化失败（第 1 次）"
"${PY_CMD[@]}" "$PACKED_ROOT/scripts/materialize_examples.py" --out "$PACKED_ROOT/examples" \
  || fail "解压包同目录物化失败（第 2 次，幂等）"
"${PY_CMD[@]}" - "$PACKED_ROOT" <<'PY' || fail "解压包物化结果摘要不符"
import hashlib, os, sys

root = sys.argv[1]
EXPECTED = {
    "legacy-fixtures/rstar-legacy-6sheet.xlsx": "ea9a80b500e573cbfc93a6f0ebb49c9fd2c31e454b0fca228a1112c9aa52b053",
    "legacy-fixtures/rstar-legacy-6sheet-refund.xlsx": "8db5242510b0112b2991d2d4336388036eac36d95189247b47c81ff22e8537d7",
    "sample-ledger.xlsx": "80277a06e4ddbca8925f47e6f1fcf1c9cfa748a3fba31844b78ae3157c5e7e3d",
    "sample-ledger-v2.xlsx": "fa9c1e2a3f842b4c7b31db2b88215367e233f14683ec343954bffb65387e042c",
    "photo-package-sample.zip": "17ec81a2a1bd8af3f9524f4e1dcef2d55e124addd8b5929daa52f57db1c11ae4",
    "photo-package-export-sample.zip": "33655e08343326787e69eabf067a9b2c25e97e8942edb51d1a3704081a58b9b8",
    "photos-sample/receipt-1.png": "b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640",
    "photos-sample/receipt-2.jpg": "bdff0e0944f020878bfc277e5977ae6a598422812b68cbe67620c6de85e45045",
    "photos-sample/receipt-3.webp": "c90cff659645a312a28804965f3dbc34061338f7234ff5d6ddb2c57e9eadec15",
}
for rel, expected in sorted(EXPECTED.items()):
    path = os.path.join(root, "examples", *rel.split("/"))
    if os.path.isfile(path):
        pass
    elif os.path.isfile(os.path.join(root, "examples", "examples", *rel.split("/"))):
        print("FAIL: materialized under examples/examples/ instead of examples root: " + rel)
        sys.exit(1)
    else:
        print("FAIL: missing materialized example " + rel)
        sys.exit(1)
    if hashlib.sha256(open(path, "rb").read()).hexdigest() != expected:
        print("FAIL: materialized example sha256 mismatch: " + rel)
        sys.exit(1)
if os.path.exists(os.path.join(root, "examples", "examples")):
    print("FAIL: unexpected examples/examples directory")
    sys.exit(1)
print("unpacked same-dir materialize: 9 binaries at examples root, sha256 ok, idempotent")
PY

# 5) CRLF 负例拒绝
echo "== crlf negative check"
"${PY_CMD[@]}" - "$WORK_DIR/crlf-root" <<'PY' || fail "CRLF 规范 md 负例未被拒绝"
import os, shutil, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join("skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_spec_sha

crlf_root = sys.argv[1]
md = open(os.path.join("docs", "import", "standard-ledger-v1.md"), "rb").read()
sha_bytes = open(os.path.join("docs", "import", "standard-ledger-v1.sha256"), "rb").read()
if b"\r" in md or b"\r" in sha_bytes:
    print("FAIL: repository spec must use LF")
    sys.exit(1)
crlf = md.replace(b"\n", b"\r\n")
if verify_spec_sha(crlf, sha_bytes.decode("utf-8")) is not None:
    print("FAIL: verify_spec_sha accepted CRLF spec md")
    sys.exit(1)
os.makedirs(os.path.join(crlf_root, "references"), exist_ok=True)
os.makedirs(os.path.join(crlf_root, "scripts"), exist_ok=True)
open(os.path.join(crlf_root, "references", "standard-ledger-v1.md"), "wb").write(crlf)
open(os.path.join(crlf_root, "references", "standard-ledger-v1.sha256"), "wb").write(sha_bytes)
for _name in ("photo-package-v1.md", "photo-package-v1.sha256", "photo-package-v2.md", "photo-package-v2.sha256", "standard-ledger-v2.md", "standard-ledger-v2.sha256", "ledger-package-v1.md", "ledger-package-v1.sha256"):
    _data = open(os.path.join("docs", "import", _name), "rb").read()
    open(os.path.join(crlf_root, "references", _name), "wb").write(_data)
PY
CRLF_OUT=$("${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$WORK_DIR/crlf-root" 2>&1) && \
  fail "CRLF 规范 md 的 self_test 负例意外通过"
printf '%s\n' "$CRLF_OUT" | grep -Fq "spec markdown must use LF" \
  || fail "CRLF 负例退出非零但未报出预期原因（spec markdown must use LF）：$CRLF_OUT"
echo "crlf negative: rejected (LF reason verified)"

"${PY_CMD[@]}" - <<'PY' || fail "photo-package-v1 CRLF 负例未被拒绝"
import os, sys
sys.path.insert(0, os.path.join("skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_photo_spec_sha

md = open(os.path.join("docs", "import", "photo-package-v1.md"), "rb").read()
sha_text = open(os.path.join("docs", "import", "photo-package-v1.sha256"), "r", encoding="utf-8").read()
if verify_photo_spec_sha(md.replace(b"\n", b"\r\n"), sha_text) is not None:
    print("FAIL: verify_photo_spec_sha accepted CRLF spec md")
    sys.exit(1)
print("photo crlf negative: rejected")
PY

"${PY_CMD[@]}" - <<'PY' || fail "photo-package-v2 CRLF 负例未被拒绝"
import os, sys
sys.path.insert(0, os.path.join("skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_photo_v2_spec_sha

md = open(os.path.join("docs", "import", "photo-package-v2.md"), "rb").read()
sha_text = open(os.path.join("docs", "import", "photo-package-v2.sha256"), "r", encoding="utf-8").read()
if verify_photo_v2_spec_sha(md.replace(b"\n", b"\r\n"), sha_text) is not None:
    print("FAIL: verify_photo_v2_spec_sha accepted CRLF spec md")
    sys.exit(1)
print("photo v2 crlf negative: rejected")
PY

"${PY_CMD[@]}" - <<'PY' || fail "standard-ledger-v2 CRLF 负例未被拒绝"
import os, sys
sys.path.insert(0, os.path.join("skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_v2_spec_sha

md = open(os.path.join("docs", "import", "standard-ledger-v2.md"), "rb").read()
sha_text = open(os.path.join("docs", "import", "standard-ledger-v2.sha256"), "r", encoding="utf-8").read()
if verify_v2_spec_sha(md.replace(b"\n", b"\r\n"), sha_text) is not None:
    print("FAIL: verify_v2_spec_sha accepted CRLF spec md")
    sys.exit(1)
print("v2 crlf negative: rejected")
PY

"${PY_CMD[@]}" - <<'PY' || fail "ledger-package-v1 CRLF 负例未被拒绝"
import os, sys
sys.path.insert(0, os.path.join("skills", "rstar-ledger-converter", "scripts"))
from ledger_common import verify_ledger_package_spec_sha

md = open(os.path.join("docs", "import", "ledger-package-v1.md"), "rb").read()
sha_text = open(os.path.join("docs", "import", "ledger-package-v1.sha256"), "r", encoding="utf-8").read()
if verify_ledger_package_spec_sha(md.replace(b"\n", b"\r\n"), sha_text) is not None:
    print("FAIL: verify_ledger_package_spec_sha accepted CRLF spec md")
    sys.exit(1)
print("ledger package crlf negative: rejected")
PY

# 6) 模板与示例校验
echo "== validate templates and examples"
MATERIALIZED_EXAMPLES="$WORK_DIR/materialized-examples"
echo "== materialize examples (temp out dir)"
"${PY_CMD[@]}" "$SKILL_DIR/scripts/materialize_examples.py" --out "$MATERIALIZED_EXAMPLES" \
  || fail "临时目录物化示例失败（第 1 次）"
"${PY_CMD[@]}" "$SKILL_DIR/scripts/materialize_examples.py" --out "$MATERIALIZED_EXAMPLES" >/dev/null \
  || fail "临时目录物化示例失败（第 2 次，幂等）"
"${PY_CMD[@]}" - "$SKILL_DIR" "$MATERIALIZED_EXAMPLES" <<'PY' || fail "物化示例哈希或仓库无二进制断言失败"
import hashlib, os, sys

skill_dir, out_dir = sys.argv[1], sys.argv[2]
EXPECTED = {
    "legacy-fixtures/rstar-legacy-6sheet.xlsx": "ea9a80b500e573cbfc93a6f0ebb49c9fd2c31e454b0fca228a1112c9aa52b053",
    "legacy-fixtures/rstar-legacy-6sheet-refund.xlsx": "8db5242510b0112b2991d2d4336388036eac36d95189247b47c81ff22e8537d7",
    "sample-ledger.xlsx": "80277a06e4ddbca8925f47e6f1fcf1c9cfa748a3fba31844b78ae3157c5e7e3d",
    "sample-ledger-v2.xlsx": "fa9c1e2a3f842b4c7b31db2b88215367e233f14683ec343954bffb65387e042c",
    "photo-package-sample.zip": "17ec81a2a1bd8af3f9524f4e1dcef2d55e124addd8b5929daa52f57db1c11ae4",
    "photo-package-export-sample.zip": "33655e08343326787e69eabf067a9b2c25e97e8942edb51d1a3704081a58b9b8",
    "photos-sample/receipt-1.png": "b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640",
    "photos-sample/receipt-2.jpg": "bdff0e0944f020878bfc277e5977ae6a598422812b68cbe67620c6de85e45045",
    "photos-sample/receipt-3.webp": "c90cff659645a312a28804965f3dbc34061338f7234ff5d6ddb2c57e9eadec15",
}
for rel, expected in sorted(EXPECTED.items()):
    path = os.path.join(out_dir, *rel.split("/"))
    if not os.path.isfile(path):
        print("FAIL: missing materialized example " + rel)
        sys.exit(1)
    if hashlib.sha256(open(path, "rb").read()).hexdigest() != expected:
        print("FAIL: materialized example sha256 mismatch: " + rel)
        sys.exit(1)
    if os.path.lexists(os.path.join(skill_dir, "examples", *rel.split("/"))):
        print("FAIL: repository examples must not contain generated binary " + rel)
        sys.exit(1)
if os.path.exists(os.path.join(out_dir, "examples")):
    print("FAIL: --out must be the examples root, got nested examples/")
    sys.exit(1)
for text_rel in ("sample-ledger.csv", "sample-ledger-context.json", "third-party-synthetic/qianji.csv"):
    if not os.path.isfile(os.path.join(out_dir, *text_rel.split("/"))):
        print("FAIL: text example not copied to out dir: " + text_rel)
        sys.exit(1)
print("materialize examples: 9 binaries sha256 ok + text copied; repo has no generated binaries")
PY
CONTEXT="$SKILL_DIR/examples/sample-ledger-context.json"
TEMPLATE_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_ledger_table.py" \
  "$SKILL_DIR/templates/standard-ledger-template.csv" --ledger-context "$CONTEXT" --json) \
  || fail "模板校验失败"
EXPECT_TEMPLATE_JSON='{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":6,"total_errors":0,"truncated":false,"errors":[]}'
[ "$TEMPLATE_JSON" = "$EXPECT_TEMPLATE_JSON" ] \
  || fail "模板校验输出不符：$TEMPLATE_JSON"
for sample in "$SKILL_DIR/examples/sample-ledger.csv" "$MATERIALIZED_EXAMPLES/sample-ledger.xlsx"; do
  [ -f "$sample" ] || fail "缺少示例 $sample"
  SAMPLE_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_ledger_table.py" \
    "$sample" --ledger-context "$CONTEXT" --json) \
    || fail "示例校验失败：$sample"
  EXPECT_SAMPLE_JSON='{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":9,"total_errors":0,"truncated":false,"errors":[]}'
  case "$sample" in
    *.xlsx) EXPECT_SAMPLE_JSON=${EXPECT_SAMPLE_JSON/\"format\":\"csv\"/\"format\":\"xlsx\"} ;;
  esac
  [ "$SAMPLE_JSON" = "$EXPECT_SAMPLE_JSON" ] \
    || fail "示例校验输出不符（$sample）：$SAMPLE_JSON"
done
for sample in "$SKILL_DIR/examples/sample-ledger-v2.csv" "$MATERIALIZED_EXAMPLES/sample-ledger-v2.xlsx"; do
  [ -f "$sample" ] || fail "缺少 v2 示例 $sample"
  SAMPLE_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_ledger_table.py" \
    "$sample" --ledger-context "$CONTEXT" --json) \
    || fail "v2 示例校验失败：$sample"
  EXPECT_SAMPLE_JSON='{"ok":true,"mode":"strict_context","deliverable":true,"format":"csv","rows":7,"total_errors":0,"truncated":false,"errors":[]}'
  case "$sample" in
    *.xlsx) EXPECT_SAMPLE_JSON=${EXPECT_SAMPLE_JSON/\"format\":\"csv\"/\"format\":\"xlsx\"} ;;
  esac
  [ "$SAMPLE_JSON" = "$EXPECT_SAMPLE_JSON" ] \
    || fail "v2 示例校验输出不符（$sample）：$SAMPLE_JSON"
done
IMPORT_REPORT_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/import_key.py" report --ledger "$SKILL_DIR/examples/sample-ledger-v2.csv") \
  || fail "v2 示例 import_key report 失败"
EXPECT_IMPORT_REPORT_JSON='{"ok":true,"duplicate_import_key_groups":0,"duplicate_row_key_groups":0,"issues":[],"truncated":false}'
[ "$IMPORT_REPORT_JSON" = "$EXPECT_IMPORT_REPORT_JSON" ] \
  || fail "import_key report 输出不符：$IMPORT_REPORT_JSON"
"${PY_CMD[@]}" - "$SKILL_DIR" <<'PY' || fail "import_key make/validate 行为不符"
import hashlib, io, json, os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "scripts"))
import import_key

def run(args):
    out = io.StringIO()
    old = sys.stdout
    sys.stdout = out
    try:
        rc = import_key.main(args)
    finally:
        sys.stdout = old
    return rc, out.getvalue()

expected = "h1:" + hashlib.sha256(("wechat\x00Ab-001").encode("utf-8")).hexdigest()
rc, out = run(["make", "--source-kind", "wechat", "--order-id", '  "Ab-001"  ', "--json"])
payload = json.loads(out)
if rc != 0 or payload.get("key") != expected or "Ab-001" in out:
    print("FAIL: import_key make output mismatch")
    sys.exit(1)
rc, out = run(["make", "--source-kind", "wechat", "--order-id", "   ", "--json"])
if rc != 0 or json.loads(out).get("key") is not None:
    print("FAIL: empty order id must yield null key")
    sys.exit(1)
rc, out = run(["validate", "--value", expected, "--json"])
if rc != 0 or json.loads(out).get("valid") is not True:
    print("FAIL: import_key validate valid failed")
    sys.exit(1)
rc, out = run(["validate", "--value", "app_key:SYNTH", "--json"])
if rc != 1 or json.loads(out).get("valid") is not False:
    print("FAIL: import_key validate plaintext failed")
    sys.exit(1)
print("import_key make/validate/report: ok")
PY
PHOTO_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_photo_package.py" \
  "$MATERIALIZED_EXAMPLES/photo-package-sample.zip" --ledger-context "$CONTEXT") \
  || fail "photo-package 示例校验失败"
EXPECT_PHOTO_JSON='{"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}'
[ "$PHOTO_JSON" = "$EXPECT_PHOTO_JSON" ] \
  || fail "photo-package 示例校验输出不符：$PHOTO_JSON"
ACCOUNT_TEMPLATE_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_account_init.py" \
  "$SKILL_DIR/templates/rstar-account-init-v1.csv" --ledger-context "$CONTEXT" --json) \
  || fail "账户初始化模板校验失败"
EXPECT_ACCOUNT_TEMPLATE_JSON='{"ok":true,"format_version":"rstar-account-init-v1","total":8,"valid_rows":8,"invalid_rows":0,"issues":[]}'
[ "$ACCOUNT_TEMPLATE_JSON" = "$EXPECT_ACCOUNT_TEMPLATE_JSON" ] \
  || fail "账户初始化模板校验输出不符：$ACCOUNT_TEMPLATE_JSON"
ACCOUNT_NOCTX_JSON=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_account_init.py" \
  "$SKILL_DIR/templates/rstar-account-init-v1.csv" --json 2>/dev/null)
ACCOUNT_NOCTX_RC=$?
[ "$ACCOUNT_NOCTX_RC" -eq 2 ] \
  || fail "账户初始化校验缺 --ledger-context 退出码不是 2：$ACCOUNT_NOCTX_RC"
EXPECT_ACCOUNT_NOCTX_JSON='{"ok":false,"format_version":"rstar-account-init-v1","total":0,"valid_rows":0,"invalid_rows":0,"issues":[{"line":0,"code":"context_required","reason":"missing required --ledger-context"}]}'
[ "$ACCOUNT_NOCTX_JSON" = "$EXPECT_ACCOUNT_NOCTX_JSON" ] \
  || fail "账户初始化校验缺 context 输出不符：$ACCOUNT_NOCTX_JSON"
ACCOUNT_IO_PATH="$WORK_DIR/no-such-account-init-SECRET.csv"
ACCOUNT_IO_OUT="$WORK_DIR/account-io-out.json"
ACCOUNT_IO_ERR="$WORK_DIR/account-io-err.txt"
"${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_account_init.py" \
  "$ACCOUNT_IO_PATH" --ledger-context "$CONTEXT" --json \
  >"$ACCOUNT_IO_OUT" 2>"$ACCOUNT_IO_ERR"
ACCOUNT_IO_RC=$?
[ "$ACCOUNT_IO_RC" -eq 2 ] \
  || fail "账户初始化校验缺文件 IO 退出码不是 2：$ACCOUNT_IO_RC"
[ ! -s "$ACCOUNT_IO_ERR" ] \
  || fail "账户初始化校验缺文件 IO 不应写 stderr"
"${PY_CMD[@]}" - "$ACCOUNT_IO_OUT" "$ACCOUNT_IO_PATH" <<'PY' || fail "账户初始化校验缺文件 IO JSON 断言失败"
import json, os, sys

out_path, input_path = sys.argv[1], sys.argv[2]
raw = open(out_path, "rb").read()
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    print("FAIL: account-init IO JSON is not UTF-8")
    sys.exit(1)
lines = text.splitlines()
if len(lines) != 1:
    print("FAIL: account-init IO JSON must be one line")
    sys.exit(1)
payload = json.loads(lines[0])
if list(payload.keys()) != [
    "ok",
    "format_version",
    "total",
    "valid_rows",
    "invalid_rows",
    "issues",
]:
    print("FAIL: account-init IO JSON keys mismatch")
    sys.exit(1)
if (
    payload["ok"] is not False
    or payload["format_version"] != "rstar-account-init-v1"
    or payload["total"] != 0
    or payload["valid_rows"] != 0
    or payload["invalid_rows"] != 0
):
    print("FAIL: account-init IO JSON header mismatch")
    sys.exit(1)
issues = payload["issues"]
if not isinstance(issues, list) or len(issues) != 1:
    print("FAIL: account-init IO JSON must have one issue")
    sys.exit(1)
issue = issues[0]
if list(issue.keys()) != ["line", "code", "reason"]:
    print("FAIL: account-init IO issue keys mismatch")
    sys.exit(1)
if (
    issue["line"] != 0
    or issue["code"] != "CSV_ERR:io"
    or not isinstance(issue["reason"], str)
    or not issue["reason"].strip()
):
    print("FAIL: account-init IO issue mismatch")
    sys.exit(1)
if "\ufffd" in text:
    print("FAIL: account-init IO JSON contains replacement characters")
    sys.exit(1)
if input_path in text or os.path.basename(input_path) in text or os.path.dirname(input_path) in text:
    print("FAIL: account-init IO JSON echoed input path")
    sys.exit(1)
print("account-init missing-file IO JSON shape: ok")
PY
echo "account-init template, context_required and CSV_ERR:io negative: ok"
echo "templates and examples: ok"

# 7) 自测（仓库根 + 解压包根），并锁定教程中的精确 PASS 行
echo "== self_test (repo root)"
SELF_REPO_OUT=$("${PY_CMD[@]}" "$SKILL_DIR/scripts/self_test.py" --root .) \
  || fail "仓库根 self_test 失败"
printf '%s\n' "$SELF_REPO_OUT"

echo "== self_test (packed skill root)"
SELF_PACKED_OUT=$("${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$PACKED_ROOT") \
  || fail "打包后 self_test 失败"
printf '%s\n' "$SELF_PACKED_OUT"
SELF_REPO_OUT="$SELF_REPO_OUT" SELF_PACKED_OUT="$SELF_PACKED_OUT" "${PY_CMD[@]}" - <<'PY' || fail "教程 self_test 精确输出与脚本不一致"
import os, sys

repo_line = os.environ["SELF_REPO_OUT"].strip().splitlines()[-1]
packed_line = os.environ["SELF_PACKED_OUT"].strip().splitlines()[-1]
onboarding = open("skills/rstar-ledger-converter/references/onboarding.md", encoding="utf-8").read()
quick = open("docs/skills/quick-start.md", encoding="utf-8").read()
for label, line, doc in (
    ("onboarding.md repo PASS", repo_line, onboarding),
    ("onboarding.md packed PASS", packed_line, onboarding),
    ("quick-start.md packed PASS", packed_line, quick),
):
    if line not in doc:
        print("FAIL: " + label + " line missing: " + line)
        sys.exit(1)
if "self_test (repo): PASS" not in repo_line or "self_test (packed): PASS" not in packed_line:
    print("FAIL: unexpected self_test mode line")
    sys.exit(1)
print("onboarding self_test output lock: ok")
PY

# 7b) 统一新子命令外部冒烟；旧 70 项继续由上面的 self_test 原样覆盖。
echo "== unified ledger package external CLI smoke"
"${PY_CMD[@]}" - "$WORK_DIR" "$SKILL_DIR" <<'PY' || fail "统一账单包新子命令外部冒烟失败"
import base64, hashlib, io, json, os, struct, subprocess, sys, zipfile, zlib

work_dir, skill_dir = sys.argv[1], sys.argv[2]
scripts_dir = os.path.join(skill_dir, "scripts")
sys.path.insert(0, scripts_dir)
import ledger_common as lc  # noqa: E402

source_path = os.path.join(skill_dir, "examples", "sample-ledger.csv")
context_path = os.path.join(skill_dir, "examples", "sample-ledger-context.json")
source_raw = open(source_path, "rb").read()
context_raw = open(context_path, "rb").read()
_version, header, _rows = lc.read_csv_bytes_ex(source_raw)

def check(condition, message):
    if not condition:
        print("FAIL: " + message)
        sys.exit(1)

def run(script_name, args, stdin_text=None):
    return subprocess.run(
        [sys.executable, os.path.join(scripts_dir, script_name)] + args,
        input=stdin_text,
        capture_output=True,
        encoding="utf-8",
    )

def json_line(stdout):
    lines = [line for line in stdout.splitlines() if line.strip()]
    check(len(lines) == 1, "CLI stdout must be one JSON line")
    return json.loads(lines[0])

def sha256_bytes(raw):
    return hashlib.sha256(raw).hexdigest()

def zip_entries(raw):
    with zipfile.ZipFile(io.BytesIO(raw), "r") as archive:
        return [(name, archive.read(name)) for name in archive.namelist()]

def make_zip(entries):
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

def add_zip_entries(raw, additions):
    entries = zip_entries(raw)
    entries.extend(additions)
    return make_zip(entries)

def rewrite_manifest(raw, mutate):
    entries = zip_entries(raw)
    out = []
    for name, data in entries:
        if name == "manifest.json":
            obj = json.loads(data.decode("utf-8"))
            mutate(obj)
            data = lc.pkg_json_bytes(obj)
        out.append((name, data))
    return make_zip(out)

def rewrite_members(raw, mutate):
    return make_zip([(name, mutate(name, data)) for name, data in zip_entries(raw)])

def write_bytes(path, raw):
    with open(path, "wb") as handle:
        handle.write(raw)

def png_with_tag(tag):
    base = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
    )
    end_chunk = base[-12:]
    payload = b"Comment\x00" + tag.encode("utf-8")
    chunk = (
        struct.pack(">I", len(payload))
        + b"tEXt"
        + payload
        + struct.pack(">I", zlib.crc32(b"tEXt" + payload) & 0xFFFFFFFF)
    )
    return base[:-12] + chunk + end_chunk

draft = {
    "schema": lc.PKG_MAPPING_SCHEMA,
    "mapping_id": "gate-synthetic-package-mapping",
    "mapping_version": 1,
    "status": "draft",
    "source_format": "csv",
    "source_header_row": 1,
    "source_file_sha256": hashlib.sha256(source_raw).hexdigest(),
    "source_header_sha256": lc.canonical_header_sha256(header),
    "context_sha256": hashlib.sha256(context_raw).hexdigest(),
    "target_columns": dict((name, name) for name in lc.STANDARD_HEADERS),
    "constants": {},
    "ignored_columns": [],
    "enums": {},
    "amount_strategy": {"mode": "direct"},
    "date_strategy": {"mode": "standard"},
    "exclude_rules": [],
    "ambiguities": [],
    "missing_fields_declared": [],
    "inferred_fields": [],
}
draft_path = os.path.join(work_dir, "ledger-package.mapping.draft.json")
confirmed_path = os.path.join(work_dir, "ledger-package.mapping.confirmed.json")
with open(draft_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(draft, handle, ensure_ascii=False, sort_keys=True, separators=(",", ":"))

inspect_result = run("inspect_source.py", ["--input", source_path])
check(inspect_result.returncode == 0, "inspect_source failed")
inspect_payload = json_line(inspect_result.stdout)
check(
    inspect_payload["ok"] is True
    and inspect_payload["source_kind"] == "csv"
    and work_dir not in inspect_result.stdout,
    "inspect_source JSON or privacy mismatch",
)

for extra in ([], ["--yes"]):
    rejected = run(
        "safe_convert.py",
        [
            "confirm-package",
            "--source", source_path,
            "--draft", draft_path,
            "--context", context_path,
            "--out", confirmed_path,
        ]
        + extra,
        "CONFIRM\n",
    )
    rejected_payload = json_line(rejected.stdout)
    check(
        rejected.returncode == 2
        and rejected_payload["error_code"] == "non_interactive_rejected"
        and not os.path.exists(confirmed_path),
        "non-TTY or --yes confirm-package was not rejected",
    )

confirmed = json.loads(json.dumps(draft))
confirmed["status"] = "confirmed"
confirmed["confirmed"] = True
confirmed["confirmed_at_ms"] = 1700000000000
confirmed["mapping_sha256"] = lc.canonical_pkg_hash(confirmed, "mapping_sha256")
with open(confirmed_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(confirmed, handle, ensure_ascii=False, sort_keys=True, separators=(",", ":"))

package_path = os.path.join(work_dir, "ledger-package.zip")
receipt_path = os.path.join(work_dir, "ledger-package.receipt.v1.json")
built = run(
    "build_ledger_package.py",
    [
        "--source", source_path,
        "--mapping", confirmed_path,
        "--context", context_path,
        "--out", package_path,
        "--receipt", receipt_path,
    ],
)
check(built.returncode == 0, "build_ledger_package failed")
build_payload = json_line(built.stdout)
check(
    build_payload["ok"] is True
    and build_payload["stats"]["ledger_rows"] == 9
    and len(build_payload["type_totals_cents"]) == 4,
    "build_ledger_package JSON mismatch",
)

validated = run("validate_ledger_package.py", ["--input", package_path])
check(validated.returncode == 0, "validate_ledger_package failed")
validate_payload = json_line(validated.stdout)
check(
    validate_payload["ok"] is True
    and validate_payload["format"] == lc.LEDGER_PACKAGE_FORMAT,
    "validate_ledger_package JSON mismatch",
)

verify_args = [
    "verify-package",
    "--source", source_path,
    "--mapping", confirmed_path,
    "--context", context_path,
    "--package", package_path,
    "--receipt", receipt_path,
]
verified = run("safe_convert.py", verify_args)
check(verified.returncode == 0, "verify-package failed")
verify_payload = json_line(verified.stdout)
check(
    verify_payload["ok"] is True
    and all(verify_payload["checks"].values())
    and len(verify_payload["checks"]) == 6,
    "verify-package checks mismatch",
)

receipt = json.loads(open(receipt_path, encoding="utf-8").read())
receipt["type_totals_cents"]["total_expense_cents"] += 1
bad_receipt_path = os.path.join(work_dir, "bad-amount.receipt.json")
with open(bad_receipt_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(receipt, handle, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
bad_verify_args = list(verify_args)
bad_verify_args[bad_verify_args.index("--receipt") + 1] = bad_receipt_path
tampered = run("safe_convert.py", bad_verify_args)
tampered_payload = json_line(tampered.stdout)
check(
    tampered.returncode == 1
    and tampered_payload["error_code"] == "artifact_amount_mismatch",
    "verify-package did not reject a one-cent receipt change",
)

base_raw = open(package_path, "rb").read()

def validate_expect(path, returncode, code):
    result = run("validate_ledger_package.py", ["--input", path])
    payload = json_line(result.stdout)
    check(
        result.returncode == returncode
        and len(payload["errors"]) == 1
        and payload["errors"][0]["code"] == code,
        "validate_ledger_package mismatch for " + code,
    )
    return payload

for label, additions in (
    ("extra.txt", [("extra.txt", b"extra")]),
    ("__MACOSX", [("__MACOSX/", b"")]),
):
    layout_path = os.path.join(work_dir, "invalid-layout-" + label + ".zip")
    write_bytes(layout_path, add_zip_entries(base_raw, additions))
    validate_expect(
        layout_path,
        1,
        "LEDGER_PKG_ERR:invalid_package_layout",
    )

version_path = os.path.join(work_dir, "unsupported-version.zip")
write_bytes(
    version_path,
    rewrite_manifest(
        base_raw,
        lambda obj: obj.__setitem__("format", "rstar-ledger-package-v2"),
    ),
)
validate_expect(version_path, 1, "LEDGER_PKG_ERR:package_version_unsupported")

conversion_path = os.path.join(work_dir, "invalid-conversion.zip")
write_bytes(
    conversion_path,
    rewrite_manifest(
        base_raw,
        lambda obj: obj["conversion"].__setitem__(
            "missing_fields_declared", [123]
        ),
    ),
)
validate_expect(conversion_path, 1, "LEDGER_PKG_ERR:invalid_manifest")

def set_invalid_export_audit(obj):
    obj["kind"] = "export"
    obj.pop("conversion", None)
    obj["export_audit"] = {
        "missing_count": 0,
        "unsupported_count": 0,
        "missing_photos": [],
        "unsupported_photos": [],
        "invalid_refs": [123],
    }

export_audit_path = os.path.join(work_dir, "invalid-export-audit.zip")
write_bytes(
    export_audit_path,
    rewrite_manifest(base_raw, set_invalid_export_audit),
)
validate_expect(export_audit_path, 1, "LEDGER_PKG_ERR:invalid_manifest")

photo_bytes = png_with_tag("gate-source-photo")
photo_dir = os.path.join(work_dir, "gate-photos", "0001")
os.makedirs(photo_dir, exist_ok=True)
write_bytes(os.path.join(photo_dir, "1.png"), photo_bytes)

no_photo_source = os.path.join(work_dir, "source-without-photos.zip")
with zipfile.ZipFile(no_photo_source, "w") as archive:
    archive.writestr("bill.csv", source_raw)
no_photo_source_raw = open(no_photo_source, "rb").read()
no_photo_mapping = json.loads(json.dumps(confirmed))
no_photo_mapping["source_format"] = "zip"
no_photo_mapping["source_file_sha256"] = sha256_bytes(no_photo_source_raw)
no_photo_mapping["mapping_sha256"] = lc.canonical_pkg_hash(
    no_photo_mapping, "mapping_sha256"
)
no_photo_mapping_path = os.path.join(work_dir, "no-photo.mapping.confirmed.json")
with open(no_photo_mapping_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(
        no_photo_mapping,
        handle,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
no_photo_package = os.path.join(work_dir, "no-photo-source-package.zip")
no_photo_receipt = os.path.join(work_dir, "no-photo-source-receipt.json")
no_photo_build = run(
    "build_ledger_package.py",
    [
        "--source", no_photo_source,
        "--mapping", no_photo_mapping_path,
        "--context", context_path,
        "--photos-dir", os.path.join(work_dir, "gate-photos"),
        "--out", no_photo_package,
        "--receipt", no_photo_receipt,
    ],
)
no_photo_build_payload = json_line(no_photo_build.stdout)
check(
    no_photo_build.returncode == 0
    and no_photo_build_payload["stats"]["photos_included"] == 1
    and no_photo_build_payload["stats"]["included_photo_bytes"] == len(photo_bytes),
    "no-photo ZIP source did not fall back to --photos-dir",
)
no_photo_receipt_obj = json.loads(open(no_photo_receipt, encoding="utf-8").read())
check(
    "photos.csv" in no_photo_receipt_obj["members_sha256"]
    and any(
        name.startswith("photos/")
        for name in no_photo_receipt_obj["members_sha256"]
    ),
    "no-photo ZIP fallback omitted photo members",
)

source_with_photo = os.path.join(work_dir, "source-with-photos.zip")
with zipfile.ZipFile(source_with_photo, "w") as archive:
    archive.writestr("bill.csv", source_raw)
    archive.writestr("photos/r1/1.png", photo_bytes)
source_with_photo_raw = open(source_with_photo, "rb").read()
photo_mapping = json.loads(json.dumps(confirmed))
photo_mapping["source_format"] = "zip"
photo_mapping["source_file_sha256"] = sha256_bytes(source_with_photo_raw)
photo_mapping["mapping_sha256"] = lc.canonical_pkg_hash(
    photo_mapping, "mapping_sha256"
)
photo_mapping_path = os.path.join(work_dir, "photo.mapping.confirmed.json")
with open(photo_mapping_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(
        photo_mapping,
        handle,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
photo_package = os.path.join(work_dir, "source-photo-package.zip")
photo_receipt = os.path.join(work_dir, "source-photo-receipt.json")
photo_build = run(
    "build_ledger_package.py",
    [
        "--source", source_with_photo,
        "--mapping", photo_mapping_path,
        "--context", context_path,
        "--out", photo_package,
        "--receipt", photo_receipt,
    ],
)
check(photo_build.returncode == 0, "source ZIP with photos build failed")
photo_package_raw = open(photo_package, "rb").read()
photo_package_entries = dict(zip_entries(photo_package_raw))
photo_member = next(
    name for name in photo_package_entries if name.startswith("photos/")
)
rewritten_photo = png_with_tag("gate-coherent-rewrite")
old_photo_sha = sha256_bytes(photo_bytes)
new_photo_sha = sha256_bytes(rewritten_photo)
def rewrite_photo_members(name, data):
    if name == "manifest.json":
        obj = json.loads(data.decode("utf-8"))
        obj["stats"]["photo_bytes"] = len(rewritten_photo)
        return lc.pkg_json_bytes(obj)
    if name == "photos.csv":
        lines = data.splitlines(keepends=True)
        for index, line in enumerate(lines):
            body = line.rstrip(b"\r\n")
            if body.endswith(old_photo_sha.encode("ascii")):
                ending = line[len(body):]
                lines[index] = (
                    body[:-len(old_photo_sha)]
                    + new_photo_sha.encode("ascii")
                    + ending
                )
        return b"".join(lines)
    if name == photo_member:
        return rewritten_photo
    return data

coherent_raw = rewrite_members(photo_package_raw, rewrite_photo_members)
coherent_package = os.path.join(work_dir, "coherent-photo-rewrite.zip")
write_bytes(coherent_package, coherent_raw)
coherent_receipt_obj = json.loads(open(photo_receipt, encoding="utf-8").read())
coherent_receipt_obj["package_zip_sha256"] = sha256_bytes(coherent_raw)
coherent_receipt_obj["members_sha256"] = lc.pkg_member_sha_map(
    dict(zip_entries(coherent_raw))
)
coherent_receipt = os.path.join(work_dir, "coherent-photo-rewrite.receipt.json")
with open(coherent_receipt, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(
        coherent_receipt_obj,
        handle,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
coherent_validated = run(
    "validate_ledger_package.py",
    ["--input", coherent_package],
)
check(
    coherent_validated.returncode == 0
    and json_line(coherent_validated.stdout)["ok"] is True,
    "coherent source photo rewrite package is not structurally valid",
)
coherent_verified = run(
    "safe_convert.py",
    [
        "verify-package",
        "--source", source_with_photo,
        "--mapping", photo_mapping_path,
        "--context", context_path,
        "--package", coherent_package,
        "--receipt", coherent_receipt,
    ],
)
coherent_verify_payload = json_line(coherent_verified.stdout)
check(
    coherent_verified.returncode == 1
    and coherent_verify_payload["error_code"] == "artifact_mismatch"
    and all(coherent_verify_payload["checks"].values()),
    "coherent source ZIP photo rewrite was not rejected",
)

def package_with_photos_csv(raw, photos_csv):
    entries = zip_entries(raw)
    manifest = json.loads(dict(entries)["manifest.json"].decode("utf-8"))
    manifest["contents"]["photos_manifest"] = "photos.csv"
    manifest["stats"]["photos_included"] = 0
    manifest["stats"]["photo_bytes"] = 0
    manifest_bytes = lc.pkg_json_bytes(manifest)
    out = []
    for name, data in entries:
        if name == "photos.csv" or name.startswith("photos/"):
            continue
        if name == "manifest.json":
            data = manifest_bytes
        out.append((name, data))
    out.append(("photos.csv", photos_csv))
    return make_zip(out)

photos_csv_header = lc.write_csv_bytes(lc.PHOTO_PHOTOS_HEADERS, [], include_bom=False)
exact_photos_csv = photos_csv_header + b"\n" * (
    lc.PKG_PHOTOS_CSV_MAX_BYTES - len(photos_csv_header)
)
exact_photos_path = os.path.join(work_dir, "photos-csv-8mib-boundary.zip")
over_photos_path = os.path.join(work_dir, "photos-csv-over-8mib.zip")
write_bytes(
    exact_photos_path,
    package_with_photos_csv(base_raw, exact_photos_csv),
)
write_bytes(
    over_photos_path,
    package_with_photos_csv(base_raw, exact_photos_csv + b"\n"),
)
exact_validated = run(
    "validate_ledger_package.py",
    ["--input", exact_photos_path],
)
check(
    exact_validated.returncode == 0
    and json_line(exact_validated.stdout)["ok"] is True,
    "photos.csv exact 8 MiB boundary was rejected",
)
over_validated = run(
    "validate_ledger_package.py",
    ["--input", over_photos_path],
)
over_payload = json_line(over_validated.stdout)
check(
    over_validated.returncode == 2
    and any(
        item["code"] == "LEDGER_PKG_ERR:file_too_large"
        for item in over_payload["errors"]
    ),
    "photos.csv above 8 MiB did not return file_too_large",
)

print(
    "unified CLI smoke: inspect/build/validate/verify, layout/version/schema, "
    "no-photo fallback, source-photo rewrite and 8 MiB boundary ok"
)
PY

# 8) SkillHub 变体（复用同一打包构建，只改生成副本 frontmatter；同时生成确定性 ZIP）。
echo "== package_skillhub (ledger-converter)"
SKILLHUB_DIR="$WORK_DIR/skillhub"
SKILLHUB_DIR_2="$WORK_DIR/skillhub-check2"
SKILLHUB_ZIP="$WORK_DIR/rstar-ledger-converter-skillhub.zip"
SKILLHUB_ZIP_2="$WORK_DIR/rstar-ledger-converter-skillhub-check2.zip"
SKILLHUB_UNPACK="$WORK_DIR/skillhub-unpack"
OUTPUT=$("${PY_CMD[@]}" scripts/package_skillhub.py --skill ledger-converter --out "$SKILLHUB_DIR" --zip "$SKILLHUB_ZIP") \
  || fail "package_skillhub 失败"
printf '%s\n' "$OUTPUT"
"${PY_CMD[@]}" scripts/package_skillhub.py --skill ledger-converter --out "$SKILLHUB_DIR_2" --zip "$SKILLHUB_ZIP_2" >/dev/null \
  || fail "package_skillhub 第 2 次失败"
cmp -s "$SKILLHUB_ZIP" "$SKILLHUB_ZIP_2" || fail "SkillHub 两次 ZIP 原始字节不一致（非确定性）"
echo "skillhub zip determinism: ok"
"${PY_CMD[@]}" - "$SKILLHUB_DIR" "$SKILLHUB_DIR_2" "$SKILLHUB_ZIP" "$SKILLHUB_UNPACK" <<'PY' || fail "SkillHub 变体校验失败"
import hashlib, os, sys, zipfile

first, second, zip_path, unpack_dir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub  # noqa: E402

meta = package_skillhub.metadata_for(package_skillhub.load_distribution(), "ledger-converter")
version = package_skillhub.read_version_exact("ledger-converter")
manifest = package_skillhub.load_capabilities()
package_skillhub.validate_metadata("ledger-converter", meta, version)

def tree(root):
    out = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            with open(full, "rb") as handle:
                out[rel] = hashlib.sha256(handle.read()).hexdigest()
    return out

if tree(first) != tree(second):
    print("FAIL: SkillHub 两次输出不一致（非确定性）")
    sys.exit(1)

TOP = "rstar-ledger-converter"
with zipfile.ZipFile(zip_path) as archive:
    names = archive.namelist()
    top_level = set()
    for name in names:
        if "\\" in name or name.startswith("/") or ".." in name.split("/"):
            print("FAIL: unsafe SkillHub zip path")
            sys.exit(1)
        if not name.startswith(TOP + "/"):
            print("FAIL: SkillHub zip top-level entry is not " + TOP + "/")
            sys.exit(1)
        rest = name[len(TOP) + 1 :]
        if rest == "" or rest.endswith("/"):
            print("FAIL: unexpected SkillHub zip directory entry")
            sys.exit(1)
        top_level.add(name.split("/", 1)[0])
    if top_level != {TOP}:
        print("FAIL: SkillHub zip top-level set mismatch")
        sys.exit(1)
    contents = dict((name, archive.read(name)) for name in names)
unpacked_root = os.path.abspath(os.path.join(unpack_dir, TOP))
os.makedirs(unpacked_root, exist_ok=True)
for name, data in contents.items():
    rest = name[len(TOP) + 1 :]
    dest = os.path.join(unpacked_root, *rest.split("/"))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as handle:
        handle.write(data)
if tree(first) != tree(unpacked_root):
    print("FAIL: SkillHub ZIP 解压内容与输出目录不一致")
    sys.exit(1)

for rel in ("LICENSE", "README.md", "QUICKSTART.md", "references/SOURCES.md", "SHA256SUMS"):
    if not os.path.isfile(os.path.join(unpacked_root, *rel.split("/"))):
        print("FAIL: SkillHub 包缺少 " + rel)
        sys.exit(1)

skill_md = open(os.path.join(unpacked_root, "SKILL.md"), encoding="utf-8").read()
fields = package_skillhub.parse_frontmatter_fields(skill_md)
source_md = open(os.path.join("skills", "rstar-ledger-converter", "SKILL.source.md"), encoding="utf-8").read()
source_fields = package_skillhub.parse_frontmatter_fields(source_md)
package_skillhub.validate_skillhub_skill_md("ledger-converter", skill_md, meta, version, manifest)
package_skillhub.validate_source_skill_md("ledger-converter", source_md, manifest, meta, version)
package_skillhub.validate_skillhub_tree(
    unpacked_root,
    skill_key="ledger-converter",
    meta=meta,
    manifest=manifest,
    version=version,
)
for key in ("slug", "version", "displayName"):
    if not isinstance(fields.get(key), str) or not fields[key].strip():
        print("FAIL: SkillHub frontmatter 缺少 " + key)
        sys.exit(1)
if fields["slug"] != meta["slug"] or fields["version"] != version or fields["displayName"] != meta["displayName"]:
    print("FAIL: SkillHub frontmatter 与 skill-distribution.json/VERSION 不一致")
    sys.exit(1)
if not package_skillhub.is_valid_slug(fields["slug"]) or not package_skillhub.is_valid_semver(fields["version"]):
    print("FAIL: SkillHub frontmatter slug/version 格式非法")
    sys.exit(1)
for key in ("name", "description", "compatibility"):
    if fields.get(key) != source_fields.get(key):
        print("FAIL: SkillHub frontmatter 改写了源 " + key)
        sys.exit(1)
for key in ("tags", "license", "homepage"):
    if fields.get(key) != meta[key]:
        print("FAIL: SkillHub frontmatter 可选字段不一致：" + key)
        sys.exit(1)
source_frontmatter = source_md.split("---", 2)[1]
for key in package_skillhub.PLATFORM_FRONTMATTER_KEYS:
    if any(line.split(":", 1)[0].strip() == key for line in source_frontmatter.splitlines() if ":" in line):
        print("FAIL: 仓库源 SKILL.md 不应含平台字段 " + key)
        sys.exit(1)
if open(os.path.join(unpacked_root, "LICENSE"), "rb").read() != open("LICENSE", "rb").read():
    print("FAIL: SkillHub LICENSE 与仓库不一致")
    sys.exit(1)
expected_quick = package_skillhub.adapt_quickstart(
    open("docs/skills/quick-start.md", encoding="utf-8").read(), "ledger-converter"
)
if open(os.path.join(unpacked_root, "QUICKSTART.md"), encoding="utf-8").read() != expected_quick:
    print("FAIL: SkillHub QUICKSTART.md 与源+链接改写不一致")
    sys.exit(1)
package_skillhub.verify_sha256sums(unpacked_root)
package_skillhub.verify_markdown_links(unpacked_root)

def expect_reject(label, mutate):
    bad = dict(meta)
    mutate(bad)
    try:
        package_skillhub.validate_metadata("ledger-converter", bad, version)
    except package_skillhub.SkillHubError:
        return
    print("FAIL: metadata 校验错误接受负例：" + label)
    sys.exit(1)

expect_reject("bad slug", lambda m: m.update({"slug": "Bad_Slug"}))
expect_reject("short slug", lambda m: m.update({"slug": "a"}))
expect_reject("long slug", lambda m: m.update({"slug": "a" * 129}))
expect_reject("slug mismatch", lambda m: m.update({"slug": "other-skill"}))
expect_reject("bad version", lambda m: m.update({"version": "1.0"}))
expect_reject("leading zero version", lambda m: m.update({"version": "01.0.0"}))
expect_reject("version mismatch", lambda m: m.update({"version": "9.9.9"}))
expect_reject("empty displayName", lambda m: m.update({"displayName": " "}))
print("skillhub ledger-converter: ok (zip files=%d, dir files=%d)" % (len(names), len(tree(first))))
PY
"${PY_CMD[@]}" "$SKILLHUB_UNPACK/rstar-ledger-converter/scripts/self_test.py" --root "$SKILLHUB_UNPACK/rstar-ledger-converter" >/dev/null \
  || fail "SkillHub ZIP 解压后 self_test 失败"
echo "skillhub unpacked self_test: ok"

# 8b) SkillHub 实装会跳过无扩展名 LICENSE/VERSION/SHA256SUMS 与 *.sha256：模拟过滤后的
#     安装布局必须仍能自测通过（内置冻结摘要 + SKILL.md frontmatter 版本兜底），坏 md/错摘要仍拒绝。
echo "== skillhub filtered install layout (ledger-converter)"
FILTERED="$WORK_DIR/skillhub-filtered"
cp -R "$SKILLHUB_UNPACK/rstar-ledger-converter" "$FILTERED"
rm -f "$FILTERED/LICENSE" "$FILTERED/VERSION" "$FILTERED/SHA256SUMS" \
  "$FILTERED/references/standard-ledger-v1.sha256" \
  "$FILTERED/references/standard-ledger-v2.sha256" \
  "$FILTERED/references/photo-package-v1.sha256" \
  "$FILTERED/references/photo-package-v2.sha256" \
  "$FILTERED/references/ledger-package-v1.sha256"
FILTERED_OUT=$("${PY_CMD[@]}" "$FILTERED/scripts/self_test.py" --root "$FILTERED") \
  || fail "SkillHub 过滤后安装布局 self_test 失败"
printf '%s\n' "$FILTERED_OUT"
FILTERED_OUT="$FILTERED_OUT" SELF_PACKED_OUT="$SELF_PACKED_OUT" "${PY_CMD[@]}" - <<'PY' || fail "SkillHub 过滤后 self_test 输出与 packed 不一致"
import os, sys

filtered = os.environ["FILTERED_OUT"].strip().splitlines()
packed = os.environ["SELF_PACKED_OUT"].strip().splitlines()
if filtered != packed:
    print("FAIL: filtered SkillHub layout self_test output differs from packed")
    sys.exit(1)
if "self_test (packed): PASS (scripts=18," not in filtered[-1]:
    print("FAIL: unexpected filtered self_test PASS line")
    sys.exit(1)
print("skillhub filtered install layout: PASS (scripts=18, version fallback ok)")
PY
FILTERED="$FILTERED" "${PY_CMD[@]}" - <<'PY' || fail "SkillHub 过滤后 read_skill_version 不是 2.0.0"
import os, sys

sys.dont_write_bytecode = True
root = os.environ["FILTERED"]
sys.path.insert(0, os.path.join(root, "scripts"))
import ledger_common

if ledger_common.read_skill_version() != "2.0.0":
    print("FAIL: filtered read_skill_version=" + ledger_common.read_skill_version())
    sys.exit(1)
PY
echo "skillhub filtered read_skill_version: 2.0.0"

BROKEN_MD="$WORK_DIR/skillhub-filtered-broken-md"
cp -R "$FILTERED" "$BROKEN_MD"
printf 'corrupted\n' >> "$BROKEN_MD/references/standard-ledger-v1.md"
if "${PY_CMD[@]}" "$BROKEN_MD/scripts/self_test.py" --root "$BROKEN_MD" >"$WORK_DIR/filtered-broken-md.out" 2>&1; then
  fail "SkillHub 过滤后损坏 md 未被 self_test 拒绝"
fi
grep -Fq "spec markdown sha256 mismatch" "$WORK_DIR/filtered-broken-md.out" \
  || fail "SkillHub 过滤后损坏 md 负例原因不符：$(cat "$WORK_DIR/filtered-broken-md.out")"
WRONG_SHA="$WORK_DIR/skillhub-filtered-wrong-sha"
cp -R "$FILTERED" "$WRONG_SHA"
printf '0000000000000000000000000000000000000000000000000000000000000000  standard-ledger-v1.md\n' \
  > "$WRONG_SHA/references/standard-ledger-v1.sha256"
if "${PY_CMD[@]}" "$WRONG_SHA/scripts/self_test.py" --root "$WRONG_SHA" >"$WORK_DIR/filtered-wrong-sha.out" 2>&1; then
  fail "SkillHub 过滤后错误 sha 文件未被 self_test 拒绝"
fi
grep -Fq "spec markdown sha256 mismatch" "$WORK_DIR/filtered-wrong-sha.out" \
  || fail "SkillHub 过滤后错误 sha 负例原因不符：$(cat "$WORK_DIR/filtered-wrong-sha.out")"
echo "skillhub filtered negatives: corrupted md and wrong sha rejected"

# 9) 元数据/能力清单/体量预算与 frontmatter 白名单（含负例）
"${PY_CMD[@]}" scripts/package_skillhub.py --check >/dev/null \
  || fail "Skill 元数据/能力清单/体量预算门禁失败"
echo "skill metadata and capabilities: ok"

echo "check-import-skill: PASS"
exit 0
