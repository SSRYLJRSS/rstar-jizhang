# ADR-0081：schema v12 清理式迁移、成员仅服务借贷对方、标签/商家退场与外幣借贷核对

- 状态：已批准（owner 已完成 10 项拍板与公告口径 Q1 拍板；范围 S59-0～S59-4 实施）；2026-12-19 局部修订草案（§9.1 移除成员默认勾选框、§12 标准 18 列导出断代、§13 `test-floor` §6 显式例外，待 owner 书面批准 M-GATE）
- 编号说明：ADR-0080 由 Stage 3 预留；SCOPE59 使用 0081。
- 相关：ADR-0035（成员分摊一致性，本 ADR 取代其成员分摊写入/补丁口径）、ADR-0045/0047/0048/0051（旧扩展字段，本 ADR 清理其中标签/商家/成员分摊部分）、ADR-0075（跨账本转移，成员拒绝谓词由本 ADR 取代）、ADR-0076（方案 B 隐藏入口，本 ADR 升级为彻底退场）、ADR-0077（多币种与 schema v11，本 ADR 在其后升 v12）、ADR-0079（P3 OCR）、Stage 3 计划（从 v12 起步）。
- 依据：SCOPE59 规划 r11（owner 10 项拍板、Q1 公告拍板、两路复审与 R10-B1 组合拆单补齐）。
- 范围：schema v12 清理式迁移、storage 打开闸门与跨 crate 迁移事务契约、迁移预检/确认/公告、三路旧备份恢复预检与确认令牌、成员仅服务借贷对方与借贷必选、借贷编辑开放与 `loan_role` 重算、标签/商家彻底退场、CSV v4 14 列与 XLSX 10 列、导入预扫描分类、公共 DTO/API 冻结。

## 背景

1. 标签、商家、多成员分摊在 v11 仍保留底层表/列/API，但入口已由 ADR-0076 停用；旧数据、旧 CSV 列、旧筛选/模板/预算隐藏范围、旧自动映射长期形成兼容负担，且成员分摊金额一致性（ADR-0035）持续阻碍金额编辑与跨账本转移。
2. 借贷「对方」实际是单选成员引用，不需要金额；旧 `detail_members.amount_cents` 与 `details.member_amount_json` 让借贷与分摊耦合，旧 BORROW 组合组也无有效语义。
3. 旧版备份（`.db` / `.rstar` / 云配对暂存库）可能来自 v9/v10/v11；直接恢复/迁移缺少写锁内摘要比对与确认令牌，存在预览与确认之间数据变化（TOCTOU）风险。
4. owner 拍板：升 schema 版本并干净删除旧表/旧列；旧多人分摊清理；升级清理公告弹给所有会被清理/删数据的用户（不限是否用过成员分摊），逐条列出分类笔数与名称，零数据变化静默迁移；成员仅服务借贷对方；借贷有成员必选；开放借贷编辑。

## 决策

### 1. Schema v12（不可逆清理式迁移）

1. `SCHEMA_VERSION = 12`；v1 `SCHEMA_SQL` 不改，新库通过 v1→v12 迁移得到最终结构；老库/新库都删且只删一次。
2. **删除表**：`tags`、`tag_groups`、`detail_tags`、`shops`、`shop_groups`（含索引/触发器）。
3. **`details` 删除列**：`shop_id`、`shop_name`、`member_amount_json`；其余列（含 `combo_group_id/combo_name`、`split_parent_id/merged_into_id`、`cycle_id`、`refund_amount_cents`、`loan_role`、`currency_*`）保留。`combo_group_id/combo_name` 仅服务普通无成员分摊组合；旧 BORROW/混合组合组迁移拆单后清空。
4. **重建 `detail_members` 一次**（无金额）：

   ```sql
   CREATE TABLE detail_members (
       detail_id INTEGER PRIMARY KEY REFERENCES details(id) ON DELETE CASCADE,
       member_id INTEGER NOT NULL REFERENCES members(id)
   );
   CREATE INDEX idx_detail_members_member ON detail_members(member_id);
   ```

   迁移后只允许 BORROW 明细存在 0/1 行，且 `member_id` 同账本存在（可软删）。
5. **保留 `members` 整表/列**（`id, book_id, name, is_default, deleted, avatar_path`）；默认标记可编辑、任意成员（含默认/种子）可软删且不自动清 `is_default`。
6. `budget_items.scope_json` 保留列，内容仅 `groups/categories/accounts` 三维；空范围写 `NULL`。
7. `templates.detail_json`、`configs(saved_filters_*)`、`auto_maps` 表/列不变，迁移按结构感知 JSON 清理旧字段/行。
8. `seed.rs` 导出 `SEED_DEFAULT_GROUP_NAME = "默认分组"` 与 `DEFAULT_BOOK_ID`；新库不再插 `tag_groups/shop_groups`。
9. 备份必需核心表不变（`books/currencies/categories/accounts/details/configs`；`version>=11` 还需 `exchange_rates`）。旧版 App 不能打开 v12 库或 v12 备份（owner 已接受）。

### 2. 迁移分类器与删除谓词（`crates/rstar-storage/src/legacy_v12.rs`）

1. 对每条 `details`（所有账本，含 `deleted=1`）；成员只认同账本（`members.book_id == detail.book_id`），**`is_default=1` 不论 `deleted` 均算默认成员**（多行命中任一即可）。预检与迁移共用同一分类器。
2. **规则 A（非 BORROW）**：
   - A.1 空/普通：`detail_members` 0 行且 legacy 为空/空白/`null`/`[]`/`{}` → 保留、不写关联；`[]` 视为空数组不算损坏。
   - A.2 单默认成员全额（`SingleDefaultFull`，保留、不写关联、计 `single_default_normalized_count` 与 `cleanup_items.member_split_links_cleaned`）：A.2a relation 恰 1 行且该成员存在/同账本/`is_default=1`（软删可），行金额 == 父金额或 == 0（零占位），legacy 为空/空白/`null`/`[]`/`{}` 或 data/map 形态恰 1 条同账本默认成员且金额 == 父金额；A.2b relation 0 行且 legacy 为 data 形态 `{"data":[{"memberId":<id>,"amount":<金额>,...}]}` 或 map 形态 `{"<id>":<金额>,...}`，解析后成员条目总数恰 1，成员存在/同账本/`is_default=1`，金额 == 父金额。顶层非空数组/其他结构/额外无效条目不属于 A.2b。
   - A.3 真实分摊/损坏（加入物理删除集 `D0`，原因码 `legacy_split`/`corrupt_share`）：relation ≥2 行；单行成员非默认/跨账本/不存在/金额既非父也非 0；legacy 多成员/非默认/异额/与 relation 冲突/负值/非法类型/解析失败；relation 多行零占位；零占位非默认；legacy-only 多成员/非默认/异额/额外或无效条目/损坏/顶层非空数组/非 data/map 结构。
