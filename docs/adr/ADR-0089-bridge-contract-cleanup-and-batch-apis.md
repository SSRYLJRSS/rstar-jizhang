# ADR-0089：Bridge 契约清理、错误前缀注册表与批量/回收站原子 API

- 状态：**已批准 / 生效（owner 2026-12-19 书面批准，M-GATE 通过；待 Batch 2 / WP-07 实现）**
- 日期：2026-12-19（基线 `origin/main` @ `18d3bca9790ad0553535ffa4ac34bf7e9ec45334`）
- 决策编号：`A05`、`A07`、`A08`、`A12`、`A13`、`A17`（错误码）、`B10`（C 级批量 API）
- 关联：[ADR-0081](ADR-0081-schema-v12-cleanup-member-loan-only.md)、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0086](ADR-0086-schema-v13-refund-parent-id.md)（v13 `refund_parent_id`）、[ADR-0087](ADR-0087-db-rescue-contract.md)（救援 API 与 `RESCUE_ERR:`）、[ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md)（删除旧导入 API 与 `XLSX_ERR:`）
- 范围：29 个零调用导出 API 删除、9 个规则/订阅 API 错误类型统一、完整机器错误码前缀注册表、`AccountSaveInput` 显式三态、DTO 字段增改（`SearchPageDto`/`DetailDto`/`DetailSaveInput`/`ComboSaveInput`/`AutoSettingsDto`/`BatchUpdateInput`）、回收站多 scope 严格 All-or-Nothing 批量 API。本 ADR 对应全周期最后一次 FRB 刷新点（Batch 2 / WP-07）。

## 背景

1. 基线 `app/lib/src/rust/api.dart` 实测导出 204 个顶层 `Future` 函数：扣除 WP-06 删除的 11 个旧导入 API（含 4 个 `.lch` API）后，仍残留 **29 个零调用 API**（`app/lib` 排除 `src/rust` 与 `app/test` 调用数均为 0），扩大公共契约与维护成本（`CT-22`）。
2. 9 个规则/订阅 API（`api.rs:14236-14348`）仍返回 `Result<T, String>`，与其他返回 `Result<T, BridgeError>` 的 API 割裂，前端容易误用 `e.toString()` 暴露原始前缀（`CT-10`、`CT-21`）。
3. `AccountSaveInput` 对 4 个可选字段（`card_num`、`icon`、`expire_date_ms`、`shared_limit_group`）在编辑时以「空串 / 0 = 保持原值」（`api.rs:5877-5888`），导致用户无法清空（`CT-13`、`A12`）。
4. `SearchPageDto.total_amount_cents` 为混算绝对值（`A05`）；`DetailDto` 缺 `book_id`（`A08`）与 `budget_exclude`（`A13`）；`DetailSaveInput`/`ComboSaveInput` 缺 `budget_exclude`（`CT-20`）；`AutoSettingsDto` 缺目标账本软删提示（`A07`）；`BatchUpdateInput` 无法按原时分批量改日期（`B10`）；回收站缺单事务多 scope 原子批量恢复/清空（`B10`、`A11`）。

## 决策

### 1. FRB 2.13.0 三态字段约定与 `AccountSaveInput`（A12）

**基线核对结论**：仓库锁定 `flutter_rust_bridge = 2.13.0`（`app/pubspec.yaml:19`、`crates/rstar-bridge/Cargo.toml:22`）。检视基线 `crates/rstar-bridge/src/*.rs` 全部公开 API 与生成物 `app/lib/src/rust/api.dart`，**不存在任何 `Option<Option<T>>` 公开字段用法**（全仓仅 `auto.rs:1856` 有内部 rusqlite 局部变量 `Option<Option<String>>`）；既有三态/可选字段（如 `ComboSaveInput` 的 `bx_state: Option<i64>`、`not_include: Option<bool>`、`paid: Option<bool>`、`due_date_ms: Option<i64>`，以及 `DetailSaveInput` 的 `counterparty_member_id: Option<i64>`、`address: Option<String>`、`img_json: Option<String>`）在 Dart 侧稳定生成为 `PlatformInt64?`、`bool?`、`String?`。

