# 导入预检与坏行跳过（Q4）

- 状态：Storage 实现（93-P2-3）、Q2 Storage 内部链路（93-P2-5）、Bridge API/DTO/FRB 与 Dart 稳定码映射/l10n（93-P2-4 Q4 基座、93-P2-6 Q2 缺项清单、`import_commit_with_plan` 与 `import_commit_skipping` 切 Q2 边界）已落地；既有导出响应加法字段与 `EXPORT_ERR:` Dart 映射也已在 93-P2-4 落地。**标准 CSV/XLSX 导入预检/确认页 UI（目标账本确认、四计数、重复确认、Q4 单行/整组跳过、`issues_truncated`、Q2 缺项映射/新建/冲突改名、`missing_items_truncated`、提交分发与报告/错误/复制脱敏）与对应 l10n 已由 93-P2-10 上线**；**账户初始化包审阅/确认/导出 UI、v2 导出原因/提示卡、导出预检阻塞与版本拒绝短提示及页面级 l10n 已由 93-P2-11 上线**。Q2 公共合同与已交付边界见 [`import-missing-items.md`](import-missing-items.md)。
- 合同依据：[ADR-0096](../adr/ADR-0096-import-row-skip-and-batch-undo.md)（预检/跳过/批次撤销）、[ADR-0095](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 结构错误与导出预检）、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)（Q2 优先级与必跳整组）。
- 本文件是非冻结合同文档；[`standard-ledger-v1.md`](standard-ledger-v1.md)、[`standard-ledger-v2.md`](standard-ledger-v2.md) 与 [`photo-package-v1.md`](photo-package-v1.md) 及各自 `.sha256` 字节不变。

## 1. 范围与默认行为

- 覆盖格式：标准单表 CSV/XLSX（v1 18 列与 v2 29 列）。
- 旧入口 `import_csv` / `import_xlsx` 保持整单原子：任一行错误整张拒绝、零写入，错误码、`ImportReportDto` 字段与旧报告行为不变。
- 新流程只在用户调用预检与确认跳过接口时启用：预检只读列出坏行；用户确认 `skipped_lines` 后才提交其余行。不确认或确认列表不覆盖坏行时整单拒绝、零写入。
- 图文包导入（`photo-package-v1` 及后续版本）仍整包拒绝，不因本流程放行跳行。
- 导出前预检是另一条内部只读路径（[`ADR-0095` §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)），**不新增公共 `export_preflight` 函数或独立预检 DTO**；既有 `export_csv`/`export_xlsx` 已调用 Storage 内部只读预检：blocking 零文件返回 `EXPORT_ERR:<code>`，成功响应只做加法字段（见 §12）。

## 2. Storage 内部实现（93-P2-3）

`rstar-storage` 模块 `import_preflight`（`crates/rstar-storage/src/import_preflight.rs`）提供：

- `import_preflight_path(conn, book_id, path, now_ms, utc_offset_ms) -> Result<ImportPreflight, StorageError>`
  - 路径扩展名 `.xlsx`（不区分大小写）按 XLSX 解析，其余按 CSV；只读，不写 DB、config、批次、明细、指纹。
  - 返回 `ImportPreflight`：`book_id`、`book_name`、`format_version`（`v1`/`v2`）、`source_sha256`、`total`、`valid_rows`、`needs_mapping_rows`、`invalid_rows`、`groups`（`ImportRowGroup`）、`duplicate_batch_id`、`issues`、`issues_truncated`。
- `import_commit_skipping_path(conn, book_id, path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, skipped_lines) -> Result<ImportReport, StorageError>`
  - 提交前重新读源文件、重算 SHA-256、完整重解析校验；成功复用现有 `ImportReport`（`total/imported/skipped/batch_id/issues`）。

文件级错误（表头/版本标记/编码/超限/解析失败）不返回预检报告，沿用既有稳定错误（如 `CSV_ERR:invalid_header`、`CSV_ERR:invalid_utf8`、`XLSX_ERR:size_limit`、`standard_ledger_version_unsupported` 等）。

## 2.1 Bridge 公共 API+DTO（93-P2-4 Q4 基座 + 93-P2-6 Q2 扩展）

公开入口在 `crates/rstar-bridge/src/api.rs`，FRB 绑定由 `flutter_rust_bridge_codegen generate` 生成：

```rust
pub fn import_preflight(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflightDto, BridgeError>;

pub fn import_commit_skipping(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    skipped_lines: Vec<i64>,
) -> Result<ImportReportDto, BridgeError>;

#[allow(clippy::too_many_arguments)]
pub fn import_commit_with_plan(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    item_resolutions: Vec<ImportItemResolutionDto>,
    skipped_lines: Vec<i64>,
) -> Result<ImportPlanCommitDto, BridgeError>;
```

