# 导入预检与坏行跳过（Q4）

- 状态：Storage 内部实现（93-P2-3）与 Bridge API/DTO/FRB（93-P2-4：`import_preflight`、`import_commit_skipping`）已落地；既有导出响应加法字段与 `EXPORT_ERR:` Dart 映射也已在 93-P2-4 落地。导入预检/跳过页面与其余 l10n 归 93-P2-10/11；**Q2 缺项建项仍未实现**（边界见 [`import-missing-items.md`](import-missing-items.md)）。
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

## 2.1 Bridge 公共 API+DTO（93-P2-4）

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
```

- **`import_preflight`（只读）**：只针对当前账本，走读门/连接锁（不取写门、不校验账本可写），不建批次、不写指纹/明细/config。请求不传账本 id；响应 `ImportPreflightDto` 字段固定为：
  - `book_id: i64`、`book_name: String`（UI 必须显示「将导入到：<book_name>」并要求确认）；
  - `format_version: String`（`"v1"`/`"v2"`）、`source_sha256: String`（源文件字节 SHA-256，提交时绑定）；
  - `total`、`valid_rows`、`needs_mapping_rows`、`invalid_rows`（`i64`），恒满足 `total = valid_rows + needs_mapping_rows + invalid_rows`；
  - `duplicate_batch_id: i64`（同账本同文件指纹已有存活批次时给批次 id，否则 0；预检仍成功返回、不拦截）；
  - `groups: Vec<ImportRowGroupDto>`：v1 为空；v2 退款组/组合组按组内最小行号升序；`ImportRowGroupDto { kind: String, lines: Vec<i64>, parent_line: i64, has_invalid_line: bool }`，`kind` 为 `"refund"`（父单+全部退款子单/差额，`parent_line` 为父单行号）或 `"combo"`（`parent_line = 0`）；`lines` 为组内全部数据行 1-based 源行号（升序、无重复）；只给行号/关系，不含 `行键`/`组合组键`/名称/原文；
  - `issues: Vec<CsvRowIssueDto>`（复用现有 DTO：`line/code/reason`，脱敏短句，最多 200 条；按行号/坏行顺序）；不属于必跳整组的纯 Q2 缺项行不进 `issues`；必跳整组内无 Q4 错误的成员不在预检 `issues`（整组列入 `skipped_lines` 后提交响应记 `skip_group_member`）；
  - `issues_truncated: bool`：按 `invalid_rows > 200` 判定（含必跳整组非坏成员）。口径提示：`invalid_rows` 含必跳整组全部成员，而预检 `issues` 只列 Q4 坏行，故整组 >200 成员且仅 1 条坏行时可出现 `issues.len() == 1` 但 `issues_truncated == true`；UI/调用方按「待审阅/待跳过行数超过 200，请修源文件或拆分/整张拒绝」处理，不误解为 `issues` 列表被截断。
  - 文件级错误（表头/版本/编码/超限/解析失败）不返回 DTO，返回与现有相同的稳定错误；BridgeError 消息以容器前缀 `CSV_ERR:`/`XLSX_ERR:` 开头（如 `CSV_ERR:invalid_header: ...`、`XLSX_ERR:size_limit: ...`、`CSV_ERR:standard_ledger_version_unsupported: ...`）。
- **`import_commit_skipping`（写门内提交）**：对当前账本走写门与存储引擎自持事务；服务端重读源文件、重算 SHA-256、完整重解析校验，不信任客户端 issues/行号结论。`allow_duplicate = Some(true)` 才允许显式重复导入；`expected_source_sha256` 不等返回 `preflight_stale`；`skipped_lines` 重复/乱序/越界/不在数据行返回 `skip_selection_invalid`。成功复用 `ImportReportDto`：
  - `total` = 全部数据行数；`imported` = 实际写入明细数（必须 > 0）；`skipped` = 用户确认跳过数（= `skipped_lines.len()`，整组跳过含组内全部行）；`batch_id` = 新批次 id（> 0）；
  - `issues` = 被确认跳过的行列表（`line/code/reason`，按行号升序，≤200）：Q4 坏行保留原行级错误码，随必跳整组跳过的非 Q4 成员（含无错误行与仅缺 Q2 项者）给稳定报告码 `skip_group_member`；`reason` 仍为脱敏短句；
  - 遗留三计数 `skipped_member_split_count`/`dropped_tags_count`/`dropped_shops_count` 恒 0；
  - Q4-only 基线及 Q2 合流后的成功路径恒有 `needs_mapping_rows == 0`，故 `imported = total - skipped` 恒成立。存在未被列入 `skipped_lines` 的坏行时整单零写入，返回拒绝报告（`imported = 0`、`skipped = invalid_rows`、`batch_id = 0`、`issues` 为坏行清单，≤200）；结构/业务重复错误整单稳定拒绝，不进入可跳列表。
  - 批次计数落 `import_batches.total/imported/skipped`；跳过行从不写 `details`、不占 `import_row_key`、不写批次归属；指纹仍指向新存活批次，撤销/重导沿用 Storage 既有语义（撤销只撤销成功写入行；重导需重新预检并重新确认跳过，不记忆旧决定）。
- **错误与稳定码**：BridgeError 消息以 `CSV_ERR:<code>:` 或 `XLSX_ERR:<code>:` 开头（不保留 `StorageError::Invalid` 的「非法数据: 」外壳）。预检/跳过新码：`preflight_stale`、`skip_selection_invalid`、`skip_group_incomplete`、`skip_line_not_invalid`、`too_many_invalid_rows`、`no_valid_rows`、`missing_item_unresolved`（报告码 `skip_group_member` 仅出现在成功响应的 `issues`）；结构/业务码沿用 ADR-0095/现有 `v2_*`/`import_key_conflict`；指纹重复沿用 `duplicate`。
- **隐私**：预检/跳过响应只含行号、稳定码、脱敏 `reason`、计数与 `groups` 行号（与目标账本名 `book_name`）；不含整行原文、备注原文、文件路径、订单号或账户/分类/成员名称。错误消息不回显路径/订单号/原文/名称。

## 2.2 Q4-only 基线与 Q2 合流合同（写死，不表示 Q2 已完成）

- 本卡交付的是 Q4-only 基线：`import_preflight` 的 `needs_mapping_rows` 恒为 0；缺项类旧码（`account_not_found`/`target_account_not_found`/`group_not_found`/`category_not_found`/`member_not_found`/`*_ambiguous`/`csv_currency_unknown`）按旧行级码计入 `invalid_rows`/`issues` 且**不可跳过**：列入 `skipped_lines` 返回 `skip_line_not_invalid`（零写入），不得把其当坏行跳过。本接口不建项、不实现 Q2 映射/建项 API。
- **Q2 合流后（由 93-P2-5/6 接入，当前未实现）**：预检若返回 `needs_mapping_rows > 0`（存在不属必跳整组的未解析缺项行，无论 `valid_rows` 是否 > 0、含全缺项文件或 `missing_items` 非空），调用 `import_commit_skipping` 必须**整单稳定拒绝 `missing_item_unresolved`**（零写入、不建批次/指纹），并提示改走 `import_commit_with_plan`；**不得只导 `valid_rows`、不得静默跳过/忽略缺项行、不得把缺项行计入 `skipped` 或 `imported`**。Q2 成功路径满足 `needs_mapping_rows == 0` 且 `imported = total - skipped`；含缺项又含坏行/整组跳过的确认必须走 `import_commit_with_plan`。必跳整组（`groups.has_invalid_line = true`）内仅缺 Q2 项的成员仍随整组跳过、计入 `invalid_rows`、不进 `needs_mapping_rows`/`missing_items`、不要求 resolution，提交响应 `skip_group_member`。

## 3. 只读预检与计数守恒

计数恒满足：

```text
total = valid_rows + needs_mapping_rows + invalid_rows
```

每个数据行按固定优先级恰落入一类：

1. 文件存在结构/业务重复错误 → 整单稳定拒绝，不返回预检计数；
2. 属于必跳整组（`groups.has_invalid_line = true`）的全部成员 → `invalid_rows`（组级坏，含坏行、无错误行与仅缺 Q2 项行）；
3. 含任一 Q4 行级错误（含混合错误行）→ `invalid_rows`；
4. 不属必跳整组的纯缺项行 → 基线计入 `invalid_rows`（旧行级码，`needs_mapping_rows = 0`）；Q2 合流后按 `needs_mapping_rows` 计（见 §10）；
5. 其余 → `valid_rows`。

补充口径：

- `valid_rows` 不含坏行、缺项行，也不含必跳整组任何成员。
- `issues` 最多 200 条，`line` 为源文件 1-based 行号（v1 CSV 表头第 1 行、首数据行第 2 行；XLSX 为工作表实际行号；v2 标记第 1 行、表头第 2 行、数据第 3 行起）；`code/reason` 为稳定码与脱敏短句，不含原文/备注/路径/订单号。
- `issues_truncated = invalid_rows > 200`（包含必跳整组非坏成员）：例如 201 成员组合组仅 1 条坏行时 `issues.len() = 1` 但 `issues_truncated = true`，此时不可确认跳过，按「待审阅/待跳过行数超过 200，请修源文件或拆分/整张拒绝」处理，不误解为 `issues` 列表被截断。
- 预检 `issues` 列出 Q4 坏行与基线中不属必跳整组的缺项坏行；必跳整组内无 Q4 错误的成员不出现在预检 `issues`，整组列入 `skipped_lines` 后在提交响应 `issues` 记 `skip_group_member`。
- `duplicate_batch_id`：同账本同文件字节指纹已有存活批次时返回批次 id，否则 0；预检只读不拦截、不创建。
- `groups`（v2；v1 为空，按组内最小行号升序）：`kind` 为 `"refund"`（父单 `普通` 行 + 全部 `退款子单`/`退款差额` 行，`parent_line` 为父单行号）或 `"combo"`（同 `组合组键` 全体成员，`parent_line = 0`）；`lines` 为组内全部数据行号（升序、无重复），`has_invalid_line` 表示组内是否已有 Q4 行级错误。合法文件内退款组与组合组互不重叠（退款父单填组合组键为结构错误 `v2_combo_invalid` 整单拒绝）。

## 4. 错误分类：什么能跳过、什么不能

### 4.1 可跳过的纯行级 Q4 错误

坏日期/坏金额/未知枚举/非法列值等行本身可独立校验失败的错误（如 `date_invalid`、`csv_amount_overflow`、`type_invalid`、`bx_invalid`、v2 行级 `v2_loan_role_invalid`/`v2_target_amount_not_allowed`/`v2_due_date_not_allowed`/`v2_fee_included_invalid`/`v2_is_reimburse_invalid` 等）。列入 `skipped_lines` 并确认后跳过该行，不写库。

### 4.2 不可跳过的缺项旧码（基线）

以下缺项类旧码在基线（尚无 Q2 映射/建项）计入 `invalid_rows`，但**不属于可跳过坏行**；列入 `skipped_lines` 返回 `skip_line_not_invalid`、零写入：

- `account_not_found`、`target_account_not_found`、`group_not_found`、`category_not_found`、`member_not_found`
- `account_ambiguous`、`target_account_ambiguous`、`group_ambiguous`、`category_ambiguous`、`member_ambiguous`、`currency_ambiguous`
- `csv_currency_unknown`

### 4.3 混合行与必跳整组

- 行含任一 Q4 行级错误即整行归 Q4：即使同时缺账户/分类/成员也只计 `invalid_rows` 一次，可随 Q4 跳过；其缺项不进入任何缺项清单或 resolution。
- v2 退款组/组合组：组内任一成员有 Q4 行级错误 → `groups.has_invalid_line = true`，该组**全部成员**统一计入 `invalid_rows`（包括无错误行、仅缺 Q2 项行），不计入 `valid_rows`/`needs_mapping_rows`。整组必须全部列入 `skipped_lines`：坏行保留原错误码，非坏成员在提交响应 `issues` 记 `skip_group_member`；不写库、不触发建项、不要求 resolution。
- 不属于必跳整组的纯缺项行不随组强制，也不能列入 `skipped_lines`（基线返回 `skip_line_not_invalid`；`needs_mapping_rows = 0` 是基线行为，Q2 合流后见 §10）。
- v2 结构错误一律整单稳定拒绝、不进入可跳列表，包括：`v2_combo_invalid`（含退款父单填组合组键）、`v2_row_key_invalid`/`v2_row_key_duplicate`、`v2_parent_key_invalid`、`v2_refund_duplicate_diff`、`v2_refund_parent_mismatch`、`v2_refund_sign_invalid`、`v2_refund_over_amount`、`v2_row_role_invalid` 等。
- v2 业务重复（同文件重复 `导入键` `v2_import_key_duplicate`、与当前账本 live 行冲突 `import_key_conflict`）同样整单拒绝、不进入跳过。

## 5. 确认跳过提交

提交按以下顺序校验（任一步失败均零写入、不建批次/指纹）：

1. **源绑定**：读取源文件并重算 SHA-256；`expected_source_sha256` 不等 → `preflight_stale`。
2. **重新解析与完整重校验**：结构错误/业务重复返回对应稳定码；指纹重复且 `allow_duplicate = false` 沿用既有 `duplicate` 错误；`allow_duplicate = true` 时允许重导。
3. **行号选择格式**：`skipped_lines` 必须严格升序、无重复、全部落在实际数据行号上，否则 `skip_selection_invalid`。
4. **Q2 未解析缺项守卫**：若重校验 `needs_mapping_rows > 0`（含 `missing_items` 非空）→ `missing_item_unresolved`（基线公开路径 `needs_mapping_rows = 0`，见 §10）。
5. **上限**：`invalid_rows > 200` → `too_many_invalid_rows`。
6. **逐项确认与整组闭合**：
   - 所选行不是可跳 Q4 坏行且不属于必跳整组 → `skip_line_not_invalid`；
   - 必跳整组只列部分成员（含只跳父单、漏任一退款子单/差额或组合成员）→ `skip_group_incomplete`；
   - 跳过无坏行的整组 → `skip_line_not_invalid`；
   - 存在未被列入 `skipped_lines` 的坏行 → 整单零写入，返回拒绝报告（`imported = 0`、`skipped = invalid_rows`、`batch_id = 0`、`issues` 为坏行清单，≤200）。
7. **`no_valid_rows`**：`valid_rows == 0`（含全坏、全被必跳整组跳过、Q4-only 全缺项）或按实际可写行重算 `imported == 0` → `no_valid_rows`，零写入、不建空批次/指纹。`needs_mapping_rows > 0` 时先走 `missing_item_unresolved`，不落入本码。

成功写入（单事务）：

- 仅写入未跳过行：v1/v2 普通行 `from_src = 4`；v2 `退款子单`/`退款差额` 按角色写 `from_src = 5` 且 `detail_type` 沿用既有规则；本批所有写入行 `import_batch_id = batch_id`。
- 写一行 `import_batches`：`total = 全部数据行`、`imported = 实际写入行数`、`skipped = skipped_lines.len()`、`status = 1, deleted = 0`；成功时恒有 `imported = total - skipped`（`total = imported + skipped`）。
- 写文件指纹 `import_fp:{book_id}:{sha256}` 指向该批次；跳过行不写 `details`、不占 `import_row_key` 唯一索引、不写批次归属，仅在提交响应 `issues`（≤200，按行号升序）与批次 `skipped` 计数中体现。
- 重算受影响账户余额（含新建/对方/退款账户）；任一步失败整事务回滚、零残留。
- 无坏行且 `skipped_lines` 为空 → 正常导入全部行（`imported = total, skipped = 0, issues = []`）。

## 6. 稳定码

Storage 错误以容器前缀 `CSV_ERR:` / `XLSX_ERR:` 输出（如 `CSV_ERR:preflight_stale: ...`）；后续桥接卡可据此映射 BridgeError 与中英 l10n。

| 稳定码 | 触发 |
|---|---|
| `preflight_stale` | 提交时源文件字节 SHA-256 与预检绑定值不一致 |
| `skip_selection_invalid` | `skipped_lines` 重复/乱序/越界或不在数据行 |
| `skip_group_incomplete` | 必跳退款组/组合组未整组列入跳过 |
| `skip_line_not_invalid` | 试图跳过好行、缺项旧码行或不属必跳组的整组 |
| `too_many_invalid_rows` | `invalid_rows > 200`（含必跳整组非坏成员） |
| `no_valid_rows` | 无实际可写有效行 |
| `missing_item_unresolved` | 重校验存在未解析缺项行（Q2 边界，基线由内部 seam 覆盖） |
| `skip_group_member` | 提交响应 `issues` 中随必跳整组跳过的非 Q4 成员（报告码，不是拒绝错误） |
| `duplicate` | 既有指纹重复（`allow_duplicate=false`） |
| `v2_*` 结构/业务码 | 沿用 ADR-0095/现有 v2 校验稳定码 |

错误与 `issues.reason` 均为脱敏短句，不含原始备注、路径、订单号、账户/分类/成员名或原始行文本；`issues` 不写库（随响应返回，避免原文落库）。

## 7. 批次、撤销与重导

- `undo_import_batch(batch_id)` 沿用既有语义：软删当前账本该批次 `import_batch_id = batch_id` 的全部明细（含 v2 `from_src = 5` 退款子单/差额行），恢复/删除派生行，置批次 `status = 2, deleted = 1`，重算涉及账户；跳过行从未写入，无需额外恢复。
- 撤销后该批（含子单+差额）零残留；指纹指向已撤销批次，重导同一文件需重新预检、重新确认跳过（不记忆旧跳过决定），成功时新 `batch_id`、明细/余额幂等。
- 含跳过行的成功批次同样写指纹：同文件再次导入默认仍被 `duplicate` 拦截，显式 `allow_duplicate = true` 后可重新确认跳过。
- 历史 `xxjz-*` 批次仍只读拒绝撤销。

## 8. 与 v2 结构/引用关系

- v2 解析/结构校验复用既有 ADR-0095 规则；结构错误在任何预检/跳过路径整单稳定拒绝、零写入，不进入 `invalid_rows` 可跳列表，即使 `skipped_lines` 列出相关行也一样拒绝。
- 退款组/组合组的组关系由服务端重算，不信任客户端；`groups` 仅返回行号/关系，不含 `行键`/`组合组键`/名称/原文。
- 退款父单填组合组键或组合字段 → 结构错误 `v2_combo_invalid` 整单拒；组合组导入后以组内首行新 id 作 `combo_group_id` 锚点，整组跳过时组内无任何行落库。

## 9. 隐私与脱敏

- 预检与跳过响应只含行号、稳定码、脱敏 `reason`、计数与组行号；不含整行原文、备注原文、文件路径、订单号或账户/分类/成员名称。
- 报告可本地展示/复制，但跳过明细不写审计表、不写日志原文；后续如要持久化坏行明细需另立迁移 ADR。

## 10. 与 Q2（[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)）边界及实现状态

- Q4-only 基线（Storage 93-P2-3 + Bridge 93-P2-4）：`needs_mapping_rows` 在公开预检路径恒为 0；缺项旧码计入 `invalid_rows` 且不可跳过（列入 `skipped_lines` 报 `skip_line_not_invalid`）。
- **Q2 未实现**：不实现 `import_commit_with_plan`、缺项清单 `missing_items`、自动建项/映射 API 或 Q2 预检追加字段（Q4 的 `ImportPreflightDto`/`import_preflight`/`import_commit_skipping` 已在 93-P2-4 落地，但不等于 Q2 完成）；导入预检/跳过 UI 页面归 93-P2-10/11。Q2 的预检缺项字段与建项提交由 93-P2-5/6 交付，合同见 ADR-0098 与 [`import-missing-items.md`](import-missing-items.md)。
- 已在 Storage 内部保留 seam：`MissingItemPolicy::NeedsMapping` 可把不属必跳整组的纯缺项行计入 `needs_mapping_rows` 而不进 `invalid_rows`/`issues`，并让跳过提交在 `needs_mapping_rows > 0` 时整单稳定拒绝 `missing_item_unresolved`（零写入、不建批次/指纹、不落入 `no_valid_rows`）；内部单测覆盖该守卫与计数守恒。Q2 合并后须由桥接/计划提交接入 `item_resolutions` 并验收混合/全缺项全链路。
- 必跳整组内仅缺 Q2 项的成员在基线与 Q2 合并后均归 `invalid_rows`，随整组列入 `skipped_lines`、提交响应 `skip_group_member`、不进 `needs_mapping_rows`/`missing_items`、不要求 resolution；本卡已按该语义实现并有组内「A 坏日期 + B 缺账户」回归。
- `no_valid_rows` 口径按三者守恒：`needs_mapping_rows > 0` 先拒 `missing_item_unresolved`；`valid_rows == 0 && needs_mapping_rows == 0` 或实际重算 `imported == 0` 拒 `no_valid_rows`。

## 11. 测试

- 回归位置：`crates/rstar-storage/tests/import_preflight_skip.rs`（预检只读/计数守恒、CSV/XLSX、跳过成功、混合行与缺项不可跳、v2 结构拒绝、退款组/组合组整组跳过与部分选择、组内坏日期+缺账户、>200 与 `issues_truncated`、`no_valid_rows`、批次/撤销重导幂等、隐私不含原文）；`import_preflight` 模块内单测覆盖 `NeedsMapping` seam 与 `missing_item_unresolved` 守卫。
- Bridge 回归位置：`crates/rstar-bridge/src/api/tests/item93_p2_4_tests.rs`（DTO 字段/计数守恒/只读、稳定码与 `preflight_stale`/`skip_selection_invalid`/`skip_line_not_invalid`/`skip_group_incomplete`/`too_many_invalid_rows`/`no_valid_rows`、缺项不可跳、v2 结构拒绝、退款组/组合组整组跳过与 `skip_group_member`、`issues.len()=1` 仍 `issues_truncated`、导出加法字段 warning/v2 原因、`EXPORT_ERR:` blocking 零文件与修复后成功）；Dart 回归在 `app/test/user_error_test.dart` 与 `app/test/l10n_test.dart`（`EXPORT_ERR:` 中英映射、`errorText` 原码、未知码兜底）。
- 既有 `cargo test -p rstar-storage -p rstar-bridge` 回归覆盖旧 `import_csv`/`import_xlsx` 整单原子、图文包整包拒绝与 v2 结构错误。

## 12. 既有导出响应加法字段与 `EXPORT_ERR:`（93-P2-4）

- 不新增 `export_preflight` bridge 函数或独立预检 DTO；既有 `export_csv`/`export_xlsx` 函数名与参数不变，由 Storage 内部只读导出预检（[`ADR-0095` §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)）在写文件前判定。
- blocking：零文件，返回 `BridgeError` 消息以 `EXPORT_ERR:<code>` 开头（多个码按稳定顺序以 `; ` 拼接，无「非法数据: 」外壳）；码含 `export_ref_deleted`、`export_currency_unusable`、`export_currency_snapshot_missing`、`export_group_missing`、`export_loan_role_unresolved`、`export_refund_inconsistent`、`export_refund_combo_overlap`、`export_photo_package_v2_required` 等，登记在 [`ADR-0089` §4](../adr/ADR-0089-bridge-contract-cleanup-and-batch-apis.md)。
- 成功响应 `CsvExportDto` / `ExportFileDto` 仅做加法字段：`format_version`（`"v1"`/`"v2"`，与实际写出文件一致）、`needs_v2`、`v2_reasons`（稳定原因码：`v2_trigger_refund`/`v2_trigger_refund_diff`/`v2_trigger_loan_role`/`v2_trigger_target_amount`/`v2_trigger_combo`/`v2_trigger_due_date`/`v2_trigger_fee_included`/`v2_trigger_import_key`/`v2_trigger_is_reimburse`）、`reimportable`、`issues: Vec<ExportIssueDto>`、`issues_truncated`；`ExportIssueDto { code, severity, count, reason }`，成功响应只含 `severity = "warning"`（如 `export_transfer_category_ignored`/`export_category_missing`/`export_import_key_plaintext_omitted`/`export_refund_group_out_of_scope`/`v2_trigger_loan_role`），`count` 为受影响行数/组数；`reason` 在 P2-2 基线为稳定码映射（不含名称/备注/订单号/路径/原文），用户短句由 Dart l10n 按 `code` 映射。
