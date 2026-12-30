# ADR-0103：规则包 v2 运行期语义澄清、`a11y.extraActivities`、`extract.kind:"standaloneAmount"` 与无侵入 OCR 诊断

> 实施注记（[ADR-0108](ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md)）：本文的版本组与 OCR“先锚点后版本”语义不变；通用 `version_groups` 已由 v1 类型迁至 `rule_common`，历史正文中的 `v1rules` 位置仅表示当时实现。
> 部分被 [ADR-0104](ADR-0104-rule-pack-v2-golden-alignment.md) 修订/取代（单一 `a11y` 后置闸门、OCR 探针、变量 `anchor.at`、`intCmp` 同型与几何统一）。
- 状态：已接受（owner 于 2026-12-25 在 Orca 事项 108 确认选项 1，事件 `e2735`/`e2736`；前序 6 项协调者裁定已写入 V2-2 计划 r7；本 ADR 随 V2-2 I0 落地）
- 背景：V2-1 完成静态校验器与 187 条向量后，V2-2 实施规划（r1–r7 双路多轮复核）发现若干规范与仓库实现之间的运行期契约缺口：动态 `extra_ali_activities` 缺少成员谓词、独立金额行缺少可调用规则原语、OCR “先锚点后版本”与通用 `version_groups` 预过滤冲突、`OcrParsed.rule_id` 类型不宜修改、OCR 诊断错误映射与 `ocr:<Variant>` 令牌规则需冻结、两阶段硬闸门须与 v1/builtin 隔离。按 [`rule-pack-v2.md`](../rules/v2/rule-pack-v2.md) 变更须新增 ADR 的约束，立本 ADR 与规范小修同步冻结。

## 决策

### 1. 独立金额行规则原语 `extract.kind: "standaloneAmount"`（owner 事项 108 选项 1）

- 在规则语言中新增公开 `extract.kind: "standaloneAmount"`（不扩展 P8 `ocr` 的 5 个 action，不采用“引擎隐式自动执行”的选项 2）。
- 仅 `mode == "ocr"` 允许（非 OCR 静态报 `invalid_json`）。
- `source` 按类型接受任意 `array<ocrLine>` 或 `orderedLines`（如 `"ocr.lines"`、`"value:<arrayOcrLinePath>"`、`"value:<orderedLinesPath>"`，与规范 §6.4.1 类型表一致）。
- `params` 固定键序 `excludePairs → contextAnchors`（均可选）：
  - `excludePairs`：`ocr.pairs[]` 数组（≤ 64 项，复用 `field → labelLine → valueLines`），与 `build_generic_excluded(&ordered)` 取并集；越界 `labelLine`/`valueLines` 运行期安全忽略（对齐 `ocr.rs:3398,3402`）。
  - `contextAnchors`：`array<string>` 或 `{ "valueRef": "<key>" }`（缺省为 §8.3 冻结的 23 项 `STANDALONE_AMOUNT_CONTEXT_ANCHORS`；静态/解析后 ≤ 256 项，单条 1..=128 Unicode 标量，空串静态 `invalid_json`；显式空数组 `[]` 合法，表示无任何上下文锚点，运行期必判缺上下文 → `NoAmount`）。
- **`onMultiple`**：仅允许省略或 `"reject"`（`"first"`/`"last"`/`"allSame"` 静态报 `invalid_json`，不得绕开内置 `MultipleAmounts`）。
- **上下文锚点匹配算法**：逐字对标 `ocr.rs:3215-3221`——按 `ordered.lines` 顺序遍历**全部行（含被排除行）**，大小写敏感 `line.text.contains(anchor)`，命中即短路返回 `true`。
- 输出类型：`ocrSignedAmount | missing`（`record{ cents: amountCents, sign: string } | missing`）。
- 失败槽位与诊断：`>1` 命中固定成对记 `(MultipleAmounts, extract_ambiguous)` 并结束当前规则、`Continue` 后续候选；`0` 命中或缺失上下文锚点固定成对记 **`(NoAmount, amount_invalid)`**（不写 `extract_missing` 进 OCR 槽位；`required:false`/缺省时 `as` 绑 `Missing` 且仍记该槽位；`required:true` 时立即 `Continue`，step 级原因同为 `amount_invalid`）；唯一命中时将 `idx` 追加至参与行参与 `min_conf_permille` 诊断。

### 2. `a11y.extraActivities` 与 `in`/`notIn` 动态 `values.source`

- §6.0 新增 `a11y.extraActivities: array<string>`（仅 `mode == "a11y"`；运行期取 `input.extra_ali_activities` 与 `candidates.builtin.extra_ali_activities` 去重并集）。
- §6.1.2 扩展 `in`/`notIn` 的 `values` 支持 `{ "source": "a11y.extraActivities" }`（与 `{ "valueRef": "<key>" }` 互斥单键；对象含未知键先报 `unsupported_rule_feature`；空对象、双键、非 `"a11y.extraActivities"` 或非 `a11y` 模式报 `invalid_json`）。
- 校验器在 `parse_when_root` → `parse_when_v2` → `parse_when_atomic` → `parse_source_type` 与 `parse_select_where` 全链路透传 `mode`；`defs.selectors` 定义期保持无 `mode`，在展开合并后的调用点按规则 `mode` 复核。
- **超限语义（隔离 fail-closed）**：`extra_ali_activities.len() > 256` 时，仅对引用 `a11y.extraActivities` 的 v2 `a11y` 规则返回 `budget_exceeded` 并记诊断；v1 与未引用该 source 的其它规则不受影响。