- **`import_preflight`（只读，Q2+Q4 共用入口）**：只针对当前账本，走读门/连接锁（不取写门、不校验账本可写），不建批次、不写指纹/明细/config。请求不传账本 id；响应 `ImportPreflightDto` 字段固定为：
  - `book_id: i64`、`book_name: String`（UI 必须显示「将导入到：账本名」并要求确认）；
  - `format_version: String`（`"v1"`/`"v2"`）、`source_sha256: String`（源文件字节 SHA-256，提交时绑定）；
  - `total`、`valid_rows`、`needs_mapping_rows`、`invalid_rows`（`i64`），恒满足 `total = valid_rows + needs_mapping_rows + invalid_rows`；
  - `duplicate_batch_id: i64`（同账本同文件指纹已有存活批次时给批次 id，否则 0；预检仍成功返回、不拦截）；
  - `groups: Vec<ImportRowGroupDto>`：v1 为空；v2 退款组/组合组按组内最小行号升序；`ImportRowGroupDto { kind: String, lines: Vec<i64>, parent_line: i64, has_invalid_line: bool }`，`kind` 为 `"refund"`（父单+全部退款子单/差额，`parent_line` 为父单行号）或 `"combo"`（`parent_line = 0`）；`lines` 为组内全部数据行 1-based 源行号（升序、无重复）；只给行号/关系，不含 `行键`/`组合组键`/名称/原文；
  - `issues: Vec<CsvRowIssueDto>`（复用现有 DTO：`line/code/reason`，脱敏短句，最多 200 条；按行号/坏行顺序）；不属于必跳整组的纯 Q2 缺项行不进 `issues`；必跳整组内无 Q4 错误的成员不在预检 `issues`（整组列入 `skipped_lines` 后提交响应记 `skip_group_member`）；
  - `issues_truncated: bool`：按 `invalid_rows > 200` 判定（含必跳整组非坏成员）。口径提示：`invalid_rows` 含必跳整组全部成员，而预检 `issues` 只列 Q4 坏行，故整组 >200 成员且仅 1 条坏行时可出现 `issues.len() == 1` 但 `issues_truncated == true`；UI/调用方按「待审阅/待跳过行数超过 200，请修源文件或拆分/整张拒绝」处理，不误解为 `issues` 列表被截断；
  - `missing_items: Vec<ImportMissingItemDto>`（Q2 缺项/歧义/冲突实体去重列表，最多 200 条；只从当前账本当前文件内无 Q4 错误且不属必跳整组的有效行计算；纯缺项行不列 `issues`）；`ImportMissingItemDto { kind, name, detail_type, parent_group_name, ambiguous, candidates: Vec<ImportEntityOptionDto>, name_conflict, conflicting_parent_groups }`，`ImportEntityOptionDto { id, name, kind, detail_type, parent_group_name }`；币种项仅允许 `map_existing`；混合行与必跳整组全部成员不进该列表、不要求 resolution；
  - `missing_items_truncated: bool`：唯一缺项 >200 时为 true，此时确认必拒 `too_many_missing_items`；
  - 文件级错误（表头/版本/编码/超限/解析失败）不返回 DTO，返回与现有相同的稳定错误；BridgeError 消息以容器前缀 `CSV_ERR:`/`XLSX_ERR:` 开头（如 `CSV_ERR:invalid_header: ...`、`XLSX_ERR:size_limit: ...`、`CSV_ERR:standard_ledger_version_unsupported: ...`）。
- **`import_commit_skipping`（写门内提交；已切至 Q2 缺项边界）**：对当前账本走写门与存储引擎自持事务；服务端重读源文件、重算 SHA-256、完整重解析校验，不信任客户端 issues/行号结论。`allow_duplicate = Some(true)` 才允许显式重复导入；`expected_source_sha256` 不等返回 `preflight_stale`；`skipped_lines` 重复/乱序/越界/不在数据行返回 `skip_selection_invalid`。**本接口无 `item_resolutions` 能力**：若重校验 `needs_mapping_rows > 0`（含混合文件/全缺项文件/`missing_items` 非空）整单稳定拒绝 `missing_item_unresolved`（零写入、不建批次/指纹、不落入 `no_valid_rows`），提示改走 `import_commit_with_plan`；不得只导 `valid_rows`、静默跳过缺项行或把缺项行计入 `skipped`/`imported`。成功复用 `ImportReportDto`：
  - `total` = 全部数据行数；`imported` = 实际写入明细数（必须 > 0）；`skipped` = 用户确认跳过数（= `skipped_lines.len()`，整组跳过含组内全部行）；`batch_id` = 新批次 id（> 0）；
  - `issues` = 被确认跳过的行列表（`line/code/reason`，按行号升序，≤200）：Q4 坏行保留原行级错误码，随必跳整组跳过的非 Q4 成员（含无错误行与仅缺 Q2 项者）给稳定报告码 `skip_group_member`；`reason` 仍为脱敏短句；
  - 遗留三计数 `skipped_member_split_count`/`dropped_tags_count`/`dropped_shops_count` 恒 0；
  - 成功路径恒有 `needs_mapping_rows == 0`，故 `imported = total - skipped` 恒成立。存在未被列入 `skipped_lines` 的坏行时整单零写入，返回拒绝报告（`imported = 0`、`skipped = invalid_rows`、`batch_id = 0`、`issues` 为坏行清单，≤200）；结构/业务重复错误整单稳定拒绝，不进入可跳列表；
  - 批次计数落 `import_batches.total/imported/skipped`；跳过行从不写 `details`、不占 `import_row_key`、不写批次归属；指纹仍指向新存活批次，撤销/重导沿用 Storage 既有语义（撤销只撤销成功写入行；重导需重新预检并重新确认跳过，不记忆旧决定）。
