#!/usr/bin/env bash
# RP-41：release APK 发布门禁检查。
#
# 用法：bash scripts/verify_release_apk.sh <app-release.apk> [minVersionCode] [tag]
#
# 校验：
#   1. 只含受支持 ABI（arm64-v8a、x86_64），不打包 armeabi-v7a；
#   2. 每个 ABI 的 libflutter.so 与 librstar_bridge.so 成对存在；
#   3. release 签名合法（apksigner verify）；存在 debug 证书时告警；
#   4. versionCode 大于给定下限（默认 1）；
#   5. 可选 tag（形如 v1.1.0）：断言 APK versionName 等于 tag 去掉前导 v。
#
# 任一失败返回非 0。不修改 APK，只读检查。

set -euo pipefail

APK="${1:-}"
MIN_CODE="${2:-1}"
TAG="${3:-}"

if [[ -z "$APK" || ! -f "$APK" ]]; then
  echo "用法: $0 <app-release.apk> [minVersionCode] [tag]" >&2
  exit 2
fi

if [[ -n "$TAG" && ! "$TAG" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "FAIL: tag 参数必须形如 vX.Y 或 vX.Y.Z（收到：$TAG）" >&2
  exit 1
fi

fail() { echo "FAIL: $*" >&2; exit 1; }

echo "== APK: $APK"

# 1/2. ABI 与原生库配对
ENTRIES="$(unzip -Z1 "$APK" | grep '^lib/' || true)"
if [[ -z "$ENTRIES" ]]; then
  fail "APK 内没有 lib/<abi>/ 原生库"
fi

ABIS="$(echo "$ENTRIES" | cut -d/ -f2 | sort -u)"
echo "ABI: $(echo "$ABIS" | tr '\n' ' ')"
for abi in $ABIS; do
  case "$abi" in
    arm64-v8a|x86_64) ;;
    *) fail "出现不受支持的 ABI: $abi（只允许 arm64-v8a、x86_64）" ;;
  esac
done
for abi in arm64-v8a x86_64; do
  grep -qx "$abi" <<<"$ABIS" || fail "缺少受支持 ABI: $abi"
  grep -q "^lib/$abi/libflutter.so$" <<<"$ENTRIES" \
    || fail "lib/$abi/libflutter.so 缺失"
  grep -q "^lib/$abi/librstar_bridge.so$" <<<"$ENTRIES" \
    || fail "lib/$abi/librstar_bridge.so 缺失（Flutter 与 Rust 库不成对）"
done
echo "OK: ABI 与原生库成对"

# 3. 签名
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$SDK_DIR" ]]; then
  SDK_DIR="/c/Users/${USER:-$USERNAME}/AppData/Local/Android/Sdk"
fi
APKSIGNER="$(ls -1 "$SDK_DIR"/build-tools/*/apksigner.bat "$SDK_DIR"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1 || true)"
if [[ -z "$APKSIGNER" ]]; then
  echo "WARN: 未找到 apksigner，跳过签名校验" >&2
else
  if ! "$APKSIGNER" verify --print-certs "$APK" > /tmp/rstar_apk_certs.txt 2>&1; then
    cat /tmp/rstar_apk_certs.txt >&2
    fail "APK 签名校验失败"
  fi
  CN="$(grep -m1 'Signer #1 certificate DN:' /tmp/rstar_apk_certs.txt || true)"
  echo "$CN"
  if grep -qi 'Android Debug' <<<"$CN"; then
    fail "release APK 使用了 debug 证书（Android Debug）"
  fi
  echo "OK: release 签名"
fi

# 4. versionCode
CODE=""
NAME=""
AAPT="$(ls -1 "$SDK_DIR"/build-tools/*/aapt2.exe "$SDK_DIR"/build-tools/*/aapt.exe 2>/dev/null | sort -V | tail -1 || true)"
if [[ -n "$AAPT" ]]; then
  BADGING="$("$AAPT" dump badging "$APK" 2>/dev/null | head -1 || true)"
  CODE="$(echo "$BADGING" | sed -n "s/.*versionCode='\([0-9]*\)'.*/\1/p")"
  NAME="$(echo "$BADGING" | sed -n "s/.*versionName='\([^']*\)'.*/\1/p")"
  echo "versionCode=$CODE versionName=$NAME"
  if [[ -n "$CODE" && "$CODE" -le "$MIN_CODE" ]]; then
    fail "versionCode=$CODE 未大于上一发布版下限 $MIN_CODE"
  fi
  echo "OK: versionCode 门禁"
else
  if [[ -n "$TAG" ]]; then
    fail "指定了 tag=$TAG 但未找到 aapt/aapt2，无法断言 versionName"
  fi
  echo "WARN: 未找到 aapt/aapt2，跳过 versionCode 校验" >&2
fi

# 5. tag 与 versionName 一致（发布不变式：tag 严格等于 v<versionName>）
if [[ -n "$TAG" ]]; then
  EXPECT="${TAG#v}"
  if [[ -z "$NAME" ]]; then
    fail "无法读取 APK versionName，不能与 tag=$TAG 比对"
  fi
  if [[ "$NAME" != "$EXPECT" ]]; then
    fail "versionName=$NAME 与 tag=$TAG 不一致（应为 $EXPECT）"
  fi
  echo "OK: versionName 与 tag 一致（$TAG）"
fi

echo "全部检查通过"
