#!/usr/bin/env bash
# 规则作者 Skill 门禁：
# 1) 找可执行的 Python 3.8+（python3 / python / py -3，找不到失败）；
# 2) 先按固定不可变清单断言 docs/rules/** 全部冻结文件摘要，再做后续 cmp/打包检查；
# 3) 静态检查 skills/**/*.md 的相对 Markdown 链接（内联/尖括号/引用式定义/URL 编码）；
# 4) 连续打包两次断言 zip 原始字节确定；用临时嵌套文件/符号链接验证递归复制与拒绝特殊项；
# 5) 解压后断言 zip 顶层、全量源/包字节对应（仅已知链接改写）、不允许额外文件、SHA256SUMS、
#    包内链接与规范 sha256（LF，无 CRLF 规范化）、文件集合负例；
#    包内只含 UTF-8 文本（无 keystore/二进制/SKILL.source.md），共享 SkillHub 合规检查通过；
# 6) package_skillhub.py 生成确定性目录与 ZIP：两次 ZIP 原始字节 cmp、解压后校验
#    frontmatter/必填字段/版本/SHA256SUMS/包内链接/self_test、metadata 负例；
# 7) CRLF 规范 md 负例必须被 verify_spec_sha 与 self_test 拒绝；模板可校验；运行仓库根与解包内 self_test。
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1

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

SKILL_DIR="skills/rstar-rule-author"
VERSION_FILE="$SKILL_DIR/VERSION"
[ -f "$VERSION_FILE" ] || fail "缺少 $VERSION_FILE"
SKILL_VERSION=$(tr -d '\r\n' < "$VERSION_FILE")
printf '%s\n' "$SKILL_VERSION" | grep -Eqx '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)' \
  || fail "VERSION 不是 SemVer MAJOR.MINOR.PATCH：$SKILL_VERSION"

# 1) 冻结基线：固定清单不来自可同时改动的工作树文件。
echo "== frozen baseline (docs/rules/**)"
"${PY_CMD[@]}" - <<'PY' || fail "docs/rules 冻结基线被改动"
import hashlib, os, sys

FROZEN = {
    "CHANGELOG.md": "a62f1162772ce11152e974232e98d9070e2513e73ae805e08425ebae89f85d43",
    "README.md": "6c1deab7b16b18193906c0958e4c6847afbdc7db9199654df798b329e9fcc9ec",
    "rule-pack-v1.md": "ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b",
    "rule-pack-v1.sha256": "bc5f3743aa88cd745c7c225f707d4419b5f891cd5c6f54b0608cf7ee213976e6",
    "examples/minimal.json": "955faba14fedb38f14449f9f3076c2e961ad93b20d2862d563e4a5d60906e4b3",
    "examples/multi-version.json": "d61e0a74deb86f844c4a12efd396f2323720c320e6c335d8a7f6d8f5e5eaf641",
    "test-vectors/override-cases.json": "adc62389e26edeef134094369cfb8536fd2bdc6a667162721682dcbf0cbd0f59",
    "test-vectors/simulate-cases.json": "879aa8d06833a5e0f37f6a5bf1998e3cad7d71e72ebdda39d77182eb94a875c3",
    "test-vectors/validation-cases.json": "53b015dc8679258ccc65cd39f5c92996b8fad7e0786dcbac4ebe742c2838850f",
    # V2-0/V2-1/V2-2 I0 rule-pack-v2 frozen baseline (9 v1 entries above unchanged)
    "v2/README.md": "11e8648d226b650a34d67c0d5a15a4252adec82885f1f9c9c3bea0fc0cf075a0",
    "v2/rule-pack-v2.md": "53044f32a9068148c474cffe6ec5a1dd1256f8c4a3746a7a61794d711903e87d",
    "v2/rule-pack-v2.sha256": "b98ce7930c2968c24c3a8ce432090b308479ec0d56f5e3d8f138dd751bf05e78",
    "v2/examples/full-features.json": "1c594f11333659f4680353d351e3539eb989827ea835ef016670030c06c70858",
    "v2/examples/minimal.json": "1dcf74b00572ac583296ec196a5ca18ed087446a89730b486c2697ad84e10603",
    "v2/references/category-expense-default.md": "8db990c239524ae5489b39b5557bdf9f8c6f055d71029dba1871c2d4693803b6",
    "v2/test-vectors/README.md": "9ae0322fcccd3be9c61edb25cb44cd853ca27b97092e55cde0e92661aa35a4b7",
    "v2/test-vectors/schema-cases.skeleton.json": "0ab9871968e4272ab5c68d666971bf6c789f5513460b6e4866a01bd859a92f07",
    "v2/test-vectors/simulate-cases.json": "20449bb962cf7df98dd6a02fa7429a8915b0a293a247bfa7682388df7ba2021a",
    "v2/test-vectors/validation-cases.json": "51e803e3be486c039f50f6700ab719bd2bbf15ddaf8831732b1f528a45e30fb2",
    "v2/test-vectors/p1-package-spec-cases.json": "9a1d5a8a5ccd6e96ac6fe9d21f765bc046659ba81e0f0ca4a14fe3c094f02302",
}