3. **规则 B（BORROW 一律保留记录，仅归一对方）**：`R` = relation 行中同账本存在成员去重 id 集（软删有效，跨账本/不存在忽略计 dirty）；`L` = legacy data/map 形态可解析的有效同账本成员 id 集（空/`[]`/`null`/`{}` 为空；顶层非空数组/其他损坏不计 id）。固定优先级：`|R|>1` → 清空计 `loan_counterparties_cleared`；`|R|==1` → 取该 id（忽略 legacy 冲突）；`|R|==0 && |L|==1` → 取 legacy 唯一 id；`|R|==0 && |L|==0` → 无对方（脏 relation/损坏 legacy 计 cleared，纯干净不计数）；其余 → 清空计 cleared。仅唯一有效同账本 id 写入 TEMP `v12_borrow_links(detail_id PK, member_id)`，绝不写跨账本/不存在 id。`loan_counterparties_normalized_count`（同 id 保留）不计 `has_changes`；`cleared` 计入 `cleanup_items` 与 `has_changes`。
4. **规则 C（闭包、组合拆单、摘要与公告清单）**：
   - `D` 初值 = D0。组合展开按 `group_key = COALESCE(combo_group_id, id)` 分组：组内含 BORROW → 全部 BORROW 保留并清 `combo_group_id/combo_name` 拆单；同组非 BORROW 任一行入 D → 该组全部非 BORROW 入 D，否则非 BORROW 保留并清 combo 指针拆单；全非 BORROW 且无行命中 D → 组合保持。BORROW 永不进 D。规则 D 实际清空 combo 指针的**幸存**记录（含 `deleted=1` 未被删行）计入 `combo_groups_split_cleared_count` 并逐条进入 `combo_split_details[]`；已入 D 的行只计 `deleted_details`，不重复计 combo。
   - 退款闭包：对 D 中每行 p，将 `from_src=5 AND cycle_id=p.id AND detail_type<>3` 的退款子单/差额行加入 D（含 `detail_type=4` 与差额行；`from_src=3` 不误删；BORROW 永不加入）；「组合展开 ↔ 退款闭包」迭代到不动点；`from_src=5` 带非空 `combo_group_id` 的脏数据按不动点处理并记异常。
   - `D` 为唯一删除集；预检 `deleted_details` 逐项列全 D（原因码 `legacy_split`/`corrupt_share`/`combo_cascade`/`refund_cascade`），与迁移 `v12_deleted_ids` 完全一致。
5. **seeds 噪声排除**：仅当分组行满足 `book_id == DEFAULT_BOOK_ID && name == SEED_DEFAULT_GROUP_NAME && 无任何 tags/shops 引用 && 该表该 book 下同名分组恰 1 行` 才判 seed 噪声不计；用户自建同名空组/软删组/额外同名组/其他账本同名组均计数。
6. **逻辑状态摘要**：对分类/清理读取或修改的全部数据按规范序流式长度前缀 SHA-256：`details` 全列（按 id）、`detail_members` 全列、`members` 分类读列、五旧表全部行、`budget_items.scope_json`、`templates.detail_json`、`configs` 的 `key LIKE 'saved_filters_%'` 值、`auto_maps` 全部行（按 id）；不含无关配置/时间。预览、确认与静默写锁内同源同算法。
7. **公告触发与清单（owner Q1 拍板 + 组合拆单补齐）**：
   - `has_changes == announcement_required == (deleted_details 非空 || cleanup_items 非空（含 combo split）)`。公告弹给所有会被清理/删数据的用户，不限是否用过成员分摊；零用户数据变化（新装/空库、仅 seed 默认分组、纯 schema/版本、仅 BORROW 同 id 规范化且无 combo 拆单）为 false，静默迁移不弹。
   - `MigrationPreviewDto` 公开字段增 `cleanup_items: Vec<MigrationCleanupItemDto>`、`announcement_required: bool`、`combo_groups_split_cleared_count: i64`、`combo_split_details: Vec<ComboSplitDetailDto>`。
   - `MigrationCleanupItemDto { kind: String, count: i64, amount_cents: Option<i64>, names: Vec<String> }`：只输出 `count > 0` 项，按固定分类顺序，稳定 `kind`：
     1. `non_borrow_split_records_deleted`（D 全量删除记录数/金额和，`names` 空）
     2. `member_split_links_cleaned`（`single_default_normalized_count`）
     3. `loan_counterparties_cleared`（`loan_counterparties_cleared_count`）
     4. `tags_removed`、`tag_groups_removed`、`detail_tag_links_removed`（`names` 按 id 排序）
     5. `shops_removed`、`shop_groups_removed`、`detail_shop_fields_cleared`
     6. `budget_items_scope_cleaned`（`names` 预算项名）
     7. `saved_filter_fields_cleaned`（`names` 保存筛选名/键）
     8. `template_fields_cleaned`（`names` 模板名）
     9. `auto_maps_removed`
     10. `combo_groups_split_cleared`（幸存被拆单行数，`amount_cents=None`，`names` 为这些行去重排序的非空 `combo_name`）
   - `ComboSplitDetailDto` 公开字段：`id, book_name, time_ms, detail_type, amount_cents, currency_id, currency_name, currency_amount_cents, account_name, target_account_name, group_name, category_name, remark, combo_group_id, combo_name, counterparty_member_id, counterparty_member_name, counterparty_member_deleted`（只读展示，不伪造空名；无对方按 0/false）。
   - `cleanup_items` 各项与既有计数/明细同源、不重不漏、不伪造名称；仅标签清理也弹公告。