- **`import_commit_with_plan`（Q2 确认计划提交，93-P2-6）**：写门内同事务重读源文件/SHA 校验、完整重校验、缺项 resolution 校验与建项/映射后导入（可同时带 `skipped_lines` 跳 Q4 坏行/整组）。`item_resolutions: Vec<ImportItemResolutionDto>` 字段为 `kind/name/detail_type/parent_group_name/action/existing_id/create_name/create_account_type/create_icon`；返回 `ImportPlanCommitDto { report: ImportReportDto, created_accounts, created_groups, created_categories, created_members }`，`created_*` 仅计本次实际新建（映射/复用不计）；任何失败整单回滚零残留；缺项/歧义/冲突/超限稳定码与 UI 说明见 [`import-missing-items.md`](import-missing-items.md) §4。
- **错误与稳定码**：BridgeError 消息以 `CSV_ERR:<code>:` 或 `XLSX_ERR:<code>:` 开头（不保留 `StorageError::Invalid` 的「非法数据: 」外壳）。Q4 跳过码 `preflight_stale`、`skip_selection_invalid`、`skip_group_incomplete`、`skip_line_not_invalid`、`too_many_invalid_rows`、`no_valid_rows`；Q2 缺项/计划码 `missing_item_unresolved`、`missing_item_choice_invalid`、`missing_item_ambiguous`、`create_name_duplicate`、`missing_item_conflict`、`category_parent_unresolved`、`too_many_missing_items`（报告码 `skip_group_member` 仅出现在成功响应的 `issues`）；结构/业务码沿用 ADR-0095/现有 `v2_*`/`import_key_conflict`；指纹重复沿用 `duplicate`。Dart `csvErrorText`/`xlsxErrorText` 已映射上述稳定码到中英短句，未知码回退各自通用文案。
- **隐私**：预检/跳过响应只含行号、稳定码、脱敏 `reason`、计数、`groups` 行号与目标账本名；`missing_items`/候选名称只在本地预检/确认页响应用户可见，不写日志/外部；响应不含整行原文、备注原文、文件路径、订单号或账户/分类/成员名称。错误消息不回显缺项名、新建名、路径/订单号/原文/名称。

## 2.2 Q4 与 Q2 边界（93-P2-5/6 已接入）

- **Q2 公共合同已实现**（Storage 93-P2-5 + Bridge 93-P2-6）：`import_preflight` 已改用计划预检路径，纯缺项行计入 `needs_mapping_rows` 并列 `missing_items`（不进 `issues`/`invalid_rows`）；必跳整组全部成员与含 Q4 行级错误的混合行仍归 `invalid_rows`、不进 `missing_items`、不要求 resolution；新增 `import_commit_with_plan` 提供完整 `item_resolutions` 映射/新建并在同事务导入，详情见 [`import-missing-items.md`](import-missing-items.md) §4。
- **`import_commit_skipping` Q2 边界（已生效）**：预检/重校验若存在 `needs_mapping_rows > 0`（无论 `valid_rows` 是否 > 0、含全缺项文件、`missing_items` 非空），调用 `import_commit_skipping` 必须**整单稳定拒绝 `missing_item_unresolved`**（零写入、不建批次/指纹、不落 `no_valid_rows`），并提示改走 `import_commit_with_plan`；**不得只导 `valid_rows`、不得静默跳过/忽略缺项行、不得把缺项行计入 `skipped` 或 `imported`**。成功路径满足 `needs_mapping_rows == 0` 且 `imported = total - skipped`；含缺项又含坏行/整组跳过的确认必须走 `import_commit_with_plan`。必跳整组（`groups.has_invalid_line = true`）内仅缺 Q2 项的成员仍随整组跳过、计入 `invalid_rows`、不进 `needs_mapping_rows`/`missing_items`、不要求 resolution，提交响应 `skip_group_member`。
- Storage 内部旧 `import_preflight_path`/`import_commit_skipping_path` 保持 Q4-only 基线语义供旧存储回归，不对外暴露；公共 Bridge 使用 `import_preflight_plan_path`/`import_commit_skipping_q2_path`/`import_commit_with_plan_path`。旧 `import_csv`/`import_xlsx` 仍为整单原子零新建，图文包仍整包拒绝。

## 3. 只读预检与计数守恒

计数恒满足：

```text
total = valid_rows + needs_mapping_rows + invalid_rows
```

每个数据行按固定优先级恰落入一类：

1. 文件存在结构/业务重复错误 → 整单稳定拒绝，不返回预检计数；
2. 属于必跳整组（`groups.has_invalid_line = true`）的全部成员 → `invalid_rows`（组级坏，含坏行、无错误行与仅缺 Q2 项行）；
3. 含任一 Q4 行级错误（含混合错误行）→ `invalid_rows`；
4. 不属必跳整组的纯缺项行 → 计入 `needs_mapping_rows` 并列 `missing_items`（不进 `invalid_rows`/`issues`）；
5. 其余 → `valid_rows`。