因此本 ADR **明确不采用未经验证的 `Option<Option<T>>`**，统一采用 **显式 `Option<T> + clear_*: bool`** 三态约定（仅针对 `api.rs:5877-5888` 当前无法清空的 4 个可选字段）：

| 字段 | 既有类型 | 拟改类型与清空标志 | 语义（编辑态；新建态忽略 `clear_*`） |
|---|---|---|---|
| `card_num` | `String` | `Option<String>` + `clear_card_num: bool` | `clear=true` 清空；`clear=false && Some(v)` 更新（若 `v.trim().is_empty()` 亦拒绝或走 `clear`，以校验规则为准）；`clear=false && None` 保持原值 |
| `icon` | `String` | `Option<String>` + `clear_icon: bool` | 同上 |
| `expire_date_ms` | `i64` | `Option<i64>` + `clear_expire_date_ms: bool` | `clear=true` 置 `None`；`clear=false && Some(v>0)` 更新；`clear=false && None` 保持原值 |
| `shared_limit_group` | `String` | `Option<String>` + `clear_shared_limit_group: bool` | 同上 |

**冲突校验**：任一字段同时满足 `clear_* == true && field.is_some()` 时返回 `StorageError::Invalid`（零写入）。

*(注：实施期在 WP-07 执行 FRB 2.13.0 codegen 后以生成物复核 4 组字段均稳定输出为 `String?`/`PlatformInt64?` 与 `bool`。)*

### 2. DTO 增改与业务契约（A05 / A07 / A08 / A13 / B10）

| DTO（基线行号） | 变更内容 | 约束与语义 | 决策 |
|---|---|---|---|
| `SearchPageDto` (`api.rs:9835-9844`) | 删除 `total_amount_cents`；新增 `expense_cents: i64`、`income_cents: i64`、`matched_net_cents: i64` | `expense_cents` / `income_cents` 严格复用 `Detail::regular_stat_delta()`；`matched_net_cents` 为命中行扣退款净额且**不排除 `bx_state <> 0` / `not_include`**，专供 `reimburse_page.dart` 的 `bx_state = 2` 已报销合计，防止归零 | `A05` |
| `DetailDto` (`api.rs:257-342`) | 新增 `book_id: i64`、`budget_exclude: bool` | `save_detail_full_on` 编辑分支校验 `input.book_id == old.book_id`（`A08`）；UI 跨账本编辑禁调 `switchBook` | `A08`, `A13` |
| `DetailSaveInput` (`api.rs:2777`)、`ComboSaveInput` (`api.rs:3222-3268`) | 两者均新增 `budget_exclude: Option<bool>` | `None`：编辑保持原值、新建默认 `false`；`Some(v)`：显式写入。贯穿单笔/组合/拆分/合并/复制/模板/标准导入全写路径，杜绝误清存量 | `A13` |
| `AutoSettingsDto` (`api.rs:9952`) | 新增 `target_book_deleted: bool`、`target_book_name: String` | 目标账本软删时 `store_once_with_options` 保留草稿并标示失效；`confirm_draft_on` 返回 `FX_ERR:book_deleted:` | `A07` |
| `BatchUpdateInput` (`api.rs:4880-4895`) | 新增 `times_ms: Option<Vec<i64>>` | 等长于 `ids`，单事务按每笔保留原时分后的 UTC 毫秒更新日期；受 `ensure_book_writable` 保护并重算余额 | `B10` |