### 3. 迁移固定步骤（v12 事务内核心）

1. 分类器生成 TEMP `v12_deleted_ids(id, reason_code)`、TEMP `v12_borrow_links`；expected 提供时先比对 `logical_state_digest`/`expected_deleted_ids`（不一致 `PreviewChanged`、零 DML）。
2. 按 D 删除 `details`（含回收站）及其闭包；退款项只删 `from_src=5 AND cycle_id IN D AND detail_type<>3`；清五张旧表 `detail_tags/tags/tag_groups/shops/shop_groups`。
3. 重建 `details` 一次：新表 `details_v12`（列/索引/部分索引/FK 以基线实查固化）复制剩余行→drop→rename→重建索引；**不重建 `detail_members`**。
4. 重建 `detail_members` 一次：drop 旧表→建新表+索引→由 TEMP `v12_borrow_links` 写入。
5. 幸存指针清理：`split_parent_id/merged_into_id` 指向 D 内 id 置 NULL；组合拆单按规则 D 清 `combo_group_id/combo_name`；普通组合未命中保持。
6. 退款父单缓存：父单存活且退款子单/差额行被删者，直接调用 `DetailRepo::refund_sum(parent_id)`（`detail_type=4 AND from_src=5 AND cycle_id=? AND deleted=0`，差额子单不计）写回 `refund_amount_cents`。
7. 结构感知 JSON/列表清理（无新依赖的最小 AST，64 位整数不经浮点）：`budget_items.scope_json` 仅保留 `groups/categories/accounts`（非法/非对象置 NULL 计清理）；`configs` 的 `saved_filters_*` 每个数组元素的 `filter` 子对象删 `tagIds/memberIds/shopId`（不删顶层/其他键）；`templates.detail_json` 删顶层 `shopId/shopName/tagIds`；解析失败保持原值不计清理。
8. `auto_maps` 删除 `map_kind IN ('shop','tag','member')`；保留其他 kind。
9. 全账户 `AccountRepo::recalc_balance` 重算，`opening_balance_cents` 不变；`PRAGMA foreign_key_check` 空、`integrity_check` ok、写 `user_version=12`；DROP TEMP 表。正常迁移/重试完成后无 TEMP 残留。

### 4. Storage 跨 crate 公开事务契约（模块 `rstar_storage::migrate`，仅 workspace 内使用）

```rust
pub struct MigrationExpectation {
    pub original_schema_version: i32,   // 预览/令牌对应的原库版本（0..=11；v10/v9 即 10/9）
    pub migrated_shape_version: i32,    // 必须 == 11；核心进入断言
    pub source_snapshot_digest: String, // 预览/恢复包快照文件 sha；仅临时快照/恢复包来源校验
    pub logical_state_digest: String,   // v11 形状上按规则 C 计算
    pub expected_deleted_ids: Vec<i64>, // v11 形状上排序去重后的删除集合 D
}
pub struct V12Outcome {                 // 公开字段，供 bridge/测试读取
    pub deleted_ids: Vec<i64>,
    pub deleted_live_count: i64,
    pub deleted_recycle_count: i64,
    pub remaining_details_count: i64,
    pub remaining_amount_sum: i64,
}
pub fn migrate_schema_in_tx(conn: &Connection, from: i32, to: i32) -> Result<(), StorageError>;
pub fn migrate_v12_in_tx(conn: &Connection, expected: Option<&MigrationExpectation>) -> Result<V12Outcome, StorageError>;
pub fn migrate(conn: &Connection) -> Result<(), StorageError>;
pub fn migrate_up_to(conn: &Connection, target: i32) -> Result<(), StorageError>;
pub fn migrate_with_expected(conn: &Connection, expected: &MigrationExpectation) -> Result<V12Outcome, StorageError>;
pub fn migrate_candidate_with_expected(conn: &Connection, expected: &MigrationExpectation) -> Result<V12Outcome, StorageError>;
```

1. `migrate_schema_in_tx`/`migrate_v12_in_tx` 不自开 BEGIN/COMMIT、不碰 `PRAGMA foreign_keys`。`migrate_schema_in_tx(conn, from, to)` 仅支持前缀到 11：要求 `0 <= from < to`、`to == 11`、当前 `PRAGMA user_version == from`，否则返回 `MIGRATION_ERR:invalid_target:` 且零 DML；通过后在事务内执行迁移 SQL 并更新 `user_version`（不提交）。`migrate_up_to` 的 `0..=11` 任意目标用私有步进 helper，不绕过校验；`target<0`/`>11`/`<current_version` 返回 `MIGRATION_ERR:invalid_target:`。
2. `migrate()`：`user_version == 12` 为 no-op（不开事务、不创建/不修改/不清 TEMP、不碰 FK/数据）；`> 12` 返回 `MIGRATION_ERR:future_version:`；`< 12` 事务外 FK OFF→`BEGIN IMMEDIATE`→`from<11` 调 `migrate_schema_in_tx(from, 11)`→`migrate_v12_in_tx(conn, None)`→提交/回滚→finally FK ON。仅用于临时副本/旧备份沙箱/新库初始化/测试夹具，不用于 live 确认或静默主库。
3. `migrate_v12_in_tx`：进入断言 `user_version == 11`（无 expected 也要求调用方先跑前缀）；清理同连接 TEMP 残留；`expected=Some(e)` 时校验 `migrated_shape_version == 11`、`original_schema_version` 字段范围（核心不做 live 版本比较；由调用方在前缀前比对；超范围如 -1/12 拒绝），分类比对摘要与排序去重后的 D，不一致立即 `PreviewChanged`（零 DML）；`source_snapshot_digest` 核心不使用。执行上述固定步骤 2–9 并返回 `V12Outcome`；返回前 DROP TEMP。
4. `migrate_with_expected(conn, expected)` 为**事务内入口**（`migrate_with_expected_in_tx` 仅为私有内部实现，不进公共边界）：不负责目录/不做安全备份/不开事务/不提交/不碰 FK；要求调用方已 `BEGIN IMMEDIATE`。它断言 `user_version == 11`（否则 `PreviewChanged` 零 DML）→校验 expected→在 v11 形状比对 digest/D（不符 `PreviewChanged` 零 DML）→`migrate_v12_in_tx(conn, Some(expected))`→返回 `V12Outcome`。
5. `migrate_candidate_with_expected(conn, expected)` 为三路旧备份候选迁移公共 helper，不负责目录/备份/换库：`PRAGMA foreign_keys=OFF`（事务外）→`BEGIN IMMEDIATE`→读 `from = PRAGMA user_version`，`from != expected.original_schema_version` → `ROLLBACK`→`PreviewChanged`（零 DML）→若 `from < 11` 同事务 `migrate_schema_in_tx(conn, from, 11)`（不提交）→`migrate_with_expected(conn, expected)`（v11 形状比对）→`PRAGMA integrity_check`/`PRAGMA foreign_key_check`→`COMMIT`；任一步失败 `ROLLBACK`（finally 恢复 `PRAGMA foreign_keys=ON`），候选仍是原 v9/v10/v11，无 v11 中间态、无 safety/换库。
6. `StorageError` 新增 `PreviewChanged` 变体，Display 精确包含 `MIGRATION_ERR:preview_changed:`（经 bridge 可带 `非法数据: ` 前缀，Dart 用 `indexOf` 解析）。
7. 错误码：`MIGRATION_ERR:{pending|confirmation_required|preview_changed|not_pending|future_version|invalid_target}:`；`MEMBER_ERR:{counterparty_required|counterparty_deleted|counterparty_invalid|counterparty_not_allowed|counterparty_present|combo_loan_not_allowed}:`（`unsupported_member` 仅由 `TRANSFER_ERR` 承载）；`TRANSFER_ERR:` 既有码 + `counterparty_required`；`CSV_ERR:{legacy_removed_columns|v3_unsupported}:`。Dart `format.dart` 增 `memberErrorText/migrationErrorText/csvErrorText`，原始诊断仅 `debugPrint`。