if len(FROZEN) != 20:
    print("FAIL: docs/rules 冻结基线条目数应为 20，实际 %d" % len(FROZEN))
    sys.exit(1)
if sum(1 for rel in FROZEN if not rel.startswith("v2/")) != 9:
    print("FAIL: docs/rules 冻结基线须保持 9 个 v1 条目")
    sys.exit(1)

actual = {}
for dirpath, dirnames, filenames in os.walk("docs/rules"):
    dirnames.sort()
    for name in sorted(filenames):
        full = os.path.join(dirpath, name)
        rel = os.path.relpath(full, "docs/rules").replace(os.sep, "/")
        with open(full, "rb") as handle:
            actual[rel] = hashlib.sha256(handle.read()).hexdigest()
if set(actual) != set(FROZEN):
    extra = sorted(set(actual) - set(FROZEN))
    missing = sorted(set(FROZEN) - set(actual))
    print("FAIL: docs/rules 文件集合偏离冻结基线; extra=%s missing=%s" % (extra, missing))
    sys.exit(1)
for rel, expected in sorted(FROZEN.items()):
    if actual[rel] != expected:
        print("FAIL: docs/rules/" + rel + " 摘要偏离冻结基线")
        sys.exit(1)
print("frozen baseline: %d files ok (v1=9, v2=%d)" % (len(FROZEN), len(FROZEN) - 9))
PY

# 1b) 合成测试 keystore 只以 base64 文本随包；解码字节必须与原文件一致。
echo "== synthetic keystore text source"
"${PY_CMD[@]}" - "$SKILL_DIR" <<'PY' || fail "规则作者合成 keystore 文本来源校验失败"
import hashlib, importlib.util, os, sys

skill_dir = sys.argv[1]
legacy = os.path.join(
    skill_dir, "fixtures", "android-rstar-skill-lab", "lab-debug.keystore"
)
if os.path.lexists(legacy):
    print("FAIL: lab-debug.keystore binary must not be present: " + legacy)
    sys.exit(1)
script_path = os.path.join(
    skill_dir, "fixtures", "android-rstar-skill-lab", "build_apk.py"
)
if not os.path.isfile(script_path):
    print("FAIL: build_apk.py missing")
    sys.exit(1)
spec = importlib.util.spec_from_file_location("rstar_lab_build_apk_check", script_path)
if spec is None or spec.loader is None:
    print("FAIL: cannot load build_apk.py")
    sys.exit(1)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
try:
    data = module.decode_keystore_bytes()
except module.BuildError as exc:
    print("FAIL: embedded keystore decode failed: " + str(exc))
    sys.exit(1)
expected_sha = "0bbe5127d7c45c0beadcdf3b28fbcdae0d8cd3167e4fb439d3587f7ef258bbf9"
if len(data) != 2674 or hashlib.sha256(data).hexdigest() != expected_sha:
    print("FAIL: embedded keystore size/sha256 mismatch")
    sys.exit(1)
encoded = module.KEYSTORE_BASE64
corrupted = ("A" if encoded[0] != "A" else "B") + encoded[1:]
try:
    module.decode_keystore_base64(corrupted)
except module.BuildError:
    pass
else:
    print("FAIL: corrupted keystore base64 was not rejected")
    sys.exit(1)
print("synthetic keystore: text-only source, 2674 bytes sha256 ok, corrupted rejected")
PY

# 2) 静态检查 skills/**/*.md 的相对链接。
echo "== skill markdown links"
"${PY_CMD[@]}" - <<'PY' || fail "skills/**/*.md 存在无法解析的相对链接"
import os, sys, urllib.parse

sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub

violations = []
for dirpath, _dirnames, filenames in os.walk("skills"):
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
print("skills markdown links: ok")
PY

# 2b) 首启/排障文档断言（精确 lint/自测输出、无续行命令、链接与无截图）。
echo "== onboarding and troubleshooting docs"
"${PY_CMD[@]}" - <<'PY' || fail "首启/排障文档断言失败"
import os, sys

sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub

skill_md = open("skills/rstar-rule-author/SKILL.source.md", encoding="utf-8").read()
onboarding = open("skills/rstar-rule-author/references/onboarding.md", encoding="utf-8").read()
troubleshooting = open("skills/rstar-rule-author/references/troubleshooting.md", encoding="utf-8").read()
tutorial = open("skills/rstar-rule-author/references/authoring-tutorial.md", encoding="utf-8").read()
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
require("QUICKSTART.md" in onboarding, "onboarding.md must explain packaged QUICKSTART.md")
for snippet in (
    "validate_rule_pack.py",
    "self_test.py --root .",
    "collect_evidence.py",
    "verify_rule_evidence.py",
    "emulator -avd RstarSkillLab",
    "adb emu kill",
    "package_rule_skill.py",
    "work/raw-evidence",
    '"branches":50',
    '{"ok":true,"warnings":[]}',
    "没有 `PASS` 行",
):
    require(snippet in onboarding, "onboarding.md missing: " + snippet)