**伴随语义（WP-07 同批落地，无新增 DTO 字段）**：
- `A09`：`save_detail_full_on` 拒编辑组合行；`save_detail_combo_on` 拒普通单笔转组合（单笔↔组合双向禁止）。
- `B09`：`save_detail_full_on` 与 `save_detail_combo_on` 对 `detail_type == TRANSFER` 的新保存/编辑恒置 `preferential_cents = 0`（历史存量行不动）。
- `A11`：基于 v13 `refund_parent_id`，组合任一分片恢复整组原子恢复；退款子单恢复校验父单未删并联动恢复关联差额行（禁单独恢复差额行），重算父单 `refund_amount_cents` 与账户余额。

### 3. 9 个规则/订阅 API 错误类型统一（A13 / CT-21）

将 `crates/rstar-bridge/src/api.rs:14236-14348` 以下 9 个函数的返回错误类型由 `Result<T, String>` 统一改为 `Result<T, BridgeError>`（附带稳定 `RULE_ERR:` 前缀），同步更新 Dart `auto_rules_gateway.dart`、`auto_subscription_gateway.dart` 与单测：

1. `invalidate_rule_caches() -> Result<RuleCatalogDto, BridgeError>` (`:14236`)
2. `reload_subscriptions() -> Result<SubscriptionsReloadDto, BridgeError>` (`:14246`)
3. `rule_subscriptions() -> Result<Vec<RuleSubscriptionDto>, BridgeError>` (`:14262`)
4. `import_rule_subscription(...) -> Result<RuleSubscriptionDto, BridgeError>` (`:14268`)
5. `update_rule_subscription(pack_bytes: Vec<u8>) -> Result<RuleSubscriptionDto, BridgeError>` (`:14298`)
6. `rename_rule_subscription(id: String, display_name: String) -> Result<RuleSubscriptionDto, BridgeError>` (`:14312`)
7. `set_rule_subscription_enabled(id: String, enabled: bool) -> Result<RuleSubscriptionDto, BridgeError>` (`:14326`)
8. `delete_rule_subscription(id: String) -> Result<(), BridgeError>` (`:14340`)
9. `delete_rule_subscription_file(file_key: String) -> Result<(), BridgeError>` (`:14348`)

### 4. 完整机器错误码前缀注册表

基线 `crates/rstar-bridge/src/*.rs`、`crates/rstar-storage/src/*.rs` 与 `app/lib/src/format.dart` 实测既有 5 个前缀；本 ADR 冻结全部注册前缀表（93-P2-4 追加登记 `EXPORT_ERR:` 一行；ADR-0107 追加登记 `LEDGER_PKG_ERR:` 一行；Dart 统一通过 `errorText(e)` / `userError(e, s)` 按稳定码映射，**禁用 `BridgeError.toString()`**）：

| 前缀 | 状态 | 典型子码 / 语义 | 关联 ADR |
|---|---|---|---|
| `FX_ERR:` | 既有（新增子码） | 既有 `rate_missing`/`legacy_audit_pending`/`currency_invalid` 等；**新增 `book_deleted:`**（`ensure_book_writable` 拒软删账本） | ADR-0077、本 ADR |
| `MIGRATION_ERR:` | 既有 | `pending:`/`confirmation_required:`/`preview_changed:`/`not_pending:`/`future_version:`/`invalid_target:` | ADR-0081、ADR-0086 |
| `TRANSFER_ERR:` | 既有 | 跨账本转移错误（含 `unsupported_member:`、`counterparty_required:`） | ADR-0075、ADR-0081 |
| `MEMBER_ERR:` | 既有 | 借贷对方与禁止组合借贷错误 | ADR-0081 |
| `CSV_ERR:` | 既有（扩展） | 既有旧列错误；WP-06 增 `invalid_header:`、`rate_underflow:` 等标准表错误 | ADR-0081、ADR-0088 |
| `XLSX_ERR:` | **新增** | 标准 XLSX 导入错误（`invalid_header:`、zip-bomb / 行数超限 / DTD 拒绝等） | ADR-0088 |
| `RESCUE_ERR:` | **新增** | `corrupt_candidate:` / `rollback_incomplete:` / `rules_rescue_blocked:` 等救援阻断与失败码 | ADR-0087 |
| `RULE_ERR:` | **新增** | 9 个规则/订阅 API 统一错误前缀 | ADR-0084、本 ADR |
| `EXPORT_ERR:` | **新增**（93-P2-4） | 导出前预检 blocking 稳定码（`EXPORT_ERR:<code>`，多个按稳定顺序以 `; ` 拼接）：`export_ref_deleted`/`export_currency_unusable`/`export_currency_snapshot_missing`/`export_group_missing`/`export_loan_role_unresolved`/`export_refund_inconsistent`/`export_refund_combo_overlap`/`export_photo_package_v2_required` 等；零文件、`reimportable=false`；Dart `format.dart` 分派与中英 l10n 映射 | ADR-0095 §7 |
| `LEDGER_PKG_ERR:` | **新增**（ADR-0107） | 统一标准账单包 `ledger-package-v1` 稳定码（`LEDGER_PKG_ERR:<code>`，共 58 码：容器/清单、图片/照片代、计划/TOCTOU、补图/会话/IO）；统一包 `photos.csv` 使用 `invalid_photos_header`/`invalid_photos_row`，旧 `photo-package` 分支保留 `PHOTO_PKG_ERR:` | ADR-0107、ADR-0092 |