### 5. Storage 打开闸门与调用点

1. `rstar_storage::open(path)` 安全闸门：不创建不存在/空文件、不产生 `-wal`/`-shm`；先无写入判版本（含未 checkpoint WAL 的只读判定）。`user_version == 12` → 正常打开（apply pragmas）；`1..=11` → `MIGRATION_ERR:pending:` 错误、零写入；`> 12` → 未来版本错误；`== 0` 不被 `open` 自动迁移。
2. `rstar_storage::open_new(path)`：显式新库初始化（仅不存在/空库/测试 fresh）：创建/打开→apply pragmas→`migrate()` 包装（FK OFF 事务外）到 v12；不得用于已有旧版本迁移。
3. `rstar_storage::open_confirmed_migration(path)`：显式授权迁移连接（只 apply pragmas，不自动迁移）；供 bridge `confirm_migration`/恢复沙箱/测试夹具。
4. 调用点清单（S59-2 全部处理）：`api.rs:39` 别名拆分；`open_db` 新库分支/同路径 v12 快路径/旧库预检确认；恢复回调只重开已确认/迁移后的 v12 库；`auto.rs`/`auto_jni.rs` 所有直接 open 保持 guarded `open`；`auto_ocr_test_support.rs` 的 `temp_db` 改 `open_new`、`open_conn` 仅用于 v12 夹具；`xtask/src/main.rs:178/264/302` 逐处语义（`:302` 已存在非空 v12 候选用 guarded `open`，不是 `open_new`；已有旧版目标显式拒绝并提示，不静默迁移）；`lib.rs` 内联 `testutil`/storage 测试/bridge 测试/examples 建新库用 `open_new` 或测试 helper。
5. `recover_pending_db_swap(&Path) -> Result<bool, StorageError>`：主库旧版本（`1..=11`）/pending sidecar/进程 pending 时不移动/不替换任何文件或日志、返回 `Ok(false)` 交回 `open_db` 预检；正常完成恢复 `Ok(true)`；无可恢复 `Ok(false)`；真实 I/O 错误 `Err`。`auto.rs` 在调用前先做无写入版本/pending 检查；`open_db` 先判版本/pending 再收敛；仅 v12/已确认路径做文件级收敛。

### 6. 迁移预检、确认与持久化清单

1. `open_db(dir)`：新库/空库 `open_new` 初始化 v12+seed；v12 清理残留 sidecar 并保留同路径快路径；旧版本 `1..=11` 在 `recovery_gate` 读保护下对主库创建 WAL 安全快照到临时目录（不裸 copy/不写主库），若 `<11` 在临时副本 `migrate_up_to(11)`，在 v11 形状运行分类器生成预览与 expected（`original_schema_version`=原库版本、`source_snapshot_digest`=快照文件 sha、`logical_state_digest`/`expected_deleted_ids`=v11 形状计算值）；临时快照/副本用后清理。
2. `has_changes/announcement_required == true`：不迁移/不 seed/不装业务连接；原子写 `<dir>/rstar-v12-migration-preview.json` sidecar（完整 `MigrationPreviewDto`、`confirm_token`、`expected`、`pending_app_info`（`book_id/book_name/currency_id/month_start/display_currency_*/currency_audit/legacy_audit_read_only`））；清空 `CONN/DB_PATH`；置进程 pending；返回 `AppInfo{pending_migration:true}`；重启从 sidecar 恢复，sidecar 缺失/损坏时重建临时快照重写 sidecar；残留 sidecar 与当前快照不一致时刷新清单/sidecar。
3. `has_changes == false`（零变化）：走统一 live 顺序（§7）静默迁移，不写 pending、不弹窗。
4. `get_migration_preview(dir) -> MigrationPreviewDto`（非 Option；非 pending/v12 固定 `MIGRATION_ERR:not_pending:`）；`confirm_migration(dir, confirm_token) -> AppInfo`（token 不存在/过期 `confirmation_required`，摘要/集合变 `preview_changed`，非 pending `not_pending`，返回 `AppInfo{pending_migration:false}`）。
5. 用户「暂不升级，退出」：不写库/不改 sidecar/不清 pending，直接退出；下次启动重新预检提示。
6. pending 期间除 `get_migration_preview`/`confirm_migration` 外业务 API/备份/云恢复/自动记账/直接 open 返回/拒绝 `MIGRATION_ERR:pending:`，零写入。Dart 根闸门放在 `MaterialApp.builder` 最外层：pending 时直接返回阻塞页/对话框（不返回 child、不 build 路由/`AppShell`/`UpdatePromptHost`、不跑 `_startupTasks`），确认成功后刷新连接/币种会话/缓存再渲染；`showV11UpgradeNoticeIfNeeded` 不再叠窗。
7. `MigrationPreviewDialog` 根级阻塞（`barrierDismissible:false`、`PopScope(canPop:false)`），按 DTO 非空项逐条渲染分区：删除记录（含连删与原因）、成员分摊关联/借贷对方清除、组合记账组拆分（第 10 类 + `combo_split_details`）、标签与商家、旧预算隐藏范围、保存筛选/模板旧字段、其他清理（自动映射）。文案全部 Dart l10n，Rust 只回结构化 `kind`/`reason_code`。

