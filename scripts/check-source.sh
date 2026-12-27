#!/usr/bin/env bash
# 只检查「本次改动」的源码：新增行不得降门槛、不得带真实数据痕迹。
#
# 基线：CHECK_BASE 优先；否则 origin/main 的 merge-base；再否则 HEAD~1。
# 取不到基线时跳过（新克隆/浅克隆不该因此变红），并打印原因。
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-source: 不在 git 仓库里"
  exit 2
}

base="${CHECK_BASE:-}"
if [ -z "$base" ]; then
  base="$(git merge-base HEAD origin/main 2>/dev/null || true)"
fi
if [ -z "$base" ]; then
  base="HEAD~1"
fi

if ! git rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1; then
  echo "check-source: 取不到基线（CHECK_BASE=${CHECK_BASE:-未设置}, fallback=$base），跳过差异检查"
  exit 0
fi
echo "check-source: 基线 $(git rev-parse --short "$base")"

diff_file=$(mktemp)
trap 'rm -f "$diff_file"' EXIT
if ! git diff --unified=0 --no-color --no-ext-diff --no-textconv "$base" >"$diff_file"; then
  echo "check-source: git diff 失败"
  exit 2
fi

# 输出「路径<TAB>新行号<TAB>新增行内容」。
added_lines() {
  awk '
    /^diff --git / { path = $4; sub(/^b\//, "", path); next }
    /^\+\+\+ /    { next }
    /^@@ /        { match($0, /\+[0-9]+/); ln = substr($0, RSTART + 1, RLENGTH - 1) + 0; next }
    /^\\/         { next }
    /^\+/         { print path "\t" ln "\t" substr($0, 2); ln++; next }
    /^-/          { next }
    { if (ln) ln++ }
  ' "$diff_file"
}

fail=0

# 判据按文件类型分流：忽略标记与明文金额只对源码（.rs/.dart/.kt/.java）判红——
# 文档引述规范句（如「不加 #[ignore]」）不构成降门槛；PII（真实路径、令牌）对全部
# 文件生效，文档泄漏同样要拦。门禁脚本自身含判据字面量，仍跳过 scripts/ 与 .github/。
src_added=$(added_lines | awk -F'\t' '$1 ~ /\.(rs|dart|kt|java)$/')
red_src=$(printf '%s\n' "$src_added" | grep -E '#\[ignore\]|(^|[^A-Za-z0-9_$])xit\(|@Ignore|assert!\(true\)|amount_cents=' || true)
red_pii=$(added_lines | awk -F'\t' '$1 !~ /^(scripts|\.github)\//' | grep -E 'C:\\+Users|eyJ[A-Za-z0-9]{20,}' || true)
red=$(printf '%s\n%s\n' "$red_src" "$red_pii" | grep -v '^$' || true)
if [ -n "$red" ]; then
  echo "FAIL: 新增行违反源码门禁（源码中的 #[ignore]/xit/@Ignore/assert!(true)/amount_cents=，或任何文件里的真实路径/令牌）："
  printf '%s\n' "$red" | sed 's/\t/:/g'
  fail=1
fi

added_files=$(git diff --diff-filter=A --name-only "$base")
leaks=$(printf '%s\n' "$added_files" | grep -E '^docs/.*\.png$|\.db$|\.apk$' || true)
if [ -n "$leaks" ]; then
  echo "FAIL: 新增了不该入库的二进制/数据文件（docs/**/*.png、*.db、*.apk）："
  printf '%s\n' "$leaks"
  fail=1
fi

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

# CJK 字面量泄漏检查：Windows MSYS2/旧版 GNU grep 不支持 \x{4e00} 这类
# PCRE Unicode 范围，会报错后被管道吞掉；改用 Python 读取字节流判 U+4E00–U+9FFF，
# 解释器缺失或执行出错必须显式失败，不能静默跳过。
if [ "${#PY_CMD[@]}" -eq 0 ]; then
  echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3），无法执行 CJK 字面量检查" >&2
  exit 2
fi
cjk_status=0
cjk=$(added_lines | "${PY_CMD[@]}" -X utf8 -c '
import re, sys
sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")
rx = re.compile("[\u4e00-\u9fff]")
def skipped(path, name):
    return path == name or path.endswith("/" + name)
out = []
for raw in sys.stdin.buffer:
    line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
    parts = line.split("\t", 2)
    if len(parts) != 3:
        continue
    path, _ln, content = parts
    rust = path.startswith("crates/") and path.endswith(".rs") and not skipped(path, "i18n.rs")
    dart = path.startswith("app/lib/") and path.endswith(".dart") and not skipped(path, "l10n.dart")
    if (rust or dart) and rx.search(content):
        out.append(line)
if out:
    sys.stdout.write("\n".join(out) + "\n")
' ) || cjk_status=$?
if [ "$cjk_status" -ne 0 ]; then
  echo "FAIL: 新增 CJK 字面量检查执行失败（Python 退出码 $cjk_status）" >&2
  exit 2
fi
if [ -n "$cjk" ]; then
  count=$(printf '%s\n' "$cjk" | wc -l)
  echo "WARN: $count 处新增 CJK 字面量（文案应集中到 i18n.rs / l10n.dart；暂不判红）"
  printf '%s\n' "$cjk" | head -10 | sed 's/\t/:/g'
fi

if [ "$fail" -eq 0 ]; then
  echo "check-source: 通过"
fi
exit "$fail"