require("self_test (repo): PASS" not in onboarding, "onboarding.md must not claim nonexistent self_test PASS")
require("self_test (packed): PASS" not in onboarding, "onboarding.md must not claim nonexistent self_test PASS")
for snippet in ('{"ok":true,"warnings":[]}', '"branches":50', "没有 `PASS`"):
    require(snippet in troubleshooting, "troubleshooting.md missing: " + snippet)
require('{"ok":true,"warnings":[]}' in quick, "quick-start.md missing exact lint output")
for rel in (
    "skills/rstar-rule-author/SKILL.source.md",
    "skills/rstar-rule-author/references/onboarding.md",
    "skills/rstar-rule-author/references/troubleshooting.md",
    "skills/rstar-rule-author/references/authoring-tutorial.md",
    "docs/skills/quick-start.md",
):
    text = open(rel, encoding="utf-8").read()
    require(
        not any(line.rstrip().endswith("\\") for line in text.splitlines()),
        rel + " contains POSIX backslash line continuation",
    )
print("onboarding and troubleshooting docs: ok")
PY

# 2) 打包到临时目录（连续两次验证确定性）。
ZIP_FILE="$WORK_DIR/rstar-rule-author-skill-$SKILL_VERSION.zip"
ZIP_FILE_2="$WORK_DIR/rstar-rule-author-skill-$SKILL_VERSION-check2.zip"
UNPACK_DIR="$WORK_DIR/unpack"
echo "== package rule skill (determinism check)"
OUTPUT=$("${PY_CMD[@]}" scripts/package_rule_skill.py --out "$ZIP_FILE") || fail "打包失败"
printf '%s\n' "$OUTPUT"
"${PY_CMD[@]}" scripts/package_rule_skill.py --out "$ZIP_FILE_2" >/dev/null || fail "打包失败（第 2 次）"
cmp -s "$ZIP_FILE" "$ZIP_FILE_2" || fail "两次打包产物字节不一致（非确定性）"
echo "package determinism: ok"
"${PY_CMD[@]}" - "$SKILL_VERSION" <<'PY' || fail "默认 zip 文件名未按 VERSION 生成"
import os, sys
sys.path.insert(0, "scripts")
import package_rule_skill

expected = "dist/rstar-rule-author-skill-" + sys.argv[1] + ".zip"
actual = package_rule_skill.default_out_rel(sys.argv[1]).replace(os.sep, "/")
if actual != expected:
    print("FAIL: " + actual + " != " + expected)
    sys.exit(1)
print("default zip name: " + actual)
PY

# 3) 递归复制与特殊文件负例（临时副本，不改仓库）。
echo "== recursive copy and symlink negative"
"${PY_CMD[@]}" - "$WORK_DIR" <<'PY' || fail "递归复制/符号链接负例失败"
import hashlib, os, shutil, stat, sys

work_dir = sys.argv[1]
sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_rule_skill as packager
import package_skillhub

tmp_skill = os.path.join(work_dir, "nested-skill-src")
shutil.copytree("skills/rstar-rule-author", tmp_skill)
nested_dir = os.path.join(tmp_skill, "templates", "nested", "deep")
os.makedirs(nested_dir)
nested_rel = "templates/nested/deep/extra.txt"
with open(os.path.join(nested_dir, "extra.txt"), "wb") as handle:
    handle.write(b"nested-rule-fixture\n")

# Deep markdown links must be rewritten relative to the file's own package
# directory (references/sub/deep), not the references/ root.
deep_md = os.path.join(tmp_skill, "references", "sub", "deep", "guide.md")
os.makedirs(os.path.dirname(deep_md))
deep_source = (
    "# Deep guide\n\n"
    "- spec: [rule-pack](../../../../../docs/rules/rule-pack-v1.md#rules)\n"
    "- sha: [checksum](../../../../../docs/rules/rule-pack-v1.sha256)\n"
    "- example: [minimal](../../../../../docs/rules/examples/minimal.json)\n"
    "- vector: [validation](../../../../../docs/rules/test-vectors/validation-cases.json)\n"
)
deep_expected = (
    "# Deep guide\n\n"
    "- spec: [rule-pack](../../rule-pack-v1.md#rules)\n"
    "- sha: [checksum](../../rule-pack-v1.sha256)\n"
    "- example: [minimal](../../../examples/minimal.json)\n"
    "- vector: [validation](../../../test-vectors/validation-cases.json)\n"
)
with open(deep_md, "w", encoding="utf-8", newline="\n") as handle:
    handle.write(deep_source)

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
if open(nested_packaged, "rb").read() != b"nested-rule-fixture\n":
    print("FAIL: nested file bytes changed")
    sys.exit(1)
sums = open(os.path.join(root, "SHA256SUMS"), encoding="utf-8").read().splitlines()
expected_line = hashlib.sha256(b"nested-rule-fixture\n").hexdigest() + "  " + nested_rel
if expected_line not in sums:
    print("FAIL: nested file missing from SHA256SUMS")
    sys.exit(1)

deep_packaged = os.path.join(root, "references", "sub", "deep", "guide.md")
if not os.path.isfile(deep_packaged):
    print("FAIL: nested markdown missing from package")
    sys.exit(1)