### 7. Live/恢复统一执行顺序（确认、无变化静默、三路旧备份共用）

安全备份由调用方（bridge `open_db`/确认/云恢复/本地恢复）在事务外完成：

1. 本地绑定/token/sidecar/摘要/目标指纹校验（不创建库文件、无 DML；未确认/失败不建备份、不迁移、不换库、不 bump epoch）。
2. 进入 `recovery_gate` 写门。
3. 事务外 `VACUUM INTO <dir>/.rstar-before-v12-<stamp>.tmp`（唯一临时名；失败立即中止、清理半成品 `.tmp`、无 DML、原错误可重试）。
4. 本地校验通过后原子 `rename` 为最终 `<dir>/rstar-before-v12-<stamp>.db`（先备份后比对，比对在 BEGIN 内；rename 失败清理临时/最终、原错误）。
5. 调用 `migrate_candidate_with_expected(conn, &expected)`（事务内比对、前缀、核心、完整性校验、COMMIT）。
6. 一致成功：保留最终安全备份、删 sidecar、清 pending、恢复 FK ON；恢复路径此时才进入 safety/换库，`bump_db_epoch_before_restore` 在校验/迁移通过后、实际换库前。
7. `PreviewChanged`：helper 已 ROLLBACK（原版本、零 v12 DML）→调用方删除本次新建最终备份并清 `.tmp`（无 `.tmp`/safety 残留）→返回 `PreviewChanged`（`MIGRATION_ERR:preview_changed:`）；恢复路径不换库/不 bump epoch。
8. 外部错误（`VACUUM INTO`/磁盘满/rename/事务 I/O/完整性失败）：ROLLBACK 回原版本、删除本次最终/临时备份（零残留）、sidecar/预检保留可重试、返回原错误（不误报 `preview_changed`）；恢复路径不换库/不 bump epoch。
9. 崩溃窗口：rename 前崩溃只可能留 `.tmp`，启动清理陈旧 `.tmp`；rename 后至 COMMIT 前崩溃留下完整原库最终备份 + sidecar，下次启动按 pending/预检处理。
10. `backup.rs::list_snapshots` 排除最终前缀 `rstar-before-v12-*` 与 `rstar-before-restore-*`（临时 `.tmp` 启动清理）。

### 8. 三路旧备份恢复（`.db` / `.rstar` / 云配对暂存库）

1. 三路均使用服务端生成/校验 `confirm_token`（不接受孤立 bool）：绑定操作类型、allowlist 路径或暂存路径、源文件/暂存库内容 sha256、源 schema 版本、`preview_digest`（逻辑状态摘要+排序删除集合/计数）、目标当前库摘要/指纹（`target_digest`）；缺失/过期/无票据 → `MIGRATION_ERR:confirmation_required:`；源/目标/预览任一摘要变化 → `MIGRATION_ERR:preview_changed:`。
2. `inspect`/预览在独立沙箱临时副本上进行：若版本 `<11` 仅在沙箱 `migrate_up_to(conn, 11)` 生成预览；不修改原备份/暂存候选/工作候选；v<11 候选不得提前原地迁移。
3. `.db`：新增 `inspect_restore_backup(dirs, path) -> BackupRestorePreviewDto`（同 `restore_backup` allowlist，返回 `migration_required/schema_version/source_digest/target_digest/preview_digest/confirm_token/migration_preview` 及原计数；v12 候选 `migration_required=false`、`confirm_token=None`）；`restore_backup(dirs, path, now_ms, confirm_token: Option<String>) -> AppInfo`；`backup.rs` 的 `prepare_confirmed_candidate` 仅校验原始 path allowlist、复制到独立 work 副本并准备 expected（不提前迁移）；确认后按 §7 生成 `rstar-before-restore-<stamp>` safety，再 `migrate_candidate_with_expected(work_conn, &expected)`；`verify_candidate_copy` 只验证已迁移 v12 候选；`bump_db_epoch_before_restore` 移到校验/迁移通过后。
4. `.rstar`：`inspect_bundle` 不原地 migrate 暂存库，复制独立沙箱预检；`RestorePreview` 增 `migration_required/migration_preview/confirm_token`；`TicketEntry` 增 `migration_required/source_digest/preview_digest/confirm_token/target_fingerprint/target_digest/migration_confirmed`；storage `confirm_restore(ticket, confirm_token)` 校验票据/token/暂存库摘要/目标指纹与 `target_digest` 后置 `migration_confirmed=true`（不 migrate/不换库/不 safety/不 epoch）；bridge 新增 `confirm_rstar_restore(ticket, confirm_token)`；`commit_rstar_restore(ticket, now_ms)` 与 `cancel_rstar_restore(ticket)` 签名不变；`commit_restore` 未确认拒 `confirmation_required`，确认后按 §7 建 safety 并调用 `migrate_candidate_with_expected(staging_conn, &expected)`；未确认不 migrate/不 safety/不换库。
5. 云配对暂存库：新 FRB DTO `LedgerRestoreInspectDto`；bridge 新增 `inspect_ledger_restore(staged_db_path, staged_photos_dir, now_ms, allow_missing)`（校验暂存路径在恢复暂存目录内，沙箱预检）与 `commit_ledger_restore(staged_db_path, staged_photos_dir, now_ms, allow_missing, confirm_token: Option<String>)`；Dart `LedgerRestorePreview` 映射 `migrationRequired/migrationPreview/confirmToken`；`PhotoRestoreController.commit(preview, {required allowMissing})` 签名不变，token 由 `cloud_restore.dart` 透传；`cloud_page.dart` 调用前展示同一迁移对话框；`recover_pending_restore` 不绕过。
6. `target_fingerprint`（`restore_bundle.rs`）：删 `shop_name`，改为 `SELECT detail_id, member_id FROM detail_members ORDER BY detail_id, member_id` 流式按行长度前缀 SHA-256；前缀升版 `rstar-restore-target-v3`；兼容 v11 多行/v12 单行；v11 目标库仅 `amount_cents/is_custom` 变化不改指纹（成员 id 未变），v12 后改对方使旧票据失效。
7. 预览口径：原包 `detail_count/amount_sum_cents` 为迁移前候选口径；`migration_preview` 给 `remaining_*/deleted_*`；`source_count == remaining + deleted`。