补充口径：

- `valid_rows` 不含坏行、缺项行，也不含必跳整组任何成员。
- `issues` 最多 200 条，`line` 为源文件 1-based 行号（v1 CSV 表头第 1 行、首数据行第 2 行；XLSX 为工作表实际行号；v2 标记第 1 行、表头第 2 行、数据第 3 行起）；`code/reason` 为稳定码与脱敏短句，不含原文/备注/路径/订单号。
- `issues_truncated = invalid_rows > 200`（包含必跳整组非坏成员）：例如 201 成员组合组仅 1 条坏行时 `issues.len() = 1` 但 `issues_truncated = true`，此时不可确认跳过，按「待审阅/待跳过行数超过 200，请修源文件或拆分/整张拒绝」处理，不误解为 `issues` 列表被截断。
- 预检 `issues` 只列 Q4 坏行（含混合行）；纯缺项行不进 `issues` 而列 `missing_items` 且不做可跳行；必跳整组内无 Q4 错误的成员不出现在预检 `issues`，整组列入 `skipped_lines` 后在提交响应 `issues` 记 `skip_group_member`。
- `duplicate_batch_id`：同账本同文件字节指纹已有存活批次时返回批次 id，否则 0；预检只读不拦截、不创建。
- `groups`（v2；v1 为空，按组内最小行号升序）：`kind` 为 `"refund"`（父单 `普通` 行 + 全部 `退款子单`/`退款差额` 行，`parent_line` 为父单行号）或 `"combo"`（同 `组合组键` 全体成员，`parent_line = 0`）；`lines` 为组内全部数据行号（升序、无重复），`has_invalid_line` 表示组内是否已有 Q4 行级错误。合法文件内退款组与组合组互不重叠（退款父单填组合组键为结构错误 `v2_combo_invalid` 整单拒绝）。

## 4. 错误分类：什么能跳过、什么不能

### 4.1 可跳过的纯行级 Q4 错误

坏日期/坏金额/未知枚举/非法列值等行本身可独立校验失败的错误（如 `date_invalid`、`csv_amount_overflow`、`type_invalid`、`bx_invalid`、v2 行级 `v2_loan_role_invalid`/`v2_target_amount_not_allowed`/`v2_due_date_not_allowed`/`v2_fee_included_invalid`/`v2_is_reimburse_invalid` 等）。列入 `skipped_lines` 并确认后跳过该行，不写库。

### 4.2 不可跳过的缺项（Q2 边界）

纯缺项行（不属必跳整组、无 Q4 行级错误）**不属于可跳过坏行**：计 `needs_mapping_rows`、列 `missing_items`，不列 `invalid_rows`/`issues`。列入 `skipped_lines` 时：`import_commit_with_plan` 返回 `skip_line_not_invalid`；`import_commit_skipping` 因存在未解析缺项先整单拒 `missing_item_unresolved`（均为零写入）。原缺项类旧码（`account_not_found`/`target_account_not_found`/`group_not_found`/`category_not_found`/`member_not_found`/`account_ambiguous`/`target_account_ambiguous`/`group_ambiguous`/`category_ambiguous`/`member_ambiguous`/`currency_ambiguous`/`csv_currency_unknown`）不再出现在公开预检 `issues`；旧 `import_csv`/`import_xlsx` 仍按旧码整单拒且零新建。

例外：币种为空/全空白且带原币金额或汇率的历史外币快照行不可靠 `item_resolutions` 修复（不列 `missing_items`），即使同行还缺账户/分类/成员也整行按 `csv_currency_unknown` 归 Q4 坏行，可跳过或改源文件；未知/重名币种缺项只能 `map_existing` 到启用未删且小数位受支持的现有币种，或在币种管理补建后重新预检，不自动新建币种。

### 4.3 混合行与必跳整组

- 行含任一 Q4 行级错误即整行归 Q4：即使同时缺账户/分类/成员也只计 `invalid_rows` 一次，可随 Q4 跳过；其缺项不进入任何缺项清单或 resolution。
- v2 退款组/组合组：组内任一成员有 Q4 行级错误 → `groups.has_invalid_line = true`，该组**全部成员**统一计入 `invalid_rows`（包括无错误行、仅缺 Q2 项行），不计入 `valid_rows`/`needs_mapping_rows`。整组必须全部列入 `skipped_lines`：坏行保留原错误码，非坏成员在提交响应 `issues` 记 `skip_group_member`；不写库、不触发建项、不要求 resolution。
- 不属于必跳整组的纯缺项行不随组强制，也不能列入 `skipped_lines`（`import_commit_with_plan` 返回 `skip_line_not_invalid`；`import_commit_skipping` 先按 `needs_mapping_rows > 0` 拒 `missing_item_unresolved`），须提交完整 `item_resolutions` 走 `import_commit_with_plan`。
- v2 结构错误一律整单稳定拒绝、不进入可跳列表，包括：`v2_combo_invalid`（含退款父单填组合组键）、`v2_row_key_invalid`/`v2_row_key_duplicate`、`v2_parent_key_invalid`、`v2_refund_duplicate_diff`、`v2_refund_parent_mismatch`、`v2_refund_sign_invalid`、`v2_refund_over_amount`、`v2_row_role_invalid` 等。
- v2 业务重复（同文件重复 `导入键` `v2_import_key_duplicate`、与当前账本 live 行冲突 `import_key_conflict`）同样整单拒绝、不进入跳过。

