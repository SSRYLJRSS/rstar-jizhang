#!/usr/bin/env bash
# 规则作者 Skill 门禁：
# 1) 找可执行的 Python 3.8+（python3 / python / py -3，找不到失败）；
# 2) 静态检查 skills/**/*.md 的相对 Markdown 链接存在；
# 3) 打包到临时目录并解压，断言 zip 顶层仅 rstar-rule-author/、规范 md/sha 文件逐字节一致且
#    原始字节 sha256 严格匹配（LF，无 CRLF 规范化）、SHA256SUMS 覆盖且全部匹配、包内 md 链接存在；
# 4) CRLF 规范 md 负例必须被 verify_spec_sha 与 self_test 拒绝；模板可校验；
# 5) 运行仓库根与解压包内 self_test.py，打印规范 sha256 与各 suite 用例数。
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-rule-skill: 不在 git 仓库里"
  exit 2
}
ROOT=$(pwd)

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
echo "check-rule-skill: python = ${PY_CMD[*]} ($("${PY_CMD[@]}" -c 'import sys; print(sys.version.split()[0])'))"

mkdir -p target
WORK_DIR=$(mktemp -d target/rstar-skill-check.XXXXXX 2>/dev/null || true)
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

# 1) 静态检查 skills/**/*.md 的相对链接。
echo "== skill markdown links"
"${PY_CMD[@]}" - <<'PY' || fail "skills/**/*.md 存在无法解析的相对链接"
import os, re, sys

root = os.getcwd()
violations = []
for dirpath, _dirnames, filenames in os.walk("skills"):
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
print("skills markdown links: ok")
PY

# 2) 打包到临时目录。
ZIP_FILE="$WORK_DIR/rstar-rule-author-skill-v1.zip"
UNPACK_DIR="$WORK_DIR/unpack"
echo "== package rule skill"
OUTPUT=$("${PY_CMD[@]}" scripts/package_rule_skill.py --out "$ZIP_FILE") || fail "打包失败"
printf '%s\n' "$OUTPUT"

# 3) 解压并校验 zip 结构、SHA256SUMS、包内链接与规范 sha。
echo "== verify zip"
"${PY_CMD[@]}" - "$ZIP_FILE" "$UNPACK_DIR" <<'PY' || fail "zip 校验失败"
import hashlib, os, re, sys, zipfile

zip_path, unpack_dir = sys.argv[1], sys.argv[2]
TOP = "rstar-rule-author"

def fail(code):
    print("FAIL: " + code)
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
    if rest == "" or "/" in rest and rest.endswith("/"):
        fail("unexpected directory entry")
    top_level.add(name.split("/", 1)[0])
if top_level != {TOP}:
    fail("zip top-level set mismatch")

os.makedirs(unpack_dir, exist_ok=True)
pkg_root = os.path.abspath(os.path.join(unpack_dir, TOP))
with zipfile.ZipFile(zip_path) as archive:
    contents = dict((name, archive.read(name)) for name in names)
for name in names:
    rest = name[len(TOP) + 1 :]
    dest = os.path.join(pkg_root, *rest.split("/"))
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, "wb") as dst:
        dst.write(contents[name])

required = [
    "SKILL.md",
    "VERSION",
    "SHA256SUMS",
    "references/rule-pack-v1.md",
    "references/rule-pack-v1.sha256",
    "references/SOURCES.md",
    "references/authoring-tutorial.md",
    "references/evidence-collection.md",
    "references/publishing-and-updates.md",
    "references/troubleshooting.md",
    "examples/minimal.json",
    "examples/multi-version.json",
    "test-vectors/validation-cases.json",
    "test-vectors/simulate-cases.json",
    "test-vectors/override-cases.json",
    "scripts/validate_rule_pack.py",
    "scripts/simulate_rule_pack.py",
    "scripts/self_test.py",
    "scripts/rule_common.py",
    "scripts/rule_validate.py",
    "scripts/rule_sim.py",
    "templates/minimal.json",
    "templates/multi-version.json",
]
for rel in required:
    if not os.path.isfile(os.path.join(pkg_root, *rel.split("/"))):
        fail("missing packaged file " + rel)

# SHA256SUMS covers every file except itself.
actual_files = set()
for dirpath, _dirnames, filenames in os.walk(pkg_root):
    for filename in filenames:
        full = os.path.join(dirpath, filename)
        rel = os.path.relpath(full, pkg_root).replace(os.sep, "/")
        actual_files.add(rel)
sums_path = os.path.join(pkg_root, "SHA256SUMS")
entries = {}
with open(sums_path, encoding="utf-8") as handle:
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
expected = actual_files - {"SHA256SUMS"}
if set(entries.keys()) != expected:
    fail("SHA256SUMS file set mismatch")
for rel, digest in entries.items():
    full = os.path.join(pkg_root, *rel.split("/"))
    with open(full, "rb") as handle:
        actual = hashlib.sha256(handle.read()).hexdigest()
    if actual != digest:
        fail("SHA256SUMS digest mismatch for " + rel)

