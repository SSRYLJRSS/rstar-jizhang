# 导入预检与坏行跳过（Q4）

- 状态：Storage 内部实现已落地（93-P2-3）；Bridge API/DTO/FRB/UI/l10n 未在本卡改动，Q2 缺项建项未实现（边界见 [`import-missing-items.md`](import-missing-items.md)）。
- 合同依据：[ADR-0096](../adr/ADR-0096-import-row-skip-and-batch-undo.md)（预检/跳过/批次撤销）、[ADR-0095](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 结构错误与导出预检）、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)（Q2 优先级与必跳整组）。
- 本文件是非冻结合同文档；[`standard-ledger-v1.md`](standard-ledger-v1.md)、[`standard-ledger-v2.md`](standard-ledger-v2.md) 与 [`photo-package-v1.md`](photo-package-v1.md) 及各自 `.sha256` 字节不变。

## 1. 范围与默认行为

- 覆盖格式：标准单表 CSV/XLSX（v1 18 列与 v2 29 列）。
- 旧入口 `import_csv` / `import_xlsx` 保持整单原子：任一行错误整张拒绝、零写入，错误码、`ImportReportDto` 字段与旧报告行为不变。
- 新流程只在用户调用预检与确认跳过接口时启用：预检只读列出坏行；用户确认 `skipped_lines` 后才提交其余行。不确认或确认列表不覆盖坏行时整单拒绝、零写入。
- 图文包导入（`photo-package-v1` 及后续版本）仍整包拒绝，不因本流程放行跳行。
- 导出前预检是另一条内部只读路径（[`ADR-0095` §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)），本流程不新增导出预检 API、不改导出行为。

## 2. Storage 内部接口（本卡落点）

本卡只在 `rstar-storage` 新增内部模块 `import_preflight`（`crates/rstar-storage/src/import_preflight.rs`），公共 bridge/FRB/DTO 留待后续桥接卡：

- `import_preflight_path(conn, book_id, path, now_ms, utc_offset_ms) -> Result<ImportPreflight, StorageError>`
  - 路径扩展名 `.xlsx`（不区分大小写）按 XLSX 解析，其余按 CSV；只读，不写 DB、config、批次、明细、指纹。
  - 返回 `ImportPreflight`：`book_id`、`book_name`、`format_version`（`v1`/`v2`）、`source_sha256`、`total`、`valid_rows`、`needs_mapping_rows`、`invalid_rows`、`groups`（`ImportRowGroup`）、`duplicate_batch_id`、`issues`、`issues_truncated`。
- `import_commit_skipping_path(conn, book_id, path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, skipped_lines) -> Result<ImportReport, StorageError>`
  - 提交前重新读源文件、重算 SHA-256、完整重解析校验；成功复用现有 `ImportReport`（`total/imported/skipped/batch_id/issues`）。

文件级错误（表头/版本标记/编码/超限/解析失败）不返回预检报告，沿用既有稳定错误（如 `CSV_ERR:invalid_header`、`CSV_ERR:invalid_utf8`、`XLSX_ERR:size_limit`、`standard_ledger_version_unsupported` 等）。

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

- 本卡实现的是 **Q4-only 基线**：`needs_mapping_rows` 在公开预检路径恒为 0；缺项旧码计入 `invalid_rows` 且不可跳过（列入 `skipped_lines` 报 `skip_line_not_invalid`）。
- 本卡**不实现** `import_commit_with_plan`、缺项清单 `missing_items`、自动建项/映射 API、Bridge DTO 字段、FRB/App 改动；Q2 的预检缺项字段与建项提交由 93-P2-5/6 交付，合同见 ADR-0098 与 [`import-missing-items.md`](import-missing-items.md)。
- 已在 Storage 内部保留 seam：`MissingItemPolicy::NeedsMapping` 可把不属必跳整组的纯缺项行计入 `needs_mapping_rows` 而不进 `invalid_rows`/`issues`，并让跳过提交在 `needs_mapping_rows > 0` 时整单稳定拒绝 `missing_item_unresolved`（零写入、不建批次/指纹、不落入 `no_valid_rows`）；内部单测覆盖该守卫与计数守恒。Q2 合并后须由桥接/计划提交接入 `item_resolutions` 并验收混合/全缺项全链路。
- 必跳整组内仅缺 Q2 项的成员在基线与 Q2 合并后均归 `invalid_rows`，随整组列入 `skipped_lines`、提交响应 `skip_group_member`、不进 `needs_mapping_rows`/`missing_items`、不要求 resolution；本卡已按该语义实现并有组内「A 坏日期 + B 缺账户」回归。
- `no_valid_rows` 口径按三者守恒：`needs_mapping_rows > 0` 先拒 `missing_item_unresolved`；`valid_rows == 0 && needs_mapping_rows == 0` 或实际重算 `imported == 0` 拒 `no_valid_rows`。

## 11. 测试

- 回归位置：`crates/rstar-storage/tests/import_preflight_skip.rs`（预检只读/计数守恒、CSV/XLSX、跳过成功、混合行与缺项不可跳、v2 结构拒绝、退款组/组合组整组跳过与部分选择、组内坏日期+缺账户、>200 与 `issues_truncated`、`no_valid_rows`、批次/撤销重导幂等、隐私不含原文）；`import_preflight` 模块内单测覆盖 `NeedsMapping` seam 与 `missing_item_unresolved` 守卫。
- 既有 `cargo test -p rstar-storage -p rstar-bridge` 回归覆盖旧 `import_csv`/`import_xlsx` 整单原子、图文包整包拒绝与 v2 结构错误。