### 5. 删除的 29 个非导入零调用导出 API（A13 / CT-22）

基线 `app/lib/src/rust/api.dart` 导出 204 个顶层 `Future` 函数；扣除 WP-06 删除的 11 个旧导入 API（含 4 个 `.lch` API）后，WP-07 一次性删除以下 **29 个零调用导出**（内部被复用的 `*_on` 降为私有；`auto_panel_json` 仅删 FRB 导出，JNI 内部 `auto::panel_json` 保留）：

| # | Dart 导出名 (`api.dart` 基线行号) | 现役替代 | # | Dart 导出名 (`api.dart` 基线行号) | 现役替代 |
|---:|---|---|---:|---|---|
| 1 | `homeSummary` (`:38`) | `homeSummaryWindow` | 16 | `listBudgets` (`:794`) | `listBudgetsWindow` |
| 2 | `listRecent` (`:73`) | `dayGroupsWindow` | 17 | `insertBudget` (`:821`) | `saveBudget` |
| 3 | `updateDetail` (`:109`) | `saveDetailFull` | 18 | `insertCycle` (`:878`) | `saveCycleV2` |
| 4 | `softDeleteDetail` (`:141`) | `softDeleteDetails` | 19 | `updateCycle` (`:904`) | `saveCycleV2` |
| 5 | `dayGroups` (`:202`) | `dayGroupsWindow` | 20 | `softDeleteCycle` (`:961`) | `deleteCycleV2` |
| 6 | `createExpense` (`:241`) | `saveDetailFull` | 21 | `runDueCycles` (`:1003`) | `runCyclesWithSchedule` |
| 7 | `createIncome` (`:355`) | `saveDetailFull` | 22 | `listWaitReimburse` (`:1020`) | `searchDetailsPage` |
| 8 | `createTransfer` (`:379`) | `saveDetailFull` | 23 | `searchDetails` (`:1130`) | `searchDetailsPage` |
| 9 | `createLoan` (`:401`) | `saveDetailFull` | 24 | `autoPanelJson` (`:1249`) | JNI 内部保留 |
| 10 | `insertAccount` (`:434`) | `saveAccountFull` | 25 | `reconcileAccount` (`:1605`) | `reconcileAccountV2` |
| 11 | `updateAccount` (`:452`) | `saveAccountFull` | 26 | `billingMonthWindow` (`:754`) | Dart `CalendarWindows` |
| 12 | `moveGroup` (`:539`) | `reorderGroups` | 27 | `yearWindow` (`:746`) | Dart 本地日历 |
| 13 | `moveCategory` (`:544`) | `reorderCategories` | 28 | `parseYuanCents` (`:766`) | Dart `amount.dart` |
| 14 | `setCurrencyRate` (`:631`) | `saveCurrency`/`fxStoreQuotes` | 29 | `fxLookupRate` (`:700`) | `fxListRates` |
| 15 | `convertCurrencyAmount` (`:651`) | 零调用旧工具 | | | |