### 3. OCR 专用两阶段候选顺序（修订规范 §5.1）

- `a11y` 与 `notice` 保持 `source_priority::ordered_packs → App 声明序 → v1rules::version_groups → 规则声明序 → builtin`。
- **`ocr` 不使用通用 `v1rules::version_groups` 预过滤**，改为专用顺序：`ordered_packs` → 按 `package` 与 `mode == Ocr` 过滤（无适用规则包直接 `continue`）→ App 声明序 → 规则声明序 → 先求值 `when`/成功锚点与否定词 → 仅命中后才检查 `rule.version` → `overrides.ignore_version(package)` 为真时跳过版本拒绝且 `version_unknown = false`；缺版本证据时执行并置 `version_unknown = true`；有证据且不匹配时成对记 `(VersionMismatch, no_rule_matched)` 后 `Continue`。
- `Stop` 作用域、覆盖阻断不切源与 builtin 兜底说明保持不变。

### 4. 两阶段硬闸门与 v1/builtin 隔离（§5.2）

- 仅当 v2 pack 通过 `has_applicable_v2_rule(pack, pkg, mode)`（包内存在匹配 `pkg` 的 App 且存在当前 `mode` 规则）时才执行 v2 专属阶段 1/2 闸门；无关 pack 或当前 `mode` 无规则时直接 `continue`，不阻断后续 v1 订阅或 builtin。
- **阶段 1（文本含 `收款详情`，先于规则与 `validate stop`）返回形状**：`page: Unknown`、`scene_id: Unknown`、`draft: null`、`blocked: null`、5 个顶层 hints（`account_name`/`target_account_name`/`category_name`/`merchant`/`order_id`）**全 `null`**。
- **阶段 2（仅 `Matched(BillDetail)` 提交前）返回形状**：清空 `draft: null`、`blocked: null`（**优先于 `apply_override_block`**），**保留 `page: BillDetail`、`scene_id` 与全部 5 个顶层 hints**，短路后续候选。
- 双命中优先级对齐内置（`lib.rs:635-648,693-704`）：`detail_stale`（`reasonText: null`）优先于退款强标记（`reasonCode: "ignored_page"`, `reasonText: "refund_marker"`，用于区分公共 `is_ignored_page` 的 `reasonText: null`）。
- 覆盖阻断不跳过候选求值：被禁用场景/方式的候选仍求值命中；若先执行到 `validate onFail:"stop"` 则按 `Stop` 终止后续候选；若产出 `Matched`，才由 `apply_override_block`/OCR 覆盖分支返回 `scene_disabled`/`mode_disabled`（`draft: null`，不切源，不视为 `Stop`）。
- v1 订阅与 builtin 路径零改动（builtin stale/refund 仍均保留 `account_name`）。

### 5. 无侵入 OCR 诊断（不改 `OcrParsed`）

- 保持 `OcrParsed`、`OcrOutcome` 结构定义及 `parse_ocr`、`parse_ocr_with_overrides`、`parse_ocr_candidates_with_overrides` 签名、返回类型与行为不变。
- 新增 additive 类型/入口 `OcrEvalDiag`、`OcrParsedWithDiag` 与 `ocr::parse_ocr_candidates_with_diag`（`parse_ocr_candidates_with_overrides` 函数体委托给该入口）；V2-4/V2-5 golden 必须消费 `diag.rule_id`。
- `ocrDiag.error` JSON 值一律采用 `OcrParseError::name()` 返回值（其中覆盖禁用为小写 `"scene_disabled"` / `"mode_disabled"`）。

### 6. OCR `ocr:<Variant>` 诊断令牌与 13 变体成对聚合（§6.9 / §8.2 / §8.3）

- 冻结 6 项 `validate.reason` 诊断令牌：`"ocr:FailedPage"`、`"ocr:MultipleAmounts"`、`"ocr:NoAmount"`、`"ocr:NoTime"`、`"ocr:CurrencyAmbiguous"`、`"ocr:DirectionAmbiguous"`。
- 命中 6 项令牌时 **`reasonText` 恒为 `null`**（令牌只进 `ocrDiag.error`/待聚合槽位）；非令牌自定义字符串才写 `reasonText`。
- 完整 **13 变体 `OcrParseError` → 诊断/聚合逐项表**（与 [`rule-pack-v2.md`](../rules/v2/rule-pack-v2.md) §8.3 一一对应，待聚合槽位 `(OcrParseError, ReasonCode)` 成对存储，优先级 `1 > 2 > 3 (同级首个) > 4 > 5 > 6`）：