### 9. 成员仅服务借贷对方与借贷必选

1. 设置页恢复成员管理入口，`/members` 保留；删 `/tags-shops` 与 `TagsShopsPage`；成员页保留姓名、默认 checkbox（可编辑）、头像、`membersPageHint`、`editMember`；任意成员（含默认/6 种子）可软删（`deleted=1`，不清 `is_default`）。*(2026-12-19 修订草案 · A15 / UX-20b，待 M-GATE 批准：成员管理页移除默认成员勾选框，编辑既有成员时保留原 `is_default` 不变，数据层列与软删规则不变。)* `MemberPickerSheet` 只列 live 同账本成员、标题 `memberPickerTitle`、无 `currentBook` 副标题、空态 `memberPickerEmpty`；删除 `TagPickerSheet/ShopPickerSheet/MemberSplitSheet`（`splitEvenly` 保留）。
2. 旧借贷引用软删成员：`DetailDto.counterparty_member_id/name/deleted` 返回原 id/name 与 `counterparty_deleted=true`；UI 用 `memberDeletedLabel(name)`（空名回退 `memberDeletedFallback`）；未改可保存，新选仅 live。
3. `DetailSaveInput.counterparty_member_id: Option<i64>`：`None` 不改、`Some(0)` 清除、`Some(id>0)` 设置/校验；仅 BORROW 可非 0。`ComboSaveInput` 无对方字段。
4. Rust 权威规则（`save_detail_full_on` 与 `update_detail_on` 共用）：
   - 新建 BORROW：有 live 成员必须 `Some(id)` 存在/同账本/`deleted=0`，`None`/`Some(0)` → `counterparty_required:`；软删 → `counterparty_deleted:`；不存在/跨账本 → `counterparty_invalid:`。无 live 成员只允许无对方；任何 `Some(id>` 均拒且零写入。
   - 编辑 BORROW（`save_detail_full`）：`None` 保持存量（含已删旧成员）；`Some(0)` 清除（有 live 拒 `counterparty_required:`，无 live 允许）；`Some(id>0)` 等于原对方 id（含已删）按未改允许，否则必须存在/同账本/live。结果仍 BORROW 且无对方且有 live → `counterparty_required:`。
   - 非 BORROW：`None`/`Some(0)` 允许；`Some(id>0)` → `counterparty_not_allowed:`。
   - `update_detail_on`（无对方参数）不能改对方；结果复用校验：非 BORROW→BORROW 有 live 拒 `counterparty_required:`；BORROW→非 BORROW 原对方存在拒 `counterparty_present:`（须经 `save_detail_full Some(0)` 清除）；原无对方允许。
   - 所有拒绝零写入 + marker（含 `非法数据: ` 包装）。
5. 复制/转移：同账本 `copy_details_on` 复制 BORROW 对方同一 `member_id`（含已删）；原无对方且本账本有 live 拒 `MEMBER_ERR:counterparty_required:`；跨账本 `copy/move` 任一 BORROW 有对方（含已删）拒 `TRANSFER_ERR:unsupported_member:`；无对方且目标有 live 拒 `TRANSFER_ERR:counterparty_required:`；目标无 live 允许。

### 10. 借贷编辑开放、`loan_role`、类型切换、禁止组合借贷

1. `detailEditable` 放行 3（0..3 可编辑；系统 4 不可）；首页/列表/搜索进 `CreatePage(editId)` 回显金额/原币/币种/日期/账户/分类/备注/还款日/paid/对方；保存统一 `save_detail_full`（编辑对方只走该 API）。**2026-12-17 注记（ADR-0083）**：只读页与编辑回填按 ADR-0083 单币种 UI 口径改为纯数字主币金额（旧外币明细单行主币数字、编辑按主币回填并保存归 identity），DTO/原币快照字段仍按本节保留。
2. `loan_role` 重算：`update_detail_on`/`save_detail_full_on` 在旧或新 `detail_type == 3` 且 `detail_type`/`category_id` 变化时先 `loan_role=None`（离开 BORROW 同时 `due_date_ms=None`）再按新分类重算；旧/新账户均重算余额。
3. 类型切换：BORROW→支出/收入/转账，原对方存在时 `save_detail_full` 仅 `Some(0)` 同步清除并切换允许；`None` 拒 `counterparty_present:`；`Some(id>0)` 拒 `counterparty_not_allowed:`；成功清 `loan_role/due_date_ms`；`update_detail_on` 原对方存在即 `counterparty_present:`。Flutter 切前确认。非 BORROW→BORROW 按必选规则。
4. 禁止组合借贷：`save_detail_combo_on` 对 `detail_type == 3` 一律 `MEMBER_ERR:combo_loan_not_allowed:` 零写入；Dart 借贷档 `allowCombo:false` 并提示 `comboLoanNotAllowed`；旧 BORROW 组合迁移拆单保留后按单条编辑/删除。
5. `split_detail`/`merge_details` 仅支出/收入；`soft_delete_details_on` 组合展开保持；`expand_transfer_combos` 普通组合保留无成员字段。

