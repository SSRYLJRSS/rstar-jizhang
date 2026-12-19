#!/usr/bin/env bash
# 账单转换 Skill（standard-ledger-v1）门禁：
# 1) 定位可用 Python 3.8+；
# 2) 检查 docs/import 与 skills/rstar-ledger-converter/references 规范/校验和逐字节一致且为 LF；
# 3) 静态检查 skills/rstar-ledger-converter/**/*.md 相对链接及全部 Python 脚本语法；
# 4) 打包到临时目录并解压，断言顶层目录、必选文件、SHA256SUMS、包内链接与规范 sha256；
# 5) CRLF 规范 md 负例必须被 verify_spec_sha 与 self_test 拒绝；
# 6) 校验模板与合成示例；运行仓库根与解压包内 self_test.py。
set -uo pipefail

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

# 1) 规范副本逐字节一致 + .gitattributes 固定 LF
echo "== spec copy cmp and gitattributes"
tr -d '\r' < .gitattributes | grep -Fxq 'docs/import/** -text' \
  || fail ".gitattributes 缺少 docs/import/** -text"
cmp -s "docs/import/standard-ledger-v1.md" "$SKILL_DIR/references/standard-ledger-v1.md" \
  || fail "references/standard-ledger-v1.md 与 docs/import 副本字节不一致"
cmp -s "docs/import/standard-ledger-v1.sha256" "$SKILL_DIR/references/standard-ledger-v1.sha256" \
  || fail "references/standard-ledger-v1.sha256 与 docs/import 副本字节不一致"
echo "spec copy cmp: ok"

# 2) Markdown 相对链接检查 + Python 语法检查
echo "== markdown links and python syntax"
"${PY_CMD[@]}" - <<'PY' || fail "markdown 链接或 Python 语法检查失败"
import ast, os, re, sys

skill_dir = os.path.join("skills", "rstar-ledger-converter")
violations = []
for dirpath, _dirnames, filenames in os.walk(skill_dir):
    for name in sorted(filenames):
        if not name.endswith(".md"):
            continue
        path = os.path.join(dirpath, name)
        text = open(path, encoding="utf-8").read()
        for match in re.finditer(r"\]\(([^)\s]+)\)", text):
            target = match.group(1)
            if target.startswith(("http://", "https://", "mailto:", "tel:", "#")):
                continue
            if target.startswith("/"):
                violations.append(path.replace(os.sep, "/") + " -> " + target)
                continue
            target_path = target.split("#", 1)[0]
            if not target_path:
                continue
            resolved = os.path.normpath(os.path.join(dirpath, target_path))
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

# 3) 连续打包两次并断言字节 SHA-256 完全一致（确定性打包）
ZIP_FILE="$WORK_DIR/rstar-ledger-converter-skill-v1.zip"
ZIP_FILE_2="$WORK_DIR/rstar-ledger-converter-skill-v1-check2.zip"
UNPACK_DIR="$WORK_DIR/unpack"
echo "== package import skill (determinism check)"
OUTPUT=$("${PY_CMD[@]}" scripts/package_import_skill.py --out "$ZIP_FILE") || fail "打包失败（第 1 次）"
printf '%s\n' "$OUTPUT"
"${PY_CMD[@]}" scripts/package_import_skill.py --out "$ZIP_FILE_2" >/dev/null || fail "打包失败（第 2 次）"
cmp -s "$ZIP_FILE" "$ZIP_FILE_2" || fail "两次打包产物字节不一致（非确定性）"
echo "package determinism: ok"

# 4) 解压并校验 zip 结构、SHA256SUMS、包内链接与规范 sha
echo "== verify zip"
"${PY_CMD[@]}" - "$ZIP_FILE" "$UNPACK_DIR" <<'PY' || fail "zip 校验失败"
import hashlib, os, re, sys, zipfile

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
    "SHA256SUMS",
    "references/standard-ledger-v1.md",
    "references/standard-ledger-v1.sha256",
    "references/source-mappings.md",
    "references/SOURCES.md",
    "templates/standard-ledger-template.csv",
    "examples/sample-ledger.csv",
    "examples/sample-ledger.xlsx",
    "examples/sample-ledger-context.json",
    "test-vectors/validation-cases.json",
    "scripts/ledger_common.py",
    "scripts/validate_ledger_table.py",
    "scripts/csv_xlsx_convert.py",
    "scripts/self_test.py",
]
for rel in required:
    if not os.path.isfile(os.path.join(pkg_root, *rel.split("/"))):
        fail("missing packaged file " + rel)

