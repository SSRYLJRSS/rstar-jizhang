# ADR-0049：CSV 导入的重复识别（账本 + 文件摘要 + 列映射）

- 状态：已实施（2026-12-04）；2026-12-19 局部修订草案（移除列映射身份，收敛为标准导入文件指纹，见 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)，待 owner 书面批准 M-GATE）
- 日期：2026-12-04
- 关联：ADR-0041（导入预检/发布）、ADR-0048（v7 导入批次 `import_batches`）

## 背景

`import_batches` 记录每次 CSV 导入，但没有「这是哪份文件的哪次映射」的身份。
同一文件因重复点击、应用重启后重试、或系统重发而被导入两次时，会静默生成
两个批次和两份重复明细，用户只能逐条删或整批撤销；追溯时也分不清两批是否
同源。指南 §5 要求：按账本、源文件摘要和列映射识别已完成的导入，向用户提示
既有批次，并允许显式再次导入。

约束：

- 不改 schema（v7 已冻结在 ADR-0048；跨端真机在线迁移成本高）；
- 不改 CSV 文件格式与既有导入/撤销契约；
- 同一天同额的真实两笔（同一文件内的两行）不能受影响，检测粒度是「整份文件」；
- 撤销后允许重导（用户显式操作），不能变成永久黑名单。

## 决策

1. **身份**：`sha256("rstar-import-v1" + 列映射字段序列 + 源文件全文)`。
   - 映射字段按结构体顺序以 `0x1f` 分隔后参与摘要，所以同一文件换映射不算重复；
   - 摘要覆盖源文件原文，备注/金额任何改动都会换身份；
   - 文本导入 `import_book_from_str`（无文件名、无 UI 入口）不登记身份，保留同内容
     多次导入的旧行为，避免影响既有测试与脚本。
2. **持久化**：`configs` 表键 `import_fp:{book_id}:{sha256}`，值为批次 id。
   - 与批次同事务写入，导入失败/回滚不留记录；
   - 随数据库与备份一起跨重启、跨恢复保留；无 schema 变更；
   - 恢复旧备份后键值指向同一 id 的批次（整库恢复），不会误判到其他文件。
3. **判定**：同账本同身份且既有批次 `status=1 AND deleted=0` 时：
   - 默认（`allow_duplicate=false`）在写库前返回 `StorageError::Invalid`，文案以
     「重复导入：」开头并给出文件名、时间、批次号与本批行数；
   - `allow_duplicate=true` 时正常导入并覆盖身份键为新批次；
   - 既有批次已撤销（`deleted=1`）视为可重导，无需额外确认。
4. **桥接**：`import_csv` / `import_csv_mapped` 增加可选参数 `allow_duplicate`。
   FRB 生成 `bool? allowDuplicate`，旧调用点不传即默认拒绝。
5. **UI**：导入页捕获含「重复导入」的错误后弹确认框（标题「该文件已导入过」，
   动作「取消 / 仍要导入」）；确认后带 `allowDuplicate: true` 重发一次。两次的
   批次相互独立，可分别撤销。
6. **不做**（避免过度防御）：不建行级指纹表、不做跨账本去重、不在导入前单独
   预检接口、不改 CSV 格式、不清理指向已撤销批次的旧键（判定时按批次状态过滤）。

## 影响

- 迁移：无（只用 `configs`）。
- 兼容：Dart 侧参数可选，旧调用不传即拒绝重复；`import_book_from_path` /
  `import_book_from_mapped_str` 旧签名保留并默认拒绝，新增 `_with` 变体承载开关。
- 测试：
  - `csvio::tests::same_file_import_is_rejected_until_confirmed`（双击/重试不多建批；
    确认后两批并存）
  - `csvio::tests::duplicate_identity_survives_reopen`（关库重开 == 重启后仍识别）
  - `csvio::tests::undo_then_reimport_same_file_is_allowed`
  - `csvio::tests::mapped_import_duplicate_uses_mapping_identity`（换映射允许、
    同映射拒绝）
  - `csvio::tests::failed_import_rolls_back_batch_details_and_identity`（余额重算
    失败时批次/明细/身份键同事务回滚，修好后可重导）

## 备选与否决理由

- **`import_batches` 加 `file_sha256`/`mapping_json` 列**：需要 schema v8、迁移脚本与
  跨端升级验证，收益仅是查询方便；当前批次列表已有文件名与时间，够用。
- **只在 UI 内存里去重**：重启即失效，正是要修的场景。
- **按 CSV 行内容哈希逐行去重**：会把同一天同额的真实两笔误合并，违反账务语义。
- **撤销时删除身份键**：需要反查批次→摘要，多一次写；判定时过滤 `deleted` 已足够。

## 2026-12-19 修订注记（草案 · §6 / [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)，待 M-GATE 批准）

- 随着旧自定义列映射导入（`import_csv_mapped` / `CsvColumnMappingDto`）与旧 CSV v1/v2/v3 被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 删除，重复导入身份不再包含映射列字段序列，统一收敛为 **`(book_id, 源文件字节 SHA-256)`**，持久化键仍为 `configs` 表 `import_fp:{book_id}:{sha256}`，同时覆盖标准 CSV 与标准 XLSX 统一导入（`tabular_import.rs`）。
- 「默认拒绝并报原批次号、`allow_duplicate = Some(true)` 放行、撤销后允许重导」语义不变。
