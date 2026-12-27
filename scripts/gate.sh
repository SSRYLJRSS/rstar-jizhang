#!/usr/bin/env bash
# 门禁总入口：逐项独立执行，失败只计一次红、不中断后续检查。
#
# 为什么不用 `flutter` 包装：这台机器的 PowerShell 拒绝访问 PATH 里的
# git.exe，包装脚本报 StandardOutputEncoding 并退出。这里直接调用
# flutter_tools.snapshot，并把 SDK 自带的 mingit 放到 PATH 前面。
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "FAIL → 重跑：cd <repo-root> && bash scripts/gate.sh（当前目录不在 git 仓库）"
  exit 2
}
ROOT=$(pwd)
GATE_TEMP_DIRS=()
cleanup_gate_temps() {
  local dir
  for dir in ${GATE_TEMP_DIRS[@]+"${GATE_TEMP_DIRS[@]}"}; do
    [ -n "$dir" ] && rm -rf "$dir"
  done
}
trap cleanup_gate_temps EXIT

export PUB_HOSTED_URL=${PUB_HOSTED_URL:-https://pub.flutter-io.cn}
export FLUTTER_STORAGE_BASE_URL=${FLUTTER_STORAGE_BASE_URL:-https://storage.flutter-io.cn}

FLUTTER_ROOT=${FLUTTER_ROOT:-}
if [ -z "$FLUTTER_ROOT" ]; then
  if command -v flutter >/dev/null 2>&1; then
    FLUTTER_ROOT=$(cd "$(dirname "$(readlink -f "$(command -v flutter)")")/.." && pwd)
  else
    echo "FAIL: 未找到 flutter，请先设置 FLUTTER_ROOT=<FLUTTER_ROOT>（Windows 下使用原生盘符路径）" >&2
    exit 2
  fi
fi

if [ -x "$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart.exe" ]; then
  DART_BIN="$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart.exe"
else
  DART_BIN="$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart"
fi
FLUTTER_SNAPSHOT="$FLUTTER_ROOT/bin/cache/flutter_tools.snapshot"
FLUTTER_PKGS="$FLUTTER_ROOT/packages/flutter_tools/.dart_tool/package_config.json"
FLUTTER_PATH="$FLUTTER_ROOT/bin/cache/dart-sdk/bin:$FLUTTER_ROOT/bin:$PATH"
[ -d "$FLUTTER_ROOT/bin/mingit/cmd" ] && FLUTTER_PATH="$FLUTTER_ROOT/bin/mingit/cmd:$FLUTTER_PATH"
export PATH="$FLUTTER_ROOT/bin/cache/dart-sdk/bin:$PATH"

# 传给 dart.exe 的参数不做 MSYS 路径转换，必须显式转成 Windows 形式，
# 否则 snapshot 路径被当成相对路径、flutter 子命令静默退出 0。
to_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
DART_RUN=$(to_native "$DART_BIN")
SNAPSHOT_RUN=$(to_native "$FLUTTER_SNAPSHOT")
PKGS_RUN=$(to_native "$FLUTTER_PKGS")

FLUTTER_CMD="PATH=\"$FLUTTER_PATH\" \"$DART_RUN\" --disable-dart-dev --packages=\"$PKGS_RUN\" \"$SNAPSHOT_RUN\""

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

check_skill_metadata() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  "${PY_CMD[@]}" scripts/package_skillhub.py --check
}

check_write_gates() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  "${PY_CMD[@]}" scripts/check-write-gates.py
}

check_photo_package() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  mkdir -p target
  local temp_dir=""
  temp_dir=$(mktemp -d target/gate-photo.XXXXXX) || return 1
  GATE_TEMP_DIRS+=("$temp_dir")
  if ! "${PY_CMD[@]}" skills/rstar-ledger-converter/scripts/materialize_examples.py \
      --out "$temp_dir" >/dev/null; then
    return 1
  fi
  "${PY_CMD[@]}" skills/rstar-ledger-converter/scripts/validate_photo_package.py \
    "$temp_dir/photo-package-sample.zip" \
    --ledger-context "$temp_dir/sample-ledger-context.json"
}

fail=0
step() { # <名称> <可复制执行的重跑命令> <实际命令...>
  local name=$1 rerun=$2
  shift 2
  echo "== $name"
  local t0=$SECONDS
  if "$@"; then
    echo "-- PASS $name ($((SECONDS - t0))s)"
  else
    echo "-- FAIL $name ($((SECONDS - t0))s)"
    echo "FAIL → 重跑：$rerun"
    fail=1
  fi
}

flutter_cmd() { ( cd app && PATH="$FLUTTER_PATH" "$DART_RUN" --disable-dart-dev --packages="$PKGS_RUN" "$SNAPSHOT_RUN" "$@" ); }
dart_format_check() { ( cd app && "$DART_RUN" format --output=none --set-exit-if-changed lib test ); }

run_cargo_test() {
  mkdir -p target/gate
  cargo test --workspace 2>&1 | tee target/gate/cargo-test.log
  return "${PIPESTATUS[0]}"
}

