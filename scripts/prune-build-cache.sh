#!/usr/bin/env bash
# prune-build-cache.sh — Rust 编译废料体积管理（上限 25GiB）
# 管理对象：workspace target/ + cargo registry（src/cache）+ cargo git db
# 策略（由新到旧、代价小到大）：
#   1. 删 target 下所有 incremental 增量目录（纯废料，删了只影响下次编译速度）
#   2. 删 registry/src 里最旧的已解包源码（可从 .crate 缓存重新解包）
#   3. 删 target 下最旧的构建目录（target/*，如某个 android target 的 debug）
#   4. 删 registry/cache 里最旧的 .crate 包
# 用法：prune-build-cache.sh [--dry-run]   （ZCode hook 每 10 次 Bash 调用自动跑一次）
set -u
LIMIT_GB=25
LIMIT_MB=$((LIMIT_GB * 1024))
W="$(cd "$(dirname "$0")/.." && pwd)"
DIRS_WASTE_TARGET="$W/target"
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
DIRS_REG_SRC="$CARGO_HOME_DIR/registry/src"
DIRS_REG_CACHE="$CARGO_HOME_DIR/registry/cache"
DIRS_REG_GITDB="$CARGO_HOME_DIR/git/db"
LOG="$W/scripts/prune.log"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

# ---- 节流：每 10 次 Bash 调用才真正检查一次（hook 每次 Bash 后都会调本脚本）----
CT="${TEMP:-/tmp}/rstar-prune.counter"
if [ "$DRY" = "0" ]; then
  n=$(( $(cat "$CT" 2>/dev/null || echo 0) + 1 ))
  echo "$n" >"$CT" 2>/dev/null
  if [ "$n" -ne 1 ] && [ $((n % 10)) -ne 0 ]; then exit 0; fi
fi

size_mb() { du -sm "$1" 2>/dev/null | cut -f1; }

total=0
for d in "$DIRS_WASTE_TARGET" "$DIRS_REG_SRC" "$DIRS_REG_CACHE" "$DIRS_REG_GITDB"; do
  if [ -d "$d" ]; then s=$(size_mb "$d"); total=$((total + ${s:-0})); fi
done
if [ "$total" -le "$LIMIT_MB" ]; then exit 0; fi
overflow=$((total - LIMIT_MB))
log "over: total=${total}MB limit=${LIMIT_MB}MB overflow=${overflow}MB"

run() {
  if [ "$DRY" = "1" ]; then log "DRY would: $*"; else log "rm: $*"; eval "$@"; fi
}

# 阶段1：incremental 目录
while [ "$overflow" -gt 0 ]; do
  incs=$(find "$DIRS_WASTE_TARGET" -maxdepth 4 -type d -name incremental 2>/dev/null | head -1)
  [ -z "$incs" ] && break
  s=$(size_mb "$incs") || s=0
  run "rm -rf '$incs'"
  overflow=$((overflow - ${s:-0}))
done

# 阶段2/4：registry src 与 cache，按 mtime 从旧到新删到够
prune_by_age() { # $1=dir $2=pattern
  local d="$1" pat="$2"
  [ -d "$d" ] || return 0
  # shellcheck disable=SC2012
  while [ "$overflow" -gt 0 ]; do
    oldest=$(ls -1dt "$d"/$pat/* 2>/dev/null | tail -1)
    [ -z "$oldest" ] && break
    s=$(size_mb "$oldest") || s=0
    run "rm -rf '$oldest'"
    overflow=$((overflow - ${s:-0}))
  done
}
prune_by_age "$DIRS_REG_SRC" "*"

# 阶段3：target 顶层目录（各 target/ 组合）从旧到新
if [ "$overflow" -gt 0 ] && [ -d "$DIRS_WASTE_TARGET" ]; then
  while [ "$overflow" -gt 0 ]; do
    oldest=$(ls -1dt "$DIRS_WASTE_TARGET"/*/ 2>/dev/null | tail -1)
    [ -z "$oldest" ] && break
    s=$(size_mb "$oldest") || s=0
    run "rm -rf '$oldest'"
    overflow=$((overflow - ${s:-0}))
  done
fi
prune_by_age "$DIRS_REG_CACHE" "*"
prune_by_age "$DIRS_REG_GITDB" "*"

log "done, remaining_overflow=$overflow"
exit 0
