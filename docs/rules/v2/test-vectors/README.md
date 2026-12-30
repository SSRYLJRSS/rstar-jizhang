# 规则包 v2 测试向量目录

本目录是 `rule-pack-v2` 共享测试向量的存放位置：

- [`schema-cases.skeleton.json`](schema-cases.skeleton.json)：V2-0 骨架用例清单（覆盖合法最小包、缺省 `minEngine` 与 `minEngine: 1` 均报 `min_engine_required`、`schema: 3` 报 `unsupported_schema`、完整第三方 `schema: 2` 包写 `redPacketIn` 在 `apps[0].rules[0].emit.sourcePolicy` 报 `invalid_json`）。仅作结构占位与 V2-1 编写依据；所有样本均为完整可按规范推导首错的合成对象。
- [`validation-cases.json`](validation-cases.json)：正式共享静态校验向量（225 条），覆盖全部 11 个稳定错误码、首错字段顺序、严格 JSON、上限边界、`defs` DAG/环与选择器调用帧、`emit.sourcePolicy`、OCR/模板/类型约束、`a11y.extraActivities`、`extract.kind:"standaloneAmount"`、`intCmp` 同型与 `select.anchor.at` 变量下标，供 Rust（`v2schema.rs`/`v2compile.rs`）、Python（`rule_validate.py`）、`scripts/check-rule-v2-parity.py --validation` 与 Dart 子集（V2-1D）消费。
- [`p1-package-spec-cases.json`](p1-package-spec-cases.json)：P1 全 App 包名护栏共享正反例（18 条），同时被 Rust `v2schema` 单元测试与 Python `rule_validate.py` 自测消费，锁定基础护栏与 `a11y`/`notice`/`ocr` 模式谓词的双端一致。
- [`simulate-cases.json`](simulate-cases.json)：正式共享运行期模拟向量（202 条），按 §7.2 冻结的 13 字段输出严格比对 `expect == Rust == Python`。覆盖：
  - 全部 13 个 OCR 错误变体（含 `NoText`/`UnsupportedPackage`/`ListPage` 前置闸门、`SceneDisabled`/`ModeDisabled` 小写诊断、`VersionMismatch` → `no_rule_matched`、`NoAmount` → `amount_invalid`、非金额 `extract_ambiguous` → `NoRule`、`MultipleAmounts`/`CurrencyAmbiguous`/`DirectionAmbiguous`/`NoTime`/`FailedPage` 聚合与 `ocr:<Variant>` 令牌的 `stop` 路径；6 个 `ocr-token-*-continue` 向量均以随后候选命中收尾，令牌 `continue` 后终态 `no_match`/`validation_failed` 尚未单列向量）；
  - `extract.kind:"standaloneAmount"` 正反例：唯一命中、0 命中（`NoAmount`/`amount_invalid`）、多命中（`MultipleAmounts`/`extract_ambiguous`）、缺上下文、显式 `[]`、自定义 `contextAnchors`、被排除行仍可命中锚点、`excludePairs` 与参与行 `minConfPermille`；
  - 单一 `a11y` 后置硬闸门：规则内 `stop` 在命中前仍优先；命中后先判 `detail_stale`，再判白名单包的 `refund_marker`；闸门优先于覆盖阻断，保留 `page`/`sceneId`/规则，白名单包保留 `accountName`，`parse_other` 清空全部 5 个 hints；
  - OCR 版本前探针与过滤：`ocr:FailedPage` 与无 `reason` 锚点探针先于版本检查、共享预算、不重复计费；C4 金额误入商户过滤区分金额与普通文本；
  - `select.anchor.at` 过滤后序列下标：先 `afterIndex`/`where` 后取变量位置，再叠加顶层 `offset`，缺失/非整数/越界走 `onMissing`；`defs.selectors` 在调用帧校验 `int`；
  - 乱序与极端几何：`OrderedLines` 统一行分组/排序、`time` 与 `when` 返回原始行下标和 `minConfPermille`，±10^12 坐标与越界置信度按 `COORD_CLAMP`/`[0,1000]` 夹紧后 Rust == Python；
  - 预算与诊断：rule/pack/event 三级预算、`take:"all"` 与 `extraActivities` 的 `>256` 边界、`budgetExceeded`、`ocrDiag`、`reasonCode`/`reasonText` 与 trace 驱动案例；
  - 三模式（a11y/notice/ocr）、内置/订阅/官方 v2 包、`no_match`、空草稿、disabled 不切源、`preferredPackId` 与 `importedAtMs` 排序、`categoryOverrides`、`extraActivities`、`sourcePolicy`、版本组/未知版本/手动版本组、`validate` 的 `continue`/`stop` 及 `map`/`direction`/`time`/`select`/`transform`/`defs`/`when` 等原语分支；
  - `category` 覆盖：`branch`、`budget-event`、`budget-extra-activities`、`budget-pack`、`budget-rule`、`budget-take-all`、`category-override`、`defs`、`direction`、`extra-activities`、`extract`、`gate`、`map`、`matched`、`ocr-error`、`ocr-filter`、`ocr-geometry`、`ocr-probe`、`ocr-token`、`ordering`、`override-block`、`select`、`source`、`stage-gate`、`standalone`、`time`、`trace-budget`、`trace-reason`、`transform`、`validate`、`version`、`when`。
  - 状态：从 I6 的缺省 skip 转为 **I7 必跑**；`self_test.py --v2` 在 `docs/rules/v2/test-vectors/simulate-cases.json` 缺失时直接失败（`v2-simulate: vector_missing`），不再打印 `v2-simulate: skip`。