## 5. 确认跳过提交

提交按以下顺序校验（任一步失败均零写入、不建批次/指纹）：

1. **源绑定**：读取源文件并重算 SHA-256；`expected_source_sha256` 不等 → `preflight_stale`。
2. **重新解析与完整重校验**：结构错误/业务重复返回对应稳定码；指纹重复且 `allow_duplicate = false` 沿用既有 `duplicate` 错误；`allow_duplicate = true` 时允许重导。
3. **行号选择格式**：`skipped_lines` 必须严格升序、无重复、全部落在实际数据行号上，否则 `skip_selection_invalid`。
4. **Q2 未解析缺项守卫（已生效）**：`import_commit_skipping` 若重校验 `needs_mapping_rows > 0`（含混合/全缺项文件、`missing_items` 非空）→ 整单拒 `missing_item_unresolved` 零写入，提示改走 `import_commit_with_plan`（见 §10）。
5. **上限**：`invalid_rows > 200` → `too_many_invalid_rows`。
6. **逐项确认与整组闭合**：
   - 所选行不是可跳 Q4 坏行且不属于必跳整组 → `skip_line_not_invalid`；
   - 必跳整组只列部分成员（含只跳父单、漏任一退款子单/差额或组合成员）→ `skip_group_incomplete`；
   - 跳过无坏行的整组 → `skip_line_not_invalid`；
   - 存在未被列入 `skipped_lines` 的坏行 → 整单零写入，返回拒绝报告（`imported = 0`、`skipped = invalid_rows`、`batch_id = 0`、`issues` 为坏行清单，≤200）。
7. **`no_valid_rows`**：① `valid_rows == 0 && needs_mapping_rows == 0`（全坏、全被必跳整组跳过等）→ `no_valid_rows` 零写入；② `valid_rows == 0 && needs_mapping_rows > 0` 且 `import_commit_with_plan` 收到全部缺项的有效完整 resolution 时允许建项并导入（`imported > 0`），缺失/无效 resolution 按 `missing_item_unresolved`/`missing_item_choice_invalid` 拒，`import_commit_skipping` 遇 `needs_mapping_rows > 0` 先拒 `missing_item_unresolved` 不落入本码；③ 任一步后按实际可写行重算 `imported == 0` → `no_valid_rows`。均不建空批次/指纹。

成功写入（单事务）：

- 仅写入未跳过行：v1/v2 普通行 `from_src = 4`；v2 `退款子单`/`退款差额` 按角色写 `from_src = 5` 且 `detail_type` 沿用既有规则；本批所有写入行 `import_batch_id = batch_id`。
- 写一行 `import_batches`：`total = 全部数据行`、`imported = 实际写入行数`、`skipped = skipped_lines.len()`、`status = 1, deleted = 0`；成功时恒有 `imported = total - skipped`（`total = imported + skipped`）。
- 写文件指纹 `import_fp:{book_id}:{sha256}` 指向该批次；跳过行不写 `details`、不占 `import_row_key` 唯一索引、不写批次归属，仅在提交响应 `issues`（≤200，按行号升序）与批次 `skipped` 计数中体现。
- 重算受影响账户余额（含新建/对方/退款账户）；任一步失败整事务回滚、零残留。
- 无坏行且 `skipped_lines` 为空 → 正常导入全部行（`imported = total, skipped = 0, issues = []`）。

## 6. 稳定码

Storage 错误以容器前缀 `CSV_ERR:` / `XLSX_ERR:` 输出（如 `CSV_ERR:preflight_stale: ...`）；Bridge 剥离「非法数据: 」外壳保留容器前缀；Dart `format.dart` 对稳定码映射中英短句（`l10n.dart`），未知码回退各自通用文案。

| 稳定码 | 触发 |
|---|---|
| `preflight_stale` | 提交时源文件字节 SHA-256 与预检绑定值不一致 |
| `skip_selection_invalid` | `skipped_lines` 重复/乱序/越界或不在数据行 |
| `skip_group_incomplete` | 必跳退款组/组合组未整组列入跳过 |
| `skip_line_not_invalid` | 试图跳过好行、不属必跳组的纯缺项行或不属必跳组的整组 |
| `too_many_invalid_rows` | `invalid_rows > 200`（含必跳整组非坏成员） |
| `no_valid_rows` | 无实际可写有效行（见 §5 ①–③） |
| `missing_item_unresolved` | 缺/多/重复/键不匹配 resolution、重校验存在未解析缺项行；或 `import_commit_skipping` 遇 `needs_mapping_rows > 0` 整单拒并提示改走 `import_commit_with_plan` |
| `missing_item_choice_invalid` | 非法动作/字段、币种 `create`、映射跨账本/已删/类型或父组不符、映射导致行非法 |
| `missing_item_ambiguous` | 歧义缺项未选候选/选非候选、新建目标多条同名存活 |
| `create_name_duplicate` | 新建名与当前账本同类存活项重名、重名缺项按原名新建、小类跨父组同名/挂靠父组不一致、同批多个 `create` 目标同名 |
| `missing_item_conflict` | 同批多个小类 `create` 解析到相同 `(detail_type, create_name)` |
| `category_parent_unresolved` | 小类父组未解析或账单类型不符 |
| `too_many_missing_items` | 唯一缺项 >200（预检 `missing_items_truncated = true`） |
| `skip_group_member` | 提交响应 `issues` 中随必跳整组跳过的非 Q4 成员（报告码，不是拒绝错误） |
| `duplicate` | 既有指纹重复（`allow_duplicate=false`） |
| `v2_*` 结构/业务码 | 沿用 ADR-0095/现有 v2 校验稳定码 |