with open(deep_packaged, encoding="utf-8") as handle:
    deep_actual = handle.read()
if deep_actual != deep_expected:
    print("FAIL: nested markdown links were not rewritten against its package directory")
    print(deep_actual)
    sys.exit(1)
package_skillhub.verify_markdown_links(root)

# Negative: the pre-fix rewrite (targets relative to references/ root) must be
# rejected when the file actually lives in references/sub/deep.
bad_root = os.path.join(work_dir, "nested-md-broken")
shutil.copytree(root, bad_root)
bad_md = os.path.join(bad_root, "references", "sub", "deep", "guide.md")
with open(bad_md, "w", encoding="utf-8", newline="\n") as handle:
    handle.write(
        deep_source.replace(
            "../../../../../docs/rules/rule-pack-v1.md#rules",
            "rule-pack-v1.md#rules",
        )
    )
try:
    package_skillhub.verify_markdown_links(bad_root)
except package_skillhub.SkillHubError:
    pass
else:
    print("FAIL: broken nested markdown link was not rejected")
    sys.exit(1)

# Negative: unsupported docs/rules targets in nested markdown are rejected.
try:
    packager.rewrite_links(
        "[x](../../../../../docs/rules/unknown.md)", "references/sub/deep/guide.md"
    )
except packager.PackageError:
    pass
else:
    print("FAIL: unsupported nested docs/rules target was not rejected")
    sys.exit(1)
print("nested markdown: links rewritten by package directory; broken/unsupported rejected")

link_src = os.path.join(tmp_skill, "templates", "link-probe.txt")
link_target = os.path.join(tmp_skill, "templates", "minimal.json")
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

# 4) 解压并校验 zip 结构、SHA256SUMS、包内链接与规范 sha。
echo "== verify zip"
"${PY_CMD[@]}" - "$ZIP_FILE" "$UNPACK_DIR" <<'PY' || fail "zip 校验失败"
import hashlib, os, posixpath, re, shutil, sys, zipfile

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
    "LICENSE",
    "README.md",
    "QUICKSTART.md",
    "SHA256SUMS",
    "references/rule-pack-v1.md",
    "references/rule-pack-v1.sha256",
    "references/SOURCES.md",
    "references/authoring-tutorial.md",
    "references/evidence-collection.md",
    "references/publishing-and-updates.md",
    "references/onboarding.md",
    "references/troubleshooting.md",
    "references/v2-authoring-guide.md",
    "references/v2-fields-quick-reference.md",
    "examples/minimal.json",
    "examples/multi-version.json",
    "test-vectors/validation-cases.json",
    "test-vectors/simulate-cases.json",
    "test-vectors/override-cases.json",
    "v2/rule-pack-v2.md",
    "v2/rule-pack-v2.sha256",
    "v2/examples/minimal.json",
    "v2/examples/full-features.json",
    "v2/references/category-expense-default.md",
    "v2/test-vectors/README.md",
    "v2/test-vectors/schema-cases.skeleton.json",
    "v2/test-vectors/simulate-cases.json",
    "v2/test-vectors/validation-cases.json",
    "scripts/validate_rule_pack.py",
    "scripts/simulate_rule_pack.py",
    "scripts/self_test.py",
    "scripts/rule_common.py",
    "scripts/rule_validate.py",
    "scripts/rule_sim.py",
    "scripts/collect_evidence.py",
    "scripts/verify_rule_evidence.py",
    "scripts/evidence_lab.py",
    "templates/minimal.json",
    "templates/multi-version.json",
    "templates/v2-minimal.json",
    "templates/v2-full-featured.json",
    "fixtures/v2/minimal-a11y.case.json",
    "fixtures/v2/full-standalone-amount.case.json",
    "fixtures/android-rstar-skill-lab/README.md",
    "fixtures/android-rstar-skill-lab/scenarios.v1.json",
    "fixtures/android-rstar-skill-lab/rules/lab-pack.json",
    "fixtures/android-rstar-skill-lab/build_apk.py",
    "fixtures/android-rstar-skill-lab/app/src/main/AndroidManifest.xml",
    "fixtures/android-rstar-skill-lab/app/src/main/java/com/rstar/skillfixture/PaySuccessActivity.java",
    "fixtures/android-rstar-skill-lab/app/src/main/java/com/rstar/skillfixture/NoticeDemoActivity.java",
    "fixtures/android-rstar-skill-lab/app/src/main/java/com/rstar/skillfixture/OcrDemoActivity.java",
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