## 信封约定

- **正式向量**（V2-1/V2-2）：`{ "vectorSchema": 2, "suite": "validation" | "simulate", "spec": "rule-pack-v2", "cases": [...] }`。
- **V2-0 骨架文件**（`schema-cases.skeleton.json`）：使用 `"suite": "validation-skeleton"` 并允许附加 `"status"` 说明字段，避免被误认作已冻结的正式校验套件。
- 每个 case 须有唯一 kebab-case `id`；所有测试输入必须为合成数据，不含真实账单、截图、凭据或 PII。
- 正式向量落地时须同步更新 `scripts/check-rule-skill.sh` 的 `FROZEN` 清单。

`simulate-cases.json` 每条 case 的输入形状为 `{ id, category, packs: [{ importedAtMs, pack }], fixture, overrides, preferredPackId, ruleset? }`，`expect` 为 §7.2 冻结的 13 字段对象。`preferredPackId` 可为 `null`，`ruleset` 按需提供；所有 `packs`/`fixture`/`overrides`/`ruleset` 均为合成数据。

## simulate 运行与 Dump 约定

```bash
cargo test -p rstar-autoparse v2_simulate_parity
python scripts/check-rule-v2-parity.py --validation
python scripts/check-rule-v2-parity.py --simulate
python scripts/check-rule-v2-parity.py --all
python skills/rstar-rule-author/scripts/self_test.py --v2
bash scripts/check-rule-skill.sh
```

- `cargo test -p rstar-autoparse v2_simulate_parity` 运行库内 `v2_simulate_parity_vectors`、`v2_simulate_parity_budget_and_trace_gates` 及 I5 既有 `v2_simulate_parity_*` 回归测试，直接对拍 `expect == Rust`，并保留内部预算/trace/闸门断言；`scripts/check-rule-v2-parity.py --simulate` 使用同一 cargo filter。
- `RSTAR_V2_SIM_PARITY_DUMP=<path>`：`v2_simulate_parity_vectors` 额外写出 JSON 数组 `[{"id":"<caseId>","result":{...§7.2 13 字段...}}]`，供 `scripts/check-rule-v2-parity.py --simulate` 读取并与 Python `simulate_v2_packs` 做三方严格比对（失败时报告首个 caseId 与差异路径）。
- `scripts/check-rule-v2-parity.py --all` 先执行 `--validation`（225 条）再执行 `--simulate`（202 条）；`self_test.py --v2` 同时全量比对 validation 225 条、simulate 202 条与 P1 包名向量 18 条，类型严格相等。
- 本目录下全部文件受 `scripts/check-rule-skill.sh` 的 `FROZEN` 精确 SHA-256 保护，修改向量或本文档后须同步更新对应摘要（9 个 v1 摘要保持不变）。
