# 规则包 v2 测试向量目录（骨架）

本目录是 `rule-pack-v2` 共享测试向量的存放位置，在 V2-0 阶段只提供骨架文件与约定说明：

- [`schema-cases.skeleton.json`](schema-cases.skeleton.json)：V2-0 骨架用例清单（覆盖 `schema: 2` 合法最小包、`min_engine_required`、`unsupported_schema`、旧 v1 解析器读真实 v2 包报 `unsupported_rule_feature`、非官方包禁写 `redPacketIn` 等核心校验点），仅作结构占位与 V2-1 编写依据。
- `validation-cases.json`（**待 V2-1 产出**）：正式共享静态校验向量，供 Rust（`v2schema.rs`/`v2compile.rs`）、Python（`rule_validate.py`）与 Dart 子集（V2-1D 拒绝码/分派/错误映射）消费。
- `simulate-cases.json`（**待 V2-2 产出**）：正式共享运行期模拟向量，覆盖 11 原语族、命名冻结内核、V2-S 扫描顺序/索引/页级 `emit`、`stop` 三态、不可关闭闸门、OCR 币种/否定/诊断与 `emit.sourcePolicy`。

## 信封约定（对齐 v1，升级 `spec`）

- 顶层：`{ "vectorSchema": 2, "suite": "validation" | "simulate", "spec": "rule-pack-v2", "cases": [...] }`。
- 每个 case 须有唯一 kebab-case `id`；所有测试输入必须为合成数据，不含真实账单、截图、凭据或 PII。
- 正式向量落地时须同步更新 `scripts/check-rule-skill.sh` 的 `FROZEN` 清单。