actual_files = set()
for dirpath, _dirnames, filenames in os.walk(pkg_root):
    for filename in filenames:
        full = os.path.join(dirpath, filename)
        actual_files.add(os.path.relpath(full, pkg_root).replace(os.sep, "/"))

allowed = set(required)
unexpected = sorted(actual_files - allowed)
if unexpected:
    fail("unexpected extra files in package: " + ", ".join(unexpected))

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
for dirpath, _dirnames, filenames in os.walk(pkg_root):
    for filename in sorted(filenames):
        if not filename.endswith(".md"):
            continue
        path = os.path.join(dirpath, filename)
        text = open(path, encoding="utf-8").read()
        for match in re.finditer(r"\]\(([^)\s]+)\)", text):
            target = match.group(1)
            if target.startswith(("http://", "https://", "mailto:", "tel:", "#")):
                continue
            if target.startswith("/"):
                fail("absolute markdown link")
            target_path = target.split("#", 1)[0]
            if not target_path:
                continue
            resolved = os.path.abspath(os.path.join(os.path.dirname(path), target_path))
            if not (resolved == pkg_root or resolved.startswith(pkg_root + os.sep)):
                fail("markdown link escapes package")
            if not os.path.exists(resolved):
                fail("broken markdown link inside package")

sys.path.insert(0, os.path.join(pkg_root, "scripts"))
from ledger_common import verify_spec_sha  # noqa: E402

md_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v1.md"), "rb").read()
sha_bytes = open(os.path.join(pkg_root, "references", "standard-ledger-v1.sha256"), "rb").read()
if b"\r" in md_bytes or b"\r" in sha_bytes:
    fail("packaged spec must use LF line endings")
digest = verify_spec_sha(md_bytes, sha_bytes.decode("utf-8"))
if digest is None:
    fail("packaged spec sha256 mismatch")
print("verify zip: ok (files=%d, spec_sha=%s)" % (len(names), digest))
PY

PACKED_ROOT="$UNPACK_DIR/rstar-ledger-converter"
cmp -s "$PACKED_ROOT/references/standard-ledger-v1.md" "docs/import/standard-ledger-v1.md" \
  || fail "包内规范 md 与 docs/import/standard-ledger-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/standard-ledger-v1.sha256" "docs/import/standard-ledger-v1.sha256" \
  || fail "包内 sha 文件与 docs/import/standard-ledger-v1.sha256 字节不一致"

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
PY
CRLF_OUT=$("${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$WORK_DIR/crlf-root" 2>&1) && \
  fail "CRLF 规范 md 的 self_test 负例意外通过"
printf '%s\n' "$CRLF_OUT" | grep -Fq "spec markdown must use LF" \
  || fail "CRLF 负例退出非零但未报出预期原因（spec markdown must use LF）：$CRLF_OUT"
echo "crlf negative: rejected (LF reason verified)"

# 6) 模板与示例校验
echo "== validate templates and examples"
"${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_ledger_table.py" \
  "$SKILL_DIR/templates/standard-ledger-template.csv" --json >/dev/null \
  || fail "模板校验失败"
for sample in "$SKILL_DIR/examples/sample-ledger.csv" "$SKILL_DIR/examples/sample-ledger.xlsx"; do
  [ -f "$sample" ] || fail "缺少示例 $sample"
  "${PY_CMD[@]}" "$SKILL_DIR/scripts/validate_ledger_table.py" \
    "$sample" --ledger-context "$SKILL_DIR/examples/sample-ledger-context.json" --json >/dev/null \
    || fail "示例校验失败：$sample"
done
echo "templates and examples: ok"

# 7) 自测（仓库根 + 解压包根）
echo "== self_test (repo root)"
"${PY_CMD[@]}" "$SKILL_DIR/scripts/self_test.py" --root . \
  || fail "仓库根 self_test 失败"

echo "== self_test (packed skill root)"
"${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$PACKED_ROOT" \
  || fail "打包后 self_test 失败"

echo "check-import-skill: PASS"
exit 0