def expected_rewrite_links(text, package_rel_path):
    # Independent implementation of the only allowed markdown mutation:
    # repo docs/rules links -> package-local relative links. Targets are
    # computed from the output file's own package directory so nested
    # markdown gets the right depth. Any other change (or unsupported
    # docs/rules target) fails the byte comparison.
    md_dir = posixpath.dirname(package_rel_path.replace(os.sep, "/"))
    out = []
    index = 0
    while True:
        pos = text.find("](../../", index)
        if pos < 0:
            out.append(text[index:])
            break
        close = text.find(")", pos + 1)
        if close < 0:
            raise PackageMismatch("unterminated markdown link in source")
        target = text[pos + 2 : close]
        probe = 0
        while target[probe : probe + 3] == "../":
            probe += 3
        if probe == 0 or not target[probe:].startswith("docs/rules/"):
            out.append(text[index : close + 1])
            index = close + 1
            continue
        rest = target[probe + len("docs/rules/") :]
        fragment = ""
        if "#" in rest:
            rest, frag = rest.split("#", 1)
            fragment = "#" + frag
        if rest in ("rule-pack-v1.md", "rule-pack-v1.sha256"):
            dest = "references/" + rest
        elif rest.startswith("v2/"):
            dest = rest
        elif rest.startswith("examples/") or rest.startswith("test-vectors/"):
            dest = rest
        else:
            raise PackageMismatch("unsupported docs/rules link target in source: " + rest)
        new_target = posixpath.relpath(dest, md_dir or ".") + fragment
        out.append(text[index:pos])
        out.append("](" + new_target + ")")
        index = close + 1
    return "".join(out)

def expected_rule_package_files():
    expected = {}
    collect_tree(
        "skills/rstar-rule-author/references",
        "references/",
        expected,
        transform=lambda text, rel: expected_rewrite_links(text, "references/" + rel),
    )
    collect_tree("skills/rstar-rule-author/scripts", "scripts/", expected)
    collect_tree("skills/rstar-rule-author/templates", "templates/", expected)
    collect_tree("skills/rstar-rule-author/fixtures", "fixtures/", expected)
    collect_tree("docs/rules/examples", "examples/", expected)
    collect_tree("docs/rules/test-vectors", "test-vectors/", expected)
    collect_tree("docs/rules/v2/examples", "v2/examples/", expected)
    collect_tree("docs/rules/v2/test-vectors", "v2/test-vectors/", expected)
    collect_tree("docs/rules/v2/references", "v2/references/", expected)
    expected["references/rule-pack-v1.md"] = open("docs/rules/rule-pack-v1.md", "rb").read()
    expected["references/rule-pack-v1.sha256"] = open("docs/rules/rule-pack-v1.sha256", "rb").read()
    expected["v2/rule-pack-v2.md"] = open("docs/rules/v2/rule-pack-v2.md", "rb").read()
    expected["v2/rule-pack-v2.sha256"] = open("docs/rules/v2/rule-pack-v2.sha256", "rb").read()
    expected["VERSION"] = open("skills/rstar-rule-author/VERSION", "rb").read()
    expected["LICENSE"] = open("LICENSE", "rb").read()
    skill_md = open("skills/rstar-rule-author/SKILL.source.md", encoding="utf-8").read()
    expected["SKILL.md"] = expected_rewrite_links(skill_md, "SKILL.md").encode("utf-8")
    try:
        quick = package_skillhub.adapt_quickstart(
            open("docs/skills/quick-start.md", encoding="utf-8").read(), "rule-author"
        )
    except package_skillhub.SkillHubError as exc:
        raise PackageMismatch("quick-start link adaptation failed: " + str(exc))
    expected["QUICKSTART.md"] = quick.encode("utf-8")
    return expected

def verify_package_contents(root):
    expected = expected_rule_package_files()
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

try:
    verify_package_contents(pkg_root)
except (PackageMismatch, package_skillhub.SkillHubError) as exc:
    fail(str(exc))
try:
    package_skillhub.validate_skillhub_tree(pkg_root, require_frontmatter=False)
except package_skillhub.SkillHubError as exc:
    fail("包内文本/禁止文件合规检查失败：" + str(exc))

compliance_neg = os.path.join(unpack_dir, "compliance-negative")
if os.path.isdir(compliance_neg):
    shutil.rmtree(compliance_neg)