错误与 `issues.reason` 均为脱敏短句，不含原始备注、路径、订单号、账户/分类/成员名或原始行文本；`issues` 不写库（随响应返回，避免原文落库）。

## 7. 批次、撤销与重导

- `undo_import_batch(batch_id)` 沿用既有语义：软删当前账本该批次 `import_batch_id = batch_id` 的全部明细（含 v2 `from_src = 5` 退款子单/差额行），恢复/删除派生行，置批次 `status = 2, deleted = 1`，重算涉及账户；跳过行从未写入，无需额外恢复。
- 撤销后该批（含子单+差额）零残留；指纹指向已撤销批次，重导同一文件需重新预检、重新确认跳过（不记忆旧跳过决定），成功时新 `batch_id`、明细/余额幂等。
- 含跳过行的成功批次同样写指纹：同文件再次导入默认仍被 `duplicate` 拦截，显式 `allow_duplicate = true` 后可重新确认跳过。
- 经 `import_commit_with_plan` 新建的账户/大类/小类/成员在撤销批次时**保留**（不删除用户可能已改名或在用的项）；撤销只软删该批明细，重导同文件复用新建项（`created_* = 0`），详见 [`import-missing-items.md`](import-missing-items.md)。
- 历史 `xxjz-*` 批次仍只读拒绝撤销。

## 8. 与 v2 结构/引用关系

- v2 解析/结构校验复用既有 ADR-0095 规则；结构错误在任何预检/跳过路径整单稳定拒绝、零写入，不进入 `invalid_rows` 可跳列表，即使 `skipped_lines` 列出相关行也一样拒绝。
- 退款组/组合组的组关系由服务端重算，不信任客户端；`groups` 仅返回行号/关系，不含 `行键`/`组合组键`/名称/原文。
- 退款父单填组合组键或组合字段 → 结构错误 `v2_combo_invalid` 整单拒；组合组导入后以组内首行新 id 作 `combo_group_id` 锚点，整组跳过时组内无任何行落库。

## 9. 隐私与脱敏

- 预检与跳过响应只含行号、稳定码、脱敏 `reason`、计数、组行号与目标账本名；`missing_items`/候选名称只在本地预检/确认响应中给用户看，不写日志/外部；响应不含整行原文、备注原文、文件路径、订单号或账户/分类/成员名称。错误消息不回显缺项名/新建名/路径/订单号/原文。
- 报告可本地展示/复制，但跳过明细不写审计表、不写日志原文；后续如要持久化坏行明细需另立迁移 ADR。

## 10. 与 Q2（[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)）边界及实现状态

