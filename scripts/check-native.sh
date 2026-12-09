#!/usr/bin/env bash
# 原生产物门禁：只判「完整」与「未被手换」，不判 mtime。
# git 不保存时间戳，新 clone 里 app/ 的写入时间必然早于 crates/，用 mtime 会误报。
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-native: 不在 git 仓库里"
  exit 2
}

lock=scripts/native-artifacts.lock
so_arm=app/android/app/src/main/jniLibs/arm64-v8a/librstar_bridge.so
so_x86=app/android/app/src/main/jniLibs/x86_64/librstar_bridge.so

fail=0
for so in "$so_arm" "$so_x86"; do
  if [ ! -f "$so" ]; then
    echo "FAIL: 缺少 $so"
    fail=1
  fi
done

if [ ! -f "$lock" ]; then
  echo "FAIL: 缺少 $lock（应由 sha256sum 生成）"
  exit 1
fi

if [ "$fail" -eq 0 ]; then
  if ! sha256sum -c "$lock"; then
    echo "FAIL: .so 与 $lock 不一致（被手换/来自别的分支或旧构建）"
    fail=1
  fi
fi

# 有 NDK 才查 16 KB 对齐与 JNI 符号；没有就明确跳过。
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-${LOCALAPPDATA:+$LOCALAPPDATA/Android/Sdk}}}"
ndk=""
if [ -n "$sdk" ] && [ -d "$sdk/ndk" ]; then
  ndk=$(ls -d "$sdk"/ndk/* 2>/dev/null | sort -V | tail -1)
fi

readelf=$(find "$ndk/toolchains/llvm/prebuilt" -maxdepth 3 -name 'llvm-readelf*' 2>/dev/null | head -1)
nm=$(find "$ndk/toolchains/llvm/prebuilt" -maxdepth 3 -name 'llvm-nm*' 2>/dev/null | head -1)

if [ -z "$readelf" ] || [ -z "$nm" ]; then
  echo "SKIP: 未找到 NDK 的 llvm-readelf/llvm-nm（ANDROID_HOME=$sdk），跳过 LOAD 对齐与 JNI 符号检查"
else
  for so in "$so_arm" "$so_x86"; do
    [ -f "$so" ] || continue
    if ! "$readelf" -l "$so" | awk '
      $1 == "LOAD" { loads++; if (tolower($NF) != "0x4000") bad = 1 }
      END { exit (loads > 0 && !bad) ? 0 : 1 }'; then
      echo "FAIL: $so 的 LOAD 段缺失或未按 0x4000 对齐"
      fail=1
    fi
    # 不能直接 `nm | grep -q`：grep 命中即退出令 nm 收到 SIGPIPE(141)，
    # pipefail 会把整条管道判失败，明明有符号也报缺符号。先落临时文件再判。
    nm_out=$(mktemp)
    if ! "$nm" -D "$so" >"$nm_out" 2>/dev/null; then
      echo "FAIL: $so 无法读取 JNI 符号（llvm-nm 失败）"
      fail=1
    elif ! grep -q 'Java_com_cxincx_' "$nm_out"; then
      echo "FAIL: $so 缺少 Java_com_cxincx_* JNI 符号"
      fail=1
    fi
    rm -f "$nm_out"
  done
fi

# 无障碍服务是原生壳里保留的 Java 服务，行数只减不增。这是整文件不变量、
# 与本次 diff 无关，故放在原生门而非只查新增行的 check-source。
# 注意：GATE_SKIP_ANDROID=1 会连同本项一起跳过，只在写明理由时使用。
java_service=app/android/app/src/main/java/com/cxincx/rstar/RstarAccessibilityService.java
java_limit=209
if [ -f "$java_service" ]; then
  java_lines=$(wc -l <"$java_service")
  if [ "$java_lines" -gt "$java_limit" ]; then
    echo "FAIL: $java_service 有 $java_lines 行，超过上限 $java_limit（只减不增）"
    fail=1
  fi
else
  echo "FAIL: 缺少 $java_service"
  fail=1
fi

if [ "$fail" -eq 0 ]; then
  echo "check-native: 通过"
fi
exit "$fail"