### 6. 回收站多 Scope 严格 All-or-Nothing 批量 API（B10 / A11）

对齐基线 `api.rs:7379-7394` 的 **8 个内部 tab 常量（`RECYCLE_TAB_* : i64`，取值 `0..=7`）**，UI 合并展示为 **6 个页签**：

| UI 页签 | 对应内部 tab (`RECYCLE_TAB_*`) | `scope = 1` 合法集合 |
|---|---|---|
| 明细 | `0` (`RECYCLE_TAB_DETAIL`) | `[0]` |
| 账户 | `1` (`RECYCLE_TAB_ACCOUNT`) | `[1]` |
| 分类 | `2` (`GROUP`) + `3` (`CATEGORY`) | `[2, 3]`（及单值 `[2]`/`[3]`） |
| 账本 | `4` (`RECYCLE_TAB_BOOK`) | `[4]` |
| 预算 | `5` (`BUDGET_GROUP`) + `6` (`BUDGET`) | `[5, 6]`（及单值 `[5]`/`[6]`） |
| 周期 | `7` (`RECYCLE_TAB_CYCLE`) | `[7]` |

新增 API 与 DTO：

```rust
pub struct RecycleTargetRef {
    pub tab: i64,
    pub id: i64,
}
pub struct BatchRecycleInput {
    pub book_id: i64,
    pub scope: i32, // 0 = targets, 1 = internal_tabs, 2 = whole_bin
    pub targets: Vec<RecycleTargetRef>,
    pub internal_tabs: Vec<i64>,
}
pub struct BatchRecycleReportDto {
    pub requested: i64,
    pub affected: i64,
    pub extra_combo_members: i64,
}
pub fn restore_recycle_batch(input: BatchRecycleInput) -> Result<BatchRecycleReportDto, BridgeError>;
pub fn purge_recycle_batch(input: BatchRecycleInput) -> Result<BatchRecycleReportDto, BridgeError>;
```

严格契约：

1. **严格 All-or-Nothing（无 `skipped` 字段）**：任一目标不存在、未删除、跨账本、违反组合/拆分/合并/退款父单未删约束或写门拒绝时，**整批事务回滚、零变更落库**并返回明确 `BridgeError`，绝不静默跳过。
2. **`scope` 与 `RECYCLE_TAB_BOOK` 豁免规则**：
   - `scope = 0`（单选 `targets`）：非账本 tab 校验归属 `input.book_id` + `ensure_book_writable`；`RECYCLE_TAB_BOOK (4)` 按已删账本自身 ID 处理并豁免 `book.deleted` 写门；
   - `scope = 1`（整页签）：服务端只接受上表合法常量集合白名单；空列表、重复值或非法 tab 值整批拒绝；
   - `scope = 2`（全回收站）：`input.book_id` 仅作用于 7 个非账本 tab（走 `ensure_book_writable`）；`RECYCLE_TAB_BOOK (4)` 保持全局已删账本语义并豁免 `book.deleted`，按安全依赖序执行：
     - 清空序：明细(`0`) → 预算(`6`) → 预算组(`5`) → 周期(`7`) → 账户(`1`) → 二级分类(`3`) → 一级分类(`2`) → 账本(`4`)；
     - 恢复序：完全相反。