shutil.copytree(pkg_root, compliance_neg)
for neg_kind, neg_rel, neg_bytes in (
    ("keystore", "fixtures/probe.keystore", b"not-a-real-key\n"),
    ("binary-ext", "scripts/probe.zip", b"PK\x03\x04text-lookalike\n"),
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
tampered = os.path.join(neg_root, "templates", "minimal.json")
with open(tampered, "ab") as handle:
    handle.write(b" ")
try:
    verify_package_contents(neg_root)
except PackageMismatch:
    print("negative package content: extra file and modified file rejected")
else:
    fail("negative modified file in package was not rejected")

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
try:
    package_skillhub.verify_markdown_links(pkg_root)
except package_skillhub.SkillHubError as exc:
    fail(str(exc))

# Spec checksum verification: raw md bytes must match the sha file exactly.
sys.path.insert(0, os.path.join(pkg_root, "scripts"))
from rule_common import verify_spec_sha, verify_spec_sha_named  # noqa: E402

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
with open(os.path.join(pkg_root, "v2", "rule-pack-v2.md"), "rb") as handle:
    v2_md_bytes = handle.read()
with open(os.path.join(pkg_root, "v2", "rule-pack-v2.sha256"), "rb") as handle:
    v2_sha_bytes = handle.read()
if b"\r" in v2_md_bytes or b"\r" in v2_sha_bytes:
    fail("packaged v2/rule-pack-v2.md/.sha256 must use LF line endings")
v2_sha_text = v2_sha_bytes.decode("utf-8")
v2_raw_digest = hashlib.sha256(v2_md_bytes).hexdigest()
v2_digest = verify_spec_sha_named(v2_md_bytes, v2_sha_text, "rule-pack-v2.md")
if v2_digest is None or v2_raw_digest != v2_digest:
    fail("packaged v2/rule-pack-v2.md SHA-256 mismatch")
zip_digest = hashlib.sha256(open(zip_path, "rb").read()).hexdigest()
print("rule-pack-v1.md sha256: " + digest)
print("rule-pack-v2.md sha256: " + v2_digest)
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
cmp -s "$PACKED_ROOT/v2/rule-pack-v2.md" "docs/rules/v2/rule-pack-v2.md" \
  || fail "包内 v2 规范 md 与 docs/rules/v2/rule-pack-v2.md 字节不一致"
cmp -s "$PACKED_ROOT/v2/rule-pack-v2.sha256" "docs/rules/v2/rule-pack-v2.sha256" \
  || fail "包内 v2 sha 文件与 docs/rules/v2/rule-pack-v2.sha256 字节不一致"
echo "cmp: v2/rule-pack-v2.md and .sha256 byte-identical to repo"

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
  case "$(basename "$tpl")" in
    v2-*)
      "${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py \
        "$tpl" --schema 2 --json >/dev/null \
        || fail "v2 模板校验失败：$tpl" ;;
    *)
      "${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py \
        "$tpl" --json >/dev/null \
        || fail "模板校验失败：$tpl" ;;
  esac
done
echo "templates: ok"

echo "== validate packed v2 templates and fixtures"
for tpl in "$PACKED_ROOT"/templates/v2-*.json; do
  [ -f "$tpl" ] || fail "缺少打包后 v2 模板"
  "${PY_CMD[@]}" "$PACKED_ROOT/scripts/validate_rule_pack.py" \
    "$tpl" --schema 2 --json >/dev/null \
    || fail "打包后 v2 模板校验失败：$tpl"
done
"${PY_CMD[@]}" "$PACKED_ROOT/scripts/simulate_rule_pack.py" \
  --pack "$PACKED_ROOT/templates/v2-full-featured.json" \
  --fixture "$PACKED_ROOT/fixtures/v2/full-standalone-amount.case.json" --json >/dev/null \
  || fail "打包后 v2 fixture 模拟失败"
echo "packed v2 templates and fixture: ok"

echo "== validate canonical lab pack (lint)"
LAB_LINT=$("${PY_CMD[@]}" skills/rstar-rule-author/scripts/validate_rule_pack.py \
  skills/rstar-rule-author/fixtures/android-rstar-skill-lab/rules/lab-pack.json --lint) \
  || fail "canonical lab pack 校验失败"
[ "$LAB_LINT" = '{"ok":true,"warnings":[]}' ] || fail "canonical lab pack lint 输出不符：$LAB_LINT"
echo "canonical lab pack lint: ok"

# 6) Self-test: repo root and unpacked package root; lock exact tutorial output lines.
echo "== self_test (repo root)"
SELF_REPO_OUT=$("${PY_CMD[@]}" skills/rstar-rule-author/scripts/self_test.py --root .) \
  || fail "仓库根 self_test 失败"
printf '%s\n' "$SELF_REPO_OUT"

echo "== self_test (packed skill root)"
SELF_PACKED_OUT=$("${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$PACKED_ROOT") \
  || fail "打包后 self_test 失败"
printf '%s\n' "$SELF_PACKED_OUT"
SELF_REPO_OUT="$SELF_REPO_OUT" SELF_PACKED_OUT="$SELF_PACKED_OUT" "${PY_CMD[@]}" - <<'PY' || fail "教程 self_test 精确输出与脚本不一致"
import os, sys

repo_out = os.environ["SELF_REPO_OUT"].strip().splitlines()
packed_out = os.environ["SELF_PACKED_OUT"].strip().splitlines()
if repo_out != packed_out:
    print("FAIL: repo and packed self_test output differ")
    sys.exit(1)
expected_v1 = [
    "rule-pack-v1.md sha256: ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b",
    "validation: 130 cases",
    "simulate: 55 cases",
    "override: 21 cases (envelope only)",
    "examples: 2",
]
if repo_out != expected_v1:
    print("FAIL: v1 self_test output changed: " + repr(repo_out))
    sys.exit(1)
if any("PASS" in line or '{"ok":true}' in line for line in repo_out):
    print("FAIL: rule-author self_test must not claim PASS or {\"ok\":true}")
    sys.exit(1)
onboarding = open("skills/rstar-rule-author/references/onboarding.md", encoding="utf-8").read()
tutorial = open("skills/rstar-rule-author/references/authoring-tutorial.md", encoding="utf-8").read()
quick = open("docs/skills/quick-start.md", encoding="utf-8").read()
for line in repo_out:
    if line not in onboarding:
        print("FAIL: onboarding.md missing self_test line: " + line)
        sys.exit(1)
    if line not in tutorial:
        print("FAIL: authoring-tutorial.md missing self_test line: " + line)
        sys.exit(1)