- **Q2 Storage 已实现**（93-P2-5）：`MissingItemPolicy::NeedsMapping` 把不属必跳整组的纯缺项行计入 `needs_mapping_rows` 而不进 `invalid_rows`/`issues`；`import_preflight_plan_path` 返回缺项清单/歧义候选/跨父组冲突；`import_commit_with_plan_path` 同事务建项/映射并导入；`import_commit_skipping_q2_path` 在 `needs_mapping_rows > 0` 时整单拒 `missing_item_unresolved` 零写入、不建批次/指纹、不落 `no_valid_rows`。
- **Q2 Bridge 公共层已交付**（93-P2-6）：`import_preflight` 改用计划路径并追加 `missing_items`/`missing_items_truncated` 及 `ImportMissingItemDto`/`ImportEntityOptionDto`；新增 `import_commit_with_plan`/`ImportPlanCommitDto`/`ImportItemResolutionDto`；`import_commit_skipping` 切到 Q2 边界（函数名/参数/响应 `ImportReportDto` 不变）。FRB 绑定重生成、双 ABI `.so` 重编并刷新锁；Dart `format.dart`/`l10n.dart` 增加上述 13 个稳定码映射与中英短句（Item 90 冻结 key 不变）。
- **已交付（93-P2-10）**：App 标准表导入确认页（`app/lib/src/pages/import_export_page.dart`）接入 `importPreflight` / `importCommitSkipping` / `importCommitWithPlan`：只读预检后显示「将导入到：<账本名>」、未勾选目标确认、文件名、v1/v2 与四计数、重复批次警告与未勾选「仍要再导入一次」、可复制脱敏预检报告；Q4 `issues` 按行号升序显示本地化原因（可展开脱敏 `reason`），普通坏行默认不勾选，`groups.hasInvalidLine=true` 的退款组/组合组只给组级单个复选框并把 `group.lines` 全部加入 `skippedLines`（组内行无独立复选框，仅缺项成员随整组跳过），全部覆盖前禁用确认并提示「请取消导入或确认跳过全部坏行/整组」；`issuesTruncated=true` 显示固定提示「待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入」并禁用确认/跳过（含 201 成员组仅 1 条 issue 的场景），允许取消。Q2 缺项逐项显式映射/新建（默认都未选）、候选单选不显示 id、无候选禁用映射、歧义禁建、币种只映射+提示、账户 0..7 类型默认 0 与可选图标、跨父组同名冲突警告与改名要求、同批新建小类同名拦截、重置与 `missingItemsTruncated=true` 固定提示禁用提交；`needsMappingRows > 0 || missingItems.isNotEmpty` 走 `importCommitWithPlan`，否则走 `importCommitSkipping`，按合同组装 resolution 并传 `allowDuplicate`（确认后 `true`，否则 `null`）、`expectedSourceSha256`、升序去重 `skippedLines`；成功显示报告/批次/新建计数、刷新批次、toast、重置预检并清理缓存副本；拒绝报告或异常显示本地化短句、零写入、不弹成功 toast，可关闭/重新预检/复制错误并清理缓存副本；仅 `cacheCopy=true` 删除缓存副本，用户源文件不删。合同细节与 Schema 字段见 [`import-missing-items.md`](import-missing-items.md) §4。
- **已交付（93-P2-11）**：账户初始化包（[`rstar-account-init-v1.md`](rstar-account-init-v1.md)）页面审阅/确认/更新已有账户名 UI 与导出入口（详见第 7 节与 `rstar-account-init-v1.md`），以及 v2 导出原因/提示卡、`EXPORT_ERR:` 阻塞本地化、标准导入 `CSV_ERR:/XLSX_ERR:standard_ledger_version_unsupported` 版本拒绝对应 UI/l10n；未接入的入口不暴露只 toast 或假按钮。Q2/Q4 标准表导入确认页与 93-P2-11 均不再列为未交付；本次无设备未做真机截图验收。
- 必跳整组内仅缺 Q2 项的成员仍归 `invalid_rows`，随整组列入 `skipped_lines`、提交响应 `skip_group_member`、不进 `needs_mapping_rows`/`missing_items`、不要求 resolution、不触发建项。
- `no_valid_rows` 口径按三者守恒：① `valid_rows == 0 && needs_mapping_rows == 0` 拒；② `valid_rows == 0 && needs_mapping_rows > 0` 且提交有效完整 resolution 时允许建项并导入；③ 实际可写行重算 `imported == 0` 拒；`import_commit_skipping` 遇 `needs_mapping_rows > 0` 先拒 `missing_item_unresolved`。
- 旧 `import_csv`/`import_xlsx` 签名/行为/错误码与 `ImportReportDto` 字段不变；图文包仍整包拒绝、不建项；不新增导出 probe API/DTO。
- 账户初始化包（[ADR-0097](../adr/ADR-0097-account-init-package.md)、[`rstar-account-init-v1.md`](rstar-account-init-v1.md)）是独立单表 CSV 与独立单事务 API，已由 93-P2-7 交付 Storage+Bridge；与 Q2/Q4 仅顺序衔接（先初始化再流水 / 先 Q2 建账户再初始化保持不叠期初），不与流水同事务合并，也不写 `import_batches`。「已有账户保持」与 Q2 自动建账户固定期初 0 的衔接回归见该文档 §3/§7；页面审阅/确认/导出 UI 与 l10n 已由 93-P2-11 落地，Skill 已由 93-P2-8 交付。

## 11. 测试

