#!/usr/bin/env bash
# 账单转换 Skill 门禁：冻结规范、纯文档源、确定性打包、包内校验与元数据。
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
      PY_CMD=(py -3); break
    fi
  elif command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY_CMD=("$cand"); break
  fi
done
[ "${#PY_CMD[@]}" -gt 0 ] || { echo "FAIL: 未找到可用的 Python 3.8+"; exit 1; }
echo "check-import-skill: python = ${PY_CMD[*]}"

mkdir -p target
WORK_DIR=$(mktemp -d target/rstar-import-skill-check.XXXXXX 2>/dev/null || true)
[ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] || { echo "FAIL: 无法创建临时目录"; exit 1; }
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }

echo "== frozen baseline (docs/import 10 files)"
"${PY_CMD[@]}" - <<'PY' || fail "docs/import 冻结基线被改动"
import hashlib, sys
base = "docs/import/"
FROZEN = {
    "standard-ledger-v1.md": "6776d8b669deb7ba533a8be4fe1dd5de90b055b09524a3097866927e789ef1bc",
    "standard-ledger-v1.sha256": "30cedc764943cc989c3d3b82a3b24296005a2066a097e27ef2be4b5c678edd1b",
    "standard-ledger-v2.md": "1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900",
    "standard-ledger-v2.sha256": "baa37f7e90422a9f104741ee86b3a0fb5499342c765c1497afb2daab80f3b4dd",
    "photo-package-v1.md": "86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7",
    "photo-package-v1.sha256": "1b62aa94f6e76129a153a7bf7263df5a22fa06a410385352ee19563f3621e885",
    "photo-package-v2.md": "d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387",
    "photo-package-v2.sha256": "6c96fb2fa6294491d5c01edfddf52c63a2e487d584c8a56ca501a47b83a7b253",
    "ledger-package-v1.md": "b6f826a974d3ddfa8685af97ceb623932e0bf75c813d61fc4939fc807d842685",
    "ledger-package-v1.sha256": "f53122c31c64b359aae664a53427a4eae43dc22b53dddd7234db47b0228a01f8",
}
for name, expected in sorted(FROZEN.items()):
    rel = base + name
    try:
        actual = hashlib.sha256(open(rel, "rb").read()).hexdigest()
    except OSError:
        print("FAIL: 缺少冻结规范 " + rel); sys.exit(1)
    if actual != expected:
        print("FAIL: " + rel + " 摘要偏离冻结基线"); sys.exit(1)
print("frozen baseline: 10 files ok")
PY

echo "== source shape, budgets, text purity, links"
tr -d '\r' < .gitattributes | grep -Fxq 'docs/import/** -text' \
  || fail ".gitattributes 缺少 docs/import/** -text"
tr -d '\r' < .gitattributes | grep -Fxq 'skills/** -text' \
  || fail ".gitattributes 缺少 skills/** -text"
"${PY_CMD[@]}" - <<'PY' || fail "纯文档源检查失败"
import os, sys
sys.path.insert(0, "scripts")
import package_skillhub

root = "skills/rstar-ledger-converter"
expected = {"VERSION", "SKILL.source.md", "references/format-spec.md"}
actual = {
    os.path.relpath(os.path.join(dp, fn), root).replace(os.sep, "/")
    for dp, _dn, fns in os.walk(root) for fn in fns
}
if actual != expected:
    print("FAIL: source files = " + repr(sorted(actual))); sys.exit(1)
skill = open(os.path.join(root, "SKILL.source.md"), "rb").read()
spec = open(os.path.join(root, "references", "format-spec.md"), "rb").read()
if len(skill.splitlines()) > 140 or len(skill) > 8192:
    print("FAIL: SKILL.source.md exceeds 140 lines or 8 KiB"); sys.exit(1)
if len(spec.splitlines()) > 260:
    print("FAIL: format-spec.md exceeds 260 lines"); sys.exit(1)