for line in repo_out[1:]:
    if line not in quick:
        print("FAIL: quick-start.md missing self_test count: " + line)
        sys.exit(1)
print("onboarding self_test output lock: ok")
PY

echo "== self_test v2 summary (packed skill root)"
SELF_PACKED_V2_OUT=$("${PY_CMD[@]}" "$PACKED_ROOT/scripts/self_test.py" --root "$PACKED_ROOT" --v2) \
  || fail "打包后 self_test --v2 失败"
printf '%s\n' "$SELF_PACKED_V2_OUT"
SELF_PACKED_V2_OUT="$SELF_PACKED_V2_OUT" SELF_PACKED_OUT="$SELF_PACKED_OUT" "${PY_CMD[@]}" - <<'PY' || fail "v2 self_test 摘要与解包校验不一致"
import json, os, sys

v1 = os.environ["SELF_PACKED_OUT"].strip().splitlines()
v2 = os.environ["SELF_PACKED_V2_OUT"].strip().splitlines()
if len(v2) != len(v1) + 3 or v2[:len(v1)] != v1:
    print("FAIL: packed self_test --v2 must append exactly 3 v2 summary lines")
    sys.exit(1)
with open(os.path.join("docs", "rules", "v2", "rule-pack-v2.sha256"), encoding="utf-8") as handle:
    spec_sha = handle.read().split()[0]
with open(os.path.join("docs", "rules", "v2", "test-vectors", "validation-cases.json"), encoding="utf-8") as handle:
    validation_cases = len(json.load(handle)["cases"])
with open(os.path.join("docs", "rules", "v2", "test-vectors", "simulate-cases.json"), encoding="utf-8") as handle:
    simulate_cases = len(json.load(handle)["cases"])
expected_v2_extra = [
    "rule-pack-v2.md sha256: " + spec_sha,
    "v2-validation: %d cases" % validation_cases,
    "v2-simulate: %d cases" % simulate_cases,
]
if v2[len(v1):] != expected_v2_extra:
    print("FAIL: unexpected v2 self_test summary: " + repr(v2[len(v1):]))
    sys.exit(1)
print("v2 self_test summary lock: ok (%d validation, %d simulate)" % (validation_cases, simulate_cases))
PY

# 7) SkillHub 变体（复用同一打包构建，只改生成副本 frontmatter；同时生成确定性 ZIP）。
echo "== package_skillhub (rule-author)"
SKILLHUB_DIR="$WORK_DIR/skillhub"
SKILLHUB_DIR_2="$WORK_DIR/skillhub-check2"
SKILLHUB_ZIP="$WORK_DIR/rstar-rule-author-skillhub.zip"
SKILLHUB_ZIP_2="$WORK_DIR/rstar-rule-author-skillhub-check2.zip"
SKILLHUB_UNPACK="$WORK_DIR/skillhub-unpack"
OUTPUT=$("${PY_CMD[@]}" scripts/package_skillhub.py --skill rule-author --out "$SKILLHUB_DIR" --zip "$SKILLHUB_ZIP") \
  || fail "package_skillhub 失败"
printf '%s\n' "$OUTPUT"
"${PY_CMD[@]}" scripts/package_skillhub.py --skill rule-author --out "$SKILLHUB_DIR_2" --zip "$SKILLHUB_ZIP_2" >/dev/null \
  || fail "package_skillhub 第 2 次失败"
cmp -s "$SKILLHUB_ZIP" "$SKILLHUB_ZIP_2" || fail "SkillHub 两次 ZIP 原始字节不一致（非确定性）"
echo "skillhub zip determinism: ok"
"${PY_CMD[@]}" - "$SKILLHUB_DIR" "$SKILLHUB_DIR_2" "$SKILLHUB_ZIP" "$SKILLHUB_UNPACK" <<'PY' || fail "SkillHub 变体校验失败"
import hashlib, os, sys, zipfile

first, second, zip_path, unpack_dir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
sys.path.insert(0, os.path.join(os.getcwd(), "scripts"))
import package_skillhub  # noqa: E402

meta = package_skillhub.metadata_for(package_skillhub.load_distribution(), "rule-author")
version = package_skillhub.read_version_exact("rule-author")
manifest = package_skillhub.load_capabilities()
package_skillhub.validate_metadata("rule-author", meta, version)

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

TOP = "rstar-rule-author"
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
source_md = open(os.path.join("skills", "rstar-rule-author", "SKILL.source.md"), encoding="utf-8").read()
source_fields = package_skillhub.parse_frontmatter_fields(source_md)
package_skillhub.validate_skillhub_skill_md("rule-author", skill_md, meta, version, manifest)
package_skillhub.validate_source_skill_md("rule-author", source_md, manifest, meta, version)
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
    open("docs/skills/quick-start.md", encoding="utf-8").read(), "rule-author"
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
        package_skillhub.validate_metadata("rule-author", bad, version)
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
print("skillhub rule-author: ok (zip files=%d, dir files=%d)" % (len(names), len(tree(first))))
PY
"${PY_CMD[@]}" "$SKILLHUB_UNPACK/rstar-rule-author/scripts/self_test.py" --root "$SKILLHUB_UNPACK/rstar-rule-author" >/dev/null \
  || fail "SkillHub ZIP 解压后 self_test 失败"