- 回归位置：`crates/rstar-storage/tests/import_preflight_skip.rs`（Q4 只读预检/计数守恒、CSV/XLSX、跳过成功、v2 结构拒绝、退款组/组合组整组跳过与部分选择、>200 与 `issues_truncated`、`no_valid_rows`、批次/撤销重导幂等、隐私不含原文）；`crates/rstar-storage/tests/import_missing_items.rs`（Q2 全缺项 resolution 成功、混合 Q4 优先级、必跳整组仅缺项成员、跨父组同名小类冲突、币种只映射、歧义、回滚注入、幂等/撤销/脱敏等）；`import_preflight` 模块内单测覆盖 `NeedsMapping` seam 与 `missing_item_unresolved` 守卫。
- Bridge 回归位置：`crates/rstar-bridge/src/api/tests/item93_p2_4_tests.rs`（更新 Q2 合并后缺项计数/跳过边界断言；DTO 字段/计数守恒/只读、稳定码与 Q4 跳过、导出加法字段 warning/v2 原因、`EXPORT_ERR:` blocking 零文件与修复后成功）；`crates/rstar-bridge/src/api/tests/item93_p2_6_tests.rs`（Q2 缺项清单全字段/只读、完整 resolution 建项/映射成功与重导复用、混合行归 Q4 且不要求 resolution、必跳整组含仅缺项成员、`no_valid_rows` ①②③、跨父组同名小类冲突与不同 create_name 成功、币种只映射、歧义候选/跨账本/非法选择/新建重名/冲突等稳定码与脱敏、>200 截断 `too_many_missing_items`、`preflight_stale`）。
- Dart 回归：`app/test/l10n_test.dart` 覆盖 13 个导入稳定码中英成对/非空/无技术码、`CSV_ERR:`/`XLSX_ERR:`/带「非法数据: 」前缀解析、`userError` 映射与未知码回退，并新增 93-P2-10 导入预检/跳过/缺失项文案与 93-P2-11 账户初始化/v2 导出提示文案（含固定短语、行级错误码映射、中英成对与无技术码）；`app/test/user_error_test.dart` 保留 `EXPORT_ERR:`/8 前缀回归；`app/test/import_preflight_ui_test.dart` 以合成数据与注入网关覆盖预检只读/目标确认/四计数/重复确认/复制脱敏、Q4 单行与必跳整组/`issues_truncated`、Q2 映射/新建/歧义/币种/冲突改名/同批同名/`missingItemsTruncated`、精确实参与分发、成功/拒绝/异常/提交中、缓存副本清理与小屏滚动不溢出；93-P2-11 新增 `app/test/account_init_ui_test.dart`（账户初始化审阅/确认/导出、错误/版本拒绝、缓存副本、小屏与 2000 行虚拟列表）与 `app/test/export_notice_ui_test.dart`（CSV/XLSX v2 原因、warnings/截断/不可重导、保存取消、`EXPORT_ERR:` 阻塞、标准导入版本拒绝与 `PHOTO_EXPORT_ERR:` 不误伤）。
- 既有 `cargo test -p rstar-storage -p rstar-bridge` 回归覆盖旧 `import_csv`/`import_xlsx` 整单原子、图文包整包拒绝与 v2 结构错误。

## 12. 既有导出响应加法字段与 `EXPORT_ERR:`（93-P2-4）

- 不新增 `export_preflight` bridge 函数或独立预检 DTO；既有 `export_csv`/`export_xlsx` 函数名与参数不变，由 Storage 内部只读导出预检（[`ADR-0095` §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)）在写文件前判定。
- blocking：零文件，返回 `BridgeError` 消息以 `EXPORT_ERR:<code>` 开头（多个码按稳定顺序以 `; ` 拼接，无「非法数据: 」外壳）；码含 `export_ref_deleted`、`export_currency_unusable`、`export_currency_snapshot_missing`、`export_group_missing`、`export_loan_role_unresolved`、`export_refund_inconsistent`、`export_refund_combo_overlap`、`export_photo_package_v2_required` 等，登记在 [`ADR-0089` §4](../adr/ADR-0089-bridge-contract-cleanup-and-batch-apis.md)。
- 成功响应 `CsvExportDto` / `ExportFileDto` 仅做加法字段：`format_version`（`"v1"`/`"v2"`，与实际写出文件一致）、`needs_v2`、`v2_reasons`（稳定原因码：`v2_trigger_refund`/`v2_trigger_refund_diff`/`v2_trigger_loan_role`/`v2_trigger_target_amount`/`v2_trigger_combo`/`v2_trigger_due_date`/`v2_trigger_fee_included`/`v2_trigger_import_key`/`v2_trigger_is_reimburse`）、`reimportable`、`issues: Vec<ExportIssueDto>`、`issues_truncated`；`ExportIssueDto { code, severity, count, reason }`，成功响应只含 `severity = "warning"`（如 `export_transfer_category_ignored`/`export_category_missing`/`export_import_key_plaintext_omitted`/`export_refund_group_out_of_scope`/`v2_trigger_loan_role`），`count` 为受影响行数/组数；`reason` 在 P2-2 基线为稳定码映射（不含名称/备注/订单号/路径/原文），用户短句由 Dart l10n 按 `code` 映射。
- App 导出提示 UI（93-P2-11 已落地）：CSV/XLSX 保存成功后按上述加法字段显示持久提示卡——`needsV2` 显示「此文件需新版 Rstar」并列出全部 `v2Reasons` 本地化触发原因（未知码用通用短句、不显示原始码）；`issues` 按 `code` 映射已有 l10n warning 短句并显示数量「影响 N 行/组」（未知码用通用 warning 短句，不展示 `reason` 原文/路径/原始码）；`issuesTruncated` 显示「还有更多提示未显示」，`reimportable=false` 显示「此文件可能无法完整重导」；提示可复制/关闭，无 `needsV2` 且无 warning 时保持既有简洁成功 toast，保存取消不显示提示并清理临时文件。`EXPORT_ERR:` blocking 由 `format.dart exportErrorText`/`userError` 映射本地化，不调用 SAF 保存、不留临时文件、不显示成功提示/提示卡；`PHOTO_EXPORT_ERR:` 仍走既有图文包映射。标准导入预检的 `CSV_ERR:standard_ledger_version_unsupported`/`XLSX_ERR:standard_ledger_version_unsupported` 与账户初始化 `account_init_version_unsupported`/未知 `*_version_unsupported` 显示「此文件需要新版 Rstar，请升级后再导入」短句，不显示原始码/路径；回归见 `app/test/export_notice_ui_test.dart`、`app/test/account_init_ui_test.dart` 与 `app/test/l10n_test.dart`。
