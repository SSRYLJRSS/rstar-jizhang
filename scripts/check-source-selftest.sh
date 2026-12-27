#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHECKER="$SCRIPT_DIR/check-source.sh"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

git init -q "$WORK_DIR"
git -C "$WORK_DIR" config user.name "check-source selftest"
git -C "$WORK_DIR" config user.email "selftest@example.invalid"
git -C "$WORK_DIR" config commit.gpgSign false
git -C "$WORK_DIR" config core.autocrlf false

mkdir -p "$WORK_DIR/lib"
printf '%s\n' 'void base() {}' >"$WORK_DIR/lib/base.dart"
git -C "$WORK_DIR" add lib/base.dart
git -C "$WORK_DIR" commit -q -m base
base=$(git -C "$WORK_DIR" rev-parse HEAD)

passed=0
failed=0

run_case() {
  local expected=$1
  local label=$2
  local content=$3
  local rel=${4:-lib/probe.dart}
  local expect_pattern=${5:-}
  local forbid_pattern=${6:-}
  local rc output

  git -C "$WORK_DIR" reset --hard -q "$base"
  git -C "$WORK_DIR" clean -fdq
  mkdir -p "$WORK_DIR/$(dirname "$rel")"
  printf '%s\n' "$content" >"$WORK_DIR/$rel"
  git -C "$WORK_DIR" add "$rel"

  if output=$(cd "$WORK_DIR" && CHECK_BASE="$base" bash "$CHECKER" 2>&1); then
    rc=0
  else
    rc=$?
  fi

  if [ "$rc" -ne "$expected" ]; then
    echo "FAIL: $label（期望退出 $expected，实际 $rc）"
    printf '%s\n' "$output"
    failed=$((failed + 1))
    return
  fi
  if [ "$expected" -eq 0 ] && ! printf '%s\n' "$output" | grep -q 'check-source: 通过'; then
    echo "FAIL: $label（未输出通过）"
    printf '%s\n' "$output"
    failed=$((failed + 1))
    return
  fi
  if [ "$expected" -ne 0 ] && ! printf '%s\n' "$output" | grep -q 'FAIL: 新增行违反源码门禁'; then
    echo "FAIL: $label（未报告源码门禁失败）"
    printf '%s\n' "$output"
    failed=$((failed + 1))
    return
  fi
  if [ -n "$expect_pattern" ] && ! printf '%s\n' "$output" | grep -qF -- "$expect_pattern"; then
    echo "FAIL: $label（缺少输出：$expect_pattern）"
    printf '%s\n' "$output"
    failed=$((failed + 1))
    return
  fi
  if [ -n "$forbid_pattern" ] && printf '%s\n' "$output" | grep -qF -- "$forbid_pattern"; then
    echo "FAIL: $label（不应出现输出：$forbid_pattern）"
    printf '%s\n' "$output"
    failed=$((failed + 1))
    return
  fi

  passed=$((passed + 1))
}

run_case 0 'requestExit(/_startExit(/exit( 放行' 'void requestExit() {} void _startExit() {} void exit() {}'
run_case 1 '行首 xit( 拦截' 'xit("skip", () {});'
run_case 1 '空白后的 xit( 拦截' '  xit("skip", () {});'
run_case 1 '左括号后的 xit( 拦截' 'call(xit("skip", () {}));'
run_case 1 '分号后的 xit( 拦截' ';xit("skip", () {});'
run_case 1 '#[ignore] 拦截' '#[ignore]'
run_case 1 '@Ignore 拦截' '@Ignore'
run_case 1 'assert!(true) 拦截' 'assert!(true);'
run_case 1 'amount_cents= 拦截' 'let amount_cents= 1;'
run_case 0 'CJK 字面量在普通 Dart 文件告警' '// 中文注释' app/lib/probe.dart 'WARN: 1 处新增 CJK 字面量'
run_case 0 'CJK 字面量在普通 Rust 文件告警' 'let note = "中文";' crates/rstar-core/src/probe.rs 'WARN: 1 处新增 CJK 字面量'
run_case 0 'CJK 边界字符 U+4E00/U+9FFF 告警' '// 一鿿' app/lib/probe.dart 'WARN: 1 处新增 CJK 字面量'
run_case 0 'CJK 范围外字符不告警' '// あいう カタカナ' app/lib/probe.dart '' 'WARN:'
run_case 0 'i18n.rs 豁免 CJK 告警' 'pub const X: &str = "中文";' crates/rstar-core/src/i18n.rs '' 'WARN:'
run_case 0 'l10n.dart 豁免 CJK 告警' 'const x = "中文";' app/lib/src/l10n.dart '' 'WARN:'

if [ "$failed" -ne 0 ]; then
  echo "check-source selftest: FAIL（$failed 个失败，$passed 个通过）"
  exit 1
fi

echo "check-source selftest: PASS（$passed 个用例）"
