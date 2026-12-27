#!/usr/bin/env bash
# 原生产物门禁：只判「完整」与「未被手换」，不判 mtime。
# git 不保存时间戳，新 clone 里 app/ 的写入时间必然早于 crates/，用 mtime 会误报。
set -uo pipefail
export LC_ALL=C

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

# 缺 NDK 不再 SKIP：没有 NDK 就无法证明对齐与 JNI 符号，必须失败。
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-${LOCALAPPDATA:+$LOCALAPPDATA/Android/Sdk}}}"
ndk=""
for cand in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}"; do
  if [ -n "$cand" ] && [ -d "$cand" ]; then
    ndk="$cand"
    break
  fi
done
if [ -z "$ndk" ] && [ -n "$sdk" ] && [ -d "$sdk/ndk" ]; then
  ndk=$(ls -d "$sdk"/ndk/* 2>/dev/null | sort -V | tail -1)
fi

readelf=""
nm=""
if [ -n "$ndk" ]; then
  readelf=$(find "$ndk/toolchains/llvm/prebuilt" -maxdepth 3 -name 'llvm-readelf*' 2>/dev/null | head -1)
  nm=$(find "$ndk/toolchains/llvm/prebuilt" -maxdepth 3 -name 'llvm-nm*' 2>/dev/null | head -1)
fi

jni_names_expected="Java_com_cxincx_rstar_AutoOcr_nativeOnOcr
Java_com_cxincx_rstar_QuickEntry_nativeCreateCategory
Java_com_cxincx_rstar_QuickEntry_nativeCreateGroup
Java_com_cxincx_rstar_QuickEntry_nativeQuickConfirm
Java_com_cxincx_rstar_RstarAccessibilityService_nativeConfirmDraft
Java_com_cxincx_rstar_RstarAccessibilityService_nativeDiscardDraft
Java_com_cxincx_rstar_RstarAccessibilityService_nativeIsWatchedPackage
Java_com_cxincx_rstar_RstarAccessibilityService_nativeOnEvent
Java_com_cxincx_rstar_RstarAccessibilityService_nativePanelData
Java_com_cxincx_rstar_RstarAccessibilityService_nativeRefreshWatched
Java_com_cxincx_rstar_RstarAccessibilityService_nativeRulesInfo
Java_com_cxincx_rstar_RstarAccessibilityService_nativeWatchedVersion
Java_com_cxincx_rstar_RstarNotificationListener_nativeOnNotification
Java_com_cxincx_rstar_WatchedPackages_nativeRefreshWatched
Java_com_cxincx_rstar_WatchedPackages_nativeWatchedVersion"

if [ -z "$readelf" ] || [ -z "$nm" ]; then
  echo "FAIL: 未找到 Android NDK 的 llvm-readelf/llvm-nm（ANDROID_HOME=${sdk:-未设置}，NDK=${ndk:-未找到}），原生检查不能跳过"
  fail=1
else
  for so in "$so_arm" "$so_x86"; do
    [ -f "$so" ] || continue
    abi=$(basename "$(dirname "$so")")
    load_report=$("$readelf" -l "$so" 2>/dev/null | awk '
      $1 == "LOAD" { loads++; if (tolower($NF) != "0x4000") bad = 1 }
      END { printf "%d %d\n", loads + 0, bad + 0 }')
    loads=${load_report%% *}
    bad_align=${load_report##* }
    if [ -z "$loads" ] || [ "$loads" -eq 0 ] || [ "$bad_align" -ne 0 ]; then
      echo "FAIL: $so 的 LOAD 段缺失或存在非 0x4000 对齐（LOAD=$loads, bad=$bad_align）"
      fail=1
    else
      echo "native LOAD segments $abi: $loads (all Align 0x4000)"
    fi

    # 不能直接 `nm | grep -q`：grep 命中即退出令 nm 收到 SIGPIPE(141)，
    # pipefail 会把整条管道判失败，明明有符号也报缺符号。先落临时文件再判。
    nm_out=$(mktemp)
    if ! "$nm" -D "$so" >"$nm_out" 2>/dev/null; then
      echo "FAIL: $so 无法读取 JNI 符号（llvm-nm 失败）"
      fail=1
    else
      jni_names_actual=$(awk '$2 ~ /^[Tt]$/ && $3 ~ /^Java_com_cxincx_/ {print $3}' "$nm_out" | sort -u)
      if [ "$jni_names_actual" != "$jni_names_expected" ]; then
        echo "FAIL: $so 的 Java_com_cxincx_* JNI 符号集合与基线 15 个不一致"
        diff <(printf '%s\n' "$jni_names_expected") <(printf '%s\n' "$jni_names_actual") || true
        fail=1
      else
        echo "native JNI symbols $abi: 15 names match baseline"
      fi
    fi
    rm -f "$nm_out"
  done

  # 当前 auto_jni.rs 的 15 个 pub extern "system" fn 声明块：空白折叠、排序后与基线摘要比对。
  PY_BIN=""
  if command -v python >/dev/null 2>&1; then
    PY_BIN=python
  elif command -v python3 >/dev/null 2>&1; then
    PY_BIN=python3
  fi
  jni_digest=""
  if [ -n "$PY_BIN" ]; then
    jni_digest=$("$PY_BIN" - <<'PY'
import hashlib, re
src = open("crates/rstar-bridge/src/auto_jni.rs", encoding="utf-8").read()
decls = [
    m.group(0)
    for m in re.finditer(
        r'pub\s+extern\s+"system"\s+fn\s+(Java_com_cxincx_[A-Za-z0-9_]+)\b[\s\S]*?\{',
        src,
    )
]
norm = sorted(re.sub(r"\s+", " ", d).strip() for d in decls)
print(hashlib.sha256("\n".join(norm).encode("utf-8")).hexdigest())
PY
)
  fi
  jni_digest_expected="ef127e0deff976ab71e36036601d981c08a1761262410aa2ce6bb211cf7747c1"
  if [ -z "$PY_BIN" ]; then
    echo "FAIL: 未找到 Python，无法核对 auto_jni.rs 的 JNI 声明签名摘要"
    fail=1
  elif [ "$jni_digest" != "$jni_digest_expected" ]; then
    echo "FAIL: auto_jni.rs 的 15 个 JNI 声明签名摘要与基线不一致（got '$jni_digest'）"
    fail=1
  else
    echo "native JNI declaration digest: $jni_digest (15 declarations unchanged)"
  fi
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
