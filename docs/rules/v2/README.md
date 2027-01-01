# 规则包 v2 文档与规范目录

本目录存放 R星记账规则包 v2（`schema: 2`、`minEngine: 2`）的冻结规范、合成示例与测试向量骨架。App 只编译与运行本规范；上级目录的 [v1 冻结规范](../README.md) 仅为仓库历史审计资产，不构成 App 导入兼容承诺（[ADR-0108](../../adr/ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)）。

> 注意：上级 `docs/rules/` 下的 9 个 v1 冻结文件受 `scripts/check-rule-skill.sh` 固定摘要保护，任何 v2 改动都不得触碰它们。本目录的所有文件同样纳入 `scripts/check-rule-skill.sh` 的 `FROZEN` 清单，并保持 LF 行尾（根 `.gitattributes` 固定 `docs/rules/** -text`）。

## 文件清单

- [`rule-pack-v2.md`](rule-pack-v2.md)：规则包 v2 冻结规范正文（类型系统、模板文法、11 原语族与有界 `branch`、命名冻结内核、V2-S 扫描序/索引/切片/页级 `emit` 语义、`stop` 三态、不可关闭闸门、`emit.sourcePolicy`、OCR 保守语义与诊断、全 App P1 护栏与账户归一、错误码、上限与单轨 v2 Feed）。
- `rule-pack-v2.sha256`：`rule-pack-v2.md` 原始 LF 字节的 SHA-256，格式 `<64 位小写 hex>  rule-pack-v2.md`。在 `docs/rules/v2/` 下执行 `sha256sum -c rule-pack-v2.sha256` 校验。
- [`examples/minimal.json`](examples/minimal.json)：最小可用 `schema: 2` 合成示例（单 App、单场景、单 `a11y` 规则）。
- [`examples/full-features.json`](examples/full-features.json)：全特性合成示例，覆盖全部 11 原语族、有界 `branch`、命名冻结内核引用、`afterIndex`/`matchedIndex`/`intCmp`/`sliceFromNode`/`afterAnyKey`、`emit.empty`、`emit.sourcePolicy`、`a11y`/`notice`/`ocr` 三模式及嵌套模板路径。
- [`test-vectors/README.md`](test-vectors/README.md)、[`test-vectors/schema-cases.skeleton.json`](test-vectors/schema-cases.skeleton.json)、[`test-vectors/validation-cases.json`](test-vectors/validation-cases.json)、[`test-vectors/p1-package-spec-cases.json`](test-vectors/p1-package-spec-cases.json) 与 [`test-vectors/simulate-cases.json`](test-vectors/simulate-cases.json)：测试向量骨架与正式共享向量（225 条静态校验 / 210 条运行期模拟 / 18 条 P1 包名护栏正反例）。校验向量覆盖全部 11 个稳定错误码、`a11y.extraActivities`、`extract.kind:"standaloneAmount"`、OCR 探针与几何/索引边界；P1 向量由 Rust 与 Python 共用；模拟向量按 §7.2 的 13 字段严格对拍 `expect == Rust == Python`，覆盖单一 `a11y` 后置闸门、OCR 失败页先于版本、`select.anchor.at` 过滤后序列下标、`intCmp` 同型、C4 过滤与乱序/极端坐标几何。
- [`references/category-expense-default.md`](references/category-expense-default.md)：`categoryFor` 冻结默认 `categoryExpense` 顺序表（147 条全量，供 Rust/Python 双端与 V2-4 审计直接使用）。

## 合成数据与包名说明

示例与骨架中的规则 ID、文本、商户、金额、订单号、保留域名（`*.invalid`）均为合成数据，不含真实账单、截图、凭据或 PII。`schema: 2` 允许第三方 App 按 P1 护栏进入 `packageNames`；本目录示例仍只使用 `CANONICAL_APPS` 中的公开应用包名作为模式匹配键，第三方场景使用合成包名（如 `com.example.*`）。

## 关联文档与后续卡片

- 决策记录：[ADR-0102](../../adr/ADR-0102-rule-pack-v2.md)
- 单轨运行时与 P1 护栏：[ADR-0108](../../adr/ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)
- 运行期契约修订：[ADR-0104](../../adr/ADR-0104-rule-pack-v2-golden-alignment.md)（单一 `a11y` 后置硬闸门、OCR 版本前探针、变量 `anchor.at`、`intCmp` 同型与 OCR 几何统一）
- 最难题分支验证：V2-S 结论已并入 [ADR-0102](../../adr/ADR-0102-rule-pack-v2.md) 与规范正文
- 实施顺序（串行）：V2-0（本目录定稿）→ V2-1（Rust/Python 校验器与 `validation-cases.json`）→ V2-1D（Dart 最小封套）→ V2-2（求值器/内核/闸门与 `simulate-cases.json`）→ V2-3（Skill 1.1.0）→ V2-4（单轨官方 v2 源与 38/38 真实内置 oracle 审计；历史结果，v5 起官方源收敛 4 App，见 ADR-0112）→ V2-5（golden/分支矩阵/`gate.sh` 接入）→ V2-6（4 条 v2 URL/consent 1/删迁移 API/FRB 与 `.so`）→ V2-6S（随包官方 v2 种子）→ V2-7（77-C 删内置）。
- 门禁接入：`scripts/check-rule-skill.sh` 已把本目录全部文件纳入 `FROZEN` 固定摘要清单；9 个 v1 冻结文件摘要保持不变。