3. **单一外层事务、零嵌套事务错误**：
   - 为 `restore_recycle_on` / `purge_recycle_on` 的 `RECYCLE_TAB_DETAIL` 分支（`api.rs:7591-7698`）拆出 `restore_recycle_detail_in_tx(&Transaction, ...)` / `purge_recycle_detail_in_tx(&Transaction, ...)`；
   - **照片墓碑边车例外（SQLite 事务外 sidecar）**：`purge_recycle_on` / `purge_recycle_batch_on` 在事务内复用同一连接调用 `collect_photo_removal_ops(&tx, ...)` 查询引用计数并收集待写删除 op（不在事务内写边车），待外层 `tx.commit()` 成功后一次性调用 `append_delete_ops` 写入 JSONL 边车；事务回滚时零墓碑写入；若提交后边车追加失败，仅记 `log::error!`，不得把已提交的 DB 批次误报为失败；
   - `RECYCLE_TAB_BOOK` 批量彻底删除直接复用既有 `repo::book::purge_in_tx(&tx, id)`，并将 `remove_unreferenced_book_photos` 延迟到外层 `tx.commit()` 之后执行；
   - 配合 `CycleRepo` / `BudgetRepo` / `AccountRepo` / `CategoryRepo` 的 `is_autocommit()` 守卫，确保 `scope = 0/1/2` 全部运行在单一外层事务内。

## 影响（迁移、兼容、测试）

- **全周期最后一次 FRB 刷新**：WP-07 集中交付全部 DTO/API 变更并执行 FRB 2.13.0 codegen + 双 ABI `.so` 刷新 + `scripts/native-artifacts.lock` 更新 + Debug APK 编译冒烟。
- **不改 schema**：所有变更仅涉 Bridge 层、仓储事务接口与 Dart 调用方。
- **验收测试（全合成数据）**：29 零调用 API 移除后编译零引用；9 规则 API 返回 `BridgeError` + `RULE_ERR:` 及 Dart gateway 单测；`AccountSaveInput` 4 组三态清空/保留/冲突拒绝；`SearchPageDto` `bx_state = 2` `matched_net_cents` 非零；`DetailSaveInput`/`ComboSaveInput` `budget_exclude: None` 保原值；`BatchUpdateInput.times_ms` 保留原时分；回收站 `scope = 0/1/2` 零嵌套事务、非法 `internal_tabs` 拒绝、`scope = 2` 含已删账本依赖序清空与中途失败全 8 tab 回滚；全部 8 个机器错误前缀覆盖 `userError` 测试。

## 备选与否决理由

- **使用 `Option<Option<T>>` 表示三态**：仓库无任何公开 API 先例且未经本仓库 FRB 2.13.0 codegen 验证；显式 `Option<T> + clear_*: bool` 语义清晰且与现有生成物一致。
- **给 `BatchRecycleReportDto` 增加 `skipped` 并部分成功**：会造成回收站操作半完成、用户难以判断哪些被阻断；改为严格 All-or-Nothing。
- **保留 29 个零调用 API**：继续拖累 FRB 生成物体积、审查面与 `ensure_book_writable` 写门覆盖维护。

## 风险与基线核对说明

- **基线核对已证实**：29 个零调用导出名与 `api.dart` 行号、9 个规则 API（`api.rs:14236-14348`）、`RECYCLE_TAB_*`（`api.rs:7379-7394`）、`AccountSaveInput`（`api.rs:5750-5796,5877-5888`）、`SearchPageDto`（`api.rs:9835-9844`）、`BatchUpdateInput`（`api.rs:4880-4895`）、`ComboSaveInput`（`api.rs:3222-3268`）、5 个既有 `*_ERR:` 前缀与 `format.dart` 映射均已在基线 `18d3bca` 核实。
- **待实现期确认项**：`DetailSaveInput` 中 `budget_exclude` 与 `DetailDto` 新增 `book_id` / `budget_exclude` 的 Dart 端最小编译适配范围在 WP-07 执行 FRB codegen 时一并核对；`account` 表单 4 字段清空交互在 WP-11a 落地。
- **审批门（M-GATE）**：已通过（owner 2026-12-19 明确批准），已解锁 Batch 2 / WP-07 实现。