# Package markdown links all resolve inside the package.
for dirpath, _dirnames, filenames in os.walk(pkg_root):
    for filename in sorted(filenames):
        if not filename.endswith(".md"):
            continue
        path = os.path.join(dirpath, filename)
        text = open(path, encoding="utf-8").read()
        rel_doc = os.path.relpath(path, pkg_root).replace(os.sep, "/")
        for match in re.finditer(r"\]\(([^)\s]+)\)", text):
            target = match.group(1)
            if target.startswith(("http://", "https://", "mailto:", "tel:", "#")):
                continue
            if target.startswith("/"):
                fail("absolute markdown link in " + rel_doc)
            target_path = target.split("#", 1)[0]
            if not target_path:
                continue
            resolved = os.path.abspath(os.path.join(os.path.dirname(path), target_path))
            if not (resolved == pkg_root or resolved.startswith(pkg_root + os.sep)):
                fail("markdown link escapes package in " + rel_doc)
            if not os.path.exists(resolved):
                fail("broken markdown link in " + rel_doc + ": " + target)

# Spec checksum verification: raw md bytes must match the sha file exactly.
sys.path.insert(0, os.path.join(pkg_root, "scripts"))
from rule_common import verify_spec_sha  # noqa: E402

with open(os.path.join(pkg_root, "references", "rule-pack-v1.md"), "rb") as handle:
    md_bytes = handle.read()
with open(os.path.join(pkg_root, "references", "rule-pack-v1.sha256"), "rb") as handle:
    sha_bytes = handle.read()
if b"\r" in md_bytes or b"\r" in sha_bytes:
    fail("packaged rule-pack-v1.md/.sha256 must use LF line endings")
sha_text = sha_bytes.decode("utf-8")
raw_digest = hashlib.sha256(md_bytes).hexdigest()
digest = verify_spec_sha(md_bytes, sha_text)
if digest is None or raw_digest != digest:
    fail("packaged rule-pack-v1.md SHA-256 mismatch")
zip_digest = hashlib.sha256(open(zip_path, "rb").read()).hexdigest()
print("rule-pack-v1.md sha256: " + digest)
print("zip sha256: " + zip_digest)
print("zip files: " + str(len(names)))
PY

PACKED_ROOT="$UNPACK_DIR/rstar-rule-author"

# 4) Byte-identical spec md and sha file.
cmp -s "$PACKED_ROOT/references/rule-pack-v1.md" "docs/rules/rule-pack-v1.md" \
  || fail "包内规范 md 与 docs/rules/rule-pack-v1.md 字节不一致"
cmp -s "$PACKED_ROOT/references/rule-pack-v1.sha256" "docs/rules/rule-pack-v1.sha256" \
  || fail "包内 sha 文件与 docs/rules/rule-pack-v1.sha256 字节不一致"
echo "cmp: references/rule-pack-v1.md and .sha256 byte-identical to repo"

# 4b) CRLF negative: CRLF→LF digest fallback must not exist.
echo "== crlf negative check"
"${PY_CMD[@]}" - "$WORK_DIR/crlf-root" <<'PY' || fail "CRLF 规范 md 负例未被拒绝"
import os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join("skills", "rstar-rule-author", "scripts"))
from rule_common import verify_spec_sha

crlf_root = sys.argv[1]
with open(os.path.join("docs", "rules", "rule-pack-v1.md"), "rb") as handle:
    md = handle.read()
with open(os.path.join("docs", "rules", "rule-pack-v1.sha256"), "rb") as handle:
    sha_bytes = handle.read()
if b"\r" in md or b"\r" in sha_bytes:
    print("FAIL: repository rule-pack-v1.md/.sha256 must use LF")
    sys.exit(1)
sha = sha_bytes.decode("utf-8")
crlf = md.replace(b"\n", b"\r\n")
if verify_spec_sha(crlf, sha) is not None:
    print("FAIL: verify_spec_sha accepted CRLF spec md")
    sys.exit(1)
refs = os.path.join(crlf_root, "references")
os.makedirs(refs)
with open(os.path.join(refs, "rule-pack-v1.md"), "wb") as handle:
    handle.write(crlf)
with open(os.path.join(refs, "rule-pack-v1.sha256"), "wb") as handle:
    handle.write(sha_bytes)
PY
if "${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$WORK_DIR/crlf-root" >/dev/null 2>&1; then
  fail "CRLF 规范 md 的 self_test 负例意外通过"
fi
echo "crlf negative: rejected"

# 5) Templates validate.
echo "== validate templates"
for tpl in skills/rstar-rule-author/templates/*.json; do
  [ -f "$tpl" ] || fail "缺少模板 $tpl"
  "${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py \
    "$tpl" --json >/dev/null \
    || fail "模板校验失败：$tpl"
done
echo "templates: ok"

# 6) Self-test: repo root and unpacked package root.
echo "== self_test (repo root)"
"${PY_CMD[@]}" skills/rstar-rule-author/scripts/self_test.py --root . \
  || fail "仓库根 self_test 失败"

echo "== self_test (packed skill root)"
"${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$PACKED_ROOT" \
  || fail "打包后 self_test 失败"

echo "check-rule-skill: PASS"
exit 0
