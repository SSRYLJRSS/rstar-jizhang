# 规则包 v2 测试向量目录（骨架）

本目录是 `rule-pack-v2` 共享测试向量的存放位置，在 V2-0 阶段只提供骨架文件与约定说明：

- [`schema-cases.skeleton.json`](schema-cases.skeleton.json)：V2-0 骨架用例清单（覆盖合法最小包、缺省 `minEngine` 与 `minEngine: 1` 均报 `min_engine_required`、`schema: 3` 报 `unsupported_schema`、旧 v1 解析器读真实 v2 包报 `unsupported_rule_feature`、完整第三方 `schema: 2` 包写 `redPacketIn` 在 `apps[0].rules[0].emit.sourcePolicy` 报 `invalid_json`）。仅作结构占位与 V2-1 编写依据；所有样本均为完整可按规范推导首错的合成对象。
- [`validation-cases.json`](validation-cases.json)（V2-1 产出，V2-2 I0 增补）：正式共享静态校验向量（221 条：原 187 条保持不动 + I0 追加 34 条，覆盖全部 11 个稳定错误码、首错字段顺序、严格 JSON、上限边界、`defs` DAG/环、`emit.sourcePolicy`、OCR/模板/类型约束、`a11y.extraActivities` 直接 `source` 与 `in`/`notIn` 动态 `values.source`、`extract.kind:"standaloneAmount"`（含 `valueRef` 解析边界与畸形包装）、一至三轮 Codex 与 OpenCode 复核回归反例及旧 v1 解析器拒码向量），供 Rust（`v2schema.rs`/`v2compile.rs`）、Python（`rule_validate.py`）、`scripts/check-rule-v2-parity.py --validation` 与 Dart 子集（V2-1D）消费。
- `simulate-cases.json`（**待 V2-2 I7 产出**）：正式共享运行期模拟向量，覆盖 11 原语族、命名冻结内核、V2-S 扫描顺序/索引/页级 `emit`、`stop` 三态、不可关闭闸门、OCR 币种/否定/诊断与 `emit.sourcePolicy`。

## 信封约定

- **正式向量**（V2-1/V2-2）：`{ "vectorSchema": 2, "suite": "validation" | "simulate", "spec": "rule-pack-v2", "cases": [...] }`。
- **V2-0 骨架文件**（`schema-cases.skeleton.json`）：使用 `"suite": "validation-skeleton"` 并允许附加 `"status"` 说明字段，避免被误认作已冻结的正式校验套件。
- 每个 case 须有唯一 kebab-case `id`；所有测试输入必须为合成数据，不含真实账单、截图、凭据或 PII。
- 正式向量落地时须同步更新 `scripts/check-rule-skill.sh` 的 `FROZEN` 清单。