# pubspec.lock 固定为 pub.dev；镜像变量会让 pub get 把 hosted url 改写成镜像。
# 门禁只需要 .dart_tool，结束时恢复 lock，避免本地门禁把工作树弄脏。
LOCK_BACKUP=""
run_pub_get() {
  LOCK_BACKUP=$(mktemp)
  cp app/pubspec.lock "$LOCK_BACKUP"
  flutter_cmd pub get
}

restore_lock() {
  [ -n "$LOCK_BACKUP" ] || return 0
  if ! cmp -s app/pubspec.lock "$LOCK_BACKUP"; then
    echo "NOTE: pub get 按镜像重写了 app/pubspec.lock（仓库固定 pub.dev），已恢复"
    cp "$LOCK_BACKUP" app/pubspec.lock
  fi
  rm -f "$LOCK_BACKUP"
  LOCK_BACKUP=""
}

check_test_floor() {
  local total floor
  total=$(grep -oE '[0-9]+ (passed|ignored)' target/gate/cargo-test.log | awk '{s += $1} END {print s + 0}')
  floor=$(tr -dc '0-9' < scripts/test-floor.txt)
  echo "cargo 用例数 $total（floor $floor）"
  [ -n "$floor" ] || { echo "scripts/test-floor.txt 为空"; return 1; }
  [ "$total" -ge "$floor" ] || { echo "用例数低于 floor：$total < $floor"; return 1; }
}

step "cargo fmt --all -- --check" \
  "cargo fmt --all -- --check" \
  cargo fmt --all -- --check

step "cargo clippy --workspace --all-targets -- -D warnings" \
  "cargo clippy --workspace --all-targets -- -D warnings" \
  cargo clippy --workspace --all-targets -- -D warnings

step "cargo test --workspace" \
  "cargo test --workspace" \
  run_cargo_test

step "test floor" \
  "cargo test --workspace && grep -oE '[0-9]+ (passed|ignored)' target/gate/cargo-test.log" \
  check_test_floor

step "check-source" \
  "bash scripts/check-source.sh" \
  bash scripts/check-source.sh

step "check-write-gates" \
  "python scripts/check-write-gates.py" \
  check_write_gates

step "check-source selftest" \
  "bash scripts/check-source-selftest.sh" \
  bash scripts/check-source-selftest.sh

step "flutter pub get" \
  "cd app && $FLUTTER_CMD pub get（会按镜像改写 pubspec.lock，门禁脚本随即恢复）" \
  run_pub_get

step "dart format --check" \
  "cd app && \"$DART_RUN\" format --output=none --set-exit-if-changed lib test" \
  dart_format_check

step "flutter analyze" \
  "cd app && $FLUTTER_CMD analyze" \
  flutter_cmd analyze

step "flutter test" \
  "cd app && $FLUTTER_CMD test" \
  flutter_cmd test

if [ "${GATE_SKIP_ANDROID:-0}" = "1" ]; then
  echo "== check-native"
  echo "-- SKIP (GATE_SKIP_ANDROID=1)"
else
  step "check-native" \
    "bash scripts/check-native.sh" \
    bash scripts/check-native.sh
fi

step "check-docs" \
  "bash scripts/check-docs.sh" \
  bash scripts/check-docs.sh

step "check-skill-metadata" \
  "python scripts/package_skillhub.py --check" \
  check_skill_metadata

step "check-rule-skill" \
  "bash scripts/check-rule-skill.sh" \
  bash scripts/check-rule-skill.sh

check_v1_audit() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  "${PY_CMD[@]}" scripts/audit-v1-expressiveness.py --check
}

step "v1 expressiveness audit" \
  "python scripts/audit-v1-expressiveness.py --check" \
  check_v1_audit

check_v2_parity() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  "${PY_CMD[@]}" scripts/check-rule-v2-parity.py --all
}

check_v2_audit() {
  if [ "${#PY_CMD[@]}" -eq 0 ]; then
    echo "FAIL: 未找到可用的 Python 3.8+（尝试 python3 / python / py -3）"
    return 1
  fi
  "${PY_CMD[@]}" scripts/audit-v2-expressiveness.py --check
}

step "v2 parity" \
  "python scripts/check-rule-v2-parity.py --all" \
  check_v2_parity

step "v2 expressiveness audit" \
  "python scripts/audit-v2-expressiveness.py --check" \
  check_v2_audit

step "official v2 golden" \
  "cargo test -p rstar-autoparse --test official_feed_golden" \
  cargo test -p rstar-autoparse --test official_feed_golden

step "check-rules-feed" \
  "bash scripts/check-rules-feed.sh" \
  bash scripts/check-rules-feed.sh

step "check-import-skill" \
  "bash scripts/check-import-skill.sh" \
  bash scripts/check-import-skill.sh

step "check-photo-package" \
  "tmp=\$(mktemp -d target/gate-photo.XXXXXX) && python skills/rstar-ledger-converter/scripts/materialize_examples.py --out \"\$tmp\" >/dev/null && python skills/rstar-ledger-converter/scripts/validate_photo_package.py \"\$tmp/photo-package-sample.zip\" --ledger-context \"\$tmp/sample-ledger-context.json\"; rc=\$?; rm -rf \"\$tmp\"; exit \$rc" \
  check_photo_package

restore_lock

if [ "$fail" -eq 0 ]; then
  echo "GATE PASS"
else
  echo "GATE FAIL"
fi
exit "$fail"
