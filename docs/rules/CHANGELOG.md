# 规则规范与作者工具变更记录

本文件只追加，记录 `docs/rules/` 冻结规范配套内容、共享测试向量与规则作者 Skill 工具的变化；规范语义变更须新 ADR（必要时新 schema 版本），不得原地改 v1 语义。

- 2026-12-19 | **规则作者 Skill 与零依赖 Python 工具（C5，ADR-0084）**：
  - 仓库新增 `skills/rstar-rule-author/`：`SKILL.md`（front matter 仅 `name`/`description`，6 步工作流与导航，链接指向 `../../docs/rules/`）、`VERSION=1`、`references/{authoring-tutorial,evidence-collection,publishing-and-updates,troubleshooting}.md`、`templates/{minimal,multi-version}.json`（合法 v1 合成模板）、`scripts/{validate_rule_pack,simulate_rule_pack,self_test}.py` 与共享实现 `scripts/{rule_common,rule_validate,rule_sim}.py`。仓库 Skill 源不复制规范/示例/向量。
  - `validate_rule_pack.py`：严格 JSON（1 MiB、gzip/zip 魔数、UTF-8/单个开头 BOM、字符串感知探针、深度 32、字符串 4096 字节、集合 2000、数字文法/64 字节、重复键/孤立代理/尾垃圾）与 §3 固定字段顺序校验；退出码 0/1/2；`--json` 与 `--lint`（warnings：`no_positive_when`、`unused_scene`、`missing_examples`、`currency_ignored`）；错误不含绝对路径/原文。
  - `simulate_rule_pack.py`：按 `--pack`（`importedAtMs=0`）、`--fixture`、可选 `--overrides`（整体替代）运行 §4 运行语义（模式闸门、版本组/自动/手选/ignore/stale、label/pair、extract/金额/UTC+8 时间/orderId、emit 回退、OCR 币种分层 `ocr_invalid_currency`/`ocr_currency_mismatch`）；`--json` 固定键序紧凑输出；退出码 0/1/2。
  - `self_test.py --root <dir>`：仓库根与打包 Skill 根双探测；校验规范 md sha256 与 sha 文件、三个向量信封/下限/必需 id、全部 validation 与 simulate 用例、examples；override 仅校验信封/必需 id/下限/形状。当前向量：validation 130、simulate 55、override 21。
  - 打包与门禁：新增 `scripts/package_rule_skill.py`（临时目录顶层 `rstar-rule-author/`，规范 md 与 sha 文件逐字节复制无头注，复制 examples/test-vectors/scripts/templates/references/SKILL.md/VERSION，改写 SKILL.md 与教程中 `docs/rules/` 链接为包内相对路径，生成 `references/SOURCES.md` 与 `SHA256SUMS`，校验规范 sha，默认输出 `dist/rstar-rule-author-skill-v1.zip`，不提交）；新增 `scripts/check-rule-skill.sh` 并接入 `scripts/gate.sh`。
  - `docs/rules/README.md` 补最终链接与用法；`docs/maintenance/pitfalls.md`、`docs/maintenance/release.md`、`docs/history/CHANGELOG.md` 记录 Python 要求、打包/分发/隐私/清理说明。