echo "skillhub unpacked self_test: ok"

# 7b) SkillHub 实装会跳过无扩展名 LICENSE/VERSION/SHA256SUMS 与 *.sha256：模拟过滤后的
#     安装布局必须仍能自测通过（内置冻结摘要兜底），坏 md/错摘要仍拒绝。
echo "== skillhub filtered install layout (rule-author)"
FILTERED="$WORK_DIR/skillhub-filtered"
cp -R "$SKILLHUB_UNPACK/rstar-rule-author" "$FILTERED"
rm -f "$FILTERED/LICENSE" "$FILTERED/VERSION" "$FILTERED/SHA256SUMS" \
  "$FILTERED/references/rule-pack-v1.sha256" \
  "$FILTERED/v2/rule-pack-v2.sha256"
FILTERED_OUT=$("${PY_CMD[@]}" "$FILTERED/scripts/self_test.py" --root "$FILTERED") \
  || fail "SkillHub 过滤后安装布局 self_test 失败"
printf '%s\n' "$FILTERED_OUT"
FILTERED_OUT="$FILTERED_OUT" SELF_REPO_OUT="$SELF_REPO_OUT" "${PY_CMD[@]}" - <<'PY' || fail "SkillHub 过滤后 self_test 输出不符"
import os, sys

filtered = os.environ["FILTERED_OUT"].strip().splitlines()
repo = os.environ["SELF_REPO_OUT"].strip().splitlines()
if filtered != repo:
    print("FAIL: filtered SkillHub self_test output differs from repo")
    sys.exit(1)
expected = [
    "rule-pack-v1.md sha256: ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b",
    "validation: 130 cases",
    "simulate: 55 cases",
    "override: 21 cases (envelope only)",
    "examples: 2",
]
if filtered != expected:
    print("FAIL: filtered SkillHub self_test output unexpected: " + repr(filtered))
    sys.exit(1)
print("skillhub filtered install layout: PASS (v1 130/55/21/2)")
PY
BROKEN_V1="$WORK_DIR/skillhub-filtered-broken-v1"
cp -R "$FILTERED" "$BROKEN_V1"
printf 'corrupted\n' >> "$BROKEN_V1/references/rule-pack-v1.md"
if "${PY_CMD[@]}" "$BROKEN_V1/scripts/self_test.py" --root "$BROKEN_V1" >"$WORK_DIR/filtered-broken-v1.out" 2>&1; then
  fail "SkillHub 过滤后损坏 v1 md 未被 self_test 拒绝"
fi
grep -Fq "spec: sha256_mismatch" "$WORK_DIR/filtered-broken-v1.out" \
  || fail "SkillHub 过滤后损坏 v1 md 负例原因不符：$(cat "$WORK_DIR/filtered-broken-v1.out")"
BROKEN_V2="$WORK_DIR/skillhub-filtered-broken-v2"
cp -R "$FILTERED" "$BROKEN_V2"
printf 'corrupted\n' >> "$BROKEN_V2/v2/rule-pack-v2.md"
if "${PY_CMD[@]}" "$BROKEN_V2/scripts/self_test.py" --root "$BROKEN_V2" >"$WORK_DIR/filtered-broken-v2.out" 2>&1; then
  fail "SkillHub 过滤后损坏 v2 md 未被 self_test 拒绝"
fi
grep -Fq "v2-spec: sha256_mismatch" "$WORK_DIR/filtered-broken-v2.out" \
  || fail "SkillHub 过滤后损坏 v2 md 负例原因不符：$(cat "$WORK_DIR/filtered-broken-v2.out")"
WRONG_SHA="$WORK_DIR/skillhub-filtered-wrong-sha"
cp -R "$FILTERED" "$WRONG_SHA"
printf '0000000000000000000000000000000000000000000000000000000000000000  rule-pack-v1.md\n' \
  > "$WRONG_SHA/references/rule-pack-v1.sha256"
if "${PY_CMD[@]}" "$WRONG_SHA/scripts/self_test.py" --root "$WRONG_SHA" >"$WORK_DIR/filtered-wrong-sha.out" 2>&1; then
  fail "SkillHub 过滤后错误 sha 文件未被 self_test 拒绝"
fi
grep -Eq "spec: sha256_mismatch|builtin-spec: sha_file_mismatch" "$WORK_DIR/filtered-wrong-sha.out" \
  || fail "SkillHub 过滤后错误 sha 负例原因不符：$(cat "$WORK_DIR/filtered-wrong-sha.out")"
echo "skillhub filtered negatives: corrupted v1/v2 md and wrong sha rejected"

# 8) 元数据/能力清单/体量预算与 frontmatter 白名单（含负例）
"${PY_CMD[@]}" scripts/package_skillhub.py --check >/dev/null \
  || fail "Skill 元数据/能力清单/体量预算门禁失败"
echo "skill metadata and capabilities: ok"

echo "check-rule-skill: PASS"
exit 0