### 11. 标签/商家退场、预算/筛选/模板/报表清理

1. 删 `repo/tag.rs`、`repo/shop.rs` 及导出；清各仓库/导入导出/恢复中的旧引用；bridge 删标签/标签组/商家/商家组 CRUD、`list_detail_tags/set_detail_tags/add_detail_tags_batch/list_detail_members/set_detail_members` 与 `TagDto/TagGroupDto/ShopDto/ShopGroupDto/MemberShareDto`；保留成员 CRUD/`MemberDto`。
2. `auto_maps`：删/停用 `SHOP/TAG/MEMBER` 常量，运行时只保留 ACCOUNT/currency 等有效 kind；`importer::import_auto_maps` 跳过三类并计数；迁移删旧行。
3. `DetailRepo::purge`/`BookRepo::purge_in_tx` 去旧五表 SQL；`DetailDto` 增 `counterparty_member_id/name/deleted`，删 `tag_ids/member_ids/has_member_split/shop_id/shop_name`。
4. 预算 `BudgetScope/BudgetScopeDto` 三维（groups/categories/accounts），解析忽略旧键，保存只写三维规范 JSON，stats 删旧条件。
5. `SearchFilter/SearchFilterDto` 删三字段与相关 SQL/JOIN/子查询；Dart `SearchFilterData` 三字段/loader 清理；`saved_filters_*` 读写按 `filter` 子对象清理/忽略三键，旧 JSON 容错。**2026-12-17 注记（ADR-0083）**：`SearchFilterDto` 保留不改；Dart 旧保存筛选读写与搜索前把 `currencyId` 归一 `-1`，筛选页移除币种筛选 UI。
6. `TemplateFields/TemplateDto/TemplateSaveInput` 删 `shop_id/shop_name/tag_ids`；旧 JSON 迁清、读取忽略旧键。
7. 报表三维（group/category/account）；删三字典请求与旧维度分支/l10n；所有报表/搜索/预算实时 SQL 无需另清缓存。
8. Dart 删除 `tags_shops_page.dart` 与 `/tags-shops` 路由、TagPicker/ShopPicker/MemberSplit 引用，清理列表/搜索/筛选/创建页/导入页/预算/报表/模板中的旧字段与旧 loader。

### 12. CSV v4 14 列、XLSX 10 列与导入

> **2026-12-19 修订草案（Q1 方案 A，owner 2026-12-19 已定 / [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)，待 M-GATE 批准）**：本节的 CSV v4（14 列）、XLSX（6 表 10 列）、旧 CSV v1/v2/v3 兼容导入、自定义列映射、支付宝预设、ObjectBox `.lch` 预扫描与小星六表导入，拟于 WP-06 整体断代并由 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 的 **18 列统一标准单表（CSV 与 XLSX 100% 同构）**取代；旧 Rstar CSV v4 / 旧 6 表 XLSX 不再直导，改由离线 Conversion Skill 提供转换规则；库内既有 `xxjz-*` 数据只读保留。

1. **CSV v4**：`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000`；新常量 `HEADER_V4`；`export_book_to_string`/`export_book_range_to_path` 写 v4；查询与 `build_row` 删角色/标签/商家，保留币种名/原币/汇率。**2026-12-17 注记（ADR-0083）**：CSV v4 列与导入行为保留不变；旧外币行在 UI 只读页按主币单行数字展示、编辑保存归一为 identity。
2. 导入版本识别：
   - v4 原生 14 列；`汇率x1000` 按既有 v2 口径换算内部 e8。
   - v2 旧 17 列：全文件扫描三旧列（正确处理引号/空白/首尾空白），任一非空 → 整文件拒 `CSV_ERR:legacy_removed_columns:`；全空按 v2 原列位/口径导入（x1000 换算）。
   - v1 旧 14 列：同样检查三旧列；全空按 v1 原列位（11 有效列）既有口径导入，不按 v4 错位读。
   - v3 旧 19 列：明确不支持，整文件拒 `CSV_ERR:v3_unsupported:`。
   - 映射导入 `import_book_from_mapped_str_with` 删 `shop` 映射，内部生成 v4；对原始 CSV 同样旧列非空整文件拒绝；`CsvColumnMappingDto` 删 `shop`。
   - 支付宝导入忽略 `交易对方`，不写 `shop_name`。
3. 报告：`CsvRowIssueDto.code: String`（保留 `reason` 诊断）；`ImportReportDto` 增 `skipped_member_split_count`、`dropped_tags_count`、`dropped_shops_count`；稳定码 `legacy_member_split`；l10n `csvLegacyRemovedColumns/csvV3Unsupported/importSkippedMemberSplit/importDroppedTagsShops`。
4. **XLSX 10 列**：`日期,金额,一级分类,二级分类,账户,对方账户,备注,报销,不计收支,收付`（删商家/标签列与 SQL）；`sheet_rows` 索引 0..9。
5. **ObjectBox 导入预扫描**：先读取/预扫描原始 Detail（含 `memberAmount` legacy）与关系建预表，再用共用分类器决定导入/跳过；非 BORROW 空/单默认全额/零占位（含 legacy-only A.2b）→ 普通导入不写 `detail_members`，真实分摊/多成员/非默认/异额/损坏 → 跳过并报 `legacy_member_split`；BORROW 按规则 B 写唯一同账本对方；标签/商家/分组不导入并计 `dropped_*`；`import_auto_maps` 跳过三类计数；保留 `import_members`；对账 `total = imported + skipped`，`db_amount_sum` 仅实际导入。
6. **小星六表导入**：`preflight.rs` 解析 `角色`（含 `自己：<金额>`、退款回补）后套用共用分类器：单默认全额 → 普通导入；多成员/非默认/异额/非法 → 跳过报 `legacy_member_split`；BORROW `借贷对象` → 写新 `detail_members` 单行；删旧 `member_amount_json` 写出；标签/商家不建并计数。

### 13. 公共边界冻结与测试要求

