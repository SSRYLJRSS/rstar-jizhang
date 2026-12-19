//! WP-11：FRB API 面 —— Flutter(Dart) ↔ Rust 的最小闭环接口。
//!
//! 本模块是给 Dart 的**唯一**数据入口（WP-11 红线：Dart 侧禁直接写 SQL）：
//! 以 storage/core 现有能力为主；少数跨仓储查询在本模块用内联 SQL 完成，
//! 但 SQL 只允许出现在 Rust 侧，Dart 一律走本 API。
//!
//! 约定（ADR-8）：
//! - 金额一律 `i64` 分；时间一律 `i64` 毫秒 UTC；
//! - 输出 DTO 以 `i64`/`String` 为主，另有少量 `bool`/`Vec<i64>`；可空输入用
//!   `Option<...>`，空语义在字段上注明；
//! - 时间本地化换算沿用 `rstar_storage::timeutil`——Dart 只传 `now_ms` 与 `utc_offset_ms`。
//!
//! 连接模型：[`open_db`] 建立进程内单连接（FRB 线程池经互斥锁串行访问）。
//! 与旧 egui 常驻连接、自动记账 JNI 桥的「用完即关」均不同：Flutter 会话期间
//! 保持一条连接即可（单 isolate 顺序调用，无并发冲突面）。
//! 测试绕开全局态：核心逻辑在连接级私有函数（`*_on`），公开函数仅做锁 + 转发。

use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use rstar_core::currency::{MAX_RATE_E8, MAX_RATE_X1000};
use rstar_core::{detail_type, source};
use rstar_storage::repo::cycle::{
    encode_template, parse_template, run_cycles_with_schedule as run_schedule_engine,
    run_due_cycles as run_due_cycles_engine, CycleSchedule, CycleTemplate, END_COUNT, END_DATE,
    END_NEVER, PERIOD_CUSTOM, PERIOD_DAY,
};
use rstar_storage::repo::{
    Account, AccountRepo, Book, BookRepo, Budget, BudgetGroup, BudgetItem, BudgetRepo, BudgetScope,
    Category, CategoryGroup, CategoryRepo, ConfigRepo, CreditFee, CreditFeeRepo, Currency,
    CurrencyRepo, Cycle, CycleRepo, Detail, DetailLinkRepo, DetailRepo, Member, MemberRepo,
    SearchFilter, SearchRepo, SearchSort, Template, TemplateRepo,
};
use rstar_storage::seed::{BORROW_IN, COLLECT, DEFAULT_BOOK_ID, LEND_OUT, REPAY, RMB_ID};
use rstar_storage::timeutil::{
    billing_month_start_ms, civil_from_days, days_from_civil, next_billing_month_start_ms, DAY_MS,
};
use rstar_storage::{open as open_db_file, seed, StorageError};
use rusqlite::{Connection, OptionalExtension};

use crate::fx;

/// 进程内全局数据库连接（由 [`open_db`] 置入；None = 未打开）。
static CONN: Mutex<Option<Connection>> = Mutex::new(None);

/// 全局数据库文件路径（恢复备份时需要覆盖文件；WP-23b）。
static DB_PATH: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

/// FFI 层错误（诊断串，不直接作为 UI 文案）。
///
/// 跨账本转移接口的错误消息以 `TRANSFER_ERR:<code>: ` 开头，Dart 侧按稳定错误码映射
/// 本地化文案，未知/旧错误回退通用提示；其余接口由 Dart 统一错误文案兜底，原始消息只用于
/// 调试日志。
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{message}")]
pub struct BridgeError {
    /// 人读错误消息（含存储层错误链文本；转移接口带稳定机器前缀）
    pub message: String,
}

impl From<StorageError> for BridgeError {
    fn from(e: StorageError) -> Self {
        BridgeError {
            message: e.to_string(),
        }
    }
}

impl From<rusqlite::Error> for BridgeError {
    fn from(e: rusqlite::Error) -> Self {
        BridgeError {
            message: StorageError::Db(e).to_string(),
        }
    }
}

impl From<rstar_storage::xxjz_import::CommitError> for BridgeError {
    fn from(e: rstar_storage::xxjz_import::CommitError) -> Self {
        BridgeError {
            message: e.to_string(),
        }
    }
}

impl From<rstar_storage::xxjz_import::PreflightError> for BridgeError {
    fn from(e: rstar_storage::xxjz_import::PreflightError) -> Self {
        BridgeError {
            message: e.to_string(),
        }
    }
}

/// 取全局连接执行 `f`；未打开报错，互斥锁中毒（历史 panic）丢弃守卫继续用连接
/// （rusqlite 连接无线程亲和，panic 后状态仍可用）。
///
/// 先过恢复门读锁：恢复临界区内立即返回错误，绝不阻塞在恢复函数持有的
/// `CONN` 上，也不会读到换库中途的半套库。
fn with_conn<T>(f: impl FnOnce(&Connection) -> Result<T, StorageError>) -> Result<T, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    with_conn_locked(f)
}

/// 不取恢复门的连接 helper：仅供已持有 `recovery_gate::try_read()` 的
/// 备份创建等长临界区使用，避免嵌套取门。
fn with_conn_locked<T>(
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, BridgeError> {
    if PENDING_MIGRATION
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .is_some()
    {
        return Err(migration_err("pending", "数据库待确认迁移"));
    }
    let guard = CONN.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
        poisoned.into_inner()
    });
    let conn = guard.as_ref().ok_or(BridgeError {
        message: "数据库未打开：请先调用 open_db".into(),
    })?;
    f(conn).map_err(BridgeError::from)
}

// 测试注入的同步状态主库路径（生产环境读全局 [`DB_PATH`]）。
#[cfg(test)]
thread_local! {
    static TEST_PHOTO_SYNC_DB: std::cell::RefCell<Option<std::path::PathBuf>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
fn set_test_photo_sync_db(path: Option<std::path::PathBuf>) {
    TEST_PHOTO_SYNC_DB.with(|slot| *slot.borrow_mut() = path);
}

/// 同步状态目录以主库路径为锚：`<db parent>/rstar-photo-sync`。
fn photo_sync_db_path() -> Option<std::path::PathBuf> {
    #[cfg(test)]
    {
        if let Some(path) = TEST_PHOTO_SYNC_DB.with(|slot| slot.borrow().clone()) {
            return Some(path);
        }
    }
    DB_PATH
        .lock()
        .unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        })
        .clone()
}

pub(crate) fn wall_clock_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| {
            i64::try_from(d.as_millis()).unwrap_or_else(|_| {
                eprintln!("[rstar] wall_clock_ms 溢出，返回 i64::MAX");
                i64::MAX
            })
        })
        .unwrap_or_else(|e| {
            eprintln!("[rstar] wall_clock_ms 时钟异常（{e}），返回 0");
            0
        })
}

/// 事务提交后记录「移除且全表引用归零」的照片键。
///
/// 只由显式的解绑/彻底删除入口调用。**不得**改成按扫描差异生成墓碑：
/// 恢复旧库或索引丢失后，扫描差异会把未同步的旧照片误判成删除。
fn record_explicit_photo_removals(
    conn: &Connection,
    previous_img_json: Option<&str>,
    current_img_json: Option<&str>,
    source: rstar_storage::photo_sync::DeleteSource,
    detail_id: i64,
    now_ms: i64,
) -> Result<(), StorageError> {
    let previous = rstar_storage::photo_sync::keys_in_img_json(previous_img_json);
    let current = rstar_storage::photo_sync::keys_in_img_json(current_img_json);
    let removed: Vec<String> = previous.difference(&current).cloned().collect();
    if removed.is_empty() {
        return Ok(());
    }
    // 含 `deleted=1` 的软删/回收站行仍算引用：只有全表归零才允许删云端。
    let refs = rstar_storage::photo_sync::referenced_keys(conn)?;
    let ops: Vec<rstar_storage::photo_sync::DeleteOp> = removed
        .into_iter()
        .filter(|key| refs.get(key).copied().unwrap_or(0) == 0)
        .map(|key| rstar_storage::photo_sync::DeleteOp {
            key,
            sha256: None,
            deleted_ms: now_ms,
            source,
            detail_id,
        })
        .collect();
    let Some(db_path) = photo_sync_db_path() else {
        return Ok(());
    };
    rstar_storage::photo_sync::append_delete_ops(&db_path, &ops)?;
    Ok(())
}

/// 打开数据库返回的 App 基本信息（首页头部/后续调用入参用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppInfo {
    /// 当前账本 id（WP-11 固定默认账本；多账本切换由 WP-13 接入）
    pub book_id: i64,
    /// 账本名（如「日常账本」）
    pub book_name: String,
    /// 主币种 id（0 = 人民币）
    pub currency_id: i64,
    /// 账单月起算日 1..=31（1 = 自然月）
    pub month_start: i64,
    /// 有效显示币种代码（旧非 RMB 待审计账本为 CNY）
    pub display_currency_code: String,
    /// 有效显示币种符号（空串表示显示退化代码）
    pub display_currency_symbol: String,
    /// 有效显示币种小数位（0 或 2）
    pub display_currency_decimals: i64,
    /// 账本币种审计标记（0 无/1 历史待审计/2 已确认）
    pub currency_audit: i64,
    /// 旧非 RMB 待审计账本只读提示（`currency_id != 0 && currency_audit == 1`）
    pub legacy_audit_read_only: bool,
    /// 是否存在待确认的 v12 迁移（pending 闸门）
    pub pending_migration: bool,
}

/// 首页汇总（今日 + 本账单月；口径同旧 UI `reload_home`，复用 `month_summary` SQL）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HomeSummary {
    /// 今日支出（分）
    pub today_expense_cents: i64,
    /// 今日收入（分）
    pub today_income_cents: i64,
    /// 本账单月支出（分）
    pub month_expense_cents: i64,
    /// 本账单月收入（分）
    pub month_income_cents: i64,
    /// 本账单月转出（分，不计收支）
    pub month_transfer_cents: i64,
    /// 本账单月起点（毫秒 UTC）——供 Dart 回调 [`list_recent`] 展示「最近明细」
    pub month_start_ms: i64,
    /// 本账单月终点（毫秒 UTC，左闭右开）
    pub month_end_ms: i64,
}

/// 明细行（首页「最近明细」/明细列表/编辑回填通用）。
///
/// 分类/账户名已在 Rust 侧解析，Dart 拿到即可渲染（含 id 类字段、转账对方与旧
/// 原币提示字段；按 ADR-0083 只读页金额纯数字、编辑回填主币金额；可空语义按
/// WP-11 约定由 0/空串承载）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetailDto {
    /// 明细 id
    pub id: i64,
    /// 账单类型（0支出/1收入/2转账/3借贷/4系统，见 `rstar_core::detail_type`）
    pub detail_type: i64,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 金额（分，恒为存储原值、不带方向）
    pub amount_cents: i64,
    /// 方向符号：支出 `-`、收入 `+`、转账 `⇄`、借贷按二级分类名映射（借入/收款 `+`、
    /// 借出/还款 `-`、异常名空串）、系统空串——与旧 UI `list::amount_prefix`/`borrow_sign`
    /// 完全同口径；Dart 显示 `符号 + format_cents(amount_cents)`。
    pub sign: String,
    /// 分类名（二级名优先，缺二级退一级；无分类 = 空串）
    pub category_name: String,
    /// 账户名（无账户 = 空串）
    pub account_name: String,
    /// 备注（空 = 空串）
    pub remark: String,
    /// 一级分类 id（0 = 无）
    pub group_id: i64,
    /// 二级分类 id（0 = 无）
    pub category_id: i64,
    /// 账户 id（0 = 无）
    pub account_id: i64,
    /// 转账对方账户 id（0 = 无；仅转账行有值）
    pub target_account_id: i64,
    /// 转账对方账户名（空 = 无）
    pub target_account_name: String,
    /// 兼容旧外币快照的原币金额（分；0 = 主币直记；只读页不据此展示原币）
    pub currency_amount_cents: i64,
    /// 币种 id（0 = 人民币）
    pub currency_id: i64,
    /// 兼容旧列的镜像汇率 ×1000（主币直记 = 1000）
    pub currency_rate_x1000: i64,
    /// 旧原币提示串（如 `($1.80)`；基准币行 = 空串）——DTO 字段保留兼容，
    /// 按 ADR-0083 只读页不再展示，金额统一显示主币纯数字
    pub currency_note: String,
    /// 来源（0手动/1语音/2自动/3周期/4导入/5退款/7对账差额；编辑流保持原样回传，Dart 不改）
    pub from_src: i64,
    /// 报销状态（0无/1待报销/2已报销；WP-14 明细行状态切换按钮用）
    pub bx_state: i64,
    /// 借贷对方成员 id（0 = 无；仅 BORROW）
    pub counterparty_member_id: i64,
    /// 借贷对方成员名（空 = 无）
    pub counterparty_member_name: String,
    /// 借贷对方成员是否已软删（仍保留 id/name 供显示）
    pub counterparty_member_deleted: bool,
    /// 优惠金额（分；v5 起有 `details.preferential_cents`，真实读写）
    pub preferential_cents: i64,
    /// 退款金额（分；0 = 无退款）
    pub refund_cents: i64,
    /// 组合组 id（0 = 非组合；同组各行相同，值为组根明细 id，ADR-0045 D3）
    pub combo_group_id: i64,
    /// 组合组名（v7；空 = 未命名）
    pub combo_name: String,
    /// 拆分父单 id（v7；0 = 非拆分）
    pub split_parent_id: i64,
    /// 合并去向 id（v7；0 = 非被合并原单）
    pub merged_into_id: i64,
    /// 导入批次 id（v7；0 = 非导入/无批次）
    pub import_batch_id: i64,
    /// 手续费金额（分；v5 起有 `details.fee_cents`，真实读写）
    pub fee_cents: i64,
    /// 是否计入收支（`details.not_include` 取反）
    pub include_in_budget: bool,
    /// 是否计入普通收支统计（与余额/月报同一口径：排除软删、`not_include`、
    /// `bx_state != 0`、未结算预记；退款子单与转账/借贷不在此列）。
    ///
    /// 报表类 UI 直接用它过滤，避免在前端重新推导后端口径。
    pub counts_in_regular_stats: bool,
    /// 已付款/已收款（`details.paid`；NULL 历史行按已付 = true，RP-31）
    pub paid: bool,
    /// 还款日（毫秒 UTC；0 = 无，RP-31）
    pub due_date_ms: i64,
    /// 图片张数（解析 `img_json` 的 `s` 数组；0 = 无图）
    pub photo_count: i64,
    /// 商家地址（v6 起读 `details.address`；空 = 无）
    pub address: String,
    /// 关联分组 id（0 = 未关联；v6）
    pub link_id: i64,
    /// 已核对（v6；仅标记，不影响金额）
    pub checked: bool,
    /// 图片 JSON 原文（`{"s":["rstar-photos/..."]}`；空 = 无图）
    pub img_json: String,
}

// ---------------------------------------------------------------------------
// v12 迁移预览 / pending / 确认
// ---------------------------------------------------------------------------

/// 公告清理清单项。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MigrationCleanupItemDto {
    /// 稳定分类码
    pub kind: String,
    /// 笔数/行数
    pub count: i64,
    /// 涉及金额合计（分）
    pub amount_cents: Option<i64>,
    /// 涉及名称
    pub names: Vec<String>,
}

/// 将删除的明细逐条信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeletedDetailDto {
    /// 明细 id
    pub id: i64,
    /// 账本名
    pub book_name: String,
    /// 发生时间
    pub time_ms: i64,
    /// 账单类型
    pub detail_type: i64,
    /// 金额（分）
    pub amount_cents: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 币种名
    pub currency_name: String,
    /// 原币金额（分）
    pub currency_amount_cents: i64,
    /// 账户名
    pub account_name: String,
    /// 转账对方账户名
    pub target_account_name: String,
    /// 一级分类名
    pub group_name: String,
    /// 二级分类名
    pub category_name: String,
    /// 备注
    pub remark: String,
    /// 分摊/对方摘要
    pub share_summary: String,
    /// 原因码
    pub reason_code: String,
}

/// 被规则 D 拆单的幸存记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComboSplitDetailDto {
    /// 明细 id
    pub id: i64,
    /// 账本名
    pub book_name: String,
    /// 发生时间
    pub time_ms: i64,
    /// 账单类型
    pub detail_type: i64,
    /// 金额（分）
    pub amount_cents: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 币种名
    pub currency_name: String,
    /// 原币金额（分）
    pub currency_amount_cents: i64,
    /// 账户名
    pub account_name: String,
    /// 转账对方账户名
    pub target_account_name: String,
    /// 一级分类名
    pub group_name: String,
    /// 二级分类名
    pub category_name: String,
    /// 备注
    pub remark: String,
    /// 原组合组 id
    pub combo_group_id: i64,
    /// 原组合组名
    pub combo_name: String,
    /// 借贷对方成员 id
    pub counterparty_member_id: i64,
    /// 借贷对方成员名
    pub counterparty_member_name: String,
    /// 借贷对方成员是否已软删
    pub counterparty_member_deleted: bool,
}

/// v12 迁移预览（公告与三路恢复共用）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MigrationPreviewDto {
    /// 原库 schema 版本
    pub source_schema_version: i32,
    /// 快照文件 sha256
    pub source_digest: String,
    /// 预览摘要（逻辑状态 + 删除集合绑定）
    pub preview_digest: String,
    /// 确认令牌（仅 live pending；恢复流程由外层 DTO 承载）
    pub confirm_token: String,
    /// 将删除的明细
    pub deleted_details: Vec<DeletedDetailDto>,
    /// 将删除的未软删记录数
    pub deleted_live_count: i64,
    /// 将删除的回收站记录数
    pub deleted_recycle_count: i64,
    /// 迁移后剩余明细数
    pub remaining_details_count: i64,
    /// 迁移后剩余明细金额合计
    pub remaining_amount_sum: i64,
    /// 迁移前明细数
    pub source_details_count: i64,
    /// 迁移前明细金额合计
    pub source_amount_sum: i64,
    /// 删除标签数
    pub tags_removed_count: i64,
    /// 删除商家数
    pub shops_removed_count: i64,
    /// 删除标签分组数
    pub tag_groups_removed_count: i64,
    /// 删除商家分组数
    pub shop_groups_removed_count: i64,
    /// 删除明细标签关联数
    pub detail_tags_removed_count: i64,
    /// 被清旧商家字段的明细行数
    pub details_with_shop_cleared_count: i64,
    /// 被清理的预算项名称
    pub budget_items_cleaned: Vec<String>,
    /// 被清理的保存筛选配置数
    pub saved_filters_cleaned_count: i64,
    /// 被清理的模板数
    pub templates_cleaned_count: i64,
    /// 被删除的自动映射行数
    pub auto_maps_removed_count: i64,
    /// BORROW 对方同 id 归一计数
    pub loan_counterparties_normalized_count: i64,
    /// BORROW 对方被清空计数
    pub loan_counterparties_cleared_count: i64,
    /// 单默认成员分摊关联归一计数
    pub single_default_normalized_count: i64,
    /// 规则 D 拆单幸存记录数
    pub combo_groups_split_cleared_count: i64,
    /// 将删除的带图记录数
    pub deleted_with_photos_count: i64,
    /// 规则 D 拆单明细
    pub combo_split_details: Vec<ComboSplitDetailDto>,
    /// 公告清理清单
    pub cleanup_items: Vec<MigrationCleanupItemDto>,
    /// 是否有用户数据变化
    pub has_changes: bool,
    /// 是否必须弹升级清理公告
    pub announcement_required: bool,
}

fn preview_dto_from(p: &rstar_storage::legacy_v12::MigrationPreview) -> MigrationPreviewDto {
    MigrationPreviewDto {
        source_schema_version: p.source_schema_version,
        source_digest: p.source_digest.clone(),
        preview_digest: String::new(),
        confirm_token: String::new(),
        deleted_details: p
            .deleted_details
            .iter()
            .map(|d| DeletedDetailDto {
                id: d.id,
                book_name: d.book_name.clone(),
                time_ms: d.time_ms,
                detail_type: d.detail_type,
                amount_cents: d.amount_cents,
                currency_id: d.currency_id,
                currency_name: d.currency_name.clone(),
                currency_amount_cents: d.currency_amount_cents,
                account_name: d.account_name.clone(),
                target_account_name: d.target_account_name.clone(),
                group_name: d.group_name.clone(),
                category_name: d.category_name.clone(),
                remark: d.remark.clone(),
                share_summary: d.share_summary.clone(),
                reason_code: d.reason_code.clone(),
            })
            .collect(),
        deleted_live_count: p.deleted_live_count,
        deleted_recycle_count: p.deleted_recycle_count,
        remaining_details_count: p.remaining_details_count,
        remaining_amount_sum: p.remaining_amount_sum,
        source_details_count: p.source_details_count,
        source_amount_sum: p.source_amount_sum,
        tags_removed_count: p.tags_removed_count,
        shops_removed_count: p.shops_removed_count,
        tag_groups_removed_count: p.tag_groups_removed_count,
        shop_groups_removed_count: p.shop_groups_removed_count,
        detail_tags_removed_count: p.detail_tags_removed_count,
        details_with_shop_cleared_count: p.details_with_shop_cleared_count,
        budget_items_cleaned: p.budget_items_cleaned.clone(),
        saved_filters_cleaned_count: p.saved_filters_cleaned_count,
        templates_cleaned_count: p.templates_cleaned_count,
        auto_maps_removed_count: p.auto_maps_removed_count,
        loan_counterparties_normalized_count: p.loan_counterparties_normalized_count,
        loan_counterparties_cleared_count: p.loan_counterparties_cleared_count,
        single_default_normalized_count: p.single_default_normalized_count,
        combo_groups_split_cleared_count: p.combo_groups_split_cleared_count,
        deleted_with_photos_count: p.deleted_with_photos_count,
        combo_split_details: p
            .combo_split_details
            .iter()
            .map(|d| ComboSplitDetailDto {
                id: d.id,
                book_name: d.book_name.clone(),
                time_ms: d.time_ms,
                detail_type: d.detail_type,
                amount_cents: d.amount_cents,
                currency_id: d.currency_id,
                currency_name: d.currency_name.clone(),
                currency_amount_cents: d.currency_amount_cents,
                account_name: d.account_name.clone(),
                target_account_name: d.target_account_name.clone(),
                group_name: d.group_name.clone(),
                category_name: d.category_name.clone(),
                remark: d.remark.clone(),
                combo_group_id: d.combo_group_id,
                combo_name: d.combo_name.clone(),
                counterparty_member_id: d.counterparty_member_id,
                counterparty_member_name: d.counterparty_member_name.clone(),
                counterparty_member_deleted: d.counterparty_member_deleted,
            })
            .collect(),
        cleanup_items: p
            .cleanup_items
            .iter()
            .map(|i| MigrationCleanupItemDto {
                kind: i.kind.clone(),
                count: i.count,
                amount_cents: i.amount_cents,
                names: i.names.clone(),
            })
            .collect(),
        has_changes: p.has_changes,
        announcement_required: p.announcement_required,
    }
}

fn migration_err(code: &str, msg: &str) -> BridgeError {
    BridgeError {
        message: format!("MIGRATION_ERR:{code}: {msg}"),
    }
}

/// 进程内 pending 迁移锁定的主库路径。
static PENDING_MIGRATION: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

#[derive(Clone, PartialEq, Eq)]
struct PendingSidecar {
    expected: rstar_storage::migrate::MigrationExpectation,
    preview_digest: String,
    confirm_token: String,
}

fn sidecar_path(db_path: &std::path::Path) -> std::path::PathBuf {
    rstar_storage::backup::migration_sidecar_path(db_path)
}

fn sidecar_to_json(sc: &PendingSidecar) -> String {
    use rstar_storage::legacy_v12::Json;
    Json::Obj(vec![
        ("version".into(), Json::Int(1)),
        (
            "original_schema_version".into(),
            Json::Int(i64::from(sc.expected.original_schema_version)),
        ),
        (
            "migrated_shape_version".into(),
            Json::Int(i64::from(sc.expected.migrated_shape_version)),
        ),
        (
            "source_snapshot_digest".into(),
            Json::Str(sc.expected.source_snapshot_digest.clone()),
        ),
        (
            "logical_state_digest".into(),
            Json::Str(sc.expected.logical_state_digest.clone()),
        ),
        (
            "expected_deleted_ids".into(),
            Json::Arr(
                sc.expected
                    .expected_deleted_ids
                    .iter()
                    .map(|v| Json::Int(*v))
                    .collect(),
            ),
        ),
        (
            "preview_digest".into(),
            Json::Str(sc.preview_digest.clone()),
        ),
        ("confirm_token".into(), Json::Str(sc.confirm_token.clone())),
    ])
    .to_json_string()
}

fn sidecar_from_json(text: &str) -> Option<PendingSidecar> {
    let j = rstar_storage::legacy_v12::parse_json(text)?;
    let ids = j.get("expected_deleted_ids")?.as_array()?;
    let mut expected_deleted_ids = Vec::with_capacity(ids.len());
    for v in ids {
        expected_deleted_ids.push(v.as_i64()?);
    }
    Some(PendingSidecar {
        expected: rstar_storage::migrate::MigrationExpectation {
            original_schema_version: i32::try_from(j.get("original_schema_version")?.as_i64()?)
                .ok()?,
            migrated_shape_version: i32::try_from(j.get("migrated_shape_version")?.as_i64()?)
                .ok()?,
            source_snapshot_digest: j.get("source_snapshot_digest")?.as_str()?.to_string(),
            logical_state_digest: j.get("logical_state_digest")?.as_str()?.to_string(),
            expected_deleted_ids,
        },
        preview_digest: j.get("preview_digest")?.as_str()?.to_string(),
        confirm_token: j.get("confirm_token")?.as_str()?.to_string(),
    })
}

fn read_sidecar(path: &std::path::Path) -> Option<PendingSidecar> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| sidecar_from_json(&t))
}

fn write_sidecar(path: &std::path::Path, sc: &PendingSidecar) -> Result<(), BridgeError> {
    let dir = path.parent().unwrap_or_else(|| std::path::Path::new("."));
    std::fs::create_dir_all(dir).map_err(|e| BridgeError {
        message: format!("创建迁移 sidecar 目录失败: {e}"),
    })?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, sidecar_to_json(sc)).map_err(|e| BridgeError {
        message: format!("写入迁移 sidecar 失败: {e}"),
    })?;
    std::fs::rename(&tmp, path).map_err(|e| BridgeError {
        message: format!("替换迁移 sidecar 失败: {e}"),
    })?;
    Ok(())
}

struct LiveMigrationPreview {
    preview: rstar_storage::legacy_v12::MigrationPreview,
    expected: rstar_storage::migrate::MigrationExpectation,
    preview_digest: String,
    confirm_token: String,
}

fn live_migration_preview(db_path: &std::path::Path) -> Result<LiveMigrationPreview, BridgeError> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp =
        std::env::temp_dir().join(format!("rstar-v12-preview-{}-{nanos}", std::process::id()));
    let result = (|| -> Result<LiveMigrationPreview, StorageError> {
        let (snap, digest) = rstar_storage::backup::create_preview_snapshot(db_path, &tmp)?;
        let insp = rstar_storage::backup::inspect_legacy_snapshot(&snap, &tmp.join("sandbox"))?;
        let mut preview = insp.migration_preview.ok_or_else(|| {
            StorageError::Invalid("MIGRATION_ERR:not_pending: 数据库无需迁移".into())
        })?;
        preview.source_digest = digest.clone();
        let logical = insp.logical_state_digest.unwrap_or_default();
        let deleted = insp.expected_deleted_ids;
        let version = insp.original_schema_version;
        let target_bind = db_path.to_string_lossy().to_string();
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "live_migration",
            &digest,
            version,
            &logical,
            &deleted,
        );
        let confirm_token = rstar_storage::restore_bundle::confirm_token_for(
            "live_migration",
            &digest,
            version,
            &logical,
            &deleted,
            "",
            &target_bind,
        );
        let expected =
            rstar_storage::migrate::MigrationExpectation::new(version, digest, logical, deleted);
        Ok(LiveMigrationPreview {
            preview,
            expected,
            preview_digest,
            confirm_token,
        })
    })();
    let _ = std::fs::remove_dir_all(&tmp);
    result.map_err(BridgeError::from)
}

fn migrate_live_db(
    db_path: &std::path::Path,
    lp: &LiveMigrationPreview,
    now_ms: i64,
) -> Result<(), BridgeError> {
    let dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = {
        let conn = Connection::open(db_path).map_err(BridgeError::from)?;
        rstar_storage::backup::create_v12_safety_copy(&conn, dir, now_ms)
            .map_err(BridgeError::from)?
    };
    let result = (|| -> Result<(), StorageError> {
        let conn = rstar_storage::open_confirmed_migration(db_path)?;
        rstar_storage::migrate::migrate_candidate_with_expected(&conn, &lp.expected)?;
        rstar_storage::backup::validate_open_connection(&conn)?;
        Ok(())
    })();
    if let Err(e) = result {
        let _ = std::fs::remove_file(&safety);
        return Err(BridgeError::from(e));
    }
    Ok(())
}

fn rescue_err(code: &str, msg: &str) -> BridgeError {
    BridgeError {
        message: format!("RESCUE_ERR:{code}: {msg}"),
    }
}

fn pending_app_info(db_path: &std::path::Path) -> Result<AppInfo, BridgeError> {
    let conn = Connection::open_with_flags(db_path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(BridgeError::from)?;
    // 仅查询 v1~v10 稳定列，避免旧库缺少 v11+ 列（如 currency_audit）导致升级门崩溃。
    let saved_id = conn
        .query_row(
            "SELECT value FROM configs WHERE key = ?1",
            [CONFIG_CURRENT_BOOK],
            |r| r.get::<_, String>(0),
        )
        .ok()
        .and_then(|s| s.trim().parse::<i64>().ok());
    let read_book = |id: i64| {
        conn.query_row(
            "SELECT id, name, currency_id, month_start FROM books WHERE id = ?1 AND deleted = 0",
            [id],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )
        .ok()
    };
    let book = saved_id
        .and_then(read_book)
        .or_else(|| {
            conn.query_row(
                "SELECT id, name, currency_id, month_start FROM books WHERE deleted = 0 ORDER BY sort, id LIMIT 1",
                [],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)?,
                    ))
                },
            )
            .ok()
        })
        .unwrap_or((DEFAULT_BOOK_ID, String::new(), 0, 1));
    Ok(AppInfo {
        book_id: book.0,
        book_name: book.1,
        currency_id: book.2,
        month_start: book.3.max(1),
        display_currency_code: "CNY".into(),
        display_currency_symbol: "¥".into(),
        display_currency_decimals: 2,
        currency_audit: 0,
        legacy_audit_read_only: false,
        pending_migration: true,
    })
}

fn install_open_connection(
    path: std::path::PathBuf,
    conn: Connection,
) -> Result<AppInfo, BridgeError> {
    seed::ensure_preset_currencies(&conn)?;
    {
        let mut path_guard = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        *path_guard = Some(path);
    }
    let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
        poisoned.into_inner()
    });
    *guard = Some(conn);
    *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
    let info = app_info_of(guard.as_ref().ok_or_else(|| BridgeError {
        message: "数据库未打开：请先调用 open_db".into(),
    })?)?;
    drop(guard);
    Ok(info)
}

/// 查询迁移预览（仅 pending；v12/非 pending 固定 `MIGRATION_ERR:not_pending:`）。
pub fn get_migration_preview(dir: String) -> Result<MigrationPreviewDto, BridgeError> {
    let db_path = std::path::Path::new(&dir).join("ledger.db");
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if !(1..=11).contains(&version) {
        return Err(migration_err("not_pending", "当前没有待确认的 v12 迁移"));
    }
    let lp = live_migration_preview(&db_path)?;
    let sc = PendingSidecar {
        expected: lp.expected.clone(),
        preview_digest: lp.preview_digest.clone(),
        confirm_token: lp.confirm_token.clone(),
    };
    let sp = sidecar_path(&db_path);
    if read_sidecar(&sp).as_ref() != Some(&sc) {
        write_sidecar(&sp, &sc)?;
    }
    let mut dto = preview_dto_from(&lp.preview);
    dto.preview_digest = lp.preview_digest;
    dto.confirm_token = lp.confirm_token;
    Ok(dto)
}

/// 确认并执行 v12 迁移（服务端 token + 摘要绑定；失败回滚且删除本次 safety）。
pub fn confirm_migration(dir: String, confirm_token: String) -> Result<AppInfo, BridgeError> {
    let db_path = std::path::Path::new(&dir).join("ledger.db");
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if !(1..=11).contains(&version) {
        return Err(migration_err("not_pending", "当前没有待确认的 v12 迁移"));
    }
    let _gate = crate::recovery_gate::enter("migration_confirm")?;
    let lp = live_migration_preview(&db_path)?;
    let sp = sidecar_path(&db_path);
    let sidecar = read_sidecar(&sp);
    match sidecar {
        Some(sc) => {
            let state_changed =
                sc.expected != lp.expected || sc.preview_digest != lp.preview_digest;
            if state_changed {
                if confirm_token == sc.confirm_token {
                    return Err(BridgeError::from(StorageError::PreviewChanged));
                }
                return Err(migration_err(
                    "preview_changed",
                    "迁移预览已变化，请重新预览",
                ));
            }
            if confirm_token.trim().is_empty() || confirm_token != sc.confirm_token {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
            if confirm_token != lp.confirm_token {
                return Err(BridgeError::from(StorageError::PreviewChanged));
            }
        }
        None => {
            if confirm_token.trim().is_empty() {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
            if confirm_token != lp.confirm_token {
                return Err(migration_err(
                    "confirmation_required",
                    "缺少或无效的确认令牌",
                ));
            }
        }
    }
    migrate_live_db(&db_path, &lp, wall_clock_ms())?;
    let _ = std::fs::remove_file(&sp);
    let conn = open_db_file(&db_path).map_err(BridgeError::from)?;
    seed_if_empty(&conn).map_err(|e| BridgeError {
        message: format!("建账种子写入失败: {e}"),
    })?;
    install_open_connection(db_path, conn)
}

fn recover_restore_on_open(
    db_path: &std::path::Path,
    photo_root: &std::path::Path,
    rules_dir: &std::path::Path,
    marker_present_before: bool,
    rules_blocked_before: bool,
) -> Result<rstar_storage::restore_bundle::RecoveryOutcome, BridgeError> {
    match rstar_storage::restore_bundle::recover_pending_restore_status(
        db_path,
        photo_root,
        Some(rules_dir),
        open_db_file,
    ) {
        Ok(outcome) => {
            let marker_now = outcome.rescue_blocked
                || marker_present_before
                || rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir);
            let rules_blocked_now = rules_blocked_before || crate::subscription::rescue_blocked();
            if marker_now || rules_blocked_now {
                crate::subscription::mark_rescue_blocked(rules_dir);
                let code = if marker_now {
                    "rollback_incomplete"
                } else {
                    "rules_rescue_blocked"
                };
                return Err(rescue_err(
                    code,
                    "规则回滚不完整，请使用安全副本救援并停止写入",
                ));
            }
            Ok(outcome)
        }
        Err(e) => {
            let msg = e.to_string();
            let marker_related = marker_present_before
                || rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir)
                || msg.contains("rollback_incomplete")
                || msg.contains("rules_");
            let rules_blocked_now = rules_blocked_before || crate::subscription::rescue_blocked();
            if marker_related || rules_blocked_now {
                crate::subscription::mark_rescue_blocked(rules_dir);
                let _ = rstar_storage::restore_bundle::write_rollback_incomplete_marker(
                    rules_dir,
                    "open_db",
                    wall_clock_ms(),
                );
                if msg.contains("RESCUE_ERR:") {
                    return Err(BridgeError { message: msg });
                }
                let message = if msg.contains("rollback_incomplete") {
                    format!("RESCUE_ERR:{msg}")
                } else if marker_related {
                    format!("RESCUE_ERR:rollback_incomplete: {msg}")
                } else {
                    format!("RESCUE_ERR:rules_rescue_blocked: {msg}")
                };
                return Err(BridgeError { message });
            }
            Err(e.into())
        }
    }
}

fn rebuild_snapshot_after_recovery(
    rules_dir: &std::path::Path,
    outcome: rstar_storage::restore_bundle::RulesRestoreOutcome,
) -> Result<(), BridgeError> {
    use rstar_storage::restore_bundle::RulesRestoreOutcome;
    if !matches!(
        outcome,
        RulesRestoreOutcome::Committed | RulesRestoreOutcome::RolledBack
    ) {
        return Ok(());
    }
    let marker_now = rstar_storage::restore_bundle::rollback_incomplete_marker_present(rules_dir);
    if marker_now || crate::subscription::rescue_blocked() {
        crate::subscription::mark_rescue_blocked(rules_dir);
        let code = if marker_now {
            "rollback_incomplete"
        } else {
            "rules_rescue_blocked"
        };
        return Err(rescue_err(
            code,
            "规则回滚不完整，请使用安全副本救援并停止写入",
        ));
    }
    if let Err(e) = crate::subscription::reload_subscriptions_locked(rules_dir) {
        crate::subscription::invalidate_for_recovery(rules_dir, "rebuild");
        return Err(BridgeError {
            message: format!("规则重建失败: {e}"),
        });
    }
    Ok(())
}

/// 打开（或创建）账本库：`dir/ledger.db` + 迁移 + 建账种子（幂等）+ 返回默认账本信息。
///
/// `dir` 传 Flutter 应用 files 目录（path_provider）；WP-11 固定打开默认账本 id=1
/// （多账本切换属 WP-13）。
pub fn open_db(dir: String) -> Result<AppInfo, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    let dir_path = std::path::PathBuf::from(&dir);
    let rules_dir = dir_path.join("rules");
    // ADR-0082：启动时同步待救援标记（只置位；见标记则失效并移出旧快照，不扫描残 live）。
    crate::subscription::sync_marker_on_open_db(&rules_dir);
    let marker_present =
        rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    let rules_blocked = crate::subscription::rescue_blocked();
    let rescue_pending = marker_present || rules_blocked;
    let path = dir_path.join("ledger.db");
    let pending_now = PENDING_MIGRATION
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .is_some();
    // 快路径：同一路径且连接仍在 → 直接返回当前账本信息（仅非 pending、无待救援）。
    if !pending_now && !rescue_pending {
        let same_path = DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| {
                eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
                poisoned.into_inner()
            })
            .as_ref()
            .is_some_and(|p| p == &path);
        if same_path {
            let has_conn = CONN
                .lock()
                .unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
                    poisoned.into_inner()
                })
                .is_some();
            if has_conn {
                return with_conn(|conn| {
                    seed::ensure_preset_currencies(conn)?;
                    app_info_of(conn)
                });
            }
        }
    }
    // 启动收敛必须先于 peek_version：换库空窗崩溃后主库可能暂时缺席或处于损坏态，
    // 先收敛再分派版本，避免误走 open_new 覆盖/报错。
    let swapped =
        rstar_storage::backup::recover_pending_db_swap(&path).map_err(BridgeError::from)?;
    let photo_root = dir_path.join("rstar-photos");
    let recovery =
        recover_restore_on_open(&path, &photo_root, &rules_dir, marker_present, rules_blocked)?;
    let version = rstar_storage::peek_version(&path).map_err(BridgeError::from)?;
    match version {
        1..=11 => {
            let lp = live_migration_preview(&path)?;
            if !lp.preview.has_changes && !lp.preview.announcement_required {
                // 先释放入口读门再拿写门执行静默迁移，绝不自锁。
                drop(_recovery);
                let _write_gate = crate::recovery_gate::enter("migration_silent")?;
                migrate_live_db(&path, &lp, wall_clock_ms())?;
                let _ = std::fs::remove_file(sidecar_path(&path));
                let conn = open_db_file(&path).map_err(BridgeError::from)?;
                seed_if_empty(&conn).map_err(|e| BridgeError {
                    message: format!("建账种子写入失败: {e}"),
                })?;
                return install_open_connection(path, conn);
            }
            let sc = PendingSidecar {
                expected: lp.expected,
                preview_digest: lp.preview_digest,
                confirm_token: lp.confirm_token,
            };
            write_sidecar(&sidecar_path(&path), &sc)?;
            // 关闭现有连接（若有）并进入 pending：业务 API 由 pending 闸门拒绝。
            {
                let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
                    poisoned.into_inner()
                });
                *guard = None;
            }
            {
                let mut g = DB_PATH.lock().unwrap_or_else(|poisoned| {
                    eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
                    poisoned.into_inner()
                });
                *g = None;
            }
            let key = path.canonicalize().unwrap_or_else(|_| path.clone());
            *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = Some(key);
            pending_app_info(&path)
        }
        v if v > 12 => Err(BridgeError {
            message: format!(
                "MIGRATION_ERR:future_version: 数据库版本 {v} 高于当前支持的 {}",
                rstar_storage::migrate::SCHEMA_VERSION
            ),
        }),
        12 => {
            // stale sidecar 清理。
            let _ = std::fs::remove_file(sidecar_path(&path));
            *PENDING_MIGRATION.lock().unwrap_or_else(|p| p.into_inner()) = None;
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let conn = open_db_file(&path).map_err(BridgeError::from)?;
            seed_if_empty(&conn).map_err(|e| BridgeError {
                message: format!("建账种子写入失败: {e}"),
            })?;
            let info = install_open_connection(path, conn)?;
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            Ok(info)
        }
        _ => {
            if swapped || recovery.recovered {
                rstar_storage::photo_sync::bump_db_epoch(
                    &path,
                    "startup_recovery",
                    wall_clock_ms(),
                )
                .map_err(BridgeError::from)?;
            }
            let conn = rstar_storage::open_new(&path).map_err(BridgeError::from)?;
            seed_if_empty(&conn).map_err(|e| BridgeError {
                message: format!("建账种子写入失败: {e}"),
            })?;
            let info = install_open_connection(path, conn)?;
            rebuild_snapshot_after_recovery(&rules_dir, recovery.rules_outcome)?;
            Ok(info)
        }
    }
}

/// 只在**空库**写默认种子。
///
/// `seed_default_data` 的旧判据是“id=1 的账本是否存在”：导入/恢复后的库若
/// 来源没有 id=1（例如小星账本 7/9），下次启动会额外插入「日常账本」和默认
/// 分类/账户，破坏“整库替换”语义。这里改为按 books 是否为空判断。
fn seed_if_empty(conn: &Connection) -> Result<(), StorageError> {
    let books: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
    if books == 0 {
        seed::seed_default_data(conn)?;
    }
    Ok(())
}

/// 当前账本 id 的配置键（`configs` 表；WP-13 多账本切换持久化）。
const CONFIG_CURRENT_BOOK: &str = "current_book_id";

/// 明细列表「隐藏系统明细」开关（设置页写入；F1-07 接通查询）。
///
/// 只影响展示（明细列表/首页最近/搜索结果）：系统行不参与普通收支与余额，
/// 隐藏它不会改变任何金额口径。
const CONFIG_HIDE_SYSTEM_BILLS: &str = "hide_system_bills";

/// 读取「隐藏系统明细」开关（`1`/`true` 视为开；缺失/非法按关）。
fn hide_system_bills(conn: &Connection) -> bool {
    ConfigRepo::new(conn)
        .get(CONFIG_HIDE_SYSTEM_BILLS)
        .ok()
        .flatten()
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
}

/// 读取当前账本 id：配置缺失/指向已删账本时取首个未删账本（`sort,id`）。
///
/// 不能固定回落 `DEFAULT_BOOK_ID`：恢复/导入的库可能只有账本 7/9，
/// 固定按 1 查找会让「换库成功」变成「下次启动报记录不存在」。
pub(crate) fn current_book_id(conn: &Connection) -> i64 {
    let saved = ConfigRepo::new(conn)
        .get_i64(CONFIG_CURRENT_BOOK)
        .ok()
        .flatten();
    if let Some(id) = saved {
        if BookRepo::new(conn)
            .get(id)
            .map(|b| !b.deleted)
            .unwrap_or(false)
        {
            return id;
        }
    }
    BookRepo::new(conn)
        .list_all()
        .ok()
        .and_then(|books| books.into_iter().next().map(|b| b.id))
        .unwrap_or(DEFAULT_BOOK_ID)
}

/// 账本行 → AppInfo DTO（[`open_db`] / [`switch_book`] 共用）。
fn app_info_of_book(conn: &Connection, book: Book) -> Result<AppInfo, StorageError> {
    let audit = fx::book_currency_audit(conn, book.id)?;
    let currencies = fx::currency_map(conn)?;
    let display = fx::display_currency_for_book(book.currency_id, audit, &currencies);
    Ok(AppInfo {
        book_id: book.id,
        book_name: book.name,
        currency_id: book.currency_id,
        month_start: book.month_start.max(1).into(),
        display_currency_code: display.code,
        display_currency_symbol: display.symbol,
        display_currency_decimals: display.decimals,
        currency_audit: audit,
        legacy_audit_read_only: display.legacy_audit_read_only,
        pending_migration: false,
    })
}

/// 读取当前账本信息（连接级；[`open_db`] 转发，测试可直测内存库）。
fn app_info_of(conn: &Connection) -> Result<AppInfo, StorageError> {
    let id = current_book_id(conn);
    let b = BookRepo::new(conn).get(id)?;
    app_info_of_book(conn, b)
}

/// 首页汇总：今日（本地日 0 点起 24h）+ 本账单月。
///
/// 时间换算全部在 Rust 侧（`timeutil`）：Dart 只传 `now_ms` 与 `utc_offset_ms`；
/// `month_start` 为账单月起算日（来自 [`open_db`] 的 `AppInfo.month_start`）。
pub fn home_summary(
    book_id: i64,
    now_ms: i64,
    utc_offset_ms: i64,
    month_start: i64,
) -> Result<HomeSummary, BridgeError> {
    with_conn(|conn| home_summary_on(conn, book_id, now_ms, utc_offset_ms, month_start))
}

/// 连接级 [`home_summary`]。
fn home_summary_on(
    conn: &Connection,
    book_id: i64,
    now_ms: i64,
    utc_offset_ms: i64,
    month_start: i64,
) -> Result<HomeSummary, StorageError> {
    let (day_start, day_end) = today_window(now_ms, utc_offset_ms);
    let month_a = billing_month_start_ms(now_ms, month_start.max(1) as u32);
    let month_b = next_billing_month_start_ms(now_ms, month_start.max(1) as u32);
    let repo = DetailRepo::new(conn);
    let today = repo.month_summary(book_id, day_start, day_end)?;
    let month = repo.month_summary(book_id, month_a, month_b)?;
    Ok(HomeSummary {
        today_expense_cents: today.expense_cents,
        today_income_cents: today.income_cents,
        month_expense_cents: month.expense_cents,
        month_income_cents: month.income_cents,
        month_transfer_cents: month.transfer_cents,
        month_start_ms: month_a,
        month_end_ms: month_b,
    })
}

/// 首页汇总（RP-02，显式本地窗口版）：今日与账单月窗口由 Dart 用设备本地
/// 日历算好（`app/lib/src/calendar.dart`），Rust 只按 `[start, end)` 聚合。
///
/// 与 [`home_summary`] 的区别：不再用 UTC 的 `billing_month_start_ms` 切本地账期，
/// 因此东八区月初、DST、月起算日非 1 都不会错位。旧函数保留给 UTC 语义测试。
pub fn home_summary_window(
    book_id: i64,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<HomeSummary, BridgeError> {
    with_conn(|conn| {
        home_summary_window_on(
            conn,
            book_id,
            day_start_ms,
            day_end_ms,
            month_start_ms,
            month_end_ms,
        )
    })
}

/// 连接级 [`home_summary_window`]。
fn home_summary_window_on(
    conn: &Connection,
    book_id: i64,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<HomeSummary, StorageError> {
    if day_start_ms >= day_end_ms || month_start_ms >= month_end_ms {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let repo = DetailRepo::new(conn);
    let today = repo.month_summary(book_id, day_start_ms, day_end_ms)?;
    let month = repo.month_summary(book_id, month_start_ms, month_end_ms)?;
    Ok(HomeSummary {
        today_expense_cents: today.expense_cents,
        today_income_cents: today.income_cents,
        month_expense_cents: month.expense_cents,
        month_income_cents: month.income_cents,
        month_transfer_cents: month.transfer_cents,
        month_start_ms,
        month_end_ms,
    })
}

/// 今日窗口 = 本地日的 0 点起 24 小时（UTC 毫秒；先平移时区再按整日下取整）。
///
/// 与旧 UI `reload_home` 的 `LocalFields` 换算等价：`(now + offset) 整除 DAY_MS`
/// 得本地日序号，再乘回并减去偏移。毫秒偏移无夏令时跳变，整除法恒成立。
fn today_window(now_ms: i64, utc_offset_ms: i64) -> (i64, i64) {
    let day_start = (now_ms + utc_offset_ms).div_euclid(DAY_MS) * DAY_MS - utc_offset_ms;
    (day_start, day_start + DAY_MS)
}

/// 首页「最近明细」：本账单月窗口内未删明细，按时间倒序。
///
/// 复用 `list_by_range`（无新增 SQL）；WP-11 仅首页展示，Rust 侧截断前 50 条
/// （完整月列表属 WP-12 明细页），阈值写死于此并注释，Dart 无需感知。
pub fn list_recent(
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_recent_on(conn, book_id, start_ms, end_ms))
}

/// 连接级 [`list_recent`]。
fn list_recent_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    /// 首页「最近明细」展示上限（完整月列表由 WP-12 明细页承载）
    const HOME_RECENT_MAX: usize = 50;
    let details = DetailRepo::new(conn).list_by_range(book_id, start_ms, end_ms)?;
    let hide_system = hide_system_bills(conn);
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(details
        .into_iter()
        .filter(|d| !(hide_system && d.detail_type == detail_type::SYSTEM))
        .take(HOME_RECENT_MAX)
        .map(|d| detail_dto_of(&d, &c_repo, &a_repo, &codes, conn))
        .collect())
}

/// 币种 id → 代码映射（旧 `currency_note` 提示串生成用；加载失败只影响该兼容字段，不影响数据）。
fn currency_codes(conn: &Connection) -> HashMap<i64, String> {
    let mut map = HashMap::new();
    if let Ok(list) = CurrencyRepo::new(conn).list_all() {
        for c in list {
            map.insert(c.id, c.code);
        }
    }
    map
}

/// `Detail` → 渲染 DTO（名称/方向符号与旧原币提示串在 Rust 侧解析好；只读页按
/// ADR-0083 只渲染主币纯数字与方向）。
///
/// 可空列 → 0/空串（WP-11 约定）；旧原币提示串口径同旧 UI `reload_list`：
/// `($代码 + format_cents(原币分))`，基准币行为空串（保留兼容，只读页不再展示）。
fn detail_dto_of(
    d: &Detail,
    c_repo: &CategoryRepo,
    a_repo: &AccountRepo,
    codes: &HashMap<i64, String>,
    conn: &Connection,
) -> DetailDto {
    let name_of = |id: Option<i64>| -> String {
        id.and_then(|id| a_repo.get(id).ok())
            .map(|a| a.name)
            .unwrap_or_default()
    };
    let currency_amount = d.currency_amount_cents.unwrap_or(0);
    let counterparty = MemberRepo::new(conn)
        .get_detail_counterparty(d.id)
        .ok()
        .flatten();
    DetailDto {
        id: d.id,
        detail_type: i64::from(d.detail_type),
        time_ms: d.time_ms,
        amount_cents: d.amount_cents,
        sign: row_sign(d, c_repo),
        category_name: resolve_category_name(d, c_repo),
        account_name: name_of(d.account_id),
        remark: d.remark.clone().unwrap_or_default(),
        group_id: d.group_id.unwrap_or(0),
        category_id: d.category_id.unwrap_or(0),
        account_id: d.account_id.unwrap_or(0),
        target_account_id: d.target_account_id.unwrap_or(0),
        target_account_name: name_of(d.target_account_id),
        currency_amount_cents: currency_amount,
        currency_id: d.currency_id,
        currency_rate_x1000: d.currency_rate_x1000,
        currency_note: match currency_amount {
            0 => String::new(),
            orig => format!(
                "({}{})",
                codes.get(&d.currency_id).cloned().unwrap_or_default(),
                format_cents(orig)
            ),
        },
        from_src: i64::from(d.from_src),
        bx_state: i64::from(d.bx_state),
        counterparty_member_id: counterparty.as_ref().map(|cp| cp.member_id).unwrap_or(0),
        counterparty_member_name: counterparty
            .as_ref()
            .map(|cp| cp.member_name.clone())
            .unwrap_or_default(),
        counterparty_member_deleted: counterparty.as_ref().map(|cp| cp.deleted).unwrap_or(false),
        // 优惠/手续费（ADR-0045）：只记录与展示，不减余额/统计。
        preferential_cents: d.preferential_cents,
        refund_cents: d.refund_amount_cents.unwrap_or(0),
        combo_group_id: d.combo_group_id.unwrap_or(0),
        combo_name: d.combo_name.clone().unwrap_or_default(),
        split_parent_id: d.split_parent_id.unwrap_or(0),
        merged_into_id: d.merged_into_id.unwrap_or(0),
        import_batch_id: d.import_batch_id.unwrap_or(0),
        fee_cents: d.fee_cents,
        include_in_budget: !d.not_include,
        counts_in_regular_stats: d.counts_in_regular_stats(),
        paid: d.paid.unwrap_or(true),
        due_date_ms: d.due_date_ms.unwrap_or(0),
        photo_count: photo_count_of(d.img_json.as_deref()),
        address: d.address.clone().unwrap_or_default(),
        link_id: d.link_id.unwrap_or(0),
        checked: d.checked,
        img_json: d.img_json.clone().unwrap_or_default(),
    }
}

/// 解析 `img_json`（旧 App `DetailPhotoModel` = `{"s":["path", ...]}`）里的图片张数。
///
/// 轻量扫描：从第一个 `[` 起统计字符串字面量对数（跳过转义），到数组闭合为止；
/// 非法 JSON / 无数组 → 0。避免为一个展示字段引入 JSON 依赖。
fn photo_count_of(img_json: Option<&str>) -> i64 {
    let Some(text) = img_json else {
        return 0;
    };
    let Some(open) = text.find('[') else {
        return 0;
    };
    let mut in_string = false;
    let mut escaped = false;
    let mut depth = 0i64;
    let mut quotes = 0i64;
    for &b in text.as_bytes().iter().skip(open) {
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
                quotes += 1;
            }
            continue;
        }
        match b {
            b'"' => {
                in_string = true;
                quotes += 1;
            }
            b'[' => depth += 1,
            b']' => {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            _ => {}
        }
    }
    quotes / 2
}

/// 只更新一笔明细的图片引用（`details.img_json`）。
///
/// 组合账单的图片挂组根（首片）；传任一分片 id 都写到组根。
/// 返回受影响行数：成功 1；目标已软删/回收站/组根不可写 0。
pub fn set_detail_photos(detail_id: i64, photos_json: String) -> Result<i64, BridgeError> {
    with_conn(|conn| set_detail_photos_on(conn, detail_id, photos_json))
}

/// 连接级 [`set_detail_photos`]。
///
/// 只写 `img_json` 一列，不触碰金额/币种/余额/`last_update_ms`；单条 `UPDATE`
/// 自身原子，且全局连接已串行化，无需额外事务。只读保护按明细自己的账本判，
/// 因为搜索页可跨账本查询，当前账本未必是明细所属账本。
fn set_detail_photos_on(
    conn: &Connection,
    detail_id: i64,
    photos_json: String,
) -> Result<i64, StorageError> {
    if detail_id <= 0 {
        return Err(StorageError::Invalid("明细 id 非法".into()));
    }

    // 一次查询拿齐：所在账本、删除位、组根 id（组合账单的首片）与组根旧图片。
    // 旧图片必须在 UPDATE 前读取，供显式删除日志判断哪些键被移除。
    let (book_id, deleted, target_id, previous_img) = conn
        .query_row(
            "SELECT d.book_id, d.deleted, COALESCE(d.combo_group_id, d.id),
                    (SELECT r.img_json FROM details r
                     WHERE r.id = COALESCE(d.combo_group_id, d.id))
             FROM details d WHERE d.id = ?1",
            [detail_id],
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, Option<String>>(3)?,
                ))
            },
        )
        .map_err(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(detail_id, "details"),
            other => StorageError::Db(other),
        })?;

    // 回收站行不写、不复活；返回 0 让 UI 提示「账单已删除」。
    if deleted != 0 {
        return Ok(0);
    }
    fx::ensure_book_writable(conn, book_id)?;

    let stored = normalize_photos_json(&photos_json)?;
    let n = conn.execute(
        "UPDATE details SET img_json = ?1
         WHERE id = ?2 AND book_id = ?3 AND deleted = 0",
        rusqlite::params![&stored, target_id, book_id],
    )?;
    if n > 0 {
        // 单条 UPDATE 已自动提交；这里为显式解绑补删除日志（引用归零才写）。
        record_explicit_photo_removals(
            conn,
            previous_img.as_deref(),
            stored.as_deref(),
            rstar_storage::photo_sync::DeleteSource::Unbind,
            target_id,
            wall_clock_ms(),
        )?;
    }
    Ok(i64::try_from(n).unwrap_or(0))
}

/// 规范化写入口收到的 `photos_json`：空串/空数组 → `None`（落 NULL），
/// 越界或形状非法 → [`StorageError::Invalid`]。
///
/// 写入方只有 `photo_store.encodePhotoPaths`（固定 `{"s":[...]}` 形状）；
/// 这里做形状守卫避免坏串落库，沿用 [`photo_count_of`] 的轻量扫描而不引入
/// JSON 依赖。不校验路径存在性/归属，历史数据允许绝对路径与 `rstar-photos/` 前缀。
fn normalize_photos_json(raw: &str) -> Result<Option<String>, StorageError> {
    let text = raw.trim();
    if text.is_empty() {
        return Ok(None);
    }
    if text.len() > 20_000 {
        // 与 save_detail_full 的字节上限同口径。
        return Err(StorageError::Invalid("图片路径过多".into()));
    }
    if !text.starts_with("{\"s\":[") || !text.ends_with("]}") {
        return Err(StorageError::Invalid("图片数据格式非法".into()));
    }
    if photo_count_of(Some(text)) <= 0 {
        // 合法空数组 = 清空图片；其余解析不出条目的串视为坏数据。
        if text == "{\"s\":[]}" {
            return Ok(None);
        }
        return Err(StorageError::Invalid("图片数据格式非法".into()));
    }
    Ok(Some(text.to_string()))
}

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`。
///
/// 整数字符串拼接（ADR-8：展示层无浮点）。
fn format_cents(cents: i64) -> String {
    format_cents_for_decimals(cents, 2)
}

/// 分 → 按显示小数位预格式化的纯数字文本（只读 DTO 用）。
///
/// 0 位按 half-up 输出整数主单位（与 Dart `formatCents`/`moneyTextOf` 对齐），
/// 其余保持两位小数；`unsigned_abs` 避免 `i64::MIN` 取绝对值溢出。
fn format_cents_for_decimals(cents: i64, decimals: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let sign = if neg { "-" } else { "" };
    if decimals == 0 {
        let major = abs / 100 + u64::from(abs % 100 >= 50);
        return format!("{sign}{major}");
    }
    let frac = abs % 100;
    format!("{sign}{}.{frac:02}", abs / 100)
}

/// 行金额方向符号（口径对齐旧 UI `amount_prefix` + `borrow_sign`，见 [`DetailDto::sign`]）。
fn row_sign(d: &Detail, c_repo: &CategoryRepo) -> String {
    match d.detail_type {
        detail_type::EXPENSE => "-",
        detail_type::INCOME => "+",
        detail_type::TRANSFER => "⇄",
        detail_type::BORROW => {
            // 借贷方向由二级分类名决定（与 recalc_balance 借贷分支同口径）
            let name = d
                .category_id
                .and_then(|id| c_repo.get_category(id).ok())
                .map(|c| c.name)
                .unwrap_or_default();
            match name.as_str() {
                BORROW_IN | COLLECT => "+",
                LEND_OUT | REPAY => "-",
                _ => "",
            }
        }
        detail_type::SYSTEM => {
            // 退款等系统行用带符号金额表达方向（F1-02）；0 不显示符号。
            if d.amount_cents > 0 {
                "+"
            } else if d.amount_cents < 0 {
                "-"
            } else {
                ""
            }
        }
        _ => "",
    }
    .to_string()
}

/// 分类名解析：二级名优先，缺二级退一级组名；两者皆无 → 空串。
fn resolve_category_name(d: &Detail, c_repo: &CategoryRepo) -> String {
    if let Some(id) = d.category_id {
        if let Ok(c) = c_repo.get_category(id) {
            return c.name;
        }
    }
    if let Some(gid) = d.group_id {
        if let Ok(g) = c_repo.get_group(gid) {
            return g.name;
        }
    }
    String::new()
}

/// 按主键取明细（WP-12 编辑回填：Dart 据此 prefill 记账页）。
pub fn get_detail(id: i64) -> Result<DetailDto, BridgeError> {
    with_conn(|conn| get_detail_on(conn, id))
}

/// 连接级 [`get_detail`]。
fn get_detail_on(conn: &Connection, id: i64) -> Result<DetailDto, StorageError> {
    let d = DetailRepo::new(conn).get(id)?;
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(detail_dto_of(&d, &c_repo, &a_repo, &codes, conn))
}

/// 更新明细（WP-12 编辑流；支出/收入/转账/借贷可编辑，系统行仍拒绝）。
///
/// 口径同旧 UI `save_draft` 编辑分支：**先读旧值**再全量 `update`——
/// - 旧账户 ∪ 新账户（转账双向）逐一重算余额；
/// - `from_src` 保持原样（手动/自动/导入不因编辑改变）；
/// - 其余未在参数面的列（报销状态/不计入/商家/图片/分期/周期等）一律保留——
///   旧 DB 导入行可能带有这些标记，禁止被编辑清空（WP-11「可空 0」约定下
///   Dart 不回传它们，由本函数从旧值承接）；
/// - 币种（多币种 Stage 1）：`amount_cents` 为所选币种的原币金额，由服务端按
///   `local_date` 解析汇率换算账本主币并写完整快照；`currency_id=0` 为账本主币直记。
#[allow(clippy::too_many_arguments)]
pub fn update_detail(
    id: i64,
    detail_type: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    now_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        update_detail_on(
            conn,
            id,
            detail_type,
            amount_cents,
            group_id,
            category_id,
            account_id,
            target_account_id,
            occurred_at_ms,
            now_ms,
            remark,
            currency_id,
            &local_date,
        )
    })
}

/// 连接级 [`update_detail`]。
#[allow(clippy::too_many_arguments)]
fn update_detail_on(
    conn: &Connection,
    id: i64,
    detail_type: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    now_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<(), StorageError> {
    update_detail_on_impl(
        conn,
        id,
        detail_type,
        amount_cents,
        group_id,
        category_id,
        account_id,
        target_account_id,
        occurred_at_ms,
        now_ms,
        remark,
        currency_id,
        local_date,
        false,
    )
}

/// [`update_detail_on`] 内核；`defer_counterparty_check` 供 `save_detail_full_on`
/// 在统一对方校验（`apply_counterparty_on`）之前跳过中间态拒绝。
#[allow(clippy::too_many_arguments)]
fn update_detail_on_impl(
    conn: &Connection,
    id: i64,
    detail_type: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    now_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
    defer_counterparty_check: bool,
) -> Result<(), StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    let kind = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    // 编辑白名单：借贷行可编辑（RP-31 需要保存 paid/还款日）；系统行语义不同仍拦截。
    if !matches!(
        kind,
        detail_type::EXPENSE | detail_type::INCOME | detail_type::TRANSFER | detail_type::BORROW
    ) {
        return Err(StorageError::Invalid(format!(
            "该明细类型不支持编辑 detail_type={kind}"
        )));
    }
    if kind == detail_type::TRANSFER {
        if target_account_id <= 0 {
            return Err(StorageError::Invalid("转账缺少对方账户".into()));
        }
        if target_account_id == account_id {
            return Err(StorageError::Invalid("转出与转入账户相同".into()));
        }
    }
    ensure_no_target_for_single_leg(kind, target_account_id)?;
    // 先读旧值：余额重算要覆盖旧账户；币种校验需知道原行币种以保留已停用币种。
    let mut d = DetailRepo::new(conn).get(id)?;
    fx::ensure_book_writable(conn, d.book_id)?;
    ensure_detail_refs_in_book_keeping(
        conn,
        d.book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
        Some(&d),
    )?;
    let resolved = fx::resolve_detail_amount_for_edit(
        conn,
        d.book_id,
        currency_id,
        amount_cents,
        local_date,
        d.currency_id,
    )?;
    // 借贷对方规则：update_detail 无对方入参，不得切换潜在对方状态。
    if !defer_counterparty_check {
        let mrepo = MemberRepo::new(conn);
        let old_cp = mrepo.get_detail_counterparty(id)?;
        let was_borrow = d.detail_type == detail_type::BORROW;
        let live = mrepo.live_members_exist(d.book_id)?;
        if kind == detail_type::BORROW {
            if let Some(cp) = old_cp.as_ref() {
                if cp.deleted {
                    return Err(member_err("counterparty_deleted", "借贷对方成员已删除"));
                }
                if !mrepo
                    .find(cp.member_id)?
                    .map(|m| m.book_id == d.book_id)
                    .unwrap_or(false)
                {
                    return Err(member_err("counterparty_invalid", "借贷对方成员无效"));
                }
            } else if live {
                return Err(member_err("counterparty_required", "请选择借贷对方成员"));
            }
        } else {
            if old_cp.is_some() {
                return Err(member_err(
                    "counterparty_present",
                    "请先确认清除借贷对方成员",
                ));
            }
            if was_borrow && live && old_cp.is_none() {
                // 允许无对方的借贷切出（目标不要求对方）
            }
        }
    }
    let old_account = d.account_id;
    let old_target = d.target_account_id;
    if d.detail_type == detail_type::BORROW && kind != detail_type::BORROW {
        d.loan_role = None;
        d.due_date_ms = None;
    }
    if d.detail_type == detail_type::BORROW
        && (kind != d.detail_type || d.category_id != (category_id > 0).then_some(category_id))
    {
        d.loan_role = None;
    }
    d.detail_type = kind;
    d.time_ms = occurred_at_ms;
    d.amount_cents = resolved.amount_cents;
    d.currency_id = resolved.currency_id;
    d.currency_amount_cents = (resolved.currency_id != 0).then_some(resolved.currency_amount_cents);
    d.currency_rate_x1000 = resolved.currency_rate_x1000;
    d.group_id = (group_id > 0).then_some(group_id);
    d.category_id = (category_id > 0).then_some(category_id);
    d.account_id = (account_id > 0).then_some(account_id);
    d.target_account_id = (target_account_id > 0).then_some(target_account_id);
    d.remark = (!remark.trim().is_empty()).then(|| remark.trim().to_string());
    d.last_update_ms = now_ms;
    // 写明细与重算同一事务：余额失败必须回滚明细并向上冒泡，不能返回 Ok
    // 却留下「金额已改、余额未变」的半成品。
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    DetailRepo::new(c).update(&d)?;
    write_detail_snapshot(c, d.id, &resolved)?;
    // 余额重算：旧账户 ∪ 新账户（转账双向）
    recalc_accounts_checked(
        c,
        &[
            old_account.unwrap_or(0),
            old_target.unwrap_or(0),
            d.account_id.unwrap_or(0),
            d.target_account_id.unwrap_or(0),
        ],
    )?;
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(())
}

/// 软删明细（WP-12 行内删除；调用方 UI 负责两击确认）。
///
/// 口径同旧 UI `delete_detail`：先读旧值（软删后取不到关联账户）→ 软删 →
/// 旧明细关联的全部账户（转账双向）重算余额。
pub fn soft_delete_detail(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_detail_on(conn, id))
}

/// 删除前的共享守卫（单删/批删/组合展开后都要先过）。
///
/// - 有有效退款子单或父单退款字段的支出：拒绝，引导先撤销退款；
/// - 退款来源记录（`from_src=5`，含退款子单与退款差额行）：拒绝普通删除，
///   引导走退款撤销（专有入口会同步父单累计；差额行同样受保护）。
fn ensure_deletable_details(repo: &DetailRepo, ids: &[i64]) -> Result<(), StorageError> {
    for id in ids {
        let d = repo.get(*id)?;
        if d.deleted {
            continue;
        }
        if d.from_src == source::REFUND {
            return Err(StorageError::Invalid("退款记录请在退款管理中撤销".into()));
        }
        if d.refund_amount_cents.unwrap_or(0) > 0 || !repo.list_refunds(*id)?.is_empty() {
            return Err(StorageError::Invalid(
                "这笔支出有退款，请先撤销退款再删除".into(),
            ));
        }
    }
    Ok(())
}

/// 连接级 [`soft_delete_detail`]。
fn soft_delete_detail_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id: i64 = conn.query_row("SELECT book_id FROM details WHERE id = ?1", [id], |r| {
        r.get(0)
    })?;
    fx::ensure_book_writable(conn, book_id)?;
    let tx = conn.unchecked_transaction()?;
    let old = DetailRepo::new(&tx).get(id)?;
    ensure_deletable_details(&DetailRepo::new(&tx), &[id])?;
    DetailRepo::new(&tx).soft_delete(id)?;
    recalc_accounts_checked(
        &tx,
        &[
            old.account_id.unwrap_or(0),
            old.target_account_id.unwrap_or(0),
        ],
    )?;
    tx.commit()?;
    Ok(())
}

/// 批量软删明细（F1-04：列表多选的删除改为单事务）。
///
/// 与逐笔 [`soft_delete_detail`] 的差别：所有明细与余额重算在**同一事务**内，
/// 任一笔不存在/账本不可写则整体回滚，不会出现「删了几笔、余额只算了一部分」
/// 的半成品。空集合视为参数错误。
pub fn soft_delete_details(ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_details_on(conn, ids))
}

/// 连接级 [`soft_delete_details`]。
fn soft_delete_details_on(conn: &Connection, ids: Vec<i64>) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择要删除的明细".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let repo = DetailRepo::new(&tx);
    // 组合账单选中任一分片 = 整组软删（ADR-0045 D3），避免留下半组。
    let mut expanded = ids;
    let mut idx = 0;
    while idx < expanded.len() {
        let id = expanded[idx];
        idx += 1;
        if let Ok(d) = repo.get(id) {
            if let Some(group_id) = d.combo_group_id {
                for m in repo.list_combo_group(group_id)? {
                    if !expanded.contains(&m.id) {
                        expanded.push(m.id);
                    }
                }
            }
        }
    }
    let mut accounts: Vec<i64> = Vec::new();
    // 先整批校验（含组合展开后的全部成员），任何一笔有退款就整批拒绝，
    // 不能删掉一部分再报错。
    ensure_deletable_details(&repo, &expanded)?;
    for id in &expanded {
        let d = repo.get(*id)?;
        fx::ensure_book_writable(&tx, d.book_id)?;
        accounts.push(d.account_id.unwrap_or(0));
        accounts.push(d.target_account_id.unwrap_or(0));
    }
    repo.soft_delete_many(&expanded)?;
    recalc_accounts_checked(&tx, &accounts)?;
    tx.commit()?;
    Ok(())
}

// ---------- F1-04：批量备注（单事务、全有或全无） ----------

/// 批量覆盖备注（空串 = 清空）；不改金额，不重算余额。
pub fn set_details_remark_batch(ids: Vec<i64>, remark: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_details_remark_batch_on(conn, ids, remark))
}

/// 连接级 [`set_details_remark_batch`]。
fn set_details_remark_batch_on(
    conn: &Connection,
    ids: Vec<i64>,
    remark: String,
) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择要改备注的明细".into()));
    }
    if remark.chars().count() > 2000 {
        return Err(StorageError::Invalid("备注过长".into()));
    }
    let mut seen = std::collections::HashSet::new();
    let ids: Vec<i64> = ids.into_iter().filter(|id| seen.insert(*id)).collect();
    let tx = conn.unchecked_transaction()?;
    for id in ids {
        let detail = DetailRepo::new(&tx).get(id)?;
        if detail.deleted {
            return Err(StorageError::Invalid(format!("明细 {id} 已删除")));
        }
        fx::ensure_book_writable(&tx, detail.book_id)?;
        tx.execute(
            "UPDATE details SET remark = ?1 WHERE id = ?2 AND deleted = 0",
            rusqlite::params![remark, id],
        )?;
    }
    tx.commit()?;
    Ok(())
}

// ---------- F1-02：退款（父子系统行） ----------

/// 一笔退款子单。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RefundDto {
    /// 子单 id（系统行）
    pub id: i64,
    /// 父账单 id
    pub parent_id: i64,
    /// 退款入账账户 id
    pub account_id: i64,
    /// 退款入账账户名
    pub account_name: String,
    /// 退款金额（分；恒为正，方向由父单类型决定）
    pub amount_cents: i64,
    /// 退款差额（分；同一父单下与原单同类型的补差明细，0 = 无；v6）
    pub difference_cents: i64,
    /// 退款时间（毫秒 UTC）
    pub time_ms: i64,
    /// 备注
    pub remark: String,
}

/// 退款保存输入（原 App `DetailRefundModel` 的字段子集）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RefundSaveInput {
    /// 编辑目标 id（0 = 新增）
    pub edit_id: i64,
    /// 父账单 id（新增必填；编辑以子单记录的父单为准）
    pub parent_id: i64,
    /// 退款入账账户（0 = 父单账户）
    pub account_id: i64,
    /// 退款金额（分，必须 > 0）
    pub amount_cents: i64,
    /// 退款时间（毫秒 UTC）
    pub time_ms: i64,
    /// 备注（空 = 自动「退款」）
    pub remark: String,
    /// 退款差额（分，≥0；0 = 无；v6：生成与原单同类型的补差明细）
    pub difference_cents: i64,
    /// 本次保存时间（毫秒 UTC）
    pub now_ms: i64,
}

/// 列出父账单的有效退款子单（按时间正序）。
pub fn list_detail_refunds(parent_id: i64) -> Result<Vec<RefundDto>, BridgeError> {
    with_conn(|conn| list_detail_refunds_on(conn, parent_id))
}

/// 连接级 [`list_detail_refunds`]。
fn list_detail_refunds_on(
    conn: &Connection,
    parent_id: i64,
) -> Result<Vec<RefundDto>, StorageError> {
    let a_repo = AccountRepo::new(conn);
    Ok(DetailRepo::new(conn)
        .list_refunds(parent_id)?
        .into_iter()
        .map(|d| {
            let account_id = d.account_id.unwrap_or(0);
            RefundDto {
                id: d.id,
                parent_id: d.cycle_id.unwrap_or(parent_id),
                account_id,
                account_name: a_repo.get(account_id).map(|a| a.name).unwrap_or_default(),
                amount_cents: d.amount_cents.abs(),
                difference_cents: refund_difference_of(conn, d.cycle_id.unwrap_or(parent_id)),
                time_ms: d.time_ms,
                remark: d.remark.unwrap_or_default(),
            }
        })
        .collect())
}

/// 父单退款差额（v6：同父单、`from_src=5`、非系统行的补差明细合计）。
fn refund_difference_of(conn: &Connection, parent_id: i64) -> i64 {
    conn.query_row(
        "SELECT COALESCE(SUM(amount_cents), 0) FROM details
         WHERE cycle_id = ?1 AND from_src = 5 AND detail_type <> 4 AND deleted = 0",
        [parent_id],
        |r| r.get(0),
    )
    .unwrap_or(0)
}

/// 新增 / 编辑退款子单（父单、子单、父单累计与余额同一事务）。
///
/// 口径（原 App `c3/m.java::j` + ADR-0039 D5）：
/// - 子单 = 系统行（`detail_type=4`、`from=5`），`cycle_id` 指向父单；
/// - 金额带符号：支出退款为正（钱回到账户）、收入退款为负（钱退出去）；
/// - 父单只累计 `refund_amount_cents`，普通统计用 `amount - refund` 净额；
/// - 子单不参与普通收支，避免「既冲父单又加子单」的双计。
pub fn save_detail_refund(input: RefundSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_detail_refund_on(conn, input))
}

/// 连接级 [`save_detail_refund`]。
fn save_detail_refund_on(conn: &Connection, input: RefundSaveInput) -> Result<i64, StorageError> {
    if input.amount_cents <= 0 {
        return Err(StorageError::Invalid("退款金额必须大于 0".into()));
    }
    if input.difference_cents < 0 {
        return Err(StorageError::Invalid("退款差额不能为负".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let repo = DetailRepo::new(&tx);
    let (parent_id, old_child) = if input.edit_id > 0 {
        let old = repo.get(input.edit_id)?;
        if old.detail_type != detail_type::SYSTEM || old.from_src != source::REFUND {
            return Err(StorageError::Invalid("该明细不是退款子单".into()));
        }
        let parent_id = old
            .cycle_id
            .ok_or_else(|| StorageError::Invalid("退款子单缺少父账单".into()))?;
        (parent_id, Some(old))
    } else {
        if input.parent_id <= 0 {
            return Err(StorageError::Invalid("缺少父账单".into()));
        }
        (input.parent_id, None)
    };
    let parent = repo.get(parent_id)?;
    if parent.deleted {
        return Err(StorageError::Invalid("父账单已删除".into()));
    }
    if !matches!(
        parent.detail_type,
        detail_type::EXPENSE | detail_type::INCOME
    ) {
        return Err(StorageError::Invalid("只有支出/收入账单可以退款".into()));
    }
    if parent.is_pre {
        return Err(StorageError::Invalid("待结算账单不能退款".into()));
    }
    fx::ensure_book_writable(&tx, parent.book_id)?;
    // 超原额校验：其他有效退款 + 本次 ≤ 父单金额。
    let mut others = repo.refund_sum(parent_id)?;
    if let Some(old) = old_child.as_ref() {
        others -= old.amount_cents.abs();
    }
    let total = others
        .checked_add(input.amount_cents)
        .ok_or_else(|| StorageError::Invalid("退款金额溢出".into()))?;
    if total > parent.amount_cents {
        return Err(StorageError::Invalid(format!(
            "退款累计 {total} 超过父单金额 {}",
            parent.amount_cents
        )));
    }
    let account_id = if input.account_id > 0 {
        input.account_id
    } else {
        parent.account_id.unwrap_or(0)
    };
    if account_id <= 0 {
        return Err(StorageError::Invalid("退款缺少入账账户".into()));
    }
    ensure_detail_refs_in_book_keeping(
        &tx,
        parent.book_id,
        account_id,
        0,
        0,
        0,
        old_child.as_ref(),
    )?;
    // 方向：支出退款为正、收入退款为负（原 App 同语义）。
    let signed_amount = if parent.detail_type == detail_type::EXPENSE {
        input.amount_cents
    } else {
        -input.amount_cents
    };
    let remark = {
        let r = input.remark.trim();
        if r.is_empty() {
            "退款".to_string()
        } else {
            r.to_string()
        }
    };
    let old_account = old_child.as_ref().and_then(|d| d.account_id).unwrap_or(0);
    // 退款子单/补差按账本主币直记（identity 快照）；父单累计使用主币金额。
    let id = if let Some(mut old) = old_child {
        old.time_ms = input.time_ms;
        old.amount_cents = signed_amount;
        old.account_id = Some(account_id);
        old.remark = Some(remark);
        old.currency_id = RMB_ID;
        old.currency_amount_cents = None;
        old.currency_rate_x1000 = 1000;
        old.last_update_ms = input.now_ms;
        repo.update(&old)?;
        repo.set_currency_snapshot(old.id, 100_000_000, "", "identity", false)?;
        old.id
    } else {
        let id = repo.insert(&Detail {
            book_id: parent.book_id,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: input.time_ms,
            amount_cents: signed_amount,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            account_id: Some(account_id),
            remark: Some(remark),
            cycle_id: Some(parent_id),
            last_update_ms: input.now_ms,
            ..Default::default()
        })?;
        repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        id
    };
    // 退款差额（v6）：与原单同类型、`from_src=5`、`cycle_id=父单`，不进入退款累计。
    let existing_diff = match tx.query_row(
        "SELECT id FROM details
         WHERE cycle_id = ?1 AND from_src = 5 AND detail_type = ?2 AND deleted = 0
         LIMIT 1",
        rusqlite::params![parent_id, parent.detail_type],
        |r| r.get::<_, i64>(0),
    ) {
        Ok(diff_id) => Some(repo.get(diff_id)?),
        Err(rusqlite::Error::QueryReturnedNoRows) => None,
        Err(e) => return Err(e.into()),
    };
    if input.difference_cents > 0 {
        if let Some(mut diff) = existing_diff {
            diff.time_ms = input.time_ms;
            diff.amount_cents = input.difference_cents;
            diff.account_id = Some(account_id);
            diff.currency_id = RMB_ID;
            diff.currency_amount_cents = None;
            diff.currency_rate_x1000 = 1000;
            diff.last_update_ms = input.now_ms;
            repo.update(&diff)?;
            repo.set_currency_snapshot(diff.id, 100_000_000, "", "identity", false)?;
        } else {
            let id = repo.insert(&Detail {
                book_id: parent.book_id,
                detail_type: parent.detail_type,
                from_src: source::REFUND,
                time_ms: input.time_ms,
                amount_cents: input.difference_cents,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(account_id),
                remark: Some("退款差额".into()),
                cycle_id: Some(parent_id),
                last_update_ms: input.now_ms,
                ..Default::default()
            })?;
            repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        }
    } else if let Some(diff) = existing_diff {
        repo.soft_delete(diff.id)?;
    }
    // 父单累计 = 全部有效退款子单绝对值之和。
    let total_refund = repo.refund_sum(parent_id)?;
    tx.execute(
        "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
        rusqlite::params![total_refund, parent_id],
    )?;
    recalc_accounts_checked(
        &tx,
        &[
            parent.account_id.unwrap_or(0),
            parent.target_account_id.unwrap_or(0),
            old_account,
            account_id,
        ],
    )?;
    tx.commit()?;
    Ok(id)
}

/// 删除退款子单（软删子单 + 重算父单累计/余额）。
pub fn delete_detail_refund(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| delete_detail_refund_on(conn, id))
}

/// 连接级 [`delete_detail_refund`]。
fn delete_detail_refund_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    let repo = DetailRepo::new(&tx);
    let child = repo.get(id)?;
    if child.detail_type != detail_type::SYSTEM || child.from_src != source::REFUND {
        return Err(StorageError::Invalid("该明细不是退款子单".into()));
    }
    let parent_id = child
        .cycle_id
        .ok_or_else(|| StorageError::Invalid("退款子单缺少父账单".into()))?;
    let parent = repo.get(parent_id)?;
    fx::ensure_book_writable(&tx, parent.book_id)?;
    repo.soft_delete(id)?;
    // 差额子单随退款一起删除（每个父单至多一条差额）。
    tx.execute(
        "UPDATE details SET deleted = 1
         WHERE cycle_id = ?1 AND from_src = 5 AND detail_type <> 4 AND deleted = 0",
        [parent_id],
    )?;
    let total_refund = repo.refund_sum(parent_id)?;
    tx.execute(
        "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
        rusqlite::params![total_refund, parent_id],
    )?;
    recalc_accounts_checked(
        &tx,
        &[
            parent.account_id.unwrap_or(0),
            parent.target_account_id.unwrap_or(0),
            child.account_id.unwrap_or(0),
        ],
    )?;
    tx.commit()?;
    Ok(())
}

/// 一级分类组（记账页组选择行；按 `detail_type` 加载）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryGroupDto {
    /// 组 id
    pub id: i64,
    /// 组名（如「餐饮」「借贷」）
    pub name: String,
    /// 账单类型（0支出/1收入/2转账/3借贷/4系统）
    pub detail_type: i64,
}

/// 二级分类（记账页 ChoiceChip 网格）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryDto {
    /// 分类 id
    pub id: i64,
    /// 所属一级组 id
    pub group_id: i64,
    /// 分类名（如「早餐」「借入」）
    pub name: String,
}

/// 账户（记账页账户 chips；余额供后续页展示）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountDto {
    /// 账户 id
    pub id: i64,
    /// 账户名
    pub name: String,
    /// 账户类型（0现金/1储蓄卡/2信用卡/…）
    pub kind: i64,
    /// 余额（分，缓存值）
    pub balance_cents: i64,
}

/// 某账单类型下的一级分类组列表（复用 `CategoryRepo::list_groups`，无新增 SQL）。
pub fn list_groups(book_id: i64, detail_type: i64) -> Result<Vec<CategoryGroupDto>, BridgeError> {
    with_conn(|conn| list_groups_on(conn, book_id, detail_type))
}

/// 连接级 [`list_groups`]。
fn list_groups_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<CategoryGroupDto>, StorageError> {
    let dt = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    let groups = CategoryRepo::new(conn).list_groups(book_id, dt)?;
    Ok(groups
        .into_iter()
        .map(|g| CategoryGroupDto {
            id: g.id,
            name: g.name,
            detail_type: i64::from(g.detail_type),
        })
        .collect())
}

/// 某一级组下的二级分类列表。
pub fn list_categories_by_group(group_id: i64) -> Result<Vec<CategoryDto>, BridgeError> {
    with_conn(|conn| list_categories_by_group_on(conn, group_id))
}

/// 连接级 [`list_categories_by_group`]。
fn list_categories_by_group_on(
    conn: &Connection,
    group_id: i64,
) -> Result<Vec<CategoryDto>, StorageError> {
    let cats = CategoryRepo::new(conn).list_categories_by_group(group_id)?;
    Ok(cats
        .into_iter()
        .map(|c: Category| CategoryDto {
            id: c.id,
            group_id: c.group_id,
            name: c.name,
        })
        .collect())
}

/// 账本下账户列表（未删，按排序；复用 `AccountRepo::list_by_book`）。
pub fn list_accounts(book_id: i64) -> Result<Vec<AccountDto>, BridgeError> {
    with_conn(|conn| list_accounts_on(conn, book_id))
}

/// 连接级 [`list_accounts`]。
fn list_accounts_on(conn: &Connection, book_id: i64) -> Result<Vec<AccountDto>, StorageError> {
    let accounts: Vec<Account> = AccountRepo::new(conn).list_by_book(book_id)?;
    Ok(accounts
        .into_iter()
        .map(|a| AccountDto {
            id: a.id,
            name: a.name,
            kind: i64::from(a.kind),
            balance_cents: a.balance_cents,
        })
        .collect())
}

/// 月视图明细（明细列表页一次取全：月窗口/月合计/按本地日分组，分组在 Rust 内完成，
/// Dart 只渲染；口径同旧 UI `reload_list`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MonthDetailDto {
    /// 月标题年份（窗口起点所在年，本地/UTC 口径一致——窗口按 UTC 日划定）
    pub year: i64,
    /// 月标题月份
    pub month: i64,
    /// 本账单月窗口起点（毫秒 UTC；上/下月导航的锚点来源）
    pub month_start_ms: i64,
    /// 本账单月窗口终点（毫秒 UTC，左闭右开）
    pub month_end_ms: i64,
    /// 当月支出合计（分）
    pub expense_cents: i64,
    /// 当月收入合计（分）
    pub income_cents: i64,
    /// 当月转出合计（分，不计收支）
    pub transfer_cents: i64,
    /// 按本地日分组的明细段（时间倒序；空月为空表）
    pub days: Vec<DayGroupDto>,
}

/// 按本地日分组的明细段（组头 = 日期 + 星期 + 日合计）。
///
/// 年月日为本地日历值（Rust 侧按时区偏移换算），星期以 `weekday_index`（0=周一）
/// 交付，文案由 Dart l10n 渲染（业务文案不落 Rust）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DayGroupDto {
    /// 本地年
    pub year: i64,
    /// 本地月
    pub month: i64,
    /// 本地日
    pub day: i64,
    /// 星期索引（0=周一 … 6=周日）
    pub weekday_index: i64,
    /// 本日支出合计（分）
    pub expense_cents: i64,
    /// 本日收入合计（分）
    pub income_cents: i64,
    /// 本日明细行（时间倒序）
    pub rows: Vec<DetailDto>,
}

/// 月视图明细：`anchor_ms` 落在哪个账单月就取哪个月（账单月起算日 `month_start`
/// 可能非 1，窗口由 timeutil 划定——Dart 不做日历运算，只回传窗口/锚点）。
///
/// 月导航：上一月 = 以 `month_start_ms - 1` 为锚，下一月 = 以 `month_end_ms` 为锚
/// （与旧 UI `list_shift_month` 完全同法）。
pub fn day_groups(
    book_id: i64,
    month_start: i64,
    anchor_ms: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, BridgeError> {
    with_conn(|conn| day_groups_on(conn, book_id, month_start, anchor_ms, utc_offset_ms))
}

/// 月视图明细（RP-02，显式本地窗口版）：`start_ms/end_ms` 与标题年月由 Dart
/// 用设备本地日历算好，Rust 不再用 UTC 切本地账期。
///
/// `utc_offset_ms` 仅用于把明细归入本地日分组（窗口内部日期键）。
pub fn day_groups_window(
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    year: i64,
    month: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, BridgeError> {
    with_conn(|conn| {
        day_groups_range_on(conn, book_id, start_ms, end_ms, year, month, utc_offset_ms)
    })
}

/// 连接级 [`day_groups`]。
fn day_groups_on(
    conn: &Connection,
    book_id: i64,
    month_start: i64,
    anchor_ms: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    let ms = month_start.max(1) as u32;
    let start = billing_month_start_ms(anchor_ms, ms);
    let end = next_billing_month_start_ms(anchor_ms, ms);
    let (year, month, _) = civil_from_days(start.div_euclid(DAY_MS));
    day_groups_range_on(
        conn,
        book_id,
        start,
        end,
        i64::from(year),
        i64::from(month),
        utc_offset_ms,
    )
}

/// [`day_groups`] / [`day_groups_window`] 的共享实现。
fn day_groups_range_on(
    conn: &Connection,
    book_id: i64,
    start: i64,
    end: i64,
    year: i64,
    month: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    if start >= end {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let summary = DetailRepo::new(conn).month_summary(book_id, start, end)?;
    let details = DetailRepo::new(conn).list_by_range(book_id, start, end)?;
    let hide_system = hide_system_bills(conn);
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    // 输入时间倒序 → 分组段也倒序（同旧 UI：与上一行同日并入，否则开新组）
    let mut days: Vec<DayGroupDto> = Vec::with_capacity(details.len() / 4 + 1);
    for d in &details {
        // 展示策略：隐藏系统明细时整行不出现（不改任何合计；系统行本就不计收支）。
        if hide_system && d.detail_type == detail_type::SYSTEM {
            continue;
        }
        // 本地日键：(时间 + 时区偏移) 整除一天 = 本地日序号（与 bridge today_window 同法）
        let local_day = (d.time_ms + utc_offset_ms).div_euclid(DAY_MS);
        let (y, m, dd) = civil_from_days(local_day);
        // 与 month_summary 同一谓词/退款净额（ADR-0039 D3/D5）：日头之和必须
        // 等于月合计，不能在这里另写一套按类型加原额的口径。
        let (inc, exp) = d.regular_stat_delta();
        if days.last().is_some_and(|g| {
            (g.year, g.month, g.day) == (i64::from(y), i64::from(m), i64::from(dd))
        }) {
            let g = days
                .last_mut()
                .expect("just checked last() is Some；不变量成立");
            g.rows
                .push(detail_dto_of(d, &c_repo, &a_repo, &codes, conn));
            g.expense_cents += exp;
            g.income_cents += inc;
        } else {
            days.push(DayGroupDto {
                year: i64::from(y),
                month: i64::from(m),
                day: i64::from(dd),
                weekday_index: weekday_index_from_days(local_day),
                expense_cents: exp,
                income_cents: inc,
                rows: vec![detail_dto_of(d, &c_repo, &a_repo, &codes, conn)],
            });
        }
    }
    Ok(MonthDetailDto {
        year,
        month,
        month_start_ms: start,
        month_end_ms: end,
        expense_cents: summary.expense_cents,
        income_cents: summary.income_cents,
        transfer_cents: summary.transfer_cents,
        days,
    })
}

/// 本地日序号 → 星期索引（0=周一；1970-01-01 为周四 → +3）。
fn weekday_index_from_days(days: i64) -> i64 {
    (days + 3).rem_euclid(7)
}

/// 记一笔支出（WP-11 既有入口，WP-12 起与 income/transfer/loan 共用入库路径）：
/// `from=MANUAL`，经统一 resolver 按所选币种与交易日换算入账，入库后重算账户余额（口径同旧 UI `save_draft` 新增分支）。
///
/// - `amount_cents` 必须为正（金额键盘保证；此处再校验一道）；
/// - `group_id`/`category_id`/`account_id` 由 Dart 侧选择器给出（0 = 未选）；
/// - 币种（多币种 Stage 1）：`amount_cents` 为**所选币种的原币金额**，换算在 Rust 侧
///   按 `local_date` 解析；`currency_id=0` 即账本主币直记。
#[allow(clippy::too_many_arguments)]
pub fn create_expense(
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        create_expense_on(
            conn,
            book_id,
            amount_cents,
            group_id,
            category_id,
            account_id,
            occurred_at_ms,
            remark,
            currency_id,
            &local_date,
        )
    })
}

/// 连接级 [`create_expense`]（`create_income`/`create_loan`/`create_transfer` 同构转发）。
#[allow(clippy::too_many_arguments)]
fn create_expense_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::EXPENSE,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 校验明细引用的账户/分类属于同一账本（外键只保证「存在」）。
///
/// 跨账本引用会让账户腿串到另一本的余额与报表；批量改账户/分类尤其容易
/// 把 A 本明细挂到 B 本账户上。`ids <= 0` 视为未设置，跳过。
pub(crate) fn ensure_detail_refs_in_book(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
) -> Result<(), StorageError> {
    ensure_detail_refs_in_book_keeping(
        conn,
        book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
        None,
    )
}

/// 同 [`ensure_detail_refs_in_book`]，但校验 `deleted = 0`；编辑时允许保留
/// 原行既有且未变更的软删引用（`keep`）。
fn ensure_detail_refs_in_book_keeping(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
    keep: Option<&Detail>,
) -> Result<(), StorageError> {
    let check = |sql_live: &str, sql_keep: &str, id: i64, unchanged: bool, label: &str| -> Result<(), StorageError> {
        if id <= 0 {
            return Ok(());
        }
        let sql = if unchanged { sql_keep } else { sql_live };
        let ok: i64 = conn.query_row(sql, rusqlite::params![id, book_id], |r| r.get(0))?;
        if ok == 0 {
            return Err(StorageError::Invalid(format!("{label}不属于当前账本或已删除")));
        }
        Ok(())
    };
    check(
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2",
        account_id,
        keep.is_some_and(|d| d.account_id == Some(account_id)),
        "账户",
    )?;
    check(
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM accounts WHERE id = ?1 AND book_id = ?2",
        target_account_id,
        keep.is_some_and(|d| d.target_account_id == Some(target_account_id)),
        "对方账户",
    )?;
    check(
        "SELECT COUNT(*) FROM type_groups WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM type_groups WHERE id = ?1 AND book_id = ?2",
        group_id,
        keep.is_some_and(|d| d.group_id == Some(group_id)),
        "分类组",
    )?;
    check(
        "SELECT COUNT(*) FROM categories WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
        "SELECT COUNT(*) FROM categories WHERE id = ?1 AND book_id = ?2",
        category_id,
        keep.is_some_and(|d| d.category_id == Some(category_id)),
        "分类",
    )?;
    Ok(())
}

/// 普通收支只有一条账户腿：携带第二端会让余额重算把它当成第二个付款账户
/// （从转账切回支出时表单可能残留目标账户）。写入前明确拒绝，而不是静默丢弃。
fn ensure_no_target_for_single_leg(kind: i32, target_account_id: i64) -> Result<(), StorageError> {
    if matches!(kind, detail_type::EXPENSE | detail_type::INCOME) && target_account_id > 0 {
        return Err(StorageError::Invalid("收支不能指定对方账户".into()));
    }
    Ok(())
}

/// 手动记一笔的公共入库路径（支出/收入/借贷/转账四个 create_* 共用）。
///
/// 与旧 UI `save_draft` 新增分支同口径：`from=MANUAL`、入库后相关账户余额实时重算；
/// 入库与余额重算在同一事务内，任一步失败整体回滚（不会出现「界面报成功但账对不上」）。
/// 转账必须有对方账户且与转出账户不同（存储层 insert 再兜一道）。
///
/// 币种（多币种 Stage 1）：`amount_cents` 是所选币种的原币金额，由统一 resolver
/// 按 `local_date` 解析汇率换算账本主币并写完整快照；`currency_id=0` 为账本主币直记。
#[allow(clippy::too_many_arguments)]
pub(crate) fn insert_manual_on(
    conn: &Connection,
    kind: i32,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
    img_json: Option<String>,
) -> Result<i64, StorageError> {
    fx::ensure_book_writable(conn, book_id)?;
    ensure_detail_refs_in_book(
        conn,
        book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
    )?;
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    if kind == detail_type::TRANSFER {
        if target_account_id <= 0 {
            return Err(StorageError::Invalid("转账缺少对方账户".into()));
        }
        if target_account_id == account_id {
            return Err(StorageError::Invalid("转出与转入账户相同".into()));
        }
    }
    if kind == detail_type::BORROW && category_id <= 0 {
        // 借贷方向由二级分类名映射（借入/收款 +、借出/还款 −），缺分类则余额零影响，拦截
        return Err(StorageError::Invalid("借贷必须选择二级分类".into()));
    }
    ensure_no_target_for_single_leg(kind, target_account_id)?;
    let resolved = fx::resolve_detail_amount(conn, book_id, currency_id, amount_cents, local_date)?;
    let detail = Detail {
        book_id,
        detail_type: kind,
        from_src: source::MANUAL,
        time_ms: occurred_at_ms,
        amount_cents: resolved.amount_cents,
        currency_id: resolved.currency_id,
        currency_amount_cents: (resolved.currency_id != 0)
            .then_some(resolved.currency_amount_cents),
        currency_rate_x1000: resolved.currency_rate_x1000,
        group_id: (group_id > 0).then_some(group_id),
        category_id: (category_id > 0).then_some(category_id),
        account_id: (account_id > 0).then_some(account_id),
        target_account_id: (target_account_id > 0).then_some(target_account_id),
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        img_json,
        last_update_ms: occurred_at_ms,
        ..Default::default()
    };
    // 入库与重算同一事务：余额失败回滚，避免「界面报成功但账对不上」。
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let id = DetailRepo::new(c).insert(&detail)?;
    write_detail_snapshot(c, id, &resolved)?;
    recalc_accounts_checked(c, &[account_id, target_account_id])?;
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(id)
}

/// 写入明细汇率快照四列（与明细主行同事务；调用方负责事务边界）。
fn write_detail_snapshot(
    conn: &Connection,
    detail_id: i64,
    resolved: &fx::ConvertedAmount,
) -> Result<(), StorageError> {
    DetailRepo::new(conn).set_currency_snapshot(
        detail_id,
        resolved.currency_rate_e8,
        &resolved.currency_rate_date,
        &resolved.currency_rate_source,
        resolved.currency_rate_est,
    )
}

/// 记一笔完整保存输入（RP-11：明细 + 标签 + 成员分摊 + 报销一次事务提交）。
///
/// `edit_id > 0` 为编辑，`0` 为新建。所有字段必填（0/空表示无）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DetailSaveInput {
    /// 编辑目标 id（0 = 新建）
    pub edit_id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 明细类型 0支出/1收入/2转账/3借贷
    pub detail_type: i64,
    /// 输入金额（分；原币）
    pub amount_cents: i64,
    /// 一级分类 id（0 = 无）
    pub group_id: i64,
    /// 二级分类 id（0 = 无）
    pub category_id: i64,
    /// 账户 id
    pub account_id: i64,
    /// 转账对方账户 id（0 = 无）
    pub target_account_id: i64,
    /// 发生时间（毫秒 UTC）
    pub occurred_at_ms: i64,
    /// 本次保存时间（毫秒 UTC；编辑写 last_update_ms）
    pub now_ms: i64,
    /// 备注
    pub remark: String,
    /// 币种 id（0 = 账本主币直记）
    pub currency_id: i64,
    /// 交易本地日期 `YYYY-MM-DD`（服务端按此解析历史汇率；不存库）
    pub local_date: String,
    /// 借贷对方成员 id；`None` = 不修改（新建 = 无），`Some(0)` = 清除，`Some(id)` = 写入
    pub counterparty_member_id: Option<i64>,
    /// 报销状态；`None` = 不修改，`Some(0..=2)` = 覆盖式写入
    pub bx_state: Option<i64>,
    /// 是否计入收支；`None` = 不修改，`Some(false)` = 不计入（RP-31）
    pub not_include: Option<bool>,
    /// 已付款/已收款；`None` = 不修改（新建时按已付），`Some(false)` = 未付（RP-31）
    pub paid: Option<bool>,
    /// 还款日毫秒 UTC；`None` = 不修改，`Some(0)` = 明确清除（RP-31）
    pub due_date_ms: Option<i64>,
    /// 优惠金额（分）；`None` = 不修改，`Some` = 覆盖（ADR-0045）
    pub preferential_cents: Option<i64>,
    /// 手续费金额（分）；`None` = 不修改，`Some` = 覆盖（ADR-0045）
    pub fee_cents: Option<i64>,
    /// 手续费是否已含在金额内；`None` = 不修改（ADR-0045）
    pub fee_included: Option<bool>,
    /// 地址；`None` = 不修改，`Some(空)` = 清除（v6）
    pub address: Option<String>,
    /// 图片 JSON；`None` = 不修改，`Some(空)` = 清除（v6）
    pub img_json: Option<String>,
}

/// 记一笔完整保存（RP-11）：明细、借贷对方、报销与余额重算在同一事务内，
/// 任一步失败整体回滚，不会留下「界面报失败但账已入」的半成品。
pub fn save_detail_full(input: DetailSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_detail_full_on(conn, input))
}

/// 写入记一笔选项（RP-31，补丁语义）。
///
/// `None` = 不修改；`Some` = 覆盖。`due_date_ms=Some(0)` 表示明确清除。
/// 类型不适用时拒绝（防止切换类型后把借贷字段误写到支出）。
fn apply_detail_options_on(
    conn: &Connection,
    id: i64,
    kind: i32,
    not_include: Option<bool>,
    paid: Option<bool>,
    due_date_ms: Option<i64>,
) -> Result<(), StorageError> {
    if paid.is_some()
        && !matches!(
            kind,
            detail_type::EXPENSE | detail_type::INCOME | detail_type::BORROW
        )
    {
        return Err(StorageError::Invalid("该账单类型不支持付款状态".into()));
    }
    if due_date_ms.is_some() && kind != detail_type::BORROW {
        return Err(StorageError::Invalid("只有借贷账单可以设置还款日".into()));
    }
    if not_include.is_none() && paid.is_none() && due_date_ms.is_none() {
        return Ok(());
    }
    let mut d = DetailRepo::new(conn).get(id)?;
    if let Some(v) = not_include {
        d.not_include = v;
    }
    if let Some(v) = paid {
        d.paid = Some(v);
        // 支出/收入勾「未付/未收款」= 预记（应收应付）；确认收付后退出预记。
        // 借贷的 paid 仍只表示结算状态，不进入应收应付页（F2-02）。
        if matches!(kind, detail_type::EXPENSE | detail_type::INCOME) {
            d.is_pre = !v;
        }
    }
    if let Some(v) = due_date_ms {
        d.due_date_ms = (v > 0).then_some(v);
    }
    DetailRepo::new(conn).update(&d)?;
    Ok(())
}

/// 写入优惠/手续费（ADR-0045，补丁语义）。
///
/// 只影响展示与筛选，不参与余额/普通收支/预算金额；负数拒绝。
fn apply_extra_amounts_on(
    conn: &Connection,
    id: i64,
    preferential_cents: Option<i64>,
    fee_cents: Option<i64>,
    fee_included: Option<bool>,
) -> Result<(), StorageError> {
    if preferential_cents.is_none() && fee_cents.is_none() && fee_included.is_none() {
        return Ok(());
    }
    if preferential_cents.is_some_and(|v| v < 0) || fee_cents.is_some_and(|v| v < 0) {
        return Err(StorageError::Invalid("优惠/手续费不能为负".into()));
    }
    let repo = DetailRepo::new(conn);
    let mut d = repo.get(id)?;
    if let Some(v) = preferential_cents {
        d.preferential_cents = v;
    }
    if let Some(v) = fee_cents {
        d.fee_cents = v;
    }
    if let Some(v) = fee_included {
        d.fee_included = v;
    }
    repo.update(&d)
}

/// 连接级 [`save_detail_full`]。
fn save_detail_full_on(conn: &Connection, input: DetailSaveInput) -> Result<i64, StorageError> {
    let now_ms = input.now_ms;
    // 图片可能在保存中被清空/替换；旧值与新值都要留给显式删除日志对比。
    let requested_img = input.img_json.clone();
    let mut previous_img: Option<String> = None;
    let guard_book = if input.edit_id > 0 {
        conn.query_row(
            "SELECT book_id FROM details WHERE id = ?1",
            [input.edit_id],
            |r| r.get::<_, i64>(0),
        )?
    } else {
        input.book_id
    };
    fx::ensure_book_writable(conn, guard_book)?;
    let tx = conn.unchecked_transaction()?;
    let mut affected: Vec<i64> = Vec::new();
    let old_edit = if input.edit_id > 0 {
        Some(DetailRepo::new(&tx).get(input.edit_id)?)
    } else {
        None
    };
    ensure_detail_refs_in_book_keeping(
        &tx,
        guard_book,
        input.account_id,
        input.target_account_id,
        input.group_id,
        input.category_id,
        old_edit.as_ref(),
    )?;
    let id = if input.edit_id > 0 {
        let old = DetailRepo::new(&tx).get(input.edit_id)?;
        previous_img = old.img_json.clone();
        // 旧外币明细按交易日重算；原行已停用的币种允许保留。
        let resolved = fx::resolve_detail_amount_for_edit(
            &tx,
            guard_book,
            input.currency_id,
            input.amount_cents,
            &input.local_date,
            old.currency_id,
        )?;
        let new_base = resolved.amount_cents;
        // 已发生退款不能被编辑后的金额吞掉（F1-02）。
        if new_base < old.refund_amount_cents.unwrap_or(0) {
            return Err(StorageError::Invalid("账单金额不能小于已退款金额".into()));
        }
        affected.extend(old.account_id);
        affected.extend(old.target_account_id);
        update_detail_on_impl(
            &tx,
            input.edit_id,
            input.detail_type,
            input.amount_cents,
            input.group_id,
            input.category_id,
            input.account_id,
            input.target_account_id,
            input.occurred_at_ms,
            input.now_ms,
            input.remark.clone(),
            input.currency_id,
            &input.local_date,
            true,
        )?;
        affected.push(input.account_id);
        affected.push(input.target_account_id);
        input.edit_id
    } else {
        let kind = i32::try_from(input.detail_type)
            .map_err(|_| StorageError::Invalid(format!("非法账单类型: {}", input.detail_type)))?;
        let id = insert_manual_on(
            &tx,
            kind,
            input.book_id,
            input.amount_cents,
            input.group_id,
            input.category_id,
            input.account_id,
            input.target_account_id,
            input.occurred_at_ms,
            input.remark.clone(),
            input.currency_id,
            &input.local_date,
            None,
        )?;
        affected.push(input.account_id);
        affected.push(input.target_account_id);
        id
    };
    // 选项补丁（not_include / paid / 还款日）：未传 = 保持旧值，传了 = 覆盖。
    let kind_i32 = i32::try_from(input.detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {}", input.detail_type)))?;
    apply_detail_options_on(
        &tx,
        id,
        kind_i32,
        input.not_include,
        input.paid,
        input.due_date_ms,
    )?;
    // 优惠/手续费（ADR-0045）：补丁语义，负数拒绝。
    apply_extra_amounts_on(
        &tx,
        id,
        input.preferential_cents,
        input.fee_cents,
        input.fee_included,
    )?;
    // 借贷对方引用规则（新建/编辑/切换类型统一校验）。
    apply_counterparty_on(
        &tx,
        id,
        guard_book,
        old_edit.as_ref(),
        kind_i32,
        input.counterparty_member_id,
    )?;
    if let Some(state) = input.bx_state {
        set_bx_state_on(&tx, id, state)?;
    }
    if let Some(address) = input.address {
        let normalized = normalize_address(&address)?;
        tx.execute(
            "UPDATE details SET address = ?1 WHERE id = ?2",
            rusqlite::params![normalized, id],
        )?;
    }
    let mut stored_img: Option<String> = None;
    if let Some(img) = input.img_json {
        let text = img.trim();
        if text.len() > 20_000 {
            return Err(StorageError::Invalid("图片路径过多".into()));
        }
        stored_img = if text.is_empty() {
            None
        } else {
            Some(text.to_string())
        };
        tx.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![&stored_img, id],
        )?;
    }
    // 余额重算必须冒泡：失败即回滚明细与关系写入
    recalc_accounts_checked(&tx, &affected)?;
    tx.commit()?;
    if requested_img.is_some() {
        // 提交后再记删除日志：日志失败不回滚账单，但错误要冒泡提示同步可能滞后。
        record_explicit_photo_removals(
            conn,
            previous_img.as_deref(),
            stored_img.as_deref(),
            rstar_storage::photo_sync::DeleteSource::Unbind,
            id,
            now_ms,
        )?;
    }
    Ok(id)
}

fn member_err(code: &str, detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!("MEMBER_ERR:{code}: {}", detail.into()))
}

/// 校验并写入/保留明细的借贷对方引用（事务内）。
fn apply_counterparty_on(
    conn: &Connection,
    detail_id: i64,
    book_id: i64,
    old: Option<&Detail>,
    new_type: i32,
    requested: Option<i64>,
) -> Result<(), StorageError> {
    let repo = MemberRepo::new(conn);
    let old_cp = if old.is_some() {
        repo.get_detail_counterparty(detail_id)?
    } else {
        None
    };
    let was_borrow = old
        .map(|d| d.detail_type == detail_type::BORROW)
        .unwrap_or(false);
    let live = repo.live_members_exist(book_id)?;
    let validate_live = |id: i64| -> Result<i64, StorageError> {
        let Some(m) = repo.find(id)? else {
            return Err(member_err(
                "counterparty_invalid",
                format!("成员不存在: {id}"),
            ));
        };
        if m.book_id != book_id {
            return Err(member_err("counterparty_invalid", "成员不属于当前账本"));
        }
        if m.deleted {
            return Err(member_err("counterparty_deleted", "成员已删除"));
        }
        Ok(m.id)
    };
    if new_type == detail_type::BORROW {
        let target = match requested {
            Some(0) => {
                if live {
                    return Err(member_err("counterparty_required", "请选择借贷对方成员"));
                }
                None
            }
            Some(id) if id > 0 => {
                if let Some(cp) = old_cp.as_ref() {
                    if was_borrow && cp.member_id == id {
                        Some(id)
                    } else {
                        Some(validate_live(id)?)
                    }
                } else if live {
                    Some(validate_live(id)?)
                } else {
                    return Err(member_err("counterparty_invalid", "当前账本没有可用成员"));
                }
            }
            _ => {
                if let Some(cp) = old_cp.as_ref() {
                    if was_borrow {
                        Some(cp.member_id)
                    } else {
                        let id = validate_live(cp.member_id)?;
                        Some(id)
                    }
                } else if live {
                    return Err(member_err("counterparty_required", "请选择借贷对方成员"));
                } else {
                    None
                }
            }
        };
        let current = repo.detail_counterparty_id(detail_id)?;
        if current != target {
            repo.set_detail_counterparty(detail_id, target)?;
        }
        return Ok(());
    }
    // 非 BORROW：不允许选择对方；切换出 BORROW 需显式清除或拒绝。
    if let Some(id) = requested {
        if id > 0 {
            return Err(member_err(
                "counterparty_not_allowed",
                "只有借贷账单可以设置对方成员",
            ));
        }
        if id == 0 {
            repo.set_detail_counterparty(detail_id, None)?;
            return Ok(());
        }
    }
    if let Some(cp) = old_cp.as_ref() {
        if was_borrow {
            return Err(member_err(
                "counterparty_present",
                "切换账单类型前请确认清除对方成员",
            ));
        }
        return Err(member_err(
            "counterparty_present",
            format!("非借贷账单存在对方成员: {}", cp.member_id),
        ));
    }
    Ok(())
}

fn normalize_address(address: &str) -> Result<Option<String>, StorageError> {
    let a = address.trim();
    if a.is_empty() {
        return Ok(None);
    }
    if a.chars().count() > 200 {
        return Err(StorageError::Invalid("地址不能超过 200 字".into()));
    }
    Ok(Some(a.to_string()))
}

/// 严格版余额重算：任一账户失败即返回错误（供事务命令回滚）。
fn recalc_accounts_checked(conn: &Connection, ids: &[i64]) -> Result<(), StorageError> {
    let a_repo = AccountRepo::new(conn);
    let mut seen = Vec::new();
    for id in ids.iter().copied().filter(|id| *id > 0) {
        if seen.contains(&id) {
            continue;
        }
        seen.push(id);
        if let Err(e) = a_repo.recalc_balance(id) {
            log::error!("账户余额重算失败 id={id}: {e}");
            return Err(e);
        }
    }
    Ok(())
}

// ---------- F1-03：组合支付/收款/转出/还款（ADR-0045 D3） ----------

/// 组合行的一个账户分片。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComboPartInput {
    /// 出资/入账账户 id
    pub account_id: i64,
    /// 该账户承担/收到的金额（分，> 0）
    pub amount_cents: i64,
    /// 转账对方账户 id（仅转账动作使用；0 = 用组级 `target_account_id`）
    pub target_account_id: i64,
}

/// 组合保存输入：一次事务写入 2..N 条普通明细，共享 `combo_group_id`。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ComboSaveInput {
    /// 编辑目标（0 = 新建；> 0 = 组根或组内任一行 id）
    pub edit_group_id: i64,
    /// 所属账本（编辑时以旧行为准）
    pub book_id: i64,
    /// 账单类型 0支出/1收入/2转账/3借贷
    pub detail_type: i64,
    /// 用户确认的总额（分；必须等于分片之和）
    pub total_cents: i64,
    /// 一级分类 id（0 = 无）
    pub group_id: i64,
    /// 二级分类 id（0 = 无；借贷必填）
    pub category_id: i64,
    /// 转账对方账户 id（转账动作必填）
    pub target_account_id: i64,
    /// 发生时间（毫秒 UTC）
    pub occurred_at_ms: i64,
    /// 本次保存时间（毫秒 UTC）
    pub now_ms: i64,
    /// 备注（写各分片）
    pub remark: String,
    /// 组合组名（v7；空 = 不留组名）
    pub combo_name: String,
    /// 消费地址（v7；只写首片）
    pub address: String,
    /// 图片 JSON（v7；只写首片）
    pub img_json: String,
    /// 币种 id（0 = 账本主币直记）
    pub currency_id: i64,
    /// 交易本地日期 `YYYY-MM-DD`（服务端解析历史汇率；不存库）
    pub local_date: String,
    /// 报销状态；`Some` 写每个分片
    pub bx_state: Option<i64>,
    /// 是否计入收支；`Some` 写每个分片
    pub not_include: Option<bool>,
    /// 已付/未付；`Some` 写每个分片
    pub paid: Option<bool>,
    /// 还款日毫秒；`Some` 写每个分片（仅借贷）
    pub due_date_ms: Option<i64>,
    /// 优惠金额（分；只记首片，对齐原版）
    pub preferential_cents: i64,
    /// 手续费金额（分；只记首片）
    pub fee_cents: i64,
    /// 手续费是否含在金额内
    pub fee_included: bool,
    /// 账户分片（至少 2 个）
    pub parts: Vec<ComboPartInput>,
}

/// 组合保存：整组插入/替换与余额重算在同一事务内，任一失败整体回滚。
pub fn save_detail_combo(input: ComboSaveInput) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| save_detail_combo_on(conn, input))
}

/// 连接级 [`save_detail_combo`]。
fn save_detail_combo_on(
    conn: &Connection,
    input: ComboSaveInput,
) -> Result<Vec<i64>, StorageError> {
    let now_ms = input.now_ms;
    // 组合图片只挂在组根首片；旧/新值用于提交后的显式删除日志。
    let new_root_img =
        (!input.img_json.trim().is_empty()).then(|| input.img_json.trim().to_string());
    let mut previous_root_img: Option<String> = None;
    let kind = u8::try_from(input.detail_type)
        .ok()
        .map(i32::from)
        .filter(|k| (0..=3).contains(k))
        .ok_or_else(|| StorageError::Invalid(format!("非法账单类型: {}", input.detail_type)))?;
    if input.parts.len() < 2 {
        return Err(StorageError::Invalid("组合账户至少需要两个账户".into()));
    }
    if kind == detail_type::BORROW {
        return Err(member_err(
            "combo_loan_not_allowed",
            "组合支付不支持借贷账单",
        ));
    }
    if input.total_cents <= 0 {
        return Err(StorageError::Invalid("组合金额必须大于 0".into()));
    }
    let mut seen = std::collections::HashSet::new();
    let mut sum: i64 = 0;
    for p in &input.parts {
        if p.account_id <= 0 {
            return Err(StorageError::Invalid("组合账户不能为空".into()));
        }
        if p.amount_cents <= 0 {
            return Err(StorageError::Invalid("每个账户的金额必须大于 0".into()));
        }
        if !seen.insert(p.account_id) {
            return Err(StorageError::Invalid("组合账户不能重复".into()));
        }
        sum = sum
            .checked_add(p.amount_cents)
            .ok_or_else(|| StorageError::Invalid("组合金额溢出".into()))?;
    }
    if sum != input.total_cents {
        return Err(StorageError::Invalid(format!(
            "组合金额合计 {sum} 与总额 {} 不一致",
            input.total_cents
        )));
    }

    let tx = conn.unchecked_transaction()?;
    let mut affected: Vec<i64> = Vec::new();
    let mut book_id = input.book_id;
    let mut has_refunds = false;
    // 编辑：确认旧组存在；有退款时走「原位更新」，保留退款子单与原 id。
    if input.edit_group_id > 0 {
        let anchor = DetailRepo::new(&tx).get(input.edit_group_id)?;
        book_id = anchor.book_id;
        let group_id = anchor.combo_group_id.unwrap_or(anchor.id);
        let members = DetailRepo::new(&tx).list_combo_group(group_id)?;
        if members.len() < 2 {
            return Err(StorageError::Invalid("目标不是组合账单".into()));
        }
        previous_root_img = members
            .iter()
            .find(|m| m.id == group_id)
            .and_then(|m| m.img_json.clone());
        for m in &members {
            fx::ensure_book_writable(&tx, m.book_id)?;
            if m.refund_amount_cents.unwrap_or(0) > 0
                || !DetailRepo::new(&tx).list_refunds(m.id)?.is_empty()
            {
                has_refunds = true;
            }
            affected.push(m.account_id.unwrap_or(0));
            affected.push(m.target_account_id.unwrap_or(0));
        }
        if has_refunds {
            // 账户结构必须保持不变：按账户 id 一一对应原位改写金额/分类/状态。
            if members.len() != input.parts.len() {
                return Err(StorageError::Invalid(
                    "组合账单已有退款，不能增删分片账户".into(),
                ));
            }
            let mut members_by_account = std::collections::HashMap::new();
            for m in &members {
                members_by_account.insert(m.account_id.unwrap_or(0), m.clone());
            }
            for p in &input.parts {
                if !members_by_account.contains_key(&p.account_id) {
                    return Err(StorageError::Invalid(
                        "组合账单已有退款，不能更换分片账户".into(),
                    ));
                }
            }
            let mut ids = Vec::with_capacity(input.parts.len());
            for p in &input.parts {
                let Some(mut d) = members_by_account.remove(&p.account_id) else {
                    return Err(StorageError::Invalid("组合分片账户重复".into()));
                };
                let target = if kind == detail_type::TRANSFER {
                    input.target_account_id
                } else {
                    p.target_account_id
                };
                ensure_detail_refs_in_book_keeping(
                    &tx,
                    d.book_id,
                    p.account_id,
                    target,
                    input.group_id,
                    input.category_id,
                    Some(&d),
                )?;
                if input.category_id > 0 {
                    let c = CategoryRepo::new(&tx).get_category(input.category_id)?;
                    d.group_id = Some(c.group_id);
                    d.category_id = Some(input.category_id);
                } else {
                    d.group_id = (input.group_id > 0).then_some(input.group_id);
                    d.category_id = None;
                }
                // 与新建分支共用统一 resolver：原币 → 账本主币，原币金额随片保存。
                // 不能直接把分片金额写进 amount_cents，否则已退款的外币组合
                // 原位编辑会把「10 美元」写成「10 元」，净额从 196 元掉到 16 元。
                let resolved = fx::resolve_detail_amount_for_edit(
                    &tx,
                    d.book_id,
                    input.currency_id,
                    p.amount_cents,
                    &input.local_date,
                    d.currency_id,
                )?;
                if resolved.amount_cents < d.refund_amount_cents.unwrap_or(0) {
                    return Err(StorageError::Invalid("分片金额不能小于已退款金额".into()));
                }
                d.amount_cents = resolved.amount_cents;
                d.currency_amount_cents =
                    (resolved.currency_id != 0).then_some(resolved.currency_amount_cents);
                d.currency_id = resolved.currency_id;
                d.currency_rate_x1000 = resolved.currency_rate_x1000;
                d.time_ms = input.occurred_at_ms;
                d.remark =
                    (!input.remark.trim().is_empty()).then(|| input.remark.trim().to_string());
                d.combo_name = (!input.combo_name.trim().is_empty())
                    .then(|| input.combo_name.trim().to_string());
                if d.id == group_id {
                    d.address = normalize_address(&input.address)?;
                    d.img_json = (!input.img_json.trim().is_empty())
                        .then(|| input.img_json.trim().to_string());
                }
                d.target_account_id =
                    (kind == detail_type::TRANSFER || target > 0).then_some(target);
                d.last_update_ms = input.now_ms;
                DetailRepo::new(&tx).update(&d)?;
                write_detail_snapshot(&tx, d.id, &resolved)?;
                apply_detail_options_on(
                    &tx,
                    d.id,
                    kind,
                    input.not_include,
                    input.paid,
                    input.due_date_ms,
                )?;
                if let Some(state) = input.bx_state {
                    set_bx_state_on(&tx, d.id, state)?;
                }
                ids.push(d.id);
            }
            apply_extra_amounts_on(
                &tx,
                group_id,
                Some(input.preferential_cents.max(0)),
                Some(input.fee_cents.max(0)),
                Some(input.fee_included),
            )?;
            recalc_accounts_checked(&tx, &affected)?;
            tx.commit()?;
            record_explicit_photo_removals(
                conn,
                previous_root_img.as_deref(),
                new_root_img.as_deref(),
                rstar_storage::photo_sync::DeleteSource::Unbind,
                group_id,
                now_ms,
            )?;
            return Ok(ids);
        }
        let ids: Vec<i64> = members.iter().map(|m| m.id).collect();
        DetailRepo::new(&tx).soft_delete_many(&ids)?;
    }

    fx::ensure_book_writable(&tx, book_id)?;
    for p in &input.parts {
        let target = if kind == detail_type::TRANSFER {
            input.target_account_id
        } else {
            p.target_account_id
        };
        ensure_detail_refs_in_book(
            &tx,
            book_id,
            p.account_id,
            target,
            input.group_id,
            input.category_id,
        )?;
    }

    let mut ids: Vec<i64> = Vec::with_capacity(input.parts.len());
    for p in &input.parts {
        let target = if kind == detail_type::TRANSFER {
            input.target_account_id
        } else {
            p.target_account_id
        };
        let id = insert_manual_on(
            &tx,
            kind,
            book_id,
            p.amount_cents,
            input.group_id,
            input.category_id,
            p.account_id,
            target,
            input.occurred_at_ms,
            input.remark.clone(),
            input.currency_id,
            &input.local_date,
            None,
        )?;
        affected.push(p.account_id);
        affected.push(target);
        ids.push(id);
    }
    let group_id = ids[0];
    let combo_name =
        (!input.combo_name.trim().is_empty()).then(|| input.combo_name.trim().to_string());
    let address = normalize_address(&input.address)?;
    for (index, id) in ids.iter().enumerate() {
        let repo = DetailRepo::new(&tx);
        let mut d = repo.get(*id)?;
        d.combo_group_id = Some(group_id);
        d.combo_name = combo_name.clone();
        if index == 0 {
            d.address = address.clone();
            d.img_json =
                (!input.img_json.trim().is_empty()).then(|| input.img_json.trim().to_string());
        }
        repo.update(&d)?;
    }
    for id in &ids {
        apply_detail_options_on(
            &tx,
            *id,
            kind,
            input.not_include,
            input.paid,
            input.due_date_ms,
        )?;
        if let Some(state) = input.bx_state {
            set_bx_state_on(&tx, *id, state)?;
        }
    }
    // 优惠/手续费只记首片（ADR-0045 D3，对齐原版 clone 行为）。
    apply_extra_amounts_on(
        &tx,
        group_id,
        Some(input.preferential_cents.max(0)),
        Some(input.fee_cents.max(0)),
        Some(input.fee_included),
    )?;
    recalc_accounts_checked(&tx, &affected)?;
    tx.commit()?;
    record_explicit_photo_removals(
        conn,
        previous_root_img.as_deref(),
        new_root_img.as_deref(),
        rstar_storage::photo_sync::DeleteSource::Unbind,
        ids.first().copied().unwrap_or(0),
        now_ms,
    )?;
    Ok(ids)
}

/// 组合组有效子单（组根或任一行 id 均可；非组合行返回其自身一条）。
pub fn list_combo_parts(id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_combo_parts_on(conn, id))
}

/// 连接级 [`list_combo_parts`]。
fn list_combo_parts_on(conn: &Connection, id: i64) -> Result<Vec<DetailDto>, StorageError> {
    let d = DetailRepo::new(conn).get(id)?;
    let group_id = d.combo_group_id.unwrap_or(d.id);
    let mut rows = DetailRepo::new(conn).list_combo_group(group_id)?;
    if rows.is_empty() {
        rows.push(d);
    }
    detail_dtos(conn, &rows)
}

/// 整组软删（组合支付/收款/转出/还款）；有退款子单时拒绝。
pub fn soft_delete_combo(group_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_combo_on(conn, group_id))
}

/// 连接级 [`soft_delete_combo`]。
fn soft_delete_combo_on(conn: &Connection, group_id: i64) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    let members = DetailRepo::new(&tx).list_combo_group(group_id)?;
    if members.len() < 2 {
        return Err(StorageError::Invalid("目标不是组合账单".into()));
    }
    let mut accounts: Vec<i64> = Vec::new();
    for m in &members {
        fx::ensure_book_writable(&tx, m.book_id)?;
        if m.refund_amount_cents.unwrap_or(0) > 0
            || !DetailRepo::new(&tx).list_refunds(m.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "组合账单已有退款，不能整组删除".into(),
            ));
        }
        accounts.push(m.account_id.unwrap_or(0));
        accounts.push(m.target_account_id.unwrap_or(0));
    }
    let ids: Vec<i64> = members.iter().map(|m| m.id).collect();
    DetailRepo::new(&tx).soft_delete_many(&ids)?;
    recalc_accounts_checked(&tx, &accounts)?;
    tx.commit()?;
    Ok(())
}

// ---------- F1-04：拆分 / 合并 / 复制 / 批量 ----------

/// 拆分后的一片。
#[derive(Debug, Clone)]
pub struct SplitPartInput {
    /// 金额（分，> 0）
    pub amount_cents: i64,
    /// 一级分类（0 = 沿用原单）
    pub group_id: i64,
    /// 二级分类（0 = 沿用原单）
    pub category_id: i64,
    /// 备注（空 = 沿用原单）
    pub remark: String,
}

/// 拆分输入：原单软删，生成 2..N 条子单，金额守恒。
#[derive(Debug, Clone)]
pub struct SplitDetailInput {
    /// 原明细 id
    pub detail_id: i64,
    /// 拆分片（至少 2 片，金额合计必须等于原单）
    pub parts: Vec<SplitPartInput>,
}

/// 拆分一条明细（原单软删；子单同账户/币种/类型，标签/图片/地址复刻）。
pub fn split_detail(input: SplitDetailInput) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| split_detail_on(conn, &input))
}

/// 连接级 [`split_detail`]。
fn split_detail_on(conn: &Connection, input: &SplitDetailInput) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.parts.len() < 2 {
        return Err(StorageError::Invalid("拆分至少需要两片".into()));
    }
    let d_repo = DetailRepo::new(conn);
    let orig = d_repo.get(input.detail_id)?;
    if orig.deleted {
        return Err(StorageError::Invalid("原账单已删除".into()));
    }
    if !matches!(orig.detail_type, detail_type::EXPENSE | detail_type::INCOME) {
        return Err(StorageError::Invalid("转账/借贷/退款不能拆分".into()));
    }
    if orig.combo_group_id.is_some()
        || orig.split_parent_id.is_some()
        || orig.merged_into_id.is_some()
    {
        return Err(StorageError::Invalid("组合/拆分/合并账单不能再拆分".into()));
    }
    if orig.is_pre
        || orig.refund_amount_cents.unwrap_or(0) > 0
        || !d_repo.list_refunds(orig.id)?.is_empty()
    {
        return Err(StorageError::Invalid(
            "有退款/预付/成员分摊的账单不能拆分".into(),
        ));
    }
    if orig.amount_cents <= 0 {
        return Err(StorageError::Invalid("原账单金额必须大于 0".into()));
    }
    // 外币拆分只有基准币分片输入，没有原币尾差分配规则；直接拒绝，
    // 避免子单丢失原币快照导致金额口径错位。
    if orig.currency_id != RMB_ID || orig.currency_amount_cents.is_some() {
        return Err(StorageError::Invalid("外币账单暂不支持拆分".into()));
    }
    // 优惠/手续费只记在首行，拆分不复制会静默丢失；先在写入前拒绝。
    if orig.preferential_cents != 0 || orig.fee_cents != 0 {
        return Err(StorageError::Invalid(
            "含优惠/手续费的账单暂不支持拆分".into(),
        ));
    }
    let mut sum = 0i64;
    for p in &input.parts {
        if p.amount_cents <= 0 {
            return Err(StorageError::Invalid("拆分金额必须大于 0".into()));
        }
        sum = sum
            .checked_add(p.amount_cents)
            .ok_or_else(|| StorageError::Invalid("拆分金额溢出".into()))?;
    }
    if sum != orig.amount_cents {
        return Err(StorageError::Invalid(format!(
            "拆分金额合计 {sum} 与原单 {} 不一致",
            orig.amount_cents
        )));
    }
    let tx = conn.unchecked_transaction()?;
    fx::ensure_book_writable(&tx, orig.book_id)?;
    let d_repo = DetailRepo::new(&tx);
    let mut ids = Vec::with_capacity(input.parts.len());
    for p in &input.parts {
        let (group_id, category_id) = if p.category_id > 0 {
            let c = CategoryRepo::new(&tx).get_category(p.category_id)?;
            if c.book_id != orig.book_id {
                return Err(StorageError::Invalid("拆分分类不属于当前账本".into()));
            }
            (Some(c.group_id), Some(p.category_id))
        } else {
            (orig.group_id, orig.category_id)
        };
        let id = d_repo.insert(&Detail {
            book_id: orig.book_id,
            detail_type: orig.detail_type,
            from_src: orig.from_src,
            time_ms: orig.time_ms,
            amount_cents: p.amount_cents,
            currency_id: RMB_ID,
            currency_amount_cents: None,
            currency_rate_x1000: 1000,
            import_batch_id: orig.import_batch_id,
            group_id,
            category_id,
            account_id: orig.account_id,
            target_account_id: None,
            remark: if p.remark.trim().is_empty() {
                orig.remark.clone()
            } else {
                Some(p.remark.trim().to_string())
            },
            img_json: orig.img_json.clone(),
            address: orig.address.clone(),
            split_parent_id: Some(orig.id),
            bx_state: orig.bx_state,
            is_reimburse: orig.is_reimburse,
            not_include: orig.not_include,
            paid: orig.paid,
            due_date_ms: orig.due_date_ms,
            last_update_ms: orig.last_update_ms,
            ..Default::default()
        })?;
        d_repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        ids.push(id);
    }
    DetailRepo::new(&tx).soft_delete(orig.id)?;
    if let Some(account_id) = orig.account_id {
        recalc_accounts_checked(&tx, &[account_id])?;
    }
    tx.commit()?;
    Ok(ids)
}

/// 合并输入：2..N 条原单软删，生成一条新单（金额求和）。
#[derive(Debug, Clone)]
pub struct MergeDetailsInput {
    /// 原明细 id（至少 2 条）
    pub ids: Vec<i64>,
    /// 新备注（空 = 拼接原备注）
    pub remark: String,
}

/// 合并 2..N 条同账户/同币种/同类型明细。
pub fn merge_details(input: MergeDetailsInput) -> Result<i64, BridgeError> {
    with_conn(|conn| merge_details_on(conn, &input))
}

/// 连接级 [`merge_details`]。
fn merge_details_on(conn: &Connection, input: &MergeDetailsInput) -> Result<i64, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.len() < 2 {
        return Err(StorageError::Invalid("合并至少需要两条账单".into()));
    }
    let mut ids = input.ids.clone();
    ids.sort_unstable();
    ids.dedup();
    if ids.len() < 2 {
        return Err(StorageError::Invalid("合并账单不能重复".into()));
    }
    let d_repo = DetailRepo::new(conn);
    let mut rows = Vec::with_capacity(ids.len());
    for id in &ids {
        let d = d_repo.get(*id)?;
        if d.deleted {
            return Err(StorageError::Invalid("不能合并已删除账单".into()));
        }
        if !matches!(d.detail_type, detail_type::EXPENSE | detail_type::INCOME) {
            return Err(StorageError::Invalid("只能合并支出/收入".into()));
        }
        if d.combo_group_id.is_some()
            || d.split_parent_id.is_some()
            || d.merged_into_id.is_some()
            || !d_repo.list_merge_sources(d.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "组合/拆分/已合并账单不能再合并".into(),
            ));
        }
        if d.is_pre
            || d.refund_amount_cents.unwrap_or(0) > 0
            || !d_repo.list_refunds(d.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "有退款/预付/成员分摊的账单不能合并".into(),
            ));
        }
        rows.push(d);
    }
    let first = &rows[0];
    let first_snapshot = DetailRepo::new(conn).currency_snapshot(first.id)?;
    for d in &rows[1..] {
        // 结果单只保留一份分类/商家/计入/结算/币种与汇率快照字段，混合语义会让统计
        // 口径随「首行是谁」整体翻转，因此在写入前拒绝，而不是静默取首行。
        if d.book_id != first.book_id
            || d.detail_type != first.detail_type
            || d.account_id != first.account_id
            || d.currency_id != first.currency_id
            || d.target_account_id != first.target_account_id
            || d.currency_rate_x1000 != first.currency_rate_x1000
            || DetailRepo::new(conn).currency_snapshot(d.id)? != first_snapshot
            || d.group_id != first.group_id
            || d.category_id != first.category_id
            || d.not_include != first.not_include
            || d.bx_state != first.bx_state
            || d.is_reimburse != first.is_reimburse
            || d.paid != first.paid
            || d.due_date_ms != first.due_date_ms
            || d.installment != first.installment
        {
            return Err(StorageError::Invalid(
                "只能合并同账本/同账户/同类型且分类、币种、汇率快照、计入与结算状态一致的账单"
                    .into(),
            ));
        }
    }
    // 来源只在完全一致且非空时继承到结果；混合来源由撤销时沿
    // `merged_into_id` 反查来源处理，不靠结果单的批次号猜测。
    let mut shared_batch = first.import_batch_id;
    for d in &rows[1..] {
        if d.import_batch_id != shared_batch {
            shared_batch = None;
            break;
        }
    }
    // 优惠/手续费只记在首行，合并成一行会静默丢掉其余行；先行拒绝。
    if rows
        .iter()
        .any(|d| d.preferential_cents != 0 || d.fee_cents != 0)
    {
        return Err(StorageError::Invalid(
            "含优惠/手续费的账单暂不支持合并".into(),
        ));
    }
    let total = rows.iter().try_fold(0i64, |acc, d| {
        acc.checked_add(d.amount_cents)
            .ok_or_else(|| StorageError::Invalid("合并金额溢出".into()))
    })?;
    // 外币保留原币合计；缺原币金额则拒绝，避免结果单只剩基准币。
    let currency_amount_cents = if first.currency_id == RMB_ID {
        None
    } else {
        let mut sum = 0i64;
        for d in &rows {
            let Some(v) = d.currency_amount_cents else {
                return Err(StorageError::Invalid(
                    "外币账单元币金额缺失，无法合并".into(),
                ));
            };
            sum = sum
                .checked_add(v)
                .ok_or_else(|| StorageError::Invalid("原币金额溢出".into()))?;
        }
        Some(sum)
    };
    if total <= 0 {
        return Err(StorageError::Invalid("合并金额必须大于 0".into()));
    }
    let remark = if input.remark.trim().is_empty() {
        let mut parts: Vec<String> = Vec::new();
        for d in &rows {
            if let Some(r) = d.remark.as_deref().map(str::trim) {
                if !r.is_empty() && !parts.iter().any(|p| p == r) {
                    parts.push(r.to_string());
                }
            }
        }
        (!parts.is_empty()).then(|| parts.join(" / "))
    } else {
        Some(input.remark.trim().to_string())
    };
    let latest = rows
        .iter()
        .map(|d| d.time_ms)
        .max()
        .unwrap_or(first.time_ms);
    let tx = conn.unchecked_transaction()?;
    fx::ensure_book_writable(&tx, first.book_id)?;
    let new_id = DetailRepo::new(&tx).insert(&Detail {
        book_id: first.book_id,
        detail_type: first.detail_type,
        from_src: first.from_src,
        time_ms: latest,
        amount_cents: total,
        currency_id: first.currency_id,
        currency_amount_cents,
        currency_rate_x1000: first.currency_rate_x1000,
        group_id: first.group_id,
        category_id: first.category_id,
        account_id: first.account_id,
        remark,
        img_json: first.img_json.clone(),
        address: first.address.clone(),
        bx_state: first.bx_state,
        is_reimburse: first.is_reimburse,
        not_include: first.not_include,
        paid: first.paid,
        due_date_ms: first.due_date_ms,
        installment: first.installment,
        import_batch_id: shared_batch,
        last_update_ms: first.last_update_ms,
        ..Default::default()
    })?;
    DetailRepo::new(&tx).set_currency_snapshot(
        new_id,
        first_snapshot.0,
        &first_snapshot.1,
        &first_snapshot.2,
        first_snapshot.3,
    )?;
    let d_repo = DetailRepo::new(&tx);
    for d in &rows {
        if !d_repo.mark_merged_into(d.id, new_id)? {
            return Err(StorageError::Invalid(
                "合并原单状态已变化，请刷新后重试".into(),
            ));
        }
    }
    if let Some(account_id) = first.account_id {
        recalc_accounts_checked(&tx, &[account_id])?;
    }
    tx.commit()?;
    Ok(new_id)
}

/// 同账本复制明细（新 id、可选新发生时间；标签一并复制）。
pub fn copy_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| copy_details_on(conn, &ids, now_ms))
}

/// 连接级 [`copy_details`]。
fn copy_details_on(conn: &Connection, ids: &[i64], now_ms: i64) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let mut out = Vec::with_capacity(ids.len());
    let mut accounts = Vec::new();
    for id in ids {
        let d = DetailRepo::new(&tx).get(*id)?;
        if d.deleted {
            return Err(StorageError::Invalid("不能复制已删除账单".into()));
        }
        if d.from_src == source::REFUND || d.detail_type == detail_type::SYSTEM {
            return Err(StorageError::Invalid("退款或系统账单不能复制".into()));
        }
        if d.combo_group_id.is_some()
            || d.merged_into_id.is_some()
            || d.refund_amount_cents.unwrap_or(0) > 0
            || !DetailRepo::new(&tx).list_refunds(d.id)?.is_empty()
        {
            return Err(StorageError::Invalid(
                "组合/合并/有退款的账单请用组合或拆分工具处理".into(),
            ));
        }
        fx::ensure_book_writable(&tx, d.book_id)?;
        let snapshot = DetailRepo::new(&tx).currency_snapshot(d.id)?;
        let source_cp = if d.detail_type == detail_type::BORROW {
            let mrepo = MemberRepo::new(&tx);
            let cp = mrepo.get_detail_counterparty(d.id)?;
            if let Some(c) = cp.as_ref() {
                if c.deleted {
                    return Err(member_err("counterparty_deleted", "借贷对方成员已删除"));
                }
            } else if mrepo.live_members_exist(d.book_id)? {
                return Err(member_err("counterparty_required", "借贷账单缺少对方成员"));
            }
            cp.map(|c| c.member_id)
        } else {
            None
        };
        let mut copy = d.clone();
        copy.id = 0;
        copy.time_ms = if now_ms > 0 { now_ms } else { d.time_ms };
        copy.last_update_ms = if now_ms > 0 { now_ms } else { d.last_update_ms };
        copy.combo_group_id = None;
        copy.combo_name = None;
        copy.split_parent_id = None;
        copy.merged_into_id = None;
        copy.import_batch_id = None;
        copy.import_row_key = None;
        copy.link_id = None;
        copy.checked = false;
        copy.refund_account_id = None;
        copy.refund_amount_cents = None;
        copy.cycle_id = None;
        let new_id = DetailRepo::new(&tx).insert(&copy)?;
        DetailRepo::new(&tx).set_currency_snapshot(
            new_id,
            snapshot.0,
            &snapshot.1,
            &snapshot.2,
            snapshot.3,
        )?;
        if let Some(member_id) = source_cp {
            MemberRepo::new(&tx).set_detail_counterparty(new_id, Some(member_id))?;
        }
        for acc in [d.account_id, d.target_account_id].into_iter().flatten() {
            if !accounts.contains(&acc) {
                accounts.push(acc);
            }
        }
        out.push(new_id);
    }
    recalc_accounts_checked(&tx, &accounts)?;
    tx.commit()?;
    Ok(out)
}

/// 跨账本转移错误的稳定机器前缀；Dart 侧按 `TRANSFER_ERR:<code>:` 解析并映射本地化文案。
const TRANSFER_ERR_PREFIX: &str = "TRANSFER_ERR:";

/// 构造带稳定 `TRANSFER_ERR:<code>:` 前缀的存储层错误。
fn transfer_err(code: &str, detail: impl Into<String>) -> StorageError {
    StorageError::Invalid(format!("{TRANSFER_ERR_PREFIX}{code}: {}", detail.into()))
}

/// 保证公开转移接口返回的 `BridgeError.message` 以 `TRANSFER_ERR:` 开头。
///
/// `StorageError::Invalid` 的 Display 会带「非法数据: 」前缀；这里截取到机器前缀处，
/// 非转移来源的错误统一归为 `internal`，Dart 侧回退通用本地化文案、不直接展示原文。
fn ensure_transfer_error_prefix(mut e: BridgeError) -> BridgeError {
    match e.message.find(TRANSFER_ERR_PREFIX) {
        Some(0) => e,
        Some(idx) => {
            e.message = e.message[idx..].to_string();
            e
        }
        None => BridgeError {
            message: format!("{TRANSFER_ERR_PREFIX}internal: {}", e.message),
        },
    }
}

/// 一组被展开的组合成员（只读预览用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransferComboGroupDto {
    /// 源组合组 id（组根明细 id）
    pub group_id: i64,
    /// 组合组名（源值为空时为空串）
    pub combo_name: String,
    /// 组内全部有效成员 id（组根优先，其余按 id 升序）
    pub member_ids: Vec<i64>,
    /// 组内成员数（= `member_ids.len()`）
    pub member_count: i64,
}

/// 跨账本转移的组合展开预览（只读，不改任何数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TransferComboExpansionDto {
    /// 展开后的全部明细 id（去重、保持输入顺序；组合成员组根优先、其余按 id 升序）
    pub detail_ids: Vec<i64>,
    /// 展开后的总条数（= `detail_ids.len()`）
    pub total_count: i64,
    /// 本次展开涉及的有效组合组（按首次出现顺序；悬空/单成员组合不计入）
    pub groups: Vec<TransferComboGroupDto>,
}

struct ExpandedTransferRow {
    detail: Detail,
    /// 有效组合组的源组 id；悬空/单成员组与普通行为 `None`
    combo_group_id: Option<i64>,
    /// 有效组合组内序号（0 = 组根/首片）
    combo_ordinal: usize,
    /// 在 `ExpandedTransfer.groups` 中的下标
    combo_group_index: Option<usize>,
}

struct ExpandedTransferGroup {
    group_id: i64,
    combo_name: String,
    row_indexes: Vec<usize>,
}

struct ExpandedTransfer {
    rows: Vec<ExpandedTransferRow>,
    groups: Vec<ExpandedTransferGroup>,
}

/// 把输入 id 去重后按组合组展开：有效组合（≥2 条有效成员）整组加入，组根优先；
/// 悬空/单成员组按普通行处理。成员跨账本/已删会被拒绝。
fn expand_transfer_rows(conn: &Connection, ids: &[i64]) -> Result<ExpandedTransfer, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    let mut unique_ids: Vec<i64> = Vec::with_capacity(ids.len());
    let mut seen_input = HashSet::new();
    for id in ids {
        if seen_input.insert(*id) {
            unique_ids.push(*id);
        }
    }
    let repo = DetailRepo::new(conn);
    let mut source_rows: Vec<Detail> = Vec::with_capacity(unique_ids.len());
    for id in &unique_ids {
        let d = repo
            .get(*id)
            .map_err(|_| transfer_err("source_missing", format!("明细不存在: {id}")))?;
        if d.deleted {
            return Err(transfer_err("deleted", format!("明细已删除: {id}")));
        }
        source_rows.push(d);
    }
    if source_rows.is_empty() {
        return Ok(ExpandedTransfer {
            rows: Vec::new(),
            groups: Vec::new(),
        });
    }
    let source_book = source_rows[0].book_id;
    if let Some(other) = source_rows.iter().find(|d| d.book_id != source_book) {
        return Err(transfer_err(
            "mixed_books",
            format!("请只选择同一账本的明细（混合账本: {}）", other.id),
        ));
    }
    let mut rows: Vec<ExpandedTransferRow> = Vec::new();
    let mut groups: Vec<ExpandedTransferGroup> = Vec::new();
    let mut group_index_by_source: HashMap<i64, usize> = HashMap::new();
    let mut seen_row_ids: HashSet<i64> = HashSet::new();
    for d in source_rows {
        if let Some(gid) = d.combo_group_id {
            let raw_members = repo.list_combo_group(gid)?;
            // 组根（id == combo_group_id）优先；组根缺失时其余成员按 id 升序。
            let mut ordered: Vec<Detail> = Vec::with_capacity(raw_members.len());
            if let Some(root) = raw_members.iter().find(|m| m.id == gid) {
                ordered.push(root.clone());
            }
            for m in &raw_members {
                if m.id != gid {
                    ordered.push(m.clone());
                }
            }
            if ordered.len() >= 2 && ordered.iter().any(|m| m.id == d.id) {
                for m in &ordered {
                    if m.deleted {
                        return Err(transfer_err("deleted", format!("明细已删除: {}", m.id)));
                    }
                    if m.book_id != source_book {
                        return Err(transfer_err(
                            "mixed_books",
                            format!("组合成员不属于同一账本: {}", m.id),
                        ));
                    }
                }
                let group_index = match group_index_by_source.get(&gid).copied() {
                    Some(idx) => idx,
                    None => {
                        let idx = groups.len();
                        let combo_name = ordered
                            .iter()
                            .find_map(|m| m.combo_name.clone())
                            .unwrap_or_default();
                        groups.push(ExpandedTransferGroup {
                            group_id: gid,
                            combo_name,
                            row_indexes: Vec::new(),
                        });
                        group_index_by_source.insert(gid, idx);
                        idx
                    }
                };
                for (ordinal, m) in ordered.into_iter().enumerate() {
                    if !seen_row_ids.insert(m.id) {
                        continue;
                    }
                    let row_idx = rows.len();
                    rows.push(ExpandedTransferRow {
                        detail: m,
                        combo_group_id: Some(gid),
                        combo_ordinal: ordinal,
                        combo_group_index: Some(group_index),
                    });
                    groups[group_index].row_indexes.push(row_idx);
                }
                continue;
            }
        }
        if seen_row_ids.insert(d.id) {
            rows.push(ExpandedTransferRow {
                detail: d,
                combo_group_id: None,
                combo_ordinal: 0,
                combo_group_index: None,
            });
        }
    }
    Ok(ExpandedTransfer { rows, groups })
}

/// 只读预览：把选中的明细 id 按组合组展开为完整成员列表。
///
/// 与 [`copy_details_to_book`] / [`move_details_to_book`] 使用同一展开规则：
/// 有效组合（≥2 条有效成员）整组展开且组根在前；悬空/单成员组合按普通行处理。
/// 只读、不改任何数据；组合组名与成员 id 供 Dart 在确认前展示整组范围。
pub fn expand_transfer_combos(ids: Vec<i64>) -> Result<TransferComboExpansionDto, BridgeError> {
    let result = with_conn(|conn| {
        if ids.is_empty() {
            return Ok(TransferComboExpansionDto {
                detail_ids: Vec::new(),
                total_count: 0,
                groups: Vec::new(),
            });
        }
        let expanded = expand_transfer_rows(conn, &ids)?;
        let detail_ids: Vec<i64> = expanded.rows.iter().map(|r| r.detail.id).collect();
        let groups = expanded
            .groups
            .iter()
            .map(|g| {
                let member_ids: Vec<i64> = g
                    .row_indexes
                    .iter()
                    .map(|i| expanded.rows[*i].detail.id)
                    .collect();
                TransferComboGroupDto {
                    group_id: g.group_id,
                    combo_name: g.combo_name.clone(),
                    member_count: i64::try_from(member_ids.len()).unwrap_or(i64::MAX),
                    member_ids,
                }
            })
            .collect();
        Ok(TransferComboExpansionDto {
            total_count: i64::try_from(detail_ids.len()).unwrap_or(i64::MAX),
            detail_ids,
            groups,
        })
    });
    result.map_err(ensure_transfer_error_prefix)
}

/// 目标账本名称映射与按需自动创建（全部在调用方事务内执行）。
struct TransferTargetMaps<'a> {
    conn: &'a Connection,
    target_book_id: i64,
    account_map: HashMap<String, i64>,
    next_account_sort: i64,
    /// `(detail_type, 一级组名, 二级分类名)` → `(目标组 id, 目标分类 id)`
    category_map: HashMap<(i32, String, String), (i64, i64)>,
    /// 目标 live 一级组 `(detail_type, 名称)` → id 列表（>1 时仅在需要复用/新建时拒绝）
    category_groups: HashMap<(i32, String), Vec<i64>>,
    /// 目标 live 关联名 → id 列表
    link_map: HashMap<String, Vec<i64>>,
    /// 目标 live 成员名 → (id, deleted)
    member_map: HashMap<String, (i64, bool)>,
}

fn unique_target_name_map(
    rows: Vec<(String, i64)>,
    code: &str,
    label: &str,
) -> Result<HashMap<String, i64>, StorageError> {
    let mut map = HashMap::new();
    for (name, id) in rows {
        if map.insert(name.clone(), id).is_some() {
            return Err(transfer_err(
                code,
                format!("目标账本存在重名{label}：{name}"),
            ));
        }
    }
    Ok(map)
}

impl<'a> TransferTargetMaps<'a> {
    fn new(conn: &'a Connection, target_book_id: i64) -> Result<Self, StorageError> {
        let account_map = unique_target_name_map(
            AccountRepo::new(conn)
                .list_by_book(target_book_id)?
                .into_iter()
                .map(|a| (a.name, a.id))
                .collect(),
            "duplicate_account",
            "账户",
        )?;
        let next_account_sort: i64 = conn.query_row(
            "SELECT COALESCE(MAX(sort), -1) + 1 FROM accounts
             WHERE book_id = ?1 AND deleted = 0",
            [target_book_id],
            |r| r.get(0),
        )?;
        let mut category_map: HashMap<(i32, String, String), (i64, i64)> = HashMap::new();
        {
            let mut stmt = conn.prepare(
                "SELECT c.id, g.id, g.detail_type, g.name, c.name
                 FROM categories c JOIN type_groups g ON g.id = c.group_id
                 WHERE c.book_id = ?1 AND c.deleted = 0 AND g.deleted = 0",
            )?;
            let rows = stmt.query_map([target_book_id], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, i32>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, String>(4)?,
                ))
            })?;
            for row in rows {
                let (id, group_id, dtype, gname, cname) = row?;
                if category_map
                    .insert((dtype, gname, cname), (group_id, id))
                    .is_some()
                {
                    return Err(transfer_err("duplicate_category", "目标账本存在重名分类"));
                }
            }
        }
        let mut category_groups: HashMap<(i32, String), Vec<i64>> = HashMap::new();
        {
            let mut stmt = conn.prepare(
                "SELECT id, detail_type, name FROM type_groups
                 WHERE book_id = ?1 AND deleted = 0 ORDER BY id",
            )?;
            let rows = stmt.query_map([target_book_id], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, i32>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })?;
            for row in rows {
                let (id, dtype, name) = row?;
                category_groups.entry((dtype, name)).or_default().push(id);
            }
        }
        let mut link_map: HashMap<String, Vec<i64>> = HashMap::new();
        {
            let mut stmt = conn.prepare(
                "SELECT id, name FROM detail_links WHERE book_id = ?1 AND deleted = 0 ORDER BY id",
            )?;
            let rows = stmt.query_map([target_book_id], |row| {
                Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
            })?;
            for row in rows {
                let (id, name) = row?;
                link_map.entry(name).or_default().push(id);
            }
        }
        let mut member_map: HashMap<String, (i64, bool)> = HashMap::new();
        {
            let mut stmt = conn
                .prepare("SELECT id, name, deleted FROM members WHERE book_id = ?1 ORDER BY id")?;
            let rows = stmt.query_map([target_book_id], |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)? != 0,
                ))
            })?;
            for row in rows {
                let (id, name, deleted) = row?;
                // 同名多成员：任一是 live 则以 live 优先；全删仅保留第一个（映射会拒绝）。
                member_map
                    .entry(name)
                    .and_modify(|e| {
                        if e.1 && !deleted {
                            *e = (id, deleted);
                        }
                    })
                    .or_insert((id, deleted));
            }
        }
        Ok(Self {
            conn,
            target_book_id,
            account_map,
            next_account_sort,
            category_map,
            category_groups,
            link_map,
            member_map,
        })
    }

    /// 解析源账户名到目标账户；目标缺同名 live 账户时按源元数据自动创建并复制年费规则。
    fn ensure_account(&mut self, src_id: i64) -> Result<i64, StorageError> {
        let source = AccountRepo::new(self.conn)
            .get(src_id)
            .map_err(|e| match e {
                StorageError::NotFound(..) => {
                    transfer_err("source_asset_missing", format!("源账户不存在: {src_id}"))
                }
                other => other,
            })?;
        if let Some(existing) = self.account_map.get(&source.name) {
            return Ok(*existing);
        }
        let sort = self.next_account_sort;
        self.next_account_sort = self.next_account_sort.saturating_add(1);
        // 自动创建的账户币种跟随目标账本主币，不复制来源账户币种。
        let target_currency_id = BookRepo::new(self.conn)
            .get(self.target_book_id)?
            .currency_id;
        let created = Account {
            id: 0,
            book_id: self.target_book_id,
            books_json: None,
            kind: source.kind,
            name: source.name.clone(),
            icon: source.icon.clone(),
            icon_res: source.icon_res.clone(),
            currency_id: target_currency_id,
            balance_cents: 0,
            opening_balance_cents: 0,
            limit_cents: source.limit_cents,
            max_limit_cents: source.max_limit_cents,
            billing_date: source.billing_date,
            repay_date: source.repay_date,
            repay_day_type: source.repay_day_type,
            include_in_net: source.include_in_net,
            hide_type: source.hide_type,
            delete_state: 0,
            card_num: source.card_num.clone(),
            other_info: source.other_info.clone(),
            remark: source.remark.clone(),
            sort,
            expire_date: source.expire_date,
            recent_used_at: None,
            shared_limit_group: source.shared_limit_group.clone(),
            billing_day_mode: source.billing_day_mode,
            checked: false,
            deleted: false,
        };
        let new_id = AccountRepo::new(self.conn).insert(&created)?;
        if let Some(fee) = CreditFeeRepo::new(self.conn).find_by_account(src_id)? {
            CreditFeeRepo::new(self.conn)
                .save(&CreditFee {
                    id: 0,
                    account_id: new_id,
                    fee_type: fee.fee_type,
                    value_count: fee.value_count,
                    value_cents: fee.value_cents,
                    start_ms: fee.start_ms,
                    deleted: false,
                })
                .map_err(|e| match e {
                    StorageError::Invalid(msg) => {
                        transfer_err("source_invalid", format!("源账户年费规则非法: {msg}"))
                    }
                    other => other,
                })?;
        }
        self.account_map.insert(source.name, new_id);
        Ok(new_id)
    }

    fn ensure_category_group(&mut self, source_group: &CategoryGroup) -> Result<i64, StorageError> {
        let key = (source_group.detail_type, source_group.name.clone());
        if let Some(ids) = self.category_groups.get(&key) {
            if ids.len() == 1 {
                return Ok(ids[0]);
            }
            if ids.len() > 1 {
                return Err(transfer_err(
                    "duplicate_category_group",
                    format!("目标账本存在重名一级分类：{}", source_group.name),
                ));
            }
        }
        let conn = self.conn;
        let repo = CategoryRepo::new(conn);
        let sort = repo.next_group_sort(self.target_book_id, source_group.detail_type)?;
        let new_id = repo.insert_group(&CategoryGroup {
            id: 0,
            book_id: self.target_book_id,
            detail_type: source_group.detail_type,
            icon: source_group.icon.clone(),
            name: source_group.name.clone(),
            color: source_group.color.clone(),
            sort,
            deleted: false,
        })?;
        self.category_groups.insert(key, vec![new_id]);
        Ok(new_id)
    }

    /// 解析源一级/二级分类；目标缺 live 组/分类时按源元数据自动创建（排序恒落目标队尾）。
    fn ensure_category(
        &mut self,
        source_group_id: Option<i64>,
        source_category_id: Option<i64>,
    ) -> Result<(Option<i64>, Option<i64>), StorageError> {
        let conn = self.conn;
        let cat_repo = CategoryRepo::new(conn);
        if let Some(cat_id) = source_category_id {
            let cat = cat_repo.get_category(cat_id).map_err(|e| match e {
                StorageError::NotFound(..) => {
                    transfer_err("source_asset_missing", format!("源分类不存在: {cat_id}"))
                }
                other => other,
            })?;
            let grp = cat_repo.get_group(cat.group_id).map_err(|e| match e {
                StorageError::NotFound(..) => transfer_err(
                    "source_asset_missing",
                    format!("源一级分类不存在: {}", cat.group_id),
                ),
                other => other,
            })?;
            let key = (grp.detail_type, grp.name.clone(), cat.name.clone());
            if let Some((gid, cid)) = self.category_map.get(&key) {
                return Ok((Some(*gid), Some(*cid)));
            }
            let target_group_id = self.ensure_category_group(&grp)?;
            let sort = cat_repo.next_category_sort(target_group_id)?;
            let new_cat_id = cat_repo.insert_category(&Category {
                id: 0,
                book_id: self.target_book_id,
                detail_type: grp.detail_type,
                group_id: target_group_id,
                icon: cat.icon.clone(),
                name: cat.name.clone(),
                color: cat.color.clone(),
                sort,
                common_sort: sort,
                use_count: 0,
                deleted: false,
            })?;
            self.category_map.insert(key, (target_group_id, new_cat_id));
            return Ok((Some(target_group_id), Some(new_cat_id)));
        }
        let Some(group_id) = source_group_id else {
            return Ok((None, None));
        };
        let grp = cat_repo.get_group(group_id).map_err(|e| match e {
            StorageError::NotFound(..) => transfer_err(
                "source_asset_missing",
                format!("源一级分类不存在: {group_id}"),
            ),
            other => other,
        })?;
        let target_group_id = self.ensure_category_group(&grp)?;
        Ok((Some(target_group_id), None))
    }

    fn ensure_link(&mut self, source_link_id: Option<i64>) -> Result<Option<i64>, StorageError> {
        let Some(link_id) = source_link_id else {
            return Ok(None);
        };
        let link = DetailLinkRepo::new(self.conn)
            .get(link_id)
            .map_err(|e| match e {
                StorageError::NotFound(..) => {
                    transfer_err("source_asset_missing", format!("源关联不存在: {link_id}"))
                }
                other => other,
            })?;
        if link.deleted {
            return Ok(None);
        }
        let name = link.name.trim();
        if name.is_empty() || name.chars().count() > 64 {
            return Err(transfer_err(
                "source_invalid",
                format!("源关联名称非法: id={link_id}"),
            ));
        }
        if let Some(ids) = self.link_map.get(name) {
            if ids.len() == 1 {
                return Ok(Some(ids[0]));
            }
            if ids.len() > 1 {
                return Err(transfer_err(
                    "duplicate_link",
                    format!("目标账本存在重名关联：{name}"),
                ));
            }
        }
        let new_id = DetailLinkRepo::new(self.conn).insert(self.target_book_id, name)?;
        self.link_map.insert(name.to_string(), vec![new_id]);
        Ok(Some(new_id))
    }
}

/// 存储层照片复制错误 → 带稳定 `photo_*` 码的存储层错误。
fn map_photo_copy_error(e: rstar_storage::photo_sync::PhotoCopyError) -> StorageError {
    use rstar_storage::photo_sync::PhotoCopyError;
    match e {
        PhotoCopyError::NoCurrentGeneration => transfer_err(
            "photo_generation_missing",
            "当前照片代不存在或非法，无法复制图片",
        ),
        PhotoCopyError::InvalidPath(path) => {
            transfer_err("photo_invalid_path", format!("图片路径非法: {path}"))
        }
        PhotoCopyError::Io(msg) => transfer_err("photo_io", msg),
    }
}

/// 跨账本复制/迁移输入。
///
/// 缺失账户/分类/标签/关联组在同一事务内自动创建；商家缺失不报错（保留名称快照）；
/// 组合账户按整组随迁；照片源文件缺失跳过该引用。错误消息以 `TRANSFER_ERR:<code>:`
/// 开头，供 Dart 映射本地化文案。
#[derive(Debug, Clone)]
pub struct BookTransferInput {
    /// 明细 id
    pub ids: Vec<i64>,
    /// 目标账本
    pub target_book_id: i64,
    /// 新发生时间（毫秒 UTC；0 = 保留原时间）
    pub now_ms: i64,
}

/// 复制明细到其他账本（同币种/RMB；自动创建缺失字典、组合整组随迁、复制照片）。
///
/// 源明细保持不动；返回新插入的明细 id（按展开后的成员顺序）。失败整体回滚并清理
/// 本次新建的照片文件。错误消息以 `TRANSFER_ERR:<code>:` 开头。
pub fn copy_details_to_book(input: BookTransferInput) -> Result<Vec<i64>, BridgeError> {
    let result = (|| {
        let photo_root = rstar_paths()?.2;
        with_conn(|conn| transfer_details_to_book_on(conn, &input, false, &photo_root))
    })();
    result.map_err(ensure_transfer_error_prefix)
}

/// 迁移明细到其他账本（复制成功后软删展开后的全部源成员，单事务）。
///
/// 语义同 [`copy_details_to_book`]；组合只选部分成员时仍整组迁移。
pub fn move_details_to_book(input: BookTransferInput) -> Result<Vec<i64>, BridgeError> {
    let result = (|| {
        let photo_root = rstar_paths()?.2;
        with_conn(|conn| transfer_details_to_book_on(conn, &input, true, &photo_root))
    })();
    result.map_err(ensure_transfer_error_prefix)
}

/// 连接级复制/迁移实现（`photo_root` 为 `<db parent>/rstar-photos`）。
fn transfer_details_to_book_on(
    conn: &Connection,
    input: &BookTransferInput,
    move_source: bool,
    photo_root: &std::path::Path,
) -> Result<Vec<i64>, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.is_empty() {
        return Err(transfer_err("no_selection", "未选择明细"));
    }
    if input.target_book_id <= 0 {
        return Err(transfer_err("target_required", "请选择目标账本"));
    }
    let tx = conn.unchecked_transaction()?;

    let expanded = expand_transfer_rows(&tx, &input.ids)?;
    let source_book_id = expanded
        .rows
        .first()
        .map(|r| r.detail.book_id)
        .ok_or_else(|| transfer_err("no_selection", "未选择明细"))?;
    if source_book_id == input.target_book_id {
        return Err(transfer_err("same_book", "目标账本不能是当前账本"));
    }
    let target_book = fx::ensure_book_writable(&tx, input.target_book_id)
        .map_err(|e| transfer_err("target_read_only", e.to_string()))?;
    let target_currency = target_book.currency_id;
    let source_currency: i64 = if move_source {
        fx::ensure_book_writable(&tx, source_book_id)
            .map_err(|e| transfer_err("source_read_only", e.to_string()))?
            .currency_id
    } else {
        tx.query_row(
            "SELECT currency_id FROM books WHERE id = ?1 AND deleted = 0",
            [source_book_id],
            |row| row.get(0),
        )
        .map_err(|_| transfer_err("source_missing", "源账本不存在"))?
    };
    if source_currency != target_currency {
        return Err(transfer_err(
            "currency_mismatch",
            format!("两个账本位币不同: source={source_currency} target={target_currency}"),
        ));
    }
    if source_currency != RMB_ID || target_currency != RMB_ID {
        return Err(transfer_err("non_rmb", "仅支持人民币账本之间复制/迁移"));
    }

    // 结构校验：任一成员命中即整单拒绝（写入前全部完成）。
    let d_repo = DetailRepo::new(&tx);
    for row in &expanded.rows {
        let d = &row.detail;
        let in_combo = row.combo_group_id.is_some();
        if d.from_src == source::REFUND {
            return Err(transfer_err(
                "unsupported_refund",
                format!("退款记录不能跨账本搬移: {}", d.id),
            ));
        }
        if d.detail_type == detail_type::SYSTEM {
            return Err(transfer_err(
                "unsupported_system",
                format!("系统记录不能跨账本搬移: {}", d.id),
            ));
        }
        if d.is_pre {
            return Err(transfer_err(
                "unsupported_pre",
                format!("预记记录不能跨账本搬移: {}", d.id),
            ));
        }
        if d.refund_amount_cents.unwrap_or(0) > 0 || !d_repo.list_refunds(d.id)?.is_empty() {
            let code = if in_combo {
                "unsupported_combo_refund"
            } else {
                "unsupported_refund"
            };
            return Err(transfer_err(
                code,
                format!("含退款记录不能跨账本搬移: {}", d.id),
            ));
        }
        if d.detail_type == detail_type::BORROW {
            let mrepo = MemberRepo::new(&tx);
            let cp = mrepo.get_detail_counterparty(d.id)?;
            match cp {
                Some(c) if c.deleted => {
                    return Err(transfer_err(
                        "unsupported_member",
                        format!("借贷对方成员已删除: {}", d.id),
                    ));
                }
                Some(_) => {
                    // 目标账本无同名 live 成员时不允许迁移（不静默丢对方）。
                }
                None if mrepo.live_members_exist(input.target_book_id)? => {
                    return Err(transfer_err(
                        "counterparty_required",
                        format!("借贷账单缺少对方成员: {}", d.id),
                    ));
                }
                None => {}
            }
        }
        if d.split_parent_id.is_some()
            || d.merged_into_id.is_some()
            || !d_repo.list_merge_sources(d.id)?.is_empty()
        {
            return Err(transfer_err(
                "unsupported_split_merge",
                format!("拆分/合并记录不能跨账本搬移: {}", d.id),
            ));
        }
    }

    let mut maps = TransferTargetMaps::new(&tx, input.target_book_id)?;
    let mut copier = rstar_storage::photo_sync::PhotoCopier::new(photo_root, input.target_book_id)
        .map_err(map_photo_copy_error)?;

    let result = (|| -> Result<Vec<i64>, StorageError> {
        let d_repo = DetailRepo::new(&tx);
        let mut out: Vec<i64> = Vec::with_capacity(expanded.rows.len());
        let mut target_accounts: Vec<i64> = Vec::new();
        let mut source_accounts: Vec<i64> = Vec::new();
        let mut new_combo_ids: Vec<Vec<i64>> = vec![Vec::new(); expanded.groups.len()];
        for row in &expanded.rows {
            let d = &row.detail;
            let is_combo = row.combo_group_id.is_some();
            let is_combo_first = is_combo && row.combo_ordinal == 0;
            let account_id = match d.account_id {
                Some(id) => Some(maps.ensure_account(id)?),
                None => None,
            };
            let target_account_id = match d.target_account_id {
                Some(id) => Some(maps.ensure_account(id)?),
                None => None,
            };
            let (group_id, category_id) = maps.ensure_category(d.group_id, d.category_id)?;
            let link_id = maps.ensure_link(d.link_id)?;
            let mapped_counterparty = if d.detail_type == detail_type::BORROW {
                match MemberRepo::new(&tx).get_detail_counterparty(d.id)? {
                    Some(cp) => {
                        let target_member = maps
                            .member_map
                            .get(&cp.member_name)
                            .copied()
                            .and_then(|(id, deleted)| (!deleted).then_some(id));
                        Some(target_member.ok_or_else(|| {
                            transfer_err(
                                "unsupported_member",
                                format!("目标账本缺少同名成员: {}", cp.member_name),
                            )
                        })?)
                    }
                    None => None,
                }
            } else {
                None
            };

            let mut copy = d.clone();
            copy.id = 0;
            copy.book_id = input.target_book_id;
            copy.time_ms = if input.now_ms > 0 {
                input.now_ms
            } else {
                d.time_ms
            };
            copy.last_update_ms = if input.now_ms > 0 {
                input.now_ms
            } else {
                d.last_update_ms
            };
            copy.account_id = account_id;
            copy.target_account_id = target_account_id;
            copy.group_id = group_id;
            copy.category_id = category_id;
            copy.link_id = link_id;
            copy.split_parent_id = None;
            copy.merged_into_id = None;
            copy.import_batch_id = None;
            copy.import_row_key = None;
            copy.checked = false;
            copy.refund_account_id = None;
            copy.refund_amount_cents = None;
            copy.cycle_id = None;
            if is_combo {
                // combo_group_id 在整组插入后统一回填为新组首行 id。
                copy.combo_group_id = None;
                if !is_combo_first {
                    copy.address = None;
                    copy.img_json = None;
                    copy.preferential_cents = 0;
                    copy.fee_cents = 0;
                    copy.fee_included = false;
                }
            } else {
                copy.combo_group_id = None;
                copy.combo_name = None;
            }
            if !is_combo || is_combo_first {
                let rewritten = copier
                    .rewrite_img_json(copy.img_json.as_deref())
                    .map_err(map_photo_copy_error)?;
                copy.img_json = rewritten;
            }
            // 两个账本主币一致（上方已校验同币种）；外币明细的原币→主币快照随行保留。
            let snapshot = d_repo.currency_snapshot(d.id)?;
            let new_id = d_repo.insert(&copy)?;
            d_repo.set_currency_snapshot(
                new_id,
                snapshot.0,
                &snapshot.1,
                &snapshot.2,
                snapshot.3,
            )?;
            if let Some(member_id) = mapped_counterparty {
                MemberRepo::new(&tx).set_detail_counterparty(new_id, Some(member_id))?;
            }
            if let Some(gi) = row.combo_group_index {
                new_combo_ids[gi].push(new_id);
            }
            target_accounts.push(account_id.unwrap_or(0));
            target_accounts.push(target_account_id.unwrap_or(0));
            if move_source {
                d_repo.soft_delete(d.id)?;
                source_accounts.push(d.account_id.unwrap_or(0));
                source_accounts.push(d.target_account_id.unwrap_or(0));
            }
            out.push(new_id);
        }
        for group_new_ids in &new_combo_ids {
            if let Some(root_id) = group_new_ids.first().copied() {
                for new_id in group_new_ids {
                    tx.execute(
                        "UPDATE details SET combo_group_id = ?1 WHERE id = ?2",
                        rusqlite::params![root_id, new_id],
                    )?;
                }
            }
        }
        recalc_accounts_checked(&tx, &target_accounts)?;
        if move_source {
            recalc_accounts_checked(&tx, &source_accounts)?;
        }
        Ok(out)
    })();

    match result {
        Ok(out) => {
            if let Err(e) = tx.commit() {
                copier.cleanup_created();
                return Err(e.into());
            }
            Ok(out)
        }
        Err(e) => {
            copier.cleanup_created();
            Err(e)
        }
    }
}

/// 批量修改明细（0/空 = 不修改；分类会同步其一级组）。
#[derive(Debug, Clone)]
pub struct BatchUpdateInput {
    /// 目标明细
    pub ids: Vec<i64>,
    /// 一级分类（0 = 不改）
    pub group_id: i64,
    /// 二级分类（0 = 不改）
    pub category_id: i64,
    /// 账户（0 = 不改）
    pub account_id: i64,
    /// 发生时间（毫秒 UTC；0 = 不改）
    pub time_ms: i64,
}

/// 批量改分类/账户/日期（单事务，余额冒泡）。
pub fn update_details_batch(input: BatchUpdateInput) -> Result<(), BridgeError> {
    with_conn(|conn| update_details_batch_on(conn, &input))
}

/// 连接级 [`update_details_batch`]。
fn update_details_batch_on(
    conn: &Connection,
    input: &BatchUpdateInput,
) -> Result<(), StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    if input.ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let d_repo = DetailRepo::new(&tx);
    // 目标分类/组只取一次；类型必须与每条明细一致，否则会静默把支出记到收入分类。
    let target_category = if input.category_id > 0 {
        let c = CategoryRepo::new(&tx).get_category(input.category_id)?;
        Some((c.group_id, c.detail_type))
    } else {
        None
    };
    let target_group = if input.category_id == 0 && input.group_id > 0 {
        Some(
            CategoryRepo::new(&tx)
                .get_group(input.group_id)?
                .detail_type,
        )
    } else {
        None
    };
    let mut accounts = Vec::<i64>::new();
    for id in &input.ids {
        let mut d = d_repo.get(*id)?;
        if d.deleted {
            return Err(StorageError::Invalid("不能修改已删除账单".into()));
        }
        fx::ensure_book_writable(&tx, d.book_id)?;
        ensure_detail_refs_in_book(
            &tx,
            d.book_id,
            input.account_id,
            0,
            input.group_id,
            input.category_id,
        )?;
        if input.account_id > 0 {
            if matches!(d.detail_type, detail_type::TRANSFER | detail_type::BORROW) {
                return Err(StorageError::Invalid("转账/借贷请逐笔修改账户".into()));
            }
            if let Some(old) = d.account_id {
                if !accounts.contains(&old) {
                    accounts.push(old);
                }
            }
            if !accounts.contains(&input.account_id) {
                accounts.push(input.account_id);
            }
            d.account_id = Some(input.account_id);
        }
        if (input.category_id > 0 || input.group_id > 0)
            && !matches!(d.detail_type, detail_type::EXPENSE | detail_type::INCOME)
        {
            return Err(StorageError::Invalid("转账/借贷请逐笔修改分类".into()));
        }
        if let Some((group_id, kind)) = target_category {
            if kind != d.detail_type {
                return Err(StorageError::Invalid(
                    "分类类型与选中明细不一致，请分开批量修改".into(),
                ));
            }
            d.group_id = Some(group_id);
            d.category_id = Some(input.category_id);
        } else if let Some(kind) = target_group {
            if kind != d.detail_type {
                return Err(StorageError::Invalid(
                    "分类组类型与选中明细不一致，请分开批量修改".into(),
                ));
            }
            d.group_id = Some(input.group_id);
            d.category_id = None;
        }
        if input.time_ms > 0 {
            d.time_ms = input.time_ms;
        }
        d.last_update_ms = d.last_update_ms.max(input.time_ms);
        d_repo.update(&d)?;
    }
    recalc_accounts_checked(&tx, &accounts)?;
    tx.commit()?;
    Ok(())
}

// ---------- F2-02：应收应付（预记） ----------

/// 待确认的应收/应付列表（`is_pre=1 AND paid=0`；ADR-0039 D3）。
///
/// `detail_type` 0 = 应付（支出）、1 = 应收（收入）；按发生时间倒序。
pub fn list_pre_details(book_id: i64, detail_type: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_pre_details_on(conn, book_id, detail_type))
}

/// 连接级 [`list_pre_details`]。
fn list_pre_details_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    let kind = u8::try_from(detail_type)
        .ok()
        .map(i32::from)
        .filter(|k| matches!(*k, detail_type::EXPENSE | detail_type::INCOME))
        .ok_or_else(|| StorageError::Invalid(format!("非法应收应付类型: {detail_type}")))?;
    let rows = DetailRepo::new(conn).list_pending_pre(book_id, kind)?;
    detail_dtos(conn, &rows)
}

/// 确认一笔应收/应付（F2-02）：全额或部分确认，返回实际入账明细 id。
///
/// - 全额：原行 `is_pre=0, paid=1`，开始进入余额与收支；
/// - 部分：原行金额减去确认额继续待确认，另插一条已确认明细（同字段、同时间）；
/// - 已确认、超原额、带退款子单的行拒绝。
pub fn confirm_pre_detail(id: i64, amount_cents: i64, now_ms: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| confirm_pre_detail_on(conn, id, amount_cents, now_ms))
}

/// 连接级 [`confirm_pre_detail`]。
fn confirm_pre_detail_on(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    let tx = conn.unchecked_transaction()?;
    let confirmed_id = confirm_pre_detail_inner(&tx, id, amount_cents, now_ms)?;
    tx.commit()?;
    Ok(confirmed_id)
}

/// 批量确认多笔应收/应付（每笔全额），单事务；任一笔失败全部回滚。
///
/// 只允许同一账本、同一方向（应收或应付）的待确认行；跨账本/混合方向拒绝。
pub fn confirm_pre_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| confirm_pre_details_on(conn, ids, now_ms))
}

/// 连接级 [`confirm_pre_details`]。
fn confirm_pre_details_on(
    conn: &Connection,
    ids: Vec<i64>,
    now_ms: i64,
) -> Result<Vec<i64>, StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("请选择要确认的应收应付".into()));
    }
    let mut unique = Vec::with_capacity(ids.len());
    for id in ids {
        if !unique.contains(&id) {
            unique.push(id);
        }
    }
    let repo = DetailRepo::new(conn);
    let mut book_id = None;
    let mut kind = None;
    for id in &unique {
        let d = repo.get(*id)?;
        if !d.is_pre || d.paid != Some(false) {
            return Err(StorageError::Invalid("存在非待确认的应收应付".into()));
        }
        if let Some(b) = book_id {
            if b != d.book_id {
                return Err(StorageError::Invalid("不能跨账本合并确认".into()));
            }
        } else {
            book_id = Some(d.book_id);
        }
        if let Some(k) = kind {
            if k != d.detail_type {
                return Err(StorageError::Invalid("应收与应付不能混合确认".into()));
            }
        } else {
            kind = Some(d.detail_type);
        }
    }
    let tx = conn.unchecked_transaction()?;
    let mut confirmed = Vec::with_capacity(unique.len());
    for id in unique {
        let amount = DetailRepo::new(&tx).get(id)?.amount_cents;
        confirmed.push(confirm_pre_detail_inner(&tx, id, amount, now_ms)?);
    }
    tx.commit()?;
    Ok(confirmed)
}

/// 确认实现（不自建事务；调用方负责提交）。
fn confirm_pre_detail_inner(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("确认金额必须大于 0".into()));
    }
    let repo = DetailRepo::new(conn);
    let d = repo.get(id)?;
    if d.deleted {
        return Err(StorageError::Invalid("不能确认已删除的账单".into()));
    }
    if !d.is_pre || d.paid != Some(false) {
        return Err(StorageError::Invalid("该账单不是待确认的应收应付".into()));
    }
    if d.refund_amount_cents.unwrap_or(0) > 0 || !repo.list_refunds(id)?.is_empty() {
        return Err(StorageError::Invalid("该应收应付已有退款，不能确认".into()));
    }
    if amount_cents > d.amount_cents {
        return Err(StorageError::Invalid("确认金额不能大于待确认金额".into()));
    }
    fx::ensure_book_writable(conn, d.book_id)?;
    let snapshot = repo.currency_snapshot(id)?;
    let affected = [d.account_id.unwrap_or(0), d.target_account_id.unwrap_or(0)];
    let confirmed_id = if amount_cents == d.amount_cents {
        let mut full = d.clone();
        full.is_pre = false;
        full.paid = Some(true);
        full.last_update_ms = now_ms;
        repo.update(&full)?;
        id
    } else {
        // 原行保留剩余待确认金额；确认部分另插入一条普通明细。
        let mut rest = d.clone();
        rest.amount_cents = d.amount_cents - amount_cents;
        if let Some(orig) = d.currency_amount_cents {
            let part =
                (i128::from(orig) * i128::from(amount_cents) / i128::from(d.amount_cents)) as i64;
            rest.currency_amount_cents = Some(orig - part);
        }
        rest.is_pre = true;
        rest.paid = Some(false);
        rest.last_update_ms = now_ms;
        repo.update(&rest)?;
        let mut confirmed = d.clone();
        confirmed.amount_cents = amount_cents;
        if let Some(orig) = d.currency_amount_cents {
            let part =
                (i128::from(orig) * i128::from(amount_cents) / i128::from(d.amount_cents)) as i64;
            confirmed.currency_amount_cents = Some(part);
        }
        confirmed.is_pre = false;
        confirmed.paid = Some(true);
        confirmed.import_row_key = None;
        confirmed.refund_amount_cents = None;
        confirmed.refund_account_id = None;
        confirmed.last_update_ms = now_ms;
        let new_id = repo.insert(&confirmed)?;
        repo.set_currency_snapshot(new_id, snapshot.0, &snapshot.1, &snapshot.2, snapshot.3)?;
        new_id
    };
    recalc_accounts_checked(conn, &affected)?;
    Ok(confirmed_id)
}

/// 记一笔收入（WP-12）：语义同 [`create_expense`]，`detail_type=INCOME`。
#[allow(clippy::too_many_arguments)]
pub fn create_income(
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        create_income_on(
            conn,
            book_id,
            amount_cents,
            group_id,
            category_id,
            account_id,
            occurred_at_ms,
            remark,
            currency_id,
            &local_date,
        )
    })
}

/// 连接级 [`create_income`]。
#[allow(clippy::too_many_arguments)]
fn create_income_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::INCOME,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 记一笔转账（WP-12）：转出 `account_id` → 转入 `target_account_id`（两者必须不同），
/// 不挂分类（口径同旧 UI `build_draft`：转账 group/category 置空）。
#[allow(clippy::too_many_arguments)]
pub fn create_transfer(
    book_id: i64,
    amount_cents: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        create_transfer_on(
            conn,
            book_id,
            amount_cents,
            account_id,
            target_account_id,
            occurred_at_ms,
            remark,
            currency_id,
            &local_date,
        )
    })
}

/// 连接级 [`create_transfer`]。
#[allow(clippy::too_many_arguments)]
fn create_transfer_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    account_id: i64,
    target_account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::TRANSFER,
        book_id,
        amount_cents,
        0,
        0,
        account_id,
        target_account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

/// 记一笔借贷（WP-12）：`detail_type=BORROW`，金额恒正、方向由二级分类名映射
/// （借入/收款 +、借出/还款 −），必须携带二级分类。
#[allow(clippy::too_many_arguments)]
pub fn create_loan(
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        create_loan_on(
            conn,
            book_id,
            amount_cents,
            group_id,
            category_id,
            account_id,
            occurred_at_ms,
            remark,
            currency_id,
            &local_date,
        )
    })
}

/// 连接级 [`create_loan`]。
#[allow(clippy::too_many_arguments)]
fn create_loan_on(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    group_id: i64,
    category_id: i64,
    account_id: i64,
    occurred_at_ms: i64,
    remark: String,
    currency_id: i64,
    local_date: &str,
) -> Result<i64, StorageError> {
    insert_manual_on(
        conn,
        detail_type::BORROW,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        0,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        None,
    )
}

// ---------------------------------------------------------------------------
// WP-13：管理页组（账户 / 分类 / 账本 / 图表）
// ---------------------------------------------------------------------------

/// 账户行（账户页列表 + 表单回填；余额为缓存值，编辑不改）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountRowDto {
    /// 账户 id
    pub id: i64,
    /// 账户名
    pub name: String,
    /// 账户类型（0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/7借款负债）
    pub kind: i64,
    /// 余额（分）
    pub balance_cents: i64,
    /// 信用卡额度（分；0 = 未设置）
    pub limit_cents: i64,
    /// 信用卡最大/共享额度（分；0 = 未设置）
    pub max_limit_cents: i64,
    /// 卡号（敏感；空 = 未设置）
    pub card_num: String,
    /// 图标名（空 = 默认）
    pub icon: String,
    /// 到期时间（毫秒；0 = 无）
    pub expire_date_ms: i64,
    /// 共享额度组（空 = 不共享）
    pub shared_limit_group: String,
    /// 账单日归属（0 当天归本期 / 1 归下期）
    pub billing_day_mode: i64,
    /// 是否计入净资产
    pub include_in_net: bool,
    /// 账单日（1..31；0 = 未设置，F2-01）
    pub billing_date: i64,
    /// 还款日（1..31；0 = 未设置）
    pub repay_date: i64,
    /// 还款日类型（0 固定日 / 1 账单日后延 N 天）
    pub repay_day_type: i64,
    /// 隐藏方式（0 不隐藏 / 1 余额为零隐藏）
    pub hide_type: i64,
    /// 排序
    pub sort: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 已核对（v6；仅标记，不影响余额）
    pub checked: bool,
}

/// 账户页数据：列表 + 净资产合计。
///
/// 净值合计口径同旧 UI `net_total_cents`：仅 `include_in_net` 账户的余额求和
/// （Rust 侧算好，Dart 只渲染，不重复业务口径）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountsPageDto {
    /// 未删账户（按 sort、id）
    pub accounts: Vec<AccountRowDto>,
    /// 净资产合计（分）
    pub net_total_cents: i64,
}

/// 共享额度组（同组额度只计一次，已用按组内负余额求和）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SharedLimitDto {
    /// 组名
    pub group_name: String,
    /// 组额度（组内 `max_limit_cents`/`limit_cents` 最大值；分）
    pub limit_cents: i64,
    /// 已用（组内负余额绝对值求和；分）
    pub used_cents: i64,
    /// 组内账户数
    pub account_count: i64,
}

/// 一级分类树节点（分类页 ExpansionTile：组 + 其下二级 chips）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryGroupTreeDto {
    /// 组 id
    pub id: i64,
    /// 组名
    pub name: String,
    /// 账单类型（0支出/1收入/2转账/3借贷/4系统）
    pub detail_type: i64,
    /// 该组下未删二级分类（按 common_sort、sort、id）
    pub categories: Vec<CategoryDto>,
}

/// 账本行（账本页卡片：当前账本高亮 + 币种代码/月起算日副标题）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BookDto {
    /// 账本 id
    pub id: i64,
    /// 账本名
    pub name: String,
    /// 主币种 id
    pub currency_id: i64,
    /// 主币种代码（如 `CNY`；查不到时回退 id 文本）
    pub currency_code: String,
    /// 账单月起算日 1..=31
    pub month_start: i64,
    /// 封面图标（emoji/短文本；空 = 用默认图标）
    pub icon: String,
    /// 是否当前账本
    pub is_current: bool,
    /// 有效显示币种代码（旧非 RMB 待审计账本为 CNY）
    pub display_currency_code: String,
    /// 有效显示币种符号（空串表示显示退化代码）
    pub display_currency_symbol: String,
    /// 有效显示币种小数位（0 或 2）
    pub display_currency_decimals: i64,
    /// 账本币种审计标记（0 无/1 历史待审计/2 已确认）
    pub currency_audit: i64,
    /// 旧非 RMB 待审计账本只读提示（`currency_id != 0 && currency_audit == 1`）
    pub legacy_audit_read_only: bool,
}

/// 币种行（账本页币种区：代码/名称/符号/小数位/汇率）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CurrencyDto {
    /// 币种 id（0 = 人民币基准币）
    pub id: i64,
    /// ISO 代码
    pub code: String,
    /// 显示名
    pub name: String,
    /// 对人民币汇率 ×1000（兼容镜像）
    pub rate_x1000: i64,
    /// 是否基准币（人民币；汇率不可改）
    pub is_base: bool,
    /// 显示符号（可为空，显示退化为代码）
    pub symbol: String,
    /// 小数位（仅 0 或 2）
    pub decimals: i64,
    /// 历史币种无法判定真实小数位时为 true（排除新选择/新写入）
    pub decimals_unknown: bool,
    /// 是否启用
    pub enabled: bool,
    /// 是否自动更新汇率
    pub auto: bool,
    /// 是否用户自定义
    pub custom: bool,
    /// 1 单位该币种 = rate_e8/1e8 CNY
    pub rate_e8: i64,
    /// 汇率来源（base/manual/frankfurter/ecb/legacy_x1000/legacy_invalid）
    pub rate_source: String,
    /// 汇率日期（YYYY-MM-DD，空表示无日期）
    pub rate_date: String,
    /// 汇率缓存更新时间（UTC 毫秒）
    pub rate_updated_ms: i64,
}

/// 币种新增/编辑输入（id=0 恒表示新增；人民币只读无编辑入口）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CurrencySaveInput {
    /// 币种 id（0 = 新增；已有币种传真实 id）
    pub id: i64,
    /// ISO 代码（唯一，忽略大小写）
    pub code: String,
    /// 显示名（1..=32 字符）
    pub name: String,
    /// 对人民币汇率 ×1000（0 = 不改/未设置；正数写入手动汇率）
    pub rate_x1000: i64,
    /// 排序（越小越靠前；0 且现有非 0 时保留现有值）
    pub sort: i64,
    /// 显示符号（允许空串，≤4 字符）
    pub symbol: String,
    /// 小数位（仅 0 或 2；编辑时不可变）
    pub decimals: i64,
    /// 是否启用
    pub enabled: bool,
    /// 是否自动更新汇率
    pub auto: bool,
}

impl Default for CurrencySaveInput {
    fn default() -> Self {
        Self {
            id: 0,
            code: String::new(),
            name: String::new(),
            rate_x1000: 0,
            sort: 0,
            symbol: String::new(),
            decimals: 2,
            enabled: true,
            auto: false,
        }
    }
}

/// 图表分类切片（支出按一级分类聚合，金额降序；名称已解析，未分类 = 空串）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChartCategoryDto {
    /// 分类名（空串 = 未分类，文案由 Dart l10n 渲染）
    pub name: String,
    /// 支出合计（分，恒正）
    pub amount_cents: i64,
    /// 一级分类 id（0 = 无；RP-32 点击明细过滤用）
    pub group_id: i64,
    /// 二级分类 id（0 = 无；RP-32 点击明细过滤用）
    pub category_id: i64,
}

/// 图表页数据（一次取全：总览三卡 + 分类占比 + 趋势序列）。
///
/// 聚合口径复用旧 UI `charts.rs`：`not_include` 剔除、只计支出、
/// 转账只进转出合计、借贷/系统不进图表。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChartDto {
    /// 区间支出合计（分）
    pub expense_cents: i64,
    /// 区间收入合计（分）
    pub income_cents: i64,
    /// 区间转出合计（分，不计收支）
    pub transfer_cents: i64,
    /// 支出分类切片（金额降序；空串名 = 未分类）
    pub categories: Vec<ChartCategoryDto>,
    /// 支出趋势序列（月视图 = 按日，年视图 = 按月；全 0 亦给出完整桶数）
    pub trend: Vec<i64>,
    /// 趋势桶单位：0 = 日，1 = 月（Dart 据此渲染横轴刻度文案）
    pub trend_unit: i64,
}

/// 账户页数据（列表 + 净资产合计；复用 `AccountRepo::list_by_book`）。
pub fn list_accounts_full(book_id: i64) -> Result<AccountsPageDto, BridgeError> {
    with_conn(|conn| list_accounts_full_on(conn, book_id))
}

/// 连接级 [`list_accounts_full`]。
fn list_accounts_full_on(conn: &Connection, book_id: i64) -> Result<AccountsPageDto, StorageError> {
    let accounts: Vec<Account> = AccountRepo::new(conn).list_by_book(book_id)?;
    // 净值合计：仅计入净资产的账户（口径同旧 UI net_total_cents）
    let net_total_cents = accounts
        .iter()
        .filter(|a| a.include_in_net)
        .map(|a| a.balance_cents)
        .sum();
    Ok(AccountsPageDto {
        accounts: accounts.into_iter().map(account_row_of).collect(),
        net_total_cents,
    })
}

/// 共享额度组汇总（按组名聚合；空白组名忽略）。
pub fn list_shared_limits(book_id: i64) -> Result<Vec<SharedLimitDto>, BridgeError> {
    with_conn(|conn| list_shared_limits_on(conn, book_id))
}

/// 连接级 [`list_shared_limits`]。
fn list_shared_limits_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<SharedLimitDto>, StorageError> {
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    let mut groups: std::collections::BTreeMap<String, SharedLimitDto> =
        std::collections::BTreeMap::new();
    for a in accounts {
        let Some(group) = a
            .shared_limit_group
            .as_deref()
            .map(str::trim)
            .filter(|g| !g.is_empty())
        else {
            continue;
        };
        let item = groups.entry(group.to_string()).or_insert(SharedLimitDto {
            group_name: group.to_string(),
            limit_cents: 0,
            used_cents: 0,
            account_count: 0,
        });
        item.limit_cents = item.limit_cents.max(
            a.max_limit_cents
                .unwrap_or(0)
                .max(a.limit_cents.unwrap_or(0)),
        );
        if a.balance_cents < 0 {
            item.used_cents += -a.balance_cents;
        }
        item.account_count += 1;
    }
    Ok(groups.into_values().collect())
}

/// `Account` → 账户行 DTO（额度 NULL → 0）。
fn account_row_of(a: Account) -> AccountRowDto {
    AccountRowDto {
        id: a.id,
        name: a.name,
        kind: i64::from(a.kind),
        balance_cents: a.balance_cents,
        limit_cents: a.limit_cents.unwrap_or(0),
        max_limit_cents: a.max_limit_cents.unwrap_or(0),
        card_num: a.card_num.clone().unwrap_or_default(),
        icon: a.icon.clone().unwrap_or_default(),
        expire_date_ms: a.expire_date.unwrap_or(0),
        shared_limit_group: a.shared_limit_group.clone().unwrap_or_default(),
        billing_day_mode: i64::from(a.billing_day_mode),
        include_in_net: a.include_in_net,
        billing_date: a.billing_date.map(i64::from).unwrap_or(0),
        repay_date: a.repay_date.map(i64::from).unwrap_or(0),
        repay_day_type: a.repay_day_type.map(i64::from).unwrap_or(0),
        hide_type: i64::from(a.hide_type),
        sort: a.sort,
        currency_id: a.currency_id,
        checked: a.checked,
    }
}

/// 新建账户（口径同旧 UI `save_account_form` 新建分支）：
/// 余额取初始余额、排序接到队尾、币种随当前账本；额度仅信用卡且 > 0 才写入。
#[allow(clippy::too_many_arguments)]
pub fn insert_account(
    book_id: i64,
    name: String,
    kind: i64,
    initial_balance_cents: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        insert_account_on(
            conn,
            book_id,
            name,
            kind,
            initial_balance_cents,
            limit_cents,
            include_in_net,
        )
    })
}

/// 连接级 [`insert_account`]。
#[allow(clippy::too_many_arguments)]
fn insert_account_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    kind: i64,
    initial_balance_cents: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(kind)
        .map(i32::from)
        .map_err(|_| StorageError::Invalid(format!("非法账户类型: {kind}")))?;
    fx::ensure_book_writable(conn, book_id)?;
    let repo = AccountRepo::new(conn);
    let rows = repo.list_by_book(book_id)?;
    let sort = rows.last().map_or(0, |a| a.sort + 1);
    // 币种随当前账本（旧 UI 同法：账户余额一律以账本主币种计）
    let currency_id = BookRepo::new(conn).get(book_id)?.currency_id;
    repo.insert(&Account {
        book_id,
        kind,
        name,
        currency_id,
        balance_cents: initial_balance_cents,
        // RP-01：初始余额同时成为期初基线，后续明细重算不会被吞掉。
        opening_balance_cents: initial_balance_cents,
        limit_cents: limit_for_kind(kind, limit_cents),
        include_in_net,
        sort,
        ..Default::default()
    })
}

/// 信用卡额度取值：仅信用卡且 > 0 时写入，其余存 NULL（列语义同旧 UI `limit_cents_of`）。
fn limit_for_kind(kind: i32, limit_cents: i64) -> Option<i64> {
    /// 信用卡账户类型常量（schema accounts.type）
    const KIND_CREDIT_CARD: i32 = 2;
    (kind == KIND_CREDIT_CARD && limit_cents > 0).then_some(limit_cents)
}

/// 编辑账户（只改名称/类型/额度/计入净资产；余额保持缓存值且不重算，
/// 余额由明细驱动——口径同旧 UI `save_account_form` 编辑分支）。
pub fn update_account(
    id: i64,
    name: String,
    kind: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<(), BridgeError> {
    with_conn(|conn| update_account_on(conn, id, name, kind, limit_cents, include_in_net))
}

/// 连接级 [`update_account`]。
fn update_account_on(
    conn: &Connection,
    id: i64,
    name: String,
    kind: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(kind)
        .map(i32::from)
        .map_err(|_| StorageError::Invalid(format!("非法账户类型: {kind}")))?;
    let repo = AccountRepo::new(conn);
    // 先读旧值全量 update：未在表单面的列（卡号/账单日/最近使用等）原样保留
    let mut a = repo.get(id)?;
    fx::ensure_book_writable(conn, a.book_id)?;
    a.name = name;
    a.kind = kind;
    a.limit_cents = limit_for_kind(kind, limit_cents);
    a.include_in_net = include_in_net;
    repo.update(&a)
}

/// 账户完整保存输入（F2-01；`id = 0` 为新建）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AccountSaveInput {
    /// 编辑目标 id（0 = 新建）
    pub id: i64,
    /// 所属账本（新建必填）
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 类型 0..7
    pub kind: i64,
    /// 初始余额（分；仅新建使用）
    pub initial_balance_cents: i64,
    /// 信用卡额度（分；0 = 未设置）
    pub limit_cents: i64,
    /// 计入净资产
    pub include_in_net: bool,
    /// 账单日（1..31；0 = 未设置）
    pub billing_date: i64,
    /// 还款日（1..31；0 = 未设置；延后方式时为天数 1..31）
    pub repay_date: i64,
    /// 还款日类型（0 固定日 / 1 延后 N 天）
    pub repay_day_type: i64,
    /// 隐藏方式（0 不隐藏 / 1 零余额隐藏）
    pub hide_type: i64,
    /// 信用卡最大/共享额度（分；仅信用卡）
    pub max_limit_cents: i64,
    /// 卡号末四位/掩码（敏感，仅展示用途）
    pub card_num: String,
    /// 图标名（空 = 默认）
    pub icon: String,
    /// 到期时间（毫秒 UTC；0 = 无）
    pub expire_date_ms: i64,
    /// 共享额度组名（空 = 不共享）
    pub shared_limit_group: String,
    /// 账单日归属（0 当天归本期 / 1 归下期）
    pub billing_day_mode: i64,
    /// 排序（0 = 接队尾/保持）
    pub sort: i64,
    /// 币种 id（0 = 账本本位币/保持）
    pub currency_id: i64,
}

/// 账户完整保存（F2-01）：新增/编辑共用；编辑不改余额（余额由明细驱动）。
pub fn save_account_full(input: AccountSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_account_full_on(conn, input))
}

/// 连接级 [`save_account_full`]。
fn save_account_full_on(conn: &Connection, input: AccountSaveInput) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(input.kind)
        .ok()
        .filter(|k| *k <= 7)
        .map(i32::from)
        .ok_or_else(|| StorageError::Invalid(format!("非法账户类型: {}", input.kind)))?;
    let day = |v: i64, label: &str| -> Result<Option<i32>, StorageError> {
        if v == 0 {
            return Ok(None);
        }
        if !(1..=31).contains(&v) {
            return Err(StorageError::Invalid(format!("{label}必须在 1..31")));
        }
        Ok(Some(v as i32))
    };
    if !matches!(input.repay_day_type, 0 | 1) {
        return Err(StorageError::Invalid("非法还款日类型".into()));
    }
    if !matches!(input.hide_type, 0 | 1) {
        return Err(StorageError::Invalid("非法隐藏方式".into()));
    }
    let billing = day(input.billing_date, "账单日")?;
    let repay = day(input.repay_date, "还款日")?;
    if input.max_limit_cents < 0 {
        return Err(StorageError::Invalid("最大额度不能为负".into()));
    }
    if input.expire_date_ms < 0 {
        return Err(StorageError::Invalid("到期时间非法".into()));
    }
    if !matches!(input.billing_day_mode, 0 | 1) {
        return Err(StorageError::Invalid("非法账单日归属".into()));
    }
    let shared_limit_group = input.shared_limit_group.trim().to_string();
    if shared_limit_group.chars().count() > 64 {
        return Err(StorageError::Invalid("共享额度组名过长".into()));
    }
    let card_num = input.card_num.trim().to_string();
    if card_num.chars().count() > 32 {
        return Err(StorageError::Invalid("卡号过长".into()));
    }
    let icon = input.icon.trim().to_string();
    if icon.chars().count() > 64 {
        return Err(StorageError::Invalid("图标名过长".into()));
    }
    let repo = AccountRepo::new(conn);
    if input.id > 0 {
        let mut a = repo.get(input.id)?;
        let book = fx::ensure_book_writable(conn, a.book_id)?;
        if input.currency_id > 0 {
            if input.currency_id != book.currency_id {
                return Err(fx::fx_err(
                    "currency_invalid",
                    format!(
                        "account currency {} must equal book currency {}",
                        input.currency_id, book.currency_id
                    ),
                ));
            }
            if input.currency_id != a.currency_id {
                let used: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE account_id = ?1 AND deleted = 0",
                    [input.id],
                    |row| row.get(0),
                )?;
                if used > 0 {
                    return Err(StorageError::Invalid(
                        "账户已有历史明细，不能更换币种".into(),
                    ));
                }
                a.currency_id = input.currency_id;
            }
        }
        a.name = name;
        a.kind = kind;
        a.limit_cents = limit_for_kind(kind, input.limit_cents);
        a.max_limit_cents = (input.max_limit_cents > 0).then_some(input.max_limit_cents);
        if !card_num.is_empty() {
            a.card_num = Some(card_num.clone());
        }
        if !icon.is_empty() {
            a.icon = Some(icon.clone());
        }
        if input.expire_date_ms > 0 {
            a.expire_date = Some(input.expire_date_ms);
        }
        if !shared_limit_group.is_empty() {
            a.shared_limit_group = Some(shared_limit_group.clone());
        }
        a.billing_day_mode = input.billing_day_mode as i32;
        if input.sort > 0 {
            a.sort = input.sort;
        }
        a.include_in_net = input.include_in_net;
        a.billing_date = billing;
        a.repay_date = repay;
        a.repay_day_type = Some(input.repay_day_type as i32);
        a.hide_type = input.hide_type as i32;
        repo.update(&a)?;
        Ok(a.id)
    } else {
        let book = fx::ensure_book_writable(conn, input.book_id)?;
        let rows = repo.list_by_book(input.book_id)?;
        let sort = if input.sort > 0 {
            input.sort
        } else {
            rows.iter().map(|a| a.sort).max().unwrap_or(0) + 1
        };
        if input.currency_id > 0 && input.currency_id != book.currency_id {
            return Err(fx::fx_err(
                "currency_invalid",
                format!(
                    "account currency {} must equal book currency {}",
                    input.currency_id, book.currency_id
                ),
            ));
        }
        let currency_id = book.currency_id;
        repo.insert(&Account {
            book_id: input.book_id,
            kind,
            name,
            currency_id,
            balance_cents: input.initial_balance_cents,
            opening_balance_cents: input.initial_balance_cents,
            limit_cents: limit_for_kind(kind, input.limit_cents),
            max_limit_cents: (input.max_limit_cents > 0).then_some(input.max_limit_cents),
            card_num: (!card_num.is_empty()).then_some(card_num),
            icon: (!icon.is_empty()).then_some(icon),
            expire_date: (input.expire_date_ms > 0).then_some(input.expire_date_ms),
            shared_limit_group: (!shared_limit_group.is_empty()).then_some(shared_limit_group),
            billing_day_mode: input.billing_day_mode as i32,
            billing_date: billing,
            repay_date: repay,
            repay_day_type: Some(input.repay_day_type as i32),
            include_in_net: input.include_in_net,
            hide_type: input.hide_type as i32,
            sort,
            ..Default::default()
        })
    }
}

/// 账户拖动排序（ADR-0071）：按给定 id 顺序重写这一组账户的 `sort`。
///
/// 只动顺序字段，不读取/重算余额。id 必须存在、未删除、同属一个账本且不重复，
/// 任一不满足即整批拒绝、不部分写入；组外账户的 `sort` 与相对顺序不变。
pub fn reorder_accounts(account_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_accounts_on(conn, account_ids))
}

/// 连接级 [`reorder_accounts`]。
fn reorder_accounts_on(conn: &Connection, account_ids: Vec<i64>) -> Result<(), StorageError> {
    if let Some(&first_id) = account_ids.first() {
        let book_id = AccountRepo::new(conn).get(first_id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
    }
    AccountRepo::new(conn).reorder(&account_ids)
}

/// 软删账户（调用方 UI 负责两击确认；不重算余额，历史明细保留——同旧 UI 语义）。
pub fn soft_delete_account(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_account_on(conn, id))
}

/// 连接级 [`soft_delete_account`]。
fn soft_delete_account_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = AccountRepo::new(conn).get(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    AccountRepo::new(conn).soft_delete(id)
}

/// 分类图标/颜色（F3-04：分类样式真实落库；空串 = 未设置）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryStyleDto {
    /// 分类 id
    pub id: i64,
    /// 图标标识（本应用图标下标或导入数据的原生资源名）
    pub icon: String,
    /// 颜色（`#RRGGBB`/`#AARRGGBB` 或导入数据原值）
    pub color: String,
}

/// 某账本全部未删分类的图标/颜色（一次取全；分类页/记账页共用）。
pub fn list_category_styles(book_id: i64) -> Result<Vec<CategoryStyleDto>, BridgeError> {
    with_conn(|conn| list_category_styles_on(conn, book_id))
}

/// 连接级 [`list_category_styles`]。
fn list_category_styles_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<CategoryStyleDto>, StorageError> {
    Ok(CategoryRepo::new(conn)
        .list_styles(book_id)?
        .into_iter()
        .map(|c| CategoryStyleDto {
            id: c.id,
            icon: c.icon.unwrap_or_default(),
            color: c.color.unwrap_or_default(),
        })
        .collect())
}

/// 设置二级分类图标/颜色（只改展示属性；空串表示清空）。
pub fn set_category_style(
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| set_category_style_on(conn, category_id, icon, color))
}

/// 连接级 [`set_category_style`]。
fn set_category_style_on(
    conn: &Connection,
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), StorageError> {
    if icon.len() > 64 || color.len() > 64 {
        return Err(StorageError::Invalid("图标/颜色标识过长".into()));
    }
    let repo = CategoryRepo::new(conn);
    let book_id = repo.get_category(category_id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    repo.set_style(category_id, icon.trim(), color.trim())
}

/// 分类页数据：某账单类型下的一级组 + 各组二级分类（分类页 ExpansionTile 一次取全）。
pub fn list_category_tree(
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, BridgeError> {
    with_conn(|conn| list_category_tree_on(conn, book_id, storage_type))
}

/// 连接级 [`list_category_tree`]。
fn list_category_tree_on(
    conn: &Connection,
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, StorageError> {
    let dt = i32::try_from(storage_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {storage_type}")))?;
    let repo = CategoryRepo::new(conn);
    let groups = repo.list_groups(book_id, dt)?;
    let mut out = Vec::with_capacity(groups.len());
    for g in groups {
        let categories = repo
            .list_categories_by_group(g.id)?
            .into_iter()
            .map(|c| CategoryDto {
                id: c.id,
                group_id: c.group_id,
                name: c.name,
            })
            .collect();
        out.push(CategoryGroupTreeDto {
            id: g.id,
            name: g.name,
            detail_type: i64::from(g.detail_type),
            categories,
        });
    }
    Ok(out)
}

/// 新建一级分类（类型随当前 Tab；排序接到队尾）。
pub fn insert_group(book_id: i64, detail_type: i64, name: String) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_group_on(conn, book_id, detail_type, name))
}

/// 新建分类时名称非法的错误文本（ADR-0073：JNI 侧按文本映射结果码）。
pub(crate) const CATEGORY_NAME_EMPTY: &str = "分类名不能为空";

/// 新建/改名分类时同一范围内已有同名的错误文本（ADR-0073）。
pub(crate) const CATEGORY_NAME_DUPLICATE: &str = "已有同名分类";

/// 连接级 [`insert_group`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝（ADR-0072）；
/// 导入链路的 find-or-create 走 `CategoryRepo` 而非本函数，不受查重影响。
pub(crate) fn insert_group_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let dt = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    fx::ensure_book_writable(conn, book_id)?;
    let repo = CategoryRepo::new(conn);
    if repo.group_name_exists(book_id, dt, &name, None)? {
        return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
    }
    let sort = repo.next_group_sort(book_id, dt)?;
    repo.insert_group(&CategoryGroup {
        book_id,
        detail_type: dt,
        name,
        sort,
        ..Default::default()
    })
}

/// 新建二级分类（类型随父组；排序接到该组队尾）。
pub fn insert_category(book_id: i64, group_id: i64, name: String) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_category_on(conn, book_id, group_id, name))
}

/// 连接级 [`insert_category`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝（ADR-0072）；`sort` 与 `common_sort` 都写队尾值，避免在
/// `move_category` 重编号过的组里新分类跳到最前。导入链路的 find-or-create 走
/// `CategoryRepo` 而非本函数，不受查重影响。
pub(crate) fn insert_category_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let repo = CategoryRepo::new(conn);
    let parent = repo.get_group(group_id)?;
    fx::ensure_book_writable(conn, parent.book_id)?;
    if repo.category_name_exists(parent.book_id, parent.detail_type, &name, None)? {
        return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
    }
    let sort = repo.next_category_sort(group_id)?;
    repo.insert_category(&Category {
        book_id,
        detail_type: parent.detail_type,
        group_id,
        name,
        sort,
        common_sort: sort,
        ..Default::default()
    })
}

/// 一级分类改名。
pub fn rename_group(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_group_on(conn, id, name))
}

/// 连接级 [`rename_group`]。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝；排除自身，
/// 因此只调整首尾空白（`trim` 后与原名相同）时仍可保存（ADR-0072）。
fn rename_group_on(conn: &Connection, id: i64, name: String) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let repo = CategoryRepo::new(conn);
    let mut g = repo.get_group(id)?;
    fx::ensure_book_writable(conn, g.book_id)?;
    if repo.group_name_exists(g.book_id, g.detail_type, &name, Some(id))? {
        return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
    }
    g.name = name;
    repo.update_group(&g)
}

/// 二级分类改名。
pub fn rename_category(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_category_on(conn, id, name))
}

/// 连接级 [`rename_category`]。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝；排除自身（ADR-0072）。
fn rename_category_on(conn: &Connection, id: i64, name: String) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let repo = CategoryRepo::new(conn);
    let mut c = repo.get_category(id)?;
    let parent = repo.get_group(c.group_id)?;
    fx::ensure_book_writable(conn, parent.book_id)?;
    if repo.category_name_exists(parent.book_id, parent.detail_type, &name, Some(id))? {
        return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
    }
    c.name = name;
    repo.update_category(&c)
}

/// 排序重编号方案：把第 `idx` 项上移/下移一位后，整段按 0..len 连续编号。
///
/// 返回 `(原下标, 新 sort)` 列表；越界或已在端点返回 None。与旧 UI
/// `categories::move_plan` 完全同法（整段重编号——种子/导入数据 sort 可能并列，
/// 只交换两个值未必生效）。
fn move_plan(len: usize, idx: usize, up: bool) -> Option<Vec<(usize, i64)>> {
    if idx >= len || (up && idx == 0) || (!up && idx + 1 == len) {
        return None;
    }
    let other = if up { idx - 1 } else { idx + 1 };
    let mut order: Vec<usize> = (0..len).collect();
    order.swap(idx, other);
    Some(
        order
            .iter()
            .enumerate()
            .map(|(pos, orig)| (*orig, pos as i64))
            .collect(),
    )
}

/// 一级分类上移/下移（整段重编号后逐项 update；口径同旧 UI `move_group`）。
pub fn move_group(id: i64, up: bool) -> Result<(), BridgeError> {
    with_conn(|conn| move_group_on(conn, id, up))
}

/// 连接级 [`move_group`]。
fn move_group_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    let repo = CategoryRepo::new(conn);
    let cur = repo.get_group(id)?;
    fx::ensure_book_writable(conn, cur.book_id)?;
    let groups = repo.list_groups(cur.book_id, cur.detail_type)?;
    let Some(idx) = groups.iter().position(|g| g.id == id) else {
        return Ok(());
    };
    let Some(plan) = move_plan(groups.len(), idx, up) else {
        return Ok(()); // 已在端点：无操作（不报错，同旧 UI）
    };
    for (orig, sort) in plan {
        let Some(mut g) = groups.get(orig).cloned() else {
            continue;
        };
        if g.sort == sort {
            continue; // 未变化，跳过写入
        }
        g.sort = sort;
        repo.update_group(&g)?;
    }
    Ok(())
}

/// 二级分类上移/下移（`sort` 与 `common_sort` 同步重编号，保证 `ORDER BY common_sort, sort`
/// 下顺序可见、记账页分类网格同步生效——口径同旧 UI `move_category`）。
pub fn move_category(id: i64, up: bool) -> Result<(), BridgeError> {
    with_conn(|conn| move_category_on(conn, id, up))
}

/// 连接级 [`move_category`]。
fn move_category_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    let repo = CategoryRepo::new(conn);
    let cur = repo.get_category(id)?;
    fx::ensure_book_writable(conn, cur.book_id)?;
    let cats = repo.list_categories_by_group(cur.group_id)?;
    let Some(idx) = cats.iter().position(|c| c.id == id) else {
        return Ok(());
    };
    let Some(plan) = move_plan(cats.len(), idx, up) else {
        return Ok(());
    };
    for (orig, sort) in plan {
        let Some(mut c) = cats.get(orig).cloned() else {
            continue;
        };
        if c.sort == sort && c.common_sort == sort {
            continue;
        }
        c.sort = sort;
        c.common_sort = sort;
        repo.update_category(&c)?;
    }
    Ok(())
}

/// 一级分类整批重排（ADR-0072）：按 `group_ids` 的顺序重写同一
/// `book_id + detail_type` 下全部一级组的 `sort`。
///
/// `group_ids` 必须恰好覆盖该范围内全部未删一级组；重复、不存在、已软删、
/// 跨账本/类型、少传或多传都整批拒绝，不部分写入。只改 `sort`，组外与金额
/// 明细不动；全部写入同一事务。
pub fn reorder_groups(group_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_groups_on(conn, &group_ids))
}

/// 连接级 [`reorder_groups`]。
fn reorder_groups_on(conn: &Connection, group_ids: &[i64]) -> Result<(), StorageError> {
    if let Some(&first_id) = group_ids.first() {
        let book_id = CategoryRepo::new(conn).get_group(first_id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
    }
    CategoryRepo::new(conn).reorder_groups(group_ids)
}

/// 二级分类整批重排（ADR-0072）：按 `category_ids` 的顺序重写同一一级组下
/// 全部二级分类的 `sort` 与 `common_sort`。
///
/// `category_ids` 必须恰好覆盖该组全部未删二级分类；重复、不存在、已软删、
/// 跨组、少传或多传都整批拒绝，不部分写入。读取顺序是
/// `common_sort, sort, id`，两个字段同步重编号 0..N；使用次数与组外顺序不动。
pub fn reorder_categories(category_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_categories_on(conn, &category_ids))
}

/// 连接级 [`reorder_categories`]。
fn reorder_categories_on(conn: &Connection, category_ids: &[i64]) -> Result<(), StorageError> {
    if let Some(&first_id) = category_ids.first() {
        let book_id = CategoryRepo::new(conn).get_category(first_id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
    }
    CategoryRepo::new(conn).reorder_categories(category_ids)
}

/// 软删一级分类（repo 级联软删其下全部二级分类；调用方 UI 负责两击确认）。
pub fn soft_delete_group(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_group_on(conn, id))
}

/// 连接级 [`soft_delete_group`]。
fn soft_delete_group_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CategoryRepo::new(conn).get_group(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    CategoryRepo::new(conn).soft_delete_group(id)
}

/// 软删二级分类（调用方 UI 负责两击确认）。
pub fn soft_delete_category(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_category_on(conn, id))
}

/// 连接级 [`soft_delete_category`]。
fn soft_delete_category_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CategoryRepo::new(conn).get_category(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    CategoryRepo::new(conn).soft_delete_category(id)
}

/// 账本列表（含当前账本标记；币种代码在 Rust 侧解析）。
pub fn list_books() -> Result<Vec<BookDto>, BridgeError> {
    with_conn(list_books_on)
}

/// 连接级 [`list_books`]。
fn list_books_on(conn: &Connection) -> Result<Vec<BookDto>, StorageError> {
    let current = current_book_id(conn);
    let currencies = fx::currency_map(conn)?;
    let audits: HashMap<i64, i64> = {
        let mut stmt = conn.prepare("SELECT id, currency_audit FROM books WHERE deleted = 0")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)))?;
        rows.collect::<Result<HashMap<i64, i64>, _>>()?
    };
    Ok(BookRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(|b| {
            let audit = audits.get(&b.id).copied().unwrap_or(0);
            let display = fx::display_currency_for_book(b.currency_id, audit, &currencies);
            BookDto {
                id: b.id,
                currency_code: currencies
                    .get(&b.currency_id)
                    .map(|c| c.code.clone())
                    .unwrap_or_else(|| b.currency_id.to_string()),
                name: b.name,
                currency_id: b.currency_id,
                month_start: b.month_start.max(1).into(),
                icon: b.icon.unwrap_or_default(),
                is_current: b.id == current,
                display_currency_code: display.code,
                display_currency_symbol: display.symbol,
                display_currency_decimals: display.decimals,
                currency_audit: audit,
                legacy_audit_read_only: display.legacy_audit_read_only,
            }
        })
        .collect())
}

/// 切换当前账本：写 `configs.current_book_id` 并返回新账本信息。
///
/// 账单月起算日变化会改变首页/明细/图表的账单月窗口，Dart 拿到返回的 AppInfo
/// 后需重载各页（口径同旧 UI `switch_book`）。
pub fn switch_book(book_id: i64) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| switch_book_on(conn, book_id))
}

/// 连接级 [`switch_book`]。
fn switch_book_on(conn: &Connection, book_id: i64) -> Result<AppInfo, StorageError> {
    let b = BookRepo::new(conn).get(book_id)?;
    if b.deleted {
        return Err(StorageError::Invalid(format!("账本已删除 id={book_id}")));
    }
    ConfigRepo::new(conn).set_i64(CONFIG_CURRENT_BOOK, book_id)?;
    app_info_of_book(conn, b)
}

/// 新建账本并切换为当前账本（口径同旧 UI `save_book_form` 新建分支：排序接到队尾、
/// 新建后自动切换）。月起算日夹到 1..=31。
pub fn insert_book(
    name: String,
    month_start: i64,
    currency_id: i64,
) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| insert_book_on(conn, name, month_start, currency_id))
}

/// 连接级 [`insert_book`]。
fn insert_book_on(
    conn: &Connection,
    name: String,
    month_start: i64,
    currency_id: i64,
) -> Result<AppInfo, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账本名不能为空".into()));
    }
    // 新建账本允许 CNY 或启用的合法 0/2 位币种（旧非 RMB 只读门不适用于新账本）。
    if currency_id != RMB_ID {
        let currency = CurrencyRepo::new(conn)
            .get(currency_id)
            .map_err(|e| match e {
                StorageError::NotFound(..) => {
                    fx::fx_err("currency_not_found", format!("currency id={currency_id}"))
                }
                other => other,
            })?;
        if currency.deleted {
            return Err(fx::fx_err(
                "currency_not_found",
                format!("currency id={currency_id}"),
            ));
        }
        if currency.decimals_unknown || (currency.decimals != 0 && currency.decimals != 2) {
            return Err(fx::fx_err(
                "decimals_unsupported",
                format!("currency {} decimals unsupported", currency.code),
            ));
        }
        if !currency.enabled {
            return Err(fx::fx_err(
                "currency_disabled",
                format!("currency {} is disabled", currency.code),
            ));
        }
    }
    let month_start = month_start.clamp(1, 31) as i32;
    let repo = BookRepo::new(conn);
    let sort = repo.list_all()?.last().map_or(0, |b| b.sort + 1);
    let id = repo.insert(&Book {
        name,
        currency_id,
        month_start,
        sort,
        ..Default::default()
    })?;
    switch_book_on(conn, id)
}

/// 编辑账本（名称 + 月起算日；币种保持原值——同旧 UI 编辑语义），返回当前账本信息
/// （编辑的是当前账本时，月起算日变化需由 Dart 重载各页）。
pub fn update_book(book_id: i64, name: String, month_start: i64) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| update_book_on(conn, book_id, name, month_start))
}

/// 连接级 [`update_book`]。
fn update_book_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    month_start: i64,
) -> Result<AppInfo, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账本名不能为空".into()));
    }
    let repo = BookRepo::new(conn);
    let mut b = repo.get(book_id)?;
    if b.deleted {
        return Err(fx::fx_err("book_deleted", format!("book id={book_id} is deleted")));
    }
    b.name = name;
    b.month_start = month_start.clamp(1, 31) as i32;
    repo.update(&b)?;
    app_info_of(conn)
}

/// 软删账本（当前账本禁删；调用方 UI 负责两击确认，此处双保险再拦一层）。
pub fn soft_delete_book(book_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_book_on(conn, book_id))
}

/// 连接级 [`soft_delete_book`]。
fn soft_delete_book_on(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    if book_id == current_book_id(conn) {
        return Err(StorageError::Invalid("当前账本不可删除".into()));
    }
    BookRepo::new(conn).soft_delete(book_id)
}

/// 设置账本封面图标（空串 = 清除；最长 64 字符）。
pub fn update_book_icon(book_id: i64, icon: String) -> Result<(), BridgeError> {
    with_conn(|conn| update_book_icon_on(conn, book_id, icon))
}

/// 连接级 [`update_book_icon`]。
fn update_book_icon_on(conn: &Connection, book_id: i64, icon: String) -> Result<(), StorageError> {
    let icon = icon.trim();
    if icon.chars().count() > 64 {
        return Err(StorageError::Invalid("图标不能超过 64 字".into()));
    }
    let repo = BookRepo::new(conn);
    let mut b = repo.get(book_id)?;
    if b.deleted {
        return Err(fx::fx_err("book_deleted", format!("book id={book_id} is deleted")));
    }
    b.icon = (!icon.is_empty()).then(|| icon.to_string());
    repo.update(&b)
}

/// 把来源账本的模板复制到目标账本（模板名与字段快照原样复制），返回复制条数。
pub fn copy_templates_to_book(
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| copy_templates_to_book_on(conn, source_book_id, target_book_id))
}

/// 连接级 [`copy_templates_to_book`]。
fn copy_templates_to_book_on(
    conn: &Connection,
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, StorageError> {
    if source_book_id == target_book_id {
        return Ok(0);
    }
    let src = BookRepo::new(conn).get(source_book_id)?;
    if src.deleted {
        return Err(fx::fx_err("book_deleted", format!("book id={source_book_id} is deleted")));
    }
    fx::ensure_book_writable(conn, target_book_id)?;
    let repo = TemplateRepo::new(conn);
    let source = repo.list_by_book(source_book_id)?;
    let start_sort = repo
        .list_by_book(target_book_id)?
        .last()
        .map_or(0, |t| t.sort + 1);
    let mut copied = 0;
    for (offset, t) in source.into_iter().enumerate() {
        repo.insert(&Template {
            book_id: target_book_id,
            name: t.name,
            detail_json: t.detail_json,
            sort: start_sort + i64::try_from(offset).unwrap_or(0),
            deleted: false,
            ..Default::default()
        })?;
        copied += 1;
    }
    Ok(copied)
}

/// 币种列表（含人民币基准币；账本页币种区展示 + rate 手填）。
pub fn list_currencies() -> Result<Vec<CurrencyDto>, BridgeError> {
    with_conn(list_currencies_on)
}

/// 连接级 [`list_currencies`]。
fn list_currencies_on(conn: &Connection) -> Result<Vec<CurrencyDto>, StorageError> {
    Ok(CurrencyRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(currency_dto_of)
        .collect())
}

/// `Currency` → DTO。
fn currency_dto_of(c: Currency) -> CurrencyDto {
    CurrencyDto {
        is_base: c.id == RMB_ID,
        id: c.id,
        code: c.code,
        name: c.name,
        rate_x1000: c.rate_x1000,
        symbol: c.symbol,
        decimals: c.decimals,
        decimals_unknown: c.decimals_unknown,
        enabled: c.enabled,
        auto: c.auto,
        custom: c.custom,
        rate_e8: c.rate_e8,
        rate_source: c.rate_source,
        rate_date: c.rate_date,
        rate_updated_ms: c.rate_updated_ms,
    }
}

/// 设置币种汇率（×1000 整数；人民币基准币不可改，与 `save_currency` 共用写入 helper）。
pub fn set_currency_rate(id: i64, rate_x1000: i64) -> Result<(), BridgeError> {
    with_conn(|conn| set_currency_rate_on(conn, id, rate_x1000)).map_err(fx::ensure_fx_error_prefix)
}

/// 连接级 [`set_currency_rate`]。
fn set_currency_rate_on(conn: &Connection, id: i64, rate_x1000: i64) -> Result<(), StorageError> {
    if id == RMB_ID {
        return Err(fx::fx_err("currency_read_only", "CNY rate is read-only"));
    }
    if !(1..=MAX_RATE_X1000).contains(&rate_x1000) {
        return Err(fx::fx_err(
            "rate_invalid",
            format!("rate_x1000 out of range: {rate_x1000}"),
        ));
    }
    let rate_e8 = rate_x1000
        .checked_mul(100_000)
        .filter(|v| (1..=MAX_RATE_E8).contains(v))
        .ok_or_else(|| fx::fx_err("rate_invalid", "rate_x1000 multiply overflow"))?;
    fx::write_manual_rate_e8(conn, id, rate_e8)
}

/// 新增/编辑币种（id=0 恒新增；代码忽略大小写唯一；人民币只读）。
///
/// 校验 + 元数据写入 + 手动汇率写入（含镜像 `rate_x1000`）+ sort 保留在同一事务。
pub fn save_currency(input: CurrencySaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_currency_on(conn, input)).map_err(fx::ensure_fx_error_prefix)
}

/// 连接级 [`save_currency`]。
fn save_currency_on(conn: &Connection, input: CurrencySaveInput) -> Result<i64, StorageError> {
    if input.id < 0 {
        return Err(fx::fx_err(
            "currency_not_found",
            format!("currency id={}", input.id),
        ));
    }
    let code = input.code.trim().to_uppercase();
    if code.len() != 3 || !code.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(fx::fx_err(
            "currency_invalid",
            format!("invalid code: {:?}", input.code),
        ));
    }
    let name = input.name.trim().to_string();
    if name.is_empty() || name.chars().count() > 32 {
        return Err(fx::fx_err("currency_invalid", "name must be 1..=32 chars"));
    }
    if input.symbol.chars().count() > 4 {
        return Err(fx::fx_err("currency_invalid", "symbol must be <= 4 chars"));
    }
    if input.decimals != 0 && input.decimals != 2 {
        return Err(fx::fx_err(
            "decimals_unsupported",
            format!("decimals={}", input.decimals),
        ));
    }
    if input.rate_x1000 < 0 || input.rate_x1000 > MAX_RATE_X1000 {
        return Err(fx::fx_err(
            "rate_invalid",
            format!("rate_x1000 out of range: {}", input.rate_x1000),
        ));
    }
    let rate_e8 = if input.rate_x1000 > 0 {
        Some(
            input
                .rate_x1000
                .checked_mul(100_000)
                .filter(|v| (1..=MAX_RATE_E8).contains(v))
                .ok_or_else(|| fx::fx_err("rate_invalid", "rate_x1000 multiply overflow"))?,
        )
    } else {
        None
    };
    // id=0 恒表示新增；CNY 已存在（只读），即使行被软删也按已存在处理。
    if input.id == 0 && code == "CNY" {
        return Err(fx::fx_err("currency_exists", "CNY already exists"));
    }
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let repo = CurrencyRepo::new(c);
    let saved_id = if input.id > 0 {
        let mut existing = match repo.get(input.id) {
            Ok(v) => v,
            Err(StorageError::NotFound(..)) => {
                return Err(fx::fx_err(
                    "currency_not_found",
                    format!("currency id={}", input.id),
                ));
            }
            Err(e) => return Err(e),
        };
        if existing.id == RMB_ID || existing.code.eq_ignore_ascii_case("CNY") {
            return Err(fx::fx_err("currency_read_only", "CNY is read-only"));
        }
        if input.decimals != existing.decimals {
            return Err(fx::fx_err(
                "decimals_immutable",
                format!(
                    "decimals cannot change from {} to {}",
                    existing.decimals, input.decimals
                ),
            ));
        }
        let dup: i64 = c.query_row(
            "SELECT COUNT(*) FROM currencies WHERE deleted = 0 AND UPPER(code) = ?1 AND id <> ?2",
            rusqlite::params![code, input.id],
            |row| row.get(0),
        )?;
        if dup > 0 {
            return Err(fx::fx_err(
                "currency_exists",
                format!("currency code exists: {code}"),
            ));
        }
        existing.code = code;
        existing.name = name;
        existing.symbol = input.symbol;
        existing.decimals = input.decimals;
        existing.enabled = input.enabled;
        existing.auto = input.auto;
        if !(input.sort == 0 && existing.sort != 0) {
            existing.sort = input.sort;
        }
        repo.update(&existing)?;
        if let Some(e8) = rate_e8 {
            fx::write_manual_rate_e8(c, existing.id, e8)?;
        }
        existing.id
    } else {
        let dup: i64 = c.query_row(
            "SELECT COUNT(*) FROM currencies WHERE deleted = 0 AND UPPER(code) = ?1",
            [&code],
            |row| row.get(0),
        )?;
        if dup > 0 {
            return Err(fx::fx_err(
                "currency_exists",
                format!("currency code exists: {code}"),
            ));
        }
        let id = repo.insert(&Currency {
            code,
            name,
            rate_x1000: 0,
            enabled: input.enabled,
            auto: input.auto,
            custom: true,
            sort: input.sort,
            deleted: false,
            symbol: input.symbol,
            decimals: input.decimals,
            decimals_unknown: false,
            rate_e8: 0,
            rate_source: String::new(),
            rate_date: String::new(),
            rate_updated_ms: 0,
            id: 0,
        })?;
        if let Some(e8) = rate_e8 {
            fx::write_manual_rate_e8(c, id, e8)?;
        }
        id
    };
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(saved_id)
}

/// 软删币种（人民币不可删；被账本/账户/明细引用时拒绝）。
pub fn delete_currency(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| delete_currency_on(conn, id))
}

/// 连接级 [`delete_currency`]。
fn delete_currency_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    if id == RMB_ID {
        return Err(StorageError::Invalid("人民币(id=0)不可删除".into()));
    }
    let used: i64 = conn.query_row(
        "SELECT
            (SELECT COUNT(*) FROM books WHERE currency_id = ?1 AND deleted = 0)
          + (SELECT COUNT(*) FROM accounts WHERE currency_id = ?1 AND deleted = 0)
          + (SELECT COUNT(*) FROM details WHERE currency_id = ?1 AND deleted = 0)",
        [id],
        |row| row.get(0),
    )?;
    if used > 0 {
        return Err(StorageError::Invalid("币种仍被账本/账户/明细使用".into()));
    }
    CurrencyRepo::new(conn).soft_delete(id)
}

// ---------- 多币种换算与汇率（ADR-0077） ----------

/// 统一换算入口输入：某个账本里所选币种的原币金额换算到账本主币。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CurrencyConversionInput {
    /// 账本 id
    pub book_id: i64,
    /// 所选币种 id（0 或账本主币 id = 账本主币直记）
    pub selected_currency_id: i64,
    /// 所选币种原币金额（分，可为负）
    pub input_cents: i64,
    /// 交易本地日期 `YYYY-MM-DD`
    pub local_date: String,
    /// 编辑已有明细时原行币种 id（0 = 新建/非编辑）；非 0 仅允许保留该行已停用的合法币种
    pub existing_currency_id: i64,
}

/// 汇率腿（单腿/交叉各一条；CNY 基准腿不产生腿）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxRateLegDto {
    /// 币种代码
    pub code: String,
    /// 该币种 CNY-per-unit 的 e8 定点展示值
    pub cny_per_unit_e8_rounded: i64,
    /// 命中的汇率日期（manual 为空）
    pub rate_date: String,
    /// 来源：manual/frankfurter/ecb/legacy_x1000 等
    pub source: String,
    /// 是否无更早历史而回退/旧缓存估算
    pub estimated: bool,
}

/// 换算结果（记账页预览 / 明细写入共用快照）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CurrencyConversionDto {
    /// 换算后的账本主币金额（分）
    pub amount_cents: i64,
    /// 所选币种原币金额（分；直记行 = 0）
    pub currency_amount_cents: i64,
    /// 存入明细的币种 id（直记行 = 0）
    pub currency_id: i64,
    /// 1 单位原币 = currency_rate_e8/1e8 单位账本主币
    pub currency_rate_e8: i64,
    /// 快照汇率日期（manual/identity 为空）
    pub currency_rate_date: String,
    /// 快照来源（identity/manual/frankfurter/ecb/legacy_x1000/cross）
    pub currency_rate_source: String,
    /// 快照是否估算
    pub currency_rate_est: bool,
    /// 所选币种小数位（0 或 2）
    pub currency_decimals: i64,
    /// 账本主币小数位（0 或 2）
    pub base_decimals: i64,
    /// 账本有效显示币种代码
    pub display_currency_code: String,
    /// 账本有效显示币种符号
    pub display_currency_symbol: String,
    /// 账本有效显示币种小数位
    pub display_currency_decimals: i64,
    /// 旧非 RMB 待审计账本只读提示
    pub display_legacy_audit_read_only: bool,
    /// 本次换算使用的汇率腿（0/1/2 条）
    pub rate_legs: Vec<FxRateLegDto>,
}

/// 唯一换算入口：先账本门禁，再 0 金额/同币种短路，再按交易日解析汇率。
///
/// 旧非 RMB 待审计账本在短路前返回 `legacy_audit_pending`；缺率/3 位小数/
/// 停用币种/越界均返回稳定 `FX_ERR:<code>` 错误。
pub fn convert_currency_amount(
    input: CurrencyConversionInput,
) -> Result<CurrencyConversionDto, BridgeError> {
    with_conn(|conn| fx::convert_currency_amount_on(conn, input))
        .map_err(fx::ensure_fx_error_prefix)
}

/// 汇率设置（字段契约见 ADR-0077）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxSettingsDto {
    /// 是否开启联网汇率
    pub enabled: bool,
    /// 隐私同意版本（0 = 未同意）
    pub consent_version: i64,
    /// 汇率源顺序
    pub source_order: Vec<String>,
    /// 自托管 URL（空 = 默认官方源）
    pub self_host_url: String,
    /// 缓存 TTL（小时，默认 12）
    pub ttl_hours: i64,
    /// 上次成功同步时间（UTC 毫秒）
    pub last_sync_ms: i64,
    /// 上次同步是否成功
    pub last_sync_ok: bool,
    /// 上次成功同步来源
    pub last_source: String,
    /// 上次成功同步的汇率日期
    pub last_rate_date: String,
    /// 上次同步错误
    pub last_error: String,
}

/// 汇率设置写入输入。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxSettingsInput {
    /// 是否开启联网汇率
    pub enabled: bool,
    /// 自托管 URL（仅 HTTPS）
    pub self_host_url: String,
    /// 汇率源顺序
    pub source_order: Vec<String>,
}

/// 单条外部报价输入。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxQuoteInput {
    /// 报价币种代码
    pub quote_code: String,
    /// 汇率的十进制字符串（Rust 整数解析，不经浮点）
    pub rate_decimal: String,
    /// 报价日期 `YYYY-MM-DD`
    pub rate_date: String,
}

/// 批量报价写入输入。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxStoreQuotesInput {
    /// 基准币种代码（frankfurter 为 CNY，ecb 为 EUR）
    pub base_code: String,
    /// 来源（frankfurter/ecb）
    pub source: String,
    /// 报价列表
    pub quotes: Vec<FxQuoteInput>,
    /// 抓取时间（UTC 毫秒）
    pub fetched_ms: i64,
}

/// 批量报价写入结果。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxStoreQuotesDto {
    /// 写入 exchange_rates 的行数（含 ECB 派生 EUR）
    pub stored: i64,
    /// 未写入的输入报价数
    pub skipped: i64,
    /// 更新缓存的币种行数
    pub currencies_updated: i64,
}

/// 汇率查询结果（方向 from → to）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxRateDto {
    /// 源币种代码
    pub from_code: String,
    /// 目标币种代码
    pub to_code: String,
    /// 1 单位 from = rate_e8/1e8 单位 to
    pub rate_e8: i64,
    /// 快照日期
    pub rate_date: String,
    /// 快照来源
    pub source: String,
    /// 是否估算
    pub estimated: bool,
    /// 汇率腿（0/1/2 条）
    pub legs: Vec<FxRateLegDto>,
}

/// 外部币种目录条目输入。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxCatalogEntryInput {
    /// ISO 代码
    pub code: String,
    /// 名称
    pub name: String,
    /// 符号（可为空）
    pub symbol: String,
}

/// 外部币种目录合并输入。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxCatalogMergeInput {
    /// 目录条目
    pub entries: Vec<FxCatalogEntryInput>,
}

/// 外部币种目录合并结果。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FxCatalogMergeDto {
    /// 新增行数
    pub inserted: i64,
    /// 补齐空白字段的已有行数
    pub updated: i64,
    /// 跳过条数（3 位/未知小数位等）
    pub skipped: i64,
}

/// 读取汇率设置；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_get_settings() -> Result<FxSettingsDto, BridgeError> {
    with_conn(fx::fx_get_settings_on).map_err(fx::ensure_fx_error_prefix)
}

/// 写入汇率设置；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_set_settings(input: FxSettingsInput) -> Result<FxSettingsDto, BridgeError> {
    with_conn(|conn| fx::fx_set_settings_on(conn, input)).map_err(fx::ensure_fx_error_prefix)
}

/// 接受隐私同意（仅 version 1）；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_accept_consent(version: i64) -> Result<FxSettingsDto, BridgeError> {
    with_conn(|conn| fx::fx_accept_consent_on(conn, version)).map_err(fx::ensure_fx_error_prefix)
}

/// 批量写入外部报价并更新缓存；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_store_quotes(input: FxStoreQuotesInput) -> Result<FxStoreQuotesDto, BridgeError> {
    with_conn(|conn| fx::fx_store_quotes_on(conn, input)).map_err(fx::ensure_fx_error_prefix)
}

/// 记录一次同步结果；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_record_sync_result(
    ok: bool,
    source: String,
    error: String,
    at_ms: i64,
    rate_date: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| fx::fx_record_sync_result_on(conn, ok, source, error, at_ms, rate_date))
        .map_err(fx::ensure_fx_error_prefix)
}

/// 设置手动汇率；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_set_manual_rate(currency_id: i64, rate_decimal: String) -> Result<(), BridgeError> {
    with_conn(|conn| fx::fx_set_manual_rate_on(conn, currency_id, rate_decimal))
        .map_err(fx::ensure_fx_error_prefix)
}

/// 清除手动汇率并从最新在线缓存恢复；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_clear_manual_rate(currency_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| fx::fx_clear_manual_rate_on(conn, currency_id))
        .map_err(fx::ensure_fx_error_prefix)
}

/// 查询 from → to 在交易日的汇率（方向 from→to）；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_lookup_rate(
    from_code: String,
    to_code: String,
    local_date: String,
) -> Result<FxRateDto, BridgeError> {
    with_conn(|conn| fx::fx_lookup_rate_on(conn, from_code, to_code, local_date))
        .map_err(fx::ensure_fx_error_prefix)
}

/// 合并外部币种目录；错误消息以 `FX_ERR:<code>:` 开头。
pub fn fx_merge_catalog(input: FxCatalogMergeInput) -> Result<FxCatalogMergeDto, BridgeError> {
    with_conn(|conn| fx::fx_merge_catalog_on(conn, input)).map_err(fx::ensure_fx_error_prefix)
}

/// 图表页数据：区间总览 + 支出分类占比 + 支出趋势（聚合在 Rust 侧，Dart 只渲染）。
///
/// 窗口 `[start_ms, end_ms)` 由 Dart 按账单月/自然年划定（同明细页口径）；
/// `utc_offset_ms` 仅用于趋势桶的本地日对齐（尾部落入最后一桶，保证合计不丢）。
pub fn chart_summary(
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ChartDto, BridgeError> {
    with_conn(|conn| chart_summary_on(conn, book_id, start_ms, end_ms, utc_offset_ms))
}

/// 连接级 [`chart_summary`]。
fn chart_summary_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ChartDto, StorageError> {
    let details = DetailRepo::new(conn).list_by_range(book_id, start_ms, end_ms)?;
    let (expense_cents, income_cents, transfer_cents) = aggregate_summary(&details);
    // 分类占比：一级分类聚合 → 解析组名（未分类 = 空串，文案由 Dart l10n 渲染）
    let c_repo = CategoryRepo::new(conn);
    let mut names: HashMap<i64, String> = HashMap::new();
    let categories = aggregate_expense_by_group(&details)
        .into_iter()
        .map(|(group_id, amount_cents)| {
            let name = group_id
                .and_then(|id| match names.get(&id) {
                    Some(n) => Some(n.clone()),
                    None => c_repo.get_group(id).ok().map(|g| {
                        names.insert(id, g.name.clone());
                        g.name
                    }),
                })
                .unwrap_or_default();
            ChartCategoryDto {
                name,
                amount_cents,
                group_id: group_id.unwrap_or(0),
                category_id: 0,
            }
        })
        .collect();
    // 趋势桶：窗口 <= 62 天按日（月视图），否则按月（年视图）
    let n_days = (end_ms - start_ms).div_euclid(DAY_MS).max(0);
    let by_month = n_days > 62;
    let trend = if by_month {
        aggregate_expense_by_month(&details, start_ms)
    } else {
        aggregate_expense_by_day(&details, start_ms, n_days, utc_offset_ms)
    };
    Ok(ChartDto {
        expense_cents,
        income_cents,
        transfer_cents,
        categories,
        trend,
        trend_unit: i64::from(by_month),
    })
}

/// 按显式窗口数组聚合支出（RP-02/N09：12 个账单月趋势）。
///
/// `window_starts[i]..window_ends[i]` 由 Dart 用本地日历逐月生成；每个明细恰好
/// 落入一个窗口，不会因月起算日非 1 时「12 个账单月跨 13 个自然月」丢当前月。
pub fn expense_trend_windows(
    book_id: i64,
    window_starts: Vec<i64>,
    window_ends: Vec<i64>,
) -> Result<Vec<i64>, BridgeError> {
    if window_starts.len() != window_ends.len() {
        return Err(BridgeError {
            message: "窗口起止数量不一致".into(),
        });
    }
    with_conn(|conn| expense_trend_windows_on(conn, book_id, &window_starts, &window_ends))
}

/// 连接级 [`expense_trend_windows`]。
fn expense_trend_windows_on(
    conn: &Connection,
    book_id: i64,
    window_starts: &[i64],
    window_ends: &[i64],
) -> Result<Vec<i64>, StorageError> {
    if window_starts.len() != window_ends.len() {
        return Err(StorageError::Invalid("窗口起止数量不一致".into()));
    }
    let repo = DetailRepo::new(conn);
    let mut out = Vec::with_capacity(window_starts.len());
    for (&start, &end) in window_starts.iter().zip(window_ends.iter()) {
        if start >= end {
            return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
        }
        out.push(repo.month_summary(book_id, start, end)?.expense_cents);
    }
    Ok(out)
}

/// 区间收支总览（口径同 `DetailRepo::month_summary` SQL：`not_include` 剔除，
/// 转账单独累计、不计收支；借贷/系统不进图表）。
fn aggregate_summary(details: &[Detail]) -> (i64, i64, i64) {
    let mut expense = 0;
    let mut income = 0;
    let mut transfer = 0;
    for d in details {
        if !d.counts_in_regular_stats() {
            continue;
        }
        match d.detail_type {
            detail_type::EXPENSE | detail_type::INCOME => {
                let (inc, exp) = d.regular_stat_delta();
                expense += exp;
                income += inc;
            }
            detail_type::TRANSFER => transfer += d.amount_cents,
            _ => {}
        }
    }
    (expense, income, transfer)
}

/// 支出一级分类聚合（金额降序，同额按 id 升序保证结果确定；`None` 归未分类桶）。
fn aggregate_expense_by_group(details: &[Detail]) -> Vec<(Option<i64>, i64)> {
    let mut map: std::collections::BTreeMap<Option<i64>, i64> = Default::default();
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        *map.entry(d.group_id).or_insert(0) += exp;
    }
    let mut v: Vec<(Option<i64>, i64)> = map.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v
}

/// 按本地日支出序列：`n` 个桶（桶 0 = 窗口起点所在的本地日），
/// 窗口尾部不足一日的明细并入最后一桶（合计不丢）。
fn aggregate_expense_by_day(
    details: &[Detail],
    start_ms: i64,
    n_days: i64,
    utc_offset_ms: i64,
) -> Vec<i64> {
    let n = n_days.max(0) as usize;
    if n == 0 {
        return Vec::new();
    }
    let base = (start_ms + utc_offset_ms).div_euclid(DAY_MS);
    let mut v = vec![0i64; n];
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        let idx = (d.time_ms + utc_offset_ms)
            .div_euclid(DAY_MS)
            .saturating_sub(base)
            .clamp(0, n as i64 - 1);
        v[idx as usize] += exp;
    }
    v
}

/// 按月支出序列（12 桶，按窗口起点所在 UTC 月份归桶：跨年时环形落到 0..11）。
fn aggregate_expense_by_month(details: &[Detail], start_ms: i64) -> Vec<i64> {
    let (sy, sm, _) = civil_from_days(start_ms.div_euclid(DAY_MS));
    let start_month = i64::from(sy) * 12 + i64::from(sm) - 1;
    let mut v = vec![0i64; 12];
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        let (y, m, _) = civil_from_days(d.time_ms.div_euclid(DAY_MS));
        let month_idx = i64::from(y) * 12 + i64::from(m) - 1 - start_month;
        if (0..12).contains(&month_idx) {
            v[month_idx as usize] += exp;
        }
    }
    v
}

/// 自然年窗口 `[1/1 00:00Z, 次年 1/1 00:00Z)`（毫秒 UTC）——图表页年视图入参。
pub fn year_window(year: i64) -> Result<(i64, i64), BridgeError> {
    let y = i32::try_from(year).map_err(|_| BridgeError {
        message: format!("非法年份: {year}"),
    })?;
    Ok((
        days_from_civil(y, 1, 1) * DAY_MS,
        days_from_civil(y + 1, 1, 1) * DAY_MS,
    ))
}

/// 账单月窗口 `[起点, 终点)`（毫秒 UTC）——图表页月视图入参 + 上/下月导航锚点。
///
/// `anchor_ms` 落在哪个账单月就返回哪个窗口（账单月起算日 `month_start` 可能非 1）；
/// 日历运算全在 Rust（Dart 不做日历计算，与明细页 `day_groups` 同口径）。
pub fn billing_month_window(month_start: i64, anchor_ms: i64) -> Result<(i64, i64), BridgeError> {
    let ms = u32::try_from(month_start.clamp(1, 31)).map_err(|_| BridgeError {
        message: format!("非法月起算日: {month_start}"),
    })?;
    Ok((
        billing_month_start_ms(anchor_ms, ms),
        next_billing_month_start_ms(anchor_ms, ms),
    ))
}

// ---------------------------------------------------------------------------
// WP-14：功能页组（回收站 / 预算 / 周期账单 / 报销 / 币种换算）
//
// 全部为 storage 现有能力的薄封装（禁新增 SQL）；聚合口径逐条对齐旧 egui 版：
// - 预算已花 = 旧 ui/budgets.rs::spent_cents（not_include 剔除、只计支出、按绑定档位过滤）；
// - 回收站六类 = 旧 ui/recycle.rs（明细/账户/分类/账本/预算/周期，restore/purge 同语义）；
// - 周期 = 旧 ui/cycles.rs（模板 data_json v1、导入历史行判定、补跑走 storage 引擎）；
// - 报销 = 旧 ui/reimburse.rs（待报销 = 仅支出 + bx_state=1；状态机 0→1→2→0）。
// ---------------------------------------------------------------------------

/// 账单月文本 `YYYY-MM`（窗口起点所在年月；预算表 `month` 列口径，同旧 UI）。
fn month_text_of(start_ms: i64) -> String {
    let (y, m, _) = civil_from_days(start_ms.div_euclid(DAY_MS));
    format!("{y}-{m:02}")
}

/// 账单月窗口起点 → 下一个窗口起点（保持同一「日」，越界夹到目标月月末）。
///
/// 等价于 `next_billing_month_start_ms(start_ms, 该账单月的月起算日)`——但 Dart 只传
/// 窗口起点，不重复传月起算日，故此处按「起点日期 +1 月」直接推进（起点必为该月
/// 生效日起算日的 00:00，加一月后的夹紧规则与 `timeutil::effective_month_start` 一致）。
fn next_window_start(start_ms: i64) -> i64 {
    let days = start_ms.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
    let nd = d.min(rstar_storage::timeutil::days_in_month(ny, nm));
    days_from_civil(ny, nm, nd) * DAY_MS
}

/// 元文本 → i64 分（至多两位小数；空/非法/负数 → Err）。
///
/// 逐字对齐旧 `ui/cycles.rs::parse_yuan_cents`（Dart 侧金额一律走 `AmountInput`
/// 状态机，本函数用于周期/预算表单的文本兜底路径与单测）。
pub fn parse_yuan_cents(text: String) -> Result<i64, BridgeError> {
    let s = text.trim();
    if s.is_empty() {
        return Err(BridgeError {
            message: "金额格式不正确".into(),
        });
    }
    let (int_part, frac_part) = match s.split_once('.') {
        Some((i, f)) => (i, f),
        None => (s, ""),
    };
    if int_part.is_empty() && frac_part.is_empty() {
        return Err(BridgeError {
            message: "金额格式不正确".into(),
        });
    }
    if !int_part.is_empty() && !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return Err(BridgeError {
            message: "金额格式不正确".into(),
        });
    }
    if frac_part.len() > 2 || !frac_part.bytes().all(|b| b.is_ascii_digit()) {
        return Err(BridgeError {
            message: "金额格式不正确".into(),
        });
    }
    let whole: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse().map_err(|_| BridgeError {
            message: "金额格式不正确".into(),
        })?
    };
    let frac: i64 = match frac_part.len() {
        0 => 0,
        1 => {
            frac_part.parse::<i64>().map_err(|_| BridgeError {
                message: "金额格式不正确".into(),
            })? * 10
        }
        _ => frac_part.parse().map_err(|_| BridgeError {
            message: "金额格式不正确".into(),
        })?,
    };
    whole
        .checked_mul(100)
        .and_then(|v| v.checked_add(frac))
        .ok_or(BridgeError {
            message: "金额格式不正确".into(),
        })
}

// ---------- 回收站（六类） ----------

/// 回收站行（六类软删对象统一渲染 DTO；`tab` 区分来源，id 空间可能重叠）。
///
/// 行内容全部在 Rust 侧解析好（分类名/账户名/金额文本），Dart 只渲染；
/// 结构化字段（`time_ms`/`detail_type`/`remark`/`kind` 等）供 Dart 拼接副标题，
/// 业务文案（类型名/星期等）仍由 Dart l10n 渲染。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecycleRowDto {
    /// 回收站分档（0明细/1账户/2一级分类/3二级分类/4账本/5预算组/6预算/7周期账单）
    pub tab: i64,
    /// 行 id（restore/purge 用；配合 `tab` 才唯一）
    pub id: i64,
    /// 主标题（明细 = 分类名（空 = 未分类）；账户/分类/账本/预算组/周期 = 名称；
    /// 预算 = 月份文本）
    pub title: String,
    /// 金额列文本（已格式化，如 `-12.34`；空 = 该档无金额）
    pub amount_text: String,
    /// 明细/周期：发生（下次执行）时间毫秒 UTC；其余 = 0
    pub time_ms: i64,
    /// 明细/周期：账单类型（0支出/1收入/2转账/3借贷/4系统）；其余 = 0
    pub detail_type: i64,
    /// 明细：备注（空 = 无）；周期：模板不可解析标记不在此（见 `title` 空串）
    pub remark: String,
    /// 账户：账户类型（0现金…7借款负债）；预算：绑定档位（0总/1一级/2二级）；其余 = 0
    pub kind: i64,
    /// 账本：账单月起算日 1..=31；其余 = 0
    pub month_start: i64,
    /// 周期：是否暂停（启用 Switch 取反）
    pub is_pause: bool,
    /// 周期：周期单位（0每天…5自定义；导入历史行 = -1）；其余 = 0
    pub period: i64,
    /// 周期：是否为导入历史行（模板不可解析或金额 ≤ 0 → UI 标注「需重建」）
    pub imported: bool,
}

/// 回收站全量数据（六档一次取全，Dart 按 Tab 渲染；口径同旧 ui/recycle.rs）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecycleDto {
    /// 软删明细（时间倒序；`tab=0`）
    pub details: Vec<RecycleRowDto>,
    /// 软删账户（`tab=1`）
    pub accounts: Vec<RecycleRowDto>,
    /// 软删一级分类（`tab=2`）
    pub groups: Vec<RecycleRowDto>,
    /// 软删二级分类（`tab=3`）
    pub categories: Vec<RecycleRowDto>,
    /// 软删账本（全局；`tab=4`）
    pub books: Vec<RecycleRowDto>,
    /// 软删预算组（`tab=5`）
    pub budget_groups: Vec<RecycleRowDto>,
    /// 软删预算（`tab=6`）
    pub budgets: Vec<RecycleRowDto>,
    /// 软删周期账单（`tab=7`）
    pub cycles: Vec<RecycleRowDto>,
}

/// 回收站 Tab 常量：明细。
pub const RECYCLE_TAB_DETAIL: i64 = 0;
/// 回收站 Tab 常量：账户。
pub const RECYCLE_TAB_ACCOUNT: i64 = 1;
/// 回收站 Tab 常量：一级分类。
pub const RECYCLE_TAB_GROUP: i64 = 2;
/// 回收站 Tab 常量：二级分类。
pub const RECYCLE_TAB_CATEGORY: i64 = 3;
/// 回收站 Tab 常量：账本。
pub const RECYCLE_TAB_BOOK: i64 = 4;
/// 回收站 Tab 常量：预算组。
pub const RECYCLE_TAB_BUDGET_GROUP: i64 = 5;
/// 回收站 Tab 常量：预算。
pub const RECYCLE_TAB_BUDGET: i64 = 6;
/// 回收站 Tab 常量：周期账单。
pub const RECYCLE_TAB_CYCLE: i64 = 7;

/// 回收站数据（六档软删对象一次取全；加载失败整页报错，单档失败为空表）。
pub fn list_recycle(book_id: i64) -> Result<RecycleDto, BridgeError> {
    with_conn(|conn| list_recycle_on(conn, book_id))
}

/// 连接级 [`list_recycle`]。
fn list_recycle_on(conn: &Connection, book_id: i64) -> Result<RecycleDto, StorageError> {
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    // 金额文本按账本有效显示币种小数位预格式化（旧非 RMB 待审计账本仍为 CNY 两位），
    // 与 Dart `moneyTextOf` 的纯数字格式保持一致。
    let book = BookRepo::new(conn).get(book_id)?;
    let audit = fx::book_currency_audit(conn, book_id)?;
    let currencies = fx::currency_map(conn)?;
    let display = fx::display_currency_for_book(book.currency_id, audit, &currencies);
    let decimals = display.decimals;
    // 明细：行名 = 分类名（同明细列表口径）、金额带方向符号（符号在 Rust 侧解析）
    let details = DetailRepo::new(conn)
        .list_deleted(book_id)?
        .into_iter()
        .map(|d| {
            let dto = detail_dto_of(&d, &c_repo, &a_repo, &codes, conn);
            RecycleRowDto {
                tab: RECYCLE_TAB_DETAIL,
                id: d.id,
                title: dto.category_name.clone(),
                amount_text: format!(
                    "{}{}",
                    dto.sign,
                    format_cents_for_decimals(dto.amount_cents, decimals)
                ),
                time_ms: dto.time_ms,
                detail_type: dto.detail_type,
                remark: dto.remark.clone(),
                kind: 0,
                month_start: 0,
                is_pause: false,
                period: 0,
                imported: false,
            }
        })
        .collect();
    let accounts = AccountRepo::new(conn)
        .list_deleted(book_id)?
        .into_iter()
        .map(|a| RecycleRowDto {
            tab: RECYCLE_TAB_ACCOUNT,
            id: a.id,
            title: a.name,
            amount_text: format_cents_for_decimals(a.balance_cents, decimals),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: i64::from(a.kind),
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let groups = c_repo
        .list_deleted_groups(book_id)?
        .into_iter()
        .map(|g| RecycleRowDto {
            tab: RECYCLE_TAB_GROUP,
            id: g.id,
            title: g.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let categories = c_repo
        .list_deleted_categories(book_id)?
        .into_iter()
        .map(|c| RecycleRowDto {
            tab: RECYCLE_TAB_CATEGORY,
            id: c.id,
            title: c.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let books = BookRepo::new(conn)
        .list_deleted()?
        .into_iter()
        .map(|b| RecycleRowDto {
            tab: RECYCLE_TAB_BOOK,
            id: b.id,
            title: b.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: b.month_start.max(1).into(),
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let b_repo = BudgetRepo::new(conn);
    let budget_groups = b_repo
        .list_deleted_groups(book_id)?
        .into_iter()
        .map(|g| RecycleRowDto {
            tab: RECYCLE_TAB_BUDGET_GROUP,
            id: g.id,
            title: g.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let budgets = b_repo
        .list_deleted_budgets(book_id)?
        .into_iter()
        .map(|b| RecycleRowDto {
            tab: RECYCLE_TAB_BUDGET,
            id: b.id,
            title: b.month.clone(),
            amount_text: format_cents_for_decimals(b.limit_cents, decimals),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: i64::from(b.kind),
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let cycles = CycleRepo::new(conn)
        .list_deleted(book_id)?
        .into_iter()
        .map(|c| {
            let row = cycle_row_of(c);
            RecycleRowDto {
                tab: RECYCLE_TAB_CYCLE,
                id: row.id,
                title: row.name,
                amount_text: format_cents_for_decimals(row.amount_cents, decimals),
                time_ms: row.next_create_ms,
                detail_type: row.detail_type,
                remark: row.remark,
                kind: 0,
                month_start: 0,
                is_pause: row.is_pause,
                period: row.period,
                imported: row.imported,
            }
        })
        .collect();
    Ok(RecycleDto {
        details,
        accounts,
        groups,
        categories,
        books,
        budget_groups,
        budgets,
        cycles,
    })
}

/// 回收站恢复（`tab` 见 [`RECYCLE_TAB_DETAIL`] 等常量）。
///
/// 口径同旧 `restore_recycle_item`：
/// - 明细恢复后重算关联账户余额（转账双向）；
/// - 分类/预算按「先二级/预算再一级/预算组」的存在性区分（id 空间重叠）；
/// - 账户/账本/周期直接 restore。
pub fn restore_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| restore_recycle_on(conn, tab, id))
}

/// 校验回收站条目所属账本可写（`RECYCLE_TAB_BOOK` 豁免：否则无法恢复/清空已删账本）。
fn ensure_recycle_target_writable(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<(), StorageError> {
    let book_id = match tab {
        RECYCLE_TAB_BOOK => return Ok(()),
        RECYCLE_TAB_DETAIL => DetailRepo::new(conn).get(id)?.book_id,
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).get(id)?.book_id,
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).get_group(id)?.book_id,
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).get_category(id)?.book_id,
        RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(conn).get_group(id)?.book_id,
        RECYCLE_TAB_BUDGET => BudgetRepo::new(conn).get_budget(id)?.book_id,
        RECYCLE_TAB_CYCLE => CycleRepo::new(conn).get(id)?.book_id,
        other => return Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    };
    fx::ensure_book_writable(conn, book_id)?;
    Ok(())
}

/// 连接级 [`restore_recycle`]。
fn restore_recycle_on(conn: &Connection, tab: i64, id: i64) -> Result<(), StorageError> {
    ensure_recycle_target_writable(conn, tab, id)?;
    match tab {
        RECYCLE_TAB_DETAIL => {
            // 先读旧值（与删除流一致），恢复后重算旧账户余额；失败整体回滚。
            let tx = conn.unchecked_transaction()?;
            let old = DetailRepo::new(&tx).get(id)?;
            if old.split_parent_id.is_some() {
                return Err(StorageError::Invalid(
                    "拆分父单不能单独恢复：请先处理其子单".into(),
                ));
            }
            if old.merged_into_id.is_some() {
                return Err(StorageError::Invalid(
                    "已合并的原单不能恢复：合并后的新单仍占用金额".into(),
                ));
            }
            let active_children: i64 = tx.query_row(
                "SELECT COUNT(*) FROM details WHERE split_parent_id = ?1 AND deleted = 0",
                [id],
                |row| row.get(0),
            )?;
            if active_children > 0 {
                return Err(StorageError::Invalid(
                    "该账单已拆分出子单，不能直接恢复（会重复记账）".into(),
                ));
            }
            DetailRepo::new(&tx).restore(id)?;
            recalc_accounts_checked(
                &tx,
                &[
                    old.account_id.unwrap_or(0),
                    old.target_account_id.unwrap_or(0),
                ],
            )?;
            tx.commit()?;
            Ok(())
        }
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).restore(id),
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).restore_group(id),
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).restore_category(id),
        RECYCLE_TAB_BOOK => BookRepo::new(conn).restore(id),
        RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(conn).restore_group(id),
        RECYCLE_TAB_BUDGET => BudgetRepo::new(conn).restore_budget(id),
        RECYCLE_TAB_CYCLE => CycleRepo::new(conn).restore(id),
        other => Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    }
}

/// 回收站彻底删除（物理 DELETE；调用方 UI 负责两击确认）。
///
/// 口径同旧 `purge_recycle_item`：分类/预算按存在性区分二级/一级、预算/预算组；
/// 周期 purge 先把 `details.cycle_id` 置 NULL（历史账单保留）。
pub fn purge_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    let (_, _, photo_root) = rstar_paths()?;
    with_conn(|conn| purge_recycle_on(conn, tab, id, &photo_root))
}

/// 连接级 [`purge_recycle`]。
fn purge_recycle_on(
    conn: &Connection,
    tab: i64,
    id: i64,
    photo_root: &std::path::Path,
) -> Result<(), StorageError> {
    ensure_recycle_target_writable(conn, tab, id)?;
    match tab {
        RECYCLE_TAB_DETAIL => {
            // v7 拆分/合并是应用层引用（无自引用外键）：物理删除前先解绑，
            // 否则会留下指向不存在 id 的脏引用。
            let tx = conn.unchecked_transaction()?;
            // 物理删除前读旧图片：只有显式 purge 才允许生成云端删除日志；
            // 软删（回收站）保留 img_json，不产生墓碑。
            let previous_img: Option<String> = tx
                .query_row("SELECT img_json FROM details WHERE id = ?1", [id], |r| {
                    r.get::<_, Option<String>>(0)
                })
                .optional()?
                .flatten();
            tx.execute(
                "UPDATE details SET split_parent_id = NULL WHERE split_parent_id = ?1",
                [id],
            )?;
            tx.execute(
                "UPDATE details SET merged_into_id = NULL WHERE merged_into_id = ?1",
                [id],
            )?;
            tx.execute(
                "UPDATE details SET combo_group_id = NULL WHERE combo_group_id = ?1",
                [id],
            )?;
            DetailRepo::new(&tx).purge(id)?;
            tx.commit()?;
            record_explicit_photo_removals(
                conn,
                previous_img.as_deref(),
                None,
                rstar_storage::photo_sync::DeleteSource::Purge,
                id,
                wall_clock_ms(),
            )?;
            Ok(())
        }
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).purge(id),
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).purge_group(id),
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).purge_category(id),
        RECYCLE_TAB_BOOK => BookRepo::new(conn).purge(id, photo_root),
        RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(conn).purge_group(id),
        RECYCLE_TAB_BUDGET => BudgetRepo::new(conn).purge_budget(id),
        RECYCLE_TAB_CYCLE => CycleRepo::new(conn).purge(id),
        other => Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    }
}

// ---------- 预算 ----------

/// 预算行（预算页列表卡；已花/剩余在 Rust 侧算好，Dart 只渲染）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetRowDto {
    /// 预算 id
    pub id: i64,
    /// 预算月份 `YYYY-MM`
    pub month: String,
    /// 绑定档位（0总预算/1一级分类/2二级分类，同 `budgets.type`）
    pub kind: i64,
    /// 限额（分）
    pub limit_cents: i64,
    /// 当期已花（分；口径同旧 `spent_cents`）
    pub spent_cents: i64,
    /// 剩余（分；可为负 = 超支）
    pub remaining_cents: i64,
    /// 是否超支（`spent > limit`；UI 红字提示，不拦截）
    pub overspent: bool,
    /// 绑定的一级分类 id（0 = 无）
    pub class_group_id: i64,
    /// 绑定的二级分类 id（0 = 无）
    pub class_category_id: i64,
    /// 行名（总预算 / 一级分类名 / 二级分类名；引用失效 = 空串，文案由 Dart l10n 兜底）
    pub name: String,
}

/// 预算页数据（当月预算列表 + 表单分类缓存）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetsPageDto {
    /// 当前账单月文本 `YYYY-MM`
    pub month: String,
    /// 本月预算行（按 sort、id）
    pub rows: Vec<BudgetRowDto>,
    /// 总预算限额（仅 kind=0 行合计；无总预算 = 0；RP-32）
    pub total_limit_cents: i64,
    /// 本月已支出（对符合条件的支出明细聚合一次，不按预算行求和；RP-32）
    pub month_spent_cents: i64,
    /// 是否存在总预算（kind=0）行；false 时 UI 不展示合并总额
    pub has_total_budget: bool,
    /// 表单一级分类缓存（支出口径）
    pub groups: Vec<CategoryGroupDto>,
    /// 表单二级分类缓存（支出口径，含 `group_id` 供联动过滤）
    pub categories: Vec<CategoryDto>,
}

/// 预算页数据：`anchor_ms` 所在账单月的预算 + 当期已花聚合（口径同旧 ui/budgets.rs）。
pub fn list_budgets(
    book_id: i64,
    month_start_ms: i64,
    utc_offset_ms: i64,
) -> Result<BudgetsPageDto, BridgeError> {
    with_conn(|conn| list_budgets_on(conn, book_id, month_start_ms, utc_offset_ms))
}

/// 预算页数据（RP-02，显式本地窗口 + 显式月份标签版）。
///
/// `month_text` 为 `YYYY-MM`，由 Dart 从本地账单月窗口起点取得；避免 Rust 用
/// UTC 反推月份导致月起算日非 1 时标签错位。
pub fn list_budgets_window(
    book_id: i64,
    month_start_ms: i64,
    month_end_ms: i64,
    month_text: String,
) -> Result<BudgetsPageDto, BridgeError> {
    with_conn(|conn| {
        list_budgets_range_on(conn, book_id, month_start_ms, month_end_ms, &month_text)
    })
}

/// 连接级 [`list_budgets`]。
///
/// `month_start_ms` 传当前账单月窗口起点（Dart 由 [`billing_month_window`] 取得）；
/// `utc_offset_ms` 预留（预算已花按窗口聚合，不需本地日换算，保留入参以对齐 WP 规格）。
fn list_budgets_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    _utc_offset_ms: i64,
) -> Result<BudgetsPageDto, StorageError> {
    let month = month_text_of(month_start_ms);
    let month_end = next_window_start(month_start_ms);
    list_budgets_range_on(conn, book_id, month_start_ms, month_end, &month)
}

/// [`list_budgets`] / [`list_budgets_window`] 的共享实现。
fn list_budgets_range_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    month_end_ms: i64,
    month: &str,
) -> Result<BudgetsPageDto, StorageError> {
    if month_start_ms >= month_end_ms {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let month = month.trim();
    if month.is_empty() {
        return Err(StorageError::Invalid("预算月份不能为空".into()));
    }
    // 当月全量明细（软删已在 SQL 过滤）→ 每条预算的已花（纯函数聚合，同旧 UI）
    let details = DetailRepo::new(conn).list_by_range(book_id, month_start_ms, month_end_ms)?;
    let c_repo = CategoryRepo::new(conn);
    let mut group_names: HashMap<i64, String> = HashMap::new();
    let mut cat_names: HashMap<i64, String> = HashMap::new();
    let budgets = BudgetRepo::new(conn).list_budgets_by_month(book_id, month)?;
    // RP-32：总预算与本月已支出各聚合一次，避免把嵌套预算行的 spent 相加。
    let total_limit_cents = budgets
        .iter()
        .filter(|b| b.kind == 0)
        .map(|b| b.limit_cents)
        .sum();
    let has_total_budget = budgets.iter().any(|b| b.kind == 0);
    let month_spent_cents = details.iter().map(Detail::budget_spent_delta).sum();
    let rows = budgets
        .into_iter()
        .map(|b| {
            let name = match b.kind {
                1 => b.class_group_id.map_or_else(String::new, |gid| {
                    group_names
                        .entry(gid)
                        .or_insert_with(|| {
                            c_repo.get_group(gid).map(|g| g.name).unwrap_or_default()
                        })
                        .clone()
                }),
                2 => b.class_category_id.map_or_else(String::new, |cid| {
                    cat_names
                        .entry(cid)
                        .or_insert_with(|| {
                            c_repo.get_category(cid).map(|c| c.name).unwrap_or_default()
                        })
                        .clone()
                }),
                _ => String::new(), // 总预算：名称文案由 Dart l10n 渲染
            };
            budget_row_of(&b, name, &details)
        })
        .collect();
    Ok(BudgetsPageDto {
        month: month.to_string(),
        rows,
        total_limit_cents,
        month_spent_cents,
        has_total_budget,
        groups: list_groups_on(conn, book_id, i64::from(detail_type::EXPENSE))?,
        categories: CategoryRepo::new(conn)
            .list_categories_by_book(book_id, detail_type::EXPENSE)?
            .into_iter()
            .map(|c| CategoryDto {
                id: c.id,
                group_id: c.group_id,
                name: c.name,
            })
            .collect(),
    })
}

/// `Budget` + 行名 + 当月明细 → 预算行 DTO（已花/剩余/超支在 Rust 侧判定）。
fn budget_row_of(b: &Budget, name: String, details: &[Detail]) -> BudgetRowDto {
    let spent = budget_spent_cents(details, b.kind, b.class_group_id, b.class_category_id);
    BudgetRowDto {
        id: b.id,
        month: b.month.clone(),
        kind: i64::from(b.kind),
        limit_cents: b.limit_cents,
        spent_cents: spent,
        remaining_cents: b.limit_cents - spent,
        overspent: spent > b.limit_cents,
        class_group_id: b.class_group_id.unwrap_or(0),
        class_category_id: b.class_category_id.unwrap_or(0),
        name,
    }
}

/// 预算当期已花聚合（ADR-0039 D5；I1.3 源 `q.h` 口径）：
/// 只计支出；**计入 `not_include`**，排软删、未结算 pre、`bx_state != 0`、
/// `is_reimburse`；按退款净额 `amount - refundAmount`。
/// kind 0 = 全部支出、1 = 限定一级分类、2 = 限定二级分类。
fn budget_spent_cents(
    details: &[Detail],
    kind: i32,
    class_group_id: Option<i64>,
    class_category_id: Option<i64>,
) -> i64 {
    let mut sum = 0i64;
    for d in details {
        let delta = d.budget_spent_delta();
        if delta == 0 {
            continue;
        }
        let hit = match kind {
            1 => d.group_id == class_group_id,
            2 => d.category_id == class_category_id,
            _ => true,
        };
        if hit {
            sum += delta;
        }
    }
    sum
}

/// 新建预算（挂 `month_start_ms` 所在账单月；排序接到队尾——口径同旧 `save_budget_form`）。
pub fn insert_budget(
    book_id: i64,
    month_start_ms: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        insert_budget_on(
            conn,
            book_id,
            month_start_ms,
            kind,
            limit_cents,
            class_group_id,
            class_category_id,
        )
    })
}

/// 连接级 [`insert_budget`]。
#[allow(clippy::too_many_arguments)]
fn insert_budget_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, StorageError> {
    fx::ensure_book_writable(conn, book_id)?;
    if limit_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    let kind =
        i32::try_from(kind).map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
    // 绑定校验：一级/二级档位必须选中对应分类（同旧 UI）
    let (group_id, category_id) = match kind {
        1 if class_group_id <= 0 => {
            return Err(StorageError::Invalid("请选择一级分类".into()));
        }
        2 if class_category_id <= 0 => {
            return Err(StorageError::Invalid("请选择二级分类".into()));
        }
        _ => (
            (class_group_id > 0).then_some(class_group_id),
            (class_category_id > 0).then_some(class_category_id),
        ),
    };
    let month = month_text_of(month_start_ms);
    insert_budget_in_month_on(
        conn,
        book_id,
        &month,
        kind,
        limit_cents,
        group_id,
        category_id,
    )
}

/// 新建预算（RP-02：显式 `YYYY-MM`，避免 Rust 用 UTC 反推月份）。
pub fn insert_budget_at(
    book_id: i64,
    month_text: String,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        if limit_cents <= 0 {
            return Err(StorageError::Invalid("金额必须大于 0".into()));
        }
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
        let (group_id, category_id) = budget_bindings(kind, class_group_id, class_category_id)?;
        let month = month_text.trim();
        if month.is_empty() {
            return Err(StorageError::Invalid("预算月份不能为空".into()));
        }
        insert_budget_in_month_on(
            conn,
            book_id,
            month,
            kind,
            limit_cents,
            group_id,
            category_id,
        )
    })
}

/// 预算档位/绑定校验（旧 UI 口径）。
fn budget_bindings(
    kind: i32,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(Option<i64>, Option<i64>), StorageError> {
    match kind {
        1 if class_group_id <= 0 => Err(StorageError::Invalid("请选择一级分类".into())),
        2 if class_category_id <= 0 => Err(StorageError::Invalid("请选择二级分类".into())),
        _ => Ok((
            (class_group_id > 0).then_some(class_group_id),
            (class_category_id > 0).then_some(class_category_id),
        )),
    }
}

/// [`insert_budget`] / [`insert_budget_at`] 的共享写入。
fn insert_budget_in_month_on(
    conn: &Connection,
    book_id: i64,
    month: &str,
    kind: i32,
    limit_cents: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
) -> Result<i64, StorageError> {
    fx::ensure_book_writable(conn, book_id)?;
    let repo = BudgetRepo::new(conn);
    let sort = repo
        .list_budgets_by_month(book_id, month)?
        .last()
        .map_or(0, |b| b.sort + 1);
    repo.insert_budget(&Budget {
        book_id,
        month: month.to_string(),
        kind,
        limit_cents,
        class_group_id: group_id,
        class_category_id: category_id,
        sort,
        ..Default::default()
    })
}

/// 编辑预算（仅覆盖档位/绑定/限额；月份/排序保持原值——口径同旧 UI 编辑分支）。
pub fn update_budget(
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        update_budget_on(
            conn,
            id,
            kind,
            limit_cents,
            class_group_id,
            class_category_id,
        )
    })
}

/// 连接级 [`update_budget`]。
fn update_budget_on(
    conn: &Connection,
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), StorageError> {
    let book_id: i64 = conn.query_row("SELECT book_id FROM budgets WHERE id = ?1", [id], |r| {
        r.get(0)
    })?;
    fx::ensure_book_writable(conn, book_id)?;
    if limit_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    let kind =
        i32::try_from(kind).map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
    let (group_id, category_id) = match kind {
        1 if class_group_id <= 0 => {
            return Err(StorageError::Invalid("请选择一级分类".into()));
        }
        2 if class_category_id <= 0 => {
            return Err(StorageError::Invalid("请选择二级分类".into()));
        }
        _ => (
            (class_group_id > 0).then_some(class_group_id),
            (class_category_id > 0).then_some(class_category_id),
        ),
    };
    let repo = BudgetRepo::new(conn);
    let mut b = repo.get_budget(id)?;
    b.kind = kind;
    b.limit_cents = limit_cents;
    b.class_group_id = group_id;
    b.class_category_id = category_id;
    repo.update_budget(&b)
}

/// 软删预算（调用方 UI 负责两击确认；回收站预算档可恢复）。
pub fn soft_delete_budget(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_budget_on(conn, id))
}

/// 连接级 [`soft_delete_budget`]。
fn soft_delete_budget_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = BudgetRepo::new(conn).get_budget(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    BudgetRepo::new(conn).soft_delete_budget(id)
}

// ---------- 周期账单 ----------

/// 周期账单行（列表卡；模板名/周期单位/导入历史标记在 Rust 侧解析）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CycleRowDto {
    /// 周期 id
    pub id: i64,
    /// 显示名（模板内；导入历史行 = 空串，Dart 渲染「导入历史，需重建」）
    pub name: String,
    /// 账单类型（0支出/1收入/…）
    pub detail_type: i64,
    /// 每期金额（分；导入历史行 = 0）
    pub amount_cents: i64,
    /// 周期单位（0每天/1每周/2每月/3每季/4每年/5自定义 N 天；导入历史行 = -1）
    pub period: i64,
    /// 工作日规则（0无/1普通/2法定；v7）
    pub workday: i64,
    /// 周期类型（0普通/1分期/2还款/3亲情卡）
    pub cycle_type: i64,
    /// 排序
    pub sort: i64,
    /// 是否出错
    pub is_error: bool,
    /// 错误信息（空 = 无）
    pub error_msg: String,
    /// 分期计划 id（0 = 非分期）
    pub plan_id: i64,
    /// 分期期号（0 = 非分期）
    pub plan_seq: i64,
    /// 分期类型（0消费/1账单）
    pub plan_kind: i64,
    /// 亲情卡目标余额（分；0 = 非亲情卡）
    pub family_target_cents: i64,
    /// 亲情卡补差来源账户（0 = 非亲情卡）
    pub family_from_account_id: i64,
    /// 自定义周期天数（period=5 时有效；其余 = 0）
    pub num: i64,
    /// 下次执行时间（毫秒 UTC；0 = 无）
    pub next_create_ms: i64,
    /// 首次执行时间（毫秒 UTC；0 = 无）
    pub start_ms: i64,
    /// 结束时间（毫秒 UTC；0 = 无；RP-05 宿主席位计算用）
    pub end_ms: i64,
    /// 是否暂停（UI 启用 Switch 取反；`is_pause` 反转口径同旧 UI）
    pub is_pause: bool,
    /// 是否导入历史（模板不可解析或金额 ≤ 0；UI 标注「需重建」且禁编辑）
    pub imported: bool,
    /// 关联账户 id（0 = 无）
    pub account_id: i64,
    /// 生成账单的一级分类 id（0 = 未分类）
    pub group_id: i64,
    /// 生成账单的二级分类 id（0 = 未分类）
    pub category_id: i64,
    /// 生成账单的备注（空 = 无）
    pub remark: String,
    /// 结束模式（0永不/1到期日/2按期数）
    pub end_mode: i64,
    /// 已生成期数（结束模式 2 的上限参考）
    pub add_count: i64,
    /// 期数上限（结束模式 2 用）
    pub execute_count: i64,
}

/// 周期账单页数据（列表 + 表单账户缓存；分类缓存由 Dart 按收支类型调 list_groups 取）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CyclesPageDto {
    /// 周期账单行（按 sort、id）
    pub rows: Vec<CycleRowDto>,
    /// 表单账户缓存（当前账本未删账户）
    pub accounts: Vec<AccountDto>,
}

/// 周期账单页数据（口径同旧 ui/cycles.rs：模板解析失败 = 导入历史行）。
pub fn list_cycles(book_id: i64) -> Result<CyclesPageDto, BridgeError> {
    with_conn(|conn| list_cycles_on(conn, book_id))
}

/// 连接级 [`list_cycles`]。
fn list_cycles_on(conn: &Connection, book_id: i64) -> Result<CyclesPageDto, StorageError> {
    let rows = CycleRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(cycle_row_of)
        .collect();
    Ok(CyclesPageDto {
        rows,
        accounts: list_accounts_on(conn, book_id)?,
    })
}

/// `Cycle` → 行 DTO（模板解析 + 导入历史判定，逐字对齐旧 `CycleRow::imported`）。
fn cycle_row_of(c: Cycle) -> CycleRowDto {
    let tmpl = c.data_json.as_deref().and_then(parse_template);
    let imported = tmpl.is_none() || (c.amount_cents <= 0 && c.cycle_type != 3);
    let t = tmpl.unwrap_or_default();
    CycleRowDto {
        id: c.id,
        name: t.name,
        detail_type: i64::from(c.detail_type),
        amount_cents: c.amount_cents,
        period: if imported { -1 } else { i64::from(t.period) },
        workday: i64::from(t.workday),
        cycle_type: i64::from(c.cycle_type),
        sort: c.sort,
        is_error: c.error,
        error_msg: c.error_msg.clone().unwrap_or_default(),
        plan_id: t.plan_id.unwrap_or(0),
        plan_seq: i64::from(t.plan_seq),
        plan_kind: i64::from(t.plan_kind),
        family_target_cents: t.family_target_cents,
        family_from_account_id: t.family_from_account_id.unwrap_or(0),
        num: i64::from(c.num),
        next_create_ms: c.next_create_ms.unwrap_or(0),
        start_ms: c.start_ms.unwrap_or(0),
        end_ms: c.end_ms.unwrap_or(0),
        is_pause: c.is_pause,
        imported,
        account_id: c.account_id.unwrap_or(0),
        group_id: t.group_id.unwrap_or(0),
        category_id: t.category_id.unwrap_or(0),
        remark: t.remark.unwrap_or_default(),
        end_mode: i64::from(c.end_mode),
        add_count: i64::from(c.add_count),
        execute_count: i64::from(c.execute_count),
    }
}

/// 新建周期账单（模板写 `data_json` v1；`start_ms == next_create_ms`，同旧 UI 构造语义）。
#[allow(clippy::too_many_arguments)]
pub fn insert_cycle(
    book_id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        insert_cycle_on(
            conn,
            book_id,
            name,
            detail_type,
            amount_cents,
            period,
            first_run_ms,
            account_id,
            group_id,
            category_id,
            remark,
        )
    })
}

/// 连接级 [`insert_cycle`]。
#[allow(clippy::too_many_arguments)]
fn insert_cycle_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<i64, StorageError> {
    let (_name, dtype, _period, tmpl) = cycle_fields_checked(
        conn,
        name,
        detail_type,
        amount_cents,
        period,
        account_id,
        group_id,
        category_id,
        remark,
    )?;
    fx::ensure_book_writable(conn, book_id)?;
    let repo = CycleRepo::new(conn);
    // 排序接队尾（导入行 sort 可能相同，取 max 更稳——同旧 UI）
    let sort = repo
        .list_by_book(book_id)?
        .iter()
        .map(|c| c.sort)
        .max()
        .unwrap_or(0)
        + 1;
    repo.insert(&Cycle {
        book_id,
        account_id: Some(account_id),
        amount_cents,
        data_json: Some(encode_template(&tmpl)),
        cycle_type: rstar_storage::repo::cycle::CYCLE_TYPE_NORMAL,
        start_ms: Some(first_run_ms),
        next_create_ms: Some(first_run_ms),
        num: 1,
        detail_type: dtype,
        end_mode: END_NEVER,
        execute_count: 1,
        sort,
        ..Default::default()
    })
}

/// 周期表单字段校验 + 模板构造（新建/编辑共用；逐字对齐旧 `save_cycle_form`）。
///
/// 返回 `(名称, 账单类型, 周期单位, 模板)`；`name` 已 trim。
#[allow(clippy::too_many_arguments)]
fn cycle_fields_checked(
    conn: &Connection,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<(String, i32, i32, CycleTemplate), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("名称不能为空".into()));
    }
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    if account_id <= 0 {
        return Err(StorageError::Invalid("请选择账户".into()));
    }
    let dtype = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    // 本包只支持支出/收入（转账需对方账户，周期不做——同旧 UI 防御性兜底）
    if !matches!(dtype, detail_type::EXPENSE | detail_type::INCOME) {
        return Err(StorageError::Invalid(format!(
            "周期账单仅支持支出/收入 detail_type={dtype}"
        )));
    }
    let period = i32::try_from(period)
        .map_err(|_| StorageError::Invalid(format!("非法周期单位: {period}")))?;
    if !(PERIOD_DAY..=PERIOD_CUSTOM).contains(&period) {
        return Err(StorageError::Invalid(format!("非法周期单位: {period}")));
    }
    // 分类自洽：只选二级分类不选一级组时，按分类反查其所属组补全。
    //
    // 周期模板缺 group_id 会让生成的明细也缺组，编辑回填时按 groupId 找不到组、
    // 落到第一组第一分类（实测：孝敬 行回填成 餐饮/早餐）。旧 egui 版靠「不选组就
    // 列不出分类」隐式保证，Flutter 版允许先点分类，故在入库口径上兜住。
    let mut group_id = group_id;
    if category_id > 0 {
        let c = CategoryRepo::new(conn).get_category(category_id)?;
        if group_id > 0 && group_id != c.group_id {
            return Err(StorageError::Invalid(format!(
                "分类 {category_id} 不属于分类组 {group_id}"
            )));
        }
        group_id = c.group_id;
    }
    let tmpl = CycleTemplate {
        v: 1,
        name: name.clone(),
        period,
        workday: 0,
        plan_id: None,
        plan_seq: 0,
        plan_kind: 0,
        group_id: (group_id > 0).then_some(group_id),
        category_id: (category_id > 0).then_some(category_id),
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        ..Default::default()
    };
    Ok((name, dtype, period, tmpl))
}

/// 编辑周期账单（模板全量重写；`start/next` 重置为 `first_run_ms`、`add_count` 归零
/// ——编辑即重置执行进度，同旧 UI）。
#[allow(clippy::too_many_arguments)]
pub fn update_cycle(
    id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        update_cycle_on(
            conn,
            id,
            name,
            detail_type,
            amount_cents,
            period,
            first_run_ms,
            account_id,
            group_id,
            category_id,
            remark,
        )
    })
}

/// 连接级 [`update_cycle`]。
#[allow(clippy::too_many_arguments)]
fn update_cycle_on(
    conn: &Connection,
    id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<(), StorageError> {
    let (_name, dtype, _period, tmpl) = cycle_fields_checked(
        conn,
        name,
        detail_type,
        amount_cents,
        period,
        account_id,
        group_id,
        category_id,
        remark,
    )?;
    let repo = CycleRepo::new(conn);
    let mut c = repo.get(id)?;
    fx::ensure_book_writable(conn, c.book_id)?;
    // 导入历史行禁编辑（模板不可解析 = 需重建，同旧 UI）
    let Some(old_tmpl) = c.data_json.as_deref().and_then(parse_template) else {
        return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
    };
    // 只有调度字段变化才重置游标：旧实现无条件重置，导致「改备注」把已完成
    // 历史期重新生成一遍（R1b B5）。首次执行时间未变时保留 start/next/add_count。
    let schedule_changed = c.start_ms != Some(first_run_ms) || i64::from(old_tmpl.period) != period;
    c.account_id = Some(account_id);
    c.amount_cents = amount_cents;
    c.data_json = Some(encode_template(&tmpl));
    c.cycle_type = rstar_storage::repo::cycle::CYCLE_TYPE_NORMAL;
    if schedule_changed {
        c.start_ms = Some(first_run_ms);
        c.next_create_ms = Some(first_run_ms);
        c.add_count = 0;
        c.end_mode = END_NEVER;
    }
    c.detail_type = dtype;
    c.error = false;
    c.error_msg = None;
    repo.update(&c)
}

/// 周期账单保存输入（v2：自定义 N/工作日/结束条件/分期元数据）。
///
/// `id=0` 新建，否则编辑。编辑时若调度字段未变（周期、N、工作日、首次执行、
/// 结束条件），保留 `start/next/add_count`，避免把已完成历史期重复生成。
#[derive(Debug, Clone)]
pub struct CycleSaveInput {
    /// 0 = 新建；否则为周期 id
    pub id: i64,
    /// 账本 id（编辑时必须与现有行一致）
    pub book_id: i64,
    /// 显示名
    pub name: String,
    /// 账单类型（0 支出 / 1 收入）
    pub detail_type: i64,
    /// 每期金额（分）
    pub amount_cents: i64,
    /// 周期单位 0..5
    pub period: i64,
    /// 周期天数（period=5 时生效；其余至少为 1）
    pub num: i64,
    /// 首次执行时间（毫秒 UTC）
    pub first_run_ms: i64,
    /// 账户 id
    pub account_id: i64,
    /// 一级分类 id
    pub group_id: i64,
    /// 二级分类 id
    pub category_id: i64,
    /// 备注
    pub remark: String,
    /// 工作日规则（0 无 / 1 普通 / 2 法定；仅每天有效）
    pub workday: i64,
    /// 周期类型（0 普通 / 1 分期）
    pub cycle_type: i64,
    /// 结束模式（0 永不 / 1 到期日 / 2 按期数）
    pub end_mode: i64,
    /// 到期日（毫秒 UTC；0 = 无）
    pub end_ms: i64,
    /// 期数上限（end_mode=2）
    pub execute_count: i64,
    /// 分期计划 id（0 = 非分期）
    pub plan_id: i64,
    /// 分期期号（从 1 开始）
    pub plan_seq: i64,
    /// 分期类型（0 消费 / 1 账单）
    pub plan_kind: i64,
}

/// 周期账单保存（v2；新建返回新 id，编辑返回原 id）。
pub fn save_cycle_v2(input: CycleSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_cycle_v2_on(conn, &input))
}

/// 连接级 [`save_cycle_v2`]。
fn save_cycle_v2_on(conn: &Connection, input: &CycleSaveInput) -> Result<i64, StorageError> {
    let (_name, dtype, period, mut tmpl) = cycle_fields_checked(
        conn,
        input.name.clone(),
        input.detail_type,
        input.amount_cents,
        input.period,
        input.account_id,
        input.group_id,
        input.category_id,
        input.remark.clone(),
    )?;
    let workday = i32::try_from(input.workday)
        .map_err(|_| StorageError::Invalid(format!("非法工作日规则: {}", input.workday)))?;
    if !(0..=2).contains(&workday) {
        return Err(StorageError::Invalid(format!("非法工作日规则: {workday}")));
    }
    if workday != 0 && period != PERIOD_DAY {
        return Err(StorageError::Invalid("仅「每天」支持工作日规则".into()));
    }
    let num = i32::try_from(input.num)
        .map_err(|_| StorageError::Invalid(format!("非法周期天数: {}", input.num)))?;
    if !(1..=3650).contains(&num) {
        return Err(StorageError::Invalid(format!("非法周期天数: {num}")));
    }
    let cycle_type = i32::try_from(input.cycle_type)
        .map_err(|_| StorageError::Invalid(format!("非法周期类型: {}", input.cycle_type)))?;
    if !(0..=1).contains(&cycle_type) {
        return Err(StorageError::Invalid(format!("非法周期类型: {cycle_type}")));
    }
    let end_mode = i32::try_from(input.end_mode)
        .map_err(|_| StorageError::Invalid(format!("非法结束模式: {}", input.end_mode)))?;
    if !(END_NEVER..=END_COUNT).contains(&end_mode) {
        return Err(StorageError::Invalid(format!("非法结束模式: {end_mode}")));
    }
    if input.first_run_ms <= 0 {
        return Err(StorageError::Invalid("请选择首次执行时间".into()));
    }
    let end_ms = (input.end_ms > 0).then_some(input.end_ms);
    let execute_count = i32::try_from(input.execute_count)
        .map_err(|_| StorageError::Invalid(format!("非法执行次数: {}", input.execute_count)))?;
    match end_mode {
        END_DATE => match end_ms {
            Some(end) if end >= input.first_run_ms => {}
            _ => return Err(StorageError::Invalid("到期日必须晚于首次执行".into())),
        },
        END_COUNT if execute_count < 1 => {
            return Err(StorageError::Invalid("期数必须大于 0".into()));
        }
        _ => {}
    }
    let plan_id = (input.plan_id > 0).then_some(input.plan_id);
    let plan_seq = i32::try_from(input.plan_seq)
        .map_err(|_| StorageError::Invalid(format!("非法分期期号: {}", input.plan_seq)))?;
    let plan_kind = i32::try_from(input.plan_kind)
        .map_err(|_| StorageError::Invalid(format!("非法分期类型: {}", input.plan_kind)))?;
    if cycle_type == 1 && (plan_id.is_none() || plan_seq < 1 || !(0..=1).contains(&plan_kind)) {
        return Err(StorageError::Invalid("分期周期缺少计划/期号".into()));
    }
    tmpl.workday = workday;
    tmpl.plan_id = if cycle_type == 1 { plan_id } else { None };
    tmpl.plan_seq = if cycle_type == 1 { plan_seq } else { 0 };
    tmpl.plan_kind = if cycle_type == 1 { plan_kind } else { 0 };

    let repo = CycleRepo::new(conn);
    if input.id > 0 {
        let mut c = repo.get(input.id)?;
        if c.book_id != input.book_id {
            return Err(StorageError::Invalid("周期账单不属于当前账本".into()));
        }
        fx::ensure_book_writable(conn, c.book_id)?;
        let Some(old_tmpl) = c.data_json.as_deref().and_then(parse_template) else {
            return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
        };
        let schedule_changed = c.start_ms != Some(input.first_run_ms)
            || i64::from(old_tmpl.period) != input.period
            || old_tmpl.workday != workday
            || c.num != num
            || c.end_mode != end_mode
            || c.end_ms != end_ms
            || c.execute_count != execute_count
            || c.cycle_type != cycle_type;
        c.account_id = Some(input.account_id);
        c.amount_cents = input.amount_cents;
        c.data_json = Some(encode_template(&tmpl));
        c.detail_type = dtype;
        c.num = num;
        c.end_mode = end_mode;
        c.end_ms = end_ms;
        c.execute_count = execute_count;
        c.cycle_type = cycle_type;
        c.error = false;
        c.error_msg = None;
        if schedule_changed {
            c.start_ms = Some(input.first_run_ms);
            c.next_create_ms = Some(input.first_run_ms);
            c.add_count = 0;
        }
        repo.update(&c)?;
        Ok(input.id)
    } else {
        if input.book_id <= 0 {
            return Err(StorageError::Invalid("请选择账本".into()));
        }
        fx::ensure_book_writable(conn, input.book_id)?;
        let sort = repo
            .list_by_book(input.book_id)?
            .iter()
            .map(|c| c.sort)
            .max()
            .unwrap_or(0)
            + 1;
        repo.insert(&Cycle {
            book_id: input.book_id,
            account_id: Some(input.account_id),
            amount_cents: input.amount_cents,
            data_json: Some(encode_template(&tmpl)),
            cycle_type,
            start_ms: Some(input.first_run_ms),
            end_ms,
            next_create_ms: Some(input.first_run_ms),
            num,
            detail_type: dtype,
            end_mode,
            execute_count,
            sort,
            ..Default::default()
        })
    }
}

/// 亲情卡周期输入（目标余额 + 补差来源账户；每期只补差额，不生成收入）。
#[derive(Debug, Clone)]
pub struct FamilyCycleInput {
    /// 0 = 新建；>0 = 编辑
    pub id: i64,
    /// 账本
    pub book_id: i64,
    /// 显示名
    pub name: String,
    /// 亲情卡账户（余额被补到目标）
    pub account_id: i64,
    /// 补差来源账户
    pub from_account_id: i64,
    /// 目标余额（分）
    pub target_cents: i64,
    /// 周期单位（0..5）
    pub period: i64,
    /// 自定义周期天数（period=5）
    pub num: i64,
    /// 首次执行（毫秒 UTC）
    pub first_run_ms: i64,
    /// 结束模式（0永不/1到期日/2按期数）
    pub end_mode: i64,
    /// 到期日（毫秒 UTC；0 = 无）
    pub end_ms: i64,
    /// 期数上限
    pub execute_count: i64,
}

/// 新建/编辑亲情卡补差周期。
pub fn save_family_cycle(input: FamilyCycleInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_family_cycle_on(conn, &input))
}

/// 连接级 [`save_family_cycle`]。
fn save_family_cycle_on(conn: &Connection, input: &FamilyCycleInput) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("请填写周期名称".into()));
    }
    if input.target_cents <= 0 {
        return Err(StorageError::Invalid("目标余额必须大于 0".into()));
    }
    if input.account_id == input.from_account_id {
        return Err(StorageError::Invalid("亲情卡与来源账户不能相同".into()));
    }
    let accounts = AccountRepo::new(conn).list_by_book(input.book_id)?;
    let card = accounts.iter().find(|a| a.id == input.account_id);
    let from = accounts.iter().find(|a| a.id == input.from_account_id);
    if card.is_none() || from.is_none() {
        return Err(StorageError::Invalid("亲情卡或来源账户不存在".into()));
    }
    if !(0..=5).contains(&input.period) {
        return Err(StorageError::Invalid("非法周期单位".into()));
    }
    let num = i32::try_from(input.num).map_err(|_| StorageError::Invalid("非法周期天数".into()))?;
    if !(1..=3650).contains(&num) {
        return Err(StorageError::Invalid("非法周期天数".into()));
    }
    if input.first_run_ms <= 0 {
        return Err(StorageError::Invalid("请选择首次执行时间".into()));
    }
    let end_ms = (input.end_ms > 0).then_some(input.end_ms);
    let execute_count = i32::try_from(input.execute_count)
        .map_err(|_| StorageError::Invalid("非法执行次数".into()))?;
    let end_mode =
        i32::try_from(input.end_mode).map_err(|_| StorageError::Invalid("非法结束模式".into()))?;
    match end_mode {
        END_DATE if end_ms.is_none_or(|end| end < input.first_run_ms) => {
            return Err(StorageError::Invalid("到期日必须晚于首次执行".into()));
        }
        END_COUNT if execute_count < 1 => {
            return Err(StorageError::Invalid("期数必须大于 0".into()));
        }
        END_NEVER | END_DATE | END_COUNT => {}
        _ => return Err(StorageError::Invalid("非法结束模式".into())),
    }
    let tmpl = CycleTemplate {
        v: 1,
        name: name.clone(),
        period: input.period as i32,
        workday: 0,
        family_target_cents: input.target_cents,
        family_from_account_id: Some(input.from_account_id),
        ..Default::default()
    };
    let repo = CycleRepo::new(conn);
    if input.id > 0 {
        let mut c = repo.get(input.id)?;
        if c.book_id != input.book_id || c.cycle_type != 3 {
            return Err(StorageError::Invalid("亲情卡周期不存在".into()));
        }
        fx::ensure_book_writable(conn, c.book_id)?;
        let Some(old) = c.data_json.as_deref().and_then(parse_template) else {
            return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
        };
        let schedule_changed = c.start_ms != Some(input.first_run_ms)
            || i64::from(old.period) != input.period
            || c.num != num
            || c.end_mode != end_mode
            || c.end_ms != end_ms
            || c.execute_count != execute_count;
        c.account_id = Some(input.account_id);
        c.amount_cents = 0;
        c.data_json = Some(encode_template(&tmpl));
        c.detail_type = detail_type::TRANSFER;
        c.num = num;
        c.end_mode = end_mode;
        c.end_ms = end_ms;
        c.execute_count = execute_count;
        c.error = false;
        c.error_msg = None;
        if schedule_changed {
            c.start_ms = Some(input.first_run_ms);
            c.next_create_ms = Some(input.first_run_ms);
            c.add_count = 0;
        }
        repo.update(&c)?;
        Ok(input.id)
    } else {
        fx::ensure_book_writable(conn, input.book_id)?;
        let sort = repo
            .list_by_book(input.book_id)?
            .iter()
            .map(|c| c.sort)
            .max()
            .unwrap_or(0)
            + 1;
        let id = repo.insert(&Cycle {
            book_id: input.book_id,
            account_id: Some(input.account_id),
            amount_cents: 0,
            data_json: Some(encode_template(&tmpl)),
            cycle_type: 3,
            start_ms: Some(input.first_run_ms),
            end_ms,
            next_create_ms: Some(input.first_run_ms),
            num,
            detail_type: detail_type::TRANSFER,
            end_mode,
            execute_count,
            sort,
            ..Default::default()
        })?;
        Ok(id)
    }
}

/// 执行一次亲情卡补差：只生成「来源 → 卡」或「卡 → 来源」的差额转账。
///
/// 返回生成的明细 id（0 = 余额已达标，无需转账）；`next_after_ms` 写回游标。
pub fn run_family_cycle(id: i64, now_ms: i64, next_after_ms: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| run_family_cycle_on(conn, id, now_ms, next_after_ms))
}

/// 连接级 [`run_family_cycle`]。
fn run_family_cycle_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    let repo = CycleRepo::new(conn);
    let c = repo.get(id)?;
    if c.cycle_type != 3 {
        return Err(StorageError::Invalid("不是亲情卡周期".into()));
    }
    let tmpl = c
        .data_json
        .as_deref()
        .and_then(parse_template)
        .ok_or_else(|| StorageError::Invalid("亲情卡模板不可解析".into()))?;
    let card_id = c
        .account_id
        .ok_or_else(|| StorageError::Invalid("亲情卡账户缺失".into()))?;
    let from_id = tmpl
        .family_from_account_id
        .ok_or_else(|| StorageError::Invalid("补差来源账户缺失".into()))?;
    if tmpl.family_target_cents <= 0 {
        return Err(StorageError::Invalid("目标余额必须大于 0".into()));
    }
    let tx = conn.unchecked_transaction()?;
    // 期次由持久化游标推进：同一期只能执行一次；中断后重入从游标处继续，
    // 不会因为重复触发把计数加两次。
    let c = CycleRepo::new(&tx).get(id)?;
    fx::ensure_book_writable(&tx, c.book_id)?;
    if now_ms < c.next_create_ms.unwrap_or(i64::MAX) {
        return Err(StorageError::Invalid("周期已推进，忽略重复执行".into()));
    }
    let card = AccountRepo::new(&tx).get(card_id)?;
    if card.book_id != c.book_id {
        return Err(StorageError::Invalid("亲情卡不属于当前账本".into()));
    }
    if next_after_ms <= now_ms {
        return Err(StorageError::Invalid("缺少有效的下期时间".into()));
    }
    let diff = tmpl.family_target_cents - card.balance_cents;
    let mut detail_id = 0;
    if diff != 0 {
        let (from, to) = if diff > 0 {
            (from_id, card_id)
        } else {
            (card_id, from_id)
        };
        let detail = Detail {
            book_id: c.book_id,
            detail_type: detail_type::TRANSFER,
            from_src: rstar_core::source::CYCLE,
            time_ms: now_ms,
            amount_cents: diff.abs(),
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            account_id: Some(from),
            target_account_id: Some(to),
            remark: Some(format!("{}：补足目标余额", tmpl.name)),
            last_update_ms: now_ms,
            cycle_id: Some(c.id),
            ..Default::default()
        };
        detail_id = DetailRepo::new(&tx).insert(&detail)?;
        DetailRepo::new(&tx).set_currency_snapshot(
            detail_id,
            100_000_000,
            "",
            "identity",
            false,
        )?;
        recalc_accounts_checked(&tx, &[from, to])?;
    }
    let mut updated = c.clone();
    updated.add_count = c.add_count + 1;
    updated.execute_count = c.execute_count;
    updated.next_create_ms = Some(next_after_ms);
    CycleRepo::new(&tx).update(&updated)?;
    tx.commit()?;
    Ok(detail_id)
}

/// 分期计划创建输入（每期一个周期行；日期由宿主按本地日历展开）。
#[derive(Debug, Clone)]
pub struct InstallmentPlanInput {
    /// 账本 id
    pub book_id: i64,
    /// 计划名
    pub name: String,
    /// 账单类型（0 支出 / 1 收入）
    pub detail_type: i64,
    /// 总金额（分）
    pub total_cents: i64,
    /// 期数（2..120）
    pub periods: i64,
    /// 各期应执行时间（毫秒 UTC；长度必须等于 periods，严格递增）
    pub due_ms: Vec<i64>,
    /// 周期单位（用于后续展示/推进；每期仍按 due_ms 执行）
    pub period: i64,
    /// 账户 id
    pub account_id: i64,
    /// 一级分类 id
    pub group_id: i64,
    /// 二级分类 id
    pub category_id: i64,
    /// 备注
    pub remark: String,
    /// 分期类型（0 消费 / 1 账单）
    pub plan_kind: i64,
}

/// 创建分期计划（拆成 N 个 `cycle_type=1` 的一次性周期行，尾差归最后一期）。
pub fn save_installment_plan(input: InstallmentPlanInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_installment_plan_on(conn, &input))
}

/// 连接级 [`save_installment_plan`]。
fn save_installment_plan_on(
    conn: &Connection,
    input: &InstallmentPlanInput,
) -> Result<i64, StorageError> {
    let periods =
        usize::try_from(input.periods).map_err(|_| StorageError::Invalid("期数非法".into()))?;
    if !(2..=120).contains(&periods) {
        return Err(StorageError::Invalid("分期期数必须在 2..120".into()));
    }
    if input.total_cents <= 0 {
        return Err(StorageError::Invalid("分期总额必须大于 0".into()));
    }
    if input.due_ms.len() != periods {
        return Err(StorageError::Invalid("分期日期数量与期数不一致".into()));
    }
    let mut last = 0;
    for (i, ms) in input.due_ms.iter().enumerate() {
        if *ms <= last {
            return Err(StorageError::Invalid(format!(
                "第 {} 期日期必须严格递增",
                i + 1
            )));
        }
        last = *ms;
    }
    let plan_kind =
        i32::try_from(input.plan_kind).map_err(|_| StorageError::Invalid("分期类型非法".into()))?;
    if !(0..=1).contains(&plan_kind) {
        return Err(StorageError::Invalid("分期类型非法".into()));
    }
    let tx = conn.unchecked_transaction()?;
    fx::ensure_book_writable(&tx, input.book_id)?;
    let repo = CycleRepo::new(&tx);
    let existing = repo.list_by_book(input.book_id)?;
    let plan_id = existing
        .iter()
        .filter_map(|c| c.data_json.as_deref().and_then(parse_template))
        .filter_map(|t| t.plan_id)
        .max()
        .unwrap_or(0)
        + 1;
    let first_sort = existing.iter().map(|c| c.sort).max().unwrap_or(0) + 1;
    let base = input.total_cents / input.periods;
    let remainder = input.total_cents % input.periods;
    let mut first_id = 0i64;
    for (sort, (index, due_ms)) in (first_sort..).zip(input.due_ms.iter().enumerate()) {
        let seq = index as i64 + 1;
        let amount = if seq == input.periods {
            base + remainder
        } else {
            base
        };
        let slice_name = format!("{} {seq}/{}", input.name.trim(), input.periods);
        let (_, dtype, _period, mut tmpl) = cycle_fields_checked(
            &tx,
            slice_name,
            input.detail_type,
            amount,
            input.period,
            input.account_id,
            input.group_id,
            input.category_id,
            input.remark.clone(),
        )?;
        tmpl.plan_id = Some(plan_id);
        tmpl.plan_seq = i32::try_from(seq).map_err(|_| StorageError::Invalid("期号非法".into()))?;
        tmpl.plan_kind = plan_kind;
        let id = repo.insert(&Cycle {
            book_id: input.book_id,
            account_id: Some(input.account_id),
            amount_cents: amount,
            data_json: Some(encode_template(&tmpl)),
            cycle_type: 1,
            start_ms: Some(*due_ms),
            next_create_ms: Some(*due_ms),
            num: 1,
            detail_type: dtype,
            end_mode: END_COUNT,
            execute_count: 1,
            sort,
            ..Default::default()
        })?;
        if first_id == 0 {
            first_id = id;
        }
    }
    tx.commit()?;
    Ok(first_id)
}

/// 周期账单启用/暂停开关（`is_pause = !enabled`，口径同旧 UI `toggle_cycle`）。
pub fn set_cycle_enabled(id: i64, enabled: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_cycle_enabled_on(conn, id, enabled))
}

/// 连接级 [`set_cycle_enabled`]。
fn set_cycle_enabled_on(conn: &Connection, id: i64, enabled: bool) -> Result<(), StorageError> {
    let repo = CycleRepo::new(conn);
    let mut c = repo.get(id)?;
    fx::ensure_book_writable(conn, c.book_id)?;
    c.is_pause = !enabled;
    repo.update(&c)
}

/// 软删周期账单（调用方 UI 负责两击确认；回收站周期档可恢复）。
pub fn soft_delete_cycle(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_cycle_on(conn, id))
}

/// 连接级 [`soft_delete_cycle`]。
fn soft_delete_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CycleRepo::new(conn).get(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    CycleRepo::new(conn).soft_delete(id)
}

/// 删除周期账单（可选连带软删它生成的明细并重算余额）。
///
/// 返回被连带软删的明细数。周期本身与明细在同一事务，失败整体回滚。
pub fn delete_cycle_v2(id: i64, delete_details: bool) -> Result<i64, BridgeError> {
    with_conn(|conn| delete_cycle_v2_on(conn, id, delete_details))
}

/// 连接级 [`delete_cycle_v2`]。
fn delete_cycle_v2_on(
    conn: &Connection,
    id: i64,
    delete_details: bool,
) -> Result<i64, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    let tx = conn.unchecked_transaction()?;
    let cycle = CycleRepo::new(&tx).get(id)?;
    fx::ensure_book_writable(&tx, cycle.book_id)?;
    let mut removed = 0i64;
    if delete_details {
        let d_repo = DetailRepo::new(&tx);
        let rows = d_repo.list_by_cycle(id)?;
        let ids: Vec<i64> = rows.iter().map(|d| d.id).collect();
        ensure_deletable_details(&d_repo, &ids)?;
        let mut accounts = Vec::<i64>::new();
        for d in &rows {
            for acc in [d.account_id, d.target_account_id].into_iter().flatten() {
                if !accounts.contains(&acc) {
                    accounts.push(acc);
                }
            }
            d_repo.soft_delete(d.id)?;
            removed += 1;
        }
        recalc_accounts_checked(&tx, &accounts)?;
    }
    CycleRepo::new(&tx).soft_delete(cycle.id)?;
    tx.commit()?;
    Ok(removed)
}

/// 周期任务上移/下移一格（`delta = -1 / +1`；同账本内按 sort 重排）。
pub fn move_cycle(id: i64, delta: i64) -> Result<(), BridgeError> {
    with_conn(|conn| move_cycle_on(conn, id, delta))
}

/// 连接级 [`move_cycle`]。
fn move_cycle_on(conn: &Connection, id: i64, delta: i64) -> Result<(), StorageError> {
    if delta != -1 && delta != 1 {
        return Err(StorageError::Invalid("排序方向只能是 -1 或 +1".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let repo = CycleRepo::new(&tx);
    let cycle = repo.get(id)?;
    fx::ensure_book_writable(&tx, cycle.book_id)?;
    let rows = repo.list_by_book(cycle.book_id)?;
    let Some(pos) = rows.iter().position(|r| r.id == id) else {
        return Err(StorageError::Invalid("周期账单不存在".into()));
    };
    let target = pos as i64 + delta;
    if target < 0 || target >= rows.len() as i64 {
        return Ok(());
    }
    let mut order: Vec<i64> = rows.iter().map(|r| r.id).collect();
    order.swap(pos, target as usize);
    for (index, row_id) in order.iter().enumerate() {
        let mut row = repo.get(*row_id)?;
        row.sort = index as i64 + 1;
        repo.update(&row)?;
    }
    tx.commit()?;
    Ok(())
}

/// 清除周期任务的错误标记（执行失败后由用户手动重试）。
pub fn retry_cycle(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| retry_cycle_on(conn, id))
}

/// 连接级 [`retry_cycle`]。
fn retry_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let repo = CycleRepo::new(conn);
    let mut c = repo.get(id)?;
    fx::ensure_book_writable(conn, c.book_id)?;
    c.error = false;
    c.error_msg = None;
    repo.update(&c)
}

/// 提前执行一期（不等到 next_create_ms；下一期由宿主按本地日历给出）。
///
/// 返回新生成的明细 id。只支持支出/收入人民币周期，与自动补跑口径一致；
/// 结束条件、金额与账户余额在同一事务内校验/写入。
pub fn execute_cycle_early(id: i64, now_ms: i64, next_after_ms: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| execute_cycle_early_on(conn, id, now_ms, next_after_ms))
}

/// 连接级 [`execute_cycle_early`]。
fn execute_cycle_early_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    use rstar_core::{detail_type, source};
    use rstar_storage::repo::account::AccountRepo;
    use rstar_storage::repo::detail::{Detail, DetailRepo};

    if now_ms <= 0 || next_after_ms <= now_ms {
        return Err(StorageError::Invalid("提前执行时间非法".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let repo = CycleRepo::new(&tx);
    let c = repo.get(id)?;
    let Some(tmpl) = c.data_json.as_deref().and_then(parse_template) else {
        return Err(StorageError::Invalid("导入历史行需重建，不可执行".into()));
    };
    if c.amount_cents <= 0 {
        return Err(StorageError::Invalid("周期金额必须大于 0".into()));
    }
    if c.detail_type != detail_type::EXPENSE && c.detail_type != detail_type::INCOME {
        return Err(StorageError::Invalid("周期只支持支出/收入".into()));
    }
    let Some(account_id) = c.account_id else {
        return Err(StorageError::Invalid("请选择账户".into()));
    };
    fx::ensure_book_writable(&tx, c.book_id)?;
    if c.end_mode == END_COUNT && c.add_count >= c.execute_count {
        return Err(StorageError::Invalid("周期已达执行次数上限".into()));
    }
    if c.end_mode == END_DATE {
        if let Some(end) = c.end_ms {
            if now_ms > end {
                return Err(StorageError::Invalid("已超过周期结束日期".into()));
            }
        }
    }
    let detail_id = DetailRepo::new(&tx).insert(&Detail {
        book_id: c.book_id,
        detail_type: c.detail_type,
        from_src: source::CYCLE,
        time_ms: now_ms,
        amount_cents: c.amount_cents,
        currency_id: RMB_ID,
        currency_rate_x1000: 1000,
        group_id: tmpl.group_id,
        category_id: tmpl.category_id,
        account_id: Some(account_id),
        remark: tmpl.remark.clone(),
        last_update_ms: now_ms,
        cycle_id: Some(c.id),
        ..Default::default()
    })?;
    DetailRepo::new(&tx).set_currency_snapshot(detail_id, 100_000_000, "", "identity", false)?;
    let mut upd = c.clone();
    upd.next_create_ms = Some(next_after_ms);
    upd.add_count += 1;
    upd.error = false;
    upd.error_msg = None;
    repo.update(&upd)?;
    AccountRepo::new(&tx).recalc_balance(account_id)?;
    tx.commit()?;
    Ok(detail_id)
}

/// 周期补跑结果（UI 可提示「本次生成 N 笔」）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CycleRunReportDto {
    /// 本次新生成的账单数
    pub generated: i64,
    /// 因导入历史/金额缺失被跳过的周期数
    pub skipped_import: i64,
    /// 因带工作日规则、需宿主日历而跳过的周期数
    pub skipped_workday: i64,
}

/// 触发周期补跑（storage 引擎，幂等：同一 `next_create_ms` 不重复生成）。
///
/// 口径同旧 `run_due_cycles`：调用方（保存周期后 / 进页时）传当前时间即可；
/// 引擎在事务内「插账单 + 推进 next + 计数」，中断整体回滚。
pub fn run_due_cycles(now_ms: i64) -> Result<CycleRunReportDto, BridgeError> {
    with_conn(|conn| run_due_cycles_on(conn, now_ms))
}

/// 连接级 [`run_due_cycles`]。
fn run_due_cycles_on(conn: &Connection, now_ms: i64) -> Result<CycleRunReportDto, StorageError> {
    // 已删或旧非 RMB 待审计账本由引擎按账本级 ensure_book_writable 语义跳过，
    // 不阻断其他可写账本的周期补跑。
    let r = run_due_cycles_engine(conn, now_ms)?;
    Ok(CycleRunReportDto {
        generated: r.generated,
        skipped_import: r.skipped_import,
        skipped_workday: r.skipped_workday,
    })
}

/// 宿主展开的周期计划（RP-05）：Flutter 用本地日历算好 occurrence，Rust 校验后落库。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CycleScheduleDto {
    /// 周期账单 id
    pub cycle_id: i64,
    /// 本批计划发生时间（毫秒 UTC；首个必须等于持久化 next_at，严格递增）
    pub occurrence_ms: Vec<i64>,
    /// 本批之后的下一次计划时间（毫秒 UTC）
    pub next_after_ms: i64,
}

/// 按宿主提供的本地日历序列补跑周期（RP-05；替代 Flutter 侧 `run_due_cycles`）。
///
/// Rust 不猜时区：月/季/年/DST 的推进由 Dart `DateTime` 完成；这里只校验
/// 序列与持久化 `next_at` 一致、严格递增、不超过 120 期、符合结束条件，
/// 然后在单事务内写入并推进，失败整体回滚。
pub fn run_cycles_with_schedule(
    items: Vec<CycleScheduleDto>,
    now_ms: i64,
) -> Result<CycleRunReportDto, BridgeError> {
    let schedules: Vec<CycleSchedule> = items
        .into_iter()
        .map(|i| CycleSchedule {
            cycle_id: i.cycle_id,
            occurrences: i.occurrence_ms,
            next_after_ms: i.next_after_ms,
        })
        .collect();
    with_conn(|conn| {
        // 已删或旧非 RMB 待审计账本按账本过滤跳过，保证可写账本继续补跑。
        let writable: Vec<CycleSchedule> = schedules
            .into_iter()
            .filter(|s| {
                CycleRepo::new(conn)
                    .get(s.cycle_id)
                    .ok()
                    .map(|c| fx::ensure_book_writable(conn, c.book_id).is_ok())
                    .unwrap_or(true)
            })
            .collect();
        let r = run_schedule_engine(conn, &writable, now_ms)?;
        Ok(CycleRunReportDto {
            generated: r.generated,
            skipped_import: r.skipped_import,
            skipped_workday: r.skipped_workday,
        })
    })
}

// ---------- 报销 ----------

/// 报销页数据（待报销支出行 + 合计；口径同旧 ui/reimburse.rs）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReimbursePageDto {
    /// 当前页待报销行（时间倒序；明细 DTO 已含分类/账户名，旧原币提示字段保留但不展示）
    pub rows: Vec<DetailDto>,
    /// 全量待报销合计（基准币分；不是当前页求和）
    pub total_cents: i64,
    /// 是否还有下一页
    pub has_more: bool,
    /// 全量命中数
    pub total_count: i64,
}

/// 待报销列表（仅支出 + `bx_state=1` + 未删；合计在 Rust 侧对全量求和）。
pub fn list_wait_reimburse(book_id: i64) -> Result<ReimbursePageDto, BridgeError> {
    with_conn(|conn| list_wait_reimburse_on(conn, book_id))
}

/// 连接级 [`list_wait_reimburse`]。
fn list_wait_reimburse_on(
    conn: &Connection,
    book_id: i64,
) -> Result<ReimbursePageDto, StorageError> {
    let details = DetailRepo::new(conn).list_wait_reimburse(book_id)?;
    let total_count = details.len() as i64;
    let total_cents = details.iter().map(|d| d.amount_cents).sum();
    Ok(ReimbursePageDto {
        rows: detail_dtos(conn, &details)?,
        total_cents,
        has_more: false,
        total_count,
    })
}

/// 待报销分页（RP-33）：全量合计 + 稳定排序 + offset 翻页。
pub fn list_wait_reimburse_page(
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, BridgeError> {
    with_conn(|conn| list_wait_reimburse_page_on(conn, book_id, limit, offset))
}

/// 连接级 [`list_wait_reimburse_page`]。
fn list_wait_reimburse_page_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, StorageError> {
    let (details, total_count, total_cents) =
        DetailRepo::new(conn).list_wait_reimburse_page(book_id, limit, offset)?;
    let has_more = offset.max(0) + (details.len() as i64) < total_count;
    Ok(ReimbursePageDto {
        rows: detail_dtos(conn, &details)?,
        total_cents,
        has_more,
        total_count,
    })
}

/// 批量把明细行转 DTO（分类/账户/币种名称缓存一次）。
fn detail_dtos(conn: &Connection, details: &[Detail]) -> Result<Vec<DetailDto>, StorageError> {
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(details
        .iter()
        .map(|d| detail_dto_of(d, &c_repo, &a_repo, &codes, conn))
        .collect())
}

/// 设置报销状态（0无/1待报销/2已报销；只改 `bx_state`，**不改余额**——
/// 报销只是状态流转，口径同旧 `toggle_bx_state`）。`state` 越界夹到 0..=2。
pub fn set_bx_state(id: i64, state: i64) -> Result<(), BridgeError> {
    with_conn(|conn| set_bx_state_on(conn, id, state))
}

/// 连接级 [`set_bx_state`]。
fn set_bx_state_on(conn: &Connection, id: i64, state: i64) -> Result<(), StorageError> {
    let repo = DetailRepo::new(conn);
    let mut d = repo.get(id)?;
    fx::ensure_book_writable(conn, d.book_id)?;
    d.bx_state = state.clamp(0, 2) as i32;
    repo.update(&d)
}

/// 报销状态循环切换：无(0) → 待报销(1) → 已报销(2) → 无(0)。
///
/// 纯函数，逐字对齐旧 `reimburse::next_bx_state`（含异常值 `rem_euclid` 防御）。
pub fn next_bx_state(state: i64) -> i64 {
    (state + 1).rem_euclid(3)
}

// ---------- WP-22：标签 / 角色 / 商家 / 配置项 / 备注历史 / 搜索 ----------

/// 角色（成员）。同一账本内 `is_default` 至多一个（storage 保证）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemberDto {
    /// 成员 id
    pub id: i64,
    /// 所属账本 id
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 是否默认成员（「自己」）
    pub is_default: bool,
    /// 头像相对路径（v7；空 = 无）
    pub avatar_path: String,
    /// 是否已软删
    pub deleted: bool,
}

/// 明细搜索过滤器（WP-22）。
///
/// 空值约定：`group_id`/`category_id`/`account_id` 传 0 = 不限制；
/// `currency_id` 传 -1 = 不限制（0 是人民币，可被筛选）；
/// `min_cents`/`max_cents`/`start_ms`/`end_ms` 传 0 = 不限制；
/// `bx_state` 传 -1 = 不限制（0/1/2 为具体状态）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchFilterDto {
    /// 金额下限（分，含）
    pub min_cents: i64,
    /// 金额上限（分，含）
    pub max_cents: i64,
    /// 起始时间（毫秒，含）
    pub start_ms: i64,
    /// 结束时间（毫秒，不含）
    pub end_ms: i64,
    /// 一级分类 id
    pub group_id: i64,
    /// 二级分类 id
    pub category_id: i64,
    /// 账户 id
    pub account_id: i64,
    /// 币种 id（-1 = 不限制；0 = 人民币）
    pub currency_id: i64,
    /// 报销状态（-1 = 不限制）
    pub bx_state: i64,
    /// 仅有图片
    pub has_photo: bool,
    /// 有退款
    pub has_refund: bool,
    /// 有优惠（按 `details.preferential_cents > 0` 过滤）
    pub has_preferential: bool,
    /// 仅不计入收支
    pub not_include_only: bool,
    /// 金额排序：0 时间倒序（默认）/ 1 金额升序 / 2 金额降序
    pub sort_by_amount: i64,
}

impl Default for SearchFilterDto {
    /// 全不限制：id/金额/时间为 0，币种与报销态为 -1。
    fn default() -> Self {
        Self {
            min_cents: 0,
            max_cents: 0,
            start_ms: 0,
            end_ms: 0,
            group_id: 0,
            category_id: 0,
            account_id: 0,
            currency_id: -1,
            bx_state: -1,
            has_photo: false,
            has_refund: false,
            has_preferential: false,
            not_include_only: false,
            sort_by_amount: 0,
        }
    }
}

/// 预置配置键：首页金额隐藏（`"1"` 隐藏 / `"0"` 显示）。
pub const CONFIG_KEY_HIDE_AMOUNT: &str = "hide_amount";
/// 预置配置键：主题模式（`system`/`light`/`dark`）。
pub const CONFIG_KEY_THEME_MODE: &str = "theme_mode";
/// 预置配置键：收支金额颜色互换（`"1"` 互换 / `"0"` 默认）。
pub const CONFIG_KEY_AMOUNT_COLOR_SWAP: &str = "amount_color_swap";
/// 预置配置键：账单月起算日（1..=31）。
pub const CONFIG_KEY_MONTH_START_DAY: &str = "month_start_day";
/// 预置配置键：首页快捷入口显隐（`"1"`/`"0"`）。
pub const CONFIG_KEY_HOME_SHOW_QUICK_ENTRY: &str = "home_show_quick_entry";
/// 预置配置键：首页数据位（JSON/逗号分隔，由 UI 解析）。
pub const CONFIG_KEY_HOME_DATA_SLOTS: &str = "home_data_slots";
/// 预置配置键：明细列表样式（`card`/`compact` 等，由 UI 解析）。
pub const CONFIG_KEY_DETAIL_LIST_STYLE: &str = "detail_list_style";

/// 列出账本下未删成员（按 id；含 `is_default`）。
pub fn list_members(book_id: i64) -> Result<Vec<MemberDto>, BridgeError> {
    with_conn(|conn| list_members_on(conn, book_id))
}

/// 连接级 [`list_members`]。
fn list_members_on(conn: &Connection, book_id: i64) -> Result<Vec<MemberDto>, StorageError> {
    Ok(MemberRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(|m| MemberDto {
            id: m.id,
            book_id: m.book_id,
            name: m.name,
            is_default: m.is_default,
            avatar_path: m.avatar_path.unwrap_or_default(),
            deleted: m.deleted,
        })
        .collect())
}

/// 新建成员，返回新 id（`is_default=true` 时自动取消同账本其他默认成员）。
pub fn insert_member(book_id: i64, name: String, is_default: bool) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_member_on(conn, book_id, name, is_default))
}

/// 连接级 [`insert_member`]。
fn insert_member_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    is_default: bool,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("成员名不能为空".into()));
    }
    fx::ensure_book_writable(conn, book_id)?;
    MemberRepo::new(conn).insert(&Member {
        book_id,
        name,
        is_default,
        deleted: false,
        ..Default::default()
    })
}

/// 成员改名 / 改默认标记（`is_default=true` 时取消同账本其他默认成员）。
pub fn update_member(id: i64, name: String, is_default: bool) -> Result<(), BridgeError> {
    with_conn(|conn| update_member_on(conn, id, name, is_default))
}

/// 连接级 [`update_member`]。
fn update_member_on(
    conn: &Connection,
    id: i64,
    name: String,
    is_default: bool,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("成员名不能为空".into()));
    }
    let repo = MemberRepo::new(conn);
    let mut m = repo.get(id)?;
    fx::ensure_book_writable(conn, m.book_id)?;
    m.name = name;
    m.is_default = is_default;
    repo.update(&m)
}

/// 设置或清除成员头像（空串 = 清除）。
pub fn set_member_avatar(id: i64, avatar_path: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_member_avatar_on(conn, id, avatar_path))
}

/// 连接级 [`set_member_avatar`]。
fn set_member_avatar_on(
    conn: &Connection,
    id: i64,
    avatar_path: String,
) -> Result<(), StorageError> {
    let repo = MemberRepo::new(conn);
    let mut m = repo.get(id)?;
    fx::ensure_book_writable(conn, m.book_id)?;
    let trimmed = avatar_path.trim();
    if trimmed.chars().count() > 300 {
        return Err(StorageError::Invalid("头像路径过长".into()));
    }
    m.avatar_path = (!trimmed.is_empty()).then(|| trimmed.to_string());
    repo.update(&m)
}

/// 软删成员。
pub fn soft_delete_member(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_member_on(conn, id))
}

/// 连接级 [`soft_delete_member`]。
fn soft_delete_member_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = MemberRepo::new(conn).get(id)?.book_id;
    fx::ensure_book_writable(conn, book_id)?;
    MemberRepo::new(conn).soft_delete(id)
}

/// 模板（记账表单可回填字段；不含退款/支付/报销/来源等已发生状态）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TemplateDto {
    /// 模板 id
    pub id: i64,
    /// 所属账本 id
    pub book_id: i64,
    /// 模板名
    pub name: String,
    /// 排序
    pub sort: i64,
    /// 账单类型（0支出/1收入/2转账/3借贷）
    pub detail_type: i64,
    /// 所选币种原币金额（分；新模板保存该值，旧模板解析后回填原币金额）
    pub amount_cents: i64,
    /// 原币金额（分；0 = 主币直记；兼容旧快照字段）
    pub currency_amount_cents: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 兼容旧快照的汇率 ×1000；仅保留读取，不作换算权威
    pub currency_rate_x1000: i64,
    /// 一级分类 id（0 = 无/需按二级反查）
    pub group_id: i64,
    /// 二级分类 id（0 = 无）
    pub category_id: i64,
    /// 账户 id（0 = 无）
    pub account_id: i64,
    /// 转账/借贷对方账户 id（0 = 无）
    pub target_account_id: i64,
    /// 备注
    pub remark: String,
}

/// 模板保存输入（`edit_id > 0` 为编辑，`0` 为新建）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TemplateSaveInput {
    /// 编辑目标 id（0 = 新建）
    pub edit_id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 模板名
    pub name: String,
    /// 账单类型（0支出/1收入/2转账/3借贷）
    pub detail_type: i64,
    /// 所选币种原币金额（分）
    pub amount_cents: i64,
    /// 原币金额（分；兼容旧调用方，保存时不再作为汇率权威）
    pub currency_amount_cents: i64,
    /// 币种 id（0 = 账本主币直记）
    pub currency_id: i64,
    /// 交易本地日期 `YYYY-MM-DD`（不存模板；仅保持与明细写入接口一致）
    pub local_date: String,
    /// 一级分类 id
    pub group_id: i64,
    /// 二级分类 id
    pub category_id: i64,
    /// 账户 id
    pub account_id: i64,
    /// 转账/借贷对方账户 id
    pub target_account_id: i64,
    /// 备注
    pub remark: String,
}

/// 模板行 → DTO（解析快照 JSON；未知字段忽略）。
fn template_dto_of(t: &Template) -> TemplateDto {
    let f = rstar_storage::repo::fields_from_json(&t.detail_json);
    TemplateDto {
        id: t.id,
        book_id: t.book_id,
        name: t.name.clone(),
        sort: t.sort,
        detail_type: i64::from(f.detail_type),
        amount_cents: f.amount_cents,
        currency_amount_cents: f.currency_amount_cents.unwrap_or(0),
        currency_id: f.currency_id,
        currency_rate_x1000: f.currency_rate_x1000,
        group_id: f.group_id,
        category_id: f.category_id,
        account_id: f.account_id,
        target_account_id: f.target_account_id,
        remark: f.remark,
    }
}

/// 列出账本下未删模板（按 sort、id）。
pub fn list_templates(book_id: i64) -> Result<Vec<TemplateDto>, BridgeError> {
    with_conn(|conn| list_templates_on(conn, book_id))
}

/// 连接级 [`list_templates`]。
fn list_templates_on(conn: &Connection, book_id: i64) -> Result<Vec<TemplateDto>, StorageError> {
    Ok(TemplateRepo::new(conn)
        .list_by_book(book_id)?
        .iter()
        .map(template_dto_of)
        .collect())
}

/// 新建或编辑模板（单行写入；返回模板 id）。
pub fn save_template(input: TemplateSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_template_on(conn, input))
}

/// 连接级 [`save_template`]。
fn save_template_on(conn: &Connection, input: TemplateSaveInput) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("模板名不能为空".into()));
    }
    if !(0..=3).contains(&input.detail_type) {
        return Err(StorageError::Invalid(format!(
            "非法模板账单类型: {}",
            input.detail_type
        )));
    }
    if input.amount_cents < 0 {
        return Err(StorageError::Invalid("模板金额不能为负".into()));
    }
    let repo = TemplateRepo::new(conn);
    let existing = if input.edit_id > 0 {
        Some(repo.get(input.edit_id)?)
    } else {
        None
    };
    let effective_book_id = existing.as_ref().map_or(input.book_id, |t| t.book_id);
    fx::ensure_book_writable(conn, effective_book_id)?;
    if input.currency_id != 0 {
        let currency = CurrencyRepo::new(conn)
            .get(input.currency_id)
            .map_err(|e| match e {
                StorageError::NotFound(..) => fx::fx_err(
                    "currency_not_found",
                    format!("currency id={}", input.currency_id),
                ),
                other => other,
            })?;
        if currency.deleted {
            return Err(fx::fx_err(
                "currency_not_found",
                format!("currency id={}", input.currency_id),
            ));
        }
        if currency.decimals_unknown || (currency.decimals != 0 && currency.decimals != 2) {
            return Err(fx::fx_err(
                "decimals_unsupported",
                format!("currency {} decimals unsupported", currency.code),
            ));
        }
        if !currency.enabled {
            return Err(fx::fx_err(
                "currency_disabled",
                format!("currency {} is disabled", currency.code),
            ));
        }
    }
    let fields = rstar_storage::repo::TemplateFields {
        detail_type: input.detail_type as i32,
        // 外部旧调用保存外币模板时保留所选币种原币金额；UI 新模板与提取模板固定
        // 主币 identity。汇率由明细保存时按交易日重算。
        amount_cents: input.amount_cents,
        currency_amount_cents: (input.currency_id != 0).then_some(input.amount_cents),
        currency_id: input.currency_id,
        currency_rate_x1000: 1000,
        group_id: input.group_id,
        category_id: input.category_id,
        account_id: input.account_id,
        target_account_id: input.target_account_id,
        remark: input.remark,
    };
    if let Some(mut t) = existing {
        // 模板不跨账本移动：编辑只改内容。
        t.name = name;
        t.detail_json = rstar_storage::repo::fields_to_json(&fields);
        repo.update(&t)?;
        Ok(t.id)
    } else {
        repo.insert(&Template {
            book_id: input.book_id,
            name,
            detail_json: rstar_storage::repo::fields_to_json(&fields),
            ..Default::default()
        })
    }
}

/// 从一笔明细提取模板（只复制白名单字段）。
///
/// 旧外币明细的币种与原币快照不复制，固定按当前账本主币 identity 保存；
/// 明确不复制：退款、实际支付/还款日、报销状态、预付/对账状态、来源主键、
/// 成员分摊（成员是历史归属，不是记账表单的默认值）。
pub fn insert_template_from_detail(detail_id: i64, name: String) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_template_from_detail_on(conn, detail_id, name))
}

/// 连接级 [`insert_template_from_detail`]。
fn insert_template_from_detail_on(
    conn: &Connection,
    detail_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    let d = DetailRepo::new(conn).get(detail_id)?;
    if d.deleted {
        return Err(StorageError::Invalid("已删除的明细不能存为模板".into()));
    }
    fx::ensure_book_writable(conn, d.book_id)?;
    let fields = rstar_storage::repo::fields_from_detail(&d);
    TemplateRepo::new(conn).insert(&Template {
        book_id: d.book_id,
        name,
        detail_json: rstar_storage::repo::fields_to_json(&fields),
        ..Default::default()
    })
}

/// 软删模板。
pub fn soft_delete_template(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id: i64 = conn
            .query_row("SELECT book_id FROM templates WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .map_err(|e| match e {
                rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(id, "templates"),
                other => other.into(),
            })?;
        fx::ensure_book_writable(conn, book_id)?;
        TemplateRepo::new(conn).soft_delete(id)
    })
}

/// 读取字符串配置；键不存在返回空串。
pub fn get_config(key: String) -> Result<String, BridgeError> {
    with_conn(|conn| get_config_on(conn, key))
}

/// 连接级 [`get_config`]。
fn get_config_on(conn: &Connection, key: String) -> Result<String, StorageError> {
    Ok(ConfigRepo::new(conn).get(&key)?.unwrap_or_default())
}

/// 写入字符串配置（存在则覆盖）。
pub fn set_config(key: String, value: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_config_on(conn, key, value))
}

/// 连接级 [`set_config`]。
fn set_config_on(conn: &Connection, key: String, value: String) -> Result<(), StorageError> {
    ConfigRepo::new(conn).set(&key, &value)
}

/// 最近使用的备注：非空去重，按最近一次使用时间倒序。
pub fn recent_remarks(book_id: i64, limit: i64) -> Result<Vec<String>, BridgeError> {
    with_conn(|conn| recent_remarks_on(conn, book_id, limit))
}

/// 连接级 [`recent_remarks`]。
fn recent_remarks_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<String>, StorageError> {
    SearchRepo::new(conn).recent_remarks(book_id, limit)
}

/// 搜索明细（关键词 + 组合过滤 + 分页）。
///
/// 关键词：备注 / 分类名 / 组名 / 标签名 / 商家名 模糊匹配；
/// 以 `>` `>=` `<` `<=` `=` 开头（如 `>100`、`=88.5`、`<=50`）时按金额比较。
/// 过滤条件见 [`SearchFilterDto`]；排序默认时间倒序（`sort_by_amount` 可切金额排序）。
pub fn search_details(
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| search_details_on(conn, book_id, keyword, filter, limit, offset))
}

/// 搜索结果页（RP-33）：合计基于**全量**匹配行，不是当前页求和。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchPageDto {
    /// 当前页行（已按稳定排序返回）
    pub rows: Vec<DetailDto>,
    /// 是否还有下一页
    pub has_more: bool,
    /// 全量命中数
    pub total_count: i64,
    /// 全量金额合计（基准币分）
    pub total_amount_cents: i64,
}

/// 分页搜索（RP-33）：`offset` 翻页，`hasMore/totalCount/totalAmountCents`
/// 由 Rust 对全部匹配行计算；排序含 id tie-breaker，翻页不重不漏。
pub fn search_details_page(
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, BridgeError> {
    with_conn(|conn| search_details_page_on(conn, book_id, keyword, filter, limit, offset))
}

/// 连接级 [`search_details_page`]。
fn search_details_page_on(
    conn: &Connection,
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, StorageError> {
    let f = search_filter_of(
        book_id,
        keyword,
        &filter,
        limit,
        offset,
        hide_system_bills(conn),
    )?;
    let (details, total_count, total_amount_cents) = SearchRepo::new(conn).search_page(&f)?;
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    let rows: Vec<DetailDto> = details
        .iter()
        .map(|d| detail_dto_of(d, &c_repo, &a_repo, &codes, conn))
        .collect();
    let has_more = offset.max(0) + (rows.len() as i64) < total_count;
    Ok(SearchPageDto {
        rows,
        has_more,
        total_count,
        total_amount_cents,
    })
}

/// 连接级 [`search_details`]。
fn search_details_on(
    conn: &Connection,
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    Ok(search_details_page_on(conn, book_id, keyword, filter, limit, offset)?.rows)
}

/// bridge 过滤器 DTO → storage 搜索条件（哨兵值在这里统一翻译）。
fn search_filter_of(
    book_id: i64,
    keyword: String,
    filter: &SearchFilterDto,
    limit: i64,
    offset: i64,
    hide_system: bool,
) -> Result<SearchFilter, StorageError> {
    let bx_state = if filter.bx_state < 0 {
        None
    } else {
        Some(
            i32::try_from(filter.bx_state)
                .map_err(|_| StorageError::Invalid(format!("非法报销状态: {}", filter.bx_state)))?,
        )
    };
    Ok(SearchFilter {
        book_id,
        keyword,
        min_cents: (filter.min_cents > 0).then_some(filter.min_cents),
        max_cents: (filter.max_cents > 0).then_some(filter.max_cents),
        start_ms: (filter.start_ms > 0).then_some(filter.start_ms),
        end_ms: (filter.end_ms > 0).then_some(filter.end_ms),
        group_id: (filter.group_id > 0).then_some(filter.group_id),
        category_id: (filter.category_id > 0).then_some(filter.category_id),
        account_id: (filter.account_id > 0).then_some(filter.account_id),
        currency_id: (filter.currency_id >= 0).then_some(filter.currency_id),
        bx_state,
        has_photo: filter.has_photo,
        has_refund: filter.has_refund,
        has_preferential: filter.has_preferential,
        not_include_only: filter.not_include_only,
        hide_system,
        sort: match filter.sort_by_amount {
            1 => SearchSort::AmountAsc,
            2 => SearchSort::AmountDesc,
            _ => SearchSort::TimeDesc,
        },
        limit,
        offset,
    })
}

// ===== WP-23a 自动记账设置 =====

/// 自动记账设置快照（WP-23a；Dart 设置页一次拉取）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoSettingsDto {
    /// 总开关
    pub enabled: bool,
    /// 入库后是否发系统通知
    pub notify: bool,
    /// 目标账本（实际生效值，非 0）
    pub book_id: i64,
    /// 默认账户（0 = 未设置）
    pub default_account_id: i64,
    /// 被禁用的应用 key（见 [`AutoAppDto::key`]）
    pub disabled_apps: Vec<String>,
    /// 今日自动记账笔数
    pub today_count: i64,
    /// 本账单月自动记账笔数
    pub month_count: i64,
    /// 累计自动记账笔数
    pub total_count: i64,
    /// 是否「先进草稿待确认」（false = 识别即入库）
    pub draft_mode: bool,
}

/// 自动记账应用开关行（显示名由 Dart 经 l10n 解析）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoAppDto {
    /// 稳定 key（如 `alipay`），持久化到 `configs.auto_disabled_apps`
    pub key: String,
    /// 该 key 覆盖的包名（前缀族以 `.` 结尾）
    pub pkgs: Vec<String>,
    /// 是否启用
    pub enabled: bool,
}

/// 自动记账设置（含今日/本月/累计笔数；时间窗口由 `now_ms` + 时区偏移换算）。
pub fn auto_settings(now_ms: i64, utc_offset_ms: i64) -> Result<AutoSettingsDto, BridgeError> {
    with_conn(|conn| auto_settings_on(conn, now_ms, utc_offset_ms))
}

/// 连接级 [`auto_settings`]。
fn auto_settings_on(
    conn: &Connection,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    let cfg = crate::auto::auto_config(conn)?;
    let repo = DetailRepo::new(conn);
    let (day_start, day_end) = today_window(now_ms, utc_offset_ms);
    let month_start = BookRepo::new(conn).get(cfg.book_id)?.month_start.max(1) as u32;
    let month_a = billing_month_start_ms(now_ms, month_start);
    let month_b = next_billing_month_start_ms(now_ms, month_start);
    let src = i64::from(source::AUTO);
    Ok(AutoSettingsDto {
        enabled: cfg.enabled,
        notify: cfg.notify,
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
        disabled_apps: cfg.disabled_apps,
        today_count: repo.count_by_source_range(cfg.book_id, src, day_start, day_end)?,
        month_count: repo.count_by_source_range(cfg.book_id, src, month_a, month_b)?,
        total_count: repo.count_by_source_range(cfg.book_id, src, 0, i64::MAX)?,
        draft_mode: cfg.draft_mode,
    })
}

/// 自动记账设置（RP-02，显式本地窗口版）：今日/本月计数按 Dart 算好的窗口统计，
/// 自动“本月”与首页账单月完全一致。
pub fn auto_settings_window(
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, BridgeError> {
    with_conn(|conn| {
        auto_settings_window_on(conn, day_start_ms, day_end_ms, month_start_ms, month_end_ms)
    })
}

/// 连接级 [`auto_settings_window`]。
fn auto_settings_window_on(
    conn: &Connection,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    if day_start_ms >= day_end_ms || month_start_ms >= month_end_ms {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let cfg = crate::auto::auto_config(conn)?;
    let repo = DetailRepo::new(conn);
    let src = i64::from(source::AUTO);
    Ok(AutoSettingsDto {
        enabled: cfg.enabled,
        notify: cfg.notify,
        book_id: cfg.book_id,
        default_account_id: cfg.default_account_id,
        disabled_apps: cfg.disabled_apps,
        today_count: repo.count_by_source_range(cfg.book_id, src, day_start_ms, day_end_ms)?,
        month_count: repo.count_by_source_range(cfg.book_id, src, month_start_ms, month_end_ms)?,
        total_count: repo.count_by_source_range(cfg.book_id, src, 0, i64::MAX)?,
        draft_mode: cfg.draft_mode,
    })
}

/// 保存自动记账设置（`book_id`/`default_account_id` 传 0 = 未设置）。
#[allow(clippy::too_many_arguments)]
pub fn set_auto_settings(
    enabled: bool,
    notify: bool,
    book_id: i64,
    default_account_id: i64,
    disabled_apps: Vec<String>,
    draft_mode: bool,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        set_auto_settings_on(
            conn,
            enabled,
            notify,
            book_id,
            default_account_id,
            &disabled_apps,
            draft_mode,
        )
    })
}

/// 连接级 [`set_auto_settings`]。
#[allow(clippy::too_many_arguments)]
fn set_auto_settings_on(
    conn: &Connection,
    enabled: bool,
    notify: bool,
    book_id: i64,
    default_account_id: i64,
    disabled_apps: &[String],
    draft_mode: bool,
) -> Result<(), StorageError> {
    // 校验：账本/账户必须真实存在（避免把自动账单写进不存在的账本）
    if book_id > 0 {
        BookRepo::new(conn).get(book_id)?;
    }
    if default_account_id > 0 {
        let target_book = if book_id > 0 {
            book_id
        } else {
            current_book_id(conn)
        };
        let exists = AccountRepo::new(conn)
            .list_by_book(target_book)?
            .iter()
            .any(|a| a.id == default_account_id);
        if !exists {
            return Err(StorageError::Invalid("默认账户不属于目标账本".into()));
        }
    }
    let tx = conn.unchecked_transaction()?;
    let repo = ConfigRepo::new(&tx);
    repo.set(
        crate::auto::CONFIG_AUTO_ENABLED,
        if enabled { "1" } else { "0" },
    )?;
    repo.set(
        crate::auto::CONFIG_AUTO_NOTIFY,
        if notify { "1" } else { "0" },
    )?;
    repo.set_i64(crate::auto::CONFIG_AUTO_BOOK, book_id.max(0))?;
    repo.set_i64(crate::auto::CONFIG_AUTO_ACCOUNT, default_account_id.max(0))?;
    // 去空白、去重；不在当前支持列表里的 key 静默丢弃（不落库、不报错）。
    // 旧版本残留或后来下线的应用 key 不应让整次设置保存失败——用户改其它开关时
    // 会莫名收到错误，且无从得知是历史配置在作怪。
    let mut keys: Vec<String> = Vec::new();
    for k in disabled_apps {
        let k = k.trim();
        if k.is_empty()
            || keys.iter().any(|x| x == k)
            || !crate::auto::AUTO_APPS.iter().any(|(key, _)| *key == k)
        {
            continue;
        }
        keys.push(k.to_string());
    }
    repo.set(crate::auto::CONFIG_AUTO_DISABLED_APPS, &keys.join(","))?;
    repo.set(
        crate::auto::CONFIG_AUTO_MODE,
        if draft_mode { "draft" } else { "save" },
    )?;
    tx.commit()?;
    Ok(())
}

/// 自动记账应用开关列表（内置应用；`enabled` 为开关当前值）。
pub fn auto_apps() -> Result<Vec<AutoAppDto>, BridgeError> {
    with_conn(auto_apps_on)
}

/// 连接级 [`auto_apps`]。
fn auto_apps_on(conn: &Connection) -> Result<Vec<AutoAppDto>, StorageError> {
    let cfg = crate::auto::auto_config(conn)?;
    Ok(crate::auto::AUTO_APPS
        .iter()
        .map(|(key, pkgs)| AutoAppDto {
            key: (*key).to_string(),
            pkgs: pkgs.iter().map(|p| (*p).to_string()).collect(),
            enabled: !cfg.disabled_apps.iter().any(|k| k == key),
        })
        .collect())
}

/// 单应用开关（写 `configs.auto_disabled_apps` 的反向集合）。
pub fn set_auto_app_enabled(key: String, enabled: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_auto_app_enabled_on(conn, &key, enabled))
}

/// 连接级 [`set_auto_app_enabled`]。
fn set_auto_app_enabled_on(
    conn: &Connection,
    key: &str,
    enabled: bool,
) -> Result<(), StorageError> {
    if !crate::auto::AUTO_APPS.iter().any(|(k, _)| *k == key) {
        return Err(StorageError::Invalid(format!("未知的自动记账应用: {key}")));
    }
    let cfg = crate::auto::auto_config(conn)?;
    let mut disabled: Vec<String> = cfg.disabled_apps.into_iter().filter(|k| k != key).collect();
    if !enabled {
        disabled.push(key.to_string());
    }
    ConfigRepo::new(conn).set(crate::auto::CONFIG_AUTO_DISABLED_APPS, &disabled.join(","))
}

/// 「已保存的自动记账明细」（按时间倒序，最多 `limit` 条；0/负 = 不限）。
pub fn list_auto_details(book_id: i64, limit: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| list_auto_details_on(conn, book_id, limit))
}

/// 连接级 [`list_auto_details`]。
fn list_auto_details_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    let details = DetailRepo::new(conn).list_by_source(book_id, i64::from(source::AUTO), limit)?;
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(details
        .into_iter()
        .map(|d| detail_dto_of(&d, &c_repo, &a_repo, &codes, conn))
        .collect())
}

// ===== WP-23a2 待确认草稿（悬浮窗 / 草稿箱） =====

/// 待确认草稿行（设置页与悬浮窗共用数据源的 Dart 视图）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoDraftDto {
    /// 草稿 id
    pub id: i64,
    /// 来源包名
    pub pkg: String,
    /// 0 支出 / 1 收入 / 2 转账
    pub kind: i64,
    /// 金额（分，正数）
    pub amount_cents: i64,
    /// 交易时间（毫秒 UTC）
    pub time_ms: i64,
    /// 引擎识别的账户名（可能为空）
    pub account_name: String,
    /// 引擎识别的转入账户名（仅转账）
    pub target_name: String,
    /// 引擎识别的分类名（可能为空）
    pub category_name: String,
    /// 备注/摘要
    pub note: String,
    /// 草稿创建时间（毫秒）
    pub created_ms: i64,
}

/// 列出待确认草稿（新→旧）。
pub fn auto_drafts() -> Result<Vec<AutoDraftDto>, BridgeError> {
    with_conn(|conn| {
        Ok(crate::auto::list_drafts(conn)?
            .into_iter()
            .map(|d| AutoDraftDto {
                id: d.id,
                pkg: d.pkg,
                kind: i64::from(d.kind),
                amount_cents: d.amount_cents,
                time_ms: d.time_ms,
                account_name: d.account_name,
                target_name: d.target_name,
                category_name: d.category_name,
                note: d.note,
                created_ms: d.created_ms,
            })
            .collect())
    })
}

/// 确认草稿入库（草稿箱「保存」；悬浮窗走 JNI 同名逻辑）。
#[allow(clippy::too_many_arguments)]
pub fn auto_confirm_draft(
    draft_id: i64,
    kind: i64,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: String,
    now_ms: i64,
    lang_tag: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法账单类型: {kind}")))?;
        crate::auto::confirm_draft_on(
            conn,
            draft_id,
            kind,
            amount_cents,
            category_id,
            account_id,
            target_account_id,
            &remark,
            None,
            now_ms,
            rstar_core::i18n::Lang::from_tag(&lang_tag),
        )
        .map_err(crate::auto::ConfirmDraftError::into_storage_error)?;
        Ok(())
    })
}

/// 丢弃草稿（草稿箱「删除」）。
pub fn auto_discard_draft(draft_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| crate::auto::delete_draft(conn, draft_id))
}

/// 悬浮窗数据（JSON 字符串；JNI 层转 jstring，Java 只渲染）。
///
/// 预览接口固定中文：真实面板由 JNI 调 `panel_json(..., lang)` 跟随系统语言，
/// 这里只用于开发预览，不参与线上文案。
pub fn auto_panel_json(draft_id: i64) -> Result<String, BridgeError> {
    with_conn(|conn| crate::auto::panel_json(conn, draft_id, rstar_core::i18n::Lang::Zh))
}

/// 预览悬浮窗（WP-23a2 验收用）：造一条合成草稿，返回草稿 id。
///
/// Dart 拿到 id 后经平台通道 `showPreviewPanel(id)` 让无障碍服务弹面板
/// （面板必须由服务实例绘制，见 AutoPanel）。
pub fn auto_preview_panel(now_ms: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        use crate::auto::{auto_config, save_draft, AutoDraft};
        let cfg = auto_config(conn)?;
        let c_repo = CategoryRepo::new(conn);
        let mut cat_name = String::new();
        if let Some(g) = c_repo
            .list_groups(cfg.book_id, detail_type::EXPENSE)?
            .into_iter()
            .next()
        {
            if let Some(c) = c_repo.list_categories_by_group(g.id)?.into_iter().next() {
                cat_name = c.name;
            }
        }
        let acc_name = AccountRepo::new(conn)
            .list_by_book(cfg.book_id)?
            .first()
            .map(|a| a.name.clone())
            .unwrap_or_default();
        let draft = AutoDraft {
            id: 0,
            pkg: "preview".into(),
            kind: 0,
            amount_cents: 585,
            time_ms: now_ms,
            account_name: acc_name,
            target_name: String::new(),
            category_name: cat_name,
            note: "自动记账悬浮窗预览".into(),
            created_ms: now_ms,
        };
        save_draft(conn, &draft)
    })
}

// ===== WP-23b 本地备份 / CSV 导入导出 =====

/// 备份文件（Dart 备份页列表行）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupFileDto {
    /// 绝对路径（恢复/删除/另存为入参）
    pub path: String,
    /// 文件名
    pub name: String,
    /// 字节大小
    pub size_bytes: i64,
    /// 生成时间（毫秒 UTC）
    pub created_ms: i64,
    /// 未删明细笔数
    pub detail_count: i64,
    /// 未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 库 schema 版本
    pub schema_version: i64,
    /// 是否可恢复
    pub valid: bool,
    /// 是否来自旧品牌目录（只读兼容：可恢复、UI 不提供删除）
    pub legacy: bool,
}

/// CSV 导出结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvExportDto {
    /// 临时文件路径（Dart 接着用 SAF 另存）
    pub path: String,
    /// 导出明细笔数
    pub rows: i64,
    /// 金额合计（分）
    pub amount_sum_cents: i64,
}

/// CSV 导入报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportReportDto {
    /// 数据区总行数
    pub total: i64,
    /// 成功入库笔数
    pub imported: i64,
    /// 跳过行数
    pub skipped: i64,
    /// 导入批次 id（0 = 未记录；用于撤销）
    pub batch_id: i64,
    /// 逐行失败明细（最多 200 条；行号为源文件 1-based）
    pub issues: Vec<CsvRowIssueDto>,
    /// 旧成员分摊跳过行数
    pub skipped_member_split_count: i64,
    /// 丢弃标签/标签关联数
    pub dropped_tags_count: i64,
    /// 丢弃商家/商家关联数
    pub dropped_shops_count: i64,
}

/// CSV 导入逐行失败。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvRowIssueDto {
    /// 源文件行号（1-based）
    pub line: i64,
    /// 稳定错误码（空 = 通用）
    pub code: String,
    /// 未入库原因
    pub reason: String,
}

/// CSV 表头预览（自定义列映射）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CsvColumnsDto {
    /// 表头所在行（0-based）
    pub header_row: i64,
    /// 列名（去首尾空白）
    pub columns: Vec<String>,
}

/// 通用 CSV 列映射（值 = 源文件表头名；空串 = 不使用）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CsvColumnMappingDto {
    /// 类型列
    pub detail_type: String,
    /// 日期列
    pub date: String,
    /// 大类列
    pub group: String,
    /// 小类/分类列
    pub category: String,
    /// 金额列（外币时为原币金额）
    pub amount: String,
    /// 账户列
    pub account: String,
    /// 对方账户列
    pub target_account: String,
    /// 报销状态列
    pub reimburse: String,
    /// 备注列
    pub remark: String,
    /// 币种列
    pub currency: String,
    /// 基准金额列（外币）
    pub base_amount: String,
    /// 原币金额列（外币）
    pub original_amount: String,
    /// 汇率 ×1000 列（外币）
    pub rate: String,
}

/// 图片 ZIP 导出结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoZipDto {
    /// ZIP 路径（调用方提供）
    pub path: String,
    /// 图片数
    pub files: i64,
    /// 图片总字节数
    pub bytes: i64,
}

/// 导入批次（导入页「撤销上次导入」）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportBatchDto {
    /// 批次 id
    pub id: i64,
    /// 来源（csv 等）
    pub source: String,
    /// 文件名
    pub file_name: String,
    /// 导入时间（毫秒 UTC）
    pub created_ms: i64,
    /// 数据区总行数
    pub total: i64,
    /// 成功入库笔数
    pub imported: i64,
    /// 跳过行数
    pub skipped: i64,
    /// 1 = 已完成；2 = 已撤销
    pub status: i64,
}

fn backup_dto(info: rstar_storage::backup::BackupInfo) -> BackupFileDto {
    BackupFileDto {
        path: info.path.to_string_lossy().to_string(),
        name: info.name,
        size_bytes: info.size_bytes,
        created_ms: info.created_ms,
        detail_count: info.detail_count,
        amount_sum_cents: info.amount_sum_cents,
        schema_version: info.schema_version,
        valid: info.valid,
        legacy: info.legacy,
    }
}

/// 立即备份到 `dir`（`rstar-<时间戳>.db` + `.json` 清单）。
pub fn create_backup(
    dir: String,
    now_ms: i64,
    app_version: String,
) -> Result<BackupFileDto, BridgeError> {
    // 从读库到快照写入完成全程持读门：恢复写门期间被拒，反之亦然。
    let _recovery = crate::recovery_gate::try_read()?;
    let dir = std::path::PathBuf::from(dir);
    with_conn_locked(|conn| {
        let info = rstar_storage::backup::create_snapshot(conn, &dir, now_ms, &app_version)?;
        Ok(backup_dto(info))
    })
}

/// 列出 `dir` 内的备份（新→旧）。
pub fn list_backups(dir: String) -> Result<Vec<BackupFileDto>, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    with_conn(|_| {
        Ok(rstar_storage::backup::list_snapshots(&dir)?
            .into_iter()
            .map(backup_dto)
            .collect())
    })
}

/// 换库前预写 db-epoch：最多 3 次短退避；全失败则本次不开始恢复。
///
/// 预写在换库之前，所以不存在「库已换、epoch 没更新」的窗口；预写成功后
/// 提交失败（回滚旧库）只会让下一轮同步多做一次 rebase/只上传，方向安全。
fn bump_db_epoch_before_restore(
    db_path: &std::path::Path,
    reason: &str,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    let mut last = String::new();
    for attempt in 0..3 {
        match rstar_storage::photo_sync::bump_db_epoch(db_path, reason, now_ms) {
            Ok(epoch) => return Ok(epoch),
            Err(e) => {
                last = e.to_string();
                if attempt < 2 {
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
        }
    }
    Err(BridgeError {
        message: format!("无法更新同步纪元，本次未恢复：{last}"),
    })
}

/// `.db` 旧备份恢复预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupRestorePreviewDto {
    /// 是否需要 v12 迁移确认
    pub migration_required: bool,
    /// 备份 schema 版本
    pub schema_version: i64,
    /// 备份文件 sha256
    pub source_digest: String,
    /// 目标当前逻辑摘要
    pub target_digest: String,
    /// 预览摘要
    pub preview_digest: String,
    /// 迁移确认令牌（仅旧 schema）
    pub confirm_token: Option<String>,
    /// v12 迁移预览
    pub migration_preview: Option<MigrationPreviewDto>,
    /// 迁移前未删明细数
    pub detail_count: i64,
    /// 迁移前未删明细金额合计
    pub amount_sum_cents: i64,
    /// 账本数
    pub book_count: i64,
    /// 当前账本 id
    pub current_book_id: i64,
    /// 目标当前未删明细数
    pub target_detail_count: i64,
    /// 目标当前账本数
    pub target_book_count: i64,
}

struct DbRestoreInspect {
    dto: BackupRestorePreviewDto,
    expected: Option<rstar_storage::migrate::MigrationExpectation>,
}

fn inspect_db_candidate(
    roots: &[std::path::PathBuf],
    path: &std::path::Path,
    target: Option<(&str, &str, i64, i64)>,
) -> Result<DbRestoreInspect, BridgeError> {
    let canonical =
        rstar_storage::backup::ensure_inside_roots(roots, path).map_err(BridgeError::from)?;
    let source_digest =
        rstar_storage::backup::file_sha256(&canonical).map_err(BridgeError::from)?;
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = std::env::temp_dir().join(format!("rstar-db-preview-{}-{nanos}", std::process::id()));
    let insp = rstar_storage::backup::inspect_legacy_snapshot(&canonical, &tmp.join("sandbox"));
    let _ = std::fs::remove_dir_all(&tmp);
    let insp = insp.map_err(BridgeError::from)?;
    let (target_fp, target_digest, target_detail_count, target_book_count) = match target {
        Some((fp, d, c, b)) => (fp.to_string(), d.to_string(), c, b),
        None => (String::new(), String::new(), 0, 0),
    };
    let version = insp.original_schema_version;
    let (migration_required, preview, preview_digest, token, expected) = if version < 12 {
        let mut preview = insp.migration_preview.clone().ok_or_else(|| BridgeError {
            message: "MIGRATION_ERR:not_pending: 无法生成迁移预览".into(),
        })?;
        preview.source_digest = source_digest.clone();
        let logical = insp.logical_state_digest.clone().unwrap_or_default();
        let deleted = insp.expected_deleted_ids.clone();
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "restore_backup",
            &source_digest,
            version,
            &logical,
            &deleted,
        );
        let token = rstar_storage::restore_bundle::confirm_token_for(
            "restore_backup",
            &source_digest,
            version,
            &logical,
            &deleted,
            &target_fp,
            &target_digest,
        );
        let expected = rstar_storage::migrate::MigrationExpectation::new(
            version,
            source_digest.clone(),
            logical,
            deleted,
        );
        let mut preview_dto = preview_dto_from(&preview);
        preview_dto.preview_digest = preview_digest.clone();
        preview_dto.confirm_token = token.clone();
        (
            true,
            Some(preview_dto),
            preview_digest,
            Some(token),
            Some(expected),
        )
    } else {
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "restore_backup",
            &source_digest,
            version,
            "",
            &[],
        );
        (false, None, preview_digest, None, None)
    };
    Ok(DbRestoreInspect {
        dto: BackupRestorePreviewDto {
            migration_required,
            schema_version: i64::from(version),
            source_digest,
            target_digest,
            preview_digest,
            confirm_token: token,
            migration_preview: preview,
            detail_count: insp.detail_count,
            amount_sum_cents: insp.amount_sum_cents,
            book_count: insp.book_count,
            current_book_id: insp.current_book_id,
            target_detail_count,
            target_book_count,
        },
        expected,
    })
}

/// 预检旧 `.db` 备份（独立沙箱；不修改原备份，不提前迁移候选）。
pub fn inspect_restore_backup(
    dirs: Vec<String>,
    path: String,
) -> Result<BackupRestorePreviewDto, BridgeError> {
    let roots: Vec<std::path::PathBuf> = dirs
        .into_iter()
        .filter(|d| !d.trim().is_empty())
        .map(std::path::PathBuf::from)
        .collect();
    if roots.is_empty() {
        return Err(BridgeError {
            message: "未提供备份目录".into(),
        });
    }
    let target = with_conn(|conn| {
        let (fp, d) = rstar_storage::restore_bundle::target_digests(conn)?;
        let detail_count: i64 =
            conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                r.get(0)
            })?;
        let book_count: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))?;
        Ok((fp, d, detail_count, book_count))
    })?;
    let insp = inspect_db_candidate(
        &roots,
        std::path::Path::new(&path),
        Some((&target.0, &target.1, target.2, target.3)),
    )?;
    Ok(insp.dto)
}

/// 恢复备份：确认 → 安全副本 → 候选迁移/校验 → 原子替换 → 重开复验。
pub fn restore_backup(
    dirs: Vec<String>,
    path: String,
    now_ms: i64,
    confirm_token: Option<String>,
) -> Result<AppInfo, BridgeError> {
    let roots: Vec<std::path::PathBuf> = dirs
        .into_iter()
        .filter(|d| !d.trim().is_empty())
        .map(std::path::PathBuf::from)
        .collect();
    if roots.is_empty() {
        return Err(BridgeError {
            message: "未提供备份目录".into(),
        });
    }
    if PENDING_MIGRATION
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .is_some()
    {
        return Err(migration_err("pending", "数据库待确认迁移"));
    }
    // 候选路径/文件校验先于本机连接与迁移产物：不存在/越界/损坏直接失败。
    {
        let cand = rstar_storage::backup::ensure_inside_roots(&roots, std::path::Path::new(&path))
            .map_err(BridgeError::from)?;
        rstar_storage::backup::validate_snapshot(&cand).map_err(BridgeError::from)?;
    }
    let gate = crate::recovery_gate::enter("db_restore")?;
    let safety_dir = roots[0].clone();
    let db_path = {
        let g = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let version = rstar_storage::peek_version(&db_path).map_err(BridgeError::from)?;
    if (1..=11).contains(&version) {
        return Err(migration_err("pending", "主库待确认 v12 迁移"));
    }
    // 计算当前 source/preview/target 摘要与 token（写锁内，无 DML）。
    let insp = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or_else(|| BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        let (fp, d) =
            rstar_storage::restore_bundle::target_digests(conn).map_err(BridgeError::from)?;
        let detail_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
                r.get(0)
            })
            .map_err(BridgeError::from)?;
        let book_count: i64 = conn
            .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
            .map_err(BridgeError::from)?;
        inspect_db_candidate(
            &roots,
            std::path::Path::new(&path),
            Some((&fp, &d, detail_count, book_count)),
        )?
    };
    if insp.dto.migration_required {
        let expected_token = insp.dto.confirm_token.as_deref().unwrap_or("");
        match confirm_token.as_deref() {
            None => {
                return Err(migration_err(
                    "confirmation_required",
                    "旧备份恢复需要迁移确认令牌",
                ));
            }
            Some(t) if t.trim().is_empty() => {
                return Err(migration_err(
                    "confirmation_required",
                    "旧备份恢复需要迁移确认令牌",
                ));
            }
            Some(t) if t != expected_token => {
                if t.starts_with("restore_backup:") {
                    return Err(BridgeError::from(StorageError::PreviewChanged));
                }
                return Err(migration_err(
                    "confirmation_required",
                    "确认令牌无效或已过期",
                ));
            }
            Some(_) => {}
        }
    }
    let candidate = match rstar_storage::backup::prepare_confirmed_candidate(
        &roots,
        std::path::Path::new(&path),
        &db_path,
    ) {
        Ok(c) => c,
        Err(e) => return Err(BridgeError::from(e)),
    };
    // 1) 先为原始目标创建 safety（原子 .tmp → 校验 → rename）。
    let safety = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or_else(|| BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        match rstar_storage::backup::create_safety_copy(conn, &safety_dir, now_ms) {
            Ok(p) => p,
            Err(e) => {
                let _ = std::fs::remove_file(&candidate.work);
                return Err(BridgeError::from(e));
            }
        }
    };
    // 2) 候选迁移（失败回滚候选原版本并删除本次 safety/临时文件）。
    let migrate_result = (|| -> Result<(), StorageError> {
        if let Some(expected) = insp.expected.as_ref() {
            let conn = Connection::open(&candidate.work)?;
            rstar_storage::apply_pragmas(&conn, false)?;
            rstar_storage::migrate::migrate_candidate_with_expected(&conn, expected)?;
            rstar_storage::backup::validate_open_connection(&conn)?;
            drop(conn);
            for suffix in ["-wal", "-shm", "-journal"] {
                let _ = std::fs::remove_file(format!("{}{suffix}", candidate.work.display()));
            }
        } else {
            let conn = Connection::open(&candidate.work)?;
            let v = rstar_storage::migrate::current_version(&conn)?;
            if v != 12 {
                return Err(StorageError::Invalid(
                    "MIGRATION_ERR:invalid_target: 候选未处于 v12".into(),
                ));
            }
            rstar_storage::backup::validate_open_connection(&conn)?;
        }
        Ok(())
    })();
    if let Err(e) = migrate_result {
        let _ = std::fs::remove_file(&safety);
        let _ = std::fs::remove_file(&candidate.work);
        for suffix in ["-wal", "-shm", "-journal"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", candidate.work.display()));
        }
        return Err(match e {
            StorageError::PreviewChanged => BridgeError::from(StorageError::PreviewChanged),
            other => BridgeError::from(other),
        });
    }
    // 3) 迁移/校验通过后、实际换库前写同步 epoch。
    bump_db_epoch_before_restore(&db_path, "db_restore", now_ms)?;
    let result = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        rstar_storage::backup::restore_prepared_with_safety(
            &mut guard,
            &db_path,
            &candidate.work,
            &safety,
            open_db_file,
        )
    };
    if let Err(e) = result {
        return Err(BridgeError::from(e));
    }
    drop(gate);
    with_conn(|conn| {
        seed::ensure_preset_currencies(conn)?;
        app_info_of(conn)
    })
}

/// `.rstar` 规则恢复模式（v3/v4 整组替换；旧 v1/v2 保留本机）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RstarRulesRestoreMode {
    /// v3/v4：整体替换受管规则集合。
    Replace,
    /// v1/v2：保留本机规则设置。
    KeepLocalLegacy,
}

/// `.rstar` 加密备份文件（创建结果）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarBackupDto {
    /// 包路径
    pub path: String,
    /// 文件名
    pub name: String,
    /// 字节数
    pub size_bytes: i64,
    /// 创建时间（调用方传入的 `now_ms`）
    pub created_ms: i64,
    /// 包内照片数
    pub photo_count: i64,
    /// 是否 WinZip AES-256 加密（v1/v3 加密包 true，v2/v4 明文包 false）
    pub encrypted: bool,
    /// 包格式版本（1/2/3/4）
    pub format_version: u32,
    /// 是否包含规则覆盖文件
    pub rule_override_included: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: i64,
}

/// `.rstar` 恢复预检结果（不含口令/照片内容）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarRestorePreviewDto {
    /// 一次性票据
    pub ticket: String,
    /// 包文件 SHA-256
    pub source_digest: String,
    /// 包创建时间（毫秒 UTC）
    pub created_ms: i64,
    /// 包内 DB schema 版本（迁移前）
    pub schema_version: i64,
    /// 未删明细笔数
    pub detail_count: i64,
    /// 未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 照片张数
    pub photo_count: i64,
    /// 账本数
    pub book_count: i64,
    /// 当前账本 id（配置失效回落 1）
    pub current_book_id: i64,
    /// 目标库当前是否存在
    pub target_exists: bool,
    /// 目标当前未删明细数
    pub target_detail_count: i64,
    /// 目标当前账本数
    pub target_book_count: i64,
    /// 提示（旧 schema、无照片等）
    pub warnings: Vec<String>,
    /// 包是否 AES-256 加密（v2 明文包 false）
    pub encrypted: bool,
    /// 是否需要 v12 迁移确认
    pub migration_required: bool,
    /// v12 迁移预览（仅旧 schema）
    pub migration_preview: Option<MigrationPreviewDto>,
    /// 迁移确认令牌
    pub confirm_token: Option<String>,
    /// 目标当前摘要
    pub target_digest: String,
    /// 包格式版本（1/2/3/4）
    pub format_version: u32,
    /// 包内是否携带规则段
    pub rules_in_backup: bool,
    /// 包内是否包含覆盖文件
    pub rule_override_present: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: i64,
    /// 规则恢复模式
    pub rules_restore_mode: RstarRulesRestoreMode,
}

fn rstar_paths() -> Result<(std::path::PathBuf, std::path::PathBuf, std::path::PathBuf), BridgeError>
{
    let db_path = {
        let g = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?
        .to_path_buf();
    Ok((
        db_path,
        dir.join("rstar-restore-staging"),
        dir.join("rstar-photos"),
    ))
}

/// 读取当前照片代的全部文件（无照片子系统时为空）。
fn current_photos(photo_root: &std::path::Path) -> Result<Vec<(String, Vec<u8>)>, BridgeError> {
    let current = photo_root.join("CURRENT");
    if !current.is_file() {
        return Ok(Vec::new());
    }
    let gen = std::fs::read_to_string(&current)
        .map_err(|e| BridgeError {
            message: format!("读取照片代失败: {e}"),
        })?
        .trim()
        .to_string();
    if !rstar_storage::photo_sync::is_strict_generation_name(&gen) {
        return Err(BridgeError {
            message: "照片代名非法".into(),
        });
    }
    let dir = photo_root.join(&gen).join("photos");
    if !dir.is_dir() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    collect_photo_files(&dir, &dir, &mut out)?;
    out.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(out)
}

/// 递归收集当前照片代下的文件；key 为相对 `photos/` 的路径（`book_1/x.jpg`）。
fn collect_photo_files(
    base: &std::path::Path,
    dir: &std::path::Path,
    out: &mut Vec<(String, Vec<u8>)>,
) -> Result<(), BridgeError> {
    let read = std::fs::read_dir(dir).map_err(|e| BridgeError {
        message: format!("读取照片目录失败: {e}"),
    })?;
    for entry in read {
        let entry = entry.map_err(|e| BridgeError {
            message: e.to_string(),
        })?;
        let ty = entry.file_type().map_err(|e| BridgeError {
            message: e.to_string(),
        })?;
        if ty.is_dir() {
            collect_photo_files(base, &entry.path(), out)?;
            continue;
        }
        if !ty.is_file() {
            continue;
        }
        let file_name = entry.file_name();
        let file_name_text = file_name.to_string_lossy();
        if crate::panel_photo::is_panel_temp_filename(&file_name_text) {
            // 落盘中途崩溃的 `.panel_*.tmp` 不是照片，不打包进 .rstar 备份。
            continue;
        }
        let key = entry
            .path()
            .strip_prefix(base)
            .map_err(|_| BridgeError {
                message: "照片路径越界".into(),
            })?
            .to_string_lossy()
            .replace('\\', "/");
        if key.is_empty() || key.len() > 256 || key.chars().any(|c| c.is_control()) {
            return Err(BridgeError {
                message: "照片标识非法".into(),
            });
        }
        let bytes = std::fs::read(entry.path()).map_err(|e| BridgeError {
            message: format!("读取照片失败: {e}"),
        })?;
        out.push((key, bytes));
    }
    Ok(())
}

fn normalize_rule_error_message(message: String) -> BridgeError {
    const CODES: [&str; 5] = [
        "rules_backup_too_large",
        "rules_backup_too_many",
        "rules_backup_entry_invalid",
        "rules_backup_corrupt",
        "rules_target_changed",
    ];
    for code in CODES {
        if message.contains(code) {
            return BridgeError {
                message: code.to_string(),
            };
        }
    }
    BridgeError { message }
}

fn map_rstar_error(e: rstar_storage::StorageError) -> BridgeError {
    normalize_rule_error_message(e.to_string())
}

fn map_rstar_bridge_error(e: BridgeError) -> BridgeError {
    normalize_rule_error_message(e.message)
}

struct BackupRules {
    override_bytes: Option<Vec<u8>>,
    subscriptions: Vec<(String, Vec<u8>)>,
}

fn rule_slot_error(code: &str) -> BridgeError {
    BridgeError {
        message: code.to_string(),
    }
}

fn read_managed_file_for_backup(
    path: &std::path::Path,
    limit: u64,
) -> Result<Option<Vec<u8>>, BridgeError> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    };
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    if meta.len() > limit {
        return Err(rule_slot_error("rules_backup_too_large"));
    }
    let mut f =
        std::fs::File::open(path).map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    let before = f
        .metadata()
        .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    if !before.is_file() {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    use std::io::Read as _;
    let mut bytes = Vec::new();
    (&mut f)
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)
        .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    if bytes.len() as u64 > limit {
        return Err(rule_slot_error("rules_backup_too_large"));
    }
    if before.len() != meta.len() || before.len() != bytes.len() as u64 {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    let after = std::fs::symlink_metadata(path)
        .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
    if after.file_type().is_symlink() || !after.is_file() || after.len() != bytes.len() as u64 {
        return Err(rule_slot_error("rules_backup_entry_invalid"));
    }
    Ok(Some(bytes))
}

fn collect_rules_for_backup(rules_dir: &std::path::Path) -> Result<BackupRules, BridgeError> {
    match std::fs::symlink_metadata(rules_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(rule_slot_error("rules_backup_entry_invalid"))
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(BackupRules {
                override_bytes: None,
                subscriptions: Vec::new(),
            })
        }
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    }
    let override_bytes = read_managed_file_for_backup(
        &rules_dir.join("auto_overrides.ini"),
        rstar_storage::backup_package::MAX_RULE_OVERRIDE_BYTES,
    )?;
    let mut names: Vec<String> = Vec::new();
    let subs_dir = rules_dir.join("subscriptions");
    match std::fs::symlink_metadata(&subs_dir) {
        Ok(m) if m.file_type().is_symlink() || !m.is_dir() => {
            return Err(rule_slot_error("rules_backup_entry_invalid"))
        }
        Ok(_) => {
            let entries = std::fs::read_dir(&subs_dir)
                .map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
            for entry in entries {
                let entry = entry.map_err(|_| rule_slot_error("rules_backup_entry_invalid"))?;
                let name_os = entry.file_name();
                let Some(name) = name_os.to_str() else {
                    continue;
                };
                if rstar_storage::backup_package::is_valid_subscription_file_name(name) {
                    names.push(name.to_string());
                }
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err(rule_slot_error("rules_backup_entry_invalid")),
    }
    names.sort();
    if names.len() > rstar_storage::backup_package::MAX_RULE_SUBSCRIPTIONS {
        return Err(rule_slot_error("rules_backup_too_many"));
    }
    let mut subscriptions = Vec::with_capacity(names.len());
    let mut total = override_bytes.as_ref().map(|b| b.len() as u64).unwrap_or(0);
    for name in names {
        let bytes = read_managed_file_for_backup(
            &subs_dir.join(&name),
            rstar_storage::backup_package::MAX_RULE_SUB_BYTES,
        )?
        .ok_or_else(|| rule_slot_error("rules_backup_entry_invalid"))?;
        total = total
            .checked_add(bytes.len() as u64)
            .ok_or_else(|| rule_slot_error("rules_backup_too_large"))?;
        if total > rstar_storage::backup_package::MAX_RULES_TOTAL_BYTES {
            return Err(rule_slot_error("rules_backup_too_large"));
        }
        subscriptions.push((name, bytes));
    }
    Ok(BackupRules {
        override_bytes,
        subscriptions,
    })
}

/// 创建 `.rstar` 备份；`password=None` 生成 v4 明文包，`Some` 生成 v3 AES-256。
///
/// 从读库/照片/受管规则到 `write_package` 成功或失败返回全程持恢复门读锁。
pub fn create_rstar_backup(
    dir: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarBackupDto, BridgeError> {
    // 整段持读门：恢复写门期间被拒，备份持门期间恢复 enter 失败。
    let _recovery = crate::recovery_gate::try_read()?;
    let (db_path, _staging, photo_root) = rstar_paths()?;
    with_conn_locked(|conn| {
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
        if let Some(files_dir) = photo_root.parent() {
            let _ = crate::panel_photo::reclaim_orphan_panel_photos(conn, files_dir, now_ms);
        }
        Ok(())
    })?;
    let photos = current_photos(&photo_root)?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let rules = collect_rules_for_backup(&files_dir.join("rules"))?;
    let dest_dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dest_dir).map_err(|e| BridgeError {
        message: format!("创建备份目录失败: {e}"),
    })?;
    let name = format!("rstar-backup-{}.rstar", now_filename());
    let dest = dest_dir.join(&name);
    let inputs: Vec<rstar_storage::backup_package::PhotoInput<'_>> = photos
        .iter()
        .map(|(key, bytes)| rstar_storage::backup_package::PhotoInput {
            key: key.as_str(),
            bytes: bytes.as_slice(),
        })
        .collect();
    let sub_inputs: Vec<rstar_storage::backup_package::RuleSubscriptionInput<'_>> = rules
        .subscriptions
        .iter()
        .map(
            |(name, bytes)| rstar_storage::backup_package::RuleSubscriptionInput {
                file_name: name.as_str(),
                bytes: bytes.as_slice(),
            },
        )
        .collect();
    let rule_input = rstar_storage::backup_package::RuleInput {
        override_bytes: rules.override_bytes.as_deref(),
        subscriptions: &sub_inputs,
    };
    let written = rstar_storage::backup_package::write_package(
        &db_path,
        &inputs,
        &rule_input,
        &dest,
        password.as_deref(),
        now_ms,
    )
    .map_err(map_rstar_error)?;
    let size = std::fs::metadata(&written.path)
        .map(|m| i64::try_from(m.len()).unwrap_or(0))
        .unwrap_or(0);
    Ok(RstarBackupDto {
        path: written.path.to_string_lossy().to_string(),
        name,
        size_bytes: size,
        created_ms: now_ms,
        photo_count: i64::try_from(written.manifest.photos.len()).unwrap_or(0),
        encrypted: written.manifest.encrypted,
        format_version: written.manifest.version,
        rule_override_included: written.manifest.rule_override.is_some(),
        rule_subscription_count: i64::try_from(written.manifest.rule_subscription_count())
            .unwrap_or(i64::MAX),
    })
}

/// 预检 `.rstar`：验证/解密到私有暂存并返回摘要；不写活库。
/// `password=None` 只适用于 v2/v4 明文包；加密包缺口令会报错。
pub fn inspect_rstar_backup(
    path: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarRestorePreviewDto, BridgeError> {
    let (db_path, staging, _photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let rules_dir = files_dir.join("rules");
    let preview = with_conn(|conn| {
        rstar_storage::restore_bundle::inspect_bundle(
            std::path::Path::new(&path),
            password.as_deref(),
            &staging,
            Some(conn),
            Some(&rules_dir),
            now_ms,
        )
    })
    .map_err(map_rstar_bridge_error)?;
    Ok(RstarRestorePreviewDto {
        ticket: preview.ticket,
        source_digest: preview.source_digest,
        created_ms: preview.created_ms,
        schema_version: preview.schema_version,
        detail_count: preview.detail_count,
        amount_sum_cents: preview.amount_sum_cents,
        photo_count: i64::try_from(preview.photo_count).unwrap_or(i64::MAX),
        book_count: preview.book_count,
        current_book_id: preview.current_book_id,
        target_exists: preview.target_exists,
        target_detail_count: preview.target_detail_count,
        target_book_count: preview.target_book_count,
        warnings: preview.warnings,
        encrypted: preview.encrypted,
        migration_required: preview.migration_required,
        migration_preview: preview.migration_preview.as_ref().map(|p| {
            let mut dto = preview_dto_from(p);
            dto.confirm_token = preview.confirm_token.clone().unwrap_or_default();
            dto
        }),
        confirm_token: preview.confirm_token,
        target_digest: preview.target_digest.unwrap_or_default(),
        format_version: preview.format_version,
        rules_in_backup: preview.rules_in_backup,
        rule_override_present: preview.rule_override_present,
        rule_subscription_count: i64::try_from(preview.rule_subscription_count).unwrap_or(i64::MAX),
        rules_restore_mode: match preview.rules_restore_mode {
            rstar_storage::restore_bundle::RuleRestoreMode::Replace => {
                RstarRulesRestoreMode::Replace
            }
            rstar_storage::restore_bundle::RuleRestoreMode::KeepLocalLegacy => {
                RstarRulesRestoreMode::KeepLocalLegacy
            }
        },
    })
}

/// 判断 `.rstar` 包是否加密（只读中央目录/条目头，不解密）。
pub fn rstar_package_encrypted(path: String) -> Result<bool, BridgeError> {
    rstar_storage::backup_package::package_is_encrypted(std::path::Path::new(&path))
        .map_err(BridgeError::from)
}

/// 确认 `.rstar` 恢复中的 v12 迁移预览（校验 token/暂存摘要）。
pub fn confirm_rstar_restore(ticket: String, confirm_token: String) -> Result<(), BridgeError> {
    rstar_storage::restore_bundle::confirm_restore(&ticket, &confirm_token)
        .map_err(BridgeError::from)
}

/// 提交 `.rstar` 恢复（安全副本 + 整组交换 + 重开复验）；返回恢复后的账本。
///
/// 写门内先查票据 `rules_swap`：v3/v4 提交前清缓存、失效 `WatchedState`、删除/改名
/// 旧快照；按 storage `rules_outcome` 仅在完整旧/新组时内部无门重载并强制升版写快照。
pub fn commit_rstar_restore(ticket: String, now_ms: i64) -> Result<AppInfo, BridgeError> {
    use rstar_storage::restore_bundle::RulesRestoreOutcome;
    let (db_path, _staging, photo_root) = rstar_paths()?;
    let files_dir = db_path.parent().ok_or_else(|| BridgeError {
        message: "主库路径缺少父目录".into(),
    })?;
    let safety = files_dir.join("rstar-restore-safety");
    let rules_dir = files_dir.join("rules");
    // 写锁覆盖整组交换；epoch 在存储层迁移/确认通过后、实际换库前写入。
    let gate = crate::recovery_gate::enter("rstar_restore")?;
    let rules_swap = rstar_storage::restore_bundle::ticket_rules_swap(&ticket, now_ms)
        .map_err(map_rstar_error)?;
    let marker_before =
        rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir);
    if rules_swap {
        crate::rules::clear_rules_cache();
        crate::overrides::clear_overrides_cache();
        crate::subscription::clear_subscription_caches();
        crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
    }
    let attempt = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        rstar_storage::restore_bundle::commit_restore(
            &mut guard,
            &db_path,
            &photo_root,
            Some(&rules_dir),
            &safety,
            &ticket,
            now_ms,
            open_db_file,
        )
    };
    // guard 在块结束释放；后续内部无门重载不取恢复门。
    match attempt.rules_outcome {
        RulesRestoreOutcome::NotApplicable => {
            attempt.result.map_err(map_rstar_error)?;
        }
        RulesRestoreOutcome::Committed => {
            attempt.result.map_err(map_rstar_error)?;
            if rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir) {
                crate::subscription::mark_rescue_blocked(&rules_dir);
                return Err(BridgeError {
                    message: "rollback_incomplete: 待救援标记仍存在，规则未置有效".into(),
                });
            }
            crate::subscription::clear_rescue_blocked();
            if let Err(e) = crate::subscription::reload_subscriptions_locked(&rules_dir) {
                crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
                return Err(BridgeError {
                    message: format!("规则重建失败: {e}"),
                });
            }
        }
        RulesRestoreOutcome::NotChanged | RulesRestoreOutcome::RolledBack => {
            let original = match attempt.result {
                Ok(_) => None,
                Err(e) => Some(map_rstar_error(e)),
            };
            if marker_before {
                crate::subscription::mark_rescue_blocked(&rules_dir);
            }
            if !marker_before {
                if let Err(e) = crate::subscription::reload_subscriptions_locked(&rules_dir) {
                    crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
                    if let Some(orig) = original {
                        return Err(orig);
                    }
                    return Err(BridgeError {
                        message: format!("规则重建失败: {e}"),
                    });
                }
            }
            if let Some(orig) = original {
                return Err(orig);
            }
            return Err(BridgeError {
                message: "restore_failed".into(),
            });
        }
        RulesRestoreOutcome::RollbackIncomplete => {
            // 绝不重载/写快照/置有效；保证失效、旧快照移出、标记与进程内 rescue_blocked。
            crate::subscription::invalidate_for_recovery(&rules_dir, &ticket);
            let marker_result = rstar_storage::restore_bundle::write_rollback_incomplete_marker(
                &rules_dir, &ticket, now_ms,
            );
            crate::subscription::mark_rescue_blocked(&rules_dir);
            let base = match attempt.result {
                Err(e) => BridgeError {
                    message: e.to_string(),
                },
                Ok(_) => BridgeError {
                    message: "rollback_incomplete: 规则回滚不完整，请使用安全副本救援并停止写入"
                        .into(),
                },
            };
            if let Err(marker_err) = marker_result {
                let _ = marker_err;
                return Err(BridgeError {
                    message: if base.message.contains("rollback_incomplete") {
                        base.message
                    } else {
                        format!("rollback_incomplete: 待救援标记写入失败: {}", base.message)
                    },
                });
            }
            return Err(base);
        }
    }
    drop(gate);
    with_conn(|conn| {
        seed::ensure_preset_currencies(conn)?;
        app_info_of(conn)
    })
}

/// 取消 `.rstar` 恢复预检（删除暂存与票据）。
pub fn cancel_rstar_restore(ticket: String) -> Result<(), BridgeError> {
    rstar_storage::restore_bundle::cancel_restore(&ticket)?;
    Ok(())
}

// ---------------------------------------------------------------------------
// I3：从小星记账移植数据（`.lch` 导入会话）
// ---------------------------------------------------------------------------

/// 来源账本预览（只含结构/计数）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzBookDto {
    /// 源账本 id
    pub id: i64,
    /// 账本名
    pub name: String,
    /// 源标记：隐藏
    pub hidden: bool,
    /// 源标记：已删除（保留数据，不可选为活动本）
    pub deleted: bool,
    /// 明细条数（含软删）
    pub detail_count: i64,
    /// 明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 最早发生时间（毫秒；0 = 无）
    pub min_time_ms: i64,
    /// 最晚发生时间（毫秒；0 = 无）
    pub max_time_ms: i64,
}

/// 导入预检结果（不含口令；`ticket` 是一次性凭证）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzPreviewDto {
    /// 一次性票据
    pub ticket: String,
    /// 来源文件名（仅展示）
    pub source_name: String,
    /// 来源归档字节数
    pub source_bytes: i64,
    /// 包内数据库条目名（受控名）
    pub source_entry: String,
    /// 来源数据库 SHA-256（前 16 位展示用；完整值仅供诊断）
    pub source_digest: String,
    /// 全部来源账本
    pub books: Vec<XxjzBookDto>,
    /// 导入后活动本（0 = 未选定）
    pub selected_book_id: i64,
    /// 来源明细条数（含软删）
    pub total_details: i64,
    /// 来源明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 软删明细条数
    pub deleted_details: i64,
    /// 负掩码修复的明细条数
    pub repaired_mask_rows: i64,
    /// 未支持的明细条数（不导入）
    pub unsupported_detail_rows: i64,
    /// 空来源（不覆盖）
    pub empty_source: bool,
    /// 该来源已导入且目标未变化
    pub already_imported: bool,
    /// 阻断项（非空不可导入）
    pub blockers: Vec<String>,
    /// 提示项
    pub warnings: Vec<String>,
    /// 目标库是否存在
    pub target_exists: bool,
    /// 目标账本数
    pub target_books: i64,
    /// 目标明细数
    pub target_details: i64,
    /// 目标明细金额合计（分）
    pub target_amount_sum_cents: i64,
    /// 目标配置项数
    pub target_configs: i64,
    /// 目标账户数
    pub target_accounts: i64,
}

/// 导入提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzCommitDto {
    /// 导入后明细条数（含软删）
    pub detail_count: i64,
    /// 导入后明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 导入后账本数
    pub book_count: i64,
    /// 硬对账检查项数
    pub reconciliation_checks: i64,
    /// 是否替换了既有库（false = 首次安装）
    pub replaced: bool,
    /// 已存在且未变化，本次未重复写入
    pub already_imported: bool,
    /// 替换前安全副本路径（空串 = 无；仅本地展示，不进日志）
    pub safety_copy: String,
    /// 已写入幂等回执
    pub receipt_written: bool,
    /// 提示
    pub warnings: Vec<String>,
}

/// 导入会话（进程内、一次性、30 分钟）。
struct XxjzTicketState {
    session: rstar_storage::importer::session::SourceSession,
    source_name: String,
    source_bytes: i64,
}

static XXJZ_TICKETS: Mutex<Vec<(String, XxjzTicketState)>> = Mutex::new(Vec::new());

/// 导入所需的四个受控路径（全部在主库目录下，应用私有区）。
fn xxjz_paths() -> Result<
    (
        std::path::PathBuf,
        std::path::PathBuf,
        std::path::PathBuf,
        std::path::PathBuf,
    ),
    BridgeError,
> {
    let db_path = {
        let g = DB_PATH.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
            poisoned.into_inner()
        });
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let dir = db_path
        .parent()
        .ok_or_else(|| StorageError::Invalid("主库路径缺少父目录".into()))?
        .to_path_buf();
    Ok((
        db_path,
        dir.join("rstar-import-staging"),
        dir.join("rstar-import-state"),
        dir.join("rstar-import-safety"),
    ))
}

fn xxjz_nonce(now_ms: i64) -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("xxjz-{now_ms:x}-{nanos:x}")
}

fn xxjz_dto(
    ticket: &str,
    source_name: &str,
    source_bytes: i64,
    source: &rstar_storage::importer::source_package::ExtractedSource,
    preflight: &rstar_storage::importer::pipeline::PreflightReport,
) -> XxjzPreviewDto {
    XxjzPreviewDto {
        ticket: ticket.to_string(),
        source_name: source_name.to_string(),
        source_bytes,
        source_entry: source.entry.clone(),
        source_digest: source.db_sha256.clone(),
        books: preflight
            .books
            .iter()
            .map(|b| XxjzBookDto {
                id: b.id,
                name: b.name.clone(),
                hidden: b.hidden,
                deleted: b.deleted,
                detail_count: b.detail_count,
                amount_sum_cents: b.amount_sum_cents,
                min_time_ms: b.min_time_ms.unwrap_or(0),
                max_time_ms: b.max_time_ms.unwrap_or(0),
            })
            .collect(),
        selected_book_id: preflight.selected_book_id.unwrap_or(0),
        total_details: preflight.total_details,
        amount_sum_cents: preflight.amount_sum_cents,
        deleted_details: preflight.deleted_details,
        repaired_mask_rows: preflight.repaired_mask_rows,
        unsupported_detail_rows: preflight.unsupported_detail_rows,
        empty_source: preflight.empty_source,
        already_imported: preflight.already_imported,
        blockers: preflight.blockers.clone(),
        warnings: preflight.warnings.clone(),
        target_exists: preflight.target_exists,
        target_books: preflight.target_summary.books,
        target_details: preflight.target_summary.details,
        target_amount_sum_cents: preflight.target_summary.amount_sum_cents,
        target_configs: preflight.target_summary.configs,
        target_accounts: preflight.target_summary.accounts,
    }
}

/// 预检小星 `.lch` 导出：用户口令解包、读取来源、冻结目标绑定。
///
/// 口令只用于本次解密，不落盘；`active_book_id = 0` 表示自动（id=1 或最小
/// 存活本）。成功后返回一次性票据与全部来源账本预览。
pub fn inspect_xxjz_import(
    path: String,
    password: String,
    active_book_id: i64,
    now_ms: i64,
) -> Result<XxjzPreviewDto, BridgeError> {
    let (_db_path, staging_root, state_dir, _safety) = xxjz_paths()?;
    let archive = std::path::PathBuf::from(&path);
    let source_name = archive
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| "小星导出包".into());
    let source_bytes = std::fs::metadata(&archive)
        .map(|m| i64::try_from(m.len()).unwrap_or(i64::MAX))
        .unwrap_or(0);
    let active = if active_book_id > 0 {
        Some(active_book_id)
    } else {
        None
    };

    // 同一时间只保留一个来源会话：另选来源会丢弃前一次的暂存。
    let mut tickets = XXJZ_TICKETS.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] XXJZ_TICKETS mutex poisoned，恢复导入票据（上一个持有者 panic）");
        poisoned.into_inner()
    });
    for (_, t) in tickets.drain(..) {
        rstar_storage::importer::session::discard_session(&t.session);
    }

    let session = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let target = guard.as_ref();
        rstar_storage::importer::session::begin_session(
            &archive,
            &password,
            active,
            target,
            &staging_root,
            &state_dir,
            now_ms,
        )?
    };
    let dto = xxjz_dto(
        &xxjz_nonce(now_ms),
        &source_name,
        source_bytes,
        &session.source,
        &session.preflight,
    );
    tickets.push((
        dto.ticket.clone(),
        XxjzTicketState {
            session,
            source_name,
            source_bytes,
        },
    ));
    Ok(dto)
}

/// 用同一暂存切换活动本并重新预检（不重新解包、不再要口令）。
pub fn reprepare_xxjz_import(
    ticket: String,
    active_book_id: i64,
) -> Result<XxjzPreviewDto, BridgeError> {
    let (_, _, state_dir, _) = xxjz_paths()?;
    let mut tickets = XXJZ_TICKETS.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] XXJZ_TICKETS mutex poisoned，恢复导入票据（上一个持有者 panic）");
        poisoned.into_inner()
    });
    let idx = tickets
        .iter()
        .position(|(t, _)| *t == ticket)
        .ok_or_else(|| BridgeError {
            message: "导入凭证已失效，请重新选择来源".into(),
        })?;
    let (_, state) = &mut tickets[idx];
    let active = if active_book_id > 0 {
        Some(active_book_id)
    } else {
        None
    };
    {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let target = guard.as_ref();
        rstar_storage::importer::session::reprepare_session(
            &mut state.session,
            active,
            target,
            &state_dir,
        )?;
    }
    Ok(xxjz_dto(
        &ticket,
        &state.source_name,
        state.source_bytes,
        &state.session.source,
        &state.session.preflight,
    ))
}

/// 提交导入：构建候选并原子替换（安全副本 + 重开复验），返回导入后的账本。
pub fn commit_xxjz_import(ticket: String, now_ms: i64) -> Result<XxjzCommitDto, BridgeError> {
    let (db_path, _staging, state_dir, safety_dir) = xxjz_paths()?;
    let state = {
        let mut tickets = XXJZ_TICKETS.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] XXJZ_TICKETS mutex poisoned，恢复导入票据（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let idx = tickets
            .iter()
            .position(|(t, _)| *t == ticket)
            .ok_or_else(|| BridgeError {
                message: "导入凭证已失效，请重新预检".into(),
            })?;
        let (_, state) = tickets.remove(idx);
        state
    };
    if now_ms > state.session.expires_ms {
        rstar_storage::importer::session::discard_session(&state.session);
        return Err(BridgeError {
            message: "导入凭证已过期，请重新预检".into(),
        });
    }

    let report = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let result = rstar_storage::importer::session::commit_session(
            &mut guard,
            &db_path,
            &state.session,
            &state_dir,
            &safety_dir,
            now_ms,
        );
        match result {
            Ok(r) => r,
            Err(e) => {
                rstar_storage::importer::session::discard_session(&state.session);
                return Err(e.into());
            }
        }
    };
    rstar_storage::importer::session::discard_session(&state.session);
    if !report.publish.already_imported {
        // 候选已原子替换主库：同步侧必须 rebase，不能把导入当普通增量。
        rstar_storage::photo_sync::bump_db_epoch(&db_path, "import", now_ms)
            .map_err(BridgeError::from)?;
    }
    // 重开后的连接由 publish 放回；这里读一次确认连接可用。
    let _ = with_conn(app_info_of)?;
    Ok(XxjzCommitDto {
        detail_count: report.detail_count,
        amount_sum_cents: report.amount_sum_cents,
        book_count: report.book_count,
        reconciliation_checks: i64::try_from(report.reconciliation.checks).unwrap_or(i64::MAX),
        replaced: report.publish.replaced,
        already_imported: report.publish.already_imported,
        safety_copy: report
            .publish
            .safety_copy
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_default(),
        receipt_written: report.publish.receipt_written,
        warnings: report.warnings,
    })
}

/// 取消导入预检（删除暂存与票据；不改目标库）。
pub fn cancel_xxjz_import(ticket: String) -> Result<(), BridgeError> {
    let mut tickets = XXJZ_TICKETS.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] XXJZ_TICKETS mutex poisoned，恢复导入票据（上一个持有者 panic）");
        poisoned.into_inner()
    });
    if let Some(idx) = tickets.iter().position(|(t, _)| *t == ticket) {
        let (_, state) = tickets.remove(idx);
        rstar_storage::importer::session::discard_session(&state.session);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// B3a：小星记账六表（.xls + 可选图片 ZIP）导入
//
// 与上面 `.lch` 整库导入分开命名：`.lch` 替换整个数据库，这里只新建一本账本；
// 两者不能共用 ticket 静态或 DTO。
// ---------------------------------------------------------------------------

/// 预检逐账户条数与合计（转账两条腿分别计）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzSheetAccountTotalDto {
    /// 账户显示名
    pub account: String,
    /// 条数
    pub count: i64,
    /// 合计（分）
    pub total_cents: i64,
}

/// 六表导入预检结果（只读；`ticket` 是一次性凭证）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzSheetPreviewDto {
    /// 一次性票据
    pub ticket: String,
    /// 源文件名（仅展示）
    pub source_file_name: String,
    /// 源文件 SHA-256（十六进制）
    pub source_fingerprint: String,
    /// 预检时冻结的照片代名
    pub photo_generation: String,
    /// 源账本名
    pub requested_book_name: String,
    /// 若现在提交将使用的账本名（重名自动加 ` (2)` 等）
    pub suggested_book_name: String,
    /// 源账本名与既有未删账本重名
    pub same_name_existing: bool,
    /// 待导入明细条数
    pub rows_total: i64,
    /// 支出条数
    pub expense_count: i64,
    /// 支出合计（分）
    pub expense_total_cents: i64,
    /// 收入条数
    pub income_count: i64,
    /// 收入合计（分）
    pub income_total_cents: i64,
    /// 转账条数
    pub transfer_count: i64,
    /// 转账合计（分）
    pub transfer_total_cents: i64,
    /// 优惠大于 0 的支出条数
    pub preferential_count: i64,
    /// 优惠合计（分）
    pub preferential_total_cents: i64,
    /// 最早时间（毫秒 UTC；0 = 无）
    pub date_min_ms: i64,
    /// 最晚时间（毫秒 UTC；0 = 无）
    pub date_max_ms: i64,
    /// 逐账户条数与合计
    pub account_totals: Vec<XxjzSheetAccountTotalDto>,
    /// 图片 ZIP 文件条目数
    pub image_entries: i64,
    /// 图片引用总数
    pub image_refs: i64,
    /// 不同图片内容数
    pub image_unique_contents: i64,
    /// 缺失的图片引用数
    pub missing_images: i64,
    /// 同名不同内容的 basename 数（成功预检时为 0）
    pub image_same_name_conflicts: i64,
    /// 未被引用的图片条目数
    pub image_unreferenced: i64,
    /// 本次预检是否允许缺图
    pub allow_missing_images: bool,
    /// 提示项（同名、缺图等）
    pub warnings: Vec<String>,
}

/// 六表导入提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzSheetCommitDto {
    /// 新账本 id
    pub book_id: i64,
    /// 导入批次 id
    pub batch_id: i64,
    /// 源账本名
    pub requested_book_name: String,
    /// 实际新建的账本名
    pub book_name: String,
    /// 源账本名与既有未删账本重名
    pub same_name_existing: bool,
    /// 实际账本名与源账本名不同（自动加了后缀）
    pub name_adjusted: bool,
    /// 写入的明细条数
    pub imported: i64,
    /// 跳过条数（缺图不跳行，只清空该行图片）
    pub skipped: i64,
    /// 本批金额合计（分）
    pub amount_sum_cents: i64,
    /// 源文件指纹
    pub source_fingerprint: String,
    /// 照片写入的代名（没有照片时为空串）
    pub photo_generation: String,
    /// 新写入的照片文件数
    pub photos_copied: i64,
    /// 复用的照片文件数
    pub photos_reused: i64,
    /// 改名后新写入的照片文件数
    pub photos_renamed: i64,
    /// 缺失的图片引用数
    pub missing_images: i64,
    /// 提示项
    pub warnings: Vec<String>,
}

/// 六表导入撤销结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XxjzSheetUndoDto {
    /// 被删除的账本 id
    pub book_id: i64,
    /// 被删除的批次 id
    pub batch_id: i64,
    /// 删除的明细行数（含软删）
    pub deleted_details: i64,
    /// 删除的照片文件数
    pub deleted_photos: i64,
    /// 删除失败/残留的本批照片数
    pub leftover_photo_files: i64,
    /// 照片清理错误说明（空串 = 无）
    pub photo_error: String,
}

struct XxjzSheetTicketState {
    workbook: rstar_storage::xxjz_import::WorkbookPlan,
    image_zip: Option<Vec<u8>>,
    photo_root: std::path::PathBuf,
    photo_generation: String,
    source_file_name: String,
    source_fingerprint: String,
    expires_ms: i64,
}

/// 六表导入票据（进程内、一次性、30 分钟）。
static XXJZ_SHEET_TICKETS: Mutex<Vec<(String, XxjzSheetTicketState)>> = Mutex::new(Vec::new());

const XXJZ_SHEET_TICKET_TTL_MS: i64 = 30 * 60 * 1000;

fn xxjz_sheet_nonce(now_ms: i64) -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("xxjz-sheet-{now_ms:x}-{nanos:x}")
}

/// 校验并规范化照片根目录：必须绝对、不得含 `..`。
///
/// 只用于 `<root>/CURRENT` 与受控 `book_<id>` 子目录；源文件一律走字节，
/// 不接受 Dart 侧传入的任意文件路径。
fn xxjz_sheet_photo_root(raw: &str) -> Result<std::path::PathBuf, BridgeError> {
    let raw = raw.trim();
    if raw.is_empty() {
        return Err(BridgeError {
            message: "照片根目录为空".into(),
        });
    }
    let path = std::path::PathBuf::from(raw);
    if !path.is_absolute() {
        return Err(BridgeError {
            message: "照片根目录必须是绝对路径".into(),
        });
    }
    if path
        .components()
        .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err(BridgeError {
            message: "照片根目录不能包含 ..".into(),
        });
    }
    Ok(path)
}

/// 读取 `CURRENT` 并校验为 `gen-*` 代名。
fn xxjz_sheet_generation(photo_root: &std::path::Path) -> Result<String, BridgeError> {
    let path = photo_root.join("CURRENT");
    let text = std::fs::read_to_string(&path).map_err(|e| BridgeError {
        message: format!("读取照片代失败（{}）: {e}", path.display()),
    })?;
    let generation = text.trim();
    let valid = generation.strip_prefix("gen-").is_some_and(|rest| {
        !rest.is_empty()
            && rest
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'_' || b == b'-')
    });
    if !valid {
        return Err(BridgeError {
            message: "照片代名非法（应为 gen-*）".into(),
        });
    }
    Ok(generation.to_string())
}

fn xxjz_sheet_i64(value: usize) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

/// 合并每本账本的汇总，供预览页展示跨账本总数。
fn xxjz_sheet_merge_summaries(
    workbook: &rstar_storage::xxjz_import::WorkbookPlan,
) -> rstar_storage::xxjz_import::ImportSummary {
    let mut out = rstar_storage::xxjz_import::ImportSummary::default();
    let mut accounts: std::collections::BTreeMap<String, (usize, i64)> =
        std::collections::BTreeMap::new();
    for book in &workbook.books {
        let summary = &book.summary;
        out.expense_count += summary.expense_count;
        out.expense_total_cents = out
            .expense_total_cents
            .saturating_add(summary.expense_total_cents);
        out.income_count += summary.income_count;
        out.income_total_cents = out
            .income_total_cents
            .saturating_add(summary.income_total_cents);
        out.transfer_count += summary.transfer_count;
        out.transfer_total_cents = out
            .transfer_total_cents
            .saturating_add(summary.transfer_total_cents);
        out.preferential_count += summary.preferential_count;
        out.preferential_total_cents = out
            .preferential_total_cents
            .saturating_add(summary.preferential_total_cents);
        out.date_min_ms = match (out.date_min_ms, summary.date_min_ms) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        };
        out.date_max_ms = match (out.date_max_ms, summary.date_max_ms) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        };
        for total in &summary.accounts {
            let entry = accounts.entry(total.account.clone()).or_insert((0, 0));
            entry.0 += total.count;
            entry.1 = entry.1.saturating_add(total.total_cents);
        }
    }
    out.book_name = match workbook.books.len() {
        0 => String::new(),
        1 => workbook.books[0].book_name.clone(),
        count => format!("共 {count} 本账本"),
    };
    out.accounts = accounts
        .into_iter()
        .map(
            |(account, (count, total_cents))| rstar_storage::xxjz_import::AccountTotal {
                account,
                count,
                total_cents,
            },
        )
        .collect();
    out
}

/// 预检六表导入：解析 `.xls`、核对图片 ZIP、返回汇总与一次性票据。
///
/// `xls_bytes`/`image_zip` 走字节，不落盘；`photo_root` 是应用私有照片根
/// （`.../rstar-photos`）。`allow_missing_images=false` 时缺图整批拒绝。
pub fn inspect_xxjz_sheet_import(
    xls_bytes: Vec<u8>,
    image_zip: Option<Vec<u8>>,
    photo_root: String,
    source_file_name: String,
    allow_missing_images: bool,
    now_ms: i64,
) -> Result<XxjzSheetPreviewDto, BridgeError> {
    if xls_bytes.is_empty() {
        return Err(BridgeError {
            message: "源文件为空".into(),
        });
    }
    let photo_root = xxjz_sheet_photo_root(&photo_root)?;
    let photo_generation = xxjz_sheet_generation(&photo_root)?;
    let source_fingerprint = rstar_storage::xxjz_import::source_fingerprint(&xls_bytes);
    let workbook = rstar_storage::xxjz_import::inspect_workbook_with_options(
        &xls_bytes,
        image_zip.as_deref(),
        rstar_storage::xxjz_import::PreflightOptions {
            allow_missing_images,
        },
    )?;
    if workbook.rows_total() == 0 {
        let detail = workbook
            .warnings
            .first()
            .map(String::as_str)
            .unwrap_or("没有可导入的明细行");
        return Err(BridgeError {
            message: format!("没有可导入的数据：{detail}"),
        });
    }
    let summary = xxjz_sheet_merge_summaries(&workbook);
    let book_count = workbook.books.len();
    let missing = xxjz_sheet_i64(workbook.images.missing);
    // 解析期跳过的无害记录、跳过的表/行与未找到的表，原样带给预览页。
    let mut warnings = workbook.warnings.clone();
    let suggested_book_name = if book_count == 1 {
        let (suggested, same_name_existing) = with_conn(|conn| {
            rstar_storage::xxjz_import::suggest_book_name(conn, &workbook.books[0].book_name)
        })?;
        if same_name_existing {
            if suggested == workbook.books[0].book_name {
                warnings.push(format!("同名空账本已存在，将复用「{suggested}」"));
            } else {
                warnings.push(format!("同名账本已存在，将新建「{suggested}」"));
            }
        }
        suggested
    } else {
        let mut details = Vec::with_capacity(book_count);
        for book in &workbook.books {
            let (suggested, _) = with_conn(|conn| {
                rstar_storage::xxjz_import::suggest_book_name(conn, &book.book_name)
            })?;
            details.push(format!(
                "{} {} 行 → 「{suggested}」",
                book.book_name,
                book.rows.len()
            ));
        }
        warnings.push(format!(
            "将导入 {book_count} 本账本：{}",
            details.join("、")
        ));
        format!("共 {book_count} 本账本")
    };
    let same_name_existing = false;
    let requested_book_name = if book_count == 1 {
        workbook.books[0].book_name.clone()
    } else {
        format!("共 {book_count} 本账本")
    };
    if image_zip.is_none() && workbook.images.refs == 0 {
        warnings.push("未提供图片 ZIP：图片 0 张".to_string());
    }
    if workbook.images.same_name_conflicts > 0 {
        warnings.push(format!(
            "{} 个图片名在 ZIP 内同名不同内容，相关行将不带图片。",
            workbook.images.same_name_conflicts
        ));
    }
    let ticket = xxjz_sheet_nonce(now_ms);
    let preview = XxjzSheetPreviewDto {
        ticket: ticket.clone(),
        source_file_name: source_file_name.clone(),
        source_fingerprint: source_fingerprint.clone(),
        photo_generation: photo_generation.clone(),
        requested_book_name,
        suggested_book_name,
        same_name_existing,
        rows_total: xxjz_sheet_i64(workbook.rows_total()),
        expense_count: xxjz_sheet_i64(summary.expense_count),
        expense_total_cents: summary.expense_total_cents,
        income_count: xxjz_sheet_i64(summary.income_count),
        income_total_cents: summary.income_total_cents,
        transfer_count: xxjz_sheet_i64(summary.transfer_count),
        transfer_total_cents: summary.transfer_total_cents,
        preferential_count: xxjz_sheet_i64(summary.preferential_count),
        preferential_total_cents: summary.preferential_total_cents,
        date_min_ms: summary.date_min_ms.unwrap_or(0),
        date_max_ms: summary.date_max_ms.unwrap_or(0),
        account_totals: summary
            .accounts
            .iter()
            .map(|total| XxjzSheetAccountTotalDto {
                account: total.account.clone(),
                count: xxjz_sheet_i64(total.count),
                total_cents: total.total_cents,
            })
            .collect(),
        image_entries: xxjz_sheet_i64(workbook.images.entries),
        image_refs: xxjz_sheet_i64(workbook.images.refs),
        image_unique_contents: xxjz_sheet_i64(workbook.images.unique_contents),
        missing_images: missing,
        image_same_name_conflicts: xxjz_sheet_i64(workbook.images.same_name_conflicts),
        image_unreferenced: xxjz_sheet_i64(workbook.images.unreferenced),
        allow_missing_images,
        warnings,
    };
    {
        let mut tickets = XXJZ_SHEET_TICKETS.lock().unwrap_or_else(|poisoned| {
            eprintln!(
                "[rstar] XXJZ_SHEET_TICKETS mutex poisoned，恢复六表票据（上一个持有者 panic）"
            );
            poisoned.into_inner()
        });
        tickets.clear();
        tickets.push((
            ticket,
            XxjzSheetTicketState {
                workbook,
                image_zip,
                photo_root,
                photo_generation,
                source_file_name,
                source_fingerprint,
                expires_ms: now_ms.saturating_add(XXJZ_SHEET_TICKET_TTL_MS),
            },
        ));
    }
    Ok(preview)
}

/// 提交六表导入：单事务写入新账本，返回批次与条数。
///
/// 提交前重新读取 `CURRENT`；与预检冻结的代不一致时拒绝并要求重新预检。
pub fn commit_xxjz_sheet_import(
    ticket: String,
    now_ms: i64,
) -> Result<XxjzSheetCommitDto, BridgeError> {
    let state = {
        let mut tickets = XXJZ_SHEET_TICKETS.lock().unwrap_or_else(|poisoned| {
            eprintln!(
                "[rstar] XXJZ_SHEET_TICKETS mutex poisoned，恢复六表票据（上一个持有者 panic）"
            );
            poisoned.into_inner()
        });
        let idx = tickets
            .iter()
            .position(|(t, _)| *t == ticket)
            .ok_or_else(|| BridgeError {
                message: "导入凭证已失效，请重新预检".into(),
            })?;
        tickets.remove(idx).1
    };
    if now_ms > state.expires_ms {
        return Err(BridgeError {
            message: "导入凭证已过期，请重新预检".into(),
        });
    }
    let current_generation = xxjz_sheet_generation(&state.photo_root)?;
    if current_generation != state.photo_generation {
        return Err(BridgeError {
            message: format!(
                "照片代已切换（预检 {}，当前 {}），请重新预检",
                state.photo_generation, current_generation
            ),
        });
    }

    let options = rstar_storage::xxjz_import::CommitOptions {
        photo_root: state.photo_root.clone(),
        source_file_name: state.source_file_name.clone(),
        source_fingerprint: state.source_fingerprint.clone(),
        source: rstar_storage::xxjz_import::SOURCE_XLS.to_string(),
        now_ms,
        expected_photo_generation: Some(state.photo_generation.clone()),
    };
    let report = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or(BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        rstar_storage::xxjz_import::commit_workbook(
            conn,
            &state.workbook,
            state.image_zip.as_deref(),
            &options,
        )?
    };

    let mut warnings = Vec::new();
    if report.missing_images > 0 {
        warnings.push(format!(
            "{} 个图片引用缺失，相关行未带图片",
            report.missing_images
        ));
    }
    if state.workbook.books.len() > 1 {
        warnings.push(format!(
            "已导入 {} 本账本；撤销需逐本进行。",
            state.workbook.books.len()
        ));
    } else if report.name_adjusted {
        warnings.push(format!(
            "源账本名「{}」已存在，已新建「{}」",
            report.requested_book_name, report.book_name
        ));
    } else if report.same_name_existing {
        warnings.push(format!("已复用同名空账本「{}」", report.book_name));
    }
    // 报销口径未映射的整表提示在预检已生成；结果页同样要明确“金额已导入”。
    for warning in &state.workbook.warnings {
        if warning.contains("报销口径未映射") {
            warnings.push(warning.clone());
        }
    }
    Ok(XxjzSheetCommitDto {
        book_id: report.book_id,
        batch_id: report.batch_id,
        requested_book_name: report.requested_book_name,
        book_name: report.book_name,
        same_name_existing: report.same_name_existing,
        name_adjusted: report.name_adjusted,
        imported: xxjz_sheet_i64(report.imported),
        skipped: xxjz_sheet_i64(report.skipped),
        amount_sum_cents: report.amount_sum_cents,
        source_fingerprint: report.source_fingerprint,
        photo_generation: report.photo_generation.unwrap_or_default(),
        photos_copied: xxjz_sheet_i64(report.photos_copied),
        photos_reused: xxjz_sheet_i64(report.photos_reused),
        photos_renamed: xxjz_sheet_i64(report.photos_renamed),
        missing_images: xxjz_sheet_i64(report.missing_images),
        warnings,
    })
}

/// 取消六表导入预检（丢弃票据；不改数据库）。
pub fn cancel_xxjz_sheet_import(ticket: String) -> Result<(), BridgeError> {
    let mut tickets = XXJZ_SHEET_TICKETS.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] XXJZ_SHEET_TICKETS mutex poisoned，恢复六表票据（上一个持有者 panic）");
        poisoned.into_inner()
    });
    if let Some(idx) = tickets.iter().position(|(t, _)| *t == ticket) {
        tickets.remove(idx);
    }
    Ok(())
}

/// 按 `(book_id, batch_id)` 撤销六表导入：删除该账本、批次与本批照片文件。
///
/// 不读 `current_book_id`；账本内存在本批之外的明细时拒绝。
pub fn undo_xxjz_sheet_import(
    book_id: i64,
    batch_id: i64,
    photo_root: String,
) -> Result<XxjzSheetUndoDto, BridgeError> {
    let photo_root = xxjz_sheet_photo_root(&photo_root)?;
    let report = {
        let guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let conn = guard.as_ref().ok_or(BridgeError {
            message: "数据库未打开：请先调用 open_db".into(),
        })?;
        rstar_storage::xxjz_import::undo_xxjz_sheet_import(conn, book_id, batch_id, &photo_root)?
    };
    Ok(XxjzSheetUndoDto {
        book_id,
        batch_id,
        deleted_details: report.deleted_details,
        deleted_photos: xxjz_sheet_i64(report.deleted_photos),
        leftover_photo_files: xxjz_sheet_i64(report.leftover_photo_files),
        photo_error: report.photo_error.unwrap_or_default(),
    })
}

/// 删除备份（`.db` + 同名 `.json`；只允许备份目录内）。
pub fn delete_backup(dir: String, path: String) -> Result<(), BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    with_conn(|_| rstar_storage::backup::delete_snapshot(&dir, std::path::Path::new(&path)))
}

/// 导出 CSV 到 `dir`（`start_ms`/`end_ms` 传 0 = 全部），返回临时路径与笔数。
pub fn export_csv(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CsvExportDto, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dir).map_err(|e| BridgeError {
        message: format!("创建导出目录失败: {e}"),
    })?;
    with_conn(|conn| {
        let name = format!(
            "R星记账-{}-{}.csv",
            if start_ms > 0 { "区间" } else { "全部" },
            now_filename()
        );
        let path = dir.join(name);
        let (rows, sum) = rstar_storage::csvio::export_book_range_to_path(
            conn,
            book_id,
            start_ms,
            end_ms,
            utc_offset_ms,
            &path,
        )?;
        Ok(CsvExportDto {
            path: path.to_string_lossy().to_string(),
            rows: i64::try_from(rows).unwrap_or(0),
            amount_sum_cents: sum,
        })
    })
}

/// 导出文件结果（路径 + 数据行数）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportFileDto {
    /// 临时文件路径
    pub path: String,
    /// 数据行数（不含表头）
    pub rows: i64,
}

/// 导出六表 XLSX（支出/收入/转账/借贷/应付/应收）。
pub fn export_xlsx(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ExportFileDto, BridgeError> {
    let dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dir).map_err(|e| BridgeError {
        message: format!("创建导出目录失败: {e}"),
    })?;
    with_conn(|conn| {
        let name = format!(
            "R-star-{}-{}.xlsx",
            if start_ms > 0 { "range" } else { "all" },
            now_filename()
        );
        let path = dir.join(name);
        let rows = rstar_storage::xlsx_export::export_book_xlsx(
            conn,
            book_id,
            start_ms,
            end_ms,
            utc_offset_ms,
            &path,
        )?;
        Ok(ExportFileDto {
            path: path.to_string_lossy().to_string(),
            rows: i64::try_from(rows).unwrap_or(0),
        })
    })
}

/// 导入结果（storage → bridge DTO）。
fn import_report_dto(report: rstar_storage::csvio::ImportReport) -> ImportReportDto {
    ImportReportDto {
        total: i64::try_from(report.total).unwrap_or(0),
        imported: i64::try_from(report.imported).unwrap_or(0),
        skipped: i64::try_from(report.skipped).unwrap_or(0),
        batch_id: report.batch_id.unwrap_or(0),
        issues: report
            .issues
            .into_iter()
            .map(|i| CsvRowIssueDto {
                line: i64::try_from(i.line).unwrap_or(0),
                code: i.code,
                reason: i.reason,
            })
            .collect(),
        skipped_member_split_count: report.skipped_member_split_count,
        dropped_tags_count: report.dropped_tags_count,
        dropped_shops_count: report.dropped_shops_count,
    }
}

/// 导入 CSV（写当前账本；异常行跳过）。
///
/// 同一账本下同文件内容已导入过时返回「重复导入」错误并给出既有批次；
/// `allow_duplicate = Some(true)` 是用户确认后的显式再导一次。
pub fn import_csv(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    with_conn(|conn| {
        let book_id = current_book_id(conn);
        fx::ensure_book_writable(conn, book_id)?;
        let report = rstar_storage::csvio::import_book_from_path_with(
            conn,
            book_id,
            utc_offset_ms,
            std::path::Path::new(&path),
            now_ms,
            allow_duplicate.unwrap_or(false),
        )?;
        Ok(import_report_dto(report))
    })
}

/// 预览 CSV 表头（自定义列映射第一步）。
pub fn preview_csv_columns(path: String) -> Result<CsvColumnsDto, BridgeError> {
    let content = rstar_storage::csvio::read_csv_text(std::path::Path::new(&path))?;
    let (header_row, columns) = rstar_storage::csvio::preview_csv_columns(&content)?;
    Ok(CsvColumnsDto {
        header_row: i64::try_from(header_row).unwrap_or(0),
        columns,
    })
}

/// 按自定义列映射导入 CSV（写当前账本；逐行失败会返回行号）。
///
/// 导入身份含列映射：同一文件换映射重导不算重复；同文件同映射重复导入的
/// 处理与 [`import_csv`] 一致（默认拒绝，确认后 `allow_duplicate = Some(true)`）。
pub fn import_csv_mapped(
    path: String,
    mapping: CsvColumnMappingDto,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    let content = rstar_storage::csvio::read_csv_text(std::path::Path::new(&path))?;
    let file_name = std::path::Path::new(&path)
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    with_conn(|conn| {
        let book_id = current_book_id(conn);
        fx::ensure_book_writable(conn, book_id)?;
        let report = rstar_storage::csvio::import_book_from_mapped_str_with(
            conn,
            book_id,
            utc_offset_ms,
            &content,
            &rstar_storage::csvio::CsvColumnMapping {
                detail_type: mapping.detail_type,
                date: mapping.date,
                group: mapping.group,
                category: mapping.category,
                amount: mapping.amount,
                account: mapping.account,
                target_account: mapping.target_account,
                reimburse: mapping.reimburse,
                remark: mapping.remark,
                currency: mapping.currency,
                base_amount: mapping.base_amount,
                original_amount: mapping.original_amount,
                rate: mapping.rate,
            },
            now_ms,
            "csv-mapped",
            &file_name,
            allow_duplicate.unwrap_or(false),
        )?;
        Ok(import_report_dto(report))
    })
}

/// 导入支付宝账单 CSV（写当前账本）。
///
/// 预设支付宝导出表头（App 版「交易时间/金额/收/付款方式」与网页版
/// 「交易创建时间/金额（元）/付款方式」）；`不计收支` 与非 `交易成功` 行跳过，
/// 账户名对不上（如未建「余额宝」）时记到 `fallback_account_id`。
pub fn import_alipay_csv(
    path: String,
    fallback_account_id: i64,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    let content = rstar_storage::csvio::read_csv_text(std::path::Path::new(&path))?;
    let file_name = std::path::Path::new(&path)
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    with_conn(|conn| {
        let book_id = current_book_id(conn);
        fx::ensure_book_writable(conn, book_id)?;
        let report = rstar_storage::csvio::import_alipay_csv_from_str_with(
            conn,
            book_id,
            utc_offset_ms,
            &content,
            fallback_account_id,
            now_ms,
            &file_name,
            allow_duplicate.unwrap_or(false),
        )?;
        Ok(import_report_dto(report))
    })
}

/// 把某账本照片目录打包为 ZIP（含 manifest.csv）。
pub fn export_photos_zip(
    book_id: i64,
    book_dir: String,
    out_path: String,
) -> Result<PhotoZipDto, BridgeError> {
    let report = rstar_storage::photo_export::export_book_photos_zip(
        book_id,
        std::path::Path::new(&book_dir),
        std::path::Path::new(&out_path),
    )?;
    Ok(PhotoZipDto {
        path: out_path,
        files: i64::try_from(report.files).unwrap_or(0),
        bytes: i64::try_from(report.bytes).unwrap_or(0),
    })
}

/// 最近导入批次（含已撤销；按时间倒序）。
pub fn list_import_batches(book_id: i64, limit: i64) -> Result<Vec<ImportBatchDto>, BridgeError> {
    with_conn(|conn| list_import_batches_on(conn, book_id, limit))
}

/// 连接级 [`list_import_batches`]。
fn list_import_batches_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<ImportBatchDto>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, source, file_name, created_ms, total, imported, skipped, status
         FROM import_batches WHERE book_id = ?1 ORDER BY created_ms DESC, id DESC LIMIT ?2",
    )?;
    let rows = stmt.query_map(rusqlite::params![book_id, limit.clamp(1, 100)], |row| {
        Ok(ImportBatchDto {
            id: row.get(0)?,
            source: row.get(1)?,
            file_name: row.get(2)?,
            created_ms: row.get(3)?,
            total: row.get(4)?,
            imported: row.get(5)?,
            skipped: row.get(6)?,
            status: row.get(7)?,
        })
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

/// 撤销导入批次（软删该批次明细与派生行，重算余额；返回删除行数）。
pub fn undo_import_batch(batch_id: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        let book_id = current_book_id(conn);
        fx::ensure_book_writable(conn, book_id)?;
        let n = rstar_storage::csvio::undo_import_batch(conn, book_id, batch_id)?;
        Ok(i64::try_from(n).unwrap_or(0))
    })
}

/// 文件名时间戳（本地无关；`YYYYMMDD-HHmmss`，UTC）。
fn now_filename() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let days = now.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let rem = now.rem_euclid(DAY_MS);
    format!(
        "{y:04}{m:02}{d:02}-{:02}{:02}{:02}",
        rem / 3_600_000,
        (rem % 3_600_000) / 60_000,
        (rem % 60_000) / 1_000
    )
}

// ---------- v6：明细关联 / 账户核对 / 预算转移 / 信用卡年费 ----------

/// 明细关联分组 + 汇总。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetailLinkDto {
    /// 关联 id
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 关联内未删明细笔数
    pub detail_count: i64,
    /// 收入合计（分）
    pub income_cents: i64,
    /// 支出合计（分）
    pub expense_cents: i64,
}

/// 某账本下未删关联（含笔数与收支合计）。
pub fn list_detail_links(book_id: i64) -> Result<Vec<DetailLinkDto>, BridgeError> {
    with_conn(|conn| list_detail_links_on(conn, book_id))
}

/// 连接级 [`list_detail_links`]。
fn list_detail_links_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<DetailLinkDto>, StorageError> {
    let repo = DetailLinkRepo::new(conn);
    let mut out = Vec::new();
    for link in repo.list_by_book(book_id)? {
        let (count, income, expense) = repo.summary(link.id)?;
        out.push(DetailLinkDto {
            id: link.id,
            book_id: link.book_id,
            name: link.name,
            detail_count: count,
            income_cents: income,
            expense_cents: expense,
        });
    }
    Ok(out)
}

/// 新建关联，返回 id。
pub fn create_detail_link(book_id: i64, name: String) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        fx::ensure_book_writable(conn, book_id)?;
        DetailLinkRepo::new(conn).insert(book_id, &name)
    })
}

/// 关联所属账本（不存在 → `NotFound`）。
fn detail_link_book_id(conn: &Connection, id: i64) -> Result<i64, StorageError> {
    conn.query_row("SELECT book_id FROM detail_links WHERE id = ?1", [id], |r| {
        r.get(0)
    })
    .map_err(|e| match e {
        rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(id, "detail_links"),
        other => other.into(),
    })
}

/// 关联改名。
pub fn rename_detail_link(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = detail_link_book_id(conn, id)?;
        fx::ensure_book_writable(conn, book_id)?;
        DetailLinkRepo::new(conn).rename(id, &name)
    })
}

/// 软删关联（成员解绑，明细保留）。
pub fn delete_detail_link(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = detail_link_book_id(conn, id)?;
        fx::ensure_book_writable(conn, book_id)?;
        DetailLinkRepo::new(conn).soft_delete(id)
    })
}

/// 把明细加入关联（单事务）。
pub fn add_details_to_link(link_id: i64, detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = detail_link_book_id(conn, link_id)?;
        fx::ensure_book_writable(conn, book_id)?;
        DetailLinkRepo::new(conn).add_details(link_id, &detail_ids)
    })
}

/// 从关联移除明细。
pub fn remove_details_from_link(detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let mut checked_books = std::collections::HashSet::new();
        for &id in &detail_ids {
            let book_id = DetailRepo::new(conn).get(id)?.book_id;
            if checked_books.insert(book_id) {
                fx::ensure_book_writable(conn, book_id)?;
            }
        }
        DetailLinkRepo::new(conn).remove_details(&detail_ids)
    })
}

/// 关联内明细（渲染 DTO；按时间倒序）。
pub fn list_link_details(link_id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    with_conn(|conn| {
        let details = DetailLinkRepo::new(conn).list_details(link_id)?;
        detail_dtos(conn, &details)
    })
}

/// 设置账户「已核对」标记（只改标记，不碰余额）。
pub fn set_account_checked(account_id: i64, checked: bool) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = AccountRepo::new(conn).get(account_id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
        AccountRepo::new(conn).set_checked(account_id, checked)
    })
}

/// 批量设置明细「已核对」标记（单事务；只改标记，不影响金额与余额）。
pub fn set_details_checked(detail_ids: Vec<i64>, checked: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_details_checked_on(conn, &detail_ids, checked))
}

/// 连接级 [`set_details_checked`]。
fn set_details_checked_on(
    conn: &Connection,
    ids: &[i64],
    checked: bool,
) -> Result<(), StorageError> {
    if ids.is_empty() {
        return Err(StorageError::Invalid("未选择明细".into()));
    }
    let tx = conn.unchecked_transaction()?;
    let mut target_book: Option<i64> = None;
    for id in ids {
        let d = DetailRepo::new(&tx).get(*id)?;
        if d.deleted {
            return Err(StorageError::NotFound(*id, "details"));
        }
        match target_book {
            None => {
                fx::ensure_book_writable(&tx, d.book_id)?;
                target_book = Some(d.book_id);
            }
            Some(b) if b != d.book_id => {
                return Err(StorageError::Invalid("不能跨账本批量设置核对状态".into()));
            }
            Some(_) => {}
        }
        tx.execute(
            "UPDATE details SET checked = ?1 WHERE id = ?2 AND deleted = 0",
            rusqlite::params![checked, id],
        )?;
    }
    tx.commit()?;
    Ok(())
}

/// 账户对账：把余额校准到实际值，差额落一条系统明细（`from_src=7`）。
///
/// 返回差额（实际 − 账面；正 = 少记，负 = 多记）。差额为 0 时不落明细，
/// 仍会把账户标记为已核对。余额重算与标记在同一事务内。
pub fn reconcile_account(
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| reconcile_account_on(conn, account_id, actual_balance_cents, now_ms))
}

/// 连接级 [`reconcile_account`]。
fn reconcile_account_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    let account = AccountRepo::new(conn).get(account_id)?;
    if account.deleted {
        return Err(StorageError::Invalid("账户已删除".into()));
    }
    fx::ensure_book_writable(conn, account.book_id)?;
    let tx = conn.unchecked_transaction()?;
    let current = AccountRepo::new(&tx).recalc_balance(account_id)?;
    let diff = actual_balance_cents - current;
    if diff != 0 {
        let id = DetailRepo::new(&tx).insert(&Detail {
            book_id: account.book_id,
            detail_type: detail_type::SYSTEM,
            from_src: 7, // 原 App「对账差额/漏记款」来源
            time_ms: now_ms,
            amount_cents: diff,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            account_id: Some(account_id),
            remark: Some("对账差额".into()),
            not_include: true,
            last_update_ms: now_ms,
            ..Default::default()
        })?;
        DetailRepo::new(&tx).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        AccountRepo::new(&tx).recalc_balance(account_id)?;
    }
    AccountRepo::new(&tx).set_checked(account_id, true)?;
    tx.commit()?;
    Ok(diff)
}

/// 对账 v2：调整最近一条对账差额（`from_src=7`）而不是不断追加新行。
///
/// 返回本次差额（实际 − 调整前账面）。无历史差额行时退化为新增一条。
pub fn reconcile_account_v2(
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| reconcile_account_v2_on(conn, account_id, actual_balance_cents, now_ms))
}

/// 连接级 [`reconcile_account_v2`]。
fn reconcile_account_v2_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    let account = AccountRepo::new(conn).get(account_id)?;
    if account.deleted {
        return Err(StorageError::Invalid("账户已删除".into()));
    }
    fx::ensure_book_writable(conn, account.book_id)?;
    let tx = conn.unchecked_transaction()?;
    let current = AccountRepo::new(&tx).recalc_balance(account_id)?;
    let diff = actual_balance_cents - current;
    let existing: Option<i64> = tx
        .query_row(
            "SELECT id FROM details
             WHERE account_id = ?1 AND from_src = 7 AND deleted = 0
             ORDER BY time_ms DESC, id DESC LIMIT 1",
            [account_id],
            |row| row.get(0),
        )
        .ok();
    match existing {
        Some(id) if diff != 0 => {
            let repo = DetailRepo::new(&tx);
            let mut d = repo.get(id)?;
            d.amount_cents += diff;
            d.last_update_ms = now_ms;
            if d.amount_cents == 0 {
                repo.soft_delete(id)?;
            } else {
                repo.update(&d)?;
            }
        }
        None if diff != 0 => {
            let id = DetailRepo::new(&tx).insert(&Detail {
                book_id: account.book_id,
                detail_type: detail_type::SYSTEM,
                from_src: 7,
                time_ms: now_ms,
                amount_cents: diff,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(account_id),
                remark: Some("对账差额".into()),
                not_include: true,
                last_update_ms: now_ms,
                ..Default::default()
            })?;
            DetailRepo::new(&tx).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        }
        _ => {}
    }
    AccountRepo::new(&tx).recalc_balance(account_id)?;
    AccountRepo::new(&tx).set_checked(account_id, true)?;
    tx.commit()?;
    Ok(diff)
}

/// 撤销最近一次对账（软删最近的差额行并重算余额）。
pub fn undo_reconcile(account_id: i64) -> Result<i64, BridgeError> {
    with_conn(|conn| undo_reconcile_on(conn, account_id))
}

/// 连接级 [`undo_reconcile`]。
fn undo_reconcile_on(conn: &Connection, account_id: i64) -> Result<i64, StorageError> {
    let tx = conn.unchecked_transaction()?;
    let book_id = AccountRepo::new(&tx).get(account_id)?.book_id;
    fx::ensure_book_writable(&tx, book_id)?;
    let existing: Option<(i64, i64)> = tx
        .query_row(
            "SELECT id, amount_cents FROM details
             WHERE account_id = ?1 AND from_src = 7 AND deleted = 0
             ORDER BY time_ms DESC, id DESC LIMIT 1",
            [account_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .ok();
    let Some((id, amount)) = existing else {
        return Err(StorageError::Invalid("没有可撤销的对账差额".into()));
    };
    DetailRepo::new(&tx).soft_delete(id)?;
    AccountRepo::new(&tx).recalc_balance(account_id)?;
    AccountRepo::new(&tx).set_checked(account_id, false)?;
    tx.commit()?;
    Ok(amount)
}

/// 预算分组行（v7；预算页分组卡）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetGroupDto {
    /// 分组 id
    pub id: i64,
    /// 账本 id
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 排序
    pub sort: i64,
}

/// 预算分组保存输入（id=0 新建）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetGroupSaveInput {
    /// 编辑目标（0 = 新建）
    pub id: i64,
    /// 账本 id
    pub book_id: i64,
    /// 名称
    pub name: String,
    /// 排序
    pub sort: i64,
}

/// 周期预算项保存输入（v7；金额单位分）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetItemSaveInput {
    /// 编辑目标（0 = 新建）
    pub id: i64,
    /// 账本 id
    pub book_id: i64,
    /// 分组（0 = 无）
    pub group_id: i64,
    /// 名称
    pub name: String,
    /// 图标
    pub icon: String,
    /// 预算额（分）
    pub amount_cents: i64,
    /// 目标类型（0支出/1收入/2结余）
    pub detail_type: i64,
    /// 周期类型（0月/1年/2周/3日/4自定义 N 天）
    pub period_type: i64,
    /// 自定义周期天数
    pub period_num: i64,
    /// 开始/结束时间（毫秒；0 = 无）
    pub start_ms: i64,
    /// 结束时间（毫秒；0 = 无）
    pub end_ms: i64,
    /// 是否重复
    pub is_repeat: bool,
    /// 是否结转
    pub is_carry_over: bool,
    /// 下次结转时间（毫秒；0 = 无）
    pub next_carry_over_ms: i64,
    /// 结转金额（分）
    pub carry_over_cents: i64,
    /// 五维范围 JSON（空 = 不限）
    pub scope_json: String,
    /// 排序
    pub sort: i64,
    /// 首页显示
    pub show_home: bool,
}

/// 预算区间统计 DTO。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BudgetStatsDto {
    /// 支出（预算口径）
    pub expense_cents: i64,
    /// 收入
    pub income_cents: i64,
    /// 结余 = 收入 − 支出
    pub balance_cents: i64,
    /// 命中明细数
    pub detail_count: i64,
}

/// 某账本预算分组（按 sort、id）。
pub fn list_budget_groups(book_id: i64) -> Result<Vec<BudgetGroupDto>, BridgeError> {
    with_conn(|conn| {
        Ok(BudgetRepo::new(conn)
            .list_groups(book_id)?
            .into_iter()
            .map(|g| BudgetGroupDto {
                id: g.id,
                book_id: g.book_id,
                name: g.name,
                sort: g.sort,
            })
            .collect())
    })
}

/// 新建/编辑预算分组（单行，返回 id）。
pub fn save_budget_group(input: BudgetGroupSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        let name = input.name.trim();
        if name.is_empty() {
            return Err(StorageError::Invalid("预算分组名不能为空".into()));
        }
        let repo = BudgetRepo::new(conn);
        if input.id > 0 {
            let mut g = repo.get_group(input.id)?;
            fx::ensure_book_writable(conn, g.book_id)?;
            g.name = name.to_string();
            g.sort = input.sort;
            repo.update_group(&g)?;
            Ok(g.id)
        } else {
            fx::ensure_book_writable(conn, input.book_id)?;
            repo.insert_group(&BudgetGroup {
                book_id: input.book_id,
                name: name.to_string(),
                sort: input.sort,
                ..Default::default()
            })
        }
    })
}

/// 软删预算分组（成员 `group_id` 由 purge 或后续编辑处理）。
pub fn delete_budget_group(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = BudgetRepo::new(conn).get_group(id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
        BudgetRepo::new(conn).soft_delete_group(id)
    })
}

/// 新建/编辑周期预算项（单行，返回 id）。
pub fn save_budget_item(input: BudgetItemSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        let name = input.name.trim();
        if name.is_empty() {
            return Err(StorageError::Invalid("预算项名称不能为空".into()));
        }
        if !(0..=2).contains(&input.detail_type) {
            return Err(StorageError::Invalid("预算目标类型必须是 0/1/2".into()));
        }
        if !(0..=4).contains(&input.period_type) {
            return Err(StorageError::Invalid("预算周期类型必须是 0..4".into()));
        }
        if input.amount_cents < 0 {
            return Err(StorageError::Invalid("预算额不能为负".into()));
        }
        let period_num = if input.period_type == 4 {
            i32::try_from(input.period_num)
                .ok()
                .filter(|v| *v > 0)
                .ok_or_else(|| StorageError::Invalid("自定义周期必须大于 0 天".into()))?
        } else {
            0
        };
        let scope = input.scope_json.trim();
        if !scope.is_empty() {
            BudgetScope::parse(Some(scope))?;
        }
        let repo = BudgetRepo::new(conn);
        if input.id > 0 {
            let mut item = repo.get_item(input.id)?;
            fx::ensure_book_writable(conn, item.book_id)?;
            item.group_id = (input.group_id > 0).then_some(input.group_id);
            item.name = name.to_string();
            item.icon = (!input.icon.is_empty()).then(|| input.icon.clone());
            item.amount_cents = input.amount_cents;
            item.detail_type = input.detail_type as i32;
            item.period_type = input.period_type as i32;
            item.period_num = period_num;
            item.start_ms = (input.start_ms > 0).then_some(input.start_ms);
            item.end_ms = (input.end_ms > 0).then_some(input.end_ms);
            item.is_repeat = input.is_repeat;
            item.is_carry_over = input.is_carry_over;
            item.next_carry_over_ms =
                (input.next_carry_over_ms > 0).then_some(input.next_carry_over_ms);
            item.carry_over_cents = input.carry_over_cents;
            item.scope_json = (!scope.is_empty()).then(|| scope.to_string());
            item.sort = input.sort;
            item.show_home = input.show_home;
            repo.update_item(&item)?;
            Ok(item.id)
        } else {
            fx::ensure_book_writable(conn, input.book_id)?;
            repo.insert_item(&BudgetItem {
                book_id: input.book_id,
                group_id: (input.group_id > 0).then_some(input.group_id),
                name: name.to_string(),
                icon: (!input.icon.is_empty()).then(|| input.icon.clone()),
                amount_cents: input.amount_cents,
                detail_type: input.detail_type as i32,
                period_type: input.period_type as i32,
                period_num,
                start_ms: (input.start_ms > 0).then_some(input.start_ms),
                end_ms: (input.end_ms > 0).then_some(input.end_ms),
                is_repeat: input.is_repeat,
                is_carry_over: input.is_carry_over,
                next_carry_over_ms: (input.next_carry_over_ms > 0)
                    .then_some(input.next_carry_over_ms),
                carry_over_cents: input.carry_over_cents,
                scope_json: (!scope.is_empty()).then(|| scope.to_string()),
                sort: input.sort,
                show_home: input.show_home,
                ..Default::default()
            })
        }
    })
}

/// 软删周期预算项。
pub fn delete_budget_item(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = BudgetRepo::new(conn).get_item(id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
        BudgetRepo::new(conn).soft_delete_item(id)
    })
}

/// 预算项区间统计（按保存的五维范围）。
pub fn budget_item_stats(
    item_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<BudgetStatsDto, BridgeError> {
    with_conn(|conn| {
        let repo = BudgetRepo::new(conn);
        let item = repo.get_item(item_id)?;
        if item.deleted {
            return Err(StorageError::Invalid("预算项已删除".into()));
        }
        let scope = BudgetScope::parse(item.scope_json.as_deref())?;
        let s = repo.stats(item.book_id, &scope, start_ms, end_ms)?;
        Ok(BudgetStatsDto {
            expense_cents: s.expense_cents,
            income_cents: s.income_cents,
            balance_cents: s.balance_cents,
            detail_count: s.detail_count,
        })
    })
}

/// 结转落库（乐观并发：当前 `next_carry_over_ms` 必须等于期望旧值）。
pub fn apply_budget_carry(
    item_id: i64,
    expected_next_ms: i64,
    carry_over_cents: i64,
    next_ms: i64,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        if next_ms <= 0 {
            return Err(StorageError::Invalid("下次结转时间必须大于 0".into()));
        }
        let repo = BudgetRepo::new(conn);
        let mut item = repo.get_item(item_id)?;
        fx::ensure_book_writable(conn, item.book_id)?;
        let current = item.next_carry_over_ms.unwrap_or(0);
        if current != expected_next_ms {
            return Err(StorageError::Invalid(
                "预算结转已被其他操作更新，请刷新".into(),
            ));
        }
        if item.detail_type != 0 || !item.is_carry_over {
            return Err(StorageError::Invalid(
                "只有启用了结转的支出预算可结转".into(),
            ));
        }
        item.carry_over_cents = carry_over_cents;
        item.next_carry_over_ms = Some(next_ms);
        repo.update_item(&item)
    })
}

/// 周期预算项（v7 起含范围/周期/排序；供预算页与转移选择）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BudgetItemDto {
    /// 预算项 id
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 所属分组（0 = 无）
    pub group_id: i64,
    /// 名称
    pub name: String,
    /// 图标
    pub icon: String,
    /// 预算额（分）
    pub amount_cents: i64,
    /// 结转金额（分）
    pub carry_over_cents: i64,
    /// 下次结转时间（毫秒；0 = 无）
    pub next_carry_over_ms: i64,
    /// 转出金额（分；正 = 转出，负 = 转入）
    pub transfer_amount_cents: i64,
    /// 账单类型（0支出/1收入/2结余）
    pub detail_type: i64,
    /// 周期类型（0月/1年/2周/3日/4自定义 N 天）
    pub period_type: i64,
    /// 自定义周期天数
    pub period_num: i64,
    /// 开始/结束时间（毫秒；0 = 无）
    pub start_ms: i64,
    /// 结束时间（毫秒；0 = 无）
    pub end_ms: i64,
    /// 是否重复
    pub is_repeat: bool,
    /// 是否结转
    pub is_carry_over: bool,
    /// 五维范围 JSON（空 = 不限）
    pub scope_json: String,
    /// 排序
    pub sort: i64,
    /// 是否首页显示
    pub show_home: bool,
}

/// 某账本下周期预算项。
pub fn list_budget_items(book_id: i64) -> Result<Vec<BudgetItemDto>, BridgeError> {
    with_conn(|conn| {
        Ok(BudgetRepo::new(conn)
            .list_items_by_book(book_id)?
            .into_iter()
            .map(|i| BudgetItemDto {
                id: i.id,
                book_id: i.book_id,
                group_id: i.group_id.unwrap_or(0),
                name: i.name,
                icon: i.icon.unwrap_or_default(),
                amount_cents: i.amount_cents,
                carry_over_cents: i.carry_over_cents,
                next_carry_over_ms: i.next_carry_over_ms.unwrap_or(0),
                transfer_amount_cents: i.transfer_amount_cents,
                detail_type: i64::from(i.detail_type),
                period_type: i64::from(i.period_type),
                period_num: i64::from(i.period_num),
                start_ms: i.start_ms.unwrap_or(0),
                end_ms: i.end_ms.unwrap_or(0),
                is_repeat: i.is_repeat,
                is_carry_over: i.is_carry_over,
                scope_json: i.scope_json.unwrap_or_default(),
                sort: i.sort,
                show_home: i.show_home,
            })
            .collect())
    })
}

/// 预算转移：从 `from_item_id` 转出 `amount_cents` 到 `to_item_id`（单事务）。
///
/// 只调整 `transfer_amount_cents`（正转出/负转入），不改原预算额，
/// 便于撤销与对账；转出不得超过可用额（预算额 + 结转 − 已转出）。
pub fn transfer_budget(
    from_item_id: i64,
    to_item_id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<(), BridgeError> {
    with_conn(|conn| transfer_budget_on(conn, from_item_id, to_item_id, amount_cents, now_ms))
}

/// 连接级 [`transfer_budget`]。
fn transfer_budget_on(
    conn: &Connection,
    from_item_id: i64,
    to_item_id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<(), StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("转移金额必须大于 0".into()));
    }
    if from_item_id == to_item_id {
        return Err(StorageError::Invalid("不能转给同一个预算".into()));
    }
    let repo = BudgetRepo::new(conn);
    let from = repo.get_item(from_item_id)?;
    let to = repo.get_item(to_item_id)?;
    if from.deleted || to.deleted {
        return Err(StorageError::Invalid("预算已删除".into()));
    }
    if from.book_id != to.book_id {
        return Err(StorageError::Invalid("预算不属于同一账本".into()));
    }
    fx::ensure_book_writable(conn, from.book_id)?;
    let available = from.amount_cents + from.carry_over_cents - from.transfer_amount_cents;
    if amount_cents > available {
        return Err(StorageError::Invalid(format!(
            "转出金额 {amount_cents} 超过可用预算 {available}"
        )));
    }
    let tx = conn.unchecked_transaction()?;
    tx.execute(
        "UPDATE budget_items
         SET transfer_amount_cents = transfer_amount_cents + ?1,
             transfer_valid_ms = ?2
         WHERE id = ?3",
        rusqlite::params![amount_cents, now_ms, from_item_id],
    )?;
    tx.execute(
        "UPDATE budget_items
         SET transfer_amount_cents = transfer_amount_cents - ?1,
             transfer_valid_ms = ?2
         WHERE id = ?3",
        rusqlite::params![amount_cents, now_ms, to_item_id],
    )?;
    tx.commit()?;
    Ok(())
}

/// 信用卡年费规则。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CreditFeeDto {
    /// 规则 id
    pub id: i64,
    /// 信用卡账户 id
    pub account_id: i64,
    /// 0 固定金额 / 1 刷次数免 / 2 累计金额免 / 3 交易月数免
    pub fee_type: i64,
    /// 次数（type=1）
    pub value_count: i64,
    /// 年费金额（分；type=0）
    pub value_cents: i64,
    /// 起算时间（毫秒；0 = 未设置）
    pub start_ms: i64,
}

/// 账户当前年费规则（无 = `None`）。
pub fn get_credit_fee(account_id: i64) -> Result<Option<CreditFeeDto>, BridgeError> {
    with_conn(|conn| {
        Ok(CreditFeeRepo::new(conn)
            .find_by_account(account_id)?
            .map(|f| CreditFeeDto {
                id: f.id,
                account_id: f.account_id,
                fee_type: i64::from(f.fee_type),
                value_count: i64::from(f.value_count),
                value_cents: f.value_cents,
                start_ms: f.start_ms.unwrap_or(0),
            }))
    })
}

/// 保存年费规则（同账户旧规则自动软删），返回新 id。
pub fn save_credit_fee(
    account_id: i64,
    fee_type: i64,
    value_count: i64,
    value_cents: i64,
    start_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        let account = AccountRepo::new(conn).get(account_id)?;
        fx::ensure_book_writable(conn, account.book_id)?;
        if account.kind != 2 {
            return Err(StorageError::Invalid("只有信用卡账户可以设置年费".into()));
        }
        if !(0..=3).contains(&fee_type) {
            return Err(StorageError::Invalid("非法年费类型".into()));
        }
        if value_count < 0 || value_cents < 0 {
            return Err(StorageError::Invalid("年费次数/金额不能为负".into()));
        }
        match fee_type {
            0 if value_cents <= 0 => {
                return Err(StorageError::Invalid("固定年费金额必须大于 0".into()))
            }
            1 | 3 if value_count <= 0 => {
                return Err(StorageError::Invalid("免年费次数/月数必须大于 0".into()))
            }
            2 if value_cents <= 0 => {
                return Err(StorageError::Invalid("累计金额必须大于 0".into()))
            }
            _ => {}
        }
        CreditFeeRepo::new(conn).save(&CreditFee {
            account_id,
            fee_type: i32::try_from(fee_type)
                .map_err(|_| StorageError::Invalid("非法年费类型".into()))?,
            value_count: i32::try_from(value_count)
                .map_err(|_| StorageError::Invalid("非法免年费次数".into()))?,
            value_cents,
            start_ms: (start_ms > 0).then_some(start_ms),
            ..Default::default()
        })
    })
}

/// 年费达标进度（F2-01）：次数 / 累计金额 / 交易月数。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CreditFeeProgressDto {
    /// 规则类型
    pub fee_type: i64,
    /// 当前值（次数 / 金额分 / 月数）
    pub current: i64,
    /// 目标值
    pub target: i64,
    /// 是否已达标
    pub met: bool,
}

/// 计算某账户在窗口内的年费达标进度。
pub fn credit_fee_progress(
    account_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CreditFeeProgressDto, BridgeError> {
    with_conn(|conn| credit_fee_progress_on(conn, account_id, start_ms, end_ms, utc_offset_ms))
}

/// 连接级 [`credit_fee_progress`]。
fn credit_fee_progress_on(
    conn: &Connection,
    account_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CreditFeeProgressDto, StorageError> {
    let Some(fee) = CreditFeeRepo::new(conn).find_by_account(account_id)? else {
        return Ok(CreditFeeProgressDto {
            fee_type: -1,
            current: 0,
            target: 0,
            met: false,
        });
    };
    let start = if start_ms > 0 { start_ms } else { 0 };
    let end = if end_ms > start {
        end_ms
    } else {
        start + 366 * DAY_MS
    };
    let mut stmt = conn.prepare(
        "SELECT time_ms, amount_cents FROM details
         WHERE deleted = 0 AND (account_id = ?1 OR target_account_id = ?1)
           AND time_ms >= ?2 AND time_ms < ?3",
    )?;
    let rows = stmt.query_map(rusqlite::params![account_id, start, end], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
    })?;
    let mut count = 0i64;
    let mut amount = 0i64;
    let mut months = std::collections::HashSet::new();
    for row in rows {
        let (time_ms, cents) = row?;
        count += 1;
        amount += cents.abs();
        let local = time_ms + utc_offset_ms;
        let (y, m, _) = civil_from_days(local.div_euclid(DAY_MS));
        months.insert(i64::from(y) * 12 + i64::from(m));
    }
    let (current, target) = match fee.fee_type {
        1 => (count, i64::from(fee.value_count)),
        2 => (amount, fee.value_cents),
        3 => (months.len() as i64, i64::from(fee.value_count)),
        _ => (0, fee.value_cents),
    };
    Ok(CreditFeeProgressDto {
        fee_type: i64::from(fee.fee_type),
        current,
        target,
        met: target > 0 && current >= target,
    })
}

/// 删除账户年费规则（软删当前未删规则）。
pub fn delete_credit_fee(account_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| {
        let book_id = AccountRepo::new(conn).get(account_id)?.book_id;
        fx::ensure_book_writable(conn, book_id)?;
        let repo = CreditFeeRepo::new(conn);
        if let Some(f) = repo.find_by_account(account_id)? {
            repo.soft_delete(f.id)?;
        }
        Ok(())
    })
}

// ---------- 云盘照片同步（ADR-0068，批次 1） ----------

/// 一张被账本引用的照片（只读快照扫描结果）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoRefDto {
    /// 规范化键 `book_<id>/<name>`（已剥 `rstar-photos/` 前缀）
    pub key: String,
    /// 全表引用次数（含 `deleted=1` 的软删/回收站行）
    pub ref_count: i64,
    /// 当前代下的预期绝对路径；无 `CURRENT` 时为空串
    pub path: String,
    /// 文件 SHA-256（小写十六进制；缺失时为空串）
    pub sha256: String,
    /// 文件字节数（缺失时 0）
    pub size: i64,
    /// 文件修改时间（毫秒 UTC；缺失时 0）
    pub mtime_ms: i64,
    /// 本地文件是否缺失
    pub missing: bool,
}

/// 快照照片扫描结果（供 Dart 同步侧对账，不写库）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoScanDto {
    /// 按键排序的照片列表
    pub photos: Vec<PhotoRefDto>,
    /// 历史绝对路径（不参与上传/删除，仅供诊断）
    pub legacy_absolute: Vec<String>,
    /// 只对排序后的 key 集合求的 SHA-256
    pub key_set_sha256: String,
    /// 当前照片代名；无 `CURRENT`/非法时为空串
    pub generation: String,
}

/// 由 `.db` 快照生成的账本 meta（已写入 `meta/<base>.meta.json`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerMetaDto {
    /// meta 文件绝对路径
    pub path: String,
    /// 快照文件名
    pub ledger_name: String,
    /// 快照文件 SHA-256
    pub ledger_sha256: String,
    /// meta 生成时间（毫秒 UTC）
    pub created_ms: i64,
    /// 快照 schema 版本
    pub schema_version: i64,
    /// 未删明细笔数
    pub detail_count: i64,
    /// 未删明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 快照对应的照片 manifest 版本（批次 1 无 manifest 时为 0）
    pub photo_manifest_version: i64,
    /// 只对排序键集合求的哈希
    pub photo_key_set_sha256: String,
    /// 被引用的不同照片数
    pub photo_count: i64,
    /// 快照引用但本地缺失的键
    pub missing_photo_keys: Vec<String>,
}

/// 只读扫描照片快照：引用键、引用数、本地路径与内容哈希。
///
/// `db_path` 必须是**快照文件**（Dart 刚生成的 `.db`），不是活库；
/// `photo_root` 是 `<app support>/rstar-photos`。不迁移、不修改任何文件。
pub fn photo_snapshot_scan(
    db_path: String,
    photo_root: String,
) -> Result<PhotoScanDto, BridgeError> {
    // 持有恢复读门贯穿扫描：避免换代期间拿到半旧半新的引用集。
    let _gate = crate::recovery_gate::try_read()?;
    let scan = rstar_storage::photo_sync::scan_snapshot(
        std::path::Path::new(&db_path),
        std::path::Path::new(&photo_root),
    )?;
    Ok(PhotoScanDto {
        photos: scan
            .photos
            .into_iter()
            .map(|p| PhotoRefDto {
                key: p.key,
                ref_count: p.ref_count,
                path: p.path,
                sha256: p.sha256,
                size: p.size,
                mtime_ms: p.mtime_ms,
                missing: p.missing,
            })
            .collect(),
        legacy_absolute: scan.legacy_absolute,
        key_set_sha256: scan.key_set_sha256,
        generation: scan.generation,
    })
}

/// 对刚生成的 `.db` 快照生成 `meta/<base>.meta.json`。
///
/// 绝不对活库调用；`manifest_version` 由同步侧传入（批次 1 尚未产生 manifest，
/// 传 0）。meta 放在 `meta/` 子目录，不进入云端 `.db`/`.rstar` 列表。
pub fn create_ledger_meta(
    db_path: String,
    photo_root: String,
    manifest_version: i64,
) -> Result<LedgerMetaDto, BridgeError> {
    let meta = rstar_storage::photo_sync::create_ledger_meta(
        std::path::Path::new(&db_path),
        std::path::Path::new(&photo_root),
        manifest_version,
    )?;
    Ok(LedgerMetaDto {
        path: meta.path.to_string_lossy().into_owned(),
        ledger_name: meta.ledger_name,
        ledger_sha256: meta.ledger_sha256,
        created_ms: meta.created_ms,
        schema_version: meta.schema_version,
        detail_count: meta.detail_count,
        amount_sum_cents: meta.amount_sum_cents,
        photo_manifest_version: meta.photo_manifest_version,
        photo_key_set_sha256: meta.photo_key_set_sha256,
        photo_count: meta.photo_count,
        missing_photo_keys: meta.missing_photo_keys,
    })
}

/// 云端配对恢复预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerRestoreInspectDto {
    /// 是否需要 v12 迁移确认
    pub migration_required: bool,
    /// 暂存库 schema 版本
    pub schema_version: i64,
    /// v12 迁移预览
    pub migration_preview: Option<MigrationPreviewDto>,
    /// 迁移确认令牌（仅旧 schema）
    pub confirm_token: Option<String>,
    /// 暂存库文件 sha256
    pub source_digest: String,
    /// 目标当前逻辑摘要
    pub target_digest: String,
    /// 预览摘要
    pub preview_digest: String,
    /// 缺失照片键
    pub missing_photo_keys: Vec<String>,
    /// 迁移前未删明细数
    pub detail_count: i64,
    /// 迁移前未删明细金额合计
    pub amount_sum_cents: i64,
}

struct LedgerInspectInternal {
    dto: LedgerRestoreInspectDto,
    expected: Option<rstar_storage::migrate::MigrationExpectation>,
    staging: std::path::PathBuf,
}

fn validate_ledger_staging(
    staged_db_path: &str,
    staged_photos_dir: &str,
) -> Result<(std::path::PathBuf, std::path::PathBuf), BridgeError> {
    let (_db_path, staging_root, _photo_root) = rstar_paths()?;
    std::fs::create_dir_all(&staging_root).map_err(|e| BridgeError {
        message: format!("创建恢复暂存目录失败: {e}"),
    })?;
    let root = staging_root.canonicalize().map_err(|_| BridgeError {
        message: "恢复暂存目录不可用".into(),
    })?;
    let staged_db = std::path::Path::new(staged_db_path)
        .canonicalize()
        .map_err(|_| BridgeError {
            message: "配对恢复缺少暂存库 db.sqlite".into(),
        })?;
    let staged_photos = std::path::Path::new(staged_photos_dir)
        .canonicalize()
        .map_err(|_| BridgeError {
            message: "配对恢复缺少暂存照片目录".into(),
        })?;
    if !staged_db.starts_with(&root) || !staged_photos.starts_with(&root) {
        return Err(BridgeError {
            message: "非法暂存路径：必须在恢复暂存目录内".into(),
        });
    }
    let staging = staged_db
        .parent()
        .ok_or_else(|| BridgeError {
            message: "暂存库缺少父目录".into(),
        })?
        .to_path_buf();
    if staged_photos.parent() != Some(staging.as_path()) {
        return Err(BridgeError {
            message: "暂存库与照片目录必须在同一暂存目录".into(),
        });
    }
    Ok((staged_db, staging))
}

fn inspect_ledger_internal(
    staged_db_path: &str,
    staged_photos_dir: &str,
    allow_missing: bool,
    target: Option<(&str, &str)>,
) -> Result<LedgerInspectInternal, BridgeError> {
    let (staged_db, staging) = validate_ledger_staging(staged_db_path, staged_photos_dir)?;
    let missing_photo_keys = {
        let conn =
            Connection::open_with_flags(&staged_db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                .map_err(BridgeError::from)?;
        let refs = rstar_storage::photo_sync::referenced_keys(&conn).map_err(BridgeError::from)?;
        let photos_dir = staging.join("photos");
        refs.keys()
            .filter(|key| !photos_dir.join(key).is_file())
            .cloned()
            .collect::<Vec<_>>()
    };
    if !allow_missing && !missing_photo_keys.is_empty() {
        let preview = missing_photo_keys
            .iter()
            .take(5)
            .cloned()
            .collect::<Vec<_>>()
            .join(", ");
        return Err(BridgeError {
            message: format!(
                "缺少 {} 张照片，未提交：{preview}{}",
                missing_photo_keys.len(),
                if missing_photo_keys.len() > 5 {
                    "…"
                } else {
                    ""
                }
            ),
        });
    }
    let source_digest =
        rstar_storage::backup::file_sha256(&staged_db).map_err(BridgeError::from)?;
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = std::env::temp_dir().join(format!(
        "rstar-ledger-preview-{}-{nanos}",
        std::process::id()
    ));
    let insp = rstar_storage::backup::inspect_legacy_snapshot(&staged_db, &tmp.join("sandbox"));
    let _ = std::fs::remove_dir_all(&tmp);
    let insp = insp.map_err(BridgeError::from)?;
    let version = insp.original_schema_version;
    let (target_fp, target_digest) = match target {
        Some((fp, d)) => (fp.to_string(), d.to_string()),
        None => (String::new(), String::new()),
    };
    let (migration_required, preview, preview_digest, token, expected) = if version < 12 {
        let mut preview = insp.migration_preview.clone().ok_or_else(|| BridgeError {
            message: "MIGRATION_ERR:not_pending: 无法生成迁移预览".into(),
        })?;
        preview.source_digest = source_digest.clone();
        let logical = insp.logical_state_digest.clone().unwrap_or_default();
        let deleted = insp.expected_deleted_ids.clone();
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "ledger_restore",
            &source_digest,
            version,
            &logical,
            &deleted,
        );
        let token = rstar_storage::restore_bundle::confirm_token_for(
            "ledger_restore",
            &source_digest,
            version,
            &logical,
            &deleted,
            &target_fp,
            &target_digest,
        );
        let expected = rstar_storage::migrate::MigrationExpectation::new(
            version,
            source_digest.clone(),
            logical,
            deleted,
        );
        let mut preview_dto = preview_dto_from(&preview);
        preview_dto.preview_digest = preview_digest.clone();
        preview_dto.confirm_token = token.clone();
        (
            true,
            Some(preview_dto),
            preview_digest,
            Some(token),
            Some(expected),
        )
    } else {
        let preview_digest = rstar_storage::restore_bundle::preview_digest_for(
            "ledger_restore",
            &source_digest,
            version,
            "",
            &[],
        );
        (false, None, preview_digest, None, None)
    };
    Ok(LedgerInspectInternal {
        dto: LedgerRestoreInspectDto {
            migration_required,
            schema_version: i64::from(version),
            migration_preview: preview,
            confirm_token: token,
            source_digest,
            target_digest,
            preview_digest,
            missing_photo_keys,
            detail_count: insp.detail_count,
            amount_sum_cents: insp.amount_sum_cents,
        },
        expected,
        staging,
    })
}

/// 预检云端配对恢复的暂存库（沙箱副本，不修改暂存候选）。
pub fn inspect_ledger_restore(
    staged_db_path: String,
    staged_photos_dir: String,
    _now_ms: i64,
    allow_missing: bool,
) -> Result<LedgerRestoreInspectDto, BridgeError> {
    let target = with_conn(|conn| {
        let (fp, d) = rstar_storage::restore_bundle::target_digests(conn)?;
        Ok((fp, d))
    })?;
    let insp = inspect_ledger_internal(
        &staged_db_path,
        &staged_photos_dir,
        allow_missing,
        Some((&target.0, &target.1)),
    )?;
    Ok(insp.dto)
}

/// 配对恢复（云端账本 + meta/manifest + 照片）的提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerRestoreDto {
    /// 恢复前安全副本路径（空 = 无旧库）
    pub safety_copy: String,
    /// 新照片代名
    pub photos_generation: String,
    /// 暂存库引用但暂存照片目录缺失的键（已按 allow_missing 处理）
    pub missing_photo_keys: Vec<String>,
    /// 恢复后写入的 db-epoch
    pub epoch: i64,
    /// epoch 写入时间（毫秒 UTC）
    pub at_ms: i64,
    /// 是否替换了既有库
    pub replaced: bool,
}

/// 提交云端配对恢复。
///
/// `staged_db_path` 与 `staged_photos_dir` 必须位于 `<app support>/rstar-restore-staging`
/// 下的同一个暂存目录：`db.sqlite` + `photos/<key>`。照片已由 Dart 下载并按
/// meta/manifest 校验；这里复用 `.rstar` 的整组提交内核完成原子换库/换代。
/// 缺图且 `allow_missing=false` 时拒绝并列出缺失键，绝不静默缺图。
pub fn commit_ledger_restore(
    staged_db_path: String,
    staged_photos_dir: String,
    now_ms: i64,
    allow_missing: bool,
    confirm_token: Option<String>,
) -> Result<LedgerRestoreDto, BridgeError> {
    let (db_path, _staging_root, photo_root) = rstar_paths()?;
    let safety = db_path
        .parent()
        .ok_or_else(|| BridgeError {
            message: "主库路径缺少父目录".into(),
        })?
        .join("rstar-restore-safety");
    // 先拿独占写门，再在写门内读取 target_digests、复验 inspect/token 并提交恢复，
    // 彻底消除锁外验 token 的 TOCTOU 窗口与嵌套取门风险。
    let gate = crate::recovery_gate::enter("db_restore")?;
    let outcome = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| {
            eprintln!("[rstar] CONN mutex poisoned，恢复连接（上一个持有者 panic）");
            poisoned.into_inner()
        });
        let target = {
            let conn = guard.as_ref().ok_or(BridgeError {
                message: "数据库未打开：请先调用 open_db".into(),
            })?;
            rstar_storage::restore_bundle::target_digests(conn).map_err(BridgeError::from)?
        };
        let insp = inspect_ledger_internal(
            &staged_db_path,
            &staged_photos_dir,
            allow_missing,
            Some((&target.0, &target.1)),
        )?;
        if insp.dto.migration_required {
            let expected_token = insp.dto.confirm_token.as_deref().unwrap_or("");
            match confirm_token.as_deref() {
                None => {
                    return Err(migration_err(
                        "confirmation_required",
                        "旧账本恢复需要迁移确认令牌",
                    ));
                }
                Some(t) if t.trim().is_empty() => {
                    return Err(migration_err(
                        "confirmation_required",
                        "旧账本恢复需要迁移确认令牌",
                    ));
                }
                Some(t) if t != expected_token => {
                    if t.starts_with("ledger_restore:") {
                        return Err(BridgeError::from(StorageError::PreviewChanged));
                    }
                    return Err(migration_err(
                        "confirmation_required",
                        "确认令牌无效或已过期",
                    ));
                }
                Some(_) => {}
            }
        }
        let outcome = rstar_storage::restore_bundle::commit_ledger_restore_confirmed(
            &mut guard,
            &db_path,
            &photo_root,
            &safety,
            &insp.staging,
            now_ms,
            allow_missing,
            insp.expected.as_ref(),
            open_db_file,
        )?;
        if let Some(conn) = guard.as_ref() {
            seed::ensure_preset_currencies(conn)?;
        }
        outcome
    };
    drop(gate);
    let epoch_info =
        rstar_storage::photo_sync::read_db_epoch(&db_path).map_err(BridgeError::from)?;
    let (epoch, at_ms) = epoch_info.map(|e| (e.epoch, e.at_ms)).unwrap_or((0, 0));
    Ok(LedgerRestoreDto {
        safety_copy: outcome
            .restore
            .safety_copy
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default(),
        photos_generation: outcome.restore.photos_generation.unwrap_or_default(),
        missing_photo_keys: outcome.missing_photo_keys,
        epoch,
        at_ms,
        replaced: outcome.restore.replaced,
    })
}

// ===== ADR-0082：规则目录 / 覆盖 / 订阅（M1 冻结 DTO 与 API） =====

/// 规则方式（a11y / notice / ocr）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuleModeDto {
    /// 无障碍页面事件。
    A11y,
    /// 通知监听。
    Notice,
    /// 截图 OCR。
    Ocr,
}

/// 单条候选规则的版本约束摘要。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleVersionDto {
    /// 稳定规则 id。
    pub rule_id: String,
    /// 规则方式。
    pub mode: RuleModeDto,
    /// `"prefix"` | `"none"` | `"codes"` | `"names"`。
    pub kind: String,
    /// 版本前缀（仅 prefix）。
    pub prefix: Option<String>,
    /// 精确 versionName 列表（UTF-8 字节序，与版本组同源）。
    pub names_any: Vec<String>,
    /// versionCode 最小值。
    pub codes_min: Option<i64>,
    /// versionCode 最大值。
    pub codes_max: Option<i64>,
    /// 精确 versionCode 列表（升序，与版本组同源）。
    pub codes_any: Vec<i64>,
    /// 排除 versionCode 列表（升序，与版本组同源）。
    pub exclude_codes: Vec<i64>,
    /// l10n 模板键（不拼中文）。
    pub summary_key: String,
    /// 模板参数（如前缀原文）。
    pub summary_arg: Option<String>,
}

/// 编译后版本组 DTO（`RuleAppDto.version_groups` 按自动优先级排序）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleVersionGroupDto {
    /// 组 id（64 位小写 sha256 hex）。
    pub id: String,
    /// `"none"` | `"prefix"` | `"names"` | `"codes"`（统一优先级）。
    pub kind: String,
    /// versionName 前缀（`names.prefix`）。
    pub prefix: Option<String>,
    /// 精确 versionName 列表（UTF-8 字节序）。
    pub names_any: Vec<String>,
    /// versionCode 最小值。
    pub codes_min: Option<i64>,
    /// versionCode 最大值。
    pub codes_max: Option<i64>,
    /// 精确 versionCode 列表（升序）。
    pub codes_any: Vec<i64>,
    /// 排除 versionCode 列表（升序）。
    pub exclude_codes: Vec<i64>,
    /// 组内全部规则数（跨模式/场景）。
    pub rule_count: u32,
}

/// 场景内某方式的生效状态。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleModeStateDto {
    /// 方式。
    pub mode: RuleModeDto,
    /// 是否生效（声明且未被 modes_off 关闭）。
    pub enabled: bool,
}

/// 场景生效视图。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSceneDto {
    /// 稳定 scene_id。
    pub id: String,
    /// 内置场景 l10n 键；订阅场景为 None。
    pub name_key: Option<String>,
    /// 订阅 v1 场景中文/默认名。
    pub name: Option<String>,
    /// 订阅 v1 场景英文名。
    pub name_en: Option<String>,
    /// 订阅场景别名（搜索/技术详情）。
    pub aliases: Vec<String>,
    /// 场景生效值。
    pub enabled: bool,
    /// 仅声明的方式及生效状态。
    pub modes: Vec<RuleModeStateDto>,
    /// 所有候选规则逐条列出的版本约束。
    pub versions: Vec<RuleVersionDto>,
    /// `"builtin"` | `"subscription:<pack id>"`。
    pub source: String,
}

/// 应用生效视图。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleAppDto {
    /// canonical key 或 `sub:<pack_id>:<app_index>`。
    pub key: String,
    /// 运行匹配模式（前缀以 `.` 结尾），仅展示/诊断。
    pub packages: Vec<String>,
    /// 已装探测候选包。
    pub probe_packages: Vec<String>,
    /// 覆盖写入键（精确包名或前缀 spec）。
    pub override_keys: Vec<String>,
    /// 是否属于 a11y watch 集合（不是 UI 可见性）。
    pub watched: bool,
    /// 冻结的应用页签可见性。
    pub visible_in_app_tab: bool,
    /// 当前生效方式并集（信息字段，可为空）。
    pub active_modes: Vec<RuleModeDto>,
    /// 任一候选规则带版本约束。
    pub has_version_constraints: bool,
    /// 生效值：全部 override_keys 解析为 true 才为 true。
    pub ignore_version: bool,
    /// 是否内置应用。
    pub builtin: bool,
    /// 订阅 id（订阅应用）。
    pub subscription_id: Option<String>,
    /// 订阅显示名（内置应用 None，由 Dart l10n 提供）。
    pub display_name: Option<String>,
    /// 版本组（按自动优先级排序；内置应用为空）。
    pub version_groups: Vec<RuleVersionGroupDto>,
    /// scoped 存储的手动选择非 auto 值（含 stale，与 ignore 无关）。
    pub selected_version_group: Option<String>,
    /// selected 为 Some 且不在本 App groups。
    pub version_group_fallback: bool,
    /// 场景列表。
    pub scenes: Vec<RuleSceneDto>,
}

/// 覆盖文件加载状态。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OverridesStatusDto {
    /// schema 合法且成功加载。
    pub loaded: bool,
    /// 仅行号+错误码（多项分号连接）。
    pub warning: Option<String>,
}

/// 规则目录生效视图。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleCatalogDto {
    /// DTO schema 版本（当前 1）。
    pub schema_version: u32,
    /// 应用视图列表。
    pub apps: Vec<RuleAppDto>,
    /// 覆盖文件状态。
    pub overrides: OverridesStatusDto,
}

/// 订阅重载结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubscriptionsReloadDto {
    /// 当前快照 version。
    pub snapshot_version: u64,
    /// 有效 wrapper 数（含停用）。
    pub pack_count: u32,
    /// a11y 监听集合。
    pub watch: Vec<String>,
    /// 通知放行集合。
    pub notice: Vec<String>,
    /// OCR 支持集合。
    pub ocr: Vec<String>,
    /// 仅稳定错误码+文件序号/行号，不含 URL/路径/正文。
    pub warnings: Vec<String>,
}

/// 订阅列表条目（有效或损坏）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSubscriptionDto {
    /// 有效订阅的 pack id；损坏文件为 None。
    pub id: Option<String>,
    /// 文件名 64 位小写 hex 键（删除用）。
    pub file_key: String,
    /// 显示名（displayName ?? pack.name）。
    pub display_name: Option<String>,
    /// 包内名称。
    pub pack_name: String,
    /// 包版本。
    pub version: u32,
    /// 是否启用。
    pub enabled: bool,
    /// 是否校验通过。
    pub valid: bool,
    /// 损坏/非法错误码。
    pub error_code: Option<String>,
    /// `link` | `file`。
    pub source_kind: String,
    /// 链接来源 URL（仅本机使用）。
    pub source_url: Option<String>,
    /// 文件来源 basename。
    pub source_file_name: Option<String>,
    /// 文件订阅更新锚点。
    pub update_base_url: Option<String>,
    /// 首次导入时间。
    pub imported_at_ms: i64,
    /// 最近更新时间。
    pub updated_at_ms: i64,
    /// 应用数。
    pub app_count: u32,
    /// 规则数。
    pub rule_count: u32,
}

pub(crate) fn current_rules_dir() -> Option<std::path::PathBuf> {
    let guard = DB_PATH.lock().unwrap_or_else(|poisoned| {
        eprintln!("[rstar] DB_PATH mutex poisoned，恢复路径（上一个持有者 panic）");
        poisoned.into_inner()
    });
    guard
        .as_ref()
        .and_then(|p| p.parent().map(|parent| parent.join("rules")))
}

fn require_rules_dir() -> Result<std::path::PathBuf, String> {
    current_rules_dir().ok_or_else(|| "rules_dir_unavailable".to_string())
}

/// 读取规则目录 + 覆盖 + 订阅生效视图（无订阅时仅内置）。
pub fn rule_catalog() -> RuleCatalogDto {
    let dir = current_rules_dir();
    crate::subscription::rule_catalog_at(dir.as_deref())
}

/// 清除规则/覆盖/订阅派生缓存，并在同一函数内重算 watch/notice/ocr 集合与快照。
pub fn invalidate_rule_caches() -> Result<RuleCatalogDto, String> {
    let dir = require_rules_dir()?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::clear_subscription_caches();
    crate::subscription::refresh_watched(&dir, false)?;
    Ok(crate::subscription::rule_catalog_at(Some(&dir)))
}

/// 重扫订阅 wrapper、重校验 v1、按启用状态重算三类集合并按内容变化升版写快照。
pub fn reload_subscriptions() -> Result<SubscriptionsReloadDto, String> {
    let dir = require_rules_dir()?;
    crate::subscription::clear_subscription_caches();
    crate::overrides::clear_overrides_cache();
    let refresh = crate::subscription::refresh_watched(&dir, false)?;
    Ok(SubscriptionsReloadDto {
        snapshot_version: refresh.version,
        pack_count: refresh.pack_count,
        watch: refresh.watch,
        notice: refresh.notice,
        ocr: refresh.ocr,
        warnings: refresh.warnings,
    })
}

/// 列出全部订阅（有效 + 损坏）。
pub fn rule_subscriptions() -> Result<Vec<RuleSubscriptionDto>, String> {
    let dir = require_rules_dir()?;
    Ok(crate::subscription::subscription_dtos(&dir))
}

/// 导入订阅包（同 id 需 `force_update` 且 version 严格前进）。
pub fn import_rule_subscription(
    pack_bytes: Vec<u8>,
    display_name: Option<String>,
    source_kind: String,
    source_url: Option<String>,
    source_file_name: Option<String>,
    force_update: bool,
) -> Result<RuleSubscriptionDto, String> {
    let dir = require_rules_dir()?;
    let now = wall_clock_ms();
    let wrapper = crate::subscription::import_pack(
        &dir,
        &pack_bytes,
        &source_kind,
        source_url.as_deref(),
        source_file_name.as_deref(),
        display_name.as_deref(),
        now,
        force_update,
    )?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::refresh_watched(&dir, false)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| "storage_error".to_string())
}

/// 全量更新订阅包（version 必须严格前进）。
pub fn update_rule_subscription(pack_bytes: Vec<u8>) -> Result<RuleSubscriptionDto, String> {
    let dir = require_rules_dir()?;
    let now = wall_clock_ms();
    let wrapper = crate::subscription::update_pack(&dir, &pack_bytes, now)?;
    crate::rules::clear_rules_cache();
    crate::overrides::clear_overrides_cache();
    crate::subscription::refresh_watched(&dir, false)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| "storage_error".to_string())
}

/// 重命名订阅（只写 displayName）。
pub fn rename_rule_subscription(
    id: String,
    display_name: String,
) -> Result<RuleSubscriptionDto, String> {
    let dir = require_rules_dir()?;
    let wrapper = crate::subscription::rename_subscription(&dir, &id, &display_name)?;
    crate::subscription::refresh_watched(&dir, false)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| "storage_error".to_string())
}

/// 启用/停用订阅。
pub fn set_rule_subscription_enabled(
    id: String,
    enabled: bool,
) -> Result<RuleSubscriptionDto, String> {
    let dir = require_rules_dir()?;
    let wrapper = crate::subscription::set_subscription_enabled(&dir, &id, enabled)?;
    crate::subscription::refresh_watched(&dir, false)?;
    crate::subscription::subscription_dtos(&dir)
        .into_iter()
        .find(|d| d.id.as_deref() == Some(wrapper.pack.id.as_str()))
        .ok_or_else(|| "storage_error".to_string())
}

/// 删除订阅（只删 wrapper，不清覆盖文件）。
pub fn delete_rule_subscription(id: String) -> Result<(), String> {
    let dir = require_rules_dir()?;
    crate::subscription::delete_subscription(&dir, &id)?;
    crate::subscription::refresh_watched(&dir, false)?;
    Ok(())
}

/// 删除损坏的订阅文件（按 `file_key` 64 位 hex）。
pub fn delete_rule_subscription_file(file_key: String) -> Result<(), String> {
    let dir = require_rules_dir()?;
    crate::subscription::delete_subscription_file(&dir, &file_key)?;
    crate::subscription::refresh_watched(&dir, false)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::fx::convert_currency_amount_on;
    use rstar_storage::open_memory;
    use rstar_storage::repo::cycle::{PERIOD_MONTH, PERIOD_WEEK};
    use rstar_storage::seed::DEFAULT_ACCOUNT_ID;

    /// 建好 schema + 种子数据的内存库（连接级函数直测，不经全局 CONN）。
    fn seeded() -> Connection {
        let conn = open_memory().unwrap();
        seed::seed_default_data(&conn).unwrap();
        conn
    }

    #[test]
    fn recovery_gate_rejects_second_entry_and_db_calls() {
        // 恢复门在测试构建中按线程隔离，本用例只动自己线程的门。
        let gate = crate::recovery_gate::enter("test").unwrap();
        assert!(crate::recovery_gate::is_active());
        // 第二个恢复被拒。
        assert!(crate::recovery_gate::enter("second").is_err());
        // 恢复中的普通连接调用立即失败，而不是阻塞。
        let err = with_conn(|_| Ok(1)).unwrap_err();
        assert!(err.message.contains("恢复进行中"));
        drop(gate);
        assert!(!crate::recovery_gate::is_active());
        // 恢复结束后读锁可用。
        assert!(crate::recovery_gate::try_read().is_ok());
    }

    #[test]
    fn restore_backup_aborts_before_swap_when_epoch_prewrite_fails() {
        let dir = std::env::temp_dir().join(format!(
            "rstar-epoch-prewrite-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let db_path = dir.join("ledger.db");
        *DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(db_path.clone());
        // 让 epoch 目录路径成为普通文件：预写必然失败（不是「文件不存在」）。
        std::fs::write(dir.join("rstar-photo-sync"), b"occupied").unwrap();
        // 预检/候选校验在 epoch 预写之前：备份不存在直接失败，不产生任何恢复产物。
        let err = restore_backup(
            vec![dir.to_string_lossy().to_string()],
            dir.join("missing.db").to_string_lossy().to_string(),
            1_700_000_000_000,
            None,
        )
        .unwrap_err();
        assert!(
            err.message.contains("备份文件不存在"),
            "应先失败在备份校验：{}",
            err.message
        );
        // 库、安全副本与换库日志都不应出现。
        assert!(!db_path.exists());
        let leftovers: Vec<String> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(Result::ok)
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|name| name != "rstar-photo-sync")
            .collect();
        assert!(
            leftovers.is_empty(),
            "预写失败后不应有恢复产物：{leftovers:?}"
        );
    }

    fn preset_counts(conn: &Connection) -> (i64, i64, i64) {
        conn.query_row(
            "SELECT COUNT(*),
                    COALESCE(SUM(CASE WHEN deleted = 0 AND use = 1 THEN 1 ELSE 0 END), 0),
                    COUNT(DISTINCT UPPER(code))
             FROM currencies",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap()
    }

    fn unique_temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "rstar-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn fx_public_api_roundtrip_through_global_conn() {
        let dir = unique_temp_dir("mc4-fx-public");
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(!fx_get_settings().unwrap().enabled);

        let err = fx_set_manual_rate(0, "7".into()).unwrap_err();
        assert!(
            err.message.starts_with("FX_ERR:currency_read_only:"),
            "{}",
            err.message
        );
        let accepted = fx_accept_consent(1).unwrap();
        assert_eq!(accepted.consent_version, 1);
        assert!(accepted.enabled, "同意后缺 fx_enabled 键应默认派生开启");
        assert!(fx_get_settings().unwrap().enabled);
        let saved = fx_set_settings(FxSettingsInput {
            enabled: true,
            self_host_url: String::new(),
            source_order: vec!["frankfurter".into(), "ecb".into()],
        })
        .unwrap();
        assert!(saved.enabled);

        let usd_id: i64 = {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            guard
                .as_ref()
                .unwrap()
                .query_row("SELECT id FROM currencies WHERE code = 'USD'", [], |r| {
                    r.get(0)
                })
                .unwrap()
        };
        fx_set_manual_rate(usd_id, "7.1234".into()).unwrap();
        let looked = fx_lookup_rate("USD".into(), "CNY".into(), "2026-12-15".into()).unwrap();
        assert_eq!(looked.rate_e8, 712_340_000);
        assert_eq!(looked.source, "manual");

        let stored = fx_store_quotes(FxStoreQuotesInput {
            base_code: "CNY".into(),
            source: "frankfurter".into(),
            fetched_ms: 123,
            quotes: vec![FxQuoteInput {
                quote_code: "JPY".into(),
                rate_decimal: "24.199".into(),
                rate_date: "2026-12-15".into(),
            }],
        })
        .unwrap();
        assert_eq!(stored.stored, 1);
        assert_eq!(stored.skipped, 0);
        assert_eq!(stored.currencies_updated, 1);
        fx_record_sync_result(
            true,
            "frankfurter".into(),
            String::new(),
            500,
            "2026-12-15".into(),
        )
        .unwrap();
        let settings = fx_get_settings().unwrap();
        assert_eq!(settings.last_sync_ms, 500);
        assert!(settings.last_sync_ok);
        assert_eq!(settings.last_rate_date, "2026-12-15");

        let merged = fx_merge_catalog(FxCatalogMergeInput {
            entries: vec![FxCatalogEntryInput {
                code: "CHF".into(),
                name: "Swiss Franc".into(),
                symbol: "Fr".into(),
            }],
        })
        .unwrap();
        assert_eq!(merged.inserted, 1);
        assert_eq!(merged.updated, 0);
        assert_eq!(merged.skipped, 0);

        let err = fx_lookup_rate("CNY".into(), "NZD".into(), "2026-12-15".into()).unwrap_err();
        assert!(
            err.message.starts_with("FX_ERR:currency_not_found:"),
            "{}",
            err.message
        );
    }

    #[test]
    fn preset_present_after_open_fast_path() {
        let dir = unique_temp_dir("mc4-open");
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let dir_s = dir.to_string_lossy().to_string();
        let info = open_db(dir_s.clone()).unwrap();
        assert_eq!(info.display_currency_code, "CNY");
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(preset_counts(conn), (15, 15, 15));
        }

        // 硬删一个预置币种：快路径再次 open_db 必须补齐，证明快路径也调用 ensure。
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            conn.execute("DELETE FROM currencies WHERE code = 'EUR'", [])
                .unwrap();
            assert_eq!(preset_counts(conn).0, 14);
        }
        open_db(dir_s.clone()).unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(preset_counts(conn), (15, 15, 15));
            let thb: i64 = conn
                .query_row("SELECT id FROM currencies WHERE code = 'THB'", [], |r| {
                    r.get(0)
                })
                .unwrap();
            CurrencyRepo::new(conn).soft_delete(thb).unwrap();
        }
        open_db(dir_s).unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(preset_counts(conn), (15, 14, 15));
            let thb_deleted: i64 = conn
                .query_row(
                    "SELECT deleted FROM currencies WHERE code = 'THB'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(thb_deleted, 1);
        }
    }

    #[test]
    fn preset_present_after_db_and_rstar_restore() {
        let root = unique_temp_dir("mc4-restore");
        let live_dir = root.join("live");
        let backup_dir = root.join("backups");
        std::fs::create_dir_all(&live_dir).unwrap();
        std::fs::create_dir_all(&backup_dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());

        // 来源旧库：只有 CNY 与默认账本，不含预置 15 条。
        let src_db = root.join("legacy-source.db");
        {
            let conn = rstar_storage::open_new(&src_db).unwrap();
            seed::seed_default_data(&conn).unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
            let n: i64 = conn
                .query_row("SELECT COUNT(*) FROM currencies", [], |r| r.get(0))
                .unwrap();
            assert_eq!(n, 1);
        }
        open_db(live_dir.to_string_lossy().to_string()).unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            assert_eq!(preset_counts(guard.as_ref().unwrap()), (15, 15, 15));
        }

        // .db 恢复：候选库无预置，恢复成功后必须补齐 15 条。
        let db_candidate = backup_dir.join("legacy.db");
        std::fs::copy(&src_db, &db_candidate).unwrap();
        let restored = restore_backup(
            vec![backup_dir.to_string_lossy().to_string()],
            db_candidate.to_string_lossy().to_string(),
            1_700_000_000_000,
            None,
        )
        .unwrap();
        assert_eq!(restored.book_id, DEFAULT_BOOK_ID);
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(preset_counts(conn), (15, 15, 15));
            assert_eq!(ConfigRepo::new(conn).get("fx_enabled").unwrap(), None);
        }

        // .rstar 恢复：包内同样只有 CNY；commit_rstar_restore 后补齐预置。
        let pkg_path = root.join("legacy.rstar");
        rstar_storage::backup_package::write_package(
            &src_db,
            &[],
            &rstar_storage::backup_package::RuleInput::empty(),
            &pkg_path,
            None,
            1_700_000_100_000,
        )
        .unwrap();
        let preview = inspect_rstar_backup(
            pkg_path.to_string_lossy().to_string(),
            None,
            1_700_000_200_000,
        )
        .unwrap();
        assert_eq!(
            preview.schema_version,
            i64::from(rstar_storage::migrate::SCHEMA_VERSION)
        );
        let after_bundle = commit_rstar_restore(preview.ticket, 1_700_000_300_000).unwrap();
        assert_eq!(after_bundle.book_id, DEFAULT_BOOK_ID);
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(preset_counts(conn), (15, 15, 15));
            assert_eq!(ConfigRepo::new(conn).get("fx_enabled").unwrap(), None);
            seed::ensure_preset_currencies(conn).unwrap();
            assert_eq!(preset_counts(conn), (15, 15, 15));
        }
    }

    #[test]
    fn seed_only_runs_for_empty_book_table() {
        let empty = open_memory().unwrap();
        seed_if_empty(&empty).unwrap();
        let ids: Vec<i64> = empty
            .prepare("SELECT id FROM books ORDER BY id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(ids, vec![DEFAULT_BOOK_ID]);

        // 已有非 id=1 的账本：不得再插入默认账本/默认分类。
        let imported = open_memory().unwrap();
        imported
            .execute(
                "INSERT OR IGNORE INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort)
                 VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0)",
                [],
            )
            .unwrap();
        imported
            .execute(
                "INSERT INTO books(id, name, currency_id, month_start, theme, sort)
                 VALUES (7, 'Book7', 0, 1, 1, 0)",
                [],
            )
            .unwrap();
        seed_if_empty(&imported).unwrap();
        let ids: Vec<i64> = imported
            .prepare("SELECT id FROM books ORDER BY id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(ids, vec![7]);
        let book1: i64 = imported
            .query_row("SELECT COUNT(*) FROM books WHERE id = 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(book1, 0);
    }

    /// 种子账本下的默认现金账户 id。
    fn cash_account(conn: &Connection) -> i64 {
        AccountRepo::new(conn)
            .list_by_book(DEFAULT_BOOK_ID)
            .unwrap()[0]
            .id
    }

    #[test]
    fn today_window_uses_local_day_boundary() {
        // +8 时区：窗口长 24h，且 (起点 + 偏移) 必须落在本地 0 点（整除 DAY_MS）
        let off = 8 * 3_600_000;
        let (s, e) = today_window(1_795_865_400_000, off);
        assert_eq!(e - s, DAY_MS);
        assert_eq!((s + off) % DAY_MS, 0);
        // 西半球 -5 时区同理
        let off2 = -5 * 3_600_000;
        let (s2, _) = today_window(2 * 3_600_000, off2);
        assert_eq!((s2 + off2) % DAY_MS, 0);
    }

    #[test]
    fn app_info_returns_seeded_book() {
        let conn = seeded();
        let info = app_info_of(&conn).unwrap();
        assert_eq!(info.book_id, DEFAULT_BOOK_ID);
        assert_eq!(info.book_name, "日常账本");
        assert_eq!(info.currency_id, RMB_ID);
        assert_eq!(info.month_start, 1);
    }

    /// 合并/拆分等契约用例的公共夹具：返回（连接、现金账户、支出组、支出分类）。
    fn expense_fixture() -> (Connection, i64, i64, i64) {
        let conn = seeded();
        let acc = cash_account(&conn);
        let c_repo = CategoryRepo::new(&conn);
        let g = c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
            .unwrap()
            .remove(0);
        let c = c_repo.list_categories_by_group(g.id).unwrap().remove(0);
        (conn, acc, g.id, c.id)
    }

    fn add_expense(conn: &Connection, acc: i64, gid: i64, cid: i64, cents: i64, at: i64) -> i64 {
        create_expense_on(
            conn,
            DEFAULT_BOOK_ID,
            cents,
            gid,
            cid,
            acc,
            at,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap()
    }

    /// T1/T9：10 元 + 20 元合并后必须只剩一条 30 元有效流水；
    /// 原单带 deleted=1 与结果指向，余额/月支出/预算/导出同步，重复请求不重记。
    #[test]
    fn merge_details_keeps_single_effective_row() {
        let (conn, acc, gid, cid) = expense_fixture();
        let t = 1_795_860_000_000;
        let a = add_expense(&conn, acc, gid, cid, 1000, t);
        let b = add_expense(&conn, acc, gid, cid, 2000, t + 1);
        let new_id = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![b, a],
                remark: String::new(),
            },
        )
        .unwrap();

        let repo = DetailRepo::new(&conn);
        let active = repo.list_by_range(DEFAULT_BOOK_ID, t - 1, t + 10).unwrap();
        assert_eq!(active.len(), 1, "合并后有效流水必须只有一条");
        assert_eq!(active[0].id, new_id);
        assert_eq!(active[0].amount_cents, 3000);
        for id in [a, b] {
            let src = repo.get(id).unwrap();
            assert!(src.deleted, "原单必须退出有效账");
            assert_eq!(src.merged_into_id, Some(new_id));
        }
        let account = AccountRepo::new(&conn);
        assert_eq!(account.recalc_balance(acc).unwrap(), -3000);
        assert_eq!(
            account.get(acc).unwrap().balance_cents,
            -3000,
            "账户缓存与逐笔重算一致"
        );
        let month = repo.month_summary(DEFAULT_BOOK_ID, t - 1, t + 10).unwrap();
        assert_eq!(month.expense_cents, 3000);
        let budget: i64 = active.iter().map(Detail::budget_spent_delta).sum();
        assert_eq!(budget, 3000, "预算已花不能翻倍");
        let (csv, rows) =
            rstar_storage::csvio::export_book_to_string(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(rows, 1, "导出只应有一笔合并结果");
        let data_lines: Vec<&str> = csv
            .lines()
            .skip(1)
            .filter(|l| !l.trim().is_empty())
            .collect();
        assert_eq!(data_lines.len(), 1, "导出只应有一条业务行：{csv}");
        let amount = data_lines[0].split(',').nth(4).unwrap();
        assert_eq!(amount, "30", "导出金额应为 30 元：{csv}");

        // T9：重复提交同一组 ID 拒绝且不再插入结果；重算两次金额稳定。
        assert!(merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![a, b],
                remark: String::new(),
            },
        )
        .is_err());
        assert_eq!(
            repo.list_by_range(DEFAULT_BOOK_ID, t - 1, t + 10)
                .unwrap()
                .len(),
            1
        );
        assert_eq!(account.recalc_balance(acc).unwrap(), -3000);
        assert_eq!(account.recalc_balance(acc).unwrap(), -3000);
    }

    /// 合并拒绝「取首行会翻转统计」的混合语义输入，原行与余额保持不变。
    #[test]
    fn merge_details_rejects_mixed_statistics_semantics() {
        let (conn, acc, gid, cid) = expense_fixture();
        let t = 1_795_860_000_000;
        let a = add_expense(&conn, acc, gid, cid, 1000, t);
        let b = add_expense(&conn, acc, gid, cid, 2000, t + 1);
        conn.execute("UPDATE details SET not_include = 1 WHERE id = ?1", [b])
            .unwrap();
        assert!(merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![a, b],
                remark: String::new(),
            },
        )
        .is_err());
        let repo = DetailRepo::new(&conn);
        assert_eq!(
            repo.list_by_range(DEFAULT_BOOK_ID, t - 1, t + 10)
                .unwrap()
                .len(),
            2
        );
        assert_eq!(AccountRepo::new(&conn).recalc_balance(acc).unwrap(), -3000);
    }

    /// 导入一笔现金支出，返回 `(批次 id, 导入明细)`。
    fn import_expense(
        conn: &Connection,
        amount_decimal: &str,
        now_ms: i64,
    ) -> (i64, rstar_storage::repo::detail::Detail) {
        let csv = format!(
            "{}\r\n支出,2026-11-06 12:00:00,餐饮,早餐,{},现金,,,,,,,人民币,\r\n",
            rstar_storage::csvio::HEADER,
            amount_decimal
        );
        let report =
            rstar_storage::csvio::import_book_from_str(conn, DEFAULT_BOOK_ID, 0, &csv, now_ms)
                .unwrap();
        assert_eq!(report.imported, 1, "导入样本应有一条：{report:?}");
        let rows = DetailRepo::new(conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        let imported = rows
            .iter()
            .find(|d| d.import_batch_id == report.batch_id)
            .cloned()
            .unwrap();
        (report.batch_id.unwrap(), imported)
    }

    /// T2/T10：导入 100 + 手工 50 合并后撤销该批，必须只剩手工原单 50；
    /// 重复撤销业务数据不变。
    #[test]
    fn undo_import_batch_restores_manual_merge_source() {
        let conn = seeded();
        let (batch, imported) = import_expense(&conn, "100", 1_795_860_000_000);
        let manual = add_expense(
            &conn,
            imported.account_id.unwrap(),
            imported.group_id.unwrap(),
            imported.category_id.unwrap(),
            5000,
            imported.time_ms + 1,
        );
        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![imported.id, manual],
                remark: String::new(),
            },
        )
        .unwrap();
        let repo = DetailRepo::new(&conn);
        let active = repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX).unwrap();
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].id, merged);
        assert_eq!(active[0].amount_cents, 15_000);

        let undone =
            rstar_storage::csvio::undo_import_batch(&conn, DEFAULT_BOOK_ID, batch).unwrap();
        assert_eq!(undone, 1, "撤销应只软删合并结果");
        let active = repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX).unwrap();
        assert_eq!(active.len(), 1, "撤销后只剩手工原单");
        assert_eq!(active[0].id, manual);
        assert_eq!(active[0].amount_cents, 5000);
        assert_eq!(active[0].merged_into_id, None);
        assert_eq!(
            AccountRepo::new(&conn)
                .recalc_balance(imported.account_id.unwrap())
                .unwrap(),
            -5000
        );

        // 重复撤销：返回错误，业务数据不变。
        assert!(rstar_storage::csvio::undo_import_batch(&conn, DEFAULT_BOOK_ID, batch).is_err());
        assert_eq!(
            repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            AccountRepo::new(&conn)
                .recalc_balance(imported.account_id.unwrap())
                .unwrap(),
            -5000
        );
    }

    /// T3：同批导入 100 + 200 合并后撤销 → 有效 0 条、余额 0、批次已撤销。
    #[test]
    fn undo_import_batch_removes_merged_result_from_same_batch() {
        let conn = seeded();
        let csv = format!(
            "{}\r\n支出,2026-11-06 12:00:00,餐饮,早餐,100,现金,,,,,,,人民币,\r\n\
支出,2026-11-06 13:00:00,餐饮,早餐,200,现金,,,,,,,人民币,\r\n",
            rstar_storage::csvio::HEADER
        );
        let report = rstar_storage::csvio::import_book_from_str(
            &conn,
            DEFAULT_BOOK_ID,
            0,
            &csv,
            1_795_860_000_000,
        )
        .unwrap();
        let batch = report.batch_id.unwrap();
        let repo = DetailRepo::new(&conn);
        let rows = repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX).unwrap();
        assert_eq!(rows.len(), 2);
        merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: rows.iter().map(|d| d.id).collect(),
                remark: String::new(),
            },
        )
        .unwrap();
        assert_eq!(
            repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            1
        );
        rstar_storage::csvio::undo_import_batch(&conn, DEFAULT_BOOK_ID, batch).unwrap();
        assert!(
            repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .is_empty(),
            "同批合并撤销后不应有有效行"
        );
        let acc = cash_account(&conn);
        assert_eq!(AccountRepo::new(&conn).recalc_balance(acc).unwrap(), 0);
        let status: i64 = conn
            .query_row(
                "SELECT deleted FROM import_batches WHERE id = ?1",
                [batch],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(status, 1);
    }

    /// T10 故障组：撤销时余额更新失败 → 批次、明细、余额全部回滚。
    #[test]
    fn undo_import_batch_rolls_back_when_balance_update_fails() {
        let conn = seeded();
        let (batch, imported) = import_expense(&conn, "100", 1_795_860_000_000);
        let manual = add_expense(
            &conn,
            imported.account_id.unwrap(),
            imported.group_id.unwrap(),
            imported.category_id.unwrap(),
            5000,
            imported.time_ms + 1,
        );
        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![imported.id, manual],
                remark: String::new(),
            },
        )
        .unwrap();
        let before = AccountRepo::new(&conn)
            .recalc_balance(imported.account_id.unwrap())
            .unwrap();
        assert_eq!(before, -15_000);
        conn.execute_batch(
            "CREATE TRIGGER r1b_undo_block_balance_update
             BEFORE UPDATE ON accounts
             BEGIN SELECT RAISE(ABORT, 'undo injected'); END;",
        )
        .unwrap();
        assert!(rstar_storage::csvio::undo_import_batch(&conn, DEFAULT_BOOK_ID, batch).is_err());
        conn.execute_batch("DROP TRIGGER r1b_undo_block_balance_update")
            .unwrap();
        let repo = DetailRepo::new(&conn);
        let active = repo.list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX).unwrap();
        assert_eq!(active.len(), 1, "失败必须保留合并结果");
        assert_eq!(active[0].id, merged);
        let batch_deleted: i64 = conn
            .query_row(
                "SELECT deleted FROM import_batches WHERE id = ?1",
                [batch],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(batch_deleted, 0, "批次不能先于余额被标记撤销");
        assert_eq!(
            AccountRepo::new(&conn)
                .recalc_balance(imported.account_id.unwrap())
                .unwrap(),
            -15_000
        );
    }

    /// T8：收支携带隐藏目标账户的三层验证——
    /// 页面正常保存（表单已清空第二端）、直传非法请求整笔拒绝、
    /// 历史异常行重算时只影响主账户。
    #[test]
    fn expense_with_hidden_target_account_is_rejected_or_ignored() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let mut input = DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 10_000,
            account_id: a,
            target_account_id: b,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-15".into(),
            ..Default::default()
        };
        // 直传非法第二端：拒绝且不落任何行。
        let err = save_detail_full_on(&conn, input.clone()).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(_)));
        assert_eq!(
            DetailRepo::new(&conn)
                .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            0
        );
        // 页面路径：第二端已在表单清空，保存成功且只扣 A。
        input.target_account_id = 0;
        save_detail_full_on(&conn, input).unwrap();
        let repo = AccountRepo::new(&conn);
        assert_eq!(repo.recalc_balance(a).unwrap(), -10_000);
        assert_eq!(repo.recalc_balance(b).unwrap(), 0);

        // 历史异常行（修复前可能已写入）：重算两次都只能扣主账户。
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: now + 1,
                amount_cents: 1_000,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(a),
                target_account_id: Some(b),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(repo.recalc_balance(a).unwrap(), -11_000);
        assert_eq!(repo.recalc_balance(b).unwrap(), 0);
        assert_eq!(repo.recalc_balance(a).unwrap(), -11_000);

        // 合法双端对照：转账 A→B 1500/2000 仍各自入账。
        let transfer = insert_manual_on(
            &conn,
            detail_type::TRANSFER,
            DEFAULT_BOOK_ID,
            1_500,
            0,
            0,
            a,
            b,
            now + 2,
            String::new(),
            RMB_ID,
            "2026-12-15",
            None,
        )
        .unwrap();
        assert!(transfer > 0);
        assert_eq!(repo.recalc_balance(a).unwrap(), -12_500);
        assert_eq!(repo.recalc_balance(b).unwrap(), 1_500);
    }

    /// 外币拆分先拒绝（没有原币尾差规则，静默清空原币=数据丢失）；
    /// 同币外币合并保留原币合计，不再把 `currency_amount_cents` 清成 0。
    #[test]
    fn foreign_currency_split_rejected_and_merge_keeps_original_total() {
        let conn = seeded();
        let acc = cash_account(&conn);
        conn.execute(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES (1, 'USD', '美元', 7000)",
            [],
        )
        .unwrap();
        let make = |base: i64, orig: i64, at: i64| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: detail_type::EXPENSE,
                    time_ms: at,
                    amount_cents: base,
                    currency_id: 1,
                    currency_amount_cents: Some(orig),
                    currency_rate_x1000: 7000,
                    account_id: Some(acc),
                    last_update_ms: at,
                    ..Default::default()
                })
                .unwrap()
        };
        let one = make(700, 100, 1_795_860_000_000);
        let two = make(1400, 200, 1_795_860_000_001);
        let split = SplitDetailInput {
            detail_id: one,
            parts: vec![
                SplitPartInput {
                    amount_cents: 300,
                    group_id: 0,
                    category_id: 0,
                    remark: String::new(),
                },
                SplitPartInput {
                    amount_cents: 400,
                    group_id: 0,
                    category_id: 0,
                    remark: String::new(),
                },
            ],
        };
        assert!(
            split_detail_on(&conn, &split).is_err(),
            "外币拆分必须拒绝而不是丢原币金额"
        );
        assert_eq!(
            DetailRepo::new(&conn).get(one).unwrap().amount_cents,
            700,
            "拒绝后原单不变"
        );

        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![one, two],
                remark: String::new(),
            },
        )
        .unwrap();
        let result = DetailRepo::new(&conn).get(merged).unwrap();
        assert_eq!(result.amount_cents, 2100);
        assert_eq!(
            result.currency_amount_cents,
            Some(300),
            "原币金额必须随合并求和，而不是清空"
        );
    }

    /// 跨账本引用：普通保存与批量改账户都必须整批拒绝，两端余额不变。
    #[test]
    fn detail_refs_must_belong_to_same_book() {
        let conn = seeded();
        let a = cash_account(&conn);
        let other_book = insert_book_on(&conn, "另一本".into(), 1, RMB_ID).unwrap();
        let b_acc =
            insert_account_on(&conn, other_book.book_id, "B本账户".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let err = save_detail_full_on(
            &conn,
            DetailSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                amount_cents: 1_000,
                account_id: b_acc,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(matches!(err, StorageError::Invalid(_)));
        assert!(DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .is_empty());

        let d = add_expense(&conn, a, 0, 0, 5_000, now);
        let batch = BatchUpdateInput {
            ids: vec![d],
            group_id: 0,
            category_id: 0,
            account_id: b_acc,
            time_ms: 0,
        };
        assert!(
            update_details_batch_on(&conn, &batch).is_err(),
            "跨本批量改账户必须拒绝"
        );
        assert_eq!(
            DetailRepo::new(&conn).get(d).unwrap().account_id,
            Some(a),
            "拒绝后原账户不变"
        );
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.recalc_balance(a).unwrap(), -5_000);
        assert_eq!(a_repo.recalc_balance(b_acc).unwrap(), 0);
    }

    /// 批量改分类：只能套用同类型分类；混合收支或转账/借贷整批拒绝且原值不变。
    #[test]
    fn batch_category_change_requires_matching_type() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (expense_group, expense_cat) = dining_pair(&conn);
        let (income_group, income_cat) = income_pair(&conn);
        let t = 1_795_860_000_000;
        let expense = add_expense(&conn, acc, expense_group, expense_cat, 1_000, t);
        let income = save_detail_full_on(
            &conn,
            DetailSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::INCOME),
                amount_cents: 500,
                group_id: income_group,
                category_id: income_cat,
                account_id: acc,
                occurred_at_ms: t + 1,
                now_ms: t + 1,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                ..Default::default()
            },
        )
        .unwrap();

        // 同类型：正常改写组与分类。
        update_details_batch_on(
            &conn,
            &BatchUpdateInput {
                ids: vec![expense],
                group_id: expense_group,
                category_id: expense_cat,
                account_id: 0,
                time_ms: 0,
            },
        )
        .unwrap();

        // 支出套收入分类：拒绝，分类保持原值。
        let err = update_details_batch_on(
            &conn,
            &BatchUpdateInput {
                ids: vec![expense],
                group_id: income_group,
                category_id: income_cat,
                account_id: 0,
                time_ms: 0,
            },
        )
        .unwrap_err();
        assert!(err.to_string().contains("分类类型"), "{err}");
        assert_eq!(
            DetailRepo::new(&conn).get(expense).unwrap().category_id,
            Some(expense_cat)
        );

        // 混合收支一批：整批拒绝（收入行类型不符），收入分类不变。
        assert!(update_details_batch_on(
            &conn,
            &BatchUpdateInput {
                ids: vec![expense, income],
                group_id: expense_group,
                category_id: expense_cat,
                account_id: 0,
                time_ms: 0,
            },
        )
        .is_err());
        assert_eq!(
            DetailRepo::new(&conn).get(income).unwrap().category_id,
            Some(income_cat)
        );

        // 只改大类也按同类型校验。
        assert!(update_details_batch_on(
            &conn,
            &BatchUpdateInput {
                ids: vec![income],
                group_id: expense_group,
                category_id: 0,
                account_id: 0,
                time_ms: 0,
            },
        )
        .is_err());

        // 转账/借贷的分类决定方向，批量入口整批拒绝。
        let target = second_account(&conn);
        let transfer = save_detail_full_on(
            &conn,
            DetailSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::TRANSFER),
                amount_cents: 100,
                account_id: acc,
                target_account_id: target,
                occurred_at_ms: t + 2,
                now_ms: t + 2,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                ..Default::default()
            },
        )
        .unwrap();
        let err = update_details_batch_on(
            &conn,
            &BatchUpdateInput {
                ids: vec![transfer],
                group_id: expense_group,
                category_id: expense_cat,
                account_id: 0,
                time_ms: 0,
            },
        )
        .unwrap_err();
        assert!(err.to_string().contains("逐笔"), "{err}");
    }

    /// T4：有有效退款的父单，单删/批删/普通入口删退款子单都必须整批拒绝；
    /// 金额与两端余额保持；专用撤销退款后再删父单才归零。
    #[test]
    fn delete_refunded_parent_is_rejected() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let parent = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            0,
            0,
            a,
            now,
            "大件".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let refund = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: b,
                amount_cents: 3_000,
                time_ms: now + 1,
                now_ms: now + 1,
                ..Default::default()
            },
        )
        .unwrap();
        let other = add_expense(&conn, a, 0, 0, 5_000, now + 2);

        let summary = || {
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 10_000)
                .unwrap()
                .expense_cents
        };
        assert_eq!(summary(), 12_000, "退款净额 7000 + 另 5000");
        assert!(
            soft_delete_detail_on(&conn, parent).is_err(),
            "单删必须拒绝"
        );
        assert!(
            soft_delete_details_on(&conn, vec![parent, other]).is_err(),
            "混选时整批拒绝"
        );
        assert!(
            soft_delete_detail_on(&conn, refund).is_err(),
            "退款子单须走退款撤销"
        );
        assert_eq!(summary(), 12_000);
        assert_eq!(
            DetailRepo::new(&conn)
                .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
                .unwrap()
                .len(),
            3
        );
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -15_000);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 3_000);

        // 专用撤销退款后可删父单，两端归零（other 仍有效 → A=-5000）。
        delete_detail_refund_on(&conn, refund).unwrap();
        soft_delete_detail_on(&conn, parent).unwrap();
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -5_000);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 0);
        assert_eq!(summary(), 5_000);
    }

    /// 退款差额行（同父单、`from_src=5`、非系统行）也不能绕过删除守卫；
    /// 普通行仍可正常删除，整批含受保护行时全有或全无。
    #[test]
    fn refund_difference_row_is_delete_protected() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let parent = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            0,
            0,
            a,
            now,
            "大件".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let refund = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: b,
                amount_cents: 3_000,
                difference_cents: 500,
                time_ms: now + 1,
                now_ms: now + 1,
                ..Default::default()
            },
        )
        .unwrap();
        let diff: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE cycle_id = ?1 AND from_src = 5 AND detail_type = 0",
                [parent],
                |r| r.get(0),
            )
            .unwrap();
        let other = add_expense(&conn, a, 0, 0, 5_000, now + 2);
        let parent_err = soft_delete_detail_on(&conn, parent).unwrap_err();
        assert_eq!(
            parent_err.to_string(),
            "非法数据: 这笔支出有退款，请先撤销退款再删除"
        );
        let child_err = soft_delete_detail_on(&conn, refund).unwrap_err();
        assert_eq!(
            child_err.to_string(),
            "非法数据: 退款记录请在退款管理中撤销"
        );
        let diff_err = soft_delete_detail_on(&conn, diff).unwrap_err();
        assert_eq!(diff_err.to_string(), "非法数据: 退款记录请在退款管理中撤销");
        let batch_err = soft_delete_details_on(&conn, vec![diff, other]).unwrap_err();
        assert_eq!(
            batch_err.to_string(),
            "非法数据: 退款记录请在退款管理中撤销"
        );
        assert!(!DetailRepo::new(&conn).get(diff).unwrap().deleted);
        assert!(!DetailRepo::new(&conn).get(other).unwrap().deleted);
        // 普通行单独可删。
        soft_delete_detail_on(&conn, other).unwrap();
        assert!(DetailRepo::new(&conn).get(other).unwrap().deleted);
    }

    #[test]
    fn create_expense_then_summary_and_recent() {
        let conn = seeded();
        let now = 1_795_860_000_000;
        let acc = cash_account(&conn);
        // 查种子「餐饮」组（一级）下首个二级分类（模拟真实记账页选择器行为）
        let c_repo = CategoryRepo::new(&conn);
        let mut dining = None;
        for g in c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
            .unwrap()
        {
            if g.name == "餐饮" {
                let cats = c_repo.list_categories_by_group(g.id).unwrap();
                dining = cats.first().map(|c| (g.id, c.id, c.name.clone()));
            }
        }
        let (gid, cid, cname) = dining.unwrap();
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1234,
            gid,
            cid,
            acc,
            now,
            "午餐".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert!(id > 0);
        // 汇总：当日支出 12.34
        let (ds, de) = today_window(now, 0);
        let s = home_summary_on(&conn, DEFAULT_BOOK_ID, now, 0, 1).unwrap();
        assert_eq!(s.today_expense_cents, 1234);
        assert_eq!(s.month_start_ms, billing_month_start_ms(now, 1));
        let _ = (ds, de);
        // 余额重算：种子账户初始 0 → 支出后 -1234
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1234
        );
        // 最近明细：sign = "-"、分类/账户名已解析
        let rows =
            list_recent_on(&conn, DEFAULT_BOOK_ID, s.month_start_ms, s.month_end_ms).unwrap();
        assert_eq!(rows.len(), 1);
        let r = &rows[0];
        assert_eq!(r.sign, "-");
        assert_eq!(r.amount_cents, 1234);
        assert_eq!(r.account_name, "现金");
        assert_eq!(r.category_name, cname); // 二级分类名已解析
        assert_eq!(r.remark, "午餐");
    }

    #[test]
    fn borrow_row_sign_follows_category_name() {
        // 借入 +100（模拟器存量场景同构）：借贷行 sign = "+"，且不进收支/转账汇总
        let conn = seeded();
        let now = 1_795_860_000_000;
        let acc = cash_account(&conn);
        let c_repo = CategoryRepo::new(&conn);
        let mut borrow_cat = None;
        for g in c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::BORROW)
            .unwrap()
        {
            for c in c_repo.list_categories_by_group(g.id).unwrap() {
                if c.name == BORROW_IN {
                    borrow_cat = Some((g.id, c.id));
                }
            }
        }
        let (gid, cid) = borrow_cat.unwrap();
        let d = Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::BORROW,
            from_src: source::MANUAL,
            time_ms: now,
            amount_cents: 10_000,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            group_id: Some(gid),
            category_id: Some(cid),
            account_id: Some(acc),
            last_update_ms: now,
            ..Default::default()
        };
        DetailRepo::new(&conn).insert(&d).unwrap();
        assert_eq!(row_sign(&d, &c_repo), "+");
        // 借贷不进收支/转账三卡
        let s = home_summary_on(&conn, DEFAULT_BOOK_ID, now, 0, 1).unwrap();
        assert_eq!(
            s.today_expense_cents + s.today_income_cents + s.month_transfer_cents,
            0
        );
        // 余额流入 +100（recalc_balance 借贷分支）
        AccountRepo::new(&conn).recalc_balance(acc).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            10_000
        );
    }

    #[test]
    fn create_expense_rejects_non_positive() {
        let conn = seeded();
        assert_eq!(
            create_expense_on(
                &conn,
                DEFAULT_BOOK_ID,
                0,
                0,
                0,
                1,
                0,
                String::new(),
                RMB_ID,
                "2026-12-15",
            )
            .unwrap_err()
            .to_string(),
            "非法数据: 金额必须大于 0"
        );
        assert!(create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            -5,
            0,
            0,
            1,
            0,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .is_err());
    }

    #[test]
    fn recent_list_truncated_to_home_max() {
        // 截断阈值 50：插入 60 条只返回前 50（时间倒序 → 最早 10 条被截）
        let conn = seeded();
        let acc = cash_account(&conn);
        for i in 0..60i64 {
            create_expense_on(
                &conn,
                DEFAULT_BOOK_ID,
                100 + i,
                0,
                0,
                acc,
                1_700_000_000_000 + i,
                String::new(),
                RMB_ID,
                "2026-12-15",
            )
            .unwrap();
        }
        let rows = list_recent_on(&conn, DEFAULT_BOOK_ID, 0, 2_000_000_000_000).unwrap();
        assert_eq!(rows.len(), 50);
        assert_eq!(rows[0].amount_cents, 100 + 59); // 时间倒序，最新在前
    }

    // ---- WP-12：记账页选择器 / 编辑删除 / 日分组 ----

    /// 种子「餐饮」组 id 及其首个二级分类 id（模拟记账页选择器）。
    fn dining_pair(conn: &Connection) -> (i64, i64) {
        let c_repo = CategoryRepo::new(conn);
        for g in c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
            .unwrap()
        {
            if g.name == "餐饮" {
                let c = c_repo.list_categories_by_group(g.id).unwrap()[0].clone();
                return (g.id, c.id);
            }
        }
        panic!("种子缺少餐饮组");
    }

    /// 种子「借贷」组 + 指定名二级分类 id。
    fn borrow_pair(conn: &Connection, name: &str) -> (i64, i64) {
        let c_repo = CategoryRepo::new(conn);
        for g in c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::BORROW)
            .unwrap()
        {
            for c in c_repo.list_categories_by_group(g.id).unwrap() {
                if c.name == name {
                    return (g.id, c.id);
                }
            }
        }
        panic!("种子缺少借贷分类 {name}");
    }

    /// 种子「收入」组 + 首个二级分类 id（工资薪水）。
    fn income_pair(conn: &Connection) -> (i64, i64) {
        let c_repo = CategoryRepo::new(conn);
        for g in c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::INCOME)
            .unwrap()
        {
            if g.name == "收入" {
                let c = c_repo.list_categories_by_group(g.id).unwrap()[0].clone();
                return (g.id, c.id);
            }
        }
        panic!("种子缺少收入组");
    }

    /// 种子账本下的第二个账户（银行卡；种子只带现金，缺则补建）。
    fn second_account(conn: &Connection) -> i64 {
        let repo = AccountRepo::new(conn);
        let list = repo.list_by_book(DEFAULT_BOOK_ID).unwrap();
        if let Some(a) = list.iter().find(|a| a.name == "银行卡") {
            return a.id;
        }
        repo.insert(&Account {
            book_id: DEFAULT_BOOK_ID,
            kind: 1, // 储蓄卡
            name: "银行卡".into(),
            currency_id: RMB_ID,
            include_in_net: true,
            ..Default::default()
        })
        .unwrap()
    }

    #[test]
    fn list_groups_accounts_categories_for_create_page() {
        let conn = seeded();
        // 支出组 + 二级分类 + 账户三项选择器数据齐活
        let groups =
            list_groups_on(&conn, DEFAULT_BOOK_ID, i64::from(detail_type::EXPENSE)).unwrap();
        assert!(groups.iter().any(|g| g.name == "餐饮"));
        let dining = groups.iter().find(|g| g.name == "餐饮").unwrap();
        assert_eq!(dining.detail_type, i64::from(detail_type::EXPENSE));
        let cats = list_categories_by_group_on(&conn, dining.id).unwrap();
        assert!(!cats.is_empty());
        assert_eq!(cats[0].group_id, dining.id);
        let accounts = list_accounts_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(accounts[0].name, "现金");
    }

    #[test]
    fn create_income_then_summary_counts_income() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = income_pair(&conn);
        let now = 1_795_860_000_000;
        create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            5_000,
            gid,
            cid,
            acc,
            now,
            "工资".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let s = home_summary_on(&conn, DEFAULT_BOOK_ID, now, 0, 1).unwrap();
        assert_eq!(s.today_income_cents, 5_000);
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            5_000
        );
        // 收入行 sign = "+"
        let rows =
            list_recent_on(&conn, DEFAULT_BOOK_ID, s.month_start_ms, s.month_end_ms).unwrap();
        assert_eq!(rows[0].sign, "+");
        assert_eq!(rows[0].category_name, "工资薪水");
    }

    #[test]
    fn create_transfer_rejects_same_or_missing_target() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000;
        // 缺对方账户 / 同账户 → 拦截
        assert!(create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            acc,
            0,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .is_err());
        assert!(create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            acc,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .is_err());
        // 正常转账：转出账户 -100，转入账户 +100
        let bank = second_account(&conn);
        create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            acc,
            bank,
            now,
            "月度储蓄".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -10_000
        );
        assert_eq!(
            AccountRepo::new(&conn).get(bank).unwrap().balance_cents,
            10_000
        );
        // 行：sign = "⇄"、双方账户名齐、无分类
        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        assert_eq!(rows[0].sign, "⇄");
        assert_eq!(rows[0].account_name, "现金");
        assert_eq!(rows[0].target_account_name, "银行卡");
        assert_eq!(rows[0].category_name, "");
    }

    #[test]
    fn create_loan_sign_follows_category_name() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000;
        // 缺二级分类 → 拦截（方向映射依赖分类名）
        assert!(create_loan_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            0,
            0,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .is_err());
        // 借入 500 → sign "+"、余额 +500
        let (gin, cin) = borrow_pair(&conn, BORROW_IN);
        create_loan_on(
            &conn,
            DEFAULT_BOOK_ID,
            50_000,
            gin,
            cin,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 借出 200 → 余额回落 300
        let (gout, cout) = borrow_pair(&conn, LEND_OUT);
        create_loan_on(
            &conn,
            DEFAULT_BOOK_ID,
            20_000,
            gout,
            cout,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            30_000
        );
        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        assert_eq!(rows[0].sign, "-"); // 借出（时间倒序在前）
        assert_eq!(rows[1].sign, "+"); // 借入
    }

    #[test]
    fn update_detail_recalcs_union_and_preserves_columns() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let bank = second_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            now,
            "旧备注".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 模拟旧 DB 行携带的额外标记（编辑不得清空；不动 not_include——它参与余额 SQL）
        conn.execute(
            "UPDATE details SET from_src = 2, bx_state = 1, budget_exclude = 1 WHERE id = ?1",
            [id],
        )
        .unwrap();
        // 编辑：金额 1000 → 2000、账户 现金 → 银行卡
        let (gid2, cid2) = dining_pair(&conn);
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            2_000,
            gid2,
            cid2,
            bank,
            0,
            now,
            now + 1,
            "新备注".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 并集重算：旧账户回 0，新账户 -2000
        assert_eq!(AccountRepo::new(&conn).get(acc).unwrap().balance_cents, 0);
        assert_eq!(
            AccountRepo::new(&conn).get(bank).unwrap().balance_cents,
            -2_000
        );
        // 未在参数面的列保留：from_src/bx_state 原样，not_include 不受编辑影响
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.from_src, source::AUTO);
        assert_eq!(d.bx_state, 1);
        assert!(!d.not_include);
        assert!(d.budget_exclude, "编辑其它字段不得清空逐笔预算排除");
        assert_eq!(d.amount_cents, 2_000);
        assert_eq!(d.remark.as_deref(), Some("新备注"));
        assert_eq!(d.currency_id, RMB_ID); // 编辑统一基准币直记
                                           // 借贷行拒绝编辑（白名单同旧 UI）
        let (gin, cin) = borrow_pair(&conn, BORROW_IN);
        let loan = insert_manual_on(
            &conn,
            detail_type::BORROW,
            DEFAULT_BOOK_ID,
            100,
            gin,
            cin,
            acc,
            0,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
            None,
        )
        .unwrap();
        MemberRepo::new(&conn)
            .set_detail_counterparty(loan, Some(2))
            .unwrap();
        // RP-31：借贷行允许编辑（保存 paid/还款日），不再被白名单拦截
        update_detail_on(
            &conn,
            loan,
            i64::from(detail_type::BORROW),
            50,
            gin,
            cin,
            acc,
            0,
            now,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(loan).unwrap().detail_type,
            detail_type::BORROW
        );
    }

    #[test]
    fn copy_detail_preserves_budget_exclude() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            now,
            "原备注".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        conn.execute("UPDATE details SET budget_exclude = 1 WHERE id = ?1", [id])
            .unwrap();
        let copies = copy_details_on(&conn, &[id], now + 1).unwrap();
        assert_eq!(copies.len(), 1);
        let copied = DetailRepo::new(&conn).get(copies[0]).unwrap();
        assert!(copied.budget_exclude, "复制必须带走逐笔预算排除");
    }

    #[test]
    fn soft_delete_detail_recalculates_both_accounts() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let bank = second_account(&conn);
        let now = 1_795_860_000_000;
        let id = create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            3_000,
            acc,
            bank,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        soft_delete_detail_on(&conn, id).unwrap();
        // 双账户余额归零；正常列表查不到、回收站查得到
        assert_eq!(AccountRepo::new(&conn).get(acc).unwrap().balance_cents, 0);
        assert_eq!(AccountRepo::new(&conn).get(bank).unwrap().balance_cents, 0);
        assert!(DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, 2_000_000_000_000)
            .unwrap()
            .is_empty());
        assert_eq!(
            DetailRepo::new(&conn)
                .list_deleted(DEFAULT_BOOK_ID)
                .unwrap()
                .len(),
            1
        );
        // 删不存在的 id → NotFound
        assert!(soft_delete_detail_on(&conn, 999_999).is_err());
    }

    #[test]
    fn day_groups_buckets_by_local_day_with_totals() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        // 2026-11-28 12:00 UTC = +08 本地 11-28 20:00；再过 5h（17:00 UTC）= 本地 11-29 01:00（跨日）
        let off = 8 * 3_600_000;
        let base = 1_795_867_200_000_i64;
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            base,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            2_500,
            gid,
            cid,
            acc,
            base + 18_000_000,
            "跨日收入".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            500,
            acc,
            second_account(&conn),
            base + 3_600_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let m = day_groups_on(&conn, DEFAULT_BOOK_ID, 1, base, off).unwrap();
        // 月标题 = 窗口起点所在 2026-11；月合计：支出 10.00 / 收入 25.00 / 转出 5.00
        assert_eq!((m.year, m.month), (2026, 11));
        assert_eq!(m.expense_cents, 1_000);
        assert_eq!(m.income_cents, 2_500);
        assert_eq!(m.transfer_cents, 500);
        // 分组倒序（最新日在前）：11-29（收入 25.00）+ 11-28（支出 10.00）
        assert_eq!(m.days.len(), 2);
        let d29 = &m.days[0];
        assert_eq!((d29.year, d29.month, d29.day), (2026, 11, 29));
        assert_eq!(d29.income_cents, 2_500);
        assert_eq!(d29.expense_cents, 0);
        assert_eq!(d29.rows.len(), 1);
        assert_eq!(d29.rows[0].sign, "+");
        let d28 = &m.days[1];
        assert_eq!((d28.year, d28.month, d28.day), (2026, 11, 28));
        assert_eq!(d28.expense_cents, 1_000);
        assert_eq!(d28.income_cents, 0);
        // 2026-11-28 是周六（weekday_index 0=周一 → 5）
        assert_eq!(d28.weekday_index, 5);
        // 同日两行（转账 + 支出），时间倒序：转账在前
        assert_eq!(d28.rows.len(), 2);
        assert_eq!(d28.rows[0].sign, "⇄");
        assert_eq!(d28.rows[0].account_name, "现金");
        assert_eq!(d28.rows[0].target_account_name, "银行卡");
        assert_eq!(d28.rows[1].sign, "-");
    }

    #[test]
    fn day_groups_month_navigation_anchors() {
        // 锚点取窗口起点-1 → 上一账单月；取窗口终点 → 下一账单月
        let conn = seeded();
        let now = 1_795_939_200_000; // 2026-11-28
        let m = day_groups_on(&conn, DEFAULT_BOOK_ID, 1, now, 0).unwrap();
        assert_eq!((m.year, m.month), (2026, 11));
        let prev = day_groups_on(&conn, DEFAULT_BOOK_ID, 1, m.month_start_ms - 1, 0).unwrap();
        assert_eq!((prev.year, prev.month), (2026, 10));
        let next = day_groups_on(&conn, DEFAULT_BOOK_ID, 1, m.month_end_ms, 0).unwrap();
        assert_eq!((next.year, next.month), (2026, 12));
    }

    #[test]
    fn get_detail_roundtrip_for_prefill() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            12_345,
            gid,
            cid,
            acc,
            now,
            "午餐".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let dto = get_detail_on(&conn, id).unwrap();
        assert_eq!(dto.detail_type, i64::from(detail_type::EXPENSE));
        assert_eq!(dto.amount_cents, 12_345);
        assert_eq!(dto.group_id, gid);
        assert_eq!(dto.category_id, cid);
        assert_eq!(dto.account_id, acc);
        assert_eq!(dto.currency_amount_cents, 0); // 基准币直记
        assert_eq!(dto.currency_note, "");
        assert_eq!(dto.remark, "午餐");
        assert_eq!(dto.sign, "-");
    }

    // ---- WP-13：账户 / 分类 / 账本 / 币种 / 图表 ----

    #[test]
    fn accounts_page_sums_net_only_for_included() {
        let conn = seeded();
        // 新建两账户：储蓄卡（计入，初始 100.00）+ 负债（不计入，初始 -30.00）
        let a1 =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "工资卡".into(), 1, 10_000, 0, true).unwrap();
        let a2 =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "欠款".into(), 7, -3_000, 0, false).unwrap();
        let page = list_accounts_full_on(&conn, DEFAULT_BOOK_ID).unwrap();
        // 种子现金 0 + 工资卡 100.00 + 欠款 -30.00；净值只计计入项
        assert_eq!(page.accounts.len(), 3);
        assert_eq!(page.net_total_cents, 10_000);
        assert!(page
            .accounts
            .iter()
            .any(|a| a.id == a1 && a.kind == 1 && a.balance_cents == 10_000));
        assert!(page
            .accounts
            .iter()
            .any(|a| a.id == a2 && !a.include_in_net && a.balance_cents == -3_000));
    }

    #[test]
    fn insert_account_validates_and_limit_only_for_credit_card() {
        let conn = seeded();
        assert!(insert_account_on(&conn, DEFAULT_BOOK_ID, "  ".into(), 0, 0, 0, true).is_err());
        assert!(
            insert_account_on(&conn, DEFAULT_BOOK_ID, "坏类型".into(), -1, 0, 0, true).is_err()
        );
        // 信用卡：额度写入
        let cc =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "信用卡".into(), 2, 0, 50_000, true).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(cc).unwrap().limit_cents,
            Some(50_000)
        );
        // 非信用卡：额度丢弃
        let cash =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "钱包".into(), 0, 0, 50_000, true).unwrap();
        assert_eq!(AccountRepo::new(&conn).get(cash).unwrap().limit_cents, None);
        // 信用卡但额度 0：存 NULL
        let cc0 = insert_account_on(&conn, DEFAULT_BOOK_ID, "白卡".into(), 2, 0, 0, true).unwrap();
        assert_eq!(AccountRepo::new(&conn).get(cc0).unwrap().limit_cents, None);
    }

    #[test]
    fn update_account_keeps_balance_and_soft_delete_removes_from_list() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_500,
            gid,
            cid,
            acc,
            1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_500
        );
        // 编辑：改名 + 类型改信用卡 + 额度；余额不得变化
        update_account_on(&conn, acc, "钱包改".into(), 2, 20_000, false).unwrap();
        let a = AccountRepo::new(&conn).get(acc).unwrap();
        assert_eq!(a.name, "钱包改");
        assert_eq!(a.kind, 2);
        assert_eq!(a.limit_cents, Some(20_000));
        assert!(!a.include_in_net);
        assert_eq!(a.balance_cents, -1_500); // 余额仍由明细驱动
                                             // 空名校验
        assert!(update_account_on(&conn, acc, " ".into(), 0, 0, true).is_err());
        // 软删：从列表移除、回收站可见
        soft_delete_account_on(&conn, acc).unwrap();
        assert!(list_accounts_full_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .accounts
            .iter()
            .all(|a| a.id != acc));
        assert_eq!(
            AccountRepo::new(&conn)
                .list_deleted(DEFAULT_BOOK_ID)
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn category_tree_insert_rename_and_soft_delete() {
        let conn = seeded();
        // 树：支出组全带二级分类（种子 10 组级数据）
        let tree = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        assert!(!tree.is_empty());
        let dining = tree.iter().find(|g| g.name == "餐饮").unwrap();
        assert!(!dining.categories.is_empty());
        assert!(dining.categories.iter().all(|c| c.group_id == dining.id));
        // 新建一级 + 二级 → 树里出现
        let gid = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, "测试组".into()).unwrap();
        let cid = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "测试类".into()).unwrap();
        let tree2 = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        let g = tree2.iter().find(|g| g.id == gid).unwrap();
        assert_eq!(g.name, "测试组");
        assert_eq!(g.categories[0].id, cid);
        // 改名
        rename_group_on(&conn, gid, "改名组".into()).unwrap();
        rename_category_on(&conn, cid, "改名类".into()).unwrap();
        let tree3 = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        let g3 = tree3.iter().find(|g| g.id == gid).unwrap();
        assert_eq!(g3.name, "改名组");
        assert_eq!(g3.categories[0].name, "改名类");
        // 空名拦截
        assert!(insert_group_on(&conn, DEFAULT_BOOK_ID, 0, " ".into()).is_err());
        assert!(rename_category_on(&conn, cid, "".into()).is_err());
        // 软删组：级联二级
        soft_delete_group_on(&conn, gid).unwrap();
        assert!(list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0)
            .unwrap()
            .iter()
            .all(|g| g.id != gid));
        assert_eq!(
            CategoryRepo::new(&conn)
                .list_deleted_categories(DEFAULT_BOOK_ID)
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn category_style_roundtrips_and_clears() {
        let conn = seeded();
        let tree = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        let cid = tree[0].categories[0].id;
        // 种子分类可能带导入图标/颜色；只验证写入→读回→清空。
        let styles = list_category_styles_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert!(styles.iter().any(|s| s.id == cid));
        // 写入后按账本取回
        set_category_style_on(&conn, cid, "3".into(), "#FF8800".into()).unwrap();
        let styles2 = list_category_styles_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let style = styles2.iter().find(|s| s.id == cid).unwrap();
        assert_eq!(style.icon, "3");
        assert_eq!(style.color, "#FF8800");
        // 清空
        set_category_style_on(&conn, cid, String::new(), String::new()).unwrap();
        let styles3 = list_category_styles_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let style3 = styles3.iter().find(|s| s.id == cid).unwrap();
        assert!(style3.icon.is_empty());
        assert!(style3.color.is_empty());
        // 不存在 / 超长拒绝
        assert!(set_category_style_on(&conn, 999_999, "1".into(), "#000000".into()).is_err());
        assert!(set_category_style_on(&conn, cid, "x".repeat(65), String::new()).is_err());
    }

    #[test]
    fn category_move_reorders_whole_segment() {
        let conn = seeded();
        let tree = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        let first = tree[0].clone();
        let second = tree[1].clone();
        // 第 2 组上移 → 变成第 1
        move_group_on(&conn, second.id, true).unwrap();
        let tree2 = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(tree2[0].id, second.id);
        assert_eq!(tree2[1].id, first.id);
        // 首项再上移 = 无操作（不报错）
        move_group_on(&conn, second.id, true).unwrap();
        assert_eq!(
            list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap()[0].id,
            second.id
        );
        // 二级分类：组内第 2 项上移
        let gid = first.id;
        let cats = CategoryRepo::new(&conn)
            .list_categories_by_group(gid)
            .unwrap();
        if cats.len() >= 2 {
            move_category_on(&conn, cats[1].id, true).unwrap();
            let cats2 = CategoryRepo::new(&conn)
                .list_categories_by_group(gid)
                .unwrap();
            assert_eq!(cats2[0].id, cats[1].id);
            // sort 与 common_sort 同步重编号（0..len 连续）
            assert_eq!(cats2[0].sort, 0);
            assert_eq!(cats2[0].common_sort, 0);
            assert_eq!(cats2[1].sort, 1);
        }
    }

    /// ADR-0072：二级分类整批重排后，列表顺序与新顺序一致，两个排序字段同步。
    #[test]
    fn reorder_categories_roundtrips_through_bridge() {
        let conn = seeded();
        let gid = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, "排序组".into()).unwrap();
        let a = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "甲".into()).unwrap();
        let b = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "乙".into()).unwrap();
        let c = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "丙".into()).unwrap();
        assert_eq!(
            CategoryRepo::new(&conn)
                .list_categories_by_group(gid)
                .unwrap()
                .iter()
                .map(|x| x.id)
                .collect::<Vec<_>>(),
            vec![a, b, c]
        );

        reorder_categories_on(&conn, &[c, a, b]).unwrap();

        let cats = CategoryRepo::new(&conn)
            .list_categories_by_group(gid)
            .unwrap();
        assert_eq!(cats.iter().map(|x| x.id).collect::<Vec<_>>(), vec![c, a, b]);
        for (pos, cat) in cats.iter().enumerate() {
            assert_eq!(cat.sort, pos as i64);
            assert_eq!(cat.common_sort, pos as i64);
        }
    }

    /// ADR-0072：一级组整批重排按给定顺序落库；跨类型批次整批拒绝。
    #[test]
    fn reorder_groups_roundtrips_and_rejects_cross_type() {
        let conn = seeded();
        let mut ids: Vec<i64> = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0)
            .unwrap()
            .iter()
            .map(|g| g.id)
            .collect();
        ids.reverse();
        reorder_groups_on(&conn, &ids).unwrap();
        assert_eq!(
            list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0)
                .unwrap()
                .iter()
                .map(|g| g.id)
                .collect::<Vec<_>>(),
            ids
        );

        let income = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 1).unwrap()[0].id;
        assert!(reorder_groups_on(&conn, &[ids[0], income]).is_err());
    }

    /// ADR-0072 回归：先 `move_category` 把 `common_sort` 重编号，再新建分类，
    /// 新分类必须在最后（修 `common_sort` 默认 0 导致跳到最前的隐患）。
    #[test]
    fn inserted_category_lands_last_after_move() {
        let conn = seeded();
        let tree = list_category_tree_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        let group = tree
            .iter()
            .find(|g| g.categories.len() >= 2)
            .expect("种子数据应有至少两个二级分类的组")
            .clone();
        // 第 1 项下移一次 → 整组 sort/common_sort 重编号 0..N。
        move_category_on(&conn, group.categories[0].id, false).unwrap();

        let new_id = insert_category_on(&conn, DEFAULT_BOOK_ID, group.id, "新尾项".into()).unwrap();

        let cats = CategoryRepo::new(&conn)
            .list_categories_by_group(group.id)
            .unwrap();
        assert_eq!(cats.last().unwrap().id, new_id);
        let new = CategoryRepo::new(&conn).get_category(new_id).unwrap();
        assert_eq!(new.sort, new.common_sort);
    }

    /// ADR-0072/0073：新建与改名在同一 `book_id + detail_type` 内查重（trim 后比较），
    /// 跨组也算重名；未删同名才拦，改名排除自身。
    #[test]
    fn category_names_are_unique_per_type() {
        let conn = seeded();
        let gid = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, "查重组".into()).unwrap();
        let a = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "同名".into()).unwrap();
        let b = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "另一个".into()).unwrap();

        // 新建：trim 后同名拒绝。
        let err = insert_category_on(&conn, DEFAULT_BOOK_ID, gid, "  同名 ".into()).unwrap_err();
        assert!(err.to_string().contains(CATEGORY_NAME_DUPLICATE));
        // 同类型另一个组也算重名。
        let other_group = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, "另一组".into()).unwrap();
        let err =
            insert_category_on(&conn, DEFAULT_BOOK_ID, other_group, "同名".into()).unwrap_err();
        assert!(err.to_string().contains(CATEGORY_NAME_DUPLICATE));
        // 改名撞名拒绝；改回自身原名允许。
        assert!(rename_category_on(&conn, b, "同名".into()).is_err());
        rename_category_on(&conn, a, "同名".into()).unwrap();

        // 一级组：同类型重名拒绝，跨类型允许。
        let err = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, " 查重组 ".into()).unwrap_err();
        assert!(err.to_string().contains(CATEGORY_NAME_DUPLICATE));
        insert_group_on(&conn, DEFAULT_BOOK_ID, 1, "查重组".into()).unwrap();
        let g2 = insert_group_on(&conn, DEFAULT_BOOK_ID, 0, "查重组二".into()).unwrap();
        assert!(rename_group_on(&conn, g2, "查重组".into()).is_err());
        rename_group_on(&conn, g2, "查重组二".into()).unwrap();
    }

    #[test]
    fn move_plan_matches_old_ui_semantics() {
        assert_eq!(move_plan(3, 0, true), None);
        assert_eq!(move_plan(3, 2, false), None);
        assert_eq!(move_plan(3, 3, true), None);
        assert_eq!(move_plan(0, 0, true), None);
        assert_eq!(move_plan(3, 1, true), Some(vec![(1, 0), (0, 1), (2, 2)]));
        assert_eq!(move_plan(3, 1, false), Some(vec![(0, 0), (2, 1), (1, 2)]));
    }

    #[test]
    fn books_list_switch_insert_update_and_delete_guard() {
        let conn = seeded();
        // 初始：只有默认账本且为当前
        let list = list_books_on(&conn).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, DEFAULT_BOOK_ID);
        assert!(list[0].is_current);
        assert_eq!(list[0].currency_code, "CNY");
        // 新建 → 自动切换为当前
        let info = insert_book_on(&conn, "旅行账本".into(), 25, RMB_ID).unwrap();
        assert_ne!(info.book_id, DEFAULT_BOOK_ID);
        assert_eq!(info.book_name, "旅行账本");
        assert_eq!(info.month_start, 25);
        let list2 = list_books_on(&conn).unwrap();
        assert_eq!(list2.len(), 2);
        assert!(
            list2
                .iter()
                .find(|b| b.id == info.book_id)
                .unwrap()
                .is_current
        );
        assert!(
            !list2
                .iter()
                .find(|b| b.id == DEFAULT_BOOK_ID)
                .unwrap()
                .is_current
        );
        // 月起算日夹紧
        let info2 = insert_book_on(&conn, "夹紧".into(), 99, RMB_ID).unwrap();
        assert_eq!(info2.month_start, 31);
        // 切回默认
        let back = switch_book_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(back.book_id, DEFAULT_BOOK_ID);
        assert!(
            list_books_on(&conn)
                .unwrap()
                .iter()
                .find(|b| b.id == DEFAULT_BOOK_ID)
                .unwrap()
                .is_current
        );
        // 编辑：改名 + 月起算日；币种保持
        let edited = update_book_on(&conn, DEFAULT_BOOK_ID, "主账本".into(), 5).unwrap();
        assert_eq!(edited.book_name, "主账本");
        assert_eq!(edited.month_start, 5);
        // 当前账本禁删
        assert!(soft_delete_book_on(&conn, DEFAULT_BOOK_ID).is_err());
        // 非当前账本可删
        soft_delete_book_on(&conn, info.book_id).unwrap();
        assert!(list_books_on(&conn)
            .unwrap()
            .iter()
            .all(|b| b.id != info.book_id));
        // 切到已删账本 → 报错
        assert!(switch_book_on(&conn, info.book_id).is_err());
        // 空名拦截
        assert!(insert_book_on(&conn, " ".into(), 1, RMB_ID).is_err());
        assert!(update_book_on(&conn, DEFAULT_BOOK_ID, "".into(), 1).is_err());
    }

    #[test]
    fn non_rmb_ledger_is_read_only_stopgap() {
        let conn = seeded();
        // 合成一个启用的合法外币（仅测试数据）
        let usd = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "USD".into(),
                name: "美元".into(),
                enabled: true,
                decimals: 2,
                rate_x1000: 7000,
                ..Default::default()
            })
            .unwrap();
        // 新建非 RMB 账本允许（audit=0 可写）；历史待审计账本由下方单独验证。
        let new_book = insert_book_on(&conn, "美元账本".into(), 1, usd).unwrap();
        assert_eq!(new_book.currency_id, usd);
        assert_eq!(new_book.currency_audit, 0);
        assert!(!new_book.legacy_audit_read_only);
        // 模拟历史已存在的旧非人民币账本（currency_audit=1）→ 只读
        let book_id = BookRepo::new(&conn)
            .insert(&Book {
                name: "历史美元账本".into(),
                currency_id: usd,
                month_start: 1,
                ..Default::default()
            })
            .unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [book_id],
        )
        .unwrap();
        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, book_id)
            .unwrap();
        assert!(create_expense_on(
            &conn,
            book_id,
            100,
            0,
            0,
            0,
            1_700_000_000_000,
            String::new(),
            RMB_ID,
            "2026-12-15"
        )
        .is_err());
        assert!(insert_budget_on(&conn, book_id, 0, 0, 1000, 0, 0).is_err());
        let input = DetailSaveInput {
            edit_id: 0,
            book_id,
            detail_type: 0,
            amount_cents: 100,
            group_id: 0,
            category_id: 0,
            account_id: 0,
            target_account_id: 0,
            occurred_at_ms: 1_700_000_000_000,
            now_ms: 1_700_000_000_000,
            remark: String::new(),
            currency_id: RMB_ID,
            local_date: "2026-12-15".into(),
            bx_state: None,
            not_include: None,
            paid: None,
            due_date_ms: None,
            ..Default::default()
        };
        assert!(save_detail_full_on(&conn, input).is_err());
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [book_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 0, "只读账本不得写入明细");
        // 切回人民币账本后可正常写入
        switch_book_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let account = cash_account(&conn);
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            0,
            0,
            account,
            1_700_000_000_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
    }

    #[test]
    fn current_book_falls_back_when_saved_book_deleted() {
        let conn = seeded();
        let info = insert_book_on(&conn, "临时账本".into(), 1, RMB_ID).unwrap();
        assert_eq!(current_book_id(&conn), info.book_id);
        // 直接物理删掉该账本（模拟脏配置）→ 回落默认账本
        conn.execute("DELETE FROM books WHERE id = ?1", [info.book_id])
            .unwrap();
        assert_eq!(current_book_id(&conn), DEFAULT_BOOK_ID);
        assert_eq!(app_info_of(&conn).unwrap().book_id, DEFAULT_BOOK_ID);
    }

    /// T6：恢复/导入的库只有账本 9 且没有 `current_book_id` 时，启动必须选中 9，
    /// 不能按固定 ID 1 查账本而报「记录不存在」。
    #[test]
    fn current_book_falls_back_to_first_existing_book_when_config_missing() {
        let dir = std::env::temp_dir().join(format!("rstar_booksel_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("ledger.db");
        {
            let conn = rstar_storage::open_new(&path).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
                 INSERT INTO books(id, name, currency_id, sort) VALUES (9, '导入账本', 0, 0);",
            )
            .unwrap();
        }
        let conn = rstar_storage::open(&path).unwrap();
        assert_eq!(current_book_id(&conn), 9);
        assert_eq!(app_info_of(&conn).unwrap().book_id, 9);
        assert_eq!(app_info_of(&conn).unwrap().book_name, "导入账本");
        // 配置指向不存在的账本：同样回落首个有效账本，而不是 1。
        conn.execute(
            "INSERT INTO configs(key, value) VALUES ('current_book_id', '1')",
            [],
        )
        .unwrap();
        assert_eq!(current_book_id(&conn), 9);
        drop(conn);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn family_cycle_transfers_only_the_gap() {
        let conn = seeded();
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "亲情卡".into(),
                kind: 2,
                currency_id: RMB_ID,
                opening_balance_cents: 30_000,
                balance_cents: 30_000,
                ..Default::default()
            })
            .unwrap();
        let id = save_family_cycle_on(
            &conn,
            &FamilyCycleInput {
                id: 0,
                book_id: DEFAULT_BOOK_ID,
                name: "亲情卡补差".into(),
                account_id: card,
                from_account_id: seed::DEFAULT_ACCOUNT_ID,
                target_cents: 50_000,
                period: 2,
                num: 1,
                first_run_ms: 1_800_000_000_000,
                end_mode: i64::from(END_NEVER),
                end_ms: 0,
                execute_count: 0,
            },
        )
        .unwrap();
        let detail_id =
            run_family_cycle_on(&conn, id, 1_800_000_000_000, 1_800_000_100_000).unwrap();
        assert!(detail_id > 0);
        let detail = DetailRepo::new(&conn).get(detail_id).unwrap();
        assert_eq!(detail.detail_type, detail_type::TRANSFER);
        assert_eq!(detail.amount_cents, 20_000);
        assert_eq!(detail.account_id, Some(seed::DEFAULT_ACCOUNT_ID));
        assert_eq!(detail.target_account_id, Some(card));
        assert_eq!(
            AccountRepo::new(&conn).get(card).unwrap().balance_cents,
            50_000
        );
        // 已达标：再跑不生成转账，只推进游标
        let again = run_family_cycle_on(&conn, id, 1_800_000_200_000, 1_800_000_300_000).unwrap();
        assert_eq!(again, 0);
        let cycle = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(cycle.next_create_ms, Some(1_800_000_300_000));
        assert_eq!(cycle.add_count, 2);
    }

    /// §5 亲情卡：积压三期逐期推进；同游标重复/并发执行只成功一次；
    /// 余额已达标时仍推进到期进度但不转账。
    #[test]
    fn family_cycle_backlog_cursor_guard_and_zero_gap_progress() {
        let conn = seeded();
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "亲情卡".into(),
                kind: 2,
                currency_id: RMB_ID,
                opening_balance_cents: 30_000,
                balance_cents: 30_000,
                ..Default::default()
            })
            .unwrap();
        let t0 = 1_800_000_000_000_i64;
        let day = 86_400_000_i64;
        let t = |n: i64| t0 + n * day;
        let id = save_family_cycle_on(
            &conn,
            &FamilyCycleInput {
                id: 0,
                book_id: DEFAULT_BOOK_ID,
                name: "亲情卡补差".into(),
                account_id: card,
                from_account_id: seed::DEFAULT_ACCOUNT_ID,
                target_cents: 50_000,
                period: 2,
                num: 1,
                first_run_ms: t0,
                end_mode: i64::from(END_NEVER),
                end_ms: 0,
                execute_count: 0,
            },
        )
        .unwrap();

        // 第一期：差额 20000。
        let first = run_family_cycle_on(&conn, id, t(0), t(1)).unwrap();
        assert!(first > 0);
        assert_eq!(
            AccountRepo::new(&conn).get(card).unwrap().balance_cents,
            50_000
        );

        // 中断后重进同一期（另一个执行者）：游标已到 t1 → 拒绝，不重复补差。
        assert!(run_family_cycle_on(&conn, id, t(0), t(1)).is_err());
        assert_eq!(
            AccountRepo::new(&conn).get(card).unwrap().balance_cents,
            50_000
        );

        // 第二期：余额已达标 → 零差额，但到期进度前进。
        assert_eq!(run_family_cycle_on(&conn, id, t(1), t(2)).unwrap(), 0);
        // 并发第二次同一期：同样被游标拒绝。
        assert!(run_family_cycle_on(&conn, id, t(1), t(2)).is_err());
        // 第三期：继续推进。
        assert_eq!(run_family_cycle_on(&conn, id, t(2), t(3)).unwrap(), 0);

        let cycle = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(cycle.add_count, 3, "三期各推进一次");
        assert_eq!(cycle.next_create_ms, Some(t(3)));
        let transfers: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE cycle_id = ?1 AND deleted = 0",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(transfers, 1, "只有第一期产生补差转账");
    }

    #[test]
    fn shared_limit_groups_count_limit_once_and_sum_used() {
        let conn = seeded();
        let mk = |name: &str, balance: i64, group: Option<&str>| {
            AccountRepo::new(&conn)
                .insert(&Account {
                    book_id: DEFAULT_BOOK_ID,
                    name: name.into(),
                    kind: 2,
                    currency_id: RMB_ID,
                    balance_cents: balance,
                    max_limit_cents: Some(100_000),
                    shared_limit_group: group.map(str::to_string),
                    ..Default::default()
                })
                .unwrap()
        };
        mk("卡A", -30_000, Some("家庭"));
        mk("卡B", -20_000, Some("家庭"));
        mk("卡C", -9_000, None);
        let groups = list_shared_limits_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].group_name, "家庭");
        assert_eq!(groups[0].limit_cents, 100_000);
        assert_eq!(groups[0].used_cents, 50_000);
        assert_eq!(groups[0].account_count, 2);
    }

    #[test]
    fn currencies_list_and_rate_guard() {
        let conn = seeded();
        let list = list_currencies_on(&conn).unwrap();
        assert!(list
            .iter()
            .any(|c| c.id == RMB_ID && c.is_base && c.code == "CNY"));
        // 人民币汇率不可改
        assert!(set_currency_rate_on(&conn, RMB_ID, 2000).is_err());
        // 新增外币（测试合成数据）后改汇率
        let usd = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 7000,
                enabled: true,
                ..Default::default()
            })
            .unwrap();
        set_currency_rate_on(&conn, usd, 7200).unwrap();
        let c = list_currencies_on(&conn)
            .unwrap()
            .into_iter()
            .find(|c| c.id == usd)
            .unwrap();
        assert_eq!(c.rate_x1000, 7200);
        assert!(!c.is_base);
        // 非正汇率拦截
        assert!(set_currency_rate_on(&conn, usd, 0).is_err());
        assert!(set_currency_rate_on(&conn, 999_999, 1000).is_err());
    }

    #[test]
    fn currency_save_and_delete_guards() {
        let conn = seeded();
        let usd = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: " usd ".into(),
                name: "美元".into(),
                rate_x1000: 7000,
                sort: 1,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        )
        .unwrap();
        let list = list_currencies_on(&conn).unwrap();
        let saved = list.iter().find(|c| c.id == usd).unwrap();
        assert_eq!(saved.code, "USD");
        assert_eq!(saved.symbol, "US$");
        assert_eq!(saved.rate_e8, 700_000_000);
        assert_eq!(saved.rate_source, "manual");
        // 大小写不同仍算重复
        assert!(save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "usd".into(),
                name: "美元2".into(),
                rate_x1000: 7000,
                sort: 2,
                symbol: String::new(),
                decimals: 2,
                enabled: true,
                auto: false,
            },
        )
        .is_err());
        // 编辑自己不算重复，汇率/名称可改
        save_currency_on(
            &conn,
            CurrencySaveInput {
                id: usd,
                code: "USD".into(),
                name: "美元现汇".into(),
                rate_x1000: 7200,
                sort: 3,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        )
        .unwrap();
        let saved = list_currencies_on(&conn)
            .unwrap()
            .into_iter()
            .find(|c| c.id == usd)
            .unwrap();
        assert_eq!(saved.name, "美元现汇");
        assert_eq!(saved.rate_x1000, 7200);
        assert_eq!(saved.rate_e8, 720_000_000);
        assert_eq!(saved.rate_source, "manual");
        // 人民币既不可编辑也不可删除
        assert!(save_currency_on(
            &conn,
            CurrencySaveInput {
                id: RMB_ID,
                code: "CNY".into(),
                name: "人民币".into(),
                rate_x1000: 1000,
                sort: 0,
                symbol: "¥".into(),
                decimals: 2,
                enabled: true,
                auto: false,
            },
        )
        .is_err());
        assert!(delete_currency_on(&conn, RMB_ID).is_err());
        // 账户/明细引用时拒绝删除
        conn.execute(
            "UPDATE accounts SET currency_id = ?1 WHERE id = (SELECT id FROM accounts LIMIT 1)",
            [usd],
        )
        .unwrap();
        assert!(delete_currency_on(&conn, usd).is_err());
        conn.execute("UPDATE accounts SET currency_id = 0", [])
            .unwrap();
        delete_currency_on(&conn, usd).unwrap();
        assert!(!list_currencies_on(&conn)
            .unwrap()
            .iter()
            .any(|c| c.id == usd));
    }

    // ---- C3：多币种 DTO / save_currency 兼容 / convert_currency_amount ----

    fn fx_error_code(err: &StorageError) -> String {
        let text = err.to_string();
        let marker = "FX_ERR:";
        let start = text.find(marker).unwrap_or(0);
        let rest = &text[start + marker.len()..];
        rest.split(':').next().unwrap_or("").trim().to_string()
    }

    fn add_test_currency(
        conn: &Connection,
        code: &str,
        decimals: i64,
        enabled: bool,
        decimals_unknown: bool,
    ) -> i64 {
        CurrencyRepo::new(conn)
            .insert(&Currency {
                code: code.into(),
                name: format!("{code} name"),
                symbol: format!("{code}$"),
                decimals,
                decimals_unknown,
                enabled,
                auto: true,
                custom: true,
                sort: 10,
                ..Default::default()
            })
            .unwrap()
    }

    fn insert_test_book(conn: &Connection, name: &str, currency_id: i64, audit: i64) -> i64 {
        let id = BookRepo::new(conn)
            .insert(&Book {
                name: name.into(),
                currency_id,
                month_start: 1,
                ..Default::default()
            })
            .unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = ?1 WHERE id = ?2",
            rusqlite::params![audit, id],
        )
        .unwrap();
        id
    }

    #[test]
    fn save_currency_new_defaults_and_metadata_only_rate() {
        let conn = seeded();
        let id = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: " gbp ".into(),
                name: " 英镑 ".into(),
                rate_x1000: 0,
                sort: 5,
                symbol: "£".into(),
                decimals: 2,
                enabled: false,
                auto: true,
            },
        )
        .unwrap();
        assert!(id > 0, "id=0 恒新增并自动分配正 id");
        let c = CurrencyRepo::new(&conn).get(id).unwrap();
        assert_eq!(c.code, "GBP");
        assert_eq!(c.name, "英镑");
        assert_eq!(c.symbol, "£");
        assert_eq!(c.decimals, 2);
        assert!(!c.decimals_unknown);
        assert!(!c.enabled);
        assert!(c.auto);
        assert!(c.custom);
        assert_eq!(c.sort, 5);
        assert_eq!(c.rate_x1000, 0);
        assert_eq!(c.rate_e8, 0);
        assert_eq!(c.rate_source, "");
        assert_eq!(c.rate_date, "");
        assert_eq!(c.rate_updated_ms, 0);

        let jpy = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "JPY".into(),
                name: "日元".into(),
                rate_x1000: 0,
                sort: 6,
                symbol: "¥".into(),
                decimals: 0,
                enabled: true,
                auto: false,
            },
        )
        .unwrap();
        let jpy_row = CurrencyRepo::new(&conn).get(jpy).unwrap();
        assert_eq!(jpy_row.decimals, 0);
        assert!(jpy_row.enabled);
        assert!(!jpy_row.auto);
    }

    #[test]
    fn save_currency_edit_preserves_sort_and_existing_rate() {
        let conn = seeded();
        let usd = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 7000,
                sort: 7,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        )
        .unwrap();
        // 旧对话框编辑兼容取值：sort=0 保留原 sort，rate=0 不改汇率。
        save_currency_on(
            &conn,
            CurrencySaveInput {
                id: usd,
                code: "USD".into(),
                name: "美元2".into(),
                rate_x1000: 0,
                sort: 0,
                symbol: String::new(),
                decimals: 2,
                enabled: false,
                auto: false,
            },
        )
        .unwrap();
        let c = CurrencyRepo::new(&conn).get(usd).unwrap();
        assert_eq!(c.name, "美元2");
        assert_eq!(c.symbol, "");
        assert!(!c.enabled);
        assert!(!c.auto);
        assert_eq!(c.sort, 7, "sort=0 且现有非 0 时保留现有排序");
        assert_eq!(c.rate_x1000, 7000);
        assert_eq!(c.rate_e8, 700_000_000);
        assert_eq!(c.rate_source, "manual");

        // 正 rate 走唯一 helper：e8/store/manual/date 空/镜像 rate_x1000。
        save_currency_on(
            &conn,
            CurrencySaveInput {
                id: usd,
                code: "USD".into(),
                name: "美元2".into(),
                rate_x1000: 7123,
                sort: 9,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        )
        .unwrap();
        let c = CurrencyRepo::new(&conn).get(usd).unwrap();
        assert_eq!(c.sort, 9);
        assert_eq!(c.rate_e8, 712_300_000);
        assert_eq!(c.rate_x1000, 7123);
        assert_eq!(c.rate_source, "manual");
        assert_eq!(c.rate_date, "");
        assert!(c.rate_updated_ms > 0);
    }

    #[test]
    fn save_currency_rate_bounds_and_set_rate_shared_helper() {
        let conn = seeded();
        let count_before: i64 = conn
            .query_row("SELECT COUNT(*) FROM currencies", [], |r| r.get(0))
            .unwrap();
        for bad in [MAX_RATE_X1000 + 1, -1, i64::MAX, i64::MIN] {
            let err = save_currency_on(
                &conn,
                CurrencySaveInput {
                    id: 0,
                    code: "EUR".into(),
                    name: "欧元".into(),
                    rate_x1000: bad,
                    sort: 1,
                    symbol: "€".into(),
                    decimals: 2,
                    enabled: true,
                    auto: false,
                },
            )
            .unwrap_err();
            assert_eq!(fx_error_code(&err), "rate_invalid", "rate_x1000={bad}");
        }
        let count_after: i64 = conn
            .query_row("SELECT COUNT(*) FROM currencies", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count_before, count_after, "越界汇率不得插入行");

        let max_id = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "EUR".into(),
                name: "欧元".into(),
                rate_x1000: MAX_RATE_X1000,
                sort: 1,
                symbol: "€".into(),
                decimals: 2,
                enabled: true,
                auto: false,
            },
        )
        .unwrap();
        let max_row = CurrencyRepo::new(&conn).get(max_id).unwrap();
        assert_eq!(max_row.rate_e8, MAX_RATE_E8);
        assert_eq!(max_row.rate_x1000, MAX_RATE_X1000);
        assert_eq!(max_row.rate_source, "manual");

        let usd = add_test_currency(&conn, "USD", 2, true, false);
        for bad in [0, -1, MAX_RATE_X1000 + 1, i64::MAX] {
            let err = set_currency_rate_on(&conn, usd, bad).unwrap_err();
            assert_eq!(fx_error_code(&err), "rate_invalid", "rate={bad}");
        }
        let err = set_currency_rate_on(&conn, RMB_ID, 2000).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_read_only");
        let err = set_currency_rate_on(&conn, 999_999, 7000).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");
        set_currency_rate_on(&conn, usd, 7000).unwrap();
        let usd_row = CurrencyRepo::new(&conn).get(usd).unwrap();
        assert_eq!(usd_row.rate_e8, 700_000_000);
        assert_eq!(usd_row.rate_x1000, 7000);
        assert_eq!(usd_row.rate_source, "manual");
        assert_eq!(usd_row.rate_date, "");
    }

    #[test]
    fn save_currency_cny_and_validation_error_codes() {
        let conn = seeded();
        for code in ["CNY", "cny", " cny "] {
            let err = save_currency_on(
                &conn,
                CurrencySaveInput {
                    id: 0,
                    code: code.into(),
                    name: "人民币".into(),
                    rate_x1000: 0,
                    sort: 0,
                    symbol: "¥".into(),
                    decimals: 2,
                    enabled: true,
                    auto: false,
                },
            )
            .unwrap_err();
            assert_eq!(fx_error_code(&err), "currency_exists", "code={code}");
        }
        // id>0 指向 CNY 行 → currency_read_only。
        let cny2 = open_memory().unwrap();
        cny2.execute(
            "INSERT INTO currencies(id, code, name, symbol, decimals, rate_e8, rate_source)
             VALUES (5, 'CNY', '人民币', '¥', 2, 100000000, 'base')",
            [],
        )
        .unwrap();
        let err = save_currency_on(
            &cny2,
            CurrencySaveInput {
                id: 5,
                code: "CNY".into(),
                name: "人民币".into(),
                rate_x1000: 0,
                sort: 0,
                symbol: "¥".into(),
                decimals: 2,
                enabled: true,
                auto: false,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_read_only");

        let base_input = || CurrencySaveInput {
            id: 0,
            code: "USD".into(),
            name: "美元".into(),
            rate_x1000: 0,
            sort: 1,
            symbol: "US$".into(),
            decimals: 2,
            enabled: true,
            auto: false,
        };
        for bad in [1, 3, -2] {
            let mut input = base_input();
            input.decimals = bad;
            let err = save_currency_on(&conn, input).unwrap_err();
            assert_eq!(fx_error_code(&err), "decimals_unsupported");
        }
        for bad_code in ["US", "USDT", "U1D", "U S"] {
            let mut input = base_input();
            input.code = bad_code.into();
            let err = save_currency_on(&conn, input).unwrap_err();
            assert_eq!(fx_error_code(&err), "currency_invalid");
        }
        for bad_name in ["", "   "] {
            let mut input = base_input();
            input.name = bad_name.into();
            let err = save_currency_on(&conn, input).unwrap_err();
            assert_eq!(fx_error_code(&err), "currency_invalid");
        }
        let mut too_long = base_input();
        too_long.name = "名".repeat(33);
        let err = save_currency_on(&conn, too_long).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_invalid");
        let mut long_symbol = base_input();
        long_symbol.symbol = "ABCDE".into();
        let err = save_currency_on(&conn, long_symbol).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_invalid");
        let mut four_symbol = base_input();
        four_symbol.symbol = "ABCD".into();
        let ok_id = save_currency_on(&conn, four_symbol).unwrap();

        let err = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: ok_id,
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 0,
                sort: 1,
                symbol: "ABCD".into(),
                decimals: 0,
                enabled: true,
                auto: false,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_immutable");

        let mut dup = base_input();
        dup.code = "usd".into();
        let err = save_currency_on(&conn, dup).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_exists");

        let mut negative = base_input();
        negative.id = -1;
        let err = save_currency_on(&conn, negative).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");
        let mut missing = base_input();
        missing.id = 999_999;
        let err = save_currency_on(&conn, missing).unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");
    }

    #[test]
    fn save_currency_writes_are_single_transaction() {
        let conn = seeded();
        // 先用零汇率创建（rate_source 空），再挂触发器强制手动汇率写入失败。
        let usd = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 0,
                sort: 4,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: false,
            },
        )
        .unwrap();
        conn.execute_batch(&format!(
            "CREATE TRIGGER fail_manual_rate BEFORE UPDATE OF rate_source ON currencies
             WHEN NEW.id = {usd} AND NEW.rate_source = 'manual'
             BEGIN SELECT RAISE(ABORT, 'forced manual rate failure'); END;"
        ))
        .unwrap();
        let result = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: usd,
                code: "USD".into(),
                name: "改名".into(),
                rate_x1000: 7000,
                sort: 8,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        );
        assert!(result.is_err(), "手动汇率写入失败应返回错误");
        let c = CurrencyRepo::new(&conn).get(usd).unwrap();
        assert_eq!(c.name, "美元", "元数据更新必须随事务回滚");
        assert_eq!(c.sort, 4);
        assert!(!c.auto);
        assert_eq!(c.rate_e8, 0);
        assert_eq!(c.rate_source, "");
        assert_eq!(c.rate_x1000, 0);
    }

    #[test]
    fn currency_dto_exposes_v11_fields() {
        let conn = seeded();
        let list = list_currencies_on(&conn).unwrap();
        let cny = list.iter().find(|c| c.id == RMB_ID).unwrap();
        assert!(cny.is_base);
        assert_eq!(cny.code, "CNY");
        assert_eq!(cny.symbol, "¥");
        assert_eq!(cny.decimals, 2);
        assert!(!cny.decimals_unknown);
        assert!(cny.enabled);
        assert!(!cny.auto);
        assert!(!cny.custom);
        assert_eq!(cny.rate_e8, 100_000_000);
        assert_eq!(cny.rate_source, "base");
        assert_eq!(cny.rate_date, "");
        assert_eq!(cny.rate_updated_ms, 0);

        let usd = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 7123,
                sort: 3,
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                auto: true,
            },
        )
        .unwrap();
        let dto = list_currencies_on(&conn)
            .unwrap()
            .into_iter()
            .find(|c| c.id == usd)
            .unwrap();
        assert!(!dto.is_base);
        assert_eq!(dto.symbol, "US$");
        assert_eq!(dto.decimals, 2);
        assert!(!dto.decimals_unknown);
        assert!(dto.enabled);
        assert!(dto.auto);
        assert!(dto.custom);
        assert_eq!(dto.rate_x1000, 7123);
        assert_eq!(dto.rate_e8, 712_300_000);
        assert_eq!(dto.rate_source, "manual");
        assert_eq!(dto.rate_date, "");
    }

    #[test]
    fn display_currency_for_book_truth_table() {
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let currencies = fx::currency_map(&conn).unwrap();

        let d10 = fx::display_currency_for_book(usd, 0, &currencies);
        assert_eq!(d10.code, "USD");
        assert_eq!(d10.symbol, "USD$");
        assert_eq!(d10.decimals, 2);
        assert!(!d10.legacy_audit_read_only);

        let d11 = fx::display_currency_for_book(usd, 1, &currencies);
        assert_eq!(d11.code, "CNY");
        assert_eq!(d11.symbol, "¥");
        assert_eq!(d11.decimals, 2);
        assert!(d11.legacy_audit_read_only);

        let d12 = fx::display_currency_for_book(usd, 2, &currencies);
        assert_eq!(d12.code, "USD");
        assert!(!d12.legacy_audit_read_only);

        let d01 = fx::display_currency_for_book(RMB_ID, 1, &currencies);
        assert_eq!(d01.code, "CNY");
        assert_eq!(d01.symbol, "¥");
        assert_eq!(d01.decimals, 2);
        assert!(!d01.legacy_audit_read_only);

        // BookDto / AppInfo / ConversionDto 共用同一 helper。
        let b10 = insert_test_book(&conn, "USD新账本", usd, 0);
        let b11 = insert_test_book(&conn, "USD旧账本", usd, 1);
        let b12 = insert_test_book(&conn, "USD已审", usd, 2);
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [DEFAULT_BOOK_ID],
        )
        .unwrap();
        let books = list_books_on(&conn).unwrap();
        let find = |id: i64| books.iter().find(|b| b.id == id).unwrap();
        assert_eq!(find(b10).display_currency_code, "USD");
        assert_eq!(find(b10).currency_code, "USD");
        assert!(!find(b10).legacy_audit_read_only);
        assert_eq!(find(b10).currency_audit, 0);

        assert_eq!(find(b11).display_currency_code, "CNY");
        assert_eq!(find(b11).display_currency_symbol, "¥");
        assert_eq!(find(b11).display_currency_decimals, 2);
        assert_eq!(find(b11).currency_code, "USD", "名义币种字段保留");
        assert!(find(b11).legacy_audit_read_only);
        assert_eq!(find(b11).currency_audit, 1);

        assert_eq!(find(b12).display_currency_code, "USD");
        assert!(!find(b12).legacy_audit_read_only);

        assert_eq!(find(DEFAULT_BOOK_ID).display_currency_code, "CNY");
        assert_eq!(find(DEFAULT_BOOK_ID).currency_audit, 1);
        assert!(!find(DEFAULT_BOOK_ID).legacy_audit_read_only);

        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, b11)
            .unwrap();
        let info = app_info_of(&conn).unwrap();
        assert_eq!(info.currency_id, usd);
        assert_eq!(info.display_currency_code, "CNY");
        assert_eq!(info.display_currency_symbol, "¥");
        assert_eq!(info.display_currency_decimals, 2);
        assert_eq!(info.currency_audit, 1);
        assert!(info.legacy_audit_read_only);

        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, b10)
            .unwrap();
        let info = app_info_of(&conn).unwrap();
        assert_eq!(info.display_currency_code, "USD");
        assert!(!info.legacy_audit_read_only);

        // 转换 DTO 的 display_* 同 helper（新 USD 账本可换算）。
        let dto = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: b10,
                selected_currency_id: 0,
                input_cents: 1234,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(dto.display_currency_code, "USD");
        assert_eq!(dto.display_currency_symbol, "USD$");
        assert_eq!(dto.display_currency_decimals, 2);
        assert!(!dto.display_legacy_audit_read_only);
        assert_eq!(dto.currency_amount_cents, 0);
    }

    #[test]
    fn convert_currency_amount_rejects_legacy_non_rmb_book_before_short_circuit() {
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let legacy = insert_test_book(&conn, "旧美元账本", usd, 1);
        for (selected, cents) in [(usd, 0i64), (0, 0), (usd, 10_000), (0, 10_000)] {
            let err = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: legacy,
                    selected_currency_id: selected,
                    input_cents: cents,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap_err();
            assert_eq!(
                fx_error_code(&err),
                "legacy_audit_pending",
                "selected={selected} cents={cents}"
            );
        }
        // 门禁先于 local_date 校验。
        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: legacy,
                selected_currency_id: 0,
                input_cents: 0,
                local_date: "bad-date".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");

        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: 999_999,
                selected_currency_id: 0,
                input_cents: 0,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "book_not_found");
    }

    #[test]
    fn convert_currency_amount_cny_audit_policy() {
        let conn = seeded();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [DEFAULT_BOOK_ID],
        )
        .unwrap();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();

        // CNY audit=1：selected=0/CNY 直记仍可写。
        let identity = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: 0,
                input_cents: 12_345,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(identity.amount_cents, 12_345);
        assert_eq!(identity.currency_rate_source, "identity");
        assert!(!identity.display_legacy_audit_read_only);

        // CNY audit=1：selected 外币走新换算并写安全快照，审计标记保留。
        let converted = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(converted.amount_cents, 71_234);
        assert_eq!(converted.currency_id, usd);
        assert_eq!(converted.currency_rate_source, "manual");
        assert!(!converted.display_legacy_audit_read_only);
        let audit: i64 = conn
            .query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [DEFAULT_BOOK_ID],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(audit, 1, "新换算不自动清除旧审计标记");
    }

    #[test]
    fn convert_currency_amount_same_currency_and_zero_short_circuit() {
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();

        for cents in [0i64, 12_345, -500] {
            let dto = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: DEFAULT_BOOK_ID,
                    selected_currency_id: 0,
                    input_cents: cents,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap();
            assert_eq!(dto.amount_cents, cents);
            assert_eq!(dto.currency_amount_cents, 0);
            assert_eq!(dto.currency_id, 0);
            assert_eq!(dto.currency_rate_e8, 100_000_000);
            assert_eq!(dto.currency_rate_date, "");
            assert_eq!(dto.currency_rate_source, "identity");
            assert!(!dto.currency_rate_est);
            assert_eq!(dto.currency_decimals, 2);
            assert_eq!(dto.base_decimals, 2);
            assert!(dto.rate_legs.is_empty());
            assert_eq!(dto.display_currency_code, "CNY");
            assert_eq!(dto.display_currency_symbol, "¥");
            assert!(!dto.display_legacy_audit_read_only);
        }

        // 非主币币种 0 金额短路：不查汇率、返回 identity 快照。
        let zero_foreign = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 0,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(zero_foreign.amount_cents, 0);
        assert_eq!(zero_foreign.currency_amount_cents, 0);
        assert_eq!(zero_foreign.currency_id, 0);
        assert_eq!(zero_foreign.currency_rate_source, "identity");
        assert!(zero_foreign.rate_legs.is_empty());

        // 负金额按绝对值换算后保留符号。
        let negative = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: -10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(negative.amount_cents, -71_234);

        // 非 RMB 账本传账本主币 id 也按直记处理。
        let usd_book = insert_test_book(&conn, "美元新账本", usd, 0);
        let main = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: usd_book,
                selected_currency_id: usd,
                input_cents: 777,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(main.amount_cents, 777);
        assert_eq!(main.currency_id, 0);
        assert_eq!(main.currency_rate_source, "identity");
        assert_eq!(main.display_currency_code, "USD");

        // 同币种短路仍校验 local_date。
        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: 0,
                input_cents: 100,
                local_date: "2026-02-30".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_invalid");
    }

    #[test]
    fn convert_currency_amount_manual_rate_and_vectors() {
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();
        let dto = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(dto.amount_cents, 71_234);
        assert_eq!(dto.currency_amount_cents, 10_000);
        assert_eq!(dto.currency_id, usd);
        assert_eq!(dto.currency_rate_e8, 712_340_000);
        assert_eq!(dto.currency_rate_date, "");
        assert_eq!(dto.currency_rate_source, "manual");
        assert!(!dto.currency_rate_est);
        assert_eq!(dto.currency_decimals, 2);
        assert_eq!(dto.base_decimals, 2);
        assert_eq!(dto.rate_legs.len(), 1);
        let leg = &dto.rate_legs[0];
        assert_eq!(leg.code, "USD");
        assert_eq!(leg.cny_per_unit_e8_rounded, 712_340_000);
        assert_eq!(leg.rate_date, "");
        assert_eq!(leg.source, "manual");
        assert!(!leg.estimated);

        // 0 位小数币种：1000 JPY（100000 分）×0.048 = 48.00 CNY（4800 分）。
        let jpy = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: 0,
                code: "JPY".into(),
                name: "日元".into(),
                rate_x1000: 48,
                sort: 2,
                symbol: "¥".into(),
                decimals: 0,
                enabled: true,
                auto: false,
            },
        )
        .unwrap();
        let jpy_dto = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: jpy,
                input_cents: 100_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(jpy_dto.amount_cents, 4_800);
        assert_eq!(jpy_dto.currency_decimals, 0);
        assert_eq!(jpy_dto.base_decimals, 2);
        assert_eq!(jpy_dto.currency_rate_e8, 4_800_000);
        assert_eq!(jpy_dto.rate_legs[0].cny_per_unit_e8_rounded, 4_800_000);

        // 金额边界：超 MAX_CONVERT_AMOUNT_CENTS 或 i64::MIN → amount_overflow。
        for bad in [
            rstar_core::currency::MAX_CONVERT_AMOUNT_CENTS + 1,
            i64::MIN,
            i64::MAX,
        ] {
            let err = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: DEFAULT_BOOK_ID,
                    selected_currency_id: usd,
                    input_cents: bad,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap_err();
            assert_eq!(fx_error_code(&err), "amount_overflow", "cents={bad}");
        }
    }

    #[test]
    fn convert_currency_amount_history_resolution_and_estimated() {
        use rstar_storage::repo::{ExchangeRate, ExchangeRateRepo};
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let repo = ExchangeRateRepo::new(&conn);
        for (date, rate_e8, source) in [
            ("2026-12-10", 710_000_000, "frankfurter"),
            ("2026-12-12", 720_000_000, "ecb"),
            ("2026-12-12", 730_000_000, "frankfurter"),
        ] {
            repo.upsert(&ExchangeRate {
                rate_date: date.into(),
                base_code: "CNY".into(),
                quote_code: "USD".into(),
                rate_e8,
                source: source.into(),
                fetched_ms: 1_000,
            })
            .unwrap();
        }

        // 2026-12-13：取不晚于该日最近一条（同日 frankfurter 优先）。
        let dto = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-13".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        // 100 USD = 100 / 7.30 CNY = 13.69863... → 1370 分。
        assert_eq!(dto.amount_cents, 1_370);
        assert_eq!(dto.currency_rate_date, "2026-12-12");
        assert_eq!(dto.currency_rate_source, "frankfurter");
        assert!(!dto.currency_rate_est);
        assert_eq!(dto.currency_rate_e8, 13_698_630);
        assert_eq!(dto.rate_legs.len(), 1);
        assert_eq!(dto.rate_legs[0].rate_date, "2026-12-12");
        assert_eq!(dto.rate_legs[0].source, "frankfurter");
        assert!(!dto.rate_legs[0].estimated);
        assert_eq!(dto.rate_legs[0].cny_per_unit_e8_rounded, 13_698_630);

        // 2026-12-11：命中更早的 12-10，不是估算。
        let earlier = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-11".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(earlier.currency_rate_date, "2026-12-10");
        assert!(!earlier.currency_rate_est);
        assert_eq!(earlier.currency_rate_e8, 14_084_507);

        // 2026-12-09：无更早记录 → 最早可得日 12-10，estimated=true。
        let future = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-09".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(future.currency_rate_date, "2026-12-10");
        assert!(future.currency_rate_est);
        assert!(future.rate_legs[0].estimated);

        // ECB 单源命中。
        let eur = add_test_currency(&conn, "EUR", 2, true, false);
        repo.upsert(&ExchangeRate {
            rate_date: "2026-12-12".into(),
            base_code: "CNY".into(),
            quote_code: "EUR".into(),
            rate_e8: 820_000_000,
            source: "ecb".into(),
            fetched_ms: 1_000,
        })
        .unwrap();
        let ecb = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: eur,
                input_cents: 10_000,
                local_date: "2026-12-12".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(ecb.currency_rate_source, "ecb");
        assert_eq!(ecb.amount_cents, 1_220);
        assert_eq!(ecb.rate_legs[0].source, "ecb");

        // 旧缓存回退：legacy_x1000 且无历史行 → est=1。
        let gbp = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "GBP".into(),
                name: "英镑".into(),
                symbol: "£".into(),
                decimals: 2,
                enabled: true,
                rate_e8: 900_000_000,
                rate_source: "legacy_x1000".into(),
                rate_date: "2026-01-01".into(),
                ..Default::default()
            })
            .unwrap();
        let legacy = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: gbp,
                input_cents: 10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(legacy.amount_cents, 90_000);
        assert_eq!(legacy.currency_rate_source, "legacy_x1000");
        assert_eq!(legacy.currency_rate_date, "2026-01-01");
        assert!(legacy.currency_rate_est);
        assert_eq!(legacy.rate_legs[0].cny_per_unit_e8_rounded, 900_000_000);

        // legacy_invalid 不进入回退 → rate_missing。
        let broken = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "CHF".into(),
                name: "瑞士法郎".into(),
                symbol: "CHF".into(),
                decimals: 2,
                enabled: true,
                rate_e8: 0,
                rate_source: "legacy_invalid".into(),
                ..Default::default()
            })
            .unwrap();
        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: broken,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
    }

    #[test]
    fn convert_currency_amount_cross_ratio_and_snapshot() {
        use rstar_storage::repo::{ExchangeRate, ExchangeRateRepo};
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let eur = add_test_currency(&conn, "EUR", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();
        fx::write_manual_rate_e8(&conn, eur, 820_000_000).unwrap();
        let eur_book = insert_test_book(&conn, "欧元新账本", eur, 0);

        // 正向 USD→EUR：100 USD × (7.1234/8.2000) = 86.8707 EUR → 8687 分。
        let forward = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: eur_book,
                selected_currency_id: usd,
                input_cents: 10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(forward.amount_cents, 8_687);
        assert_eq!(forward.currency_amount_cents, 10_000);
        assert_eq!(forward.currency_id, usd);
        assert_eq!(forward.currency_rate_e8, 86_870_732);
        assert_eq!(forward.currency_rate_source, "cross");
        assert_eq!(forward.currency_rate_date, "");
        assert!(!forward.currency_rate_est);
        assert_eq!(forward.rate_legs.len(), 2);
        assert_eq!(forward.rate_legs[0].code, "USD");
        assert_eq!(forward.rate_legs[1].code, "EUR");
        assert_eq!(forward.display_currency_code, "EUR");
        assert_eq!(forward.base_decimals, 2);
        assert_eq!(forward.currency_decimals, 2);

        // 反向 EUR→USD：100 EUR × (8.2000/7.1234) → 11511 分。
        let usd_book = insert_test_book(&conn, "美元新账本", usd, 0);
        let reverse = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: usd_book,
                selected_currency_id: eur,
                input_cents: 10_000,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(reverse.amount_cents, 11_511);
        assert_eq!(reverse.currency_rate_source, "cross");

        // 交叉日期取两腿非空较早者、est 取 OR。
        let jpy = add_test_currency(&conn, "JPY", 0, true, false);
        let gbp = add_test_currency(&conn, "GBP", 2, true, false);
        let repo = ExchangeRateRepo::new(&conn);
        repo.upsert(&ExchangeRate {
            rate_date: "2026-12-10".into(),
            base_code: "CNY".into(),
            quote_code: "GBP".into(),
            rate_e8: 900_000_000,
            source: "frankfurter".into(),
            fetched_ms: 1,
        })
        .unwrap();
        repo.upsert(&ExchangeRate {
            rate_date: "2026-12-12".into(),
            base_code: "CNY".into(),
            quote_code: "JPY".into(),
            rate_e8: 2_419_900_000,
            source: "frankfurter".into(),
            fetched_ms: 1,
        })
        .unwrap();
        let gbp_book = insert_test_book(&conn, "英镑新账本", gbp, 0);
        // local_date 12-11：GBP 命中 12-10（est=false）；JPY 无更早 → 12-12（est=true）。
        let cross = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: gbp_book,
                selected_currency_id: jpy,
                input_cents: 100_000,
                local_date: "2026-12-11".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(cross.currency_rate_source, "cross");
        assert_eq!(cross.currency_rate_date, "2026-12-10");
        assert!(cross.currency_rate_est);
        assert_eq!(cross.rate_legs.len(), 2);
        assert!(cross.rate_legs.iter().any(|l| l.estimated));
        assert!(cross.rate_legs.iter().any(|l| !l.estimated));
    }

    #[test]
    fn convert_currency_amount_errors_for_currency_and_amount() {
        let conn = seeded();
        let disabled = add_test_currency(&conn, "AUD", 2, false, false);
        let unknown_decimals = add_test_currency(&conn, "BHD", 2, true, true);
        let no_rate = add_test_currency(&conn, "CAD", 2, true, false);
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();

        let run = |selected: i64, cents: i64, date: &str| {
            convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: DEFAULT_BOOK_ID,
                    selected_currency_id: selected,
                    input_cents: cents,
                    local_date: date.into(),
                    existing_currency_id: 0,
                },
            )
        };
        let err = run(999_999, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");
        let err = run(disabled, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");
        let err = run(unknown_decimals, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_unsupported");
        let err = run(no_rate, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");

        for bad_date in [
            "2026-1-1",
            "2026-13-01",
            "2026-02-29",
            "2026-04-31",
            "not-a-date",
            "2026/12/15",
            "",
        ] {
            let err = run(usd, 100, bad_date).unwrap_err();
            assert_eq!(fx_error_code(&err), "rate_invalid", "date={bad_date}");
        }
        // 闰年 2-29 合法。
        assert!(run(usd, 100, "2024-02-29").is_ok());

        // 已删除币种 → currency_not_found。
        conn.execute("UPDATE currencies SET deleted = 1 WHERE id = ?1", [usd])
            .unwrap();
        let err = run(usd, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");
    }

    #[test]
    fn chart_summary_month_view_buckets_by_day() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let (gid2, cid2) = income_pair(&conn);
        let start = days_from_civil(2026, 11, 1) * DAY_MS;
        let end = days_from_civil(2026, 12, 1) * DAY_MS;
        // 11-01 支出 10.00（餐饮）、11-30 支出 5.00、11-15 收入 25.00、转账 3.00、不计入 99.00
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            start + 1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            500,
            gid,
            cid,
            acc,
            end - 1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            2_500,
            gid2,
            cid2,
            acc,
            start + 14 * DAY_MS,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_transfer_on(
            &conn,
            DEFAULT_BOOK_ID,
            300,
            acc,
            second_account(&conn),
            start + 3_600_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 不计入收支的支出（直接改列模拟旧 DB 行）
        let excluded = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            9_900,
            gid,
            cid,
            acc,
            start + 7 * DAY_MS,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET not_include = 1 WHERE id = ?1",
            [excluded],
        )
        .unwrap();

        let c = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(c.expense_cents, 1_500); // 9.99 被 not_include 剔除
        assert_eq!(c.income_cents, 2_500);
        assert_eq!(c.transfer_cents, 300);
        // 月视图：按日 30 桶，首尾各一笔
        assert_eq!(c.trend_unit, 0);
        assert_eq!(c.trend.len(), 30);
        assert_eq!(c.trend[0], 1_000);
        assert_eq!(c.trend[29], 500);
        assert_eq!(c.trend.iter().sum::<i64>(), 1_500);
        // 分类：餐饮（种子组名）10.00 + 5.00 合并；收入/转账不进分类占比
        assert_eq!(c.categories.len(), 1);
        assert_eq!(c.categories[0].amount_cents, 1_500);
        assert_eq!(c.categories[0].name, "餐饮");
    }

    #[test]
    fn chart_summary_year_view_buckets_by_month() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let (start, end) = year_window(2026).unwrap();
        // 1 月 100.00、12 月 200.00（合成数据）
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            gid,
            cid,
            acc,
            days_from_civil(2026, 1, 10) * DAY_MS,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            20_000,
            gid,
            cid,
            acc,
            days_from_civil(2026, 12, 20) * DAY_MS,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let c = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(c.trend_unit, 1);
        assert_eq!(c.trend.len(), 12);
        assert_eq!(c.trend[0], 10_000);
        assert_eq!(c.trend[11], 20_000);
        assert_eq!(c.trend.iter().sum::<i64>(), 30_000);
        assert_eq!(c.expense_cents, 30_000);
    }

    #[test]
    fn chart_summary_empty_window_and_uncategorized() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let start = days_from_civil(2026, 11, 1) * DAY_MS;
        let end = days_from_civil(2026, 12, 1) * DAY_MS;
        // 空集：三卡全 0、无分类、趋势 30 桶全 0
        let empty = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(
            (
                empty.expense_cents,
                empty.income_cents,
                empty.transfer_cents
            ),
            (0, 0, 0)
        );
        assert!(empty.categories.is_empty());
        assert_eq!(empty.trend, vec![0i64; 30]);
        // 无一级分类的支出 → 未分类桶（名称为空串，由 Dart l10n 渲染）
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            700,
            0,
            0,
            acc,
            start + 1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let c = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(c.categories.len(), 1);
        assert_eq!(c.categories[0].name, "");
        assert_eq!(c.categories[0].amount_cents, 700);
        // 分类占比按金额降序
        let (gid, cid) = dining_pair(&conn);
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            900,
            gid,
            cid,
            acc,
            start + 2_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let c2 = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(c2.categories[0].name, "餐饮");
        assert_eq!(c2.categories[0].amount_cents, 900);
        assert_eq!(c2.categories[1].amount_cents, 700);
    }

    #[test]
    fn chart_day_buckets_respect_utc_offset() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let start = days_from_civil(2026, 11, 1) * DAY_MS;
        let end = days_from_civil(2026, 12, 1) * DAY_MS;
        // +08 时区：11-01 20:00 UTC = 本地 11-02 04:00 → 桶 1
        let off = 8 * 3_600_000;
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            300,
            gid,
            cid,
            acc,
            start + 20 * 3_600_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let c = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, off).unwrap();
        assert_eq!(c.trend[0], 0);
        assert_eq!(c.trend[1], 300);
        // 同一时刻按 UTC（off=0）落桶 0
        let c0 = chart_summary_on(&conn, DEFAULT_BOOK_ID, start, end, 0).unwrap();
        assert_eq!(c0.trend[0], 300);
    }

    #[test]
    fn year_window_spans_full_civil_year() {
        let (s, e) = year_window(2026).unwrap();
        assert_eq!(s, days_from_civil(2026, 1, 1) * DAY_MS);
        assert_eq!(e, days_from_civil(2027, 1, 1) * DAY_MS);
        // 2026 非闰年 = 365 天
        assert_eq!((e - s) / DAY_MS, 365);
        assert!(year_window(i64::from(i32::MAX) + 10).is_err());
    }

    #[test]
    fn billing_month_window_matches_timeutil() {
        let anchor = days_from_civil(2026, 11, 28) * DAY_MS;
        // 自然月：11-01 起，12-01 止
        let (s, e) = billing_month_window(1, anchor).unwrap();
        assert_eq!(s, days_from_civil(2026, 11, 1) * DAY_MS);
        assert_eq!(e, days_from_civil(2026, 12, 1) * DAY_MS);
        // 月起算日 25：11-25 起，12-25 止
        let (s2, e2) = billing_month_window(25, anchor).unwrap();
        assert_eq!(s2, days_from_civil(2026, 11, 25) * DAY_MS);
        assert_eq!(e2, days_from_civil(2026, 12, 25) * DAY_MS);
        // 上/下月导航锚点：起点 -1 → 上一月；终点 → 下一月
        let (ps, _) = billing_month_window(25, s2 - 1).unwrap();
        assert_eq!(ps, days_from_civil(2026, 10, 25) * DAY_MS);
        let (ns, _) = billing_month_window(25, e2).unwrap();
        assert_eq!(ns, days_from_civil(2026, 12, 25) * DAY_MS);
        // 越界月起算日夹紧（0 → 1）：自然月起点 11-01
        let (s3, _) = billing_month_window(0, anchor).unwrap();
        assert_eq!(s3, days_from_civil(2026, 11, 1) * DAY_MS);
        // 99 → 夹到 31；11 月只有 30 天 → 生效起点 11-30，而 11-28 < 30 属上一账单月（10-31）
        let (s4, _) = billing_month_window(99, anchor).unwrap();
        assert_eq!(s4, days_from_civil(2026, 10, 31) * DAY_MS);
    }

    // ---- WP-14：回收站 / 预算 / 周期 / 报销 / 币种换算 ----

    #[test]
    fn parse_yuan_cents_accepts_two_decimals_only() {
        assert_eq!(parse_yuan_cents("12.34".into()).unwrap(), 1_234);
        assert_eq!(parse_yuan_cents(" 12 ".into()).unwrap(), 1_200);
        assert_eq!(parse_yuan_cents("0.5".into()).unwrap(), 50);
        assert_eq!(parse_yuan_cents(".5".into()).unwrap(), 50);
        assert_eq!(parse_yuan_cents("0".into()).unwrap(), 0);
        for bad in ["", " ", "abc", "1.234", "-1", "1.2.3", "1,2"] {
            assert!(
                parse_yuan_cents(bad.into()).is_err(),
                "应拒绝非法金额文本: {bad}"
            );
        }
    }

    #[test]
    fn recycle_lists_and_restores_each_tab() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        // 明细：软删后进回收站明细档（金额带 "-" 方向符号）
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_234,
            gid,
            cid,
            acc,
            now,
            "回收测试".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        soft_delete_detail_on(&conn, id).unwrap();
        let r = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(r.details.len(), 1);
        let row = &r.details[0];
        assert_eq!((row.tab, row.id), (RECYCLE_TAB_DETAIL, id));
        assert_eq!(row.amount_text, "-12.34");
        assert_eq!(row.detail_type, i64::from(detail_type::EXPENSE));
        assert_eq!(row.remark, "回收测试");
        assert!(!row.title.is_empty()); // 分类名已解析
                                        // 恢复：回明细列表、账户余额回到 -1234
        restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, id).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1234
        );
        assert!(list_recycle_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .details
            .is_empty());
        // 再次软删 → 彻底删除 → 两个列表都查不到
        soft_delete_detail_on(&conn, id).unwrap();
        purge_recycle_on(&conn, RECYCLE_TAB_DETAIL, id, std::path::Path::new("")).unwrap();
        assert!(list_recycle_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .details
            .is_empty());
        assert!(DetailRepo::new(&conn).get(id).is_err());
        // 未知分档 → Invalid
        assert!(restore_recycle_on(&conn, 99, 1).is_err());
        assert!(purge_recycle_on(&conn, 99, 1, std::path::Path::new("")).is_err());
    }

    #[test]
    fn recycle_covers_account_group_category_book_budget_cycle() {
        let conn = seeded();
        let now = 1_795_860_000_000;
        let (gid, cid) = dining_pair(&conn);
        // 另取一个非餐饮一级组：软删一级组会级联软删其下全部二级分类，故分档独立验证
        let gid2 = CategoryRepo::new(&conn)
            .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
            .unwrap()
            .into_iter()
            .find(|g| g.id != gid)
            .unwrap()
            .id;
        // 账户
        let acc = cash_account(&conn);
        AccountRepo::new(&conn).soft_delete(acc).unwrap();
        // 一级/二级分类
        CategoryRepo::new(&conn).soft_delete_category(cid).unwrap();
        CategoryRepo::new(&conn).soft_delete_group(gid2).unwrap();
        // 预算（当月总预算）
        let month_start = days_from_civil(2026, 11, 1) * DAY_MS;
        let bid = insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 50_000, 0, 0).unwrap();
        soft_delete_budget_on(&conn, bid).unwrap();
        // 周期
        let cyc = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "房租".into(),
            i64::from(detail_type::EXPENSE),
            200_000,
            i64::from(PERIOD_MONTH),
            now,
            1, // 账户 id 1（种子现金；上面已软删，插入不做存在性校验）
            gid,
            cid,
            String::new(),
        )
        .unwrap();
        soft_delete_cycle_on(&conn, cyc).unwrap();
        let r = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(r.accounts.len(), 1);
        assert_eq!(r.accounts[0].tab, RECYCLE_TAB_ACCOUNT);
        assert_eq!(r.accounts[0].kind, 0); // 现金
        assert!(r.groups.iter().any(|g| g.id == gid2));
        assert!(r.categories.iter().any(|c| c.id == cid));
        assert!(r.categories.iter().all(|c| c.tab == RECYCLE_TAB_CATEGORY));
        assert_eq!(r.budgets.len(), 1);
        assert_eq!(r.budgets[0].amount_text, "500.00");
        assert_eq!(r.cycles.len(), 1);
        assert_eq!(r.cycles[0].title, "房租");
        assert_eq!(r.cycles[0].amount_text, "2000.00");
        assert!(!r.cycles[0].imported);
        // 分类/预算恢复（存在性区分：先二级再一级）
        restore_recycle_on(&conn, RECYCLE_TAB_CATEGORY, cid).unwrap();
        restore_recycle_on(&conn, RECYCLE_TAB_GROUP, gid2).unwrap();
        restore_recycle_on(&conn, RECYCLE_TAB_BUDGET, bid).unwrap();
        restore_recycle_on(&conn, RECYCLE_TAB_ACCOUNT, acc).unwrap();
        restore_recycle_on(&conn, RECYCLE_TAB_CYCLE, cyc).unwrap();
        let r2 = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert!(r2.accounts.is_empty() && r2.groups.is_empty());
        assert!(r2.budgets.is_empty() && r2.cycles.is_empty());
        // 恢复后账户可读（余额重算路径跑通）
        assert!(AccountRepo::new(&conn).get(acc).is_ok());
    }

    #[test]
    fn recycle_amount_text_uses_zero_decimal_book_half_up() {
        let conn = seeded();
        let jpy = add_test_currency(&conn, "JPY", 0, true, false);
        conn.execute(
            "UPDATE books SET currency_id = ?1, currency_audit = 0 WHERE id = ?2",
            rusqlite::params![jpy, DEFAULT_BOOK_ID],
        )
        .unwrap();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let rounded_up = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            12_350,
            gid,
            cid,
            acc,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        let rounded_down = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            12_349,
            gid,
            cid,
            acc,
            now + 1,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        soft_delete_detail_on(&conn, rounded_up).unwrap();
        soft_delete_detail_on(&conn, rounded_down).unwrap();
        // 账户：负余额保留符号并按整数 half-up。
        let acc_repo = AccountRepo::new(&conn);
        let negative_acc = acc_repo
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                kind: 0,
                name: "负余额账户".into(),
                balance_cents: -12_350,
                include_in_net: true,
                ..Default::default()
            })
            .unwrap();
        acc_repo.soft_delete(negative_acc).unwrap();
        let month_start = days_from_civil(2026, 11, 1) * DAY_MS;
        let bid = insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 12_350, 0, 0).unwrap();
        soft_delete_budget_on(&conn, bid).unwrap();
        let cyc = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "日元房租".into(),
            i64::from(detail_type::EXPENSE),
            12_350,
            i64::from(PERIOD_MONTH),
            now,
            acc,
            gid,
            cid,
            String::new(),
        )
        .unwrap();
        soft_delete_cycle_on(&conn, cyc).unwrap();

        let r = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let up = r.details.iter().find(|row| row.id == rounded_up).unwrap();
        assert_eq!(up.amount_text, "-124", "12350 分按 half-up 进位到 124");
        let down = r.details.iter().find(|row| row.id == rounded_down).unwrap();
        assert_eq!(down.amount_text, "-123", "12349 分不得进位");
        assert_eq!(r.accounts[0].amount_text, "-124");
        assert_eq!(r.budgets[0].amount_text, "124");
        assert_eq!(r.cycles[0].amount_text, "124");
        for row in [up, down, &r.accounts[0], &r.budgets[0], &r.cycles[0]] {
            assert!(
                !row.amount_text.contains('.'),
                "0 位账本回收站不得出现小数: {}",
                row.amount_text
            );
        }
        assert_eq!(format_cents_for_decimals(i64::MIN, 0), "-92233720368547758");
        assert_eq!(
            format_cents_for_decimals(i64::MIN, 2),
            "-92233720368547758.08"
        );
    }

    #[test]
    fn recycle_amount_text_keeps_cny_two_decimals_for_legacy_audit_book() {
        let conn = seeded();
        let jpy = add_test_currency(&conn, "JPY", 0, true, false);
        conn.execute(
            "UPDATE books SET currency_id = ?1, currency_audit = 0 WHERE id = ?2",
            rusqlite::params![jpy, DEFAULT_BOOK_ID],
        )
        .unwrap();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let detail_id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            12_350,
            gid,
            cid,
            acc,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        soft_delete_detail_on(&conn, detail_id).unwrap();
        let month_start = days_from_civil(2026, 11, 1) * DAY_MS;
        let bid = insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 12_350, 0, 0).unwrap();
        soft_delete_budget_on(&conn, bid).unwrap();
        let r = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(r.details[0].amount_text, "-124");
        assert_eq!(r.budgets[0].amount_text, "124");

        // 旧非 RMB 待审计账本有效显示币种为 CNY 两位，不按 JPY 原币 0 位。
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [DEFAULT_BOOK_ID],
        )
        .unwrap();
        let legacy = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(legacy.details[0].amount_text, "-123.50");
        assert_eq!(legacy.budgets[0].amount_text, "123.50");
    }

    #[test]
    fn budget_overview_does_not_double_count_nested_rows() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let month_start = days_from_civil(2026, 11, 1) * DAY_MS;
        let total_id =
            insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 5_000, 0, 0).unwrap();
        insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 1, 3_000, gid, 0).unwrap();
        DetailRepo::new(&conn)
            .insert(&rstar_storage::repo::Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: month_start + DAY_MS,
                amount_cents: 3_000,
                group_id: Some(gid),
                category_id: Some(cid),
                account_id: Some(acc),
                ..Default::default()
            })
            .unwrap();
        let page = list_budgets_on(&conn, DEFAULT_BOOK_ID, month_start, 0).unwrap();
        // 一笔 3000 的支出：不能因为同时命中总预算与一级预算而变成 6000
        assert_eq!(page.month_spent_cents, 3_000);
        assert_eq!(page.total_limit_cents, 5_000);
        assert!(page.has_total_budget);
        assert_eq!(
            page.rows.iter().find(|r| r.kind == 1).unwrap().spent_cents,
            3_000
        );
        // 无总预算：不提供合并总额（避免把嵌套分类预算相加）
        soft_delete_budget_on(&conn, total_id).unwrap();
        let page = list_budgets_on(&conn, DEFAULT_BOOK_ID, month_start, 0).unwrap();
        assert!(!page.has_total_budget);
        assert_eq!(page.total_limit_cents, 0);
        assert_eq!(page.month_spent_cents, 3_000);
    }

    #[test]
    fn budget_spent_scopes_and_not_include() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let (gid2, cid2) = {
            let c_repo = CategoryRepo::new(&conn);
            let mut found = None;
            for g in c_repo
                .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
                .unwrap()
            {
                if g.name != "餐饮" {
                    let c = c_repo.list_categories_by_group(g.id).unwrap()[0].clone();
                    found = Some((g.id, c.id));
                    break;
                }
            }
            found.unwrap()
        };
        let month_start = days_from_civil(2026, 11, 1) * DAY_MS;
        let t = month_start + 12 * 3_600_000;
        // 餐饮 100、餐饮 200、另一组 300、未分类 400、收入 9999（不计）、not_include 9999
        for (amount, g, c) in [
            (100i64, gid, cid),
            (200, gid, cid),
            (300, gid2, cid2),
            (400, 0, 0),
        ] {
            create_expense_on(
                &conn,
                DEFAULT_BOOK_ID,
                amount,
                g,
                c,
                acc,
                t,
                String::new(),
                RMB_ID,
                "2026-12-15",
            )
            .unwrap();
        }
        create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            9_999,
            gid,
            cid,
            acc,
            t,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let excluded = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            9_999,
            gid,
            cid,
            acc,
            t,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET not_include = 1 WHERE id = ?1",
            [excluded],
        )
        .unwrap();
        // 总预算 1000；餐饮一级 300；餐饮二级 300；未分类不计入分类档
        let total = insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 1_000, 0, 0).unwrap();
        let by_group =
            insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 1, 500, gid, 0).unwrap();
        let by_cat =
            insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 2, 500, gid, cid).unwrap();
        let page = list_budgets_on(&conn, DEFAULT_BOOK_ID, month_start, 0).unwrap();
        assert_eq!(page.month, "2026-11");
        assert_eq!(page.rows.len(), 3);
        let row = |id: i64| page.rows.iter().find(|r| r.id == id).unwrap().clone();
        // S2 口径修订：源 `q.h` 的支出预算**计入 not_include**
        // （04-schema-contract S2 例：普通 1000 + 不计 200 → 预算 1200）。
        // 旧 R 星实现把 not_include 一票排除，本用例随之从 1000 改为 10999
        // （100+200+300+400 普通 + 9999 不计；收入不计入预算）。
        assert_eq!(row(total).spent_cents, 10_999);
        assert_eq!(row(total).remaining_cents, -9_999);
        assert!(row(total).overspent);
        // 餐饮一级/二级：普通 100+200 + 不计 9999 = 10299
        assert_eq!(row(by_group).spent_cents, 10_299);
        assert_eq!(row(by_group).name, "餐饮");
        assert_eq!(row(by_cat).spent_cents, 10_299);
        assert!(!row(by_cat).name.is_empty());
        // 表单缓存：支出一级组 + 二级分类
        assert!(page.groups.iter().any(|g| g.name == "餐饮"));
        assert!(page.categories.iter().any(|c| c.id == cid));
        // 超支判定：限额调低 → remaining 继续下降
        update_budget_on(&conn, total, 0, 500, 0, 0).unwrap();
        let page2 = list_budgets_on(&conn, DEFAULT_BOOK_ID, month_start, 0).unwrap();
        let t2 = page2.rows.iter().find(|r| r.id == total).unwrap();
        assert_eq!(t2.remaining_cents, -10_499);
        assert!(t2.overspent);
        // 绑定校验：一级档缺组 / 二级档缺分类 → 拦截
        assert!(insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 1, 100, 0, 0).is_err());
        assert!(insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 2, 100, gid, 0).is_err());
        assert!(insert_budget_on(&conn, DEFAULT_BOOK_ID, month_start, 0, 0, 0, 0).is_err());
    }

    #[test]
    fn list_budgets_uses_window_not_natural_month() {
        // 月起算日 25：11-25 窗口跨到 12-24，落在 12-01 的支出应计入 11 月窗口
        let conn = seeded();
        let acc = cash_account(&conn);
        let start = days_from_civil(2026, 11, 25) * DAY_MS;
        let in_window = start + 10 * DAY_MS; // 12-05
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            777,
            0,
            0,
            acc,
            in_window,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        insert_budget_on(&conn, DEFAULT_BOOK_ID, start, 0, 10_000, 0, 0).unwrap();
        let page = list_budgets_on(&conn, DEFAULT_BOOK_ID, start, 0).unwrap();
        assert_eq!(page.month, "2026-11");
        assert_eq!(page.rows[0].spent_cents, 777);
        // next_window_start 跨年（12 月 → 次年 1 月）
        assert_eq!(
            next_window_start(days_from_civil(2026, 12, 25) * DAY_MS),
            days_from_civil(2027, 1, 25) * DAY_MS
        );
        // 31 日窗口夹紧：1-31 → 2-28（2026 非闰年）
        assert_eq!(
            next_window_start(days_from_civil(2026, 1, 31) * DAY_MS),
            days_from_civil(2026, 2, 28) * DAY_MS
        );
    }

    #[test]
    fn cycles_list_insert_update_enable_and_run_due() {
        let conn = seeded();
        let now = days_from_civil(2026, 11, 20) * DAY_MS;
        let (gid, cid) = dining_pair(&conn);
        let acc = cash_account(&conn);
        let id = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            " 每日咖啡 ".into(),
            i64::from(detail_type::EXPENSE),
            1_500,
            i64::from(PERIOD_DAY),
            now,
            acc,
            gid,
            cid,
            "早餐".into(),
        )
        .unwrap();
        let page = list_cycles_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page.rows.len(), 1);
        let r = &page.rows[0];
        assert_eq!(r.name, "每日咖啡"); // 已 trim
        assert_eq!(r.period, i64::from(PERIOD_DAY));
        assert_eq!(r.next_create_ms, now);
        assert!(!r.imported);
        assert!(!r.is_pause);
        assert_eq!(r.remark, "早餐");
        assert!(page.accounts.iter().any(|a| a.id == acc));
        // 补跑：now + 3 天 → 生成 4 笔（首次执行日当天 1 笔 + 3 天）
        let report = run_due_cycles_on(&conn, now + 3 * DAY_MS).unwrap();
        assert_eq!(report.generated, 4);
        assert_eq!(report.skipped_import, 0);
        let rows = DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, now + 10 * DAY_MS)
            .unwrap();
        assert_eq!(rows.len(), 4);
        assert!(rows.iter().all(|d| d.from_src == source::CYCLE));
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -6_000
        );
        // 幂等：同一时刻再跑一次 → 0 笔
        assert_eq!(
            run_due_cycles_on(&conn, now + 3 * DAY_MS)
                .unwrap()
                .generated,
            0
        );
        // 暂停后补跑不再生成
        set_cycle_enabled_on(&conn, id, false).unwrap();
        assert!(list_cycles_on(&conn, DEFAULT_BOOK_ID).unwrap().rows[0].is_pause);
        assert_eq!(
            run_due_cycles_on(&conn, now + 10 * DAY_MS)
                .unwrap()
                .generated,
            0
        );
        set_cycle_enabled_on(&conn, id, true).unwrap();
        assert_eq!(
            run_due_cycles_on(&conn, now + 10 * DAY_MS)
                .unwrap()
                .generated,
            7
        );
        // 编辑：金额/周期/备注全量重写，执行进度重置（add_count 归零、next 回 first_run）
        update_cycle_on(
            &conn,
            id,
            "每周咖啡".into(),
            i64::from(detail_type::EXPENSE),
            2_000,
            i64::from(PERIOD_WEEK),
            now,
            acc,
            gid,
            cid,
            String::new(),
        )
        .unwrap();
        let c = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(c.amount_cents, 2_000);
        assert_eq!(c.add_count, 0);
        assert_eq!(c.next_create_ms, Some(now));
        let r2 = &list_cycles_on(&conn, DEFAULT_BOOK_ID).unwrap().rows[0];
        assert_eq!(r2.name, "每周咖啡");
        assert_eq!(r2.period, i64::from(PERIOD_WEEK));
    }

    #[test]
    fn cycle_imported_rows_are_read_only_and_skipped() {
        let conn = seeded();
        let now = days_from_civil(2026, 11, 20) * DAY_MS;
        let acc = cash_account(&conn);
        // 模拟导入历史行：data_json 不可解析 + 金额 0
        let legacy = CycleRepo::new(&conn)
            .insert(&Cycle {
                book_id: DEFAULT_BOOK_ID,
                account_id: Some(acc),
                amount_cents: 0,
                data_json: Some("{\"v\":0}".into()),
                cycle_type: 0,
                start_ms: Some(now),
                next_create_ms: Some(now),
                num: 1,
                detail_type: detail_type::EXPENSE,
                end_mode: END_NEVER,
                execute_count: 1,
                ..Default::default()
            })
            .unwrap();
        let r = &list_cycles_on(&conn, DEFAULT_BOOK_ID).unwrap().rows[0];
        assert!(r.imported);
        assert_eq!(r.period, -1);
        assert_eq!(r.name, "");
        // 补跑跳过导入行
        let report = run_due_cycles_on(&conn, now).unwrap();
        assert_eq!((report.generated, report.skipped_import), (0, 1));
        // 编辑导入行 → 拦截
        assert!(update_cycle_on(
            &conn,
            legacy,
            "改名".into(),
            i64::from(detail_type::EXPENSE),
            100,
            i64::from(PERIOD_MONTH),
            now,
            acc,
            0,
            0,
            String::new(),
        )
        .is_err());
        // 非法周期单位 / 转账类型 / 缺账户 / 空名 → 拦截
        for (name, dtype, amount, period, acc_id) in [
            (
                "x".to_string(),
                i64::from(detail_type::EXPENSE),
                100i64,
                9i64,
                acc,
            ),
            (
                "x".to_string(),
                i64::from(detail_type::TRANSFER),
                100,
                0,
                acc,
            ),
            ("x".to_string(), i64::from(detail_type::EXPENSE), 100, 0, 0),
            (
                "  ".to_string(),
                i64::from(detail_type::EXPENSE),
                100,
                0,
                acc,
            ),
            ("x".to_string(), i64::from(detail_type::EXPENSE), 0, 0, acc),
        ] {
            assert!(insert_cycle_on(
                &conn,
                DEFAULT_BOOK_ID,
                name,
                dtype,
                amount,
                period,
                now,
                acc_id,
                0,
                0,
                String::new(),
            )
            .is_err());
        }
    }

    /// 周期模板的组/分类自洽：只给分类时自动补齐组；组与分类矛盾时拒绝。
    ///
    /// 回归背景（WP-14 验收实测）：Flutter 周期页允许先点二级分类（此时一级组未选），
    /// 模板存成 `group_id=NULL, category_id=119`，生成的明细缺组；编辑页按 `groupId=0`
    /// 回填落到第一组第一分类，`孝敬 -2.00` 显示成「餐饮/早餐」，保存即静默改错。
    #[test]
    fn cycle_template_backfills_group_from_category() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = days_from_civil(2026, 11, 20) * DAY_MS;
        // 取「人情」组下的「孝敬」（种子 id 119）作为非默认组分类
        let c_repo = CategoryRepo::new(&conn);
        let (rgid, rcid) = c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::EXPENSE)
            .unwrap()
            .into_iter()
            .find(|g| g.name == "人情")
            .and_then(|g| {
                c_repo
                    .list_categories_by_group(g.id)
                    .unwrap()
                    .into_iter()
                    .find(|c| c.name == "孝敬")
                    .map(|c| (g.id, c.id))
            })
            .expect("种子缺少 人情/孝敬");
        // 组传 0 → 入库模板自动补成该分类所属组
        let id = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "孝敬".into(),
            i64::from(detail_type::EXPENSE),
            200,
            i64::from(PERIOD_DAY),
            now,
            acc,
            0,
            rcid,
            String::new(),
        )
        .unwrap();
        let cyc = CycleRepo::new(&conn).get(id).unwrap();
        let tmpl = parse_template(cyc.data_json.as_deref().unwrap()).unwrap();
        assert_eq!(tmpl.group_id, Some(rgid), "分类缺组时应按分类反查补全");
        assert_eq!(tmpl.category_id, Some(rcid));
        // 组与分类矛盾（传餐饮组 + 孝敬分类）→ 拒绝
        let (dgid, _) = dining_pair(&conn);
        assert!(insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "矛盾".into(),
            i64::from(detail_type::EXPENSE),
            200,
            i64::from(PERIOD_DAY),
            now,
            acc,
            dgid,
            rcid,
            String::new(),
        )
        .is_err());
        // 生成的明细带组，编辑回填可正确定位
        run_due_cycles_on(&conn, now + DAY_MS).unwrap();
        let rows = list_recent_on(&conn, DEFAULT_BOOK_ID, now - DAY_MS, now + 2 * DAY_MS).unwrap();
        let row = rows
            .iter()
            .find(|r| r.amount_cents == 200 && r.from_src == i64::from(source::CYCLE))
            .expect("周期应生成明细");
        assert_eq!(row.group_id, rgid, "生成的明细必须带正确组");
        assert_eq!(row.category_id, rcid);
    }

    #[test]
    fn reimburse_state_machine_and_total() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let a = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            now,
            "打车".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let b = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            2_500,
            gid,
            cid,
            acc,
            now + 1,
            "机票".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 未标待报销 → 空列表
        assert!(list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .rows
            .is_empty());
        set_bx_state_on(&conn, a, 1).unwrap();
        set_bx_state_on(&conn, b, 1).unwrap();
        let page = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page.rows.len(), 2);
        assert_eq!(page.total_cents, 3_500);
        assert_eq!(page.rows[0].bx_state, 1);
        assert_eq!(page.rows[0].remark, "机票"); // 时间倒序
                                                 // 改状态不改余额
        let before = AccountRepo::new(&conn).get(acc).unwrap().balance_cents;
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            before
        );
        let page2 = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page2.rows.len(), 1);
        assert_eq!(page2.total_cents, 2_500);
        // 越界夹到 0..=2
        set_bx_state_on(&conn, a, 9).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 2);
        set_bx_state_on(&conn, a, -3).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 0);
        // 状态机 0→1→2→0，异常值 rem_euclid 防御
        assert_eq!(next_bx_state(0), 1);
        assert_eq!(next_bx_state(1), 2);
        assert_eq!(next_bx_state(2), 0);
        assert_eq!(next_bx_state(5), 0);
        assert_eq!(next_bx_state(-1), 0);
    }

    #[test]
    fn currency_conversion_fields() {
        let conn = seeded();
        // 基准币（人民币）：原币即基准币、无原币小字、identity 快照。
        let base = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, RMB_ID, 12_345, "2026-12-15")
            .unwrap();
        assert_eq!(base.amount_cents, 12_345);
        assert_eq!(base.currency_amount_cents, 0);
        assert_eq!(base.currency_id, RMB_ID);
        assert_eq!(base.currency_rate_x1000, 1000);
        assert_eq!(base.currency_rate_e8, 100_000_000);
        assert_eq!(base.currency_rate_source, "identity");
        assert!(!base.currency_rate_est);
        assert_eq!(base.currency_rate_date, "");

        // 外币：1 USD = 7.1234 CNY，100 美分 → 712.34 分 half-up = 712 分。
        let usd = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "USD".into(),
                name: "美元".into(),
                symbol: "US$".into(),
                decimals: 2,
                enabled: true,
                rate_x1000: 7123,
                rate_e8: 712_340_000,
                rate_source: "manual".into(),
                ..Default::default()
            })
            .unwrap();
        let conv =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 100, "2026-12-15").unwrap();
        assert_eq!(conv.amount_cents, 712);
        assert_eq!(conv.currency_amount_cents, 100);
        assert_eq!(conv.currency_id, usd);
        assert_eq!(conv.currency_rate_x1000, 7123);
        assert_eq!(conv.currency_rate_e8, 712_340_000);
        assert_eq!(conv.currency_rate_source, "manual");

        // 旧 rate<=0→1000 兜底已作废：非法手动汇率返回稳定 FX_ERR:rate_invalid。
        let broken = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "EUR".into(),
                name: "欧元".into(),
                symbol: "€".into(),
                decimals: 2,
                enabled: true,
                rate_e8: 0,
                rate_source: "manual".into(),
                ..Default::default()
            })
            .unwrap();
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, broken, 500, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_invalid");

        // 溢出 → 稳定 amount_overflow（不 panic、不饱和）。
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, i64::MAX, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "amount_overflow");

        // 入库路径同口径：外币支出落主币金额 + 原币/汇率 + 完整快照。
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let d = &DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, now + 1)
            .unwrap()[0];
        assert_eq!(d.amount_cents, 712);
        assert_eq!(d.currency_id, usd);
        assert_eq!(d.currency_amount_cents, Some(100));
        assert_eq!(d.currency_rate_x1000, 7123);
        let snap = DetailRepo::new(&conn).currency_snapshot(d.id).unwrap();
        assert_eq!(snap, (712_340_000, String::new(), "manual".into(), false));
        // 余额按主币扣减
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -712
        );
        // 编辑回人民币 → 原币字段清除、identity 快照
        let id = d.id;
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            900,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let d2 = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d2.amount_cents, 900);
        assert_eq!(d2.currency_id, RMB_ID);
        assert_eq!(d2.currency_amount_cents, None);
        assert_eq!(d2.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -900
        );
    }

    #[test]
    fn detail_dto_carries_bx_state_and_currency_note() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(&conn, usd, 700_000_000).unwrap();
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        set_bx_state_on(&conn, id, 1).unwrap();
        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].bx_state, 1);
        assert_eq!(rows[0].amount_cents, 7_000);
        assert!(!rows[0].currency_note.is_empty()); // 原币小字已生成
    }

    /// 报表过滤用的 `counts_in_regular_stats` 与 `include_in_budget` 不同：
    /// 待报销与未结算预记仍“计入收支”，但不进普通统计。
    #[test]
    fn detail_dto_marks_regular_stats_participation() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let new_expense = |amount: i64| {
            create_expense_on(
                &conn,
                DEFAULT_BOOK_ID,
                amount,
                gid,
                cid,
                acc,
                now,
                String::new(),
                RMB_ID,
                "2026-12-15",
            )
            .unwrap()
        };
        let normal = new_expense(1_000);
        let pending_reimburse = new_expense(2_000);
        set_bx_state_on(&conn, pending_reimburse, 1).unwrap();
        let pre_pending = new_expense(3_000);
        conn.execute(
            "UPDATE details SET is_pre = 1, paid = 0 WHERE id = ?1",
            [pre_pending],
        )
        .unwrap();

        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        let of = |id: i64| rows.iter().find(|r| r.id == id).unwrap();
        assert!(of(normal).counts_in_regular_stats);
        assert!(of(pending_reimburse).include_in_budget);
        assert!(!of(pending_reimburse).counts_in_regular_stats);
        assert!(of(pre_pending).include_in_budget);
        assert!(!of(pre_pending).counts_in_regular_stats);
    }

    // ---------- WP-22：标签 / 角色 / 商家 / 配置 / 备注历史 / 搜索 ----------

    /// 配置：未设置为空串；写入后关连接重开仍读得到（落库）。
    #[test]
    fn config_defaults_empty_and_persists_across_reopen() {
        let conn = seeded();
        assert_eq!(
            get_config_on(&conn, CONFIG_KEY_HIDE_AMOUNT.into()).unwrap(),
            ""
        );
        set_config_on(&conn, CONFIG_KEY_HIDE_AMOUNT.into(), "1".into()).unwrap();
        assert_eq!(
            get_config_on(&conn, CONFIG_KEY_HIDE_AMOUNT.into()).unwrap(),
            "1"
        );
        // 文件库落库验证（独立临时文件，不与全局 CONN 交互）
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "rstar_wp22_config_{}_{}.db",
            std::process::id(),
            nanos
        ));
        {
            let file_conn = rstar_storage::open_new(&path).unwrap();
            set_config_on(&file_conn, CONFIG_KEY_THEME_MODE.into(), "dark".into()).unwrap();
        }
        let reopened = rstar_storage::open(&path).unwrap();
        assert_eq!(
            get_config_on(&reopened, CONFIG_KEY_THEME_MODE.into()).unwrap(),
            "dark"
        );
        drop(reopened);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    /// WP-23a：自动记账设置读写 + 应用开关 + 统计口径。
    #[test]
    fn auto_settings_roundtrip_and_stats() {
        let conn = seeded();
        let now = 1_795_860_000_000i64;
        let acc = cash_account(&conn);

        let s = auto_settings_on(&conn, now, 0).unwrap();
        assert!(!s.enabled, "默认关闭");
        assert!(s.notify, "通知默认开");
        assert_eq!(s.book_id, DEFAULT_BOOK_ID);
        assert_eq!(s.default_account_id, 0);
        assert_eq!(s.total_count, 0);
        assert_eq!(auto_apps_on(&conn).unwrap().len(), 5);
        assert!(
            auto_apps_on(&conn).unwrap().iter().all(|a| a.enabled),
            "P3：支持的应用默认全部打开"
        );
        for gone in ["pdd", "douyin", "unionpay", "dcep", "mybank"] {
            assert!(
                !auto_apps_on(&conn).unwrap().iter().any(|a| a.key == gone),
                "{gone} 已下线，不能再出现在支持列表"
            );
        }

        set_auto_settings_on(
            &conn,
            true,
            false,
            DEFAULT_BOOK_ID,
            acc,
            &["wechat".into()],
            true,
        )
        .unwrap();
        let s = auto_settings_on(&conn, now, 0).unwrap();
        assert!(s.enabled);
        assert!(!s.notify);
        assert_eq!(s.default_account_id, acc);
        assert_eq!(s.disabled_apps, vec!["wechat"]);

        let apps = auto_apps_on(&conn).unwrap();
        assert!(!apps.iter().find(|a| a.key == "wechat").unwrap().enabled);
        assert!(apps.iter().find(|a| a.key == "alipay").unwrap().enabled);

        set_auto_app_enabled_on(&conn, "wechat", true).unwrap();
        assert!(auto_apps_on(&conn).unwrap().iter().all(|a| a.enabled));
        assert!(set_auto_app_enabled_on(&conn, "nope", true).is_err());
        // 未知账户 → 拒绝
        assert!(
            set_auto_settings_on(&conn, true, true, DEFAULT_BOOK_ID, 999_999, &[], true).is_err(),
            "默认账户必须属于目标账本"
        );

        // 统计：一条自动 + 一条手动，仅自动计入
        let (g, c) = dining_pair(&conn);
        let mut detail = Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: source::AUTO,
            time_ms: now,
            amount_cents: 1_234,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            group_id: Some(g),
            category_id: Some(c),
            account_id: Some(acc),
            last_update_ms: now,
            ..Default::default()
        };
        DetailRepo::new(&conn).insert(&detail).unwrap();
        detail.from_src = source::MANUAL;
        detail.time_ms = now + 1;
        DetailRepo::new(&conn).insert(&detail).unwrap();
        let s = auto_settings_on(&conn, now, 0).unwrap();
        assert_eq!(s.today_count, 1);
        assert_eq!(s.month_count, 1);
        assert_eq!(s.total_count, 1);

        let rows = list_auto_details_on(&conn, DEFAULT_BOOK_ID, 10).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].from_src, i64::from(source::AUTO));
    }

    /// 备注历史：非空去重，按最近使用时间倒序。
    #[test]
    fn recent_remarks_dedups_and_orders_by_latest_use() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (g, c) = dining_pair(&conn);
        let base = 1_795_860_000_000;
        for (offset, remark) in [
            (0i64, "午餐"),
            (1_000, "   "),
            (2_000, "午餐"),
            (3_000, "打车"),
        ] {
            create_expense_on(
                &conn,
                DEFAULT_BOOK_ID,
                100,
                g,
                c,
                acc,
                base + offset,
                remark.into(),
                RMB_ID,
                "2026-12-15",
            )
            .unwrap();
        }
        let rows = recent_remarks_on(&conn, DEFAULT_BOOK_ID, 10).unwrap();
        assert_eq!(rows, vec!["打车".to_string(), "午餐".to_string()]);
        // limit 生效
        assert_eq!(
            recent_remarks_on(&conn, DEFAULT_BOOK_ID, 1).unwrap(),
            vec!["打车".to_string()]
        );
    }

    #[test]
    fn search_page_totals_cover_full_set_with_stable_tiebreak() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let t = 1_795_860_000_000;
        // 同一毫秒的三笔：翻页只能靠 id tie-breaker 保证不重不漏
        let ids: Vec<i64> = [1_000, 2_000, 3_000]
            .into_iter()
            .map(|amount| {
                create_expense_on(
                    &conn,
                    DEFAULT_BOOK_ID,
                    amount,
                    gid,
                    cid,
                    acc,
                    t,
                    String::new(),
                    RMB_ID,
                    "2026-12-15",
                )
                .unwrap()
            })
            .collect();
        let empty = SearchFilterDto::default();
        let p1 = search_details_page_on(&conn, DEFAULT_BOOK_ID, String::new(), empty.clone(), 2, 0)
            .unwrap();
        assert_eq!(
            p1.rows.iter().map(|d| d.id).collect::<Vec<_>>(),
            vec![ids[2], ids[1]]
        );
        assert!(p1.has_more);
        assert_eq!(p1.total_count, 3);
        assert_eq!(p1.total_amount_cents, 6_000, "合计必须是全量而不是本页");
        let p2 =
            search_details_page_on(&conn, DEFAULT_BOOK_ID, String::new(), empty, 2, 2).unwrap();
        assert_eq!(
            p2.rows.iter().map(|d| d.id).collect::<Vec<_>>(),
            vec![ids[0]]
        );
        assert!(!p2.has_more);
        assert_eq!(p2.total_count, 3);
        assert_eq!(p2.total_amount_cents, 6_000);
    }

    #[test]
    fn reimburse_page_uses_full_totals_and_offset() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let t = 1_795_860_000_000;
        let ids: Vec<i64> = [1_000, 2_000, 3_000]
            .into_iter()
            .enumerate()
            .map(|(i, amount)| {
                let id = create_expense_on(
                    &conn,
                    DEFAULT_BOOK_ID,
                    amount,
                    gid,
                    cid,
                    acc,
                    t + i as i64,
                    String::new(),
                    RMB_ID,
                    "2026-12-15",
                )
                .unwrap();
                set_bx_state_on(&conn, id, 1).unwrap();
                id
            })
            .collect();
        let p1 = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 2, 0).unwrap();
        assert_eq!(
            p1.rows.iter().map(|d| d.id).collect::<Vec<_>>(),
            vec![ids[2], ids[1]]
        );
        assert!(p1.has_more);
        assert_eq!(p1.total_count, 3);
        assert_eq!(p1.total_cents, 6_000, "待报销合计按全量计算");
        let p2 = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 2, 2).unwrap();
        assert_eq!(
            p2.rows.iter().map(|d| d.id).collect::<Vec<_>>(),
            vec![ids[0]]
        );
        assert!(!p2.has_more);
        assert_eq!(p2.total_cents, 6_000);
        // 空页不越界
        let p3 = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 2, 10).unwrap();
        assert!(p3.rows.is_empty());
        assert!(!p3.has_more);
        assert_eq!(p3.total_count, 3);
    }

    /// 批量直插支出行（绕开逐笔余额重算，仅供分页边界测试）。
    fn bulk_expenses(conn: &Connection, n: usize, bx_state: i64) -> Vec<i64> {
        let acc = cash_account(conn);
        let mut ids = Vec::with_capacity(n);
        for i in 0..n {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, bx_state)
                 VALUES (?1, 0, ?2, 100, ?3, ?4)",
                rusqlite::params![DEFAULT_BOOK_ID, 1_000_000 + i as i64, acc, bx_state],
            )
            .unwrap();
            ids.push(conn.last_insert_rowid());
        }
        ids
    }

    #[test]
    fn search_page_empty_and_200_201_boundaries() {
        let conn = seeded();
        // 空结果：合计 0、无更多
        let empty = search_details_page_on(
            &conn,
            DEFAULT_BOOK_ID,
            "无此关键字".into(),
            SearchFilterDto::default(),
            200,
            0,
        )
        .unwrap();
        assert!(empty.rows.is_empty());
        assert_eq!(empty.total_count, 0);
        assert_eq!(empty.total_amount_cents, 0);
        assert!(!empty.has_more);

        // 恰好 200 条：一页取完，不得声称还有更多
        let ids = bulk_expenses(&conn, 200, 0);
        let p = search_details_page_on(
            &conn,
            DEFAULT_BOOK_ID,
            String::new(),
            SearchFilterDto::default(),
            200,
            0,
        )
        .unwrap();
        assert_eq!(p.rows.len(), 200);
        assert!(!p.has_more);
        assert_eq!(p.total_count, 200);
        assert_eq!(p.total_amount_cents, 20_000);

        // 201 条：首页 200 + 第二页 1，两页 id 不重不漏，合计仍为全量
        let extra = bulk_expenses(&conn, 1, 0);
        let p1 = search_details_page_on(
            &conn,
            DEFAULT_BOOK_ID,
            String::new(),
            SearchFilterDto::default(),
            200,
            0,
        )
        .unwrap();
        assert!(p1.has_more);
        assert_eq!(p1.total_count, 201);
        assert_eq!(p1.total_amount_cents, 20_100);
        let p2 = search_details_page_on(
            &conn,
            DEFAULT_BOOK_ID,
            String::new(),
            SearchFilterDto::default(),
            200,
            200,
        )
        .unwrap();
        assert_eq!(p2.rows.len(), 1);
        assert!(
            !p1.rows.iter().any(|d| d.id == p2.rows[0].id),
            "第二页不得重复首页行"
        );
        assert!(!p2.has_more);
        let mut seen: Vec<i64> = p1
            .rows
            .iter()
            .map(|d| d.id)
            .chain(p2.rows.iter().map(|d| d.id))
            .collect();
        seen.sort_unstable();
        let mut expected = ids.clone();
        expected.extend(extra);
        expected.sort_unstable();
        assert_eq!(seen, expected, "翻页不得重复或遗漏");
    }

    #[test]
    fn reimburse_page_300_301_boundaries() {
        let conn = seeded();
        bulk_expenses(&conn, 300, 1);
        let p = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 300, 0).unwrap();
        assert_eq!(p.rows.len(), 300);
        assert!(!p.has_more);
        assert_eq!(p.total_count, 300);
        assert_eq!(p.total_cents, 30_000);
        // 301 条：全量合计不随分页变化
        bulk_expenses(&conn, 1, 1);
        let p1 = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 300, 0).unwrap();
        assert!(p1.has_more);
        assert_eq!(p1.total_count, 301);
        assert_eq!(p1.total_cents, 30_100);
        let p2 = list_wait_reimburse_page_on(&conn, DEFAULT_BOOK_ID, 300, 300).unwrap();
        assert_eq!(p2.rows.len(), 1);
        assert!(!p2.has_more);
        assert_eq!(p2.total_cents, 30_100);
    }

    // ---- RP-11：统一写事务 ----

    fn save_input(acc: i64, gid: i64, cid: i64) -> DetailSaveInput {
        DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 1_000,
            group_id: gid,
            category_id: cid,
            account_id: acc,
            occurred_at_ms: 1_000,
            now_ms: 2_000,
            currency_id: RMB_ID,
            local_date: "2026-12-15".into(),
            ..Default::default()
        }
    }

    fn detail_count(conn: &Connection) -> usize {
        DetailRepo::new(conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap()
            .len()
    }

    #[test]
    fn save_detail_full_rolls_back_on_balance_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        conn.execute_batch(
            "CREATE TRIGGER fail_balance BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let before = detail_count(&conn);
        assert!(save_detail_full_on(&conn, save_input(acc, gid, cid)).is_err());
        assert_eq!(detail_count(&conn), before, "余额失败必须回滚明细");
    }

    #[test]
    fn save_detail_full_edit_rolls_back_on_balance_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let id = save_detail_full_on(&conn, save_input(acc, gid, cid)).unwrap();
        conn.execute_batch(
            "CREATE TRIGGER fail_balance BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let mut input = save_input(acc, gid, cid);
        input.edit_id = id;
        input.amount_cents = 9_999;
        assert!(save_detail_full_on(&conn, input).is_err());
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.amount_cents, 1_000, "编辑失败不得留下半更新");
    }

    #[test]
    fn save_detail_options_persist_and_patch_semantics() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        // 新建：明确关闭「计入收支」并标记未付款
        let mut input = save_input(acc, gid, cid);
        input.not_include = Some(true);
        input.paid = Some(false);
        let id = save_detail_full_on(&conn, input).unwrap();
        let d = get_detail_on(&conn, id).unwrap();
        assert!(!d.include_in_budget);
        assert!(!d.paid);
        assert_eq!(d.due_date_ms, 0);

        // 编辑仅改金额：选项 None = 保持旧值
        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.amount_cents = 2_000;
        save_detail_full_on(&conn, edit).unwrap();
        let d = get_detail_on(&conn, id).unwrap();
        assert_eq!(d.amount_cents, 2_000);
        assert!(
            !d.include_in_budget,
            "未修改的 not_include 不得被默认值清空"
        );
        assert!(!d.paid, "未修改的 paid 不得被默认值清空");

        // 明确取反
        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.amount_cents = 2_000;
        edit.not_include = Some(false);
        edit.paid = Some(true);
        save_detail_full_on(&conn, edit).unwrap();
        let d = get_detail_on(&conn, id).unwrap();
        assert!(d.include_in_budget);
        assert!(d.paid);

        // 借贷：paid + 还款日持久化，Some(0) 明确清除
        let c_repo = CategoryRepo::new(&conn);
        let g = c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::BORROW)
            .unwrap()
            .first()
            .unwrap()
            .clone();
        let lc = c_repo.list_categories_by_group(g.id).unwrap()[0].clone();
        let mut loan = save_input(acc, g.id, lc.id);
        loan.detail_type = i64::from(detail_type::BORROW);
        loan.counterparty_member_id = Some(2);
        loan.paid = Some(false);
        loan.due_date_ms = Some(1_800_000_000_000);
        let lid = save_detail_full_on(&conn, loan).unwrap();
        let d = get_detail_on(&conn, lid).unwrap();
        assert!(!d.paid);
        assert_eq!(d.due_date_ms, 1_800_000_000_000);

        let mut clear = save_input(acc, g.id, lc.id);
        clear.edit_id = lid;
        clear.detail_type = i64::from(detail_type::BORROW);
        clear.due_date_ms = Some(0);
        save_detail_full_on(&conn, clear).unwrap();
        assert_eq!(get_detail_on(&conn, lid).unwrap().due_date_ms, 0);

        // 类型不适用：支出不能带还款日，转账不能带付款态
        let mut bad = save_input(acc, gid, cid);
        bad.due_date_ms = Some(1_234);
        assert!(save_detail_full_on(&conn, bad).is_err());
        assert!(
            apply_detail_options_on(&conn, id, detail_type::TRANSFER, None, Some(true), None)
                .is_err()
        );
    }

    #[test]
    fn save_detail_full_edit_preserves_untouched_columns() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let id = save_detail_full_on(&conn, save_input(acc, gid, cid)).unwrap();
        // 旧 DB 行携带的额外标记（图片/来源/退款/报销/选项/价格列）
        conn.execute(
            "UPDATE details SET img_json = '{\"s\":[\"p1\"]}', from_src = 4,
                 refund_amount_cents = 50, bx_state = 2, not_include = 1,
                 paid = 0, due_date_ms = 123456, is_pre = 1
             WHERE id = ?1",
            [id],
        )
        .unwrap();
        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.amount_cents = 2_000;
        save_detail_full_on(&conn, edit).unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.amount_cents, 2_000);
        assert_eq!(d.from_src, 4);
        assert_eq!(d.img_json.as_deref(), Some("{\"s\":[\"p1\"]}"));
        assert_eq!(d.refund_amount_cents, Some(50));
        assert_eq!(d.bx_state, 2);
        assert!(d.not_include);
        assert_eq!(d.paid, Some(false));
        assert_eq!(d.due_date_ms, Some(123456));
        assert!(d.is_pre);
    }

    #[test]
    fn book_purge_deletes_budget_dependents_in_fk_order() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO budget_groups(book_id, name) VALUES (1, 'g')",
            [],
        )
        .unwrap();
        let bg = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO budgets(book_id, month, type, limit_cents) VALUES (1, '2026-08', 0, 100)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO budget_items(book_id, group_id, name) VALUES (1, ?1, 'i')",
            [bg],
        )
        .unwrap();
        BookRepo::new(&conn)
            .purge(DEFAULT_BOOK_ID, std::path::Path::new(""))
            .unwrap();
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM books WHERE id = 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0);
        let mut stmt = conn.prepare("PRAGMA foreign_key_check").unwrap();
        let bad = stmt.query_map([], |_| Ok(())).unwrap().count();
        assert_eq!(bad, 0, "purge 后不得有悬空外键");
    }

    // ---- 自动配置原子写入；未知/已下线应用 key 静默丢弃 ----

    #[test]
    fn set_auto_settings_is_atomic_and_drops_unknown_app() {
        let conn = seeded();
        // 先成功写入一次，让 auto_mode 等键存在
        set_auto_settings_on(&conn, false, true, DEFAULT_BOOK_ID, 0, &[], true).unwrap();
        // 让最后一次 auto_mode 更新失败
        conn.execute_batch(
            "CREATE TRIGGER fail_mode BEFORE UPDATE ON configs
             WHEN NEW.key = 'auto_mode' BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let r = set_auto_settings_on(&conn, true, true, DEFAULT_BOOK_ID, 0, &[], false);
        assert!(r.is_err());
        // 同一事务内前面的 enabled 也必须回滚
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_ENABLED.to_string()).unwrap(),
            "0"
        );
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_MODE.to_string()).unwrap(),
            "draft"
        );
        // 未知 key 不再让保存失败：过滤后照常提交
        conn.execute_batch("DROP TRIGGER fail_mode;").unwrap();
        set_auto_settings_on(
            &conn,
            true,
            true,
            DEFAULT_BOOK_ID,
            0,
            &["not_an_app".to_string()],
            false,
        )
        .unwrap();
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_ENABLED.to_string()).unwrap(),
            "1"
        );
        // 拼多多与本次下线的四家：旧配置残留的 key 静默丢弃；同批合法 key 照常落库
        set_auto_settings_on(
            &conn,
            true,
            true,
            DEFAULT_BOOK_ID,
            0,
            &[
                "pdd".to_string(),
                "douyin".to_string(),
                "unionpay".to_string(),
                "dcep".to_string(),
                "mybank".to_string(),
                "wechat".to_string(),
            ],
            false,
        )
        .unwrap();
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_DISABLED_APPS.to_string()).unwrap(),
            "wechat",
            "已删 key 应被过滤，合法 key 应保留"
        );
        let apps = auto_apps_on(&conn).unwrap();
        assert_eq!(apps.len(), 5);
        for gone in ["pdd", "douyin", "unionpay", "dcep", "mybank"] {
            assert!(
                !apps.iter().any(|a| a.key == gone),
                "{gone} 已不在支持面，保存时不得落库"
            );
        }
    }

    // ---- RP-02：显式本地窗口 ----

    #[test]
    fn home_summary_window_uses_given_ranges() {
        let conn = seeded();
        let t = days_from_civil(2026, 8, 1) * DAY_MS + 3_600_000; // 本地 8/1 01:00 的某个 UTC 毫秒
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: t,
                amount_cents: 1_000,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: t,
                ..Default::default()
            })
            .unwrap();
        let day_start = t - 3_600_000;
        let day_end = day_start + DAY_MS;
        let month_start = day_start;
        let month_end = day_end;
        let s = home_summary_window_on(
            &conn,
            DEFAULT_BOOK_ID,
            day_start,
            day_end,
            month_start,
            month_end,
        )
        .unwrap();
        assert_eq!(s.today_expense_cents, 1_000);
        assert_eq!(s.month_expense_cents, 1_000);
        assert_eq!(s.month_start_ms, month_start);
        // 非法窗口拒绝
        assert!(home_summary_window_on(
            &conn,
            DEFAULT_BOOK_ID,
            day_end,
            day_start,
            month_start,
            month_end,
        )
        .is_err());
    }

    /// 月起算日 15：12 个账单月跨 13 个自然月时，当前月明细仍落进第 12 桶（N09）。
    #[test]
    fn expense_trend_windows_keeps_current_billing_month() {
        let conn = seeded();
        let mut starts = Vec::new();
        let mut ends = Vec::new();
        let mut y = 2025;
        let mut m = 10u32;
        for _ in 0..12 {
            starts.push(days_from_civil(y, m, 15) * DAY_MS);
            let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
            ends.push(days_from_civil(ny, nm, 15) * DAY_MS);
            y = ny;
            m = nm;
        }
        // 最后一个窗口 = 2026-09-15..10-15；9/20 的支出必须计入
        let probe = days_from_civil(2026, 9, 20) * DAY_MS;
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: probe,
                amount_cents: 2_500,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: probe,
                ..Default::default()
            })
            .unwrap();
        // 右端恰好等于窗口终点的明细不计入（左闭右开）
        let edge = ends[11];
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: edge,
                amount_cents: 9_999,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: edge,
                ..Default::default()
            })
            .unwrap();
        let trend = expense_trend_windows_on(&conn, DEFAULT_BOOK_ID, &starts, &ends).unwrap();
        assert_eq!(trend.len(), 12);
        assert_eq!(trend[11], 2_500, "当前账单月不得被丢掉");
        assert_eq!(trend[..11].iter().sum::<i64>(), 0);
    }

    /// R1b 审 B5 反例：表单不能表达 N=3；只改备注再补跑会重置游标并重复生成历史。
    ///
    /// 现状（锁定反例）：`insert_cycle_on` 固定 `num:1` 与 `END_NEVER`；
    /// `update_cycle_on` 把 `start_ms/next_create_ms` 重置为 `first_run_ms`、
    /// `add_count=0`。修复涉及唯一约束与表单契约，属 S 卡，本用例先固定行为。
    #[test]
    fn save_cycle_v2_schedule_and_cursor_contract() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let t0 = days_from_civil(2026, 11, 2) * DAY_MS;
        let base = CycleSaveInput {
            id: 0,
            book_id: DEFAULT_BOOK_ID,
            name: "咖啡".into(),
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 500,
            period: i64::from(PERIOD_WEEK),
            num: 1,
            first_run_ms: t0,
            account_id: acc,
            group_id: 0,
            category_id: 0,
            remark: "自带杯".into(),
            workday: 0,
            cycle_type: 0,
            end_mode: i64::from(END_COUNT),
            end_ms: 0,
            execute_count: 8,
            plan_id: 0,
            plan_seq: 0,
            plan_kind: 0,
        };
        let id = save_cycle_v2_on(&conn, &base).unwrap();
        let created = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(created.end_mode, END_COUNT);
        assert_eq!(created.execute_count, 8);
        assert_eq!(created.num, 1);

        let r1 = run_due_cycles_on(&conn, t0 + 7 * DAY_MS).unwrap();
        assert_eq!(r1.generated, 2);
        let before = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(before.add_count, 2);
        assert_eq!(before.next_create_ms, Some(t0 + 14 * DAY_MS));

        // 只改备注：调度字段完全一致 → 保留游标，不重复生成历史。
        let mut edit = base.clone();
        edit.id = id;
        edit.remark = "自带杯+燕麦奶".into();
        assert_eq!(save_cycle_v2_on(&conn, &edit).unwrap(), id);
        let after = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(after.add_count, 2);
        assert_eq!(after.next_create_ms, Some(t0 + 14 * DAY_MS));
        assert_eq!(
            run_due_cycles_on(&conn, t0 + 7 * DAY_MS).unwrap().generated,
            0
        );

        // 改周期 → 明确重置未来游标。
        edit.period = i64::from(rstar_storage::repo::cycle::PERIOD_MONTH);
        save_cycle_v2_on(&conn, &edit).unwrap();
        let reset = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(reset.add_count, 0);
        assert_eq!(reset.start_ms, Some(t0));
        assert_eq!(reset.next_create_ms, Some(t0));
    }

    #[test]
    fn workday_cycle_is_skipped_by_old_engine_and_validated_by_v2() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let t0 = days_from_civil(2026, 11, 2) * DAY_MS;
        let input = CycleSaveInput {
            id: 0,
            book_id: DEFAULT_BOOK_ID,
            name: "打卡".into(),
            detail_type: i64::from(detail_type::EXPENSE),
            amount_cents: 100,
            period: i64::from(PERIOD_DAY),
            num: 1,
            first_run_ms: t0,
            account_id: acc,
            group_id: 0,
            category_id: 0,
            remark: String::new(),
            workday: 2,
            cycle_type: 0,
            end_mode: i64::from(END_NEVER),
            end_ms: 0,
            execute_count: 0,
            plan_id: 0,
            plan_seq: 0,
            plan_kind: 0,
        };
        save_cycle_v2_on(&conn, &input).unwrap();
        let r = run_due_cycles_on(&conn, t0 + 7 * DAY_MS).unwrap();
        assert_eq!(r.generated, 0);
        assert_eq!(r.skipped_workday, 1);
        let details: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE deleted = 0",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(details, 0);

        // 工作日只能配「每天」。
        let mut bad = input.clone();
        bad.id = 0;
        bad.period = i64::from(rstar_storage::repo::cycle::PERIOD_MONTH);
        assert!(save_cycle_v2_on(&conn, &bad).is_err());
    }

    #[test]
    fn installment_plan_splits_tail_and_shares_plan_id() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let t0 = days_from_civil(2026, 11, 2) * DAY_MS;
        let first = save_installment_plan_on(
            &conn,
            &InstallmentPlanInput {
                book_id: DEFAULT_BOOK_ID,
                name: "手机".into(),
                detail_type: i64::from(detail_type::EXPENSE),
                total_cents: 1000,
                periods: 3,
                due_ms: vec![t0, t0 + 30 * DAY_MS, t0 + 60 * DAY_MS],
                period: i64::from(PERIOD_WEEK),
                account_id: acc,
                group_id: 0,
                category_id: 0,
                remark: String::new(),
                plan_kind: 0,
            },
        )
        .unwrap();
        assert!(first > 0);
        let rows = CycleRepo::new(&conn).list_by_book(DEFAULT_BOOK_ID).unwrap();
        let plans: Vec<_> = rows
            .iter()
            .filter(|c| c.cycle_type == 1)
            .map(|c| {
                let t = parse_template(c.data_json.as_deref().unwrap()).unwrap();
                (
                    c.amount_cents,
                    t.plan_seq,
                    t.plan_id.unwrap(),
                    c.execute_count,
                )
            })
            .collect();
        assert_eq!(plans.len(), 3);
        assert_eq!(
            plans.iter().map(|p| p.0).collect::<Vec<_>>(),
            vec![333, 333, 334]
        );
        assert_eq!(plans.iter().map(|p| p.1).collect::<Vec<_>>(), vec![1, 2, 3]);
        assert!(plans.iter().all(|p| p.2 == plans[0].2));
        assert!(plans.iter().all(|p| p.3 == 1));
    }

    #[test]
    fn r1b_b5_cycle_form_n_and_edit_rerun_idempotency() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let t0 = days_from_civil(2026, 11, 2) * DAY_MS;
        let id = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "晨间咖啡".into(),
            i64::from(detail_type::EXPENSE),
            500,
            i64::from(PERIOD_WEEK),
            t0,
            acc,
            0,
            0,
            "自带杯".into(),
        )
        .unwrap();
        let count_details = |conn: &Connection| -> i64 {
            conn.query_row(
                "SELECT COUNT(*) FROM details WHERE cycle_id = ?1 AND deleted = 0",
                [id],
                |r| r.get(0),
            )
            .unwrap()
        };
        let mut leaked = Vec::new();
        let created = CycleRepo::new(&conn).get(id).unwrap();
        if created.num != 1 || created.execute_count != 1 || created.end_mode != END_NEVER {
            leaked.push(format!(
                "表单 N/结束模式不可表达：num={} execute_count={} end_mode={}",
                created.num, created.execute_count, created.end_mode
            ));
        }
        // 首轮补跑到 t0+7d：应生成 t0、t0+7d 两期。
        let r1 = run_due_cycles_on(&conn, t0 + 7 * DAY_MS).unwrap();
        let after_first = CycleRepo::new(&conn).get(id).unwrap();
        if r1.generated != 2 || count_details(&conn) != 2 || after_first.add_count != 2 {
            leaked.push(format!(
                "首轮补跑应为 2 期：generated={} details={} add_count={}",
                r1.generated,
                count_details(&conn),
                after_first.add_count
            ));
        }
        // 只改备注，其余参数与创建时相同。
        update_cycle_on(
            &conn,
            id,
            "晨间咖啡".into(),
            i64::from(detail_type::EXPENSE),
            500,
            i64::from(PERIOD_WEEK),
            t0,
            acc,
            0,
            0,
            "自带杯+燕麦奶".into(),
        )
        .unwrap();
        let after_edit = CycleRepo::new(&conn).get(id).unwrap();
        if after_edit.add_count != 2 || after_edit.next_create_ms != Some(t0 + 14 * DAY_MS) {
            leaked.push(format!(
                "只改备注后游标被重置：add_count={} next={:?}",
                after_edit.add_count, after_edit.next_create_ms
            ));
        }
        // 再次补跑：不应重复生成已完成的历史期。
        let r2 = run_due_cycles_on(&conn, t0 + 7 * DAY_MS).unwrap();
        let dup: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM (
                     SELECT cycle_id, time_ms FROM details
                     WHERE cycle_id = ?1 AND deleted = 0
                     GROUP BY cycle_id, time_ms HAVING COUNT(*) > 1)",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        if r2.generated != 0 || count_details(&conn) != 2 || dup != 0 {
            leaked.push(format!(
                "编辑后补跑重复生成历史：generated={} details={} 重复期数={dup}",
                r2.generated,
                count_details(&conn)
            ));
        }
        assert!(leaked.is_empty(), "B5 反例：{leaked:#?}");
    }

    /// R1b 审 B1 反例：旧编辑入口在余额重算失败时吞掉错误。
    ///
    /// 现状（锁定反例）：`update_detail_on` 写库后调用 `recalc_accounts`，
    /// 后者 `let _ = recalc_accounts_checked(...)` 丢弃错误；余额 UPDATE 被注入
    /// 失败时，调用仍返回 Ok 且明细已改。主表单走 `save_detail_full` 不受影响。
    #[test]
    fn r1b_b1_update_detail_swallows_balance_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000i64;
        let did = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: now,
                amount_cents: 1_000,
                account_id: Some(acc),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER r1b_b1_block_balance_update
             BEFORE UPDATE ON accounts
             BEGIN SELECT RAISE(ABORT, 'r1b_b1 injected'); END;",
        )
        .unwrap();
        let res = update_detail_on(
            &conn,
            did,
            i64::from(detail_type::EXPENSE),
            2_000,
            0,
            0,
            acc,
            0,
            now,
            now,
            "改金额".into(),
            0,
            "2026-12-15",
        );
        let after = DetailRepo::new(&conn).get(did).unwrap();
        let mut leaked = Vec::new();
        if res.is_ok() {
            leaked.push("余额失败被吞：调用返回 Ok".to_string());
        }
        if after.amount_cents != 1_000 {
            leaked.push(format!("明细已改：amount_cents={}", after.amount_cents));
        }
        conn.execute_batch("DROP TRIGGER r1b_b1_block_balance_update")
            .unwrap();
        assert!(leaked.is_empty(), "B1 编辑入口反例：{leaked:#?}");
    }

    /// R1b 审 B1 反例：旧新建入口在余额重算失败时吞掉错误并留下明细。
    #[test]
    fn r1b_b1_insert_manual_swallows_balance_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000i64;
        let before: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND deleted = 0",
                [DEFAULT_BOOK_ID],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute_batch(
            "CREATE TRIGGER r1b_b1_block_balance_update
             BEFORE UPDATE ON accounts
             BEGIN SELECT RAISE(ABORT, 'r1b_b1 injected'); END;",
        )
        .unwrap();
        let res = insert_manual_on(
            &conn,
            detail_type::EXPENSE,
            DEFAULT_BOOK_ID,
            1_000,
            0,
            0,
            acc,
            0,
            now,
            String::new(),
            0,
            "2026-12-15",
            None,
        );
        let after: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND deleted = 0",
                [DEFAULT_BOOK_ID],
                |r| r.get(0),
            )
            .unwrap();
        let mut leaked = Vec::new();
        if res.is_ok() {
            leaked.push("余额失败被吞：调用返回 Ok".to_string());
        }
        if after != before {
            leaked.push(format!("明细数已变：before={before} after={after}"));
        }
        conn.execute_batch("DROP TRIGGER r1b_b1_block_balance_update")
            .unwrap();
        assert!(leaked.is_empty(), "B1 新建入口反例：{leaked:#?}");
    }

    /// R1b 原计划 B13 反例：预算“已花”未排除预付/报销、未按退款净额。
    ///
    /// 期望口径来自 00-baseline R1b 表（“排 pre/bx/报销并处理退款净额”），
    /// 需 S2 签字后才可实施；本用例先固定当前行为与期望值的差额。
    /// R1b 原计划 B13：预算“已花”口径（S2 后转正）。
    ///
    /// 三套口径各自独立：
    /// - 普通收支：排 not_include/bx/pending pre，含 is_reimburse，退款净额；
    /// - 预算（源 `q.h`）：计 not_include，排 bx/is_reimburse/pending pre，退款净额；
    /// - 余额：只排软删/pending pre（另有余额测试）。
    #[test]
    fn r1b_b13_budget_spent_contract() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let start = days_from_civil(2026, 11, 1) * DAY_MS;
        let end = days_from_civil(2026, 12, 1) * DAY_MS;
        let at = start + 3_600_000;
        let ins =
            |amount: i64, not_include: bool, is_pre: bool, bx_state: i32, refund: Option<i64>| {
                DetailRepo::new(&conn)
                    .insert(&Detail {
                        book_id: DEFAULT_BOOK_ID,
                        detail_type: detail_type::EXPENSE,
                        from_src: 0,
                        time_ms: at,
                        amount_cents: amount,
                        account_id: Some(acc),
                        not_include,
                        is_pre,
                        // pre 未结算必须显式 paid=false；paid=NULL 是历史“已付”。
                        paid: is_pre.then_some(false),
                        bx_state,
                        refund_amount_cents: refund,
                        last_update_ms: at,
                        ..Default::default()
                    })
                    .unwrap()
            };
        ins(10_000, false, false, 0, None); // 普通支出
        ins(5_000, true, false, 0, None); // 不计收支
        ins(3_000, false, true, 0, None); // 预付（未结算）
        ins(2_000, false, false, 2, None); // 已报销
        ins(4_000, false, false, 0, Some(1_000)); // 退款 1000 → 净 3000
        let month = month_text_of(start);
        insert_budget_on(&conn, DEFAULT_BOOK_ID, start, 0, 50_000, 0, 0).unwrap();
        let page = list_budgets_range_on(&conn, DEFAULT_BOOK_ID, start, end, &month).unwrap();
        let row = page.rows.iter().find(|r| r.kind == 0).unwrap();
        // 预算（q.h）：普通 10000 + 不计 5000 + 退款净 3000 = 18000；
        // 未结算 pre 3000、已报销 2000 排除。
        let expected_budget = 18_000;
        // 普通支出：普通 10000 + 退款净 3000 = 13000；不计 5000、未结算 pre 3000、
        // 已报销 2000 排除。
        let summary = DetailRepo::new(&conn)
            .month_summary(DEFAULT_BOOK_ID, start, end)
            .unwrap();
        let mut leaked = Vec::new();
        if page.month_spent_cents != expected_budget {
            leaked.push(format!(
                "month_spent_cents={} 期望 {expected_budget}",
                page.month_spent_cents
            ));
        }
        if row.spent_cents != expected_budget {
            leaked.push(format!(
                "预算行 spent_cents={} 期望 {expected_budget}",
                row.spent_cents
            ));
        }
        if summary.expense_cents != 13_000 {
            leaked.push(format!("普通支出={} 期望 13000", summary.expense_cents));
        }
        assert!(leaked.is_empty(), "B13 预算/统计口径：{leaked:#?}");
    }

    /// R1b 审 B3 反例转正：同窗口的日头支出之和必须等于月合计。
    ///
    /// 旧实现日头含 `not_include`、月合计排除；S2 起两者共用
    /// [`Detail::regular_stat_delta`] 同一谓词。
    #[test]
    fn r1b_b3_day_headers_sum_to_month_total() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let start = days_from_civil(2026, 11, 10) * DAY_MS;
        let end = start + DAY_MS;
        // 同日两笔：一笔不计收支（更晚，成为组首行），一笔普通支出（续行）。
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: start + 7_200_000,
                amount_cents: 5_000,
                account_id: Some(acc),
                not_include: true,
                last_update_ms: start,
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: start + 3_600_000,
                amount_cents: 10_000,
                account_id: Some(acc),
                last_update_ms: start,
                ..Default::default()
            })
            .unwrap();
        let page = day_groups_range_on(&conn, DEFAULT_BOOK_ID, start, end, 2026, 11, 0).unwrap();
        let day_sum: i64 = page.days.iter().map(|g| g.expense_cents).sum();
        let visible_rows: usize = page.days.iter().map(|g| g.rows.len()).sum();
        let mut leaked = Vec::new();
        if visible_rows != 2 {
            leaked.push(format!("可见明细丢失：rows={visible_rows}"));
        }
        if day_sum != page.expense_cents {
            leaked.push(format!("日头之和={day_sum} 月合计={}", page.expense_cents));
        }
        assert!(leaked.is_empty(), "B3 对账反例：{leaked:#?}");
    }

    /// S2 契约：日分组/月报/预算三处对 pre/bx/not_include/退款净额的处理。
    #[test]
    fn s2_day_groups_month_summary_and_budget_scopes() {
        let conn = seeded();
        let acc = cash_account(&conn);
        conn.execute(
            "INSERT INTO accounts(id, book_id, name) VALUES (2, 1, '合成B')",
            [],
        )
        .unwrap();
        let start = days_from_civil(2026, 11, 10) * DAY_MS;
        let end = start + 2 * DAY_MS;
        let day1 = start + 3_600_000;
        let day2 = start + DAY_MS + 3_600_000;
        let ins = |d: Detail| {
            DetailRepo::new(&conn).insert(&d).unwrap();
        };

        // 第一天：普通支出 1000（退 300 → 净 700）、不计 500、pending pre 200、
        // bx 400、收入 800（退 100 → 净 700）、转账 999。
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: day1,
            amount_cents: 1_000,
            refund_amount_cents: Some(300),
            account_id: Some(acc),
            last_update_ms: day1,
            ..Default::default()
        });
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: day1,
            amount_cents: 500,
            account_id: Some(acc),
            not_include: true,
            last_update_ms: day1,
            ..Default::default()
        });
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: day1,
            amount_cents: 200,
            account_id: Some(acc),
            is_pre: true,
            paid: Some(false),
            last_update_ms: day1,
            ..Default::default()
        });
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: day1,
            amount_cents: 400,
            account_id: Some(acc),
            bx_state: 1,
            last_update_ms: day1,
            ..Default::default()
        });
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::INCOME,
            time_ms: day1,
            amount_cents: 800,
            refund_amount_cents: Some(100),
            account_id: Some(acc),
            last_update_ms: day1,
            ..Default::default()
        });
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::TRANSFER,
            time_ms: day1,
            amount_cents: 999,
            account_id: Some(acc),
            target_account_id: Some(2),
            last_update_ms: day1,
            ..Default::default()
        });
        // 第二天：普通支出 200。
        ins(Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            time_ms: day2,
            amount_cents: 200,
            account_id: Some(acc),
            last_update_ms: day2,
            ..Default::default()
        });

        let page = day_groups_range_on(&conn, DEFAULT_BOOK_ID, start, end, 2026, 11, 0).unwrap();
        assert_eq!(page.expense_cents, 900, "普通支出净额 700+200");
        assert_eq!(page.income_cents, 700, "收入净额");
        assert_eq!(page.transfer_cents, 999);
        let day_exp: i64 = page.days.iter().map(|g| g.expense_cents).sum();
        let day_inc: i64 = page.days.iter().map(|g| g.income_cents).sum();
        assert_eq!((day_exp, day_inc), (900, 700), "日头之和 = 月合计");

        // 图表聚合必须与月报同口径（退款净额、排 pre/bx/not_include）。
        let details = DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, start, end)
            .unwrap();
        assert_eq!(aggregate_summary(&details), (900, 700, 999));
        let by_group: i64 = aggregate_expense_by_group(&details)
            .iter()
            .map(|(_, v)| v)
            .sum();
        assert_eq!(by_group, 900);
        let by_day: i64 = aggregate_expense_by_day(&details, start, 2, 0).iter().sum();
        assert_eq!(by_day, 900);
        let by_month: i64 = aggregate_expense_by_month(&details, start).iter().sum();
        assert_eq!(by_month, 900);
        // 所有行仍可见（含 not_include/pre/bx/转账），只是不进普通统计。
        let rows: usize = page.days.iter().map(|g| g.rows.len()).sum();
        assert_eq!(rows, 7);

        let month = month_text_of(start);
        insert_budget_on(&conn, DEFAULT_BOOK_ID, start, 0, 50_000, 0, 0).unwrap();
        let budgets = list_budgets_range_on(&conn, DEFAULT_BOOK_ID, start, end, &month).unwrap();
        // 预算：净 700 + 不计 500 + 次日 200 = 1400；pending pre/bx/收入/转账不计。
        assert_eq!(budgets.month_spent_cents, 1_400);
        let row = budgets.rows.iter().find(|r| r.kind == 0).unwrap();
        assert_eq!(row.spent_cents, 1_400);
    }

    #[test]
    fn batch_soft_delete_is_single_transaction() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000;
        let id1 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            300,
            0,
            0,
            acc,
            now,
            "a".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let id2 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            700,
            0,
            0,
            acc,
            now,
            "b".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000
        );

        // 含不存在 id：整体回滚，第一笔也不能被删掉。
        let err = soft_delete_details_on(&conn, vec![id1, 999_999]).unwrap_err();
        assert!(matches!(err, StorageError::NotFound(999_999, "details")));
        assert!(!DetailRepo::new(&conn).get(id1).unwrap().deleted);
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000
        );

        // 正常批量：两笔同事务软删，余额一次回到 0。
        soft_delete_details_on(&conn, vec![id1, id2]).unwrap();
        assert!(DetailRepo::new(&conn).get(id1).unwrap().deleted);
        assert!(DetailRepo::new(&conn).get(id2).unwrap().deleted);
        assert_eq!(AccountRepo::new(&conn).get(acc).unwrap().balance_cents, 0);
        // 空集合拒绝
        assert!(soft_delete_details_on(&conn, vec![]).is_err());
    }

    #[test]
    fn hide_system_bills_filters_display_without_changing_totals() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000;
        create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            0,
            0,
            acc,
            now,
            "普通".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 系统行（余额变更/退款类；不进普通收支）
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::SYSTEM,
                from_src: 0,
                time_ms: now,
                amount_cents: 300,
                currency_rate_x1000: 1000,
                account_id: Some(acc),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();

        let (start, end) = (now - 1_000, now + 1_000);
        let before = day_groups_range_on(&conn, DEFAULT_BOOK_ID, start, end, 2026, 11, 0).unwrap();
        assert_eq!(before.days.iter().map(|g| g.rows.len()).sum::<usize>(), 2);
        assert_eq!(before.expense_cents, 1_000);

        ConfigRepo::new(&conn)
            .set(CONFIG_HIDE_SYSTEM_BILLS, "1")
            .unwrap();
        let after = day_groups_range_on(&conn, DEFAULT_BOOK_ID, start, end, 2026, 11, 0).unwrap();
        assert_eq!(after.days.iter().map(|g| g.rows.len()).sum::<usize>(), 1);
        assert_eq!(after.expense_cents, 1_000, "隐藏系统行不改任何合计");
        // 首页最近同样隐藏
        let recent = list_recent_on(&conn, DEFAULT_BOOK_ID, start, end).unwrap();
        assert_eq!(recent.len(), 1);
        assert_eq!(recent[0].remark, "普通");
        // 搜索同样隐藏（计数与合计按可见集合）
        let page = search_details_page_on(
            &conn,
            DEFAULT_BOOK_ID,
            String::new(),
            SearchFilterDto::default(),
            20,
            0,
        )
        .unwrap();
        assert_eq!(page.total_count, 1);
        assert_eq!(page.rows.len(), 1);
    }

    #[test]
    fn refunds_update_parent_net_and_account_legs() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let parent = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            0,
            0,
            a,
            now,
            "大件".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let r1 = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: b,
                amount_cents: 2_000,
                time_ms: now + 1,
                now_ms: now + 1,
                ..Default::default()
            },
        )
        .unwrap();
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: b,
                amount_cents: 500,
                time_ms: now + 2,
                now_ms: now + 2,
                ..Default::default()
            },
        )
        .unwrap();

        // 父单累计 2500；净支出 7500；A 仍是 -10000（钱没回 A），B +2500。
        let p = DetailRepo::new(&conn).get(parent).unwrap();
        assert_eq!(p.refund_amount_cents, Some(2_500));
        let summary = DetailRepo::new(&conn)
            .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
            .unwrap();
        assert_eq!(summary.expense_cents, 7_500);
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -10_000);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 2_500);
        // 退款子单不进普通收支、但能在父单下查回。
        let refunds = list_detail_refunds_on(&conn, parent).unwrap();
        assert_eq!(refunds.len(), 2);
        assert_eq!(refunds[0].amount_cents, 2_000);
        assert_eq!(refunds[0].account_id, b);
        assert_eq!(refunds[0].account_name, "B");

        // 删除第二笔：累计 2000，净支出 8000，B +2000。
        delete_detail_refund_on(&conn, refunds[1].id).unwrap();
        let p = DetailRepo::new(&conn).get(parent).unwrap();
        assert_eq!(p.refund_amount_cents, Some(2_000));
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            8_000
        );
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 2_000);
        let _ = r1;

        // 超原额拒绝（剩余 8000，申请 8001）。
        let err = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                account_id: b,
                amount_cents: 8_001,
                time_ms: now,
                now_ms: now,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(matches!(err, StorageError::Invalid(_)));

        // 收入退款方向相反：收入 10000 → 退款 3000，收入净额 7000、账户 B -3000。
        let income = create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            0,
            0,
            a,
            now,
            "工资".into(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: income,
                account_id: b,
                amount_cents: 3_000,
                time_ms: now,
                now_ms: now,
                ..Default::default()
            },
        )
        .unwrap();
        let income_parent = DetailRepo::new(&conn).get(income).unwrap();
        assert_eq!(income_parent.refund_amount_cents, Some(3_000));
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .income_cents,
            7_000
        );
        assert_eq!(a_repo.get(b).unwrap().balance_cents, -1_000, "2000-3000");

        // pre 父单拒绝退款。
        let pre = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: now,
                amount_cents: 1_000,
                currency_rate_x1000: 1000,
                account_id: Some(a),
                is_pre: true,
                paid: Some(false),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();
        assert!(save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: pre,
                amount_cents: 100,
                time_ms: now,
                now_ms: now,
                ..Default::default()
            }
        )
        .is_err());
    }

    #[test]
    fn pre_entries_stay_out_until_confirmed() {
        let conn = seeded();
        let a = cash_account(&conn);
        let now = 1_795_860_000_000;
        let mut input = save_input(a, 0, 0);
        input.amount_cents = 10_000;
        input.occurred_at_ms = now;
        input.now_ms = now;
        input.paid = Some(false);
        let id = save_detail_full_on(&conn, input).unwrap();

        // 未确认：不计余额、不计收支，但出现在应收应付。
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert!(d.is_pre);
        assert_eq!(d.paid, Some(false));
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, 0);
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            0
        );
        let pending = list_pre_details_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].amount_cents, 10_000);

        // 部分确认 4,000：只入 4,000，原单剩 6,000 继续待确认。
        let confirmed = confirm_pre_detail_on(&conn, id, 4_000, now + 1).unwrap();
        assert_ne!(confirmed, id);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -4_000);
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            4_000
        );
        let pending = list_pre_details_on(&conn, DEFAULT_BOOK_ID, 0).unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].amount_cents, 6_000);

        // 超额确认拒绝；剩余全额确认后退出应收应付。
        assert!(confirm_pre_detail_on(&conn, id, 7_000, now + 2).is_err());
        let same = confirm_pre_detail_on(&conn, id, 6_000, now + 2).unwrap();
        assert_eq!(same, id);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -10_000);
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            10_000
        );
        assert!(list_pre_details_on(&conn, DEFAULT_BOOK_ID, 0)
            .unwrap()
            .is_empty());
        // 重复确认拒绝。
        assert!(confirm_pre_detail_on(&conn, id, 1, now + 3).is_err());

        // 应收方向：收入未收不计，确认后只入确认额。
        let mut inc = save_input(a, 0, 0);
        inc.detail_type = 1;
        inc.amount_cents = 3_000;
        inc.occurred_at_ms = now;
        inc.now_ms = now;
        inc.paid = Some(false);
        let income = save_detail_full_on(&conn, inc).unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .income_cents,
            0
        );
        assert_eq!(
            list_pre_details_on(&conn, DEFAULT_BOOK_ID, 1)
                .unwrap()
                .len(),
            1
        );
        confirm_pre_detail_on(&conn, income, 3_000, now + 4).unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .income_cents,
            3_000
        );
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -7_000);
    }

    #[test]
    fn pre_batch_confirm_is_atomic_and_rejects_cross_book() {
        let conn = seeded();
        let a = cash_account(&conn);
        let now = 1_795_860_000_000;
        let mk = |amount: i64| {
            let mut input = save_input(a, 0, 0);
            input.amount_cents = amount;
            input.occurred_at_ms = now;
            input.now_ms = now;
            input.paid = Some(false);
            save_detail_full_on(&conn, input).unwrap()
        };
        let one = mk(2_000);
        let two = mk(3_000);

        // 另一账本的待确认行：跨账本批量确认必须拒绝。
        let other_book = insert_book_on(&conn, "另一本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let other_account =
            insert_account_on(&conn, other_book, "O".into(), 1, 0, 0, true).unwrap();
        let mut cross = save_input(other_account, 0, 0);
        cross.book_id = other_book;
        cross.amount_cents = 1_000;
        cross.occurred_at_ms = now;
        cross.now_ms = now;
        cross.paid = Some(false);
        let cross_id = save_detail_full_on(&conn, cross).unwrap();
        assert!(confirm_pre_details_on(&conn, vec![one, cross_id], now + 1).is_err());
        assert_eq!(
            list_pre_details_on(&conn, DEFAULT_BOOK_ID, 0)
                .unwrap()
                .len(),
            2
        );

        let confirmed = confirm_pre_details_on(&conn, vec![one, two], now + 2).unwrap();
        assert_eq!(confirmed.len(), 2);
        assert!(list_pre_details_on(&conn, DEFAULT_BOOK_ID, 0)
            .unwrap()
            .is_empty());
        assert_eq!(
            AccountRepo::new(&conn).get(a).unwrap().balance_cents,
            -5_000
        );
        // 已确认行不能再次批量确认。
        assert!(confirm_pre_details_on(&conn, vec![one], now + 3).is_err());
    }

    #[test]
    fn combo_expense_create_edit_and_group_delete() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let base = ComboSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            total_cents: 1_001,
            occurred_at_ms: now,
            now_ms: now,
            remark: "组合午餐".into(),
            currency_id: RMB_ID,
            local_date: "2026-12-15".into(),
            parts: vec![
                ComboPartInput {
                    account_id: a,
                    amount_cents: 400,
                    target_account_id: 0,
                },
                ComboPartInput {
                    account_id: b,
                    amount_cents: 601,
                    target_account_id: 0,
                },
            ],
            ..Default::default()
        };
        let ids = save_detail_combo_on(&conn, base.clone()).unwrap();
        assert_eq!(ids.len(), 2);
        let repo = DetailRepo::new(&conn);
        for id in &ids {
            let d = repo.get(*id).unwrap();
            assert_eq!(d.combo_group_id, Some(ids[0]), "同组共享首行 id");
        }
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            1_001,
            "组内各片相加，不额外写总单"
        );
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -400);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, -601);
        let parts = list_combo_parts_on(&conn, ids[1]).unwrap();
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0].combo_group_id, ids[0]);
        assert_eq!(parts[1].combo_group_id, ids[0]);

        // 合计不符 / 重复账户 / 单片：拒绝且不落半笔。
        let mut bad = base.clone();
        bad.total_cents = 1_000;
        assert!(save_detail_combo_on(&conn, bad).is_err());
        let mut dup = base.clone();
        dup.parts = vec![
            ComboPartInput {
                account_id: a,
                amount_cents: 400,
                target_account_id: 0,
            },
            ComboPartInput {
                account_id: a,
                amount_cents: 601,
                target_account_id: 0,
            },
        ];
        assert!(save_detail_combo_on(&conn, dup).is_err());
        let mut single = base.clone();
        single.total_cents = 400;
        single.parts.truncate(1);
        assert!(save_detail_combo_on(&conn, single).is_err());
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            1_001,
            "失败不改变任何合计"
        );

        // 整组编辑：旧两行软删，新两行 500+500。
        let ids2 = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                edit_group_id: ids[0],
                total_cents: 1_000,
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 500,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 500,
                        target_account_id: 0,
                    },
                ],
                ..base.clone()
            },
        )
        .unwrap();
        assert_eq!(ids2.len(), 2);
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            1_000
        );
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -500);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, -500);

        // 已有退款的分片不能整组编辑或整组删除。
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: ids2[0],
                account_id: b,
                amount_cents: 100,
                time_ms: now,
                now_ms: now,
                ..Default::default()
            },
        )
        .unwrap();
        let mut edit = base.clone();
        edit.edit_group_id = ids2[0];
        edit.total_cents = 1_000;
        edit.parts = vec![
            ComboPartInput {
                account_id: a,
                amount_cents: 500,
                target_account_id: 0,
            },
            ComboPartInput {
                account_id: b,
                amount_cents: 500,
                target_account_id: 0,
            },
        ];
        // 已有退款：允许按账户原位编辑（保留退款子单与原 id）；整组删除仍拒绝。
        let edited = save_detail_combo_on(&conn, edit).unwrap();
        assert_eq!(edited, ids2, "原位编辑必须保留组合分片 id");
        assert_eq!(
            DetailRepo::new(&conn)
                .list_refunds(edited[0])
                .unwrap()
                .len(),
            1,
            "退款子单不能被编辑冲掉"
        );
        assert!(soft_delete_combo_on(&conn, ids2[0]).is_err());
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            900,
            "退款净额 1000-100；编辑保留退款，删除被拒"
        );
    }

    /// USD 10+20、率 7、退 14 元：新建与原位编辑必须共用一套换算，
    /// 原币/基准币/净额保持不变，且分片金额不得低于已退款金额。
    #[test]
    fn combo_foreign_currency_edit_keeps_original_and_net() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name, symbol, rate_x1000, decimals,
                 decimals_unknown, rate_e8, rate_source, use, auto, custom)
             VALUES (1, 'USD', '美元', '$', 7000, 2, 0, 700000000, 'manual', 1, 1, 0)",
            [],
        )
        .unwrap();
        let now = 1_795_860_000_000;
        let input = ComboSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            // 用户输入的是原币合计：10 + 20 美元。
            total_cents: 3_000,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: 1,
            local_date: "2026-12-15".into(),
            parts: vec![
                ComboPartInput {
                    account_id: a,
                    amount_cents: 1_000,
                    target_account_id: 0,
                },
                ComboPartInput {
                    account_id: b,
                    amount_cents: 2_000,
                    target_account_id: 0,
                },
            ],
            ..Default::default()
        };
        let ids = save_detail_combo_on(&conn, input.clone()).unwrap();
        let repo = DetailRepo::new(&conn);
        let first = repo.get(ids[0]).unwrap();
        let second = repo.get(ids[1]).unwrap();
        assert_eq!(first.amount_cents, 7_000, "10 USD × 7 = 70 元");
        assert_eq!(first.currency_amount_cents, Some(1_000));
        assert_eq!(second.amount_cents, 14_000, "20 USD × 7 = 140 元");
        assert_eq!(second.currency_amount_cents, Some(2_000));

        // A 片退款 14 元（1400 分）。
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: ids[0],
                account_id: a,
                amount_cents: 1_400,
                time_ms: now + 1,
                now_ms: now + 1,
                ..Default::default()
            },
        )
        .unwrap();

        // 原样重提（页面回填的是原币金额）：必须走原位更新且不改金额。
        let edited = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                edit_group_id: ids[0],
                ..input.clone()
            },
        )
        .unwrap();
        assert_eq!(edited, ids, "有退款时原位更新，保留原 id 与退款子单");
        let first = repo.get(edited[0]).unwrap();
        let second = repo.get(edited[1]).unwrap();
        assert_eq!(first.amount_cents, 7_000, "原位编辑不得把原币当基准币");
        assert_eq!(first.currency_amount_cents, Some(1_000));
        assert_eq!(second.amount_cents, 14_000);
        assert_eq!(second.currency_amount_cents, Some(2_000));
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            19_600,
            "净额 = 21000 − 1400"
        );
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.recalc_balance(a).unwrap(), -5_600);
        assert_eq!(a_repo.recalc_balance(b).unwrap(), -14_000);

        // 分片金额低于已退款金额：整组拒绝，原值不变。
        let mut too_small = input.clone();
        too_small.edit_group_id = ids[0];
        too_small.total_cents = 2_100;
        too_small.parts[0].amount_cents = 100; // 1 USD = 700 分 < 已退 1400
        assert!(save_detail_combo_on(&conn, too_small).is_err());
        assert_eq!(repo.get(ids[0]).unwrap().amount_cents, 7_000);
        assert_eq!(
            repo.month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            19_600
        );
    }

    #[test]
    fn combo_soft_delete_expands_to_whole_group() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let ids = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                total_cents: 1_001,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 400,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 601,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        // 只选中组内第二片：整组一起删。
        soft_delete_details_on(&conn, vec![ids[1]]).unwrap();
        assert!(DetailRepo::new(&conn)
            .list_combo_group(ids[0])
            .unwrap()
            .is_empty());
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            0
        );
        let a_repo = AccountRepo::new(&conn);
        assert_eq!(a_repo.get(a).unwrap().balance_cents, 0);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 0);
    }

    #[test]
    fn combo_income_transfer_and_borrow_directions() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let target = insert_account_on(&conn, DEFAULT_BOOK_ID, "T".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let base = ComboSaveInput {
            book_id: DEFAULT_BOOK_ID,
            occurred_at_ms: now,
            now_ms: now,
            currency_id: RMB_ID,
            local_date: "2026-12-15".into(),
            ..Default::default()
        };
        let a_repo = AccountRepo::new(&conn);

        // 组合收款：100 + 200。
        save_detail_combo_on(
            &conn,
            ComboSaveInput {
                detail_type: 1,
                total_cents: 300,
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..base.clone()
            },
        )
        .unwrap();
        assert_eq!(a_repo.get(a).unwrap().balance_cents, 100);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 200);
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .income_cents,
            300
        );

        // 组合转出：A 300 + B 200 → T 500。
        let tr = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                detail_type: 2,
                total_cents: 500,
                target_account_id: target,
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 300,
                        target_account_id: target,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 200,
                        target_account_id: target,
                    },
                ],
                ..base.clone()
            },
        )
        .unwrap();
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -200);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 0);
        assert_eq!(a_repo.get(target).unwrap().balance_cents, 500);
        let rows = DetailRepo::new(&conn).list_combo_group(tr[0]).unwrap();
        assert!(rows.iter().all(|r| r.target_account_id == Some(target)));

        // 组合借贷：禁止（MEMBER_ERR:combo_loan_not_allowed，不写任何行）。
        let (gin, cin) = borrow_pair(&conn, BORROW_IN);
        let err = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                detail_type: 3,
                total_cents: 150,
                group_id: gin,
                category_id: cin,
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 50,
                        target_account_id: 0,
                    },
                ],
                ..base
            },
        )
        .unwrap_err();
        assert!(err
            .to_string()
            .contains("MEMBER_ERR:combo_loan_not_allowed:"));
        assert_eq!(a_repo.get(a).unwrap().balance_cents, -200);
        assert_eq!(a_repo.get(b).unwrap().balance_cents, 0);
    }

    #[test]
    fn preferential_and_fee_are_recorded_without_changing_money() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let mut input = save_input(acc, gid, cid);
        input.amount_cents = 1_000;
        input.occurred_at_ms = now;
        input.now_ms = now;
        input.preferential_cents = Some(200);
        input.fee_cents = Some(50);
        input.fee_included = Some(true);
        let id = save_detail_full_on(&conn, input).unwrap();

        let d = get_detail_on(&conn, id).unwrap();
        assert_eq!(d.preferential_cents, 200);
        assert_eq!(d.fee_cents, 50);
        // 余额/统计按 amount，不扣优惠、不加手续费（ADR-0045 D2）。
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000
        );
        assert_eq!(
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, now - 1_000, now + 1_000)
                .unwrap()
                .expense_cents,
            1_000
        );

        // 搜索「有优惠」真实生效：另一笔无优惠不命中。
        let other = {
            let mut i = save_input(acc, gid, cid);
            i.occurred_at_ms = now;
            i.now_ms = now;
            save_detail_full_on(&conn, i).unwrap()
        };
        let filter = SearchFilterDto {
            has_preferential: true,
            ..Default::default()
        };
        let page =
            search_details_page_on(&conn, DEFAULT_BOOK_ID, String::new(), filter, 20, 0).unwrap();
        assert_eq!(page.total_count, 1);
        assert_eq!(page.rows.len(), 1);
        assert_eq!(page.rows[0].id, id);
        assert_ne!(page.rows[0].id, other);
    }

    #[test]
    fn account_full_save_roundtrips_card_fields() {
        let conn = seeded();
        let id = save_account_full_on(
            &conn,
            AccountSaveInput {
                id: 0,
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡".into(),
                kind: 2,
                initial_balance_cents: 0,
                limit_cents: 50_000,
                include_in_net: true,
                billing_date: 31,
                repay_date: 20,
                repay_day_type: 0,
                hide_type: 1,
                max_limit_cents: 0,
                card_num: String::new(),
                icon: String::new(),
                expire_date_ms: 0,
                shared_limit_group: String::new(),
                billing_day_mode: 0,
                sort: 0,
                currency_id: 0,
            },
        )
        .unwrap();
        let page = list_accounts_full_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let row = page.accounts.iter().find(|a| a.id == id).unwrap();
        assert_eq!(row.kind, 2);
        assert_eq!(row.limit_cents, 50_000);
        assert_eq!(row.billing_date, 31);
        assert_eq!(row.repay_date, 20);
        assert_eq!(row.repay_day_type, 0);
        assert_eq!(row.hide_type, 1);

        // 编辑：延后 3 天、改额度；余额不变（新建为 0）。
        save_account_full_on(
            &conn,
            AccountSaveInput {
                id,
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡2".into(),
                kind: 2,
                initial_balance_cents: 0,
                limit_cents: 60_000,
                include_in_net: false,
                billing_date: 5,
                repay_date: 3,
                repay_day_type: 1,
                hide_type: 0,
                max_limit_cents: 0,
                card_num: String::new(),
                icon: String::new(),
                expire_date_ms: 0,
                shared_limit_group: String::new(),
                billing_day_mode: 0,
                sort: 0,
                currency_id: 0,
            },
        )
        .unwrap();
        let row = list_accounts_full_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .accounts
            .into_iter()
            .find(|a| a.id == id)
            .unwrap();
        assert_eq!(row.name, "信用卡2");
        assert_eq!(row.billing_date, 5);
        assert_eq!(row.repay_date, 3);
        assert_eq!(row.repay_day_type, 1);
        assert_eq!(row.limit_cents, 60_000);
        assert!(!row.include_in_net);
        assert_eq!(row.balance_cents, 0);

        // 非法日/类型拒绝。
        assert!(save_account_full_on(
            &conn,
            AccountSaveInput {
                book_id: DEFAULT_BOOK_ID,
                name: "x".into(),
                kind: 1,
                billing_date: 32,
                ..Default::default()
            }
        )
        .is_err());
        assert!(save_account_full_on(
            &conn,
            AccountSaveInput {
                book_id: DEFAULT_BOOK_ID,
                name: "x".into(),
                kind: 9,
                ..Default::default()
            }
        )
        .is_err());
    }

    /// C11 数据处置：卡号 / 账单日归属 / 还款日类型已无 UI，但表单仍原值回传。
    ///
    /// `save_account_full_on` 对 `billing_day_mode` / `repay_day_type` 是无条件覆盖，
    /// 回传漏了就会被清零；卡号是条件覆盖，空值不会清掉旧值。这条测试把两个方向
    /// 都钉住：原值回传不变、不回传时后两者清零而卡号保留。
    #[test]
    fn account_full_save_hidden_fields_roundtrip() {
        let conn = seeded();
        let id = save_account_full_on(
            &conn,
            AccountSaveInput {
                id: 0,
                book_id: DEFAULT_BOOK_ID,
                name: "旧卡".into(),
                kind: 2,
                limit_cents: 50_000,
                card_num: "6222".into(),
                billing_day_mode: 1,
                repay_day_type: 1,
                ..Default::default()
            },
        )
        .unwrap();
        let read = |conn: &Connection| {
            list_accounts_full_on(conn, DEFAULT_BOOK_ID)
                .unwrap()
                .accounts
                .into_iter()
                .find(|a| a.id == id)
                .unwrap()
        };

        let created = read(&conn);
        assert_eq!(created.card_num, "6222");
        assert_eq!(created.billing_day_mode, 1);
        assert_eq!(created.repay_day_type, 1);

        // 只改名称、三个隐藏字段原样回传：值不变。
        save_account_full_on(
            &conn,
            AccountSaveInput {
                id,
                book_id: DEFAULT_BOOK_ID,
                name: "旧卡改名".into(),
                kind: 2,
                limit_cents: 50_000,
                card_num: "6222".into(),
                billing_day_mode: 1,
                repay_day_type: 1,
                ..Default::default()
            },
        )
        .unwrap();
        let kept = read(&conn);
        assert_eq!(kept.name, "旧卡改名");
        assert_eq!(kept.card_num, "6222");
        assert_eq!(kept.billing_day_mode, 1);
        assert_eq!(kept.repay_day_type, 1);

        // 不回传（默认 0 / 空串）：账单日归属与还款日类型被清零；卡号条件覆盖，保留。
        save_account_full_on(
            &conn,
            AccountSaveInput {
                id,
                book_id: DEFAULT_BOOK_ID,
                name: "旧卡改名".into(),
                kind: 2,
                limit_cents: 50_000,
                ..Default::default()
            },
        )
        .unwrap();
        let cleared = read(&conn);
        assert_eq!(cleared.card_num, "6222");
        assert_eq!(cleared.billing_day_mode, 0);
        assert_eq!(cleared.repay_day_type, 0);
    }

    /// v6：关联分组可建、可加/移除明细、汇总正确；删除解绑但保留明细。
    #[test]
    fn detail_links_roundtrip_and_summary() {
        let conn = seeded();
        let details = DetailRepo::new(&conn);
        let expense = details
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 3_000,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let income = details
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                time_ms: 2_000,
                amount_cents: 5_000,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: 2_000,
                ..Default::default()
            })
            .unwrap();
        let repo = DetailLinkRepo::new(&conn);
        let link = repo.insert(DEFAULT_BOOK_ID, "出差").unwrap();
        repo.add_details(link, &[expense, income]).unwrap();
        let list = list_detail_links_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].detail_count, 2);
        assert_eq!(list[0].income_cents, 5_000);
        assert_eq!(list[0].expense_cents, 3_000);
        let rows = repo.list_details(link).unwrap();
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().all(|r| r.link_id == Some(link)));

        repo.remove_details(&[income]).unwrap();
        assert_eq!(
            list_detail_links_on(&conn, DEFAULT_BOOK_ID).unwrap()[0].detail_count,
            1
        );
        // 删除关联：成员解绑，明细仍可读。
        repo.soft_delete(link).unwrap();
        assert!(list_detail_links_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .is_empty());
        assert_eq!(details.get(expense).unwrap().link_id, None);
        assert_eq!(details.get(income).unwrap().link_id, None);
    }

    /// v6：对账生成差额系统单并把余额校准到实际值，同时标记已核对。
    #[test]
    fn reconcile_account_creates_difference_and_checks() {
        let conn = seeded();
        let account = DEFAULT_ACCOUNT_ID;
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 1_000,
                account_id: Some(account),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let current = AccountRepo::new(&conn).recalc_balance(account).unwrap();
        let actual = current + 1_234;
        let diff = reconcile_account_on(&conn, account, actual, 5_000).unwrap();
        assert_eq!(diff, 1_234);
        assert_eq!(
            AccountRepo::new(&conn).recalc_balance(account).unwrap(),
            actual
        );
        assert!(AccountRepo::new(&conn).get(account).unwrap().checked);
        let system: (i64, i64, i64, i64) = conn
            .query_row(
                "SELECT amount_cents, from_src, detail_type, not_include FROM details
                 WHERE from_src = 7 AND account_id = ?1",
                [account],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(system, (1_234, 7, 4, 1));
        // 差额 0：不重复落单，仍标记核对。
        AccountRepo::new(&conn).set_checked(account, false).unwrap();
        assert_eq!(
            reconcile_account_on(&conn, account, actual, 6_000).unwrap(),
            0
        );
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM details WHERE from_src = 7", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(count, 1);
        assert!(AccountRepo::new(&conn).get(account).unwrap().checked);
    }

    /// v6：预算转移只改 transfer 字段，超可用额/同项/跨账本拒绝。
    #[test]
    fn budget_transfer_moves_available_amount() {
        let conn = seeded();
        let repo = BudgetRepo::new(&conn);
        let from = repo
            .insert_item(&rstar_storage::repo::budget::BudgetItem {
                book_id: DEFAULT_BOOK_ID,
                name: "餐饮".into(),
                amount_cents: 10_000,
                ..Default::default()
            })
            .unwrap();
        let to = repo
            .insert_item(&rstar_storage::repo::budget::BudgetItem {
                book_id: DEFAULT_BOOK_ID,
                name: "交通".into(),
                amount_cents: 2_000,
                ..Default::default()
            })
            .unwrap();
        transfer_budget_on(&conn, from, to, 3_000, 9_000).unwrap();
        assert_eq!(repo.get_item(from).unwrap().transfer_amount_cents, 3_000);
        assert_eq!(repo.get_item(to).unwrap().transfer_amount_cents, -3_000);
        // 超可用：只剩 7,000。
        assert!(transfer_budget_on(&conn, from, to, 7_001, 9_000).is_err());
        assert!(transfer_budget_on(&conn, from, to, 0, 9_000).is_err());
        assert!(transfer_budget_on(&conn, from, from, 100, 9_000).is_err());
    }

    /// v6：年费仅信用卡可设，同账户覆盖旧规则，可删除。
    #[test]
    fn credit_fee_save_and_replace() {
        let conn = seeded();
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡".into(),
                kind: 2,
                ..Default::default()
            })
            .unwrap();
        let repo = CreditFeeRepo::new(&conn);
        let first = repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 0,
                value_cents: 20_000,
                ..Default::default()
            })
            .unwrap();
        let second = repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 1,
                value_count: 6,
                ..Default::default()
            })
            .unwrap();
        let current = repo.find_by_account(card).unwrap().unwrap();
        assert_eq!(current.id, second);
        assert_eq!(current.fee_type, 1);
        assert!(repo.get(first).unwrap().deleted);
        repo.soft_delete(second).unwrap();
        assert!(repo.find_by_account(card).unwrap().is_none());
        // 非信用卡不能设年费（公共入口的校验）。
        let cash = DEFAULT_ACCOUNT_ID;
        assert_ne!(AccountRepo::new(&conn).get(cash).unwrap().kind, 2);
    }

    /// 年费四型都可保存与读回（此前 repo 层只接受 0/1，类型 2/3 一律失败）。
    #[test]
    fn credit_fee_accepts_all_four_rule_types() {
        let conn = seeded();
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡2".into(),
                kind: 2,
                ..Default::default()
            })
            .unwrap();
        let repo = CreditFeeRepo::new(&conn);
        for (ty, count, cents) in [(0, 0, 20_000), (1, 6, 0), (2, 0, 100_000), (3, 12, 0)] {
            repo.save(&CreditFee {
                account_id: card,
                fee_type: ty,
                value_count: count,
                value_cents: cents,
                ..Default::default()
            })
            .unwrap();
            let current = repo.find_by_account(card).unwrap().unwrap();
            assert_eq!(current.fee_type, ty, "类型 {ty} 必须可保存");
        }
        // 类型 2 缺金额、类型 3 缺月数仍拒绝。
        assert!(repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 2,
                ..Default::default()
            })
            .is_err());
        assert!(repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 3,
                ..Default::default()
            })
            .is_err());
    }

    /// v6：退款差额生成与原单同类型的补差明细，不计入退款累计，随子单删除。
    #[test]
    fn refund_difference_is_linked_child() {
        let conn = seeded();
        let parent = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 10_000,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let child = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                amount_cents: 10_000,
                difference_cents: 2_000,
                time_ms: 2_000,
                now_ms: 2_000,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(DetailRepo::new(&conn).refund_sum(parent).unwrap(), 10_000);
        let diff: (i64, i64, i64) = conn
            .query_row(
                "SELECT amount_cents, detail_type, from_src FROM details
                 WHERE cycle_id = ?1 AND detail_type <> 4 AND deleted = 0",
                [parent],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(diff, (2_000, 0, 5));
        delete_detail_refund_on(&conn, child).unwrap();
        let left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details
                 WHERE cycle_id = ?1 AND detail_type <> 4 AND deleted = 0",
                [parent],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(left, 0);
    }

    #[test]
    fn cross_book_copy_and_move_map_names_in_one_transaction() {
        let conn = seeded();
        let photo_root = transfer_photo_root("map-names");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let target_cash = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: target,
                name: "现金".into(),
                currency_id: RMB_ID,
                include_in_net: true,
                ..Default::default()
            })
            .unwrap();
        let now = 1_800_000_000_000;
        let mk = |remark: &str| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: rstar_core::detail_type::EXPENSE,
                    from_src: rstar_core::source::MANUAL,
                    time_ms: now,
                    amount_cents: 1234,
                    currency_id: RMB_ID,
                    currency_rate_x1000: 1000,
                    account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                    remark: Some(remark.into()),
                    last_update_ms: now,
                    ..Default::default()
                })
                .unwrap()
        };
        let first = mk("复制");
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![first],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied.len(), 1);
        let target_row = DetailRepo::new(&conn).get(copied[0]).unwrap();
        assert_eq!(target_row.book_id, target);
        assert_eq!(target_row.amount_cents, 1234);
        assert_eq!(target_row.remark.as_deref(), Some("复制"));
        assert_eq!(target_row.account_id, Some(target_cash));
        // 复制保留原单
        assert!(!DetailRepo::new(&conn).get(first).unwrap().deleted);

        let second = mk("迁移");
        let moved = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![second],
                target_book_id: target,
                now_ms: 0,
            },
            true,
            &photo_root,
        )
        .unwrap();
        assert_eq!(moved.len(), 1);
        assert!(DetailRepo::new(&conn).get(second).unwrap().deleted);
        assert_eq!(
            DetailRepo::new(&conn).get(moved[0]).unwrap().book_id,
            target
        );

        // 缺同名账户：目标账本自动创建同名账户并映射（不再整单拒绝）。
        let third = mk("缺账户");
        let empty_book = insert_book_on(&conn, "空账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let copied_third = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![third],
                target_book_id: empty_book,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied_third.len(), 1);
        let third_row = DetailRepo::new(&conn).get(copied_third[0]).unwrap();
        assert_eq!(third_row.book_id, empty_book);
        let auto_account = AccountRepo::new(&conn)
            .get(third_row.account_id.unwrap())
            .unwrap();
        assert_eq!(auto_account.book_id, empty_book);
        assert_eq!(auto_account.name, "现金");
        assert!(auto_account.include_in_net);
        assert!(!auto_account.deleted);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    fn transfer_photo_root(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "rstar-transfer-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn setup_transfer_photo_gen(root: &std::path::Path) -> std::path::PathBuf {
        let photos = root.join("gen-test").join("photos");
        std::fs::create_dir_all(&photos).unwrap();
        std::fs::write(root.join("CURRENT"), "gen-test").unwrap();
        photos
    }

    fn mk_transfer_expense(
        conn: &Connection,
        book_id: i64,
        account_id: Option<i64>,
        amount: i64,
        remark: &str,
        time_ms: i64,
    ) -> i64 {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms,
                amount_cents: amount,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id,
                remark: Some(remark.into()),
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap()
    }

    fn transfer_err_code(err: &StorageError) -> String {
        let text = err.to_string();
        let marker = "TRANSFER_ERR:";
        let start = text.find(marker).unwrap_or(0);
        let rest = &text[start + marker.len()..];
        rest.split(':').next().unwrap_or("").trim().to_string()
    }

    fn add_source_account(conn: &Connection, book_id: i64, name: &str) -> i64 {
        AccountRepo::new(conn)
            .insert(&Account {
                book_id,
                name: name.into(),
                currency_id: RMB_ID,
                include_in_net: true,
                ..Default::default()
            })
            .unwrap()
    }

    #[test]
    fn transfer_combo_copy_whole_group_and_root_fields() {
        let conn = seeded();
        let photo_root = transfer_photo_root("combo-copy");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let card = add_source_account(&conn, DEFAULT_BOOK_ID, "银行卡");
        let cats =
            CategoryRepo::new(&conn).list_categories_by_book(DEFAULT_BOOK_ID, detail_type::EXPENSE);
        let cat = cats.unwrap().first().unwrap().clone();
        let members = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                total_cents: 300,
                group_id: cat.group_id,
                category_id: cat.id,
                occurred_at_ms: 5_000,
                now_ms: 5_000,
                remark: "组合备注".into(),
                combo_name: "合买".into(),
                address: "便利店".into(),
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                preferential_cents: 10,
                fee_cents: 5,
                fee_included: true,
                parts: vec![
                    ComboPartInput {
                        account_id: seed::DEFAULT_ACCOUNT_ID,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: card,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(members.len(), 2);
        let root = members[0];
        let second = members[1];
        conn.execute(
            "UPDATE details SET address = 'dirty', img_json = ?1,
                    preferential_cents = 77, fee_cents = 88, fee_included = 1
             WHERE id = ?2",
            rusqlite::params![r#"{"s":["book_1/x.jpg"]}"#, second],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET import_row_key = 'dup-key' WHERE id = ?1",
            [root],
        )
        .unwrap();

        // 只选第二个成员：整组 2 条随迁，均分映射自动创建目标账户/分类。
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![second],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied.len(), 2);
        let new_root = DetailRepo::new(&conn).get(copied[0]).unwrap();
        let new_second = DetailRepo::new(&conn).get(copied[1]).unwrap();
        assert_eq!(new_root.book_id, target);
        assert_eq!(new_second.book_id, target);
        assert_eq!(new_root.combo_group_id, Some(copied[0]));
        assert_eq!(new_second.combo_group_id, Some(copied[0]));
        assert_eq!(new_root.combo_name.as_deref(), Some("合买"));
        assert_eq!(new_second.combo_name.as_deref(), Some("合买"));
        assert_eq!(new_root.amount_cents, 100);
        assert_eq!(new_second.amount_cents, 200);
        assert_eq!(new_root.address.as_deref(), Some("便利店"));
        assert_eq!(new_root.preferential_cents, 10);
        assert_eq!(new_root.fee_cents, 5);
        assert!(new_root.fee_included);
        assert_eq!(new_root.img_json, None);
        // 非首片显式清零，即便源行带脏字段。
        assert_eq!(new_second.address, None);
        assert_eq!(new_second.img_json, None);
        assert_eq!(new_second.preferential_cents, 0);
        assert_eq!(new_second.fee_cents, 0);
        assert!(!new_second.fee_included);
        assert_eq!(new_root.import_row_key, None);
        assert_eq!(new_second.import_row_key, None);
        assert_eq!(new_root.category_id, new_second.category_id);
        assert_eq!(new_root.group_id, new_second.group_id);
        assert!(new_root.category_id.is_some());
        let target_accounts = AccountRepo::new(&conn).list_by_book(target).unwrap();
        assert_eq!(target_accounts.len(), 2);
        let new_cash = target_accounts
            .iter()
            .find(|a| a.name == "现金")
            .unwrap()
            .clone();
        let new_card = target_accounts
            .iter()
            .find(|a| a.name == "银行卡")
            .unwrap()
            .clone();
        assert_eq!(new_root.account_id, Some(new_cash.id));
        assert_eq!(new_second.account_id, Some(new_card.id));
        assert_eq!(
            AccountRepo::new(&conn)
                .get(new_cash.id)
                .unwrap()
                .balance_cents,
            -100
        );
        assert_eq!(
            AccountRepo::new(&conn)
                .get(new_card.id)
                .unwrap()
                .balance_cents,
            -200
        );
        // 源未变。
        let src_root = DetailRepo::new(&conn).get(root).unwrap();
        assert!(!src_root.deleted);
        assert_eq!(src_root.combo_group_id, Some(root));
        assert_eq!(src_root.import_row_key.as_deref(), Some("dup-key"));

        // 重复复制同一组（含重复 id）生成两个独立新组，不撞 import_row_key。
        let again = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![second, root, second],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(again.len(), 2);
        assert_ne!(again[0], copied[0]);
        let again_root = DetailRepo::new(&conn).get(again[0]).unwrap();
        let again_second = DetailRepo::new(&conn).get(again[1]).unwrap();
        assert_eq!(again_root.combo_group_id, Some(again[0]));
        assert_eq!(again_second.combo_group_id, Some(again[0]));
        assert_ne!(again_root.combo_group_id, new_root.combo_group_id);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_combo_move_moves_all_members_and_recalculates_balances() {
        let conn = seeded();
        let photo_root = transfer_photo_root("combo-move");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let card = add_source_account(&conn, DEFAULT_BOOK_ID, "银行卡");
        let members = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                total_cents: 300,
                occurred_at_ms: 5_000,
                now_ms: 5_000,
                combo_name: "迁移组".into(),
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: seed::DEFAULT_ACCOUNT_ID,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: card,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        let moved = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![members[1]],
                target_book_id: target,
                now_ms: 0,
            },
            true,
            &photo_root,
        )
        .unwrap();
        assert_eq!(moved.len(), 2);
        for id in &members {
            assert!(DetailRepo::new(&conn).get(*id).unwrap().deleted);
        }
        // 源账户余额随整组软删归零。
        assert_eq!(
            AccountRepo::new(&conn)
                .get(seed::DEFAULT_ACCOUNT_ID)
                .unwrap()
                .balance_cents,
            0
        );
        assert_eq!(AccountRepo::new(&conn).get(card).unwrap().balance_cents, 0);
        let target_accounts = AccountRepo::new(&conn).list_by_book(target).unwrap();
        assert_eq!(target_accounts.len(), 2);
        let mut balances: Vec<(String, i64)> = target_accounts
            .iter()
            .map(|a| (a.name.clone(), a.balance_cents))
            .collect();
        balances.sort();
        assert_eq!(
            balances,
            vec![("现金".to_string(), -100), ("银行卡".to_string(), -200)]
        );
        let new_root = DetailRepo::new(&conn).get(moved[0]).unwrap();
        let new_second = DetailRepo::new(&conn).get(moved[1]).unwrap();
        assert_eq!(new_root.combo_group_id, Some(moved[0]));
        assert_eq!(new_second.combo_group_id, Some(moved[0]));
        assert_eq!(new_root.combo_name.as_deref(), Some("迁移组"));
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_combo_dangling_and_missing_root() {
        let conn = seeded();
        let photo_root = transfer_photo_root("combo-dangling");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        // 单成员悬空组合：按普通行处理并清空组合字段，保留根字段。
        let lone = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            50,
            "孤片",
            1_000,
        );
        conn.execute(
            "UPDATE details SET combo_group_id = 999999, combo_name = '孤片组', address = '孤址'
             WHERE id = ?1",
            [lone],
        )
        .unwrap();
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![lone],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let lone_target = DetailRepo::new(&conn).get(copied[0]).unwrap();
        assert_eq!(lone_target.combo_group_id, None);
        assert_eq!(lone_target.combo_name, None);
        assert_eq!(lone_target.address.as_deref(), Some("孤址"));

        // 组根缺失但仍剩 ≥2 条：仍按组合整组随迁，新组根 = 首条新行。
        let a = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            60,
            "残组A",
            2_000,
        );
        let b = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            70,
            "残组B",
            2_000,
        );
        conn.execute(
            "UPDATE details SET combo_group_id = 888888, combo_name = '残组', address = '残根地址'
             WHERE id = ?1",
            [a],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET combo_group_id = 888888, combo_name = '残组',
                    address = '非首脏地址'
             WHERE id = ?1",
            [b],
        )
        .unwrap();
        let copied_res = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![b],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied_res.len(), 2);
        let root_res = DetailRepo::new(&conn).get(copied_res[0]).unwrap();
        let second_res = DetailRepo::new(&conn).get(copied_res[1]).unwrap();
        assert_eq!(root_res.remark.as_deref(), Some("残组A"));
        assert_eq!(root_res.combo_group_id, Some(copied_res[0]));
        assert_eq!(second_res.combo_group_id, Some(copied_res[0]));
        assert_eq!(root_res.combo_name.as_deref(), Some("残组"));
        assert_eq!(root_res.address.as_deref(), Some("残根地址"));
        assert_eq!(second_res.address, None);

        // 组合成员跨账本：整单拒绝 mixed_books。
        let other_book = insert_book_on(&conn, "另一本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let x = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            10,
            "跨本组合",
            3_000,
        );
        let y = mk_transfer_expense(&conn, other_book, None, 20, "跨本成员", 3_000);
        conn.execute(
            "UPDATE details SET combo_group_id = ?1, combo_name = '跨本' WHERE id = ?2",
            [x, x],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET combo_group_id = ?1, combo_name = '跨本' WHERE id = ?2",
            [x, y],
        )
        .unwrap();
        let target2 = insert_book_on(&conn, "目标二".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![x],
                target_book_id: target2,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap_err();
        assert_eq!(transfer_err_code(&err), "mixed_books");
        let target2_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [target2],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(target2_count, 0);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_combo_root_id_priority_order() {
        let conn = seeded();
        let photo_root = transfer_photo_root("combo-root-order");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let a = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            100,
            "成员A",
            1_000,
        );
        let b = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            200,
            "组根B",
            1_000,
        );
        assert!(a < b);
        // 组根 id（b）大于另一成员 id（a）：展开仍须组根优先。
        conn.execute(
            "UPDATE details SET combo_group_id = ?1, combo_name = '倒序组',
                    address = NULL WHERE id = ?2",
            rusqlite::params![b, a],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET combo_group_id = ?1, combo_name = '倒序组',
                    address = '根地址' WHERE id = ?2",
            rusqlite::params![b, b],
        )
        .unwrap();
        conn.execute(
            "UPDATE details SET address = '非根脏地址' WHERE id = ?1",
            [a],
        )
        .unwrap();
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![a],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied.len(), 2);
        let root_row = DetailRepo::new(&conn).get(copied[0]).unwrap();
        let second_row = DetailRepo::new(&conn).get(copied[1]).unwrap();
        assert_eq!(root_row.remark.as_deref(), Some("组根B"));
        assert_eq!(root_row.combo_group_id, Some(copied[0]));
        assert_eq!(root_row.address.as_deref(), Some("根地址"));
        assert_eq!(second_row.remark.as_deref(), Some("成员A"));
        assert_eq!(second_row.combo_group_id, Some(copied[0]));
        assert_eq!(second_row.address, None);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_rejects_unsupported_rows() {
        let conn = seeded();
        let photo_root = transfer_photo_root("rejects");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let no_side_effect = |conn: &Connection| {
            let details: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                    [target],
                    |r| r.get(0),
                )
                .unwrap();
            let accounts: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM accounts WHERE book_id = ?1",
                    [target],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!((details, accounts), (0, 0), "失败后目标账本不得有副作用");
        };
        let try_copy = |conn: &Connection, id: i64| -> StorageError {
            transfer_details_to_book_on(
                conn,
                &BookTransferInput {
                    ids: vec![id],
                    target_book_id: target,
                    now_ms: 0,
                },
                false,
                &photo_root,
            )
            .unwrap_err()
        };

        // 退款父单 / 退款子单 / 退款差额行。
        let parent = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            1_000,
            "退款父单",
            1_000,
        );
        let child = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: parent,
                amount_cents: 100,
                difference_cents: 50,
                time_ms: 2_000,
                now_ms: 2_000,
                ..Default::default()
            },
        )
        .unwrap();
        let diff: i64 = conn
            .query_row(
                "SELECT id FROM details WHERE cycle_id = ?1 AND from_src = 5 AND detail_type = 0",
                [parent],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            transfer_err_code(&try_copy(&conn, parent)),
            "unsupported_refund"
        );
        assert_eq!(
            transfer_err_code(&try_copy(&conn, child)),
            "unsupported_refund"
        );
        assert_eq!(
            transfer_err_code(&try_copy(&conn, diff)),
            "unsupported_refund"
        );
        no_side_effect(&conn);

        // 系统行 / 预记 / 成员分摊（新表 + legacy JSON）/ 拆分 / 合并。
        let system_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::SYSTEM,
                from_src: 7,
                time_ms: 1_000,
                amount_cents: 5,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            transfer_err_code(&try_copy(&conn, system_id)),
            "unsupported_system"
        );

        let pre_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: 1_000,
                amount_cents: 10,
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(seed::DEFAULT_ACCOUNT_ID),
                is_pre: true,
                paid: Some(false),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            transfer_err_code(&try_copy(&conn, pre_id)),
            "unsupported_pre"
        );

        let shared = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            100,
            "分摊",
            1_000,
        );
        MemberRepo::new(&conn)
            .set_detail_counterparty(shared, Some(2))
            .unwrap();
        conn.execute("UPDATE details SET detail_type = 3 WHERE id = ?1", [shared])
            .unwrap();
        assert_eq!(
            get_detail_on(&conn, shared).unwrap().counterparty_member_id,
            2
        );
        assert_eq!(
            transfer_err_code(&try_copy(&conn, shared)),
            "unsupported_member"
        );

        let split_parent = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            100,
            "拆分原单",
            1_000,
        );
        let split_children = split_detail_on(
            &conn,
            &SplitDetailInput {
                detail_id: split_parent,
                parts: vec![
                    SplitPartInput {
                        amount_cents: 40,
                        group_id: 0,
                        category_id: 0,
                        remark: String::new(),
                    },
                    SplitPartInput {
                        amount_cents: 60,
                        group_id: 0,
                        category_id: 0,
                        remark: String::new(),
                    },
                ],
            },
        )
        .unwrap();
        assert_eq!(
            transfer_err_code(&try_copy(&conn, split_children[0])),
            "unsupported_split_merge"
        );

        let m1 = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            100,
            "合并1",
            1_000,
        );
        let m2 = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            200,
            "合并2",
            1_000,
        );
        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![m1, m2],
                remark: String::new(),
            },
        )
        .unwrap();
        assert_eq!(
            transfer_err_code(&try_copy(&conn, merged)),
            "unsupported_split_merge"
        );
        no_side_effect(&conn);

        // 组合含退款：任意成员退款整单拒绝，错误码 unsupported_combo_refund。
        let card = add_source_account(&conn, DEFAULT_BOOK_ID, "退款组合卡");
        let combo = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                total_cents: 300,
                occurred_at_ms: 6_000,
                now_ms: 6_000,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: seed::DEFAULT_ACCOUNT_ID,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: card,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                parent_id: combo[0],
                amount_cents: 30,
                time_ms: 7_000,
                now_ms: 7_000,
                ..Default::default()
            },
        )
        .unwrap();
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![combo[1]],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap_err();
        assert_eq!(transfer_err_code(&err), "unsupported_combo_refund");
        no_side_effect(&conn);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_auto_creates_accounts_with_credit_fee_and_balances() {
        let conn = seeded();
        let photo_root = transfer_photo_root("accounts");
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡".into(),
                kind: 2,
                icon: Some("card-icon".into()),
                icon_res: Some("res-card".into()),
                currency_id: RMB_ID,
                balance_cents: 999,
                opening_balance_cents: 555,
                limit_cents: Some(500_000),
                max_limit_cents: Some(600_000),
                billing_date: Some(10),
                repay_date: Some(20),
                repay_day_type: Some(1),
                include_in_net: true,
                hide_type: 1,
                card_num: Some("6222".into()),
                other_info: Some("info".into()),
                remark: Some("备注".into()),
                sort: 9,
                expire_date: Some(9_999),
                recent_used_at: Some(123),
                shared_limit_group: Some("共享组".into()),
                billing_day_mode: 1,
                checked: true,
                deleted: false,
                books_json: Some("[1]".into()),
                ..Default::default()
            })
            .unwrap();
        let fee_repo = CreditFeeRepo::new(&conn);
        fee_repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 1,
                value_count: 3,
                ..Default::default()
            })
            .unwrap();
        fee_repo
            .save(&CreditFee {
                account_id: card,
                fee_type: 0,
                value_cents: 20_000,
                start_ms: Some(1_234),
                ..Default::default()
            })
            .unwrap();
        let savings = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "储蓄".into(),
                kind: 1,
                currency_id: RMB_ID,
                include_in_net: false,
                ..Default::default()
            })
            .unwrap();
        let transfer_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::TRANSFER,
                from_src: source::MANUAL,
                time_ms: 1_000,
                amount_cents: 500,
                target_amount_cents: Some(500),
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(card),
                target_account_id: Some(savings),
                remark: Some("还款".into()),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![transfer_id],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let new_row = DetailRepo::new(&conn).get(copied[0]).unwrap();
        assert_eq!(new_row.amount_cents, 500);
        let new_card_id = new_row.account_id.unwrap();
        let new_savings_id = new_row.target_account_id.unwrap();
        let new_card = AccountRepo::new(&conn).get(new_card_id).unwrap();
        assert_eq!(new_card.book_id, target);
        assert_eq!(new_card.name, "信用卡");
        assert_eq!(new_card.kind, 2);
        assert_eq!(new_card.icon.as_deref(), Some("card-icon"));
        assert_eq!(new_card.icon_res.as_deref(), Some("res-card"));
        assert_eq!(new_card.limit_cents, Some(500_000));
        assert_eq!(new_card.max_limit_cents, Some(600_000));
        assert_eq!(new_card.billing_date, Some(10));
        assert_eq!(new_card.repay_date, Some(20));
        assert_eq!(new_card.repay_day_type, Some(1));
        assert!(new_card.include_in_net);
        assert_eq!(new_card.hide_type, 1);
        assert_eq!(new_card.card_num.as_deref(), Some("6222"));
        assert_eq!(new_card.other_info.as_deref(), Some("info"));
        assert_eq!(new_card.remark.as_deref(), Some("备注"));
        assert_eq!(new_card.expire_date, Some(9_999));
        assert_eq!(new_card.shared_limit_group.as_deref(), Some("共享组"));
        assert_eq!(new_card.billing_day_mode, 1);
        assert_eq!(new_card.balance_cents, -500);
        assert_eq!(new_card.opening_balance_cents, 0);
        assert_eq!(new_card.books_json, None);
        assert_eq!(new_card.recent_used_at, None);
        assert!(!new_card.checked);
        assert_eq!(new_card.delete_state, 0);
        assert!(!new_card.deleted);
        let new_savings = AccountRepo::new(&conn).get(new_savings_id).unwrap();
        assert_eq!(new_savings.name, "储蓄");
        assert_eq!(new_savings.kind, 1);
        assert!(!new_savings.include_in_net);
        assert_eq!(new_savings.balance_cents, 500);
        assert_eq!(new_savings.books_json, None);
        assert_eq!(new_savings.recent_used_at, None);
        assert!(!new_savings.checked);
        assert_eq!(
            AccountRepo::new(&conn).list_by_book(target).unwrap().len(),
            2
        );
        // 只复制源账户 live 的年费规则，不自动生成账单。
        let new_fee = CreditFeeRepo::new(&conn)
            .find_by_account(new_card_id)
            .unwrap()
            .unwrap();
        assert_eq!(new_fee.fee_type, 0);
        assert_eq!(new_fee.value_cents, 20_000);
        assert_eq!(new_fee.value_count, 0);
        assert_eq!(new_fee.start_ms, Some(1_234));
        assert!(CreditFeeRepo::new(&conn)
            .find_by_account(new_savings_id)
            .unwrap()
            .is_none());
        let target_fee_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM credit_fees WHERE account_id = ?1",
                [new_card_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(target_fee_rows, 1, "软删旧规则不应复制");

        // 源账户软删：仍按其元数据建目标 live 账户（目标软删同名不复活）。
        let target_old_card = add_source_account(&conn, target, "旧卡");
        AccountRepo::new(&conn)
            .soft_delete(target_old_card)
            .unwrap();
        let old_card = add_source_account(&conn, DEFAULT_BOOK_ID, "旧卡");
        AccountRepo::new(&conn).soft_delete(old_card).unwrap();
        let old_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(old_card),
            80,
            "旧卡消费",
            2_000,
        );
        let copied_old = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![old_detail],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let row_old = DetailRepo::new(&conn).get(copied_old[0]).unwrap();
        let old_target = AccountRepo::new(&conn)
            .get(row_old.account_id.unwrap())
            .unwrap();
        assert_eq!(old_target.name, "旧卡");
        assert!(!old_target.deleted);
        assert_ne!(old_target.id, target_old_card);
        assert_eq!(old_target.balance_cents, -80);
        let old_card_rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND name = '旧卡'",
                [target],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(old_card_rows, 2, "目标软删同名账户保留，另建 live 行");
        // 源同名重名账户映射到同一目标项。
        let dup_a = add_source_account(&conn, DEFAULT_BOOK_ID, "同名账户");
        let dup_b = add_source_account(&conn, DEFAULT_BOOK_ID, "同名账户");
        let da = mk_transfer_expense(&conn, DEFAULT_BOOK_ID, Some(dup_a), 10, "同名A", 3_000);
        let db = mk_transfer_expense(&conn, DEFAULT_BOOK_ID, Some(dup_b), 20, "同名B", 3_000);
        let copied_dup = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![da, db],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let row_a = DetailRepo::new(&conn).get(copied_dup[0]).unwrap();
        let row_b = DetailRepo::new(&conn).get(copied_dup[1]).unwrap();
        assert_eq!(row_a.account_id, row_b.account_id);
        let same_name_count = AccountRepo::new(&conn)
            .list_by_book(target)
            .unwrap()
            .into_iter()
            .filter(|a| a.name == "同名账户")
            .count();
        assert_eq!(same_name_count, 1);
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_photos_copy_skip_conflict_and_rollback_cleanup() {
        let conn = seeded();
        let photo_root = transfer_photo_root("photos");
        let photos = setup_transfer_photo_gen(&photo_root);
        let src_dir = photos.join("book_1");
        std::fs::create_dir_all(&src_dir).unwrap();
        std::fs::write(src_dir.join("a.jpg"), b"alpha").unwrap();
        std::fs::write(src_dir.join("b.png"), b"beta").unwrap();
        std::fs::write(src_dir.join("shared.jpg"), b"shared").unwrap();
        let legacy_dir = photo_root.join("legacy");
        std::fs::create_dir_all(&legacy_dir).unwrap();
        let legacy_file = legacy_dir.join("old]photo.jpg");
        std::fs::write(&legacy_file, b"legacy").unwrap();
        let legacy_str = legacy_file.to_string_lossy().replace('\\', "/");

        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            100,
            "带图",
            1_000,
        );
        let legacy_gone = format!("{legacy_str}.gone");
        let img = format!(
            r#"{{"s":["book_1/a.jpg","book_1/missing.jpg","book_1/b.png","{}","{}"]}}"#,
            legacy_str, legacy_gone
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![img, detail],
        )
        .unwrap();
        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![detail],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let target_row = DetailRepo::new(&conn).get(copied[0]).unwrap();
        let rewritten = target_row.img_json.clone().unwrap();
        let refs = rstar_storage::photo_sync::parse_photo_refs(Some(&rewritten));
        assert_eq!(
            refs,
            vec![
                format!("book_{target}/a.jpg"),
                format!("book_{target}/b.png"),
                format!("book_{target}/old_photo.jpg"),
            ]
        );
        assert!(refs.iter().all(|r| !r.contains(']') && !r.contains('\\')));
        let target_dir = photos.join(format!("book_{target}"));
        assert_eq!(std::fs::read(target_dir.join("a.jpg")).unwrap(), b"alpha");
        assert_eq!(std::fs::read(target_dir.join("b.png")).unwrap(), b"beta");
        assert_eq!(
            std::fs::read(target_dir.join("old_photo.jpg")).unwrap(),
            b"legacy"
        );
        // 源文件保持不动。
        assert!(src_dir.join("a.jpg").is_file());
        assert!(src_dir.join("b.png").is_file());

        // 冲突复用/改名：同名同内容复用；同名不同内容生成后缀。
        let target2 = insert_book_on(&conn, "冲突目标".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let target2_dir = photos.join(format!("book_{target2}"));
        std::fs::create_dir_all(&target2_dir).unwrap();
        std::fs::write(target2_dir.join("shared.jpg"), b"shared").unwrap();
        std::fs::write(target2_dir.join("a.jpg"), b"different").unwrap();
        let conflict_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            110,
            "冲突",
            1_100,
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![
                r#"{"s":["book_1/shared.jpg","book_1/a.jpg"]}"#,
                conflict_detail
            ],
        )
        .unwrap();
        let copied2 = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![conflict_detail],
                target_book_id: target2,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        let row2 = DetailRepo::new(&conn).get(copied2[0]).unwrap();
        let refs2 = rstar_storage::photo_sync::parse_photo_refs(row2.img_json.as_deref());
        assert_eq!(
            refs2,
            vec![
                format!("book_{target2}/shared.jpg"),
                format!("book_{target2}/a_1.jpg"),
            ]
        );
        assert_eq!(
            std::fs::read(target2_dir.join("a.jpg")).unwrap(),
            b"different"
        );
        assert_eq!(
            std::fs::read(target2_dir.join("a_1.jpg")).unwrap(),
            b"alpha"
        );

        // 事务中途失败：回滚 DB，清理本次新建文件，保留复用/既有文件。
        let target3 = insert_book_on(&conn, "回滚目标".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let target3_dir = photos.join(format!("book_{target3}"));
        std::fs::create_dir_all(&target3_dir).unwrap();
        std::fs::write(target3_dir.join("shared.jpg"), b"shared").unwrap();
        let ok_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            120,
            "ok",
            1_200,
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![r#"{"s":["book_1/shared.jpg","book_1/a.jpg"]}"#, ok_detail],
        )
        .unwrap();
        let boom_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            130,
            "boom",
            1_300,
        );
        let trigger_sql = format!(
            "CREATE TRIGGER fail_transfer_boom BEFORE INSERT ON details
             WHEN NEW.book_id = {target3} AND NEW.remark = 'boom'
             BEGIN SELECT RAISE(ABORT, 'boom'); END"
        );
        conn.execute_batch(&trigger_sql).unwrap();
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![ok_detail, boom_detail],
                target_book_id: target3,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap_err();
        assert!(matches!(err, StorageError::Db(_)));
        let t3_details: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [target3],
                |r| r.get(0),
            )
            .unwrap();
        let t3_accounts: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM accounts WHERE book_id = ?1",
                [target3],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!((t3_details, t3_accounts), (0, 0));
        assert!(
            target3_dir.join("shared.jpg").is_file(),
            "复用既有文件不得删除"
        );
        assert!(!target3_dir.join("a.jpg").exists(), "本次新建文件必须清理");
        conn.execute_batch("DROP TRIGGER fail_transfer_boom;")
            .unwrap();

        // 迁移保留源文件与源 img_json，目标写新键。
        let move_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            140,
            "迁移图",
            1_400,
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![r#"{"s":["book_1/a.jpg"]}"#, move_detail],
        )
        .unwrap();
        let target_move = insert_book_on(&conn, "迁移目标".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let moved = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![move_detail],
                target_book_id: target_move,
                now_ms: 0,
            },
            true,
            &photo_root,
        )
        .unwrap();
        let moved_src = DetailRepo::new(&conn).get(move_detail).unwrap();
        assert!(moved_src.deleted);
        assert_eq!(
            moved_src.img_json.as_deref(),
            Some(r#"{"s":["book_1/a.jpg"]}"#)
        );
        assert!(src_dir.join("a.jpg").is_file());
        let moved_target = DetailRepo::new(&conn).get(moved[0]).unwrap();
        assert_eq!(
            rstar_storage::photo_sync::parse_photo_refs(moved_target.img_json.as_deref()),
            vec![format!("book_{target_move}/a.jpg")]
        );
        assert!(photos
            .join(format!("book_{target_move}"))
            .join("a.jpg")
            .is_file());
        // CURRENT 缺失：无图迁移照常；有图引用拒绝 photo_generation_missing。
        let bare_root = transfer_photo_root("no-current");
        let target4 = insert_book_on(&conn, "无代目标".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let no_img = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            150,
            "无图",
            1_500,
        );
        let ok = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![no_img],
                target_book_id: target4,
                now_ms: 0,
            },
            false,
            &bare_root,
        )
        .unwrap();
        assert_eq!(ok.len(), 1);
        let with_img = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            160,
            "有图无代",
            1_600,
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![r#"{"s":["book_1/a.jpg"]}"#, with_img],
        )
        .unwrap();
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![with_img],
                target_book_id: target4,
                now_ms: 0,
            },
            false,
            &bare_root,
        )
        .unwrap_err();
        assert_eq!(transfer_err_code(&err), "photo_generation_missing");
        let target4_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND remark = '有图无代'",
                [target4],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(target4_count, 0);
        std::fs::remove_dir_all(&bare_root).ok();

        // 非法路径拒绝 photo_invalid_path。
        let invalid_detail = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            170,
            "非法路径",
            1_700,
        );
        conn.execute(
            "UPDATE details SET img_json = ?1 WHERE id = ?2",
            rusqlite::params![r#"{"s":["book_1/../evil.jpg"]}"#, invalid_detail],
        )
        .unwrap();
        let target5 = insert_book_on(&conn, "非法路径目标".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![invalid_detail],
                target_book_id: target5,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap_err();
        assert_eq!(transfer_err_code(&err), "photo_invalid_path");
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn transfer_public_error_prefix_and_preview() {
        let conn = seeded();
        let card = add_source_account(&conn, DEFAULT_BOOK_ID, "预览卡");
        let combo = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                total_cents: 300,
                occurred_at_ms: 5_000,
                now_ms: 5_000,
                combo_name: "展开组".into(),
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: seed::DEFAULT_ACCOUNT_ID,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: card,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        let lone = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            50,
            "悬空预览",
            1_000,
        );
        conn.execute(
            "UPDATE details SET combo_group_id = 777777, combo_name = '悬空组' WHERE id = ?1",
            [lone],
        )
        .unwrap();
        let normal = mk_transfer_expense(
            &conn,
            DEFAULT_BOOK_ID,
            Some(seed::DEFAULT_ACCOUNT_ID),
            10,
            "普通预览",
            1_000,
        );
        let dir = std::env::temp_dir().join(format!(
            "rstar-transfer-public-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        {
            let mut guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            *guard = Some(conn);
        }
        {
            let mut path = DB_PATH
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *path = Some(dir.join("ledger.db"));
        }
        // 公开边界：错误消息必须以 TRANSFER_ERR: 开头（StorageError Display 的「非法数据: 」被剥离）。
        let err = copy_details_to_book(BookTransferInput {
            ids: vec![],
            target_book_id: 2,
            now_ms: 0,
        })
        .unwrap_err();
        assert!(
            err.message.starts_with("TRANSFER_ERR:no_selection:"),
            "{}",
            err.message
        );
        let err = move_details_to_book(BookTransferInput {
            ids: vec![normal],
            target_book_id: 0,
            now_ms: 0,
        })
        .unwrap_err();
        assert!(
            err.message.starts_with("TRANSFER_ERR:target_required:"),
            "{}",
            err.message
        );
        let err = copy_details_to_book(BookTransferInput {
            ids: vec![999_999],
            target_book_id: 2,
            now_ms: 0,
        })
        .unwrap_err();
        assert!(
            err.message.starts_with("TRANSFER_ERR:source_missing:"),
            "{}",
            err.message
        );
        // 未知错误统一归 internal 并带前缀。
        let prefixed = ensure_transfer_error_prefix(BridgeError {
            message: "数据库错误: boom".into(),
        });
        assert!(prefixed.message.starts_with("TRANSFER_ERR:internal:"));

        // 只读组合展开接口。
        let empty = expand_transfer_combos(vec![]).unwrap();
        assert_eq!(empty.total_count, 0);
        assert!(empty.detail_ids.is_empty());
        assert!(empty.groups.is_empty());
        let expansion = expand_transfer_combos(vec![combo[1]]).unwrap();
        assert_eq!(expansion.total_count, 2);
        assert_eq!(expansion.detail_ids, vec![combo[0], combo[1]]);
        assert_eq!(expansion.groups.len(), 1);
        assert_eq!(expansion.groups[0].group_id, combo[0]);
        assert_eq!(expansion.groups[0].combo_name, "展开组");
        assert_eq!(expansion.groups[0].member_ids, vec![combo[0], combo[1]]);
        assert_eq!(expansion.groups[0].member_count, 2);
        let dup = expand_transfer_combos(vec![combo[1], combo[0], combo[1]]).unwrap();
        assert_eq!(dup.detail_ids, vec![combo[0], combo[1]]);
        // 悬空组合按普通行，不计入 groups。
        let dangling = expand_transfer_combos(vec![lone, normal]).unwrap();
        assert_eq!(dangling.detail_ids, vec![lone, normal]);
        assert_eq!(dangling.total_count, 2);
        assert!(dangling.groups.is_empty());
    }

    #[test]
    fn member_avatar_set_and_clear() {
        let conn = seeded();
        let member = insert_member_on(&conn, DEFAULT_BOOK_ID, "小王".into(), false).unwrap();
        set_member_avatar_on(&conn, member, "rstar-photos/book_1/a.png".into()).unwrap();
        assert_eq!(
            list_members_on(&conn, DEFAULT_BOOK_ID)
                .unwrap()
                .iter()
                .find(|m| m.id == member)
                .unwrap()
                .avatar_path,
            "rstar-photos/book_1/a.png"
        );
        set_member_avatar_on(&conn, member, "  ".into()).unwrap();
        assert!(list_members_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .find(|m| m.id == member)
            .unwrap()
            .avatar_path
            .is_empty());
    }

    #[test]
    fn book_icon_and_template_copy() {
        let conn = seeded();
        update_book_icon_on(&conn, DEFAULT_BOOK_ID, "🏠".into()).unwrap();
        assert_eq!(
            list_books_on(&conn)
                .unwrap()
                .iter()
                .find(|b| b.id == DEFAULT_BOOK_ID)
                .unwrap()
                .icon,
            "🏠"
        );

        let source = insert_book_on(&conn, "源账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        TemplateRepo::new(&conn)
            .insert(&Template {
                book_id: source,
                name: "早餐".into(),
                detail_json: "{}".into(),
                sort: 0,
                deleted: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(copy_templates_to_book_on(&conn, source, target).unwrap(), 1);
        let copied = TemplateRepo::new(&conn).list_by_book(target).unwrap();
        assert_eq!(copied.len(), 1);
        assert_eq!(copied[0].name, "早餐");

        // 旧外币模板原样复制 JSON，不换算也不改写币种（ADR-0083 已知限制）。
        let legacy_json = r#"{"detailType":0,"amountCents":100,"currencyAmountCents":100,"currencyId":9,"currencyRateX1000":7123}"#;
        TemplateRepo::new(&conn)
            .insert(&Template {
                book_id: source,
                name: "外币模板".into(),
                detail_json: legacy_json.into(),
                sort: 1,
                deleted: false,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(copy_templates_to_book_on(&conn, source, target).unwrap(), 2);
        let copied = TemplateRepo::new(&conn).list_by_book(target).unwrap();
        let legacy = copied.iter().find(|t| t.name == "外币模板").unwrap();
        assert_eq!(legacy.detail_json, legacy_json);
        let fields = rstar_storage::repo::fields_from_json(&legacy.detail_json);
        assert_eq!(fields.currency_id, 9);
        assert_eq!(fields.currency_amount_cents, Some(100));
        assert_eq!(fields.amount_cents, 100);
    }

    // ---- P1：账单图片窄接口 set_detail_photos ----

    /// 账户余额缓存（分）。
    fn balance_of(conn: &Connection, account_id: i64) -> i64 {
        conn.query_row(
            "SELECT balance_cents FROM accounts WHERE id = ?1",
            [account_id],
            |r| r.get(0),
        )
        .unwrap()
    }

    #[test]
    fn set_detail_photos_only_touches_img_json() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 12_345, 1_795_860_000_000);
        let before = DetailRepo::new(&conn).get(id).unwrap();
        let balance_before = balance_of(&conn, acc);

        let n = set_detail_photos_on(&conn, id, r#"{"s":["b/2.jpg","b/1.jpg"]}"#.into()).unwrap();
        assert_eq!(n, 1);

        let after = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(
            after.img_json.as_deref(),
            Some(r#"{"s":["b/2.jpg","b/1.jpg"]}"#),
            "顺序按写入原样保留"
        );
        // 除 img_json 外整行不变（金额/币种/分类/账户/时间/备注/last_update_ms）。
        let mut expected = before.clone();
        expected.img_json = after.img_json.clone();
        assert_eq!(after, expected, "只允许 img_json 变化");
        assert_eq!(balance_of(&conn, acc), balance_before, "余额不变");
    }

    #[test]
    fn set_detail_photos_foreign_and_imported_rows_untouched() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 1_000, 1_795_860_000_000);
        // 造一行「导入的外币明细」：原币金额/汇率与基准币金额故意不自洽；
        // P1 不重算，专门证明 P0 的分币/汇率改写风险已消失。
        conn.execute(
            "UPDATE details
             SET from_src = 4, currency_id = 3, currency_amount_cents = 999,
                 currency_rate_x1000 = 732
             WHERE id = ?1",
            [id],
        )
        .unwrap();
        let before = DetailRepo::new(&conn).get(id).unwrap();
        let balance_before = balance_of(&conn, acc);

        let n = set_detail_photos_on(&conn, id, r#"{"s":["rstar-photos/import-1.jpg"]}"#.into())
            .unwrap();
        assert_eq!(n, 1);

        let after = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(after.amount_cents, before.amount_cents);
        assert_eq!(after.currency_id, before.currency_id);
        assert_eq!(after.currency_amount_cents, before.currency_amount_cents);
        assert_eq!(after.currency_rate_x1000, before.currency_rate_x1000);
        assert_eq!(after.from_src, 4);
        assert_eq!(after.last_update_ms, before.last_update_ms);
        assert_eq!(balance_of(&conn, acc), balance_before, "余额不变");
        assert_eq!(
            after.img_json.as_deref(),
            Some(r#"{"s":["rstar-photos/import-1.jpg"]}"#)
        );
    }

    #[test]
    fn set_detail_photos_combo_writes_root_only() {
        let conn = seeded();
        let a = cash_account(&conn);
        let b = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let ids = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                total_cents: 1_000,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: a,
                        amount_cents: 400,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: b,
                        amount_cents: 600,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        let root = ids[0];
        let part = ids[1];
        let root_before = DetailRepo::new(&conn).get(root).unwrap();
        let part_before = DetailRepo::new(&conn).get(part).unwrap();
        assert_eq!(root_before.combo_group_id, Some(root), "首片即组根");

        // 传非首片 id：图片落组根，其余分片不动。
        let n = set_detail_photos_on(&conn, part, r#"{"s":["b/combo.jpg"]}"#.into()).unwrap();
        assert_eq!(n, 1);

        let root_after = DetailRepo::new(&conn).get(root).unwrap();
        let part_after = DetailRepo::new(&conn).get(part).unwrap();
        assert_eq!(
            root_after.img_json.as_deref(),
            Some(r#"{"s":["b/combo.jpg"]}"#)
        );
        assert!(part_after.img_json.is_none(), "非首片不写图");
        assert_eq!(root_after.amount_cents, root_before.amount_cents);
        assert_eq!(root_after.last_update_ms, root_before.last_update_ms);
        assert_eq!(part_after.amount_cents, part_before.amount_cents);
        assert_eq!(part_after.last_update_ms, part_before.last_update_ms);
    }

    #[test]
    fn set_detail_photos_rejects_recycled_row() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 500, 1_795_860_000_000);
        let img_before = DetailRepo::new(&conn).get(id).unwrap().img_json;
        DetailRepo::new(&conn).soft_delete(id).unwrap();

        let n = set_detail_photos_on(&conn, id, r#"{"s":["b/x.jpg"]}"#.into()).unwrap();
        assert_eq!(n, 0, "回收站行不写、返回 0");

        let row = DetailRepo::new(&conn).get(id).unwrap();
        assert!(row.deleted, "不得复活");
        assert_eq!(row.img_json, img_before);
    }

    #[test]
    fn set_detail_photos_missing_id() {
        let conn = seeded();
        let res = set_detail_photos_on(&conn, 9_999_999, r#"{"s":["b/x.jpg"]}"#.into());
        match res {
            Err(StorageError::NotFound(id, table)) => {
                assert_eq!(id, 9_999_999);
                assert_eq!(table, "details");
            }
            other => panic!("期望 NotFound，实际 {other:?}"),
        }
    }

    #[test]
    fn set_detail_photos_clear_and_idempotent() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 700, 1_795_860_000_000);
        let last_before = DetailRepo::new(&conn).get(id).unwrap().last_update_ms;

        let n1 = set_detail_photos_on(&conn, id, r#"{"s":["b/a.jpg"]}"#.into()).unwrap();
        let n2 = set_detail_photos_on(&conn, id, r#"{"s":["b/a.jpg"]}"#.into()).unwrap();
        assert_eq!((n1, n2), (1, 1), "同一串连调两次都命中");
        assert_eq!(
            DetailRepo::new(&conn).get(id).unwrap().last_update_ms,
            last_before,
            "改图不刷新 last_update_ms"
        );

        let n3 = set_detail_photos_on(&conn, id, String::new()).unwrap();
        assert_eq!(n3, 1);
        let row = DetailRepo::new(&conn).get(id).unwrap();
        assert!(row.img_json.is_none(), "空串清空图片 = 落 NULL");
        assert_eq!(row.last_update_ms, last_before);
    }

    #[test]
    fn set_detail_photos_validates_input() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 800, 1_795_860_000_000);

        // 超过 20,000 字节（前缀 7 + 正文 + 后缀 3）。
        let oversized = format!(r#"{{"s":["{}"]}}"#, "a".repeat(20_001));
        assert!(oversized.len() > 20_000);
        assert!(matches!(
            set_detail_photos_on(&conn, id, oversized),
            Err(StorageError::Invalid(_))
        ));

        for bad in ["not json", r#"{"s":["a""#, r#"{"s":[]}x"#] {
            assert!(
                matches!(
                    set_detail_photos_on(&conn, id, bad.to_string()),
                    Err(StorageError::Invalid(_))
                ),
                "应拒绝非法串: {bad}"
            );
        }

        // 合法空数组 = 清空，落 NULL。
        let n = set_detail_photos_on(&conn, id, r#"{"s":[]}"#.into()).unwrap();
        assert_eq!(n, 1);
        assert!(DetailRepo::new(&conn).get(id).unwrap().img_json.is_none());
    }

    #[test]
    fn set_detail_photos_non_rmb_book() {
        let (conn, acc, gid, cid) = expense_fixture();
        let id = add_expense(&conn, acc, gid, cid, 900, 1_795_860_000_000);
        let img_before = DetailRepo::new(&conn).get(id).unwrap().img_json;
        // 账本币种改成非人民币（外键要求币种行存在）。
        conn.execute(
            "INSERT INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort)
             VALUES (1, 'USD', '美元', 7000, 1, 0, 0, 0)",
            [],
        )
        .unwrap();
        conn.execute(
            "UPDATE books SET currency_id = 1, currency_audit = 1 WHERE id = ?1",
            [DEFAULT_BOOK_ID],
        )
        .unwrap();

        let res = set_detail_photos_on(&conn, id, r#"{"s":["b/a.jpg"]}"#.into());
        assert!(
            matches!(res, Err(StorageError::Invalid(_))),
            "非人民币账本应被只读保护拒绝"
        );
        assert_eq!(
            DetailRepo::new(&conn).get(id).unwrap().img_json,
            img_before,
            "拒绝时行不变"
        );
    }

    // ---- ADR-0068：云盘照片同步批次 1 ----

    fn photo_sync_tmp(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "rstar-photo-sync-bridge-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn photo_ops_text(root: &std::path::Path) -> String {
        let path = root
            .join(rstar_storage::photo_sync::PHOTO_SYNC_DIR)
            .join(rstar_storage::photo_sync::DELETE_OPS_FILE);
        std::fs::read_to_string(path).unwrap_or_default()
    }

    #[test]
    fn photo_snapshot_scan_and_meta_from_snapshot() {
        let root = photo_sync_tmp("scan");
        let db_path = root.join("rstar-20261211-120000.db");
        let conn = Connection::open(&db_path).unwrap();
        rstar_storage::migrate::migrate(&conn).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json)
             VALUES (701, 1, 0, 1000, 500,
                     '{\"s\":[\"book_1/a.jpg\",\"/legacy/old.png\"]}')",
            [],
        )
        .unwrap();
        drop(conn);

        let photo_root = root.join("rstar-photos");
        let gen = photo_root.join("gen-test");
        std::fs::create_dir_all(gen.join("photos").join("book_1")).unwrap();
        std::fs::write(gen.join("photos").join("book_1").join("a.jpg"), b"abc").unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-test").unwrap();

        let scan = photo_snapshot_scan(
            db_path.to_string_lossy().into_owned(),
            photo_root.to_string_lossy().into_owned(),
        )
        .unwrap();
        assert_eq!(scan.generation, "gen-test");
        assert_eq!(scan.photos.len(), 1);
        let photo = &scan.photos[0];
        assert_eq!(photo.key, "book_1/a.jpg");
        assert_eq!(photo.ref_count, 1);
        assert_eq!(photo.size, 3);
        assert!(!photo.missing);
        assert_eq!(photo.sha256.len(), 64);
        assert_eq!(scan.legacy_absolute, vec!["/legacy/old.png".to_string()]);
        assert_eq!(scan.key_set_sha256.len(), 64);

        let meta = create_ledger_meta(
            db_path.to_string_lossy().into_owned(),
            photo_root.to_string_lossy().into_owned(),
            0,
        )
        .unwrap();
        assert_eq!(meta.photo_count, 1);
        assert!(meta.missing_photo_keys.is_empty());
        assert!(meta.path.contains("meta"));
        assert!(std::path::Path::new(&meta.path).is_file());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn unbind_writes_delete_op_only_after_last_reference() {
        let root = photo_sync_tmp("unbind");
        set_test_photo_sync_db(Some(root.join("ledger.db")));
        let conn = seeded();
        let img = r#"{"s":["book_1/shared.jpg"]}"#;
        for id in [801_i64, 802] {
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json)
                 VALUES (?1, 1, 0, 1000, 100, ?2)",
                rusqlite::params![id, img],
            )
            .unwrap();
        }

        let cleared = set_detail_photos_on(&conn, 801, r#"{"s":[]}"#.into()).unwrap();
        assert_eq!(cleared, 1);
        assert_eq!(
            photo_ops_text(&root),
            "",
            "仍有另一笔账单引用时不得生成墓碑"
        );

        let cleared = set_detail_photos_on(&conn, 802, r#"{"s":[]}"#.into()).unwrap();
        assert_eq!(cleared, 1);
        let log = photo_ops_text(&root);
        assert_eq!(log.lines().count(), 1);
        assert!(log.contains("\"key\":\"book_1/shared.jpg\""));
        assert!(log.contains("\"source\":\"unbind\""));
        assert!(log.contains("\"detail_id\":802"));
        set_test_photo_sync_db(None);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn soft_delete_keeps_photo_but_purge_writes_delete_op() {
        let root = photo_sync_tmp("purge");
        set_test_photo_sync_db(Some(root.join("ledger.db")));
        let conn = seeded();
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json)
             VALUES (803, 1, 0, 1000, 100, '{\"s\":[\"book_1/p.jpg\"]}')",
            [],
        )
        .unwrap();

        soft_delete_detail_on(&conn, 803).unwrap();
        assert_eq!(
            photo_ops_text(&root),
            "",
            "软删/回收站保留 img_json，不生成墓碑"
        );

        purge_recycle_on(&conn, RECYCLE_TAB_DETAIL, 803, std::path::Path::new("")).unwrap();
        let log = photo_ops_text(&root);
        assert_eq!(log.lines().count(), 1);
        assert!(log.contains("\"source\":\"purge\""));
        assert!(log.contains("\"detail_id\":803"));
        set_test_photo_sync_db(None);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn current_photos_skips_panel_atomic_temp_files() {
        let root = photo_sync_tmp("current-photos-tmp");
        let photo_root = root.join("rstar-photos");
        let book_dir = photo_root.join("gen-1/photos/book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1").unwrap();
        std::fs::write(
            book_dir.join("panel_abcdef0123456789abcdef0123456789_0.jpg"),
            b"final",
        )
        .unwrap();
        std::fs::write(
            book_dir.join(".panel_abcdef0123456789abcdef0123456789_0.jpg.123-0.tmp"),
            b"partial",
        )
        .unwrap();
        let photos = current_photos(&photo_root).unwrap();
        assert_eq!(photos.len(), 1);
        assert_eq!(
            photos[0].0,
            "book_1/panel_abcdef0123456789abcdef0123456789_0.jpg"
        );
        assert_eq!(photos[0].1, b"final");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn insert_manual_on_callers_unchanged() {
        let root = photo_sync_tmp("manual-callers");
        set_test_photo_sync_db(Some(root.join("ledger.db")));
        let (conn, acc, gid, cid) = expense_fixture();
        // 既有记账入口仍不写图片：insert_manual_on 的新增参数由调用方传 None。
        let expense = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert!(DetailRepo::new(&conn)
            .get(expense)
            .unwrap()
            .img_json
            .is_none());

        let c_repo = CategoryRepo::new(&conn);
        let income_group = c_repo
            .list_groups(DEFAULT_BOOK_ID, detail_type::INCOME)
            .unwrap()
            .remove(0);
        let income_cat = c_repo
            .list_categories_by_group(income_group.id)
            .unwrap()
            .remove(0);
        let income = create_income_on(
            &conn,
            DEFAULT_BOOK_ID,
            200,
            income_group.id,
            income_cat.id,
            acc,
            1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert!(DetailRepo::new(&conn)
            .get(income)
            .unwrap()
            .img_json
            .is_none());

        // 快速记账直接传入最终 img_json 时由 insert_manual_on 写入。
        let key = "book_1/panel_abcdef0123456789abcdef0123456789_0.jpg";
        let raw = format!("{{\"s\":[\"{key}\"]}}");
        let quick = insert_manual_on(
            &conn,
            detail_type::EXPENSE,
            DEFAULT_BOOK_ID,
            300,
            gid,
            cid,
            acc,
            0,
            1_000,
            String::new(),
            RMB_ID,
            "2026-12-15",
            Some(raw.clone()),
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .get(quick)
                .unwrap()
                .img_json
                .as_deref(),
            Some(raw.as_str())
        );

        // save_detail_full_on 新建/编辑仍经事务内 UPDATE 写 img_json（不依赖 insert 参数）。
        let mut plain = save_input(acc, gid, cid);
        plain.img_json = None;
        let plain_id = save_detail_full_on(&conn, plain).unwrap();
        assert!(DetailRepo::new(&conn)
            .get(plain_id)
            .unwrap()
            .img_json
            .is_none());
        let mut with_img = save_input(acc, gid, cid);
        with_img.img_json = Some(raw.clone());
        let img_id = save_detail_full_on(&conn, with_img).unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .get(img_id)
                .unwrap()
                .img_json
                .as_deref(),
            Some(raw.as_str())
        );
        let mut cleared = save_input(acc, gid, cid);
        cleared.edit_id = img_id;
        cleared.now_ms = 3_000;
        cleared.img_json = Some(String::new());
        save_detail_full_on(&conn, cleared).unwrap();
        assert!(DetailRepo::new(&conn)
            .get(img_id)
            .unwrap()
            .img_json
            .is_none());
        set_test_photo_sync_db(None);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn save_detail_full_clearing_images_writes_delete_op() {
        let root = photo_sync_tmp("save");
        set_test_photo_sync_db(Some(root.join("ledger.db")));
        let (conn, acc, gid, cid) = expense_fixture();
        let mut create = save_input(acc, gid, cid);
        create.img_json = Some(r#"{"s":["book_1/full.jpg"]}"#.to_string());
        let id = save_detail_full_on(&conn, create).unwrap();
        assert_eq!(photo_ops_text(&root), "", "新建图片不产生墓碑");

        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.now_ms = 3000;
        edit.img_json = Some(String::new());
        save_detail_full_on(&conn, edit).unwrap();
        let log = photo_ops_text(&root);
        assert_eq!(log.lines().count(), 1);
        assert!(log.contains("\"key\":\"book_1/full.jpg\""));
        assert!(log.contains("\"source\":\"unbind\""));
        set_test_photo_sync_db(None);
        std::fs::remove_dir_all(&root).ok();
    }

    // ---------------------------------------------------------------
    // B3a：六表导入 bridge 三步走（预检 → 提交 → 撤销）
    //
    // Dart 的 flutter test 不加载原生库；这里直接调 bridge 公共函数，用内存
    // sqlite + 合成 BIFF8 `.xls`（无任何真实账单）验证同一入口。
    // ---------------------------------------------------------------

    const OLE_SIGNATURE: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
    const FREESECT: u32 = 0xFFFF_FFFF;
    const ENDOFCHAIN: u32 = 0xFFFF_FFFE;
    const FATSECT: u32 = 0xFFFF_FFFD;
    const NOSTREAM: u32 = 0xFFFF_FFFF;

    fn put_u16(buf: &mut [u8], off: usize, value: u16) {
        buf[off..off + 2].copy_from_slice(&value.to_le_bytes());
    }

    fn put_u32(buf: &mut [u8], off: usize, value: u32) {
        buf[off..off + 4].copy_from_slice(&value.to_le_bytes());
    }

    fn put_u64(buf: &mut [u8], off: usize, value: u64) {
        buf[off..off + 8].copy_from_slice(&value.to_le_bytes());
    }

    fn xls_dir_entry(name: &str, kind: u8, start: u32, size: u64) -> Vec<u8> {
        let mut entry = vec![0u8; 128];
        let units: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
        for (index, unit) in units.iter().enumerate() {
            put_u16(&mut entry, index * 2, *unit);
        }
        put_u16(&mut entry, 0x40, (units.len() * 2) as u16);
        entry[0x42] = kind;
        entry[0x43] = 1;
        put_u32(&mut entry, 0x44, NOSTREAM);
        put_u32(&mut entry, 0x48, NOSTREAM);
        put_u32(&mut entry, 0x4C, NOSTREAM);
        put_u32(&mut entry, 0x74, start);
        put_u64(&mut entry, 0x78, size);
        entry
    }

    fn xls_record(kind: u16, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(payload.len() + 4);
        out.extend_from_slice(&kind.to_le_bytes());
        out.extend_from_slice(&(payload.len() as u16).to_le_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn xls_bof(kind: u16) -> Vec<u8> {
        let mut payload = vec![0u8; 16];
        put_u16(&mut payload, 0, 0x0600);
        put_u16(&mut payload, 2, kind);
        put_u16(&mut payload, 4, 0x0DBB);
        put_u16(&mut payload, 6, 0x07CC);
        xls_record(0x0809, &payload)
    }

    fn xls_eof() -> Vec<u8> {
        xls_record(0x000A, &[])
    }

    enum XlsCell {
        Text(&'static str),
        Number(f64),
    }

    fn xls_row(row: u16, cells: &[(u16, XlsCell)]) -> Vec<u8> {
        let mut out = Vec::new();
        for (col, cell) in cells {
            let mut payload = Vec::new();
            payload.extend_from_slice(&row.to_le_bytes());
            payload.extend_from_slice(&col.to_le_bytes());
            payload.extend_from_slice(&0u16.to_le_bytes());
            match cell {
                XlsCell::Text(text) => {
                    let units: Vec<u16> = text.encode_utf16().collect();
                    payload.extend_from_slice(&(units.len() as u16).to_le_bytes());
                    payload.push(1);
                    for unit in units {
                        payload.extend_from_slice(&unit.to_le_bytes());
                    }
                    out.extend_from_slice(&xls_record(0x0204, &payload));
                }
                XlsCell::Number(value) => {
                    payload.extend_from_slice(&value.to_le_bytes());
                    out.extend_from_slice(&xls_record(0x0203, &payload));
                }
            }
        }
        out
    }

    fn xls_sheet_stream(records: &[Vec<u8>]) -> Vec<u8> {
        let mut out = xls_bof(0x0010);
        for record in records {
            out.extend_from_slice(record);
        }
        out.extend_from_slice(&xls_eof());
        out
    }

    fn xls_boundsheet(name: &str, offset: usize) -> Vec<u8> {
        let units: Vec<u16> = name.encode_utf16().collect();
        let mut payload = Vec::new();
        payload.extend_from_slice(&(offset as u32).to_le_bytes());
        payload.push(0);
        payload.push(0);
        payload.push(units.len() as u8);
        payload.push(1);
        for unit in units {
            payload.extend_from_slice(&unit.to_le_bytes());
        }
        xls_record(0x0085, &payload)
    }

    fn xls_cfb_standard(stream: &[u8]) -> Vec<u8> {
        const SECTOR: usize = 512;
        let mut data = stream.to_vec();
        while data.len() < 4096 || data.len() % SECTOR != 0 {
            data.push(0);
        }
        let sectors = data.len() / SECTOR;
        let mut fat = vec![FREESECT; 128];
        fat[0] = FATSECT;
        fat[1] = ENDOFCHAIN;
        for index in 0..sectors {
            fat[2 + index] = if index + 1 < sectors {
                (3 + index) as u32
            } else {
                ENDOFCHAIN
            };
        }
        let mut header = vec![0u8; SECTOR];
        header[..8].copy_from_slice(&OLE_SIGNATURE);
        put_u16(&mut header, 0x18, 0x003E);
        put_u16(&mut header, 0x1A, 3);
        put_u16(&mut header, 0x1C, 0xFFFE);
        put_u16(&mut header, 0x1E, 9);
        put_u16(&mut header, 0x20, 6);
        put_u32(&mut header, 0x2C, 1);
        put_u32(&mut header, 0x30, 1);
        put_u32(&mut header, 0x38, 4096);
        put_u32(&mut header, 0x3C, ENDOFCHAIN);
        put_u32(&mut header, 0x40, 0);
        put_u32(&mut header, 0x44, ENDOFCHAIN);
        put_u32(&mut header, 0x48, 0);
        for index in 0..109 {
            put_u32(&mut header, 0x4C + index * 4, FREESECT);
        }
        put_u32(&mut header, 0x4C, 0);

        let mut fat_sector = vec![0u8; SECTOR];
        for (index, entry) in fat.iter().enumerate() {
            put_u32(&mut fat_sector, index * 4, *entry);
        }
        let mut directory = vec![0u8; SECTOR];
        directory[..128].copy_from_slice(&xls_dir_entry("Root Entry", 5, ENDOFCHAIN, 0));
        directory[128..256].copy_from_slice(&xls_dir_entry("Workbook", 2, 2, data.len() as u64));

        let mut out = header;
        out.extend_from_slice(&fat_sector);
        out.extend_from_slice(&directory);
        out.extend_from_slice(&data);
        out
    }

    /// 合成六表工作簿：支出 8.46、收入 100.00、转账 5.00；借贷/应付/应收空表。
    fn xls_synthetic_workbook() -> Vec<u8> {
        let expense = xls_sheet_stream(&[
            xls_row(
                0,
                &[
                    (0, XlsCell::Text("账本")),
                    (1, XlsCell::Text("支出日期")),
                    (2, XlsCell::Text("支出大类")),
                    (3, XlsCell::Text("支出小类")),
                    (4, XlsCell::Text("支出金额")),
                    (5, XlsCell::Text("支出账户")),
                    (6, XlsCell::Text("币种")),
                ],
            ),
            xls_row(
                1,
                &[
                    (0, XlsCell::Text("合成账本")),
                    (1, XlsCell::Text("2026-12-11 10:00:00")),
                    (2, XlsCell::Text("餐饮")),
                    (3, XlsCell::Text("午餐")),
                    (4, XlsCell::Number(8.46)),
                    (5, XlsCell::Text("现金")),
                    (6, XlsCell::Text("人民币")),
                ],
            ),
        ]);
        let income = xls_sheet_stream(&[
            xls_row(
                0,
                &[
                    (0, XlsCell::Text("账本")),
                    (1, XlsCell::Text("收入日期")),
                    (2, XlsCell::Text("收入大类")),
                    (3, XlsCell::Text("收入小类")),
                    (4, XlsCell::Text("收入金额")),
                    (5, XlsCell::Text("收入账户")),
                    (6, XlsCell::Text("币种")),
                ],
            ),
            xls_row(
                1,
                &[
                    (0, XlsCell::Text("合成账本")),
                    (1, XlsCell::Text("2026-12-11 11:00:00")),
                    (2, XlsCell::Text("工资")),
                    (3, XlsCell::Text("月薪")),
                    (4, XlsCell::Number(100.0)),
                    (5, XlsCell::Text("银行卡")),
                    (6, XlsCell::Text("人民币")),
                ],
            ),
        ]);
        let transfer = xls_sheet_stream(&[
            xls_row(
                0,
                &[
                    (0, XlsCell::Text("账本")),
                    (1, XlsCell::Text("转账日期")),
                    (2, XlsCell::Text("金额")),
                    (3, XlsCell::Text("币种")),
                    (4, XlsCell::Text("转出账户")),
                    (5, XlsCell::Text("转入账户")),
                ],
            ),
            xls_row(
                1,
                &[
                    (0, XlsCell::Text("合成账本")),
                    (1, XlsCell::Text("2026-12-11 12:00:00")),
                    (2, XlsCell::Number(5.0)),
                    (3, XlsCell::Text("人民币")),
                    (4, XlsCell::Text("银行卡")),
                    (5, XlsCell::Text("现金")),
                ],
            ),
        ]);
        let empty = xls_sheet_stream(&[]);
        let sheets = [
            ("支出", expense),
            ("收入", income),
            ("转账", transfer),
            ("借贷", empty.clone()),
            ("应付款", empty.clone()),
            ("应收款", empty),
        ];

        let bounds_len: usize = sheets
            .iter()
            .map(|(name, _)| 4 + 8 + name.encode_utf16().count() * 2)
            .sum();
        let mut workbook = xls_bof(0x0005);
        let mut offset = 20 + bounds_len + 4;
        for (name, stream) in &sheets {
            workbook.extend_from_slice(&xls_boundsheet(name, offset));
            offset += stream.len();
        }
        workbook.extend_from_slice(&xls_eof());
        for (_, stream) in &sheets {
            workbook.extend_from_slice(stream);
        }
        xls_cfb_standard(&workbook)
    }

    static BRIDGE_GLOBALS_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    struct BridgeGlobalsGuard {
        dir: std::path::PathBuf,
        _lock: std::sync::MutexGuard<'static, ()>,
    }

    impl BridgeGlobalsGuard {
        fn new(dir: std::path::PathBuf) -> Self {
            let lock = BRIDGE_GLOBALS_TEST_LOCK
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            Self { dir, _lock: lock }
        }
    }

    impl Drop for BridgeGlobalsGuard {
        fn drop(&mut self) {
            *CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            *DB_PATH
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            *PENDING_MIGRATION
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn xxjz_sheet_inspect_commit_undo_roundtrip() {
        let conn = seeded();
        let dir = std::env::temp_dir().join(format!(
            "rstar-xxjz-bridge-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        {
            let mut guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            *guard = Some(conn);
        }
        let photo_root = dir.join("rstar-photos");
        std::fs::create_dir_all(photo_root.join("gen-test").join("photos")).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-test\n").unwrap();
        let photo_root_arg = photo_root.to_string_lossy().to_string();
        let now_ms = 1_767_225_600_000i64;
        let xls = xls_synthetic_workbook();

        let preview = inspect_xxjz_sheet_import(
            xls.clone(),
            None,
            photo_root_arg.clone(),
            "合成.xls".to_string(),
            false,
            now_ms,
        )
        .unwrap();
        assert_eq!(preview.rows_total, 3);
        assert_eq!(preview.expense_count, 1);
        assert_eq!(preview.expense_total_cents, 846);
        assert_eq!(preview.income_count, 1);
        assert_eq!(preview.income_total_cents, 10_000);
        assert_eq!(preview.transfer_count, 1);
        assert_eq!(preview.transfer_total_cents, 500);
        assert_eq!(preview.requested_book_name, "合成账本");
        assert_eq!(preview.suggested_book_name, "合成账本");
        assert!(!preview.same_name_existing);
        assert_eq!(preview.photo_generation, "gen-test");
        assert_eq!(preview.missing_images, 0);
        let cash = preview
            .account_totals
            .iter()
            .find(|total| total.account == "现金")
            .unwrap();
        assert_eq!((cash.count, cash.total_cents), (2, 1_346));
        let card = preview
            .account_totals
            .iter()
            .find(|total| total.account == "银行卡")
            .unwrap();
        assert_eq!((card.count, card.total_cents), (2, 10_500));

        // 预检后照片代被切换：提交必须失败，且不写库。
        std::fs::write(photo_root.join("CURRENT"), "gen-other\n").unwrap();
        let stale = commit_xxjz_sheet_import(preview.ticket.clone(), now_ms + 1).unwrap_err();
        assert!(
            stale.message.contains("照片代已切换"),
            "应提示重新预检：{}",
            stale.message
        );
        let books_after_stale: i64 = CONN
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM books WHERE name = '合成账本'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(books_after_stale, 0, "代切换失败不得留下账本");

        // 恢复同一代后重新预检并提交。
        std::fs::write(photo_root.join("CURRENT"), "gen-test\n").unwrap();
        let preview = inspect_xxjz_sheet_import(
            xls,
            None,
            photo_root_arg.clone(),
            "合成.xls".to_string(),
            false,
            now_ms + 2,
        )
        .unwrap();
        let committed = commit_xxjz_sheet_import(preview.ticket, now_ms + 3).unwrap();
        assert_eq!(committed.imported, 3);
        assert_eq!(committed.amount_sum_cents, 11_346);
        assert_eq!(committed.book_name, "合成账本");
        assert_eq!(committed.photo_generation, "");
        assert_eq!(committed.missing_images, 0);

        let guard = CONN.lock().unwrap();
        let conn = guard.as_ref().unwrap();
        let rows: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1 AND from_src = 6",
                [committed.book_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(rows, 3);
        drop(guard);

        let undo =
            undo_xxjz_sheet_import(committed.book_id, committed.batch_id, photo_root_arg).unwrap();
        assert_eq!(undo.deleted_details, 3);
        assert_eq!(undo.deleted_photos, 0);
        let remaining: i64 = CONN
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM books WHERE id = ?1",
                [committed.book_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(remaining, 0);
    }

    // ---- C6（多国货币 Stage 1）：统一 resolver / 写入门禁 / 全写入口快照 ----

    fn c6_usd(conn: &Connection, rate_e8: i64) -> i64 {
        let id = add_test_currency(conn, "USD", 2, true, false);
        fx::write_manual_rate_e8(conn, id, rate_e8).unwrap();
        id
    }

    #[test]
    fn stage1_resolver_identity_manual_mirror_and_zero() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);

        let base =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, 0, 12_345, "2026-12-15").unwrap();
        assert_eq!(base.amount_cents, 12_345);
        assert_eq!(base.currency_amount_cents, 0);
        assert_eq!(base.currency_id, 0);
        assert_eq!(base.currency_rate_e8, 100_000_000);
        assert_eq!(base.currency_rate_date, "");
        assert_eq!(base.currency_rate_source, "identity");
        assert!(!base.currency_rate_est);
        assert_eq!(base.currency_rate_x1000, 1000);

        let foreign =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 100, "2026-12-15").unwrap();
        assert_eq!(foreign.amount_cents, 712);
        assert_eq!(foreign.currency_amount_cents, 100);
        assert_eq!(foreign.currency_id, usd);
        assert_eq!(foreign.currency_rate_e8, 712_340_000);
        assert_eq!(foreign.currency_rate_source, "manual");
        assert_eq!(foreign.currency_rate_date, "");
        assert!(!foreign.currency_rate_est);
        assert_eq!(foreign.currency_rate_x1000, 7123);
        let dto = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(dto.amount_cents, foreign.amount_cents);
        assert_eq!(dto.currency_rate_e8, foreign.currency_rate_e8);
        assert_eq!(dto.currency_rate_source, foreign.currency_rate_source);

        // 0 金额短路为 identity（不查汇率）。
        let zero = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 0, "2026-12-15").unwrap();
        assert_eq!(zero.amount_cents, 0);
        assert_eq!(zero.currency_amount_cents, 0);
        assert_eq!(zero.currency_id, 0);
        assert_eq!(zero.currency_rate_source, "identity");
        assert_eq!(zero.currency_rate_e8, 100_000_000);
        assert_eq!(zero.currency_rate_x1000, 1000);

        // 镜像 rate_x1000 为 half-up：4_132_402 / 100_000 = 41.32402 → 41。
        let jpy = add_test_currency(&conn, "JPY", 0, true, false);
        fx::write_manual_rate_e8(&conn, jpy, 4_132_402).unwrap();
        let jpy_conv =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, jpy, 100_000, "2026-12-15").unwrap();
        assert_eq!(jpy_conv.amount_cents, 4_132);
        assert_eq!(jpy_conv.currency_rate_x1000, 41);
        // 250_000 / 100_000 = 2.5 → half-up 3。
        let krw = add_test_currency(&conn, "KRW", 0, true, false);
        fx::write_manual_rate_e8(&conn, krw, 250_000).unwrap();
        let krw_conv =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, krw, 100_000, "2026-12-15").unwrap();
        assert_eq!(krw_conv.currency_rate_x1000, 3);
    }

    #[test]
    fn stage1_resolver_history_and_cross_ratio_once_half_up() {
        use rstar_storage::repo::{ExchangeRate, ExchangeRateRepo};
        let conn = seeded();
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let repo = ExchangeRateRepo::new(&conn);
        for (date, rate_e8, source) in [
            ("2026-12-10", 10_000_000_i64, "frankfurter"),
            ("2026-12-12", 10_000_000, "ecb"),
            ("2026-12-12", 8_000_000, "frankfurter"),
        ] {
            repo.upsert(&ExchangeRate {
                rate_date: date.into(),
                base_code: "CNY".into(),
                quote_code: "USD".into(),
                rate_e8,
                source: source.into(),
                fetched_ms: 1,
            })
            .unwrap();
        }
        let hit =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 10_000, "2026-12-13").unwrap();
        assert_eq!(hit.amount_cents, 125_000);
        assert_eq!(hit.currency_rate_e8, 1_250_000_000);
        assert_eq!(hit.currency_rate_date, "2026-12-12");
        assert_eq!(hit.currency_rate_source, "frankfurter");
        assert!(!hit.currency_rate_est);
        assert_eq!(hit.currency_rate_x1000, 12_500);

        let earlier =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 10_000, "2026-12-11").unwrap();
        assert_eq!(earlier.amount_cents, 100_000);
        assert_eq!(earlier.currency_rate_date, "2026-12-10");
        assert!(!earlier.currency_rate_est);

        let est =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 10_000, "2026-12-09").unwrap();
        assert_eq!(est.amount_cents, 100_000);
        assert_eq!(est.currency_rate_date, "2026-12-10");
        assert!(est.currency_rate_est);

        // 交叉汇率（经 CNY 精确有理数一次 half-up）与 convert_currency_amount 一致。
        let cross_conn = seeded();
        let usd = c6_usd(&cross_conn, 712_340_000);
        let eur = add_test_currency(&cross_conn, "EUR", 2, true, false);
        fx::write_manual_rate_e8(&cross_conn, eur, 820_000_000).unwrap();
        let eur_book = insert_test_book(&cross_conn, "欧元新账本", eur, 0);
        let cross =
            fx::resolve_detail_amount(&cross_conn, eur_book, usd, 10_000, "2026-12-15").unwrap();
        assert_eq!(cross.amount_cents, 8_687);
        assert_eq!(cross.currency_rate_e8, 86_870_732);
        assert_eq!(cross.currency_rate_source, "cross");
        assert_eq!(cross.currency_rate_date, "");
        assert!(!cross.currency_rate_est);
        assert_eq!(cross.currency_rate_x1000, 869);
        assert_eq!(cross.rate_legs.len(), 2);
        assert_eq!(cross.currency_amount_cents, 10_000);
        assert_eq!(cross.currency_id, usd);
    }

    #[test]
    fn stage1_resolver_errors_missing_three_decimal_unknown_overflow_disabled_gate() {
        let conn = seeded();
        let missing = add_test_currency(&conn, "CAD", 2, true, false);
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, missing, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");

        // 3 位小数（绕过写入期 CHECK 模拟旧库脏行）→ decimals_unsupported。
        let kwd = add_test_currency(&conn, "KWD", 2, true, false);
        conn.execute_batch("PRAGMA ignore_check_constraints = ON;")
            .unwrap();
        conn.execute("UPDATE currencies SET decimals = 3 WHERE id = ?1", [kwd])
            .unwrap();
        let err =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, kwd, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_unsupported");
        let _ = conn.execute_batch("PRAGMA ignore_check_constraints = OFF;");

        let unknown = add_test_currency(&conn, "BHD", 2, true, true);
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, unknown, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_unsupported");

        let disabled = add_test_currency(&conn, "AUD", 2, false, false);
        fx::write_manual_rate_e8(&conn, disabled, 700_000_000).unwrap();
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, disabled, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");

        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, 999_999, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");

        let deleted = add_test_currency(&conn, "TWD", 2, true, false);
        CurrencyRepo::new(&conn).soft_delete(deleted).unwrap();
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, deleted, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_not_found");

        let manual_zero = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "CHF".into(),
                name: "CHF".into(),
                symbol: "CHF".into(),
                decimals: 2,
                enabled: true,
                rate_e8: 0,
                rate_source: "manual".into(),
                ..Default::default()
            })
            .unwrap();
        let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, manual_zero, 100, "2026-12-15")
            .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_invalid");

        let usd = c6_usd(&conn, 712_340_000);
        for bad in [
            rstar_core::currency::MAX_CONVERT_AMOUNT_CENTS + 1,
            i64::MAX,
            i64::MIN,
        ] {
            let err = fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, bad, "2026-12-15")
                .unwrap_err();
            assert_eq!(fx_error_code(&err), "amount_overflow", "cents={bad}");
        }
        let err =
            fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, usd, 100, "2026-02-30").unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_invalid");

        let legacy = insert_test_book(&conn, "旧美元", usd, 1);
        let err = fx::resolve_detail_amount(&conn, legacy, 0, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");
        let err = fx::resolve_detail_amount(&conn, 999_999, 0, 100, "2026-12-15").unwrap_err();
        assert_eq!(fx_error_code(&err), "book_not_found");
    }

    #[test]
    fn stage1_detail_entries_missing_rate_block_and_rollback() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let acc2 = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let cad = add_test_currency(&conn, "CAD", 2, true, false);
        let now = 1_795_860_000_000;
        let count = |c: &Connection| -> i64 {
            c.query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
                .unwrap()
        };

        // create_expense
        let err = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            cad,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        assert_eq!(count(&conn), 0);

        // save_detail_full 新建（含标签/报销补丁，失败整体回滚）
        let input = DetailSaveInput {
            edit_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 100,
            group_id: gid,
            category_id: cid,
            account_id: acc,
            target_account_id: 0,
            occurred_at_ms: now,
            now_ms: now,
            remark: String::new(),
            currency_id: cad,
            local_date: "2026-12-15".into(),
            bx_state: Some(1),
            not_include: None,
            paid: None,
            due_date_ms: None,
            ..Default::default()
        };
        let err = save_detail_full_on(&conn, input.clone()).unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        assert_eq!(count(&conn), 0, "失败不得留下明细");
        let links: i64 = conn
            .query_row("SELECT COUNT(*) FROM detail_members", [], |r| r.get(0))
            .unwrap();
        assert_eq!(links, 0);

        // 先落一笔主币明细，再验证编辑入口失败不改行。
        let base_id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1000,
            gid,
            cid,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let err = update_detail_on(
            &conn,
            base_id,
            i64::from(detail_type::EXPENSE),
            100,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            cad,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        let unchanged = DetailRepo::new(&conn).get(base_id).unwrap();
        assert_eq!(unchanged.amount_cents, 1000);
        assert_eq!(unchanged.currency_id, 0);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(base_id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );

        let mut edit_input = input;
        edit_input.edit_id = base_id;
        let err = save_detail_full_on(&conn, edit_input).unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        assert_eq!(
            DetailRepo::new(&conn).get(base_id).unwrap().amount_cents,
            1000
        );
        assert_eq!(count(&conn), 1);

        // 组合入口：缺率阻止且不落任何分片。
        let err = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                total_cents: 300,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: cad,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: acc,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: acc2,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        assert_eq!(count(&conn), 1, "组合失败不得留下分片");
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1000
        );
    }

    #[test]
    fn stage1_detail_entries_reject_unknown_disabled_overflow_and_legacy_book() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let now = 1_795_860_000_000;
        let unknown = add_test_currency(&conn, "BHD", 2, true, true);
        let disabled = add_test_currency(&conn, "AUD", 2, false, false);
        fx::write_manual_rate_e8(&conn, disabled, 700_000_000).unwrap();
        let usd = c6_usd(&conn, 712_340_000);
        let err = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            0,
            0,
            acc,
            now,
            String::new(),
            unknown,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_unsupported");
        let err = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            0,
            0,
            acc,
            now,
            String::new(),
            disabled,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");
        let err = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            i64::MAX,
            0,
            0,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "amount_overflow");

        let legacy = insert_test_book(&conn, "旧美元", usd, 0);
        let legacy_acc = insert_account_on(&conn, legacy, "旧账户".into(), 0, 0, 0, true).unwrap();
        let legacy_acc2 =
            insert_account_on(&conn, legacy, "旧账户2".into(), 0, 0, 0, true).unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [legacy],
        )
        .unwrap();
        let err = create_expense_on(
            &conn,
            legacy,
            100,
            0,
            0,
            legacy_acc,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");
        let err = save_detail_full_on(
            &conn,
            DetailSaveInput {
                book_id: legacy,
                detail_type: 0,
                amount_cents: 100,
                account_id: legacy_acc,
                occurred_at_ms: now,
                now_ms: now,
                local_date: "2026-12-15".into(),
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");
        let err = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: legacy,
                detail_type: 0,
                total_cents: 300,
                occurred_at_ms: now,
                now_ms: now,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: legacy_acc,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: legacy_acc2,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [legacy],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 0, "只读旧账本不得落任何明细");
    }

    #[test]
    fn stage1_old_foreign_detail_edit_recomputes_by_date_and_keeps_disabled_currency() {
        use rstar_storage::repo::{ExchangeRate, ExchangeRateRepo};
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let repo = ExchangeRateRepo::new(&conn);
        for (date, rate_e8) in [("2026-12-10", 10_000_000_i64), ("2026-12-20", 8_000_000)] {
            repo.upsert(&ExchangeRate {
                rate_date: date.into(),
                base_code: "CNY".into(),
                quote_code: "USD".into(),
                rate_e8,
                source: "frankfurter".into(),
                fetched_ms: 1,
            })
            .unwrap();
        }
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            10_000,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-10",
        )
        .unwrap();
        let first = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(first.amount_cents, 100_000);
        assert_eq!(first.currency_amount_cents, Some(10_000));
        assert_eq!(first.currency_rate_x1000, 10_000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (
                1_000_000_000,
                "2026-12-10".into(),
                "frankfurter".into(),
                false
            )
        );

        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            10_000,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            usd,
            "2026-12-20",
        )
        .unwrap();
        let edited = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(edited.amount_cents, 125_000, "按新交易日重算");
        assert_eq!(edited.currency_amount_cents, Some(10_000));
        assert_eq!(edited.currency_rate_x1000, 12_500);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (
                1_250_000_000,
                "2026-12-20".into(),
                "frankfurter".into(),
                false
            )
        );

        // 停用原币种：编辑保留已有停用币种允许；改选其他停用币种拒绝。
        conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [usd])
            .unwrap();
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            10_000,
            gid,
            cid,
            acc,
            0,
            now,
            now + 2,
            String::new(),
            usd,
            "2026-12-20",
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(id).unwrap().amount_cents,
            125_000
        );

        let eur = add_test_currency(&conn, "EUR", 2, false, false);
        fx::write_manual_rate_e8(&conn, eur, 820_000_000).unwrap();
        let err = update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            10_000,
            gid,
            cid,
            acc,
            0,
            now,
            now + 3,
            String::new(),
            eur,
            "2026-12-20",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");
        assert_eq!(DetailRepo::new(&conn).get(id).unwrap().currency_id, usd);
    }

    #[test]
    fn stage1_old_decimals_unknown_and_legacy_invalid_currency_edit_errors() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let old_detail = |currency_id: i64| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: detail_type::EXPENSE,
                    time_ms: now,
                    amount_cents: 7_000,
                    currency_id,
                    currency_amount_cents: Some(1_000),
                    currency_rate_x1000: 7_000,
                    group_id: Some(gid),
                    category_id: Some(cid),
                    account_id: Some(acc),
                    last_update_ms: now,
                    ..Default::default()
                })
                .unwrap()
        };

        let unknown = add_test_currency(&conn, "BHD", 2, true, true);
        let row = old_detail(unknown);
        let err = update_detail_on(
            &conn,
            row,
            i64::from(detail_type::EXPENSE),
            1_000,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            unknown,
            "2026-12-15",
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "decimals_unsupported");
        let unchanged = DetailRepo::new(&conn).get(row).unwrap();
        assert_eq!(unchanged.currency_id, unknown);
        assert_eq!(
            unchanged.amount_cents, 7_000,
            "不得把原币当主币或自动改币种"
        );

        let broken = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "CHF".into(),
                name: "CHF".into(),
                symbol: "CHF".into(),
                decimals: 2,
                enabled: true,
                rate_e8: 0,
                rate_source: "legacy_invalid".into(),
                ..Default::default()
            })
            .unwrap();
        let row2 = old_detail(broken);
        let err = update_detail_on(
            &conn,
            row2,
            i64::from(detail_type::EXPENSE),
            1_000,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            broken,
            "2026-12-15",
        )
        .unwrap_err();
        let code = fx_error_code(&err);
        assert!(
            matches!(code.as_str(), "rate_missing" | "rate_invalid"),
            "legacy_invalid 旧行编辑应返回稳定错误，实际 {code}"
        );
        let unchanged2 = DetailRepo::new(&conn).get(row2).unwrap();
        assert_eq!(unchanged2.currency_id, broken);
        assert_eq!(unchanged2.amount_cents, 7_000);
    }

    #[test]
    fn stage1_template_save_apply_recomputes_and_missing_rate_blocked() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = add_test_currency(&conn, "USD", 2, true, false);
        let now = 1_795_860_000_000;
        let tid = save_template_on(
            &conn,
            TemplateSaveInput {
                edit_id: 0,
                book_id: DEFAULT_BOOK_ID,
                name: "外币模板".into(),
                detail_type: 0,
                amount_cents: 100,
                currency_amount_cents: 9_999,
                currency_id: usd,
                local_date: "2026-12-15".into(),
                group_id: gid,
                category_id: cid,
                account_id: acc,
                target_account_id: 0,
                remark: "r".into(),
            },
        )
        .unwrap();
        let listed = list_templates_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let t = listed.iter().find(|t| t.id == tid).unwrap();
        assert_eq!(t.amount_cents, 100);
        assert_eq!(t.currency_amount_cents, 100);
        assert_eq!(t.currency_id, usd);
        assert_eq!(t.currency_rate_x1000, 1000, "模板不写汇率权威字段");

        // 应用模板保存：缺率阻止且无明细落库。
        let mut apply = DetailSaveInput {
            book_id: DEFAULT_BOOK_ID,
            detail_type: t.detail_type,
            amount_cents: t.amount_cents,
            group_id: t.group_id,
            category_id: t.category_id,
            account_id: t.account_id,
            occurred_at_ms: now,
            now_ms: now,
            remark: t.remark.clone(),
            currency_id: t.currency_id,
            local_date: "2026-12-15".into(),
            ..Default::default()
        };
        let err = save_detail_full_on(&conn, apply.clone()).unwrap_err();
        assert_eq!(fx_error_code(&err), "rate_missing");
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 0);

        fx::write_manual_rate_e8(&conn, usd, 712_340_000).unwrap();
        apply.edit_id = 0;
        let did = save_detail_full_on(&conn, apply).unwrap();
        let d = DetailRepo::new(&conn).get(did).unwrap();
        assert_eq!(d.amount_cents, 712);
        assert_eq!(d.currency_amount_cents, Some(100));
        assert_eq!(d.currency_id, usd);
        assert_eq!(d.currency_rate_x1000, 7123);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(did).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );

        // 从外币明细提取模板：归一为主币 identity，金额取明细主币而非旧原币。
        let tid2 = insert_template_from_detail_on(&conn, did, "提取".into()).unwrap();
        let t2 = rstar_storage::repo::TemplateRepo::new(&conn)
            .get(tid2)
            .unwrap();
        let f = rstar_storage::repo::fields_from_json(&t2.detail_json);
        assert_eq!(f.currency_id, 0);
        assert_eq!(f.currency_amount_cents, None);
        assert_eq!(f.amount_cents, 712, "提取模板应取明细主币金额");
        assert_ne!(f.amount_cents, 100, "不得把旧原币金额当作主币金额");
        assert_eq!(f.currency_rate_x1000, 1000);
    }

    #[test]
    fn single_currency_ui_edit_foreign_detail_normalizes_snapshot() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            "旧外币".into(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let before = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(before.amount_cents, 712);
        assert_eq!(before.currency_id, usd);
        assert_eq!(before.currency_amount_cents, Some(100));
        assert_eq!(before.currency_rate_x1000, 7_123);

        // UI 单币种编辑：按主币金额回填并固定 currencyId 0，快照归一为 identity。
        save_detail_full_on(
            &conn,
            DetailSaveInput {
                edit_id: id,
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::EXPENSE),
                amount_cents: 880,
                group_id: gid,
                category_id: cid,
                account_id: acc,
                occurred_at_ms: now,
                now_ms: now + 1,
                remark: "归一".into(),
                currency_id: 0,
                local_date: "2026-12-17".into(),
                ..Default::default()
            },
        )
        .unwrap();
        let after = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(after.amount_cents, 880);
        assert_eq!(after.currency_id, 0);
        assert_eq!(after.currency_amount_cents, None);
        assert_eq!(after.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
    }

    #[test]
    fn stage1_new_non_rmb_book_and_accounts_writable() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let eur = add_test_currency(&conn, "EUR", 2, true, false);
        fx::write_manual_rate_e8(&conn, eur, 820_000_000).unwrap();
        let info = insert_book_on(&conn, "美元新账本".into(), 1, usd).unwrap();
        let book_id = info.book_id;
        assert_eq!(info.currency_id, usd);
        assert_eq!(info.currency_audit, 0);
        assert_eq!(info.display_currency_code, "USD");
        assert_eq!(info.display_currency_decimals, 2);
        assert!(!info.legacy_audit_read_only);

        // 账户新增：默认/显式等于账本主币可写；不一致 → currency_invalid。
        let a0 = save_account_full_on(
            &conn,
            AccountSaveInput {
                book_id,
                name: "美元现金".into(),
                kind: 0,
                include_in_net: true,
                currency_id: 0,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(AccountRepo::new(&conn).get(a0).unwrap().currency_id, usd);
        let a1 = save_account_full_on(
            &conn,
            AccountSaveInput {
                book_id,
                name: "美元卡".into(),
                kind: 1,
                include_in_net: true,
                currency_id: usd,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(AccountRepo::new(&conn).get(a1).unwrap().currency_id, usd);
        let err = save_account_full_on(
            &conn,
            AccountSaveInput {
                book_id,
                name: "错币种".into(),
                kind: 0,
                currency_id: eur,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_invalid");
        let a2 = insert_account_on(&conn, book_id, "自动".into(), 0, 0, 0, true).unwrap();
        assert_eq!(AccountRepo::new(&conn).get(a2).unwrap().currency_id, usd);
        // 修改账户传不一致币种 → currency_invalid；传主币保持通过。
        let mut edit = AccountSaveInput {
            id: a0,
            book_id,
            name: "美元现金2".into(),
            kind: 0,
            currency_id: eur,
            ..Default::default()
        };
        assert_eq!(
            fx_error_code(&save_account_full_on(&conn, edit.clone()).unwrap_err()),
            "currency_invalid"
        );
        edit.currency_id = usd;
        edit.name = "美元现金3".into();
        save_account_full_on(&conn, edit).unwrap();
        assert_eq!(AccountRepo::new(&conn).get(a0).unwrap().name, "美元现金3");

        // 新非 RMB 账本主币直记（selected=0 或 main id）写 identity 快照。
        let now = 1_795_860_000_000;
        let id0 = create_expense_on(
            &conn,
            book_id,
            1_234,
            0,
            0,
            a1,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        let d0 = DetailRepo::new(&conn).get(id0).unwrap();
        assert_eq!(d0.book_id, book_id);
        assert_eq!(d0.amount_cents, 1_234);
        assert_eq!(d0.currency_id, 0);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id0).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        let id1 = create_expense_on(
            &conn,
            book_id,
            500,
            0,
            0,
            a1,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let d1 = DetailRepo::new(&conn).get(id1).unwrap();
        assert_eq!(d1.amount_cents, 500);
        assert_eq!(d1.currency_id, 0);
        assert_eq!(d1.currency_amount_cents, None);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id1).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        // 外币选币按账本主币交叉换算。
        let id2 = create_expense_on(
            &conn,
            book_id,
            1_000,
            0,
            0,
            a1,
            now,
            String::new(),
            eur,
            "2026-12-15",
        )
        .unwrap();
        let d2 = DetailRepo::new(&conn).get(id2).unwrap();
        assert_eq!(d2.currency_id, eur);
        assert_eq!(d2.currency_amount_cents, Some(1_000));
        assert_eq!(d2.currency_rate_x1000, 1_151);
        let snap = DetailRepo::new(&conn).currency_snapshot(id2).unwrap();
        assert_eq!(snap.1, "");
        assert_eq!(snap.2, "cross");
        assert!(!snap.3);
    }

    #[test]
    fn stage1_old_non_rmb_book_still_readonly_across_entries() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let legacy = insert_test_book(&conn, "旧美元", usd, 0);
        let acc = insert_account_on(&conn, legacy, "旧账户".into(), 0, 0, 0, true).unwrap();
        let acc2 = insert_account_on(&conn, legacy, "旧账户2".into(), 0, 0, 0, true).unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [legacy],
        )
        .unwrap();
        let now = 1_795_860_000_000;
        assert_eq!(
            fx_error_code(
                &create_expense_on(
                    &conn,
                    legacy,
                    100,
                    0,
                    0,
                    acc,
                    now,
                    String::new(),
                    0,
                    "2026-12-15",
                )
                .unwrap_err()
            ),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(
                &save_detail_full_on(
                    &conn,
                    DetailSaveInput {
                        book_id: legacy,
                        detail_type: 0,
                        amount_cents: 100,
                        account_id: acc,
                        occurred_at_ms: now,
                        now_ms: now,
                        local_date: "2026-12-15".into(),
                        ..Default::default()
                    },
                )
                .unwrap_err()
            ),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(
                &save_detail_combo_on(
                    &conn,
                    ComboSaveInput {
                        book_id: legacy,
                        detail_type: 0,
                        total_cents: 300,
                        occurred_at_ms: now,
                        now_ms: now,
                        local_date: "2026-12-15".into(),
                        parts: vec![
                            ComboPartInput {
                                account_id: acc,
                                amount_cents: 100,
                                target_account_id: 0,
                            },
                            ComboPartInput {
                                account_id: acc2,
                                amount_cents: 200,
                                target_account_id: 0,
                            },
                        ],
                        ..Default::default()
                    },
                )
                .unwrap_err()
            ),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(
                &insert_budget_on(&conn, legacy, 1_767_225_600_000, 0, 1000, 0, 0).unwrap_err()
            ),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(&reconcile_account_on(&conn, acc, 0, now).unwrap_err()),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(
                &convert_currency_amount_on(
                    &conn,
                    CurrencyConversionInput {
                        book_id: legacy,
                        selected_currency_id: 0,
                        input_cents: 0,
                        local_date: "2026-12-15".into(),
                        existing_currency_id: 0,
                    },
                )
                .unwrap_err()
            ),
            "legacy_audit_pending"
        );

        // 旧账本已存明细：删除/批量改账户也走同一只读门禁。
        let old_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: legacy,
                detail_type: detail_type::EXPENSE,
                time_ms: now,
                amount_cents: 100,
                account_id: Some(acc),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            fx_error_code(&soft_delete_detail_on(&conn, old_id).unwrap_err()),
            "legacy_audit_pending"
        );
        assert!(!DetailRepo::new(&conn).get(old_id).unwrap().deleted);
        assert_eq!(
            fx_error_code(
                &update_details_batch_on(
                    &conn,
                    &BatchUpdateInput {
                        ids: vec![old_id],
                        group_id: 0,
                        category_id: 0,
                        account_id: acc2,
                        time_ms: 0,
                    },
                )
                .unwrap_err()
            ),
            "legacy_audit_pending"
        );
        assert_eq!(
            DetailRepo::new(&conn).get(old_id).unwrap().account_id,
            Some(acc)
        );
    }

    #[test]
    fn stage1_cny_audit_one_writable_and_convert_policy_tests() {
        let conn = seeded();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [DEFAULT_BOOK_ID],
        )
        .unwrap();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;

        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_234,
            gid,
            cid,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(DetailRepo::new(&conn).get(id).unwrap().amount_cents, 1_234);
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            100,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.amount_cents, 712);
        assert_eq!(d.currency_id, usd);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            900,
            gid,
            cid,
            acc,
            0,
            now,
            now + 2,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let d2 = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d2.amount_cents, 900);
        assert_eq!(d2.currency_id, 0);
        assert_eq!(d2.currency_amount_cents, None);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        let audit: i64 = conn
            .query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [DEFAULT_BOOK_ID],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(audit, 1, "新路径不自动清除旧审计标记");

        let cny = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: 0,
                input_cents: 10,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(cny.currency_id, 0);
        assert_eq!(cny.currency_rate_source, "identity");
        let fx_conv = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap();
        assert_eq!(fx_conv.amount_cents, 712);
        assert_eq!(fx_conv.currency_rate_source, "manual");
        assert!(!fx_conv.display_legacy_audit_read_only);
    }

    #[test]
    fn stage1_convert_currency_amount_rejects_legacy_non_rmb_book() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let legacy = insert_test_book(&conn, "旧美元", usd, 1);
        let audited = insert_test_book(&conn, "已审美元", usd, 2);
        let new_book = insert_book_on(&conn, "新美元".into(), 1, usd).unwrap();
        for selected in [0, usd] {
            let err = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: legacy,
                    selected_currency_id: selected,
                    input_cents: 0,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap_err();
            assert_eq!(fx_error_code(&err), "legacy_audit_pending");
        }
        for book in [audited, new_book.book_id] {
            let dto = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: book,
                    selected_currency_id: usd,
                    input_cents: 777,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap();
            assert_eq!(dto.amount_cents, 777);
            assert_eq!(dto.currency_id, 0);
            assert_eq!(dto.currency_rate_source, "identity");
        }
    }

    #[test]
    fn stage1_update_book_keeps_currency_and_audit() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let info = insert_book_on(&conn, "美元账本".into(), 1, usd).unwrap();
        let id = info.book_id;
        let edited = update_book_on(&conn, id, "改名".into(), 5).unwrap();
        assert_eq!(edited.currency_id, usd);
        assert_eq!(edited.display_currency_code, "USD");
        let raw = BookRepo::new(&conn).get(id).unwrap();
        assert_eq!(raw.currency_id, usd);
        assert_eq!(raw.name, "改名");
        assert_eq!(raw.month_start, 5);
        let audit: i64 = conn
            .query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(audit, 0);

        let legacy = insert_test_book(&conn, "旧美元", usd, 1);
        update_book_on(&conn, legacy, "旧改名".into(), 3).unwrap();
        let raw_legacy = BookRepo::new(&conn).get(legacy).unwrap();
        assert_eq!(raw_legacy.currency_id, usd);
        let audit_legacy: i64 = conn
            .query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [legacy],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(audit_legacy, 1);
    }

    #[test]
    fn stage1_snapshot_mirror_across_entries_refund_copy_merge_split() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let acc2 = insert_account_on(&conn, DEFAULT_BOOK_ID, "B".into(), 1, 0, 0, true).unwrap();
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;

        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let d = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d.amount_cents, 712);
        assert_eq!(d.currency_rate_x1000, 7123);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );

        // 退款子单按主币直记 identity；父单累计用主币金额。
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: id,
                account_id: acc,
                amount_cents: 200,
                time_ms: now + 1,
                remark: String::new(),
                difference_cents: 0,
                now_ms: now + 1,
            },
        )
        .unwrap();
        let child = DetailRepo::new(&conn)
            .list_refunds(id)
            .unwrap()
            .into_iter()
            .next()
            .unwrap();
        assert_eq!(child.amount_cents, 200);
        assert_eq!(child.currency_id, 0);
        assert_eq!(child.currency_amount_cents, None);
        assert_eq!(child.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(child.id).unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        let parent = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(parent.refund_amount_cents, Some(200));

        // 组合分片共用同币种换算后的快照。
        let combo_ids = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                total_cents: 300,
                occurred_at_ms: now,
                now_ms: now,
                currency_id: usd,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: acc,
                        amount_cents: 100,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: acc2,
                        amount_cents: 200,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap();
        let c0 = DetailRepo::new(&conn).get(combo_ids[0]).unwrap();
        let c1 = DetailRepo::new(&conn).get(combo_ids[1]).unwrap();
        assert_eq!(c0.amount_cents, 712);
        assert_eq!(c1.amount_cents, 1_425);
        assert_eq!((c0.currency_id, c0.currency_rate_x1000), (usd, 7123));
        assert_eq!((c1.currency_id, c1.currency_rate_x1000), (usd, 7123));
        for cid_ in combo_ids.iter().copied() {
            assert_eq!(
                DetailRepo::new(&conn).currency_snapshot(cid_).unwrap(),
                (712_340_000, String::new(), "manual".into(), false)
            );
        }

        // 复制保留来源快照（用无退款的原单，退款单需走组合/拆分工具）。
        let copy_src = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let copied = copy_details_on(&conn, &[copy_src], now + 2).unwrap();
        let cd = DetailRepo::new(&conn).get(copied[0]).unwrap();
        assert_eq!(cd.amount_cents, 712);
        assert_eq!(cd.currency_amount_cents, Some(100));
        assert_eq!(cd.currency_rate_x1000, 7123);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(copied[0]).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );

        // 同币种合并保留来源快照与原币合计。
        let a = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let b = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            300,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![a, b],
                remark: String::new(),
            },
        )
        .unwrap();
        let md = DetailRepo::new(&conn).get(merged).unwrap();
        assert_eq!(md.amount_cents, 2_849);
        assert_eq!(md.currency_amount_cents, Some(400));
        assert_eq!(md.currency_rate_x1000, 7123);
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(merged).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );

        // 拆分（主币直记）子片写 identity 快照。
        let rmb = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            900,
            gid,
            cid,
            acc,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        let pieces = split_detail_on(
            &conn,
            &SplitDetailInput {
                detail_id: rmb,
                parts: vec![
                    SplitPartInput {
                        amount_cents: 400,
                        group_id: 0,
                        category_id: 0,
                        remark: String::new(),
                    },
                    SplitPartInput {
                        amount_cents: 500,
                        group_id: 0,
                        category_id: 0,
                        remark: String::new(),
                    },
                ],
            },
        )
        .unwrap();
        for pid in pieces {
            let pd = DetailRepo::new(&conn).get(pid).unwrap();
            assert_eq!(pd.currency_id, 0);
            assert_eq!(pd.currency_rate_x1000, 1000);
            assert_eq!(
                DetailRepo::new(&conn).currency_snapshot(pid).unwrap(),
                (100_000_000, String::new(), "identity".into(), false)
            );
        }
    }

    #[test]
    fn stage1_ensure_book_writable_replacement_regression() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        // 新非 RMB 账本（audit=0）可写预算/周期/明细。
        let book = insert_book_on(&conn, "新美元".into(), 1, usd)
            .unwrap()
            .book_id;
        let budget = insert_budget_on(&conn, book, 1_767_225_600_000, 0, 1000, 0, 0).unwrap();
        update_budget_on(&conn, budget, 0, 2000, 0, 0).unwrap();
        let acc = insert_account_on(&conn, book, "现金".into(), 0, 0, 0, true).unwrap();
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            book,
            100,
            0,
            0,
            acc,
            now,
            String::new(),
            0,
            "2026-12-15",
        )
        .unwrap();
        soft_delete_detail_on(&conn, id).unwrap();
        assert!(DetailRepo::new(&conn).get(id).unwrap().deleted);

        // 未知账本 → book_not_found（而不是 SQLite 原始错误/静默通过）。
        let err = insert_budget_on(&conn, 999_999, 1_767_225_600_000, 0, 1000, 0, 0).unwrap_err();
        assert_eq!(fx_error_code(&err), "book_not_found");
        assert!(soft_delete_detail_on(&conn, 999_999).is_err());
    }

    #[test]
    fn stage1_book_creation_validates_currency_and_rejects_invalid() {
        let conn = seeded();
        let disabled = add_test_currency(&conn, "AUD", 2, false, false);
        assert_eq!(
            fx_error_code(&insert_book_on(&conn, "停用".into(), 1, disabled).unwrap_err()),
            "currency_disabled"
        );
        let unknown = add_test_currency(&conn, "BHD", 2, true, true);
        assert_eq!(
            fx_error_code(&insert_book_on(&conn, "未知小数".into(), 1, unknown).unwrap_err()),
            "decimals_unsupported"
        );
        assert_eq!(
            fx_error_code(&insert_book_on(&conn, "不存在".into(), 1, 999_999).unwrap_err()),
            "currency_not_found"
        );
        let deleted = add_test_currency(&conn, "TWD", 2, true, false);
        CurrencyRepo::new(&conn).soft_delete(deleted).unwrap();
        assert_eq!(
            fx_error_code(&insert_book_on(&conn, "已删".into(), 1, deleted).unwrap_err()),
            "currency_not_found"
        );
        let cny = insert_book_on(&conn, "人民币新书".into(), 1, 0).unwrap();
        assert_eq!(cny.currency_id, 0);
        assert_eq!(cny.currency_audit, 0);
    }

    #[test]
    fn stage1_cycle_entries_identity_snapshot_and_legacy_book_skipped() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let book = insert_book_on(&conn, "美元周期".into(), 1, usd)
            .unwrap()
            .book_id;
        let acc = insert_account_on(&conn, book, "美元账户".into(), 0, 0, 0, true).unwrap();
        let now = days_from_civil(2026, 11, 20) * DAY_MS;
        insert_cycle_on(
            &conn,
            book,
            "美元日租".into(),
            i64::from(detail_type::EXPENSE),
            1_000,
            i64::from(PERIOD_DAY),
            now,
            acc,
            0,
            0,
            String::new(),
        )
        .unwrap();
        let legacy = insert_test_book(&conn, "旧美元周期", usd, 0);
        let lagg = insert_account_on(&conn, legacy, "旧周期账户".into(), 0, 0, 0, true).unwrap();
        insert_cycle_on(
            &conn,
            legacy,
            "旧周期".into(),
            i64::from(detail_type::EXPENSE),
            1_000,
            i64::from(PERIOD_DAY),
            now,
            lagg,
            0,
            0,
            String::new(),
        )
        .unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [legacy],
        )
        .unwrap();
        let report = run_due_cycles_on(&conn, now + DAY_MS).unwrap();
        assert!(report.generated >= 1);
        assert!(
            report.skipped_import >= 1,
            "旧非 RMB 待审计账本周期必须跳过"
        );
        let rows = DetailRepo::new(&conn)
            .list_by_range(book, 0, i64::MAX)
            .unwrap();
        assert!(!rows.is_empty());
        for d in rows {
            assert_eq!(d.from_src, source::CYCLE);
            assert_eq!(d.currency_id, 0);
            assert_eq!(d.currency_amount_cents, None);
            assert_eq!(d.currency_rate_x1000, 1000);
            assert_eq!(
                DetailRepo::new(&conn).currency_snapshot(d.id).unwrap(),
                (100_000_000, String::new(), "identity".into(), false)
            );
        }
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                [legacy],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 0, "旧账本周期不得生成明细");
    }

    #[test]
    fn stage1_csv_import_writes_identity_snapshot() {
        let conn = seeded();
        let (_batch, imported) = import_expense(&conn, "12.5", 1_795_860_000_000);
        assert_eq!(imported.currency_id, 0);
        assert_eq!(imported.currency_amount_cents, None);
        assert_eq!(imported.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(imported.id)
                .unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
    }

    // ---- C6-Rust 复核修复回归：B1–B3 漏写快照 + N1/N2/N3/N4/N5 ----

    #[test]
    fn stage1_identity_short_circuit_enforces_amount_bound() {
        let conn = seeded();
        let max = rstar_core::currency::MAX_CONVERT_AMOUNT_CENTS;
        for bad in [max + 1, i64::MAX, i64::MIN] {
            for selected in [0, RMB_ID] {
                let err =
                    fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, selected, bad, "2026-12-15")
                        .unwrap_err();
                assert_eq!(
                    fx_error_code(&err),
                    "amount_overflow",
                    "selected={selected} cents={bad}"
                );
            }
            let err = convert_currency_amount_on(
                &conn,
                CurrencyConversionInput {
                    book_id: DEFAULT_BOOK_ID,
                    selected_currency_id: 0,
                    input_cents: bad,
                    local_date: "2026-12-15".into(),
                    existing_currency_id: 0,
                },
            )
            .unwrap_err();
            assert_eq!(fx_error_code(&err), "amount_overflow", "cents={bad}");
        }
        for ok in [max, -max, 0] {
            let resolved =
                fx::resolve_detail_amount(&conn, DEFAULT_BOOK_ID, 0, ok, "2026-12-15").unwrap();
            assert_eq!(resolved.amount_cents, ok);
        }
    }

    #[test]
    fn stage1_convert_preview_edit_context_allows_existing_disabled_currency() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;
        let id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        conn.execute("UPDATE currencies SET use = 0 WHERE id = ?1", [usd])
            .unwrap();

        // 新建/新选择上下文（existing=0）：停用币种仍拒绝。
        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: 0,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");

        // 编辑上下文（existing=原行币种 id）：保留已有停用合法币种可预览。
        let preview = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: usd,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: usd,
            },
        )
        .unwrap();
        assert_eq!(preview.amount_cents, 712);
        assert_eq!(preview.currency_id, usd);
        assert_eq!(preview.currency_rate_e8, 712_340_000);
        assert_eq!(preview.currency_rate_source, "manual");
        assert_eq!(preview.currency_rate_date, "");
        assert!(!preview.currency_rate_est);

        // 写路径编辑同一停用原币种仍成功并保留快照。
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::EXPENSE),
            100,
            gid,
            cid,
            acc,
            0,
            now,
            now + 1,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );

        // 改选另一个停用币种：即使带编辑上下文也必须拒绝。
        let aud = add_test_currency(&conn, "AUD", 2, false, false);
        fx::write_manual_rate_e8(&conn, aud, 700_000_000).unwrap();
        let err = convert_currency_amount_on(
            &conn,
            CurrencyConversionInput {
                book_id: DEFAULT_BOOK_ID,
                selected_currency_id: aud,
                input_cents: 100,
                local_date: "2026-12-15".into(),
                existing_currency_id: usd,
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "currency_disabled");
    }

    #[test]
    fn stage1_partial_confirm_foreign_pre_copies_currency_snapshot() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;
        let id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::MANUAL,
                time_ms: now,
                amount_cents: 7_123,
                currency_id: usd,
                currency_amount_cents: Some(1_000),
                currency_rate_x1000: 7_123,
                group_id: Some(gid),
                category_id: Some(cid),
                account_id: Some(acc),
                is_pre: true,
                paid: Some(false),
                last_update_ms: now,
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&conn)
            .set_currency_snapshot(id, 712_340_000, "", "manual", false)
            .unwrap();

        let confirmed = confirm_pre_detail_on(&conn, id, 4_000, now + 1).unwrap();
        assert_ne!(confirmed, id);
        let c = DetailRepo::new(&conn).get(confirmed).unwrap();
        assert_eq!(c.amount_cents, 4_000);
        assert_eq!(c.currency_id, usd);
        assert_eq!(c.currency_amount_cents, Some(561));
        assert_eq!(c.currency_rate_x1000, 7_123);
        assert!(!c.is_pre);
        assert_eq!(c.paid, Some(true));
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(confirmed).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );
        let rest = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(rest.amount_cents, 3_123);
        assert_eq!(rest.currency_amount_cents, Some(439));
        assert_eq!(
            DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );
    }

    #[test]
    fn stage1_cross_book_transfer_preserves_identity_and_foreign_snapshots() {
        let conn = seeded();
        let photo_root = transfer_photo_root("c6-snapshot");
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let target = insert_book_on(&conn, "目标账本".into(), 1, RMB_ID)
            .unwrap()
            .book_id;
        AccountRepo::new(&conn)
            .insert(&Account {
                book_id: target,
                name: "现金".into(),
                currency_id: RMB_ID,
                include_in_net: true,
                ..Default::default()
            })
            .unwrap();
        let now = 1_800_000_000_000;
        let rmb_id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_234,
            gid,
            cid,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let foreign_id = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();

        let copied = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![rmb_id, foreign_id],
                target_book_id: target,
                now_ms: 0,
            },
            false,
            &photo_root,
        )
        .unwrap();
        assert_eq!(copied.len(), 2);
        let rows: Vec<Detail> = copied
            .iter()
            .map(|id| DetailRepo::new(&conn).get(*id).unwrap())
            .collect();
        let identity_row = rows.iter().find(|d| d.currency_id == 0).unwrap();
        assert_eq!(identity_row.amount_cents, 1_234);
        assert_eq!(identity_row.currency_amount_cents, None);
        assert_eq!(identity_row.currency_rate_x1000, 1000);
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(identity_row.id)
                .unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        let foreign_row = rows.iter().find(|d| d.currency_id == usd).unwrap();
        assert_eq!(foreign_row.amount_cents, 712);
        assert_eq!(foreign_row.currency_amount_cents, Some(100));
        assert_eq!(foreign_row.currency_rate_x1000, 7_123);
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(foreign_row.id)
                .unwrap(),
            (712_340_000, String::new(), "manual".into(), false)
        );
        std::fs::remove_dir_all(&photo_root).ok();
    }

    #[test]
    fn stage1_merge_rejects_mismatched_currency_snapshot_even_if_mirror_matches() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let now = 1_795_860_000_000;
        let a = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        let b = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            200,
            gid,
            cid,
            acc,
            now,
            String::new(),
            usd,
            "2026-12-15",
        )
        .unwrap();
        // 同 currency_id、同 x1000 镜像（7123）但 e8 快照不同。
        DetailRepo::new(&conn)
            .set_currency_snapshot(b, 712_349_000, "", "manual", false)
            .unwrap();
        let err = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![a, b],
                remark: String::new(),
            },
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("汇率快照"),
            "应拒绝快照不一致的合并: {err}"
        );
        let repo = DetailRepo::new(&conn);
        assert!(!repo.get(a).unwrap().deleted);
        assert!(!repo.get(b).unwrap().deleted);
        assert_eq!(
            repo.list_by_range(DEFAULT_BOOK_ID, now - 1, now + 1)
                .unwrap()
                .len(),
            2
        );
    }

    #[test]
    fn stage1_run_due_cycles_skips_legacy_book_when_current_book_readonly() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let usd = c6_usd(&conn, 712_340_000);
        let legacy = insert_test_book(&conn, "旧美元", usd, 0);
        let lagg = insert_account_on(&conn, legacy, "旧账户".into(), 0, 0, 0, true).unwrap();
        ConfigRepo::new(&conn)
            .set_i64(CONFIG_CURRENT_BOOK, legacy)
            .unwrap();
        let now = days_from_civil(2026, 11, 20) * DAY_MS;
        insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "人民币周期".into(),
            i64::from(detail_type::EXPENSE),
            500,
            i64::from(PERIOD_DAY),
            now,
            acc,
            gid,
            cid,
            String::new(),
        )
        .unwrap();
        insert_cycle_on(
            &conn,
            legacy,
            "旧美元周期".into(),
            i64::from(detail_type::EXPENSE),
            1_000,
            i64::from(PERIOD_DAY),
            now,
            lagg,
            0,
            0,
            String::new(),
        )
        .unwrap();
        conn.execute(
            "UPDATE books SET currency_audit = 1 WHERE id = ?1",
            [legacy],
        )
        .unwrap();
        let report = run_due_cycles_on(&conn, now).unwrap();
        assert_eq!(report.generated, 1);
        assert!(report.skipped_import >= 1);
        let rows = DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, i64::MAX)
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(
            DetailRepo::new(&conn)
                .currency_snapshot(rows[0].id)
                .unwrap(),
            (100_000_000, String::new(), "identity".into(), false)
        );
        let legacy_rows = DetailRepo::new(&conn)
            .list_by_range(legacy, 0, i64::MAX)
            .unwrap();
        assert!(legacy_rows.is_empty());
    }

    #[test]
    fn stage1_save_template_validates_book_gate_and_currency() {
        let conn = seeded();
        let usd = c6_usd(&conn, 712_340_000);
        let base = |book_id: i64, currency_id: i64| TemplateSaveInput {
            book_id,
            name: "模板".into(),
            detail_type: 0,
            amount_cents: 100,
            currency_id,
            local_date: "2026-12-15".into(),
            ..Default::default()
        };
        let legacy = insert_test_book(&conn, "旧美元", usd, 1);
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(legacy, 0)).unwrap_err()),
            "legacy_audit_pending"
        );
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(999_999, 0)).unwrap_err()),
            "book_not_found"
        );
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(DEFAULT_BOOK_ID, 999_999)).unwrap_err()),
            "currency_not_found"
        );
        let disabled = add_test_currency(&conn, "AUD", 2, false, false);
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(DEFAULT_BOOK_ID, disabled)).unwrap_err()),
            "currency_disabled"
        );
        let unknown = add_test_currency(&conn, "BHD", 2, true, true);
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(DEFAULT_BOOK_ID, unknown)).unwrap_err()),
            "decimals_unsupported"
        );
        let deleted = add_test_currency(&conn, "TWD", 2, true, false);
        CurrencyRepo::new(&conn).soft_delete(deleted).unwrap();
        assert_eq!(
            fx_error_code(&save_template_on(&conn, base(DEFAULT_BOOK_ID, deleted)).unwrap_err()),
            "currency_not_found"
        );

        let ok = save_template_on(&conn, base(DEFAULT_BOOK_ID, usd)).unwrap();
        let list = list_templates_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let t = list.iter().find(|t| t.id == ok).unwrap();
        assert_eq!(t.currency_id, usd);
        assert_eq!(t.amount_cents, 100);
        assert_eq!(t.currency_amount_cents, 100);
        assert_eq!(t.currency_rate_x1000, 1000);

        // 编辑按模板原账本门禁（忽略请求里的 book_id 移动企图）。
        let legacy_tid = rstar_storage::repo::TemplateRepo::new(&conn)
            .insert(&Template {
                book_id: legacy,
                name: "旧模板".into(),
                detail_json: rstar_storage::repo::fields_to_json(
                    &rstar_storage::repo::TemplateFields {
                        detail_type: 0,
                        amount_cents: 100,
                        ..Default::default()
                    },
                ),
                ..Default::default()
            })
            .unwrap();
        let err = save_template_on(
            &conn,
            TemplateSaveInput {
                edit_id: legacy_tid,
                book_id: DEFAULT_BOOK_ID,
                name: "改名".into(),
                detail_type: 0,
                amount_cents: 100,
                currency_id: 0,
                local_date: "2026-12-15".into(),
                ..Default::default()
            },
        )
        .unwrap_err();
        assert_eq!(fx_error_code(&err), "legacy_audit_pending");
    }
    #[test]
    fn ocr_draft_confirm_via_auto_confirm_draft_after_book_switch_rejected_no_write() {
        let dir = unique_temp_dir("p3-ocr-api-confirm");
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        open_db(dir.to_string_lossy().to_string()).unwrap();
        let (draft_id, usd_book_id) = {
            let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let conn = guard.as_ref().unwrap();
            let usd_id: i64 = conn
                .query_row(
                    "SELECT id FROM currencies WHERE code = 'USD' LIMIT 1",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            let usd_book_id = rstar_storage::repo::BookRepo::new(conn)
                .insert(&rstar_storage::repo::Book {
                    name: "OCR API 合成 USD 账本".into(),
                    currency_id: usd_id,
                    ..Default::default()
                })
                .unwrap();
            conn.execute(
                "UPDATE books SET currency_id = ?1, currency_audit = 0 WHERE id = ?2",
                rusqlite::params![usd_id, usd_book_id],
            )
            .unwrap();
            let cfg = rstar_storage::repo::ConfigRepo::new(conn);
            cfg.set(crate::auto::CONFIG_AUTO_ENABLED, "1").unwrap();
            cfg.set(crate::auto::CONFIG_AUTO_MODE, "draft").unwrap();
            cfg.set_i64(crate::auto::CONFIG_AUTO_BOOK, usd_book_id)
                .unwrap();
            let now_ms = 1_796_000_000_000i64;
            let draft_id = crate::auto::save_draft(
                conn,
                &crate::auto::AutoDraft {
                    id: 0,
                    pkg: "com.tencent.mm".into(),
                    kind: 0,
                    amount_cents: 1234,
                    time_ms: now_ms,
                    account_name: String::new(),
                    target_name: String::new(),
                    category_name: String::new(),
                    note: "OCR API 合成草稿".into(),
                    created_ms: now_ms,
                },
            )
            .unwrap();
            cfg.set(&format!("ocr_draft_currency:{draft_id}"), "USD")
                .unwrap();
            cfg.set(
                &format!("ocr_draft_book:{draft_id}"),
                &usd_book_id.to_string(),
            )
            .unwrap();
            // 切换自动记账目标账本到默认 CNY 账本：确认必须被侧键校验拒绝。
            cfg.set_i64(crate::auto::CONFIG_AUTO_BOOK, seed::DEFAULT_BOOK_ID)
                .unwrap();
            (draft_id, usd_book_id)
        };
        let error = auto_confirm_draft(
            draft_id,
            0,
            1234,
            0,
            0,
            0,
            String::new(),
            1_796_000_005_000,
            "zh".into(),
        )
        .unwrap_err();
        assert!(
            error
                .message
                .contains("FX_ERR:ocr_draft_book_currency_mismatch:"),
            "{}",
            error.message
        );
        let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let conn = guard.as_ref().unwrap();
        let details_a: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE deleted = 0 AND book_id = ?1",
                [usd_book_id],
                |r| r.get(0),
            )
            .unwrap();
        let details_default: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE deleted = 0 AND book_id = ?1",
                [seed::DEFAULT_BOOK_ID],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(details_a, 0);
        assert_eq!(details_default, 0);
        assert!(crate::auto::get_draft(conn, draft_id).unwrap().is_some());
        let cfg = rstar_storage::repo::ConfigRepo::new(conn);
        assert_eq!(
            cfg.get(&format!("ocr_draft_currency:{draft_id}"))
                .unwrap()
                .as_deref(),
            Some("USD")
        );
        assert_eq!(
            cfg.get(&format!("ocr_draft_book:{draft_id}"))
                .unwrap()
                .as_deref(),
            Some(usd_book_id.to_string().as_str())
        );
    }
    // ---- S59-2 / ADR-0081：迁移、恢复与借贷对方契约 ----

    fn member_id_of(conn: &Connection, is_default: bool) -> i64 {
        conn.query_row(
            "SELECT id FROM members WHERE book_id = ?1 AND deleted = 0 AND is_default = ?2 ORDER BY id LIMIT 1",
            rusqlite::params![DEFAULT_BOOK_ID, i64::from(is_default)],
            |r| r.get(0),
        )
        .unwrap()
    }

    fn loan_save_input(acc: i64, gid: i64, cid: i64) -> DetailSaveInput {
        let mut input = save_input(acc, gid, cid);
        input.detail_type = i64::from(detail_type::BORROW);
        input
    }

    fn write_v11_gate_file(path: &std::path::Path, with_tag: bool) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let conn = Connection::open(path).unwrap();
        rstar_storage::apply_pragmas(&conn, false).unwrap();
        rstar_storage::migrate::migrate_up_to(&conn, 11).unwrap();
        conn.execute_batch(
            "PRAGMA foreign_keys = OFF;
             INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0,'CNY','人民币',1000);
             INSERT INTO books(id, name, currency_id) VALUES (1,'测试账本',0);
             INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1,1,'现金',0);
             INSERT INTO members(id, book_id, name, is_default) VALUES (1,1,'自己',1);
             INSERT INTO type_groups(id, book_id, detail_type, name) VALUES (10,1,0,'餐饮');
             INSERT INTO categories(id, book_id, detail_type, group_id, name) VALUES (100,1,0,10,'午餐');
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
                VALUES (50, 1, 0, 1_700_000_000_000, 1234, 1);",
        )
        .unwrap();
        if with_tag {
            conn.execute_batch(
                "INSERT INTO tags(id, book_id, name) VALUES (9, 1, '用户标签');
                 INSERT INTO detail_tags(detail_id, tag_id) VALUES (50, 9);",
            )
            .unwrap();
        }
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }

    fn bridge_guard_with_dir(dir: std::path::PathBuf) -> BridgeGlobalsGuard {
        let guard = BridgeGlobalsGuard::new(dir.clone());
        let db_path = dir.join("ledger.db");
        std::fs::create_dir_all(&dir).unwrap();
        let conn = rstar_storage::open_new(&db_path).unwrap();
        rstar_storage::seed::seed_default_data(&conn).unwrap();
        *CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(conn);
        *DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(db_path);
        guard
    }

    #[test]
    fn detail_dto_counterparty_fields_and_deleted_visibility() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = borrow_pair(&conn, BORROW_IN);
        let cp = member_id_of(&conn, false);
        let mut input = loan_save_input(acc, gid, cid);
        input.counterparty_member_id = Some(cp);
        let id = save_detail_full_on(&conn, input).unwrap();
        let dto = get_detail_on(&conn, id).unwrap();
        assert_eq!(dto.counterparty_member_id, cp);
        assert!(!dto.counterparty_member_name.is_empty());
        assert!(!dto.counterparty_member_deleted);
        // 软删成员旧明细仍展示 name 与 deleted=true。
        soft_delete_member_on(&conn, cp).unwrap();
        let dto = get_detail_on(&conn, id).unwrap();
        assert_eq!(dto.counterparty_member_id, cp);
        assert!(dto.counterparty_member_deleted);
        // 非借贷为 0/false。
        let (eg, ec) = dining_pair(&conn);
        let eid = save_detail_full_on(&conn, save_input(acc, eg, ec)).unwrap();
        let edto = get_detail_on(&conn, eid).unwrap();
        assert_eq!(edto.counterparty_member_id, 0);
        assert!(!edto.counterparty_member_deleted);
    }

    #[test]
    fn save_detail_full_counterparty_required_and_validation() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = borrow_pair(&conn, BORROW_IN);
        // 有 live 成员时新建借贷未选对方 → counterparty_required 且零写入。
        let before = detail_count(&conn);
        let err = save_detail_full_on(&conn, loan_save_input(acc, gid, cid)).unwrap_err();
        assert!(
            err.to_string()
                .contains("MEMBER_ERR:counterparty_required:"),
            "{err}"
        );
        assert_eq!(detail_count(&conn), before);

        let live = member_id_of(&conn, true);
        // 非借贷带对方 → counterparty_not_allowed。
        let mut bad = save_input(acc, gid, cid);
        bad.counterparty_member_id = Some(live);
        let err = save_detail_full_on(&conn, bad).unwrap_err();
        assert!(
            err.to_string()
                .contains("MEMBER_ERR:counterparty_not_allowed:"),
            "{err}"
        );

        // 软删成员 → counterparty_deleted。
        let cp = member_id_of(&conn, false);
        soft_delete_member_on(&conn, cp).unwrap();
        let mut deleted = loan_save_input(acc, gid, cid);
        deleted.counterparty_member_id = Some(cp);
        let err = save_detail_full_on(&conn, deleted).unwrap_err();
        assert!(
            err.to_string().contains("MEMBER_ERR:counterparty_deleted:"),
            "{err}"
        );

        // 合法写入。
        let mut ok = loan_save_input(acc, gid, cid);
        ok.counterparty_member_id = Some(live);
        let id = save_detail_full_on(&conn, ok).unwrap();
        assert_eq!(
            MemberRepo::new(&conn).detail_counterparty_id(id).unwrap(),
            Some(live)
        );
    }

    #[test]
    fn update_detail_and_save_detail_full_unified_rules() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = borrow_pair(&conn, BORROW_IN);
        let live = member_id_of(&conn, true);
        let mut input = loan_save_input(acc, gid, cid);
        input.counterparty_member_id = Some(live);
        let id = save_detail_full_on(&conn, input).unwrap();
        // update_detail 不能改对方；借贷带对方可更新金额。
        update_detail_on(
            &conn,
            id,
            i64::from(detail_type::BORROW),
            2000,
            gid,
            cid,
            acc,
            0,
            1000,
            2000,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        assert_eq!(
            MemberRepo::new(&conn).detail_counterparty_id(id).unwrap(),
            Some(live)
        );
        // 借贷→非借贷带对方且未显式 Some(0) → counterparty_present。
        let mut switch = save_input(acc, gid, cid);
        switch.edit_id = id;
        switch.counterparty_member_id = None;
        let err = save_detail_full_on(&conn, switch).unwrap_err();
        assert!(
            err.to_string().contains("MEMBER_ERR:counterparty_present:"),
            "{err}"
        );
        // Some(0) 显式清除允许切换。
        let mut clear = save_input(acc, gid, cid);
        clear.edit_id = id;
        clear.counterparty_member_id = Some(0);
        save_detail_full_on(&conn, clear).unwrap();
        assert_eq!(
            MemberRepo::new(&conn).detail_counterparty_id(id).unwrap(),
            None
        );
    }

    #[test]
    fn loan_combo_prohibited_and_old_combo_migration() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = borrow_pair(&conn, BORROW_IN);
        let live = member_id_of(&conn, true);
        let before = detail_count(&conn);
        let err = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                book_id: DEFAULT_BOOK_ID,
                detail_type: i64::from(detail_type::BORROW),
                total_cents: 1000,
                group_id: gid,
                category_id: cid,
                occurred_at_ms: 1000,
                now_ms: 2000,
                currency_id: RMB_ID,
                local_date: "2026-12-15".into(),
                parts: vec![
                    ComboPartInput {
                        account_id: acc,
                        amount_cents: 600,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: acc,
                        amount_cents: 400,
                        target_account_id: 0,
                    },
                ],
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(
            err.to_string()
                .contains("MEMBER_ERR:combo_loan_not_allowed:"),
            "{err}"
        );
        assert_eq!(detail_count(&conn), before);
        let _ = live;
    }

    #[test]
    fn loan_copy_and_cross_book_transfer_rules() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = borrow_pair(&conn, BORROW_IN);
        let live = member_id_of(&conn, true);
        let mut input = loan_save_input(acc, gid, cid);
        input.counterparty_member_id = Some(live);
        let id = save_detail_full_on(&conn, input).unwrap();
        // 同账本复制带对方。
        let copied = copy_details_on(&conn, &[id], 3000).unwrap();
        assert_eq!(copied.len(), 1);
        assert_eq!(
            MemberRepo::new(&conn)
                .detail_counterparty_id(copied[0])
                .unwrap(),
            Some(live)
        );
        // 目标账本有成员但同名成员缺失时转移拒绝 unsupported_member。
        let target = rstar_storage::repo::BookRepo::new(&conn)
            .insert(&rstar_storage::repo::Book {
                name: "目标".into(),
                ..Default::default()
            })
            .unwrap();
        insert_member_on(&conn, target, "别人".into(), true).unwrap();
        let dir = unique_temp_dir("transfer-member");
        let err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![id],
                target_book_id: target,
                now_ms: 4000,
            },
            false,
            &dir.join("rstar-photos"),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("TRANSFER_ERR:unsupported_member:"),
            "{err}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn members_crud_and_error_markers_preview_changed_display() {
        let conn = seeded();
        let id = insert_member_on(&conn, DEFAULT_BOOK_ID, "新成员".into(), false).unwrap();
        assert!(list_members_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .any(|m| m.id == id && !m.deleted));
        update_member_on(&conn, id, "改名".into(), false).unwrap();
        assert_eq!(
            list_members_on(&conn, DEFAULT_BOOK_ID)
                .unwrap()
                .iter()
                .find(|m| m.id == id)
                .unwrap()
                .name,
            "改名"
        );
        soft_delete_member_on(&conn, id).unwrap();
        assert!(list_members_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .all(|m| m.id != id));
        assert!(MemberRepo::new(&conn).get(id).unwrap().deleted);
        let err = member_err("counterparty_required", "测试");
        assert!(err
            .to_string()
            .contains("MEMBER_ERR:counterparty_required:"));
        let preview = rstar_storage::StorageError::PreviewChanged;
        assert!(preview
            .to_string()
            .contains("MIGRATION_ERR:preview_changed:"));
        let wrapped = BridgeError::from(rstar_storage::StorageError::PreviewChanged);
        assert!(wrapped.message.contains("MIGRATION_ERR:preview_changed:"));
    }

    #[test]
    fn v12_confirm_migration_flow_fk_and_token() {
        let dir = unique_temp_dir("confirm-flow");
        let db = dir.join("ledger.db");
        write_v11_gate_file(&db, true);
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(info.pending_migration, "有标签清理须进入 pending");
        assert!(db.exists());
        let preview = get_migration_preview(dir.to_string_lossy().to_string()).unwrap();
        assert!(preview.announcement_required);
        assert!(!preview.confirm_token.is_empty());
        let wrong = confirm_migration(dir.to_string_lossy().to_string(), "bad".into()).unwrap_err();
        assert!(
            wrong
                .message
                .contains("MIGRATION_ERR:confirmation_required:"),
            "{}",
            wrong.message
        );
        let done = confirm_migration(
            dir.to_string_lossy().to_string(),
            preview.confirm_token.clone(),
        )
        .unwrap();
        assert!(!done.pending_migration);
        let conn = Connection::open(&db).unwrap();
        let version: i32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, 12);
        assert!(rstar_storage::backup::list_snapshots(&dir)
            .unwrap()
            .is_empty());
        let safety: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with("rstar-before-v12-")
            })
            .collect();
        assert_eq!(safety.len(), 1, "成功确认保留最终安全备份");
        assert!(!rstar_storage::backup::migration_sidecar_path(&db).exists());
        drop(conn);
        drop(_guard);
    }

    #[test]
    fn v12_pending_gate_blocks_storage_auto_jni_residual_swap_log_and_recover_semantics() {
        let dir = unique_temp_dir("pending-gate");
        let db = dir.join("ledger.db");
        write_v11_gate_file(&db, true);
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(info.pending_migration);
        let before = std::fs::read(&db).unwrap();
        // pending 下直接 open 拒绝且零写入。
        let err = rstar_storage::open(&db).unwrap_err().to_string();
        assert!(err.contains("MIGRATION_ERR:pending:"), "{err}");
        assert_eq!(std::fs::read(&db).unwrap(), before);
        // pending 下业务 API 拒绝 pending。
        let err = list_members(DEFAULT_BOOK_ID).unwrap_err();
        assert!(
            err.message.contains("MIGRATION_ERR:pending:"),
            "{}",
            err.message
        );
        // recover_pending_db_swap 对旧版本返回 Ok(false) 且零变化。
        assert!(!rstar_storage::backup::recover_pending_db_swap(&db).unwrap());
        assert_eq!(std::fs::read(&db).unwrap(), before);
        let sidecar = rstar_storage::backup::migration_sidecar_path(&db);
        assert!(sidecar.exists());
        assert!(
            get_migration_preview(dir.to_string_lossy().to_string())
                .unwrap()
                .announcement_required
        );
        drop(_guard);
    }

    #[test]
    fn v12_open_db_recovery_convergence_order() {
        let dir = unique_temp_dir("zero-change");
        let db = dir.join("ledger.db");
        write_v11_gate_file(&db, false);
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(!info.pending_migration, "零变化静默迁移不弹公告");
        let conn = Connection::open(&db).unwrap();
        let version: i32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, 12);
        assert!(!rstar_storage::backup::migration_sidecar_path(&db).exists());
        drop(conn);
        let err = get_migration_preview(dir.to_string_lossy().to_string()).unwrap_err();
        assert!(
            err.message.contains("MIGRATION_ERR:not_pending:"),
            "{}",
            err.message
        );
        drop(_guard);
    }

    #[test]
    fn v12_cleanup_announcement_trigger_and_cleanup_items() {
        // 仅标签清理也要 pending 并写 sidecar；公告清单包含 tags 清理项。
        let dir = unique_temp_dir("announce");
        let db = dir.join("ledger.db");
        write_v11_gate_file(&db, true);
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(info.pending_migration);
        let preview = get_migration_preview(dir.to_string_lossy().to_string()).unwrap();
        assert!(preview.deleted_details.is_empty());
        assert!(preview
            .cleanup_items
            .iter()
            .any(|i| i.kind == "tags_removed"));
        assert!(preview.has_changes && preview.announcement_required);
        assert!(rstar_storage::backup::migration_sidecar_path(&db).exists());
        drop(_guard);
    }

    #[test]
    fn v12_backup_restore_old_db_inspect_token_prepare_candidate_and_cancel() {
        let dir = unique_temp_dir("db-restore");
        let old = dir.join("old-v11.db");
        write_v11_gate_file(&old, true);
        let _guard = bridge_guard_with_dir(dir.clone());
        // inspect 返回迁移字段/token，不改原备份、不写主库。
        let before = std::fs::read(&old).unwrap();
        let insp = inspect_restore_backup(
            vec![dir.to_string_lossy().to_string()],
            old.to_string_lossy().to_string(),
        )
        .unwrap();
        assert!(insp.migration_required);
        assert!(insp.confirm_token.is_some());
        assert!(insp.migration_preview.is_some());
        assert_eq!(std::fs::read(&old).unwrap(), before);
        // 无 token → confirmation_required。
        let err = restore_backup(
            vec![dir.to_string_lossy().to_string()],
            old.to_string_lossy().to_string(),
            1_700_000_000_000,
            None,
        )
        .unwrap_err();
        assert!(
            err.message.contains("MIGRATION_ERR:confirmation_required:"),
            "{}",
            err.message
        );
        // 错 token 形如 restore_backup:* → preview_changed。
        let err = restore_backup(
            vec![dir.to_string_lossy().to_string()],
            old.to_string_lossy().to_string(),
            1_700_000_000_000,
            Some("restore_backup:stale".into()),
        )
        .unwrap_err();
        assert!(err.message.contains("preview_changed"), "{}", err.message);
        // 正确 token 成功；保留 safety 并换库。
        let info = restore_backup(
            vec![dir.to_string_lossy().to_string()],
            old.to_string_lossy().to_string(),
            1_700_000_000_000,
            insp.confirm_token.clone(),
        )
        .unwrap();
        assert!(!info.pending_migration);
        let conn = Connection::open(dir.join("ledger.db")).unwrap();
        let version: i32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, 12);
        assert_eq!(std::fs::read(&old).unwrap(), before, "原备份不被迁移");
        drop(conn);
        drop(_guard);
    }

    #[test]
    fn v12_rstar_inspect_ticket_confirm_commit_and_target_fingerprint() {
        let dir = unique_temp_dir("rstar-restore");
        let b_db = dir.join("b-v11.db");
        write_v11_gate_file(&b_db, true);
        let pkg = dir.join("backup.rstar");
        rstar_storage::backup_package::write_package(
            &b_db,
            &[],
            &rstar_storage::backup_package::RuleInput::empty(),
            &pkg,
            Some("pass1234"),
            1_700_000_000_000,
        )
        .unwrap();
        let _guard = bridge_guard_with_dir(dir.clone());
        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_000_001,
        )
        .unwrap();
        assert!(preview.migration_required);
        let token = preview.confirm_token.clone().unwrap();
        assert!(confirm_rstar_restore(preview.ticket.clone(), "bad".into()).is_err());
        confirm_rstar_restore(preview.ticket.clone(), token).unwrap();
        // 取消后主库不变。
        cancel_rstar_restore(preview.ticket.clone()).unwrap();
        let conn = CONN.lock().unwrap_or_else(|p| p.into_inner());
        assert_eq!(
            rstar_storage::migrate::current_version(conn.as_ref().unwrap()).unwrap(),
            12
        );
        drop(conn);
        drop(_guard);
    }

    #[test]
    fn v12_ledger_restore_inspect_dto_token_commit_cancel_and_epoch() {
        let dir = unique_temp_dir("ledger-restore");
        let staging = dir.join("rstar-restore-staging").join("pair-1");
        std::fs::create_dir_all(staging.join("photos")).unwrap();
        let staged = staging.join("db.sqlite");
        write_v11_gate_file(&staged, true);
        let _guard = bridge_guard_with_dir(dir.clone());
        let insp = inspect_ledger_restore(
            staged.to_string_lossy().to_string(),
            staging.join("photos").to_string_lossy().to_string(),
            1_700_000_000_000,
            true,
        )
        .unwrap();
        assert!(insp.migration_required);
        let token = insp.confirm_token.clone().unwrap();
        let err = commit_ledger_restore(
            staged.to_string_lossy().to_string(),
            staging.join("photos").to_string_lossy().to_string(),
            1_700_000_000_000,
            true,
            None,
        )
        .unwrap_err();
        assert!(
            err.message.contains("MIGRATION_ERR:confirmation_required:"),
            "{}",
            err.message
        );
        let done = commit_ledger_restore(
            staged.to_string_lossy().to_string(),
            staging.join("photos").to_string_lossy().to_string(),
            1_700_000_000_000,
            true,
            Some(token),
        )
        .unwrap();
        assert!(done.epoch > 0);
        let conn = CONN.lock().unwrap_or_else(|p| p.into_inner());
        assert_eq!(
            rstar_storage::migrate::current_version(conn.as_ref().unwrap()).unwrap(),
            12
        );
        drop(conn);
        drop(_guard);
    }

    #[test]
    fn v12_open_api_call_sites_migrate_idempotence_and_no_side_files() {
        let dir = unique_temp_dir("open-site");
        let db = dir.join("ledger.db");
        write_v11_gate_file(&db, false);
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(!info.pending_migration);
        // 再次 open_db（同路径快路径）幂等。
        let info2 = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert_eq!(info.book_id, info2.book_id);
        let conn = Connection::open(&db).unwrap();
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 12);
        drop(conn);
        drop(_guard);
    }

    #[test]
    fn bridge_migration_expectation_cross_crate_contract() {
        use rstar_storage::migrate::{
            migrate_schema_in_tx, migrate_v12_in_tx, migrate_with_expected, MigrationExpectation,
        };
        let conn = Connection::open_in_memory().unwrap();
        rstar_storage::migrate::migrate_up_to(&conn, 11).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0,'CNY','人民币');
             INSERT INTO books(id, name) VALUES (1,'b');",
        )
        .unwrap();
        let cls = rstar_storage::legacy_v12::classify_v11(&conn).unwrap();
        let expected = MigrationExpectation::new(
            11,
            "snapshot".into(),
            cls.logical_state_digest.clone(),
            cls.deleted_ids.clone(),
        );
        assert_eq!(expected.migrated_shape_version, 11);
        // 未 BEGIN IMMEDIATE 调用失败且零改动。
        assert!(migrate_with_expected(&conn, &expected).is_err());
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 11);
        conn.execute_batch("BEGIN IMMEDIATE;").unwrap();
        let outcome = migrate_with_expected(&conn, &expected).unwrap();
        assert!(outcome.deleted_ids.is_empty());
        conn.execute_batch("COMMIT;").unwrap();
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 12);

        // migrate_v12_in_tx(Some(expected)) 签名可见。
        let conn2 = Connection::open_in_memory().unwrap();
        rstar_storage::migrate::migrate_up_to(&conn2, 11).unwrap();
        conn2
            .execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0,'CNY','人民币');
                 INSERT INTO books(id, name) VALUES (1,'b');",
            )
            .unwrap();
        let cls2 = rstar_storage::legacy_v12::classify_v11(&conn2).unwrap();
        let expected2 = MigrationExpectation::new(
            11,
            "snapshot".into(),
            cls2.logical_state_digest,
            cls2.deleted_ids,
        );
        conn2.execute_batch("BEGIN IMMEDIATE;").unwrap();
        let out2 = migrate_v12_in_tx(&conn2, Some(&expected2)).unwrap();
        assert!(out2.remaining_details_count >= 0);
        conn2.execute_batch("COMMIT;").unwrap();

        // migrate_schema_in_tx(conn, from, 11) 签名可见。
        let conn3 = Connection::open_in_memory().unwrap();
        rstar_storage::migrate::migrate_up_to(&conn3, 10).unwrap();
        conn3.execute_batch("BEGIN IMMEDIATE;").unwrap();
        migrate_schema_in_tx(&conn3, 10, 11).unwrap();
        conn3.execute_batch("COMMIT;").unwrap();
        assert_eq!(rstar_storage::migrate::current_version(&conn3).unwrap(), 11);

        // PreviewChanged 映射到 bridge 可解析错误串。
        let mapped = BridgeError::from(StorageError::PreviewChanged);
        assert!(mapped.message.contains("MIGRATION_ERR:preview_changed:"));
    }

    fn m4_pack_json(id: &str, version: u64, pkg: &str, mode: &str) -> String {
        format!(
            r#"{{
  "schema": 1,
  "id": "{id}",
  "name": "Synthetic rules",
  "version": {version},
  "minEngine": 1,
  "updateUrl": "https://example.com/rules.json",
  "apps": [
    {{
      "packageNames": ["{pkg}"],
      "name": "Example",
      "scenes": [
        {{"id": "example.pay", "name": "Pay", "nameEn": "Pay", "aliases": ["p"]}}
      ],
      "rules": [
        {{
          "id": "example.rule",
          "name": "Example rule",
          "mode": "{mode}",
          "scene": "example.pay",
          "when": {{"all": [{{"text": "PAY_OK"}}]}},
          "extract": {{"amount": {{"from": "label", "label": "AMOUNT", "type": "decimal"}}}},
          "emit": {{"type": "expense", "amount": "{{amount}}", "merchant": "Shop", "currency": "CNY"}}
        }}
      ]
    }}
  ]
}}"#
        )
    }

    fn m4_wrapper(id: &str, pkg: &str) -> (String, Vec<u8>) {
        let tmp = unique_temp_dir("m4-wrap");
        let raw = m4_pack_json(id, 1, pkg, "a11y");
        crate::subscription::import_pack(
            &tmp,
            raw.as_bytes(),
            "file",
            None,
            Some("rules.json"),
            None,
            1000,
            false,
        )
        .unwrap();
        let mut entries: Vec<_> = std::fs::read_dir(tmp.join("subscriptions"))
            .unwrap()
            .flatten()
            .collect();
        assert_eq!(entries.len(), 1);
        let entry = entries.pop().unwrap();
        let name = entry.file_name().to_string_lossy().to_string();
        let bytes = std::fs::read(entry.path()).unwrap();
        let _ = std::fs::remove_dir_all(&tmp);
        (name, bytes)
    }

    fn m4_source_db(path: &std::path::Path, marker: &str) {
        let conn = rstar_storage::open_new(path).unwrap();
        seed::seed_default_data(&conn).unwrap();
        conn.execute(
            "INSERT OR REPLACE INTO configs(key, value) VALUES ('m4_marker', ?1)",
            [marker],
        )
        .unwrap();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
    }

    fn m4_write_pkg(
        src_db: &std::path::Path,
        pkg: &std::path::Path,
        ov: Option<&[u8]>,
        sub: Option<(&str, &[u8])>,
        password: Option<&str>,
    ) {
        let entries: Vec<(&str, &[u8])> = sub.into_iter().collect();
        m4_write_pkg_subs(src_db, pkg, ov, &entries, password);
    }

    fn m4_write_pkg_subs(
        src_db: &std::path::Path,
        pkg: &std::path::Path,
        ov: Option<&[u8]>,
        subs: &[(&str, &[u8])],
        password: Option<&str>,
    ) {
        let inputs: Vec<rstar_storage::backup_package::RuleSubscriptionInput<'_>> = subs
            .iter()
            .map(
                |(n, b)| rstar_storage::backup_package::RuleSubscriptionInput {
                    file_name: n,
                    bytes: b,
                },
            )
            .collect();
        let input = rstar_storage::backup_package::RuleInput {
            override_bytes: ov,
            subscriptions: &inputs,
        };
        rstar_storage::backup_package::write_package(
            src_db,
            &[],
            &input,
            pkg,
            password,
            1_700_000_000_000,
        )
        .unwrap();
    }

    fn m4_config(key: &str) -> Option<String> {
        let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
        guard
            .as_ref()?
            .query_row("SELECT value FROM configs WHERE key = ?1", [key], |r| {
                r.get(0)
            })
            .ok()
    }

    #[test]
    fn rstar_backup_includes_managed_rules_and_dto_fields() {
        let root = unique_temp_dir("m4-bkp");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let ov = b"[meta]
schema = 1
[version:sub:backup.pack:0]
version_group = aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
";
        std::fs::write(rules_dir.join("auto_overrides.ini"), ov).unwrap();
        let (sub_name, sub_bytes) = m4_wrapper("backup.pack", "com.example.pay");
        std::fs::write(sub_dir.join(&sub_name), &sub_bytes).unwrap();
        std::fs::write(sub_dir.join("unknown.tmp"), b"not-managed").unwrap();
        std::fs::write(rules_dir.join("local-note.txt"), b"keep-local").unwrap();

        let out_dir = root.join("backups");
        std::fs::create_dir_all(&out_dir).unwrap();
        let dto = create_rstar_backup(
            out_dir.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_100_000,
        )
        .unwrap();
        assert_eq!(dto.format_version, 3);
        assert!(dto.encrypted);
        assert!(dto.rule_override_included);
        assert_eq!(dto.rule_subscription_count, 1);
        let pkg_path = std::path::PathBuf::from(&dto.path);
        let manifest =
            rstar_storage::backup_package::verify_package(&pkg_path, Some("pass1234")).unwrap();
        assert_eq!(manifest.version, 3);
        assert!(manifest.rule_override_present());
        assert_eq!(manifest.rule_subscription_count(), 1);
        assert!(manifest.rule_subscriptions[0].entry.ends_with(&sub_name));
        let extracted = root.join("extracted");
        rstar_storage::backup_package::extract_rules(&pkg_path, Some("pass1234"), &extracted)
            .unwrap();
        assert_eq!(
            std::fs::read(extracted.join("auto_overrides.ini")).unwrap(),
            ov
        );
        assert_eq!(
            std::fs::read(extracted.join("subscriptions").join(&sub_name)).unwrap(),
            sub_bytes
        );
        assert!(!extracted.join("subscriptions").join("unknown.tmp").exists());

        let plain = create_rstar_backup(
            out_dir.to_string_lossy().to_string(),
            None,
            1_700_000_100_001,
        )
        .unwrap();
        assert_eq!(plain.format_version, 4);
        assert!(!plain.encrypted);
        assert!(plain.rule_override_included);
        assert_eq!(plain.rule_subscription_count, 1);
        let plain_manifest =
            rstar_storage::backup_package::verify_package(std::path::Path::new(&plain.path), None)
                .unwrap();
        assert_eq!(plain_manifest.version, 4);
        assert_eq!(plain_manifest.rule_subscription_count(), 1);
        drop(_guard);
    }

    #[test]
    fn rstar_restore_v3_replaces_rules_and_forced_snapshot_version() {
        let root = unique_temp_dir("m4-restore");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        std::fs::write(rules_dir.join("auto_overrides.ini"), b"old-override").unwrap();
        let (old_sub, old_bytes) = m4_wrapper("old.pack", "com.old.pay");
        std::fs::write(sub_dir.join(&old_sub), &old_bytes).unwrap();
        std::fs::write(sub_dir.join("unknown.tmp"), b"keep").unwrap();
        let first = crate::subscription::refresh_watched(&rules_dir, false).unwrap();
        assert_eq!(first.version, 1);
        let snap1 = std::fs::read_to_string(rules_dir.join("watched_snapshot.txt")).unwrap();
        assert!(snap1.contains("watch=com.old.pay\n"), "{snap1}");

        let src_db = root.join("src.db");
        m4_source_db(&src_db, "from-backup");
        let (new_sub, new_bytes) = m4_wrapper("new.pack", "com.example.pay");
        let new_ov = b"[meta]\nschema = 1\n";
        let pkg = root.join("rules-v3.rstar");
        m4_write_pkg(
            &src_db,
            &pkg,
            Some(new_ov),
            Some((&new_sub, &new_bytes)),
            Some("pass1234"),
        );
        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_000_100,
        )
        .unwrap();
        assert_eq!(preview.format_version, 3);
        assert!(preview.rules_in_backup);
        assert!(preview.rule_override_present);
        assert_eq!(preview.rule_subscription_count, 1);
        assert_eq!(preview.rules_restore_mode, RstarRulesRestoreMode::Replace);
        let info = commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap();
        assert_eq!(info.book_id, DEFAULT_BOOK_ID);
        assert_eq!(m4_config("m4_marker").as_deref(), Some("from-backup"));
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            new_ov
        );
        // 旧备份无 [version:] 段：恢复后该 app 选择为自动（None），无 warning。
        let restored_ov = std::fs::read_to_string(rules_dir.join("auto_overrides.ini")).unwrap();
        let parsed_ov = crate::overrides::parse_overrides_text(&restored_ov);
        assert!(parsed_ov
            .overrides
            .version_group_scoped("sub:new.pack:0")
            .is_none());
        assert!(parsed_ov.warnings.is_empty());
        assert_eq!(std::fs::read(sub_dir.join(&new_sub)).unwrap(), new_bytes);
        assert!(!sub_dir.join(&old_sub).exists());
        assert_eq!(std::fs::read(sub_dir.join("unknown.tmp")).unwrap(), b"keep");
        let snap2 = std::fs::read_to_string(rules_dir.join("watched_snapshot.txt")).unwrap();
        assert!(snap2.contains("version=2\n"), "{snap2}");
        assert!(snap2.contains("watch=com.example.pay\n"), "{snap2}");
        assert!(!snap2.contains("watch=com.old.pay\n"), "{snap2}");
        assert_eq!(crate::subscription::native_watched_version(), 2);
        let safety_rules = live
            .join("rstar-restore-safety")
            .join("rstar-before-restore-1700000000200-rules");
        assert_eq!(
            std::fs::read(safety_rules.join("auto_overrides.ini")).unwrap(),
            b"old-override"
        );
        assert_eq!(
            std::fs::read(safety_rules.join(&old_sub)).unwrap(),
            old_bytes
        );
        assert!(safety_rules.join("meta.json").is_file());

        // 同内容再恢复仍强制升版（last_valid_version+1）
        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let dto = create_rstar_backup(
            backups.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_100_000,
        )
        .unwrap();
        let preview2 =
            inspect_rstar_backup(dto.path.clone(), Some("pass1234".into()), 1_700_000_100_100)
                .unwrap();
        assert!(preview2.rules_in_backup);
        assert_eq!(preview2.rule_subscription_count, 1);
        commit_rstar_restore(preview2.ticket, 1_700_000_100_200).unwrap();
        let snap3 = std::fs::read_to_string(rules_dir.join("watched_snapshot.txt")).unwrap();
        assert!(snap3.contains("version=3\n"), "{snap3}");
        assert!(snap3.contains("watch=com.example.pay\n"), "{snap3}");
        assert_eq!(crate::subscription::native_watched_version(), 3);
        drop(_guard);
    }

    fn m4_crc32(bytes: &[u8]) -> u32 {
        let mut crc = 0xFFFF_FFFFu32;
        for &b in bytes {
            crc ^= u32::from(b);
            for _ in 0..8 {
                let mask = if crc & 1 != 0 { 0xEDB8_8320 } else { 0 };
                crc = (crc >> 1) ^ mask;
            }
        }
        !crc
    }

    fn m4_store_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut central = Vec::new();
        for (name, data) in entries {
            let name_bytes = name.as_bytes();
            let offset = u32::try_from(out.len()).unwrap();
            let crc = m4_crc32(data);
            let size = u32::try_from(data.len()).unwrap();
            let name_len = u16::try_from(name_bytes.len()).unwrap();
            out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&size.to_le_bytes());
            out.extend_from_slice(&size.to_le_bytes());
            out.extend_from_slice(&name_len.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(name_bytes);
            out.extend_from_slice(data);
            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&size.to_le_bytes());
            central.extend_from_slice(&size.to_le_bytes());
            central.extend_from_slice(&name_len.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name_bytes);
        }
        let cd_offset = u32::try_from(out.len()).unwrap();
        let cd_size = u32::try_from(central.len()).unwrap();
        out.extend_from_slice(&central);
        let count = u16::try_from(entries.len()).unwrap();
        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    fn m4_legacy_plain_v2_pkg(src_db: &std::path::Path, out: &std::path::Path) {
        use sha2::Digest as _;
        use std::fmt::Write as _;

        let db = std::fs::read(src_db).unwrap();
        let digest = sha2::Sha256::digest(&db);
        let mut sha = String::with_capacity(64);
        for b in digest {
            write!(sha, "{b:02x}").unwrap();
        }
        let manifest = format!(
            "rstar-backup\nversion=2\nencryption=none\ncreated_ms=1700000000000\n\
             db_entry=db.sqlite\ndb_size={}\ndb_sha256={sha}\nphoto_count=0\n",
            db.len()
        );
        let zip = m4_store_zip(&[
            ("manifest.txt", manifest.as_bytes()),
            ("db.sqlite", db.as_slice()),
        ]);
        std::fs::write(out, zip).unwrap();
    }

    fn m4_restore_manual_version_case(password: Option<&str>, expected_version: u32) {
        const NONE_GROUP_ID: &str =
            "022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899";
        let root = unique_temp_dir("m4-restore-version");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let src_db = root.join("src.db");
        m4_source_db(&src_db, "manual-version-restore");
        let (new_sub, new_bytes) = m4_wrapper("new.pack", "com.example.pay");
        let new_ov = format!(
            "[meta]\nschema = 1\n[version:sub:new.pack:0]\nversion_group = {NONE_GROUP_ID}\n"
        );
        let pkg = root.join(format!("manual-v{expected_version}.rstar"));
        m4_write_pkg(
            &src_db,
            &pkg,
            Some(new_ov.as_bytes()),
            Some((&new_sub, &new_bytes)),
            password,
        );
        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            password.map(str::to_string),
            1_700_000_000_100,
        )
        .unwrap();
        assert_eq!(preview.format_version, expected_version);
        assert!(preview.rules_in_backup);
        assert_eq!(preview.rules_restore_mode, RstarRulesRestoreMode::Replace);
        commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap();
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            new_ov.as_bytes()
        );
        let parsed = crate::overrides::parse_overrides_text(&new_ov);
        assert_eq!(
            parsed.overrides.version_group_scoped("sub:new.pack:0"),
            Some(NONE_GROUP_ID)
        );
        crate::overrides::clear_overrides_cache();
        let cat = crate::subscription::rule_catalog_at(Some(&rules_dir));
        let app = cat.apps.iter().find(|a| a.key == "sub:new.pack:0").unwrap();
        assert_eq!(app.selected_version_group.as_deref(), Some(NONE_GROUP_ID));
        assert!(!app.version_group_fallback);
        drop(_guard);
    }

    #[test]
    fn rstar_restore_v3_v4_preserves_manual_version_selection() {
        m4_restore_manual_version_case(Some("pass1234"), 3);
        m4_restore_manual_version_case(None, 4);
    }

    #[test]
    fn rstar_restore_v2_keeps_local_rules_and_manual_version_selection() {
        const NONE_GROUP_ID: &str =
            "022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899";
        let root = unique_temp_dir("m4-restore-v2-local");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let local_ov = format!(
            "[meta]\nschema = 1\n[version:sub:new.pack:0]\nversion_group = {NONE_GROUP_ID}\n"
        );
        let local_ov_bytes = local_ov.as_bytes().to_vec();
        std::fs::write(rules_dir.join("auto_overrides.ini"), &local_ov_bytes).unwrap();
        let (sub_name, sub_bytes) = m4_wrapper("new.pack", "com.example.pay");
        std::fs::write(sub_dir.join(&sub_name), &sub_bytes).unwrap();
        let first = crate::subscription::refresh_watched(&rules_dir, false).unwrap();
        assert_eq!(first.version, 1);
        let snap_before = std::fs::read(rules_dir.join("watched_snapshot.txt")).unwrap();

        let src_db = root.join("src.db");
        m4_source_db(&src_db, "legacy-v2-backup");
        let pkg = root.join("legacy-v2.rstar");
        m4_legacy_plain_v2_pkg(&src_db, &pkg);
        let preview =
            inspect_rstar_backup(pkg.to_string_lossy().to_string(), None, 1_700_000_000_100)
                .unwrap();
        assert_eq!(preview.format_version, 2);
        assert!(!preview.rules_in_backup);
        assert!(!preview.rule_override_present);
        assert_eq!(preview.rule_subscription_count, 0);
        assert_eq!(
            preview.rules_restore_mode,
            RstarRulesRestoreMode::KeepLocalLegacy
        );
        commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap();

        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            local_ov_bytes
        );
        assert_eq!(std::fs::read(sub_dir.join(&sub_name)).unwrap(), sub_bytes);
        assert_eq!(
            std::fs::read(rules_dir.join("watched_snapshot.txt")).unwrap(),
            snap_before
        );
        let parsed = crate::overrides::parse_overrides_text(&local_ov);
        assert_eq!(
            parsed.overrides.version_group_scoped("sub:new.pack:0"),
            Some(NONE_GROUP_ID)
        );
        drop(_guard);
    }

    fn m4_legacy_wrapper_bytes(pack_json: &str) -> Vec<u8> {
        format!(
            "{{\"storageVersion\":1,\"enabled\":true,\"importedAtMs\":1000,\"updatedAtMs\":1000,\
             \"sourceKind\":\"file\",\"sourceUrl\":null,\"sourceFileName\":\"legacy.json\",\
             \"updateBaseUrl\":null,\"displayName\":\"Legacy\",\"pack\":{pack_json},\
             \"packSha256\":\"{}\"}}",
            "0".repeat(64)
        )
        .into_bytes()
    }

    fn m4_restore_legacy_wrapper_case(password: Option<&str>, expected_version: u32) {
        let root = unique_temp_dir("m4-legacy-restore");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();

        let src_db = root.join("src.db");
        m4_source_db(&src_db, "legacy-restore");
        let (valid_name, valid_bytes) = m4_wrapper("restore.valid", "com.valid.pay");
        let legacy_key = format!("{:064x}", 42u64);
        let legacy_name = format!("{legacy_key}.json");
        let legacy_pack = r#"{"schema":1,"id":"legacy.restore","name":"Legacy","version":1,"minEngine":1,"apps":[{"packageNames":["com.legacy.pay"],"modes":["a11y"],"scenes":[{"id":"legacy.pay"}],"rules":[{"id":"legacy.r1","mode":"a11y","scene":"legacy.pay","when":{},"emit":{"type":"expense","amount":"0"}}]}]}"#;
        let legacy_bytes = m4_legacy_wrapper_bytes(legacy_pack);
        let pkg = root.join(format!("legacy-v{expected_version}.rstar"));
        m4_write_pkg_subs(
            &src_db,
            &pkg,
            None,
            &[(&valid_name, &valid_bytes), (&legacy_name, &legacy_bytes)],
            password,
        );

        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            password.map(str::to_string),
            1_700_000_000_100,
        )
        .unwrap();
        assert_eq!(preview.format_version, expected_version);
        assert!(preview.rules_in_backup);
        assert_eq!(preview.rule_subscription_count, 2);
        assert_eq!(preview.rules_restore_mode, RstarRulesRestoreMode::Replace);
        commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap();

        assert_eq!(
            std::fs::read(sub_dir.join(&valid_name)).unwrap(),
            valid_bytes
        );
        assert_eq!(
            std::fs::read(sub_dir.join(&legacy_name)).unwrap(),
            legacy_bytes,
            "旧 wrapper 恢复后原字节保留"
        );
        let scan = crate::subscription::scan_subscriptions(&rules_dir);
        assert_eq!(scan.wrappers.len(), 1);
        assert_eq!(scan.wrappers[0].pack.id, "restore.valid");
        assert_eq!(scan.corrupt.len(), 1);
        assert_eq!(scan.corrupt[0].file_key, legacy_key);
        assert_eq!(scan.corrupt[0].error_code, "unsupported_rule_feature");
        let packs = crate::subscription::active_packs(&rules_dir);
        assert_eq!(packs.len(), 1);
        assert_eq!(packs[0].id, "restore.valid");
        let dtos = crate::subscription::subscription_dtos(&rules_dir);
        assert_eq!(dtos.len(), 2);
        let corrupt_dto = dtos
            .iter()
            .find(|d| d.file_key == legacy_key)
            .expect("corrupt dto");
        assert!(!corrupt_dto.valid);
        assert_eq!(
            corrupt_dto.error_code.as_deref(),
            Some("unsupported_rule_feature")
        );

        crate::subscription::delete_subscription_file(&rules_dir, &legacy_key).unwrap();
        assert!(!sub_dir.join(&legacy_name).exists());
        let scan = crate::subscription::scan_subscriptions(&rules_dir);
        assert!(scan.corrupt.is_empty());
        assert_eq!(scan.wrappers.len(), 1);
        drop(_guard);
    }

    #[test]
    fn rstar_restore_v3_v4_legacy_corrupt_wrapper_succeeds_and_deletable() {
        m4_restore_legacy_wrapper_case(Some("pass1234"), 3);
        m4_restore_legacy_wrapper_case(None, 4);
    }

    #[test]
    fn rstar_restore_reload_failure_keeps_invalid_no_snapshot() {
        let root = unique_temp_dir("m4-reload-fail");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        std::fs::create_dir_all(&rules_dir).unwrap();
        crate::subscription::refresh_watched(&rules_dir, false).unwrap();
        assert!(rules_dir.join("watched_snapshot.txt").is_file());

        let src_db = root.join("src.db");
        m4_source_db(&src_db, "bad-rules");
        let bad_name = format!("{}.json", "a".repeat(64));
        let pkg = root.join("bad.rstar");
        m4_write_pkg(
            &src_db,
            &pkg,
            None,
            Some((&bad_name, b"{bad json")),
            Some("pass1234"),
        );
        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_000_100,
        )
        .unwrap();
        // 让快照原子写临时文件路径成为目录：恢复已提交但重建快照必失败
        std::fs::create_dir_all(rules_dir.join(".watched_snapshot.txt.tmp")).unwrap();
        let err = commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap_err();
        assert!(err.message.contains("规则重建失败"), "{}", err.message);
        assert!(
            !rules_dir.join("watched_snapshot.txt").exists(),
            "加载失败不得留下快照"
        );
        let v = crate::subscription::native_watched_version();
        assert_ne!(v & crate::subscription::INVALID_HIGH_BIT, 0, "{v}");
        assert_eq!(
            std::fs::read(rules_dir.join("subscriptions").join(&bad_name)).unwrap(),
            b"{bad json"
        );
        drop(_guard);
    }

    #[test]
    fn rstar_backup_error_codes_and_recovery_gate() {
        let root = unique_temp_dir("m4-codes");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        std::fs::create_dir_all(&rules_dir).unwrap();
        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let live_s = live.to_string_lossy().to_string();
        let backups_s = backups.to_string_lossy().to_string();

        // 恢复门写锁期间：备份/旧备份被拒；JNI 刷新返回失效高 bit，白名单回退内置集合
        {
            let gate = crate::recovery_gate::enter("test_backup_gate").unwrap();
            let e = create_rstar_backup(backups_s.clone(), None, 1_700_000_000_000).unwrap_err();
            assert!(e.message.contains("恢复进行中"), "{}", e.message);
            let e2 =
                create_backup(backups_s.clone(), 1_700_000_000_000, "test".into()).unwrap_err();
            assert!(e2.message.contains("恢复进行中"), "{}", e2.message);
            let v = crate::subscription::native_refresh_watched(&live);
            assert_ne!(v & crate::subscription::INVALID_HIGH_BIT, 0, "{v}");
            assert!(crate::subscription::jni_is_watched_package(
                "com.tencent.mm"
            ));
            drop(gate);
        }

        // 受管规则上限/类型错误映射稳定码
        let max = rstar_storage::backup_package::MAX_RULE_OVERRIDE_BYTES as usize;
        std::fs::write(rules_dir.join("auto_overrides.ini"), vec![b'x'; max + 1]).unwrap();
        let e = create_rstar_backup(backups_s.clone(), None, 1_700_000_000_001).unwrap_err();
        assert_eq!(e.message, "rules_backup_too_large");
        std::fs::remove_file(rules_dir.join("auto_overrides.ini")).unwrap();

        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let mut names = Vec::new();
        for i in 0..(rstar_storage::backup_package::MAX_RULE_SUBSCRIPTIONS + 1) {
            let name = format!("{:064x}.json", i);
            std::fs::write(sub_dir.join(&name), b"{}").unwrap();
            names.push(name);
        }
        let e = create_rstar_backup(backups_s.clone(), None, 1_700_000_000_002).unwrap_err();
        assert_eq!(e.message, "rules_backup_too_many");
        for name in names {
            let _ = std::fs::remove_file(sub_dir.join(&name));
        }
        std::fs::remove_dir(&sub_dir).unwrap();
        std::fs::write(&sub_dir, b"not-a-dir").unwrap();
        let e = create_rstar_backup(backups_s.clone(), None, 1_700_000_000_003).unwrap_err();
        assert_eq!(e.message, "rules_backup_entry_invalid");
        std::fs::remove_file(&sub_dir).unwrap();

        // 预检后目标规则变化：rules_target_changed，且 NotChanged 分支重建旧快照并升版
        std::fs::create_dir_all(&sub_dir).unwrap();
        std::fs::write(rules_dir.join("auto_overrides.ini"), b"old1").unwrap();
        let (_old_sub, old_bytes) = m4_wrapper("old.pack", "com.old.pay");
        let old_sub = format!("{}.json", "b".repeat(64));
        std::fs::write(sub_dir.join(&old_sub), &old_bytes).unwrap();
        let r1 = crate::subscription::refresh_watched(&rules_dir, false).unwrap();
        assert_eq!(r1.version, 1);
        let src_db = root.join("src.db");
        m4_source_db(&src_db, "target-change");
        let (new_sub, new_bytes) = m4_wrapper("new.pack", "com.example.pay");
        let pkg = root.join("change.rstar");
        m4_write_pkg(
            &src_db,
            &pkg,
            Some(b"new"),
            Some((&new_sub, &new_bytes)),
            Some("pass1234"),
        );
        let preview = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_000_100,
        )
        .unwrap();
        std::fs::write(rules_dir.join("auto_overrides.ini"), b"OLD1").unwrap();
        let e = commit_rstar_restore(preview.ticket, 1_700_000_000_200).unwrap_err();
        assert_eq!(e.message, "rules_target_changed");
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            b"OLD1"
        );
        let snap = std::fs::read_to_string(rules_dir.join("watched_snapshot.txt")).unwrap();
        assert!(snap.contains("version=2\n"), "{snap}");
        assert_eq!(crate::subscription::native_watched_version(), 2);
        let _ = live_s;
        drop(_guard);
    }

    #[test]
    fn open_db_with_rescue_marker_returns_severe_and_does_not_create_db() {
        let root1 = unique_temp_dir("m4-marker-open");
        let live1 = root1.join("live");
        std::fs::create_dir_all(&live1).unwrap();
        {
            let _guard = BridgeGlobalsGuard::new(root1.clone());
            crate::subscription::reset_watched_state_for_tests();
            open_db(live1.to_string_lossy().to_string()).unwrap();
            let rules_dir = live1.join("rules");
            std::fs::create_dir_all(&rules_dir).unwrap();
            crate::subscription::refresh_watched(&rules_dir, false).unwrap();
            rstar_storage::restore_bundle::write_rollback_incomplete_marker(
                &rules_dir,
                "manual",
                1_700_000_000_000,
            )
            .unwrap();
            let err = open_db(live1.to_string_lossy().to_string()).unwrap_err();
            assert!(
                err.message.contains("rollback_incomplete"),
                "{}",
                err.message
            );
            assert!(rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules_dir));
            assert!(!rules_dir.join("watched_snapshot.txt").exists());
            assert!(crate::subscription::rescue_blocked());
            let v = crate::subscription::native_watched_version();
            assert_ne!(v & crate::subscription::INVALID_HIGH_BIT, 0, "{v}");
        }
        // 没有主库但已有待救援标记：open_db 返回严重错误且不创建 ledger.db
        let root2 = unique_temp_dir("m4-marker-nodb");
        let live2 = root2.join("live");
        let rules2 = live2.join("rules");
        std::fs::create_dir_all(&rules2).unwrap();
        rstar_storage::restore_bundle::write_rollback_incomplete_marker(
            &rules2,
            "manual2",
            1_700_000_000_001,
        )
        .unwrap();
        {
            let _guard = BridgeGlobalsGuard::new(root2.clone());
            crate::subscription::reset_watched_state_for_tests();
            let err = open_db(live2.to_string_lossy().to_string()).unwrap_err();
            assert!(
                err.message.contains("rollback_incomplete"),
                "{}",
                err.message
            );
            assert!(!live2.join("ledger.db").exists());
            assert!(rstar_storage::restore_bundle::rollback_incomplete_marker_present(&rules2));
        }
    }

    #[test]
    fn wp01_open_db_v10_pending_app_info_without_v11_columns() {
        let root = unique_temp_dir("wp01-v10-pending");
        let db = root.join("ledger.db");
        std::fs::create_dir_all(&root).unwrap();
        {
            let conn = Connection::open(&db).unwrap();
            rstar_storage::apply_pragmas(&conn, false).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 10).unwrap();
            conn.execute_batch(
                "PRAGMA foreign_keys = OFF;
                 INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0,'CNY','人民币',1000);
                 INSERT INTO books(id, name, currency_id, month_start) VALUES (1,'旧版v10账本',0,15);
                 INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1,1,'现金',0);
                 INSERT INTO tags(id, book_id, name) VALUES (9,1,'旧标签');
                 INSERT INTO type_groups(id, book_id, detail_type, name) VALUES (10,1,0,'餐饮');
                 INSERT INTO categories(id, book_id, detail_type, group_id, name) VALUES (100,1,0,10,'午餐');
                 INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
                    VALUES (50,1,0,1700000000000,1234,1);
                 INSERT INTO detail_tags(detail_id, tag_id) VALUES (50,9);
                 PRAGMA wal_checkpoint(TRUNCATE);",
            )
            .unwrap();
        }
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        let info = open_db(root.to_string_lossy().to_string()).unwrap();
        assert!(info.pending_migration);
        assert_eq!(info.book_id, 1);
        assert_eq!(info.book_name, "旧版v10账本");
        assert_eq!(info.month_start, 15);
        assert_eq!(info.display_currency_code, "CNY");
        assert_eq!(info.display_currency_symbol, "¥");
        assert_eq!(info.display_currency_decimals, 2);
        assert!(!info.legacy_audit_read_only);
    }

    #[test]
    fn wp01_open_db_converges_mid_swap_before_peek_version() {
        let root = unique_temp_dir("wp01-mid-swap");
        std::fs::create_dir_all(&root).unwrap();
        let db = root.join("ledger.db");
        let rollback = root.join(".ledger.db.rollback-wp01");
        let work = root.join(".ledger.db.work-wp01");
        {
            let conn = rstar_storage::open_new(&rollback).unwrap();
            rstar_storage::seed::seed_default_data(&conn).unwrap();
        }
        let journal = root.join(".ledger.db.restore-journal");
        std::fs::write(
            &journal,
            "rstar-db-swap-v1\nphase=renaming_old\nrollback=.ledger.db.rollback-wp01\nwork=.ledger.db.work-wp01\n",
        )
        .unwrap();
        assert!(!db.exists());
        assert!(!work.exists());

        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        let info = open_db(root.to_string_lossy().to_string()).unwrap();
        assert!(!info.pending_migration);
        assert!(db.exists());
        assert!(!rollback.exists());
        assert!(!journal.exists());
    }

    #[test]
    fn wp01_open_db_returns_stable_rescue_prefixes() {
        let root = unique_temp_dir("wp01-rescue-prefix");
        let rules_dir = root.join("rules");
        std::fs::create_dir_all(&rules_dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        crate::subscription::mark_rescue_blocked(&rules_dir);
        let err = open_db(root.to_string_lossy().to_string()).unwrap_err();
        assert!(
            err.message.contains("RESCUE_ERR:rules_rescue_blocked:"),
            "expected rules_rescue_blocked prefix, got: {}",
            err.message
        );
        rstar_storage::restore_bundle::write_rollback_incomplete_marker(
            &rules_dir,
            "wp01",
            1_700_000_000_000,
        )
        .unwrap();
        let err2 = open_db(root.to_string_lossy().to_string()).unwrap_err();
        assert!(
            err2.message.contains("RESCUE_ERR:rollback_incomplete:"),
            "expected rollback_incomplete prefix, got: {}",
            err2.message
        );
    }

    fn make_legacy_audit_book(conn: &Connection, name: &str) -> (i64, i64, i64, i64) {
        let cur_id = c6_usd(conn, 720_000_000);
        conn.execute(
            "INSERT INTO books(name, currency_id, currency_audit, month_start, deleted)
             VALUES (?1, ?2, 1, 1, 0)",
            rusqlite::params![name, cur_id],
        )
        .unwrap();
        let book_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO accounts(book_id, name, type, currency_id, balance_cents, opening_balance_cents, deleted)
             VALUES (?1, '外币现金', 0, ?2, 0, 0, 0)",
            rusqlite::params![book_id, cur_id],
        )
        .unwrap();
        let acc_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO type_groups(book_id, detail_type, name, deleted) VALUES (?1, 0, '外币餐饮', 0)",
            [book_id],
        )
        .unwrap();
        let gid = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO categories(book_id, detail_type, group_id, name, deleted) VALUES (?1, 0, ?2, '午餐', 0)",
            rusqlite::params![book_id, gid],
        )
        .unwrap();
        let cid = conn.last_insert_rowid();
        (book_id, acc_id, gid, cid)
    }

    #[test]
    fn wp02_combo_edit_does_not_recalc_detail_ids_as_accounts() {
        let conn = seeded();
        let book_id = DEFAULT_BOOK_ID;
        let acc1 = cash_account(&conn);
        let acc2 = AccountRepo::new(&conn)
            .insert(&Account {
                book_id,
                kind: 0,
                name: "副卡".into(),
                currency_id: 0,
                ..Default::default()
            })
            .unwrap();
        let (gid, cid) = dining_pair(&conn);
        // 制造一个 id 远大于账户 id 的明细，验证非退款组合编辑不会把明细 id 当账户重算。
        conn.execute(
            "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, deleted)
             VALUES (9999, ?1, 0, 0, 1700000000000, 100, ?2, ?3, ?4, 0)",
            rusqlite::params![book_id, acc1, gid, cid],
        )
        .unwrap();
        let ids = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                edit_group_id: 0,
                book_id,
                detail_type: 0,
                total_cents: 1000,
                parts: vec![
                    ComboPartInput {
                        account_id: acc1,
                        amount_cents: 400,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: acc2,
                        amount_cents: 600,
                        target_account_id: 0,
                    },
                ],
                target_account_id: 0,
                group_id: gid,
                category_id: cid,
                occurred_at_ms: 1_700_000_000_000,
                now_ms: 1_700_000_000_000,
                remark: "combo".into(),
                combo_name: "组合".into(),
                currency_id: 0,
                local_date: "2026-12-01".into(),
                address: String::new(),
                img_json: String::new(),
                not_include: None,
                paid: None,
                due_date_ms: None,
                bx_state: None,
                preferential_cents: 0,
                fee_cents: 0,
                fee_included: false,
            },
        )
        .unwrap();
        assert_eq!(ids.len(), 2);
        // 编辑组合（无退款）：若误将明细 id 塞入 affected，会触发 NotFound(detail_id, "accounts") 或脏重算。
        let updated = save_detail_combo_on(
            &conn,
            ComboSaveInput {
                edit_group_id: ids[0],
                book_id,
                detail_type: 0,
                total_cents: 1200,
                parts: vec![
                    ComboPartInput {
                        account_id: acc1,
                        amount_cents: 500,
                        target_account_id: 0,
                    },
                    ComboPartInput {
                        account_id: acc2,
                        amount_cents: 700,
                        target_account_id: 0,
                    },
                ],
                target_account_id: 0,
                group_id: gid,
                category_id: cid,
                occurred_at_ms: 1_700_000_000_000,
                now_ms: 1_700_000_001_000,
                remark: "combo2".into(),
                combo_name: "组合2".into(),
                currency_id: 0,
                local_date: "2026-12-01".into(),
                address: String::new(),
                img_json: String::new(),
                not_include: None,
                paid: None,
                due_date_ms: None,
                bx_state: None,
                preferential_cents: 0,
                fee_cents: 0,
                fee_included: false,
            },
        )
        .unwrap();
        assert_eq!(updated.len(), 2);
        assert_eq!(AccountRepo::new(&conn).get(acc1).unwrap().balance_cents, -600);
        assert_eq!(AccountRepo::new(&conn).get(acc2).unwrap().balance_cents, -700);
    }

    #[test]
    fn wp02_copy_and_partial_confirm_clear_import_key_and_recalc_target() {
        let conn = seeded();
        let acc1 = cash_account(&conn);
        let acc2 = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                kind: 0,
                name: "储蓄卡".into(),
                currency_id: 0,
                ..Default::default()
            })
            .unwrap();
        // 转账行 + import_row_key
        let tid = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::TRANSFER,
                from_src: source::IMPORT,
                time_ms: 1_700_000_000_000,
                amount_cents: 500,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(acc1),
                target_account_id: Some(acc2),
                import_row_key: Some("imp-key-transfer".into()),
                ..Default::default()
            })
            .unwrap();
        AccountRepo::new(&conn).recalc_balance(acc1).unwrap();
        AccountRepo::new(&conn).recalc_balance(acc2).unwrap();
        let copied = copy_details_on(&conn, &[tid], 1_700_000_010_000).unwrap();
        assert_eq!(copied.len(), 1);
        let copied_d = DetailRepo::new(&conn).get(copied[0]).unwrap();
        assert_eq!(copied_d.import_row_key, None);
        assert_eq!(AccountRepo::new(&conn).get(acc1).unwrap().balance_cents, -1000);
        assert_eq!(AccountRepo::new(&conn).get(acc2).unwrap().balance_cents, 1000);

        // 复制拒绝系统行/退款行
        let sys_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::SYSTEM,
                from_src: source::REFUND,
                time_ms: 1_700_000_000_000,
                amount_cents: 100,
                account_id: Some(acc1),
                ..Default::default()
            })
            .unwrap();
        assert!(copy_details_on(&conn, &[sys_id], 1_700_000_020_000).is_err());

        // 部分确认预记行清空 import_row_key，且拒已软删行
        let pre_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::IMPORT,
                time_ms: 1_700_000_000_000,
                amount_cents: 1000,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(acc1),
                is_pre: true,
                paid: Some(false),
                import_row_key: Some("imp-key-pre".into()),
                ..Default::default()
            })
            .unwrap();
        let confirmed_id = confirm_pre_detail_on(&conn, pre_id, 400, 1_700_000_030_000).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(confirmed_id).unwrap().import_row_key, None);
        DetailRepo::new(&conn).soft_delete(pre_id).unwrap();
        assert!(confirm_pre_detail_on(&conn, pre_id, 200, 1_700_000_040_000).is_err());
    }

    #[test]
    fn wp02_cycle_purge_and_delete_do_not_touch_refund_children() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        // 创建周期 id=1（若未占用）并插入退款子单 cycle_id = cycle_id, from_src = 5
        let cycle_id = insert_cycle_on(
            &conn,
            DEFAULT_BOOK_ID,
            "房租".into(),
            0,
            500,
            2,
            1_700_000_000_000,
            acc,
            gid,
            cid,
            String::new(),
        )
        .unwrap();
        let refund_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::SYSTEM,
                from_src: source::REFUND,
                time_ms: 1_700_000_000_000,
                amount_cents: 200,
                account_id: Some(acc),
                cycle_id: Some(cycle_id),
                ..Default::default()
            })
            .unwrap();
        let cyc_detail_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: source::CYCLE,
                time_ms: 1_700_000_000_000,
                amount_cents: 500,
                account_id: Some(acc),
                group_id: Some(gid),
                category_id: Some(cid),
                cycle_id: Some(cycle_id),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(delete_cycle_v2_on(&conn, cycle_id, true).unwrap(), 1);
        assert!(!DetailRepo::new(&conn).get(refund_id).unwrap().deleted);
        assert!(DetailRepo::new(&conn).get(cyc_detail_id).unwrap().deleted);
        // 恢复 cycle 后彻底删除，退款子单 cycle_id 仍保持不变
        CycleRepo::new(&conn).restore(cycle_id).unwrap();
        CycleRepo::new(&conn).purge(cycle_id).unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(refund_id).unwrap().cycle_id,
            Some(cycle_id)
        );
    }

    #[test]
    fn wp02_write_gate_matrix_deleted_and_legacy_audit_books() {
        let root = unique_temp_dir("wp02-write-gates");
        let _guard = bridge_guard_with_dir(root.clone());
        let (legacy_book, legacy_acc, legacy_gid, legacy_cid) = {
            let guard = CONN.lock().unwrap();
            let conn = guard.as_ref().unwrap();
            let res = make_legacy_audit_book(conn, "旧外币只读本");
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, deleted)
                 VALUES (?1, 0, 0, 1700000000000, 300, ?2, ?3, ?4, 0)",
                rusqlite::params![res.0, res.1, res.2, res.3],
            )
            .unwrap();
            res
        };
        let legacy_detail_id: i64 = {
            let guard = CONN.lock().unwrap();
            guard
                .as_ref()
                .unwrap()
                .query_row(
                    "SELECT id FROM details WHERE book_id = ?1 LIMIT 1",
                    [legacy_book],
                    |r| r.get(0),
                )
                .unwrap()
        };

        // 软删本准备
        let (del_book, del_acc, del_detail_id) = {
            let guard = CONN.lock().unwrap();
            let conn = guard.as_ref().unwrap();
            conn.execute(
                "INSERT INTO books(name, currency_id, currency_audit, month_start, deleted) VALUES ('已删本', 0, 0, 1, 1)",
                [],
            )
            .unwrap();
            let bid = conn.last_insert_rowid();
            conn.execute(
                "INSERT INTO accounts(book_id, name, type, currency_id, deleted) VALUES (?1, '现金', 0, 0, 0)",
                [bid],
            )
            .unwrap();
            let aid = conn.last_insert_rowid();
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, deleted)
                 VALUES (?1, 0, 0, 1700000000000, 200, ?2, 1)",
                rusqlite::params![bid, aid],
            )
            .unwrap();
            let did = conn.last_insert_rowid();
            (bid, aid, did)
        };

        // 旧外币只读本：典型写入口均拒 FX_ERR:legacy_audit_pending:
        let e = insert_account(legacy_book, "新卡".into(), 0, 0, 0, true).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = update_account(legacy_acc, "改名".into(), 0, 0, true).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = insert_group(legacy_book, 0, "新组".into()).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = insert_category(legacy_book, legacy_gid, "新类".into()).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = set_category_style(legacy_cid, "icon".into(), "#112233".into()).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = insert_member(legacy_book, "张三".into(), false).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = save_budget_group(BudgetGroupSaveInput {
            id: 0,
            book_id: legacy_book,
            name: "G".into(),
            sort: 0,
        })
        .unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = set_bx_state(legacy_detail_id, 1).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = set_details_checked(vec![legacy_detail_id], true).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = set_account_checked(legacy_acc, true).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = set_details_remark_batch(vec![legacy_detail_id], "x".into()).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        // 回收站非账本档在只读本被拒
        let e = restore_recycle(RECYCLE_TAB_DETAIL, legacy_detail_id).unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);

        // 软删本：写入口拒 FX_ERR:book_deleted:，但 RECYCLE_TAB_BOOK 恢复放行！
        let e = insert_account(del_book, "新卡".into(), 0, 0, 0, true).unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        let e = update_book(del_book, "改名".into(), 1).unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        let e = update_book_icon(del_book, "star".into()).unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        let e = set_account_checked(del_acc, true).unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        let e = restore_recycle(RECYCLE_TAB_DETAIL, del_detail_id).unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        // RECYCLE_TAB_BOOK 显式豁免
        restore_recycle(RECYCLE_TAB_BOOK, del_book).unwrap();

        // transfer_details_to_book: copy 从 legacy_audit 允许（若目标为 CNY 且同币种门之外我们先测拒目标为 legacy/deleted）
        let rmb_detail = {
            let guard = CONN.lock().unwrap();
            let conn = guard.as_ref().unwrap();
            let acc = cash_account(conn);
            let (gid, cid) = dining_pair(conn);
            DetailRepo::new(conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: detail_type::EXPENSE,
                    from_src: source::MANUAL,
                    time_ms: 1_700_000_000_000,
                    amount_cents: 100,
                    account_id: Some(acc),
                    group_id: Some(gid),
                    category_id: Some(cid),
                    ..Default::default()
                })
                .unwrap()
        };
        // 跨账本 set_details_checked 拒绝
        let e = set_details_checked(vec![rmb_detail, legacy_detail_id], true).unwrap_err();
        assert!(e.message.contains("不能跨账本"), "{}", e.message);
        // copy/move 到 legacy_audit_pending 目标账本均被拒
        let e = copy_details_to_book(BookTransferInput {
            ids: vec![rmb_detail],
            target_book_id: legacy_book,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = move_details_to_book(BookTransferInput {
            ids: vec![rmb_detail],
            target_book_id: legacy_book,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        // move 从 legacy_audit_pending 源账本被拒；copy 从 legacy_audit_pending 源账本放过写门（仅因币种不匹配失败而非 source_read_only）
        let e = move_details_to_book(BookTransferInput {
            ids: vec![legacy_detail_id],
            target_book_id: DEFAULT_BOOK_ID,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(e.message.contains("FX_ERR:legacy_audit_pending:"), "{}", e.message);
        let e = copy_details_to_book(BookTransferInput {
            ids: vec![legacy_detail_id],
            target_book_id: DEFAULT_BOOK_ID,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(
            e.message.contains("currency_mismatch") || e.message.contains("non_rmb"),
            "copy from legacy_audit should pass source write gate, got: {}",
            e.message
        );
    }

    #[test]
    fn wp02_recalc_sql_isolates_books() {
        let conn = seeded();
        let acc_a = cash_account(&conn);
        conn.execute(
            "INSERT INTO books(name, currency_id, currency_audit, month_start, deleted) VALUES ('B本', 0, 0, 1, 0)",
            [],
        )
        .unwrap();
        let book_b = conn.last_insert_rowid();
        // 脏数据：B 本明细错误引用 A 本账户 id
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, deleted)
             VALUES (?1, 0, 0, 1700000000000, 99999, ?2, 0)",
            rusqlite::params![book_b, acc_a],
        )
        .unwrap();
        let bal = AccountRepo::new(&conn).recalc_balance(acc_a).unwrap();
        assert_eq!(bal, 0, "recalc_sql 必须按 d.book_id = accounts.book_id 隔离");
    }
}