for rel in sorted(actual):
    data = open(os.path.join(root, *rel.split("/")), "rb").read()
    if not data or b"\x00" in data:
        print("FAIL: empty or NUL-containing source file: " + rel); sys.exit(1)
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        print("FAIL: non-UTF-8 source file: " + rel); sys.exit(1)
package_skillhub.verify_markdown_links(root)
print("source: 3 files, SKILL %d lines/%d bytes, spec %d lines" % (
    len(skill.splitlines()), len(skill), len(spec.splitlines())))
PY

echo "== deterministic package and no scripts/binaries"
"${PY_CMD[@]}" scripts/package_import_skill.py --out "$WORK_DIR/a.zip" \
  > "$WORK_DIR/package-a.log" || fail "第一次打包失败"
"${PY_CMD[@]}" scripts/package_import_skill.py --out "$WORK_DIR/b.zip" \
  > "$WORK_DIR/package-b.log" || fail "第二次打包失败"
cat "$WORK_DIR/package-a.log"
cmp -s "$WORK_DIR/a.zip" "$WORK_DIR/b.zip" || fail "两次打包字节不一致"
ZIP_SHA=$("${PY_CMD[@]}" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$WORK_DIR/a.zip")
echo "package determinism: ok ($ZIP_SHA)"

"${PY_CMD[@]}" - "$WORK_DIR/a.zip" "$WORK_DIR/unpacked" <<'PY' || fail "ZIP 内容校验失败"
import hashlib, os, sys, zipfile
zip_path, out_dir = sys.argv[1], sys.argv[2]
top = "rstar-ledger-converter/"
expected = {
    top + "VERSION", top + "SKILL.md", top + "LICENSE", top + "QUICKSTART.md",
    top + "README.md", top + "references/format-spec.md",
    top + "references/SOURCES.md", top + "SHA256SUMS",
}
bad_ext = (".py", ".sh", ".js", ".exe", ".dll", ".so", ".zip", ".csv", ".json",
           ".xlsx", ".png", ".jpg", ".jpeg", ".webp")
with zipfile.ZipFile(zip_path) as archive:
    files = sorted(i.filename for i in archive.infolist() if not i.is_dir())
    if files != sorted(expected):
        print("FAIL: unexpected package files: " + repr(files)); sys.exit(1)
    for info in archive.infolist():
        if info.is_dir():
            continue
        data = archive.read(info)
        if not data or b"\x00" in data:
            print("FAIL: empty or NUL-containing package file: " + info.filename); sys.exit(1)
        try:
            data.decode("utf-8")
        except UnicodeDecodeError:
            print("FAIL: non-UTF-8 package file: " + info.filename); sys.exit(1)
        if info.filename.lower().endswith(bad_ext):
            print("FAIL: script or binary residual: " + info.filename); sys.exit(1)
    archive.extractall(out_dir)

root = os.path.join(out_dir, "rstar-ledger-converter")
lines = open(os.path.join(root, "SHA256SUMS"), "r", encoding="utf-8").read().splitlines()
listed = {}
for line in lines:
    digest, sep, rel = line.partition("  ")
    if not sep or len(digest) != 64 or rel in listed:
        print("FAIL: malformed SHA256SUMS"); sys.exit(1)
    listed[rel] = digest
all_files = {
    os.path.relpath(os.path.join(dp, fn), root).replace(os.sep, "/")
    for dp, _dn, fns in os.walk(root) for fn in fns
} - {"SHA256SUMS"}
if set(listed) != all_files:
    print("FAIL: SHA256SUMS file set mismatch"); sys.exit(1)
for rel, expected_digest in listed.items():
    actual = hashlib.sha256(open(os.path.join(root, *rel.split("/")), "rb").read()).hexdigest()
    if actual != expected_digest:
        print("FAIL: SHA256SUMS mismatch: " + rel); sys.exit(1)
print("package files: 8; SHA256SUMS: ok; text only: ok")
PY

"${PY_CMD[@]}" scripts/package_skillhub.py --check || fail "SkillHub 元数据/变体校验失败"
echo "check-import-skill: PASS"