| `OcrParseError` 变体（共 13 项） | 优先级 | `outcome`（常规 / `stop`） | `ocrDiag.error` | `reasonCode`（常规 / `ocr:<Variant>` 令牌 / `stop`） | `reasonText` | `versionUnknown` |
|---|---|---|---|---|---|---|
| `NoText` | 1 | `"no_match"` | `"NoText"` | `"no_text"` | `null` | `false` |
| `UnsupportedPackage` | 1 | `"no_match"` | `"UnsupportedPackage"` | `"unsupported_package"` | `null` | `false` |
| `ListPage` | 1 | `"no_match"` | `"ListPage"` | `"list_page"` | `null` | `false` |
| `SceneDisabled` | 2 | `"blocked"` | `"scene_disabled"` | `"scene_disabled"` | `null` | 同命中规则 |
| `ModeDisabled` | 2 | `"blocked"` | `"mode_disabled"` | `"mode_disabled"` | `null` | 同命中规则 |
| `MultipleAmounts` | 3 | `"no_match"` / `"stopped"` | `"MultipleAmounts"` | 金额 `extract`/`standaloneAmount` 歧义 → `"extract_ambiguous"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `CurrencyAmbiguous` | 3 | `"no_match"` / `"stopped"` | `"CurrencyAmbiguous"` | `"currency_ambiguous"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `DirectionAmbiguous` | 3 | `"no_match"` / `"stopped"` | `"DirectionAmbiguous"` | `"direction_ambiguous"` 或 `"direction_conflict"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `NoTime` | 3 | `"no_match"` / `"stopped"` | `"NoTime"` | `"time_invalid"` / 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `NoAmount` | 3 | `"no_match"` / `"stopped"` | `"NoAmount"` | `"amount_invalid"`（`emit.amount` 缺失/0 元或 `standaloneAmount` 0 命中/缺上下文）/ 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `FailedPage` | 4 | `"no_match"` / `"stopped"` | `"FailedPage"` | 令牌 → `"validation_failed"` / `stop` → `"stopped_by_rule"` | `null` | `false` |
| `VersionMismatch` | 5 | `"no_match"` | `"VersionMismatch"` | `"no_rule_matched"`（33 项枚举不含 `version_mismatch`，由 `ocrDiag.error` 区分） | `null` | `false` |
| `NoRule` | 6 | `"no_match"` / `"stopped"` | `"NoRule"` | 无规则命中 → `"no_rule_matched"`；非金额 `extract_ambiguous` → `"extract_ambiguous"` / 无令牌 `stop` → `"stopped_by_rule"` | 非令牌文本或 `null` | `false` |

### 7. 其它冻结小修

- `category_overrides` 仅对 v2 `a11y` 与 `notice` 命中（`draft.is_some()`）生效，v1 订阅与 OCR 不应用（§9.2）。
- `builtinMoney` 为 5 步（层 0–4），任一返回层命中 0 元均返回 `Ok(Some(0))`（由 `emit` 拒 0），仅无候选返回 `Ok(None)`（§7.3）。
- `categoryFor` 的 `"$meal"` 在 `hour == missing` 时落 `"夜宵"`，对齐 `mapping.rs`（§7.14）。
- `ocrSignedAmount` 溢出返回 `Ok(None)`（`missing`），不触发 `number_overflow`。
- 静态数组上限 ≤ 2000 项与动态运行期 `array<T>` 上限 ≤ 256 项并存，分别约束只读配置与运行期数组值。

## 影响（迁移、兼容、测试）

- **公共边界**：修订 `docs/rules/v2/rule-pack-v2.md`、重算 `rule-pack-v2.sha256`、更新 `docs/rules/v2/README.md` 与 `docs/rules/v2/test-vectors/README.md`；不改 `docs/rules/` 下 9 个 v1 冻结文件、DB schema、FRB/JNI 签名、`OcrParsed`、`RuleCandidates` 或 `scripts/gate.sh`。
- **双端校验器**：Rust `v2schema.rs`/`v2compile.rs` 与 Python `rule_validate.py` 同步支持本 ADR 的静态规则，原 187 条 `validation-cases.json` 向量保持零变化并追加 I0 正反向量。
- **门禁**：`scripts/check-rule-skill.sh` 仅刷新 `FROZEN` 中 v2 条目摘要，9 个 v1 摘要不变。

## 备选与否决理由

- **独立金额行隐式引擎执行（事项 108 选项 2）**：否决。隐式扫描隐藏了执行时机、排除集与绑定变量，难以在双端模拟器和作者工具中审计；owner 已拍板选项 1。
- **直接修改 `OcrParsed` 字段类型**：否决。属于不必要的公共结构破坏性改动；additive `OcrParsedWithDiag` 可零破坏保留既有调用方。
- **OCR 复用通用 `v1rules::version_groups` 预过滤**：否决。会破坏内置 `ocr.rs:2641-2687` 的“先锚点、后版本”语义，导致非匹配版本规则误报 `NoRule` 而非 `VersionMismatch`。