1. 冻结项：schema v12；storage `open/open_new/open_confirmed_migration` 与 `rstar_storage::migrate::*` 公开项（`MigrationExpectation`/`V12Outcome` 公开字段、`migrate_schema_in_tx`/`migrate_v12_in_tx`/`migrate`/`migrate_up_to`/`migrate_with_expected`/`migrate_candidate_with_expected`，`migrate_with_expected_in_tx` 私有）；`StorageError::PreviewChanged`；bridge 删除标签/商家/份额 API/DTO；新增/修改的预检确认、三路恢复接口/DTO/`confirm_token`；`MigrationPreviewDto` 新增字段（`cleanup_items`/`announcement_required`/`combo_groups_split_cleared_count`/`combo_split_details`）、`MigrationCleanupItemDto`、`ComboSplitDetailDto`；`DetailDto/DetailSaveInput/ComboSaveInput/SearchFilterDto/Template*/CsvColumnMappingDto/ImportReportDto/CsvRowIssueDto`；`RestorePreview/TicketEntry` 迁移确认字段；`LedgerRestoreInspectDto`。
2. 生成物 `app/lib/src/rust/api.dart`、`frb_generated.*`、双 ABI `jniLibs/*/librstar_bridge.so`、`scripts/native-artifacts.lock` 由 FRB 2.13.0 codegen 与 `cargo ndk` 工具同批产生，禁手改；`RstarAccessibilityService.java` 行数只减不增；release 不开 R8；不新增依赖。
3. 测试矩阵（合成数据）：见 SCOPE59-plan r11 §4.3 Rust 1–33、35（跨 crate 契约测试放 `crates/rstar-bridge/src/api.rs` 的 `#[cfg(test)]`，调用真实冻结路径；`migrate_with_expected` 需调用方 `BEGIN IMMEDIATE` 前置）、36（Q1 公告触发/清单，含仅标签清理、仅组合拆单、零变化、全分类一致）与 Flutter 1–17；`scripts/test-floor.txt` 只升不降，逐卡记录删除/新增账本。*(2026-12-19 修订草案 · §6 / [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)，待 M-GATE 批准：WP-06 删除旧导入器专属测试时允许一次性显式例外，同提交按「删减旧导入测试数 vs 新增标准导入测试数」的真实总用例数更新 `scripts/test-floor.txt` [基线 `1144`] 并逐项记账；严禁删活测试或空断言凑数，WP-07 起恢复只升不降。)*
4. l10n：新增 `memberDeletedLabel(name)`、`msgSelectCounterpartyMember`、`counterparty*`、`comboLoanNotAllowed`、`transferCounterpartyRequired`、迁移公告全套 key（含 `migrationV12CleanupComboSplit` 中文「组合记账组已拆分」）、`csvLegacyRemovedColumns/csvV3Unsupported/importSkippedMemberSplit/importDroppedTagsShops`；删除 `memberSplitTitle/splitShareTotal/msgSplitSumMismatch/msgSelectMemberShare/msgComboNoMemberSplit/tagPickerTitle/shopPickerTitle/budgetScopeMember/budgetScopeShop/budgetScopeTag/reportNoTag/reportEmptyMember/reportEmptyShop/settingsTagsShopsSubtitle/csvColShop`；不新增 `legacySplitAmountLocked/memberShareCorrupt/memberShareInvalid/defaultMemberDeleteBlocked/budgetLegacyScopeIgnored/splitRetirementNotice*`。

## 影响（迁移、兼容、测试）

- 旧版 App 无法打开 v12 库或新备份（owner 接受）；回滚依赖升级前 `rstar-before-v12-*` 安全备份（普通备份列表排除）或用户手工备份。
- 旧多人分摊的非借贷记录在迁移时物理删除，旧单默认成员全额/零占位/legacy-only 规范化后保留（公告列出清理）；旧借贷对方归一，多行/非法清空并公告；旧 BORROW/混合组合组拆单，公告列出第 10 类与明细。
- 旧标签、商家、旧预算隐藏范围、保存筛选/模板旧字段、旧自动映射在迁移中清理并计入公告；旧 CSV v1/v2 全空旧列按原口径可用、任一非空拒绝；v3 不支持；旧 ObjectBox/小星单默认全额保留、真实分摊跳过并报告。
- 借贷编辑开放；有 live 成员账本借贷必选对方；组合借贷禁止。
- 旧 `.db/.rstar/ledger` 备份先预检 + token 确认，确认后统一经 `migrate_candidate_with_expected` 同事务前缀+核心迁移；失败回滚原版本（含 v9/v10），无 safety 残留，不换库/不 bump epoch。
- Stage 3 从 v12 起步，按计划 §7 重写：不再兼容 v11/旧分摊/旧 CSV v1-v3/旧备份假设；`detail_members` 仅借贷对方引用无金额不参与换算；新 schema 变更从 12→13 起；编号 0080 保留给 Stage 3。

## 备选与否决理由

- **只隐藏不删表（ADR-0076 方案 B）**：长期兼容负担、旧字段/旧 SQL/旧导入分支继续污染；owner 拍板升版本清理，否决。
- **保留成员分摊金额或迁移成兼容列**：与“成员仅服务借贷对方”矛盾，且用户已接受清理旧多人分摊；否决。
- **仅对“用过多人分摊”的用户弹公告**：漏掉仅标签/商家/预算/筛选/模板/组合拆单受影响用户；owner Q1 拍板改为所有会被清理/删数据的用户均弹，零变化静默；否决旧口径。
- **`migrate_with_expected` 自开事务并负责目录/备份**：导致三路恢复与确认路径职责混乱、失败残留 safety 或提前迁移 v<11 候选；改为事务内入口 + 调用方事务外统一备份顺序 + `migrate_candidate_with_expected` 候选 helper；否决合并职责。
- **旧 CSV v1/v2 静默丢弃旧列 / 仍支持 v3**：会静默丢数据或维护无消费方格式；旧列非空整文件拒绝、v3 明确不支持并提示重新导出；否决。
- **旧备份直接原地 migrate / 无 token**：存在 TOCTOU 与半迁移无备份风险；改为 inspect 沙箱预览 + token 绑定 + 事务内比对 + 失败清理本次备份；否决直接迁移。
- **预览按快照/主库文件 sha 做 live 校验**：主库受 WAL/checkpoint/布局影响误报；live 只比逻辑状态摘要与 expected D；否决文件 sha live 比较。
