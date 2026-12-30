#!/usr/bin/env bash
# 文档门禁：相对 Markdown 链接必须能解析；AGENTS.md 里的仓库内路径必须存在；
# 指向 AGENTS.md 的章节主题名必须是它真实存在的 `##` 标题。
# 裸文件名不查（它们在正文里通常是泛称），`../` 与 reference/ 属于只读外部区，跳过。
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-docs: 不在 git 仓库里"
  exit 2
}
ROOT=$(pwd)
ROOT_REAL=$(realpath -m "$ROOT" 2>/dev/null || printf '%s' "$ROOT")
fail=0
violations=$(mktemp)
trap 'rm -f "$violations"' EXIT

# 1) docs/**/*.md 与 AGENTS.md 的相对链接。
while IFS= read -r file; do
  [ -f "$file" ] || continue
  dir=$(dirname "$file")
  while IFS= read -r target; do
    case "$target" in
      http://*|https://*|mailto:*|tel:*|'#'*) continue ;;
    esac
    path=${target%%#*}
    [ -n "$path" ] || continue
    case "$path" in
      /*) continue ;;
    esac
    # `../../../x.md` 之类会绕出仓库根：目标是父工作区/本机参考文件，仓库里本就没有，不判断链。
    resolved=$(cd "$dir" 2>/dev/null && realpath -m "$path" 2>/dev/null || true)
    case "$resolved" in
      "$ROOT_REAL"/*) ;;   # 仓库内，继续查存在性
      *) continue ;;       # 仓库外，视为外部引用，跳过
    esac
    if [ ! -e "$dir/$path" ]; then
      # docs/rules/** 冻结不可改；Skill 2.0.0 删除包内 v1 文档/模板后，冻结的
      # docs/rules/README.md 仍保留指向这些旧路径的历史链接，只豁免下列精确组合。
      case "$file -> $target" in
        "docs/rules/README.md -> ../../skills/rstar-rule-author/references/authoring-tutorial.md"|\
        "docs/rules/README.md -> ../../skills/rstar-rule-author/references/evidence-collection.md"|\
        "docs/rules/README.md -> ../../skills/rstar-rule-author/templates/minimal.json"|\
        "docs/rules/README.md -> ../../skills/rstar-rule-author/templates/multi-version.json")
          continue ;;
      esac
      echo "$file -> $target" >>"$violations"
    fi
  done < <(grep -oP '\]\(\K[^)[:space:]]+' "$file" 2>/dev/null || true)
done < <(find docs -type f -name '*.md' | sort; echo AGENTS.md)

# 2) AGENTS.md 内带 `/` 的仓库内路径（反引号与链接目标都算）。
if [ -f AGENTS.md ]; then
  while IFS= read -r raw; do
    # 去掉反引号 / Markdown 链接语法，按空白拆成候选 token。
    clean=$(printf '%s' "$raw" | sed -e 's/^`//' -e 's/`$//' -e 's/^](//' -e 's/)$//')
    for tok in $clean; do
      tok=$(printf '%s' "$tok" | sed -e 's/[.,;:!?]$//')
      case "$tok" in
        */*) ;;
        *) continue ;;
      esac
      case "$tok" in
        /*|../*|reference/*) continue ;;
      esac
      first=${tok%%/*}
      # 只有首段是仓库根下真实条目时才当路径；否则是散文里的箭头/名称串。
      [ -e "$ROOT/$first" ] || continue
      if grep -q '[?*[]' <<<"$tok"; then
        found=0
        for hit in $ROOT/$tok; do
          [ -e "$hit" ] && found=1
        done
        [ "$found" -eq 1 ] || echo "AGENTS.md -> $tok（glob 无匹配）" >>"$violations"
      else
        [ -e "$ROOT/$tok" ] || echo "AGENTS.md -> $tok" >>"$violations"
      fi
    done
  done < <(grep -oP '`[^`]+`|\]\([^)]+\)' AGENTS.md 2>/dev/null || true)
fi

# 3) `AGENTS.md『章节名』`：章节名必须逐字命中 AGENTS.md 的 `## ` 标题。
# 自测负例：把任一处有效主题名（如『数据与账务』）临时改成不存在的名字（如『账务』），
# 本脚本必须 FAIL 并指出文件:行；改回后复绿。
if [ -f AGENTS.md ]; then
  sections=$(grep -oP '^## \K.*' AGENTS.md)
  while IFS= read -r hit; do
    loc=${hit%:*}
    name=${hit##*『}
    name=${name%』*}
    if ! grep -Fxq "$name" <<<"$sections"; then
      echo "${loc%:*}:${loc##*:} -> AGENTS.md『$name』（无此章节）" >>"$violations"
    fi
  # 扫描自身含判据字面量（注释与报错文本），不参与自检。
  done < <(git grep -n -o -E 'AGENTS\.md(`|\)|\])?『[^』]+』' -- . ':(exclude)scripts/check-docs.sh' 2>/dev/null || true)
fi

if [ -s "$violations" ]; then
  echo "FAIL: 相对链接或仓库内路径无法解析："
  sed 's/^/  /' "$violations"
  fail=1
else
  echo "check-docs: 通过"
fi
exit "$fail"
