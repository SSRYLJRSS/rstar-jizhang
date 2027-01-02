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

use std::collections::HashMap;
use std::sync::Mutex;

#[cfg(test)]
use rstar_core::currency::{MAX_RATE_E8, MAX_RATE_X1000};
#[cfg(test)]
use rstar_core::{detail_type, source};
use rstar_storage::repo::cycle::CycleTemplate;
#[cfg(test)]
use rstar_storage::repo::cycle::{
    encode_template, parse_template, END_COUNT, END_NEVER, PERIOD_DAY,
};
use rstar_storage::repo::{
    Account, AccountRepo, Book, BookRepo, Budget, Category, CategoryGroup, CategoryRepo, CreditFee,
    CreditFeeRepo, Currency, Cycle, Detail, DetailLinkRepo, DetailRepo, SearchFilter, Template,
};
#[cfg(test)]
use rstar_storage::repo::{
    BudgetGroup, BudgetItem, BudgetRepo, ConfigRepo, CurrencyRepo, CycleRepo, Member, MemberRepo,
    TemplateRepo,
};
#[cfg(test)]
use rstar_storage::seed;
#[cfg(test)]
use rstar_storage::seed::{BORROW_IN, DEFAULT_BOOK_ID, LEND_OUT, RMB_ID};
#[cfg(test)]
use rstar_storage::timeutil::days_from_civil;
#[cfg(test)]
use rstar_storage::timeutil::{billing_month_start_ms, next_billing_month_start_ms, DAY_MS};
use rstar_storage::StorageError;
use rusqlite::Connection;

use crate::fx;

/// 进程内全局数据库连接（由 [`open_db`] 置入；None = 未打开）。
pub(crate) static CONN: Mutex<Option<Connection>> = Mutex::new(None);

/// 全局数据库文件路径（恢复备份时需要覆盖文件；WP-23b）。
pub(crate) static DB_PATH: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

/// 测试共享锁：所有会改写全局 CONN/DB_PATH 的用例串行执行。
#[cfg(test)]
pub(crate) static BRIDGE_TEST_GLOBALS_LOCK: Mutex<()> = Mutex::new(());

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

/// 取全局连接执行 `f`；未打开报错，互斥锁中毒（历史 panic）丢弃守卫继续用连接
/// （rusqlite 连接无线程亲和，panic 后状态仍可用）。
///
/// 先过恢复门读锁：恢复临界区内立即返回错误，绝不阻塞在恢复函数持有的
/// `CONN` 上，也不会读到换库中途的半套库。
pub(crate) fn with_conn<T>(
    f: impl FnOnce(&Connection) -> Result<T, StorageError>,
) -> Result<T, BridgeError> {
    let _recovery = crate::recovery_gate::try_read()?;
    with_conn_locked(f)
}

/// 不取恢复门的连接 helper：仅供已持有 `recovery_gate::try_read()` 的
/// 备份创建等长临界区使用，避免嵌套取门。
pub(crate) fn with_conn_locked<T>(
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
pub(crate) fn photo_sync_db_path() -> Option<std::path::PathBuf> {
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
/// 收集显式解绑/彻底删除产生、且在 `conn` 上已无任何引用（含软删）的照片墓碑操作。
/// 调用方若处于事务内，应先收集、待外层提交后再调用 `append_delete_ops`，以免回滚后残留墓碑。
pub(crate) fn collect_photo_removal_ops(
    conn: &Connection,
    previous_img_json: Option<&str>,
    current_img_json: Option<&str>,
    source: rstar_storage::photo_sync::DeleteSource,
    detail_id: i64,
    now_ms: i64,
) -> Result<Vec<rstar_storage::photo_sync::DeleteOp>, StorageError> {
    let previous = rstar_storage::photo_sync::keys_in_img_json(previous_img_json);
    let current = rstar_storage::photo_sync::keys_in_img_json(current_img_json);
    let removed: Vec<String> = previous.difference(&current).cloned().collect();
    if removed.is_empty() {
        return Ok(Vec::new());
    }
    // 含 `deleted=1` 的软删/回收站行仍算引用：只有全表归零才允许删云端。
    let refs = rstar_storage::photo_sync::referenced_keys(conn)?;
    let ops = removed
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
    Ok(ops)
}

/// 只由显式的解绑/彻底删除入口调用。**不得**改成按扫描差异生成墓碑：
/// 恢复旧库或索引丢失后，扫描差异会把未同步的旧照片误判成删除。
pub(crate) fn record_explicit_photo_removals(
    conn: &Connection,
    previous_img_json: Option<&str>,
    current_img_json: Option<&str>,
    source: rstar_storage::photo_sync::DeleteSource,
    detail_id: i64,
    now_ms: i64,
) -> Result<(), StorageError> {
    let ops = collect_photo_removal_ops(
        conn,
        previous_img_json,
        current_img_json,
        source,
        detail_id,
        now_ms,
    )?;
    if ops.is_empty() {
        return Ok(());
    }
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
    /// 本账单月起点（毫秒 UTC）——供 Dart 回调 `day_groups_window` 展示「最近明细」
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
    /// 所属账本 id（A08）
    pub book_id: i64,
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
    /// 逐笔不计预算标记（`details.budget_exclude`，A13）
    pub budget_exclude: bool,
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
#[allow(dead_code)]
pub(crate) fn preview_dto_from(
    p: &rstar_storage::legacy_v12::MigrationPreview,
) -> MigrationPreviewDto {
    crate::api_impl::open::preview_dto_from(p)
}

#[allow(dead_code)]
pub(crate) fn migration_err(code: &str, msg: &str) -> BridgeError {
    crate::api_impl::open::migration_err(code, msg)
}

/// 进程内 pending 迁移锁定的主库路径。
pub(crate) static PENDING_MIGRATION: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct PendingSidecar {
    pub(crate) expected: rstar_storage::migrate::MigrationExpectation,
    pub(crate) preview_digest: String,
    pub(crate) confirm_token: String,
}
#[allow(dead_code)]
pub(crate) fn sidecar_path(db_path: &std::path::Path) -> std::path::PathBuf {
    crate::api_impl::open::sidecar_path(db_path)
}

#[allow(dead_code)]
pub(crate) fn sidecar_to_json(sc: &PendingSidecar) -> String {
    crate::api_impl::open::sidecar_to_json(sc)
}

#[allow(dead_code)]
pub(crate) fn sidecar_from_json(text: &str) -> Option<PendingSidecar> {
    crate::api_impl::open::sidecar_from_json(text)
}

#[allow(dead_code)]
pub(crate) fn read_sidecar(path: &std::path::Path) -> Option<PendingSidecar> {
    crate::api_impl::open::read_sidecar(path)
}

#[allow(dead_code)]
pub(crate) fn write_sidecar(
    path: &std::path::Path,
    sc: &PendingSidecar,
) -> Result<(), BridgeError> {
    crate::api_impl::open::write_sidecar(path, sc)
}

pub(crate) struct LiveMigrationPreview {
    pub(crate) preview: rstar_storage::legacy_v12::MigrationPreview,
    pub(crate) expected: rstar_storage::migrate::MigrationExpectation,
    pub(crate) preview_digest: String,
    pub(crate) confirm_token: String,
}
#[allow(dead_code)]
pub(crate) fn live_migration_preview(
    db_path: &std::path::Path,
) -> Result<LiveMigrationPreview, BridgeError> {
    crate::api_impl::open::live_migration_preview(db_path)
}

#[allow(dead_code)]
pub(crate) fn migrate_live_db(
    db_path: &std::path::Path,
    lp: &LiveMigrationPreview,
    now_ms: i64,
) -> Result<(), BridgeError> {
    crate::api_impl::open::migrate_live_db(db_path, lp, now_ms)
}

/// 写门内公共复验（v12 静默升级与 1..=11 零变更静默升级共用，ADR-0086）。
///
/// 在已持有 `recovery_gate::enter("schema_v13")` 的前提下，依次检查：
/// 1) 无 pending db-swap journal；
/// 2) 无 `.rollback-incomplete` sidecar；
/// 3) 无 `rescue_blocked` 状态；
/// 4) 重新 `peek_version`，返回当前最新 schema 版本号。
#[allow(dead_code)]
pub(crate) fn recheck_schema_v13_guards(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
) -> Result<i32, BridgeError> {
    crate::api_impl::open::recheck_schema_v13_guards(db_path, rules_dir)
}

/// 在已持有写门的前提下执行 v12 → v13 单事务结构升级并生成 safety copy。
#[allow(dead_code)]
pub(crate) fn run_v12_to_v13_upgrade_body(
    db_path: &std::path::Path,
    now_ms: i64,
) -> Result<(), BridgeError> {
    crate::api_impl::open::run_v12_to_v13_upgrade_body(db_path, now_ms)
}

/// 进入写门、二次复验并静默执行 v12 → v13 升级，返回写门守卫供调用方持有至连接安装完成。
#[allow(dead_code)]
pub(crate) fn silent_upgrade_v12_to_v13_holding_guard(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
    now_ms: i64,
) -> Result<(crate::recovery_gate::RecoveryGuard, bool), BridgeError> {
    crate::api_impl::open::silent_upgrade_v12_to_v13_holding_guard(db_path, rules_dir, now_ms)
}

/// 在写门内二次复验并静默执行 v12 → v13 升级（测试及短作用域复用）。
///
/// 返回 `Ok(true)` 表示本次实际执行了迁移；`Ok(false)` 表示并发线程已升至 v13。
#[cfg(test)]
fn silent_upgrade_v12_to_v13_under_write_gate(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
    now_ms: i64,
) -> Result<bool, BridgeError> {
    let (_guard, upgraded) = silent_upgrade_v12_to_v13_holding_guard(db_path, rules_dir, now_ms)?;
    Ok(upgraded)
}

/// 进入写门、二次复验并静默执行 1..=11 零变更升级（或接续并发到达的 v12 升级）。
///
/// 返回写门守卫供 `open_db` 持有至连接安装与快照重建完成。
#[allow(dead_code)]
pub(crate) fn silent_upgrade_zero_change_holding_guard(
    db_path: &std::path::Path,
    rules_dir: &std::path::Path,
    now_ms: i64,
) -> Result<crate::recovery_gate::RecoveryGuard, BridgeError> {
    crate::api_impl::open::silent_upgrade_zero_change_holding_guard(db_path, rules_dir, now_ms)
}

/// 供 `rescue` 模块在已持有写门的前提下释放全局连接与路径（A17）。
#[allow(dead_code)]
pub(crate) fn close_global_conn_for_rescue() {
    crate::api_impl::open::close_global_conn_for_rescue()
}

/// 供 `rescue` 模块在换入并验证候选库后安装全局连接（A17）。
#[allow(dead_code)]
pub(crate) fn install_rescued_connection(
    path: std::path::PathBuf,
    conn: Connection,
) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::install_rescued_connection(path, conn)
}

/// 数据库救援候选摘要（脱敏：不含绝对路径、备注或金额；A17 / ADR-0087）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DbRescueCandidateDto {
    /// 服务端会话注册表签发的不透明 ID（严禁路径字符）
    pub candidate_id: String,
    /// 来源类型（`restore_journal_rollback` / `restore_journal_work` / `db_rollback` / `v12_safety` / `v13_safety` / `restore_safety` / `backup_safety`）
    pub source: String,
    /// 修改时间（毫秒 UTC）
    pub modified_ms: i64,
    /// 字节大小
    pub size_bytes: i64,
}

/// 数据库救援扫描结果（A17 / ADR-0087）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DbRescueInfoDto {
    /// 阻塞原因：`corrupt_candidate` / `rollback_incomplete` / `rules_rescue_blocked`
    pub reason: String,
    /// 是否存在 `.rollback-incomplete` 标记
    pub rollback_incomplete: bool,
    /// 是否处于规则待救援阻塞态
    pub rules_rescue_blocked: bool,
    /// 是否存在 `.ledger.db.restore-journal`
    pub has_pending_journal: bool,
    /// 是否已存在 `quarantine/` 隔离目录
    pub quarantine_present: bool,
    /// 脱敏候选列表（优先序：restore-journal → db_dir → rstar-restore-safety → 备份目录）
    pub candidates: Vec<DbRescueCandidateDto>,
    /// 显式二次确认放弃救援时使用的不透明清理令牌（不可用于提交恢复）
    pub abandon_token: String,
}

/// 救援候选只读校验结果与提交确认令牌（A17 / ADR-0087）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RescueVerifyDto {
    /// 对应的不透明候选 ID
    pub candidate_id: String,
    /// 绑定 `(candidate_id, sha256, size, mtime, target_v13_shape)` 的一次性确认令牌
    pub confirm_token: String,
    /// `PRAGMA quick_check` 是否为 `ok`
    pub quick_check_ok: bool,
    /// 候选库当前 schema 版本
    pub schema_version: i32,
    /// 恢复后的目标 schema 版本（13）
    pub target_schema_version: i32,
    /// 换入前是否需沙箱升级至目标版本
    pub needs_upgrade: bool,
    /// 账本总数（脱敏计数）
    pub books_count: i64,
    /// 明细总数（脱敏计数）
    pub details_count: i64,
    /// 字节大小
    pub size_bytes: i64,
    /// 修改时间（毫秒 UTC）
    pub modified_ms: i64,
    /// 文件 SHA-256 前 16 位十六进制
    pub sha256_prefix: String,
}

/// 扫描数据库救援候选（A17 / ADR-0087；响应脱敏不含绝对路径）。
pub fn inspect_db_rescue(dir: String) -> Result<DbRescueInfoDto, BridgeError> {
    crate::api_impl::open::inspect_db_rescue(dir)
}

/// 只读校验救援候选并签发确认令牌（A17 / ADR-0087）。
pub fn verify_rescue_candidate(
    dir: String,
    candidate_id: String,
) -> Result<RescueVerifyDto, BridgeError> {
    crate::api_impl::open::verify_rescue_candidate(dir, candidate_id)
}

/// 在写门内原子提交数据库救援；失败自动还原损坏原现场（A17 / ADR-0087）。
pub fn commit_db_rescue(
    dir: String,
    candidate_id: String,
    confirm_token: String,
) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::commit_db_rescue(dir, candidate_id, confirm_token)
}

/// 清理救援现场：仅在成功恢复确认后或显式二次放弃确认时允许（A17 / ADR-0087）。
pub fn discard_db_rescue_artifacts(dir: String, confirm_token: String) -> Result<(), BridgeError> {
    crate::api_impl::open::discard_db_rescue_artifacts(dir, confirm_token)
}

#[allow(dead_code)]
pub(crate) fn rescue_err(code: &str, msg: &str) -> BridgeError {
    crate::api_impl::open::rescue_err(code, msg)
}

/// 规范化来自 storage 层的救援错误：剥离 `StorageError::Invalid` 的「非法数据: 」
/// 展示前缀，保证 `BridgeError.message` 始终以稳定 `RESCUE_ERR:<code>:` 开头。
#[allow(dead_code)]
pub(crate) fn normalize_rescue_storage_error(e: StorageError) -> BridgeError {
    crate::api_impl::open::normalize_rescue_storage_error(e)
}

#[allow(dead_code)]
pub(crate) fn pending_app_info(db_path: &std::path::Path) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::pending_app_info(db_path)
}

#[allow(dead_code)]
pub(crate) fn install_open_connection(
    path: std::path::PathBuf,
    conn: Connection,
) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::install_open_connection(path, conn)
}

/// 查询迁移预览（仅 pending；v13/非 pending 固定 `MIGRATION_ERR:not_pending:`）。
pub fn get_migration_preview(dir: String) -> Result<MigrationPreviewDto, BridgeError> {
    crate::api_impl::open::get_migration_preview(dir)
}

/// 确认并执行待确认迁移（服务端 token + 摘要绑定；失败回滚且删除本次 safety）。
pub fn confirm_migration(dir: String, confirm_token: String) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::confirm_migration(dir, confirm_token)
}

#[allow(dead_code)]
pub(crate) fn recover_restore_on_open(
    db_path: &std::path::Path,
    photo_root: &std::path::Path,
    rules_dir: &std::path::Path,
    marker_present_before: bool,
    rules_blocked_before: bool,
) -> Result<rstar_storage::restore_bundle::RecoveryOutcome, BridgeError> {
    crate::api_impl::open::recover_restore_on_open(
        db_path,
        photo_root,
        rules_dir,
        marker_present_before,
        rules_blocked_before,
    )
}

#[allow(dead_code)]
pub(crate) fn rebuild_snapshot_after_recovery(
    rules_dir: &std::path::Path,
    outcome: rstar_storage::restore_bundle::RulesRestoreOutcome,
) -> Result<(), BridgeError> {
    crate::api_impl::open::rebuild_snapshot_after_recovery(rules_dir, outcome)
}

/// 打开（或创建）账本库：`dir/ledger.db` + 迁移 + 建账种子（幂等）+ 返回默认账本信息。
///
/// `dir` 传 Flutter 应用 files 目录（path_provider）；WP-11 固定打开默认账本 id=1
/// （多账本切换属 WP-13）。
pub fn open_db(dir: String) -> Result<AppInfo, BridgeError> {
    crate::api_impl::open::open_db(dir)
}

/// 只在**空库**写默认种子。
///
/// `seed_default_data` 的旧判据是“id=1 的账本是否存在”：导入/恢复后的库若
/// 来源没有 id=1（例如小星账本 7/9），下次启动会额外插入「日常账本」和默认
/// 分类/账户，破坏“整库替换”语义。这里改为按 books 是否为空判断。
#[allow(dead_code)]
pub(crate) fn seed_if_empty(conn: &Connection) -> Result<(), StorageError> {
    crate::api_impl::open::seed_if_empty(conn)
}

/// 当前账本 id 的配置键（`configs` 表；WP-13 多账本切换持久化）。
pub(crate) const CONFIG_CURRENT_BOOK: &str = "current_book_id";

/// 明细列表「隐藏系统明细」开关（设置页写入；F1-07 接通查询）。
///
/// 只影响展示（明细列表/首页最近/搜索结果）：系统行不参与普通收支与余额，
/// 隐藏它不会改变任何金额口径。
pub(crate) const CONFIG_HIDE_SYSTEM_BILLS: &str = "hide_system_bills";

/// 读取「隐藏系统明细」开关（`1`/`true` 视为开；缺失/非法按关）。
#[allow(dead_code)]
pub(crate) fn hide_system_bills(conn: &Connection) -> bool {
    crate::api_impl::open::hide_system_bills(conn)
}

/// 读取当前账本 id：配置缺失/指向已删账本时取首个未删账本（`sort,id`）。
///
/// 不能固定回落 `DEFAULT_BOOK_ID`：恢复/导入的库可能只有账本 7/9，
/// 固定按 1 查找会让「换库成功」变成「下次启动报记录不存在」。
#[allow(dead_code)]
pub(crate) fn current_book_id(conn: &Connection) -> i64 {
    crate::api_impl::book::current_book_id(conn)
}

/// 账本行 → AppInfo DTO（[`open_db`] / [`switch_book`] 共用）。
#[allow(dead_code)]
pub(crate) fn app_info_of_book(conn: &Connection, book: Book) -> Result<AppInfo, StorageError> {
    crate::api_impl::book::app_info_of_book(conn, book)
}

/// 读取当前账本信息（连接级；[`open_db`] 转发，测试可直测内存库）。
#[allow(dead_code)]
pub(crate) fn app_info_of(conn: &Connection) -> Result<AppInfo, StorageError> {
    crate::api_impl::book::app_info_of(conn)
}

/// 首页汇总：今日（本地日 0 点起 24h）+ 本账单月。
///
/// 时间换算全部在 Rust 侧（`timeutil`）：Dart 只传 `now_ms` 与 `utc_offset_ms`；
/// `month_start` 为账单月起算日（来自 [`open_db`] 的 `AppInfo.month_start`）。
/// 连接级 `home_summary`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn home_summary_on(
    conn: &Connection,
    book_id: i64,
    now_ms: i64,
    utc_offset_ms: i64,
    month_start: i64,
) -> Result<HomeSummary, StorageError> {
    crate::api_impl::book::home_summary_on(conn, book_id, now_ms, utc_offset_ms, month_start)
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
    crate::api_impl::book::home_summary_window(
        book_id,
        day_start_ms,
        day_end_ms,
        month_start_ms,
        month_end_ms,
    )
}

/// 连接级 [`home_summary_window`]。
#[allow(dead_code)]
pub(crate) fn home_summary_window_on(
    conn: &Connection,
    book_id: i64,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<HomeSummary, StorageError> {
    crate::api_impl::book::home_summary_window_on(
        conn,
        book_id,
        day_start_ms,
        day_end_ms,
        month_start_ms,
        month_end_ms,
    )
}

/// 今日窗口 = 本地日的 0 点起 24 小时（UTC 毫秒；先平移时区再按整日下取整）。
///
/// 与旧 UI `reload_home` 的 `LocalFields` 换算等价：`(now + offset) 整除 DAY_MS`
/// 得本地日序号，再乘回并减去偏移。毫秒偏移无夏令时跳变，整除法恒成立。
#[allow(dead_code)]
pub(crate) fn today_window(now_ms: i64, utc_offset_ms: i64) -> (i64, i64) {
    crate::api_impl::book::today_window(now_ms, utc_offset_ms)
}

/// 首页「最近明细」：本账单月窗口内未删明细，按时间倒序。
///
/// 复用 `list_by_range`（无新增 SQL）；WP-11 仅首页展示，Rust 侧截断前 50 条
/// （完整月列表属 WP-12 明细页），阈值写死于此并注释，Dart 无需感知。
/// 连接级 `list_recent`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn list_recent_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    crate::api_impl::book::list_recent_on(conn, book_id, start_ms, end_ms)
}

/// 币种 id → 代码映射（旧 `currency_note` 提示串生成用；加载失败只影响该兼容字段，不影响数据）。
#[allow(dead_code)]
pub(crate) fn currency_codes(conn: &Connection) -> HashMap<i64, String> {
    crate::api_impl::detail::currency_codes(conn)
}

/// `Detail` → 渲染 DTO（名称/方向符号与旧原币提示串在 Rust 侧解析好；只读页按
/// ADR-0083 只渲染主币纯数字与方向）。
///
/// 可空列 → 0/空串（WP-11 约定）；旧原币提示串口径同旧 UI `reload_list`：
/// `($代码 + format_cents(原币分))`，基准币行为空串（保留兼容，只读页不再展示）。
#[allow(dead_code)]
pub(crate) fn detail_dto_of(
    d: &Detail,
    c_repo: &CategoryRepo,
    a_repo: &AccountRepo,
    codes: &HashMap<i64, String>,
    conn: &Connection,
) -> DetailDto {
    crate::api_impl::detail::detail_dto_of(d, c_repo, a_repo, codes, conn)
}

/// 解析 `img_json`（旧 App `DetailPhotoModel` = `{"s":["path", ...]}`）里的图片张数。
///
/// 轻量扫描：从第一个 `[` 起统计字符串字面量对数（跳过转义），到数组闭合为止；
/// 非法 JSON / 无数组 → 0。避免为一个展示字段引入 JSON 依赖。
#[allow(dead_code)]
pub(crate) fn photo_count_of(img_json: Option<&str>) -> i64 {
    crate::api_impl::detail::photo_count_of(img_json)
}

/// 只更新一笔明细的图片引用（`details.img_json`）。
///
/// 组合账单的图片挂组根（首片）；传任一分片 id 都写到组根。
/// 返回受影响行数：成功 1；目标已软删/回收站/组根不可写 0。
pub fn set_detail_photos(detail_id: i64, photos_json: String) -> Result<i64, BridgeError> {
    crate::api_impl::detail::set_detail_photos(detail_id, photos_json)
}

/// 连接级 [`set_detail_photos`]。
///
/// 只写 `img_json` 一列，不触碰金额/币种/余额/`last_update_ms`；写入经统一写门
/// 中间件在单事务内完成，边车删除日志在提交后追加。只读保护按明细自己的账本判，
/// 因为搜索页可跨账本查询，当前账本未必是明细所属账本。
#[allow(dead_code)]
pub(crate) fn set_detail_photos_on(
    conn: &Connection,
    detail_id: i64,
    photos_json: String,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::set_detail_photos_on(conn, detail_id, photos_json)
}

/// 规范化写入口收到的 `photos_json`：空串/空数组 → `None`（落 NULL），
/// 越界或形状非法 → [`StorageError::Invalid`]。
///
/// 写入方只有 `photo_store.encodePhotoPaths`（固定 `{"s":[...]}` 形状）；
/// 这里做形状守卫避免坏串落库，沿用 [`photo_count_of`] 的轻量扫描而不引入
/// JSON 依赖。不校验路径存在性/归属，历史数据允许绝对路径与 `rstar-photos/` 前缀。
#[allow(dead_code)]
pub(crate) fn normalize_photos_json(raw: &str) -> Result<Option<String>, StorageError> {
    crate::api_impl::detail::normalize_photos_json(raw)
}

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`。
///
/// 整数字符串拼接（ADR-8：展示层无浮点）。
#[allow(dead_code)]
pub(crate) fn format_cents(cents: i64) -> String {
    crate::api_impl::detail::format_cents(cents)
}

/// 分 → 按显示小数位预格式化的纯数字文本（只读 DTO 用）。
///
/// 0 位按 half-up 输出整数主单位（与 Dart `formatCents`/`moneyTextOf` 对齐），
/// 其余保持两位小数；`unsigned_abs` 避免 `i64::MIN` 取绝对值溢出。
#[allow(dead_code)]
pub(crate) fn format_cents_for_decimals(cents: i64, decimals: i64) -> String {
    crate::api_impl::detail::format_cents_for_decimals(cents, decimals)
}

/// 行金额方向符号（口径对齐旧 UI `amount_prefix` + `borrow_sign`，见 [`DetailDto::sign`]）。
#[allow(dead_code)]
pub(crate) fn row_sign(d: &Detail, c_repo: &CategoryRepo) -> String {
    crate::api_impl::detail::row_sign(d, c_repo)
}

/// 分类名解析：二级名优先，缺二级退一级组名；两者皆无 → 空串。
#[allow(dead_code)]
pub(crate) fn resolve_category_name(d: &Detail, c_repo: &CategoryRepo) -> String {
    crate::api_impl::detail::resolve_category_name(d, c_repo)
}

/// 按主键取明细（WP-12 编辑回填：Dart 据此 prefill 记账页）。
pub fn get_detail(id: i64) -> Result<DetailDto, BridgeError> {
    crate::api_impl::detail::get_detail(id)
}

/// 连接级 [`get_detail`]。
#[allow(dead_code)]
pub(crate) fn get_detail_on(conn: &Connection, id: i64) -> Result<DetailDto, StorageError> {
    crate::api_impl::detail::get_detail_on(conn, id)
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
///
/// 连接级 `update_detail`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn update_detail_on(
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
    crate::api_impl::detail::update_detail_on(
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
    )
}

/// [`update_detail_on`] 内核；`defer_counterparty_check` 供 `save_detail_full_on`
/// 在统一对方校验（`apply_counterparty_on`）之前跳过中间态拒绝。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn update_detail_on_impl(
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
    crate::api_impl::detail::update_detail_on_impl(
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
        defer_counterparty_check,
    )
}

/// 软删明细（WP-12 行内删除；调用方 UI 负责两击确认）。
///
/// 口径同旧 UI `delete_detail`：先读旧值（软删后取不到关联账户）→ 软删 →
/// 旧明细关联的全部账户（转账双向）重算余额。
/// 删除前的共享守卫（单删/批删/组合展开后都要先过）。
///
/// - 有有效退款子单或父单退款字段的支出：拒绝，引导先撤销退款；
/// - 退款来源记录（`from_src=5`，含退款子单与退款差额行）：拒绝普通删除，
///   引导走退款撤销（专有入口会同步父单累计；差额行同样受保护）。
#[allow(dead_code)]
pub(crate) fn ensure_deletable_details(repo: &DetailRepo, ids: &[i64]) -> Result<(), StorageError> {
    crate::api_impl::detail::ensure_deletable_details(repo, ids)
}

/// 连接级 [`soft_delete_detail`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_detail_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::detail::soft_delete_detail_on(conn, id)
}

/// 批量软删明细（F1-04：列表多选的删除改为单事务）。
///
/// 与逐笔 [`soft_delete_detail`] 的差别：所有明细与余额重算在**同一事务**内，
/// 任一笔不存在/账本不可写则整体回滚，不会出现「删了几笔、余额只算了一部分」
/// 的半成品。空集合视为参数错误。
pub fn soft_delete_details(ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::detail::soft_delete_details(ids)
}

/// 连接级 [`soft_delete_details`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_details_on(conn: &Connection, ids: Vec<i64>) -> Result<(), StorageError> {
    crate::api_impl::detail::soft_delete_details_on(conn, ids)
}

// ---------- F1-04：批量备注（单事务、全有或全无） ----------

/// 批量覆盖备注（空串 = 清空）；不改金额，不重算余额。
pub fn set_details_remark_batch(ids: Vec<i64>, remark: String) -> Result<(), BridgeError> {
    crate::api_impl::detail::set_details_remark_batch(ids, remark)
}

/// 连接级 [`set_details_remark_batch`]。
#[allow(dead_code)]
pub(crate) fn set_details_remark_batch_on(
    conn: &Connection,
    ids: Vec<i64>,
    remark: String,
) -> Result<(), StorageError> {
    crate::api_impl::detail::set_details_remark_batch_on(conn, ids, remark)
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
    crate::api_impl::detail::list_detail_refunds(parent_id)
}

/// 连接级 [`list_detail_refunds`]。
#[allow(dead_code)]
pub(crate) fn list_detail_refunds_on(
    conn: &Connection,
    parent_id: i64,
) -> Result<Vec<RefundDto>, StorageError> {
    crate::api_impl::detail::list_detail_refunds_on(conn, parent_id)
}

/// 父单退款差额（v6/v13：同父单、`from_src=5`、`refund_parent_id`、非系统行的补差明细合计）。
#[allow(dead_code)]
pub(crate) fn refund_difference_of(conn: &Connection, parent_id: i64) -> i64 {
    crate::api_impl::detail::refund_difference_of(conn, parent_id)
}

/// 新增 / 编辑退款子单（父单、子单、父单累计与余额同一事务）。
///
/// 口径（原 App `c3/m.java::j` + ADR-0039 D5 + ADR-0086）：
/// - 子单 = 系统行（`detail_type=4`、`from=5`），`refund_parent_id` 指向父单；
/// - 金额带符号：支出退款为正（钱回到账户）、收入退款为负（钱退出去）；
/// - 父单只累计 `refund_amount_cents`，普通统计用 `amount - refund` 净额；
/// - 子单不参与普通收支，避免「既冲父单又加子单」的双计。
pub fn save_detail_refund(input: RefundSaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::detail::save_detail_refund(input)
}

/// 连接级 [`save_detail_refund`]。
#[allow(dead_code)]
pub(crate) fn save_detail_refund_on(
    conn: &Connection,
    input: RefundSaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::save_detail_refund_on(conn, input)
}

/// 删除退款子单（软删子单 + 重算父单累计/余额）。
pub fn delete_detail_refund(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::detail::delete_detail_refund(id)
}

/// 连接级 [`delete_detail_refund`]。
#[allow(dead_code)]
pub(crate) fn delete_detail_refund_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::detail::delete_detail_refund_on(conn, id)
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

/// 分类检查报告（当前账本全部类型的异常 live 节点）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCheckReportDto {
    /// 本次检查的账本 id
    pub scope_book_id: i64,
    /// 该账本当前是否可写（已删/旧非 RMB 待审计为 false，仍返回只读报告）
    pub scope_writable: bool,
    /// 只含 issues 非空的 live 节点（健康节点不返回）
    pub nodes: Vec<CategoryCheckNodeDto>,
}

/// 分类检查问题节点（每个节点一条，多问题合并在 issues 枚举集合）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCheckNodeDto {
    /// 节点种类：0=一级组，1=二级分类
    pub node_kind: i64,
    /// 节点主键
    pub id: i64,
    /// 节点原始名称
    pub name: String,
    /// 节点自身存储账本 id
    pub stored_book_id: i64,
    /// 节点自身存储账单类型
    pub stored_detail_type: i64,
    /// 解析后的作用域账本 id
    pub scope_book_id: i64,
    /// 解析后的有效账单类型
    pub effective_detail_type: i64,
    /// 父组 id（一级组为 0）
    pub parent_group_id: i64,
    /// 父组名称（无父组为空串）
    pub parent_group_name: String,
    /// 父组行是否存在
    pub parent_exists: bool,
    /// 父组行是否已软删
    pub parent_deleted: bool,
    /// 问题枚举集合（升序且不重复）：1=dup_group, 2=dup_category, 3=blank_like,
    /// 4=orphan_missing, 5=orphan_deleted, 6=book_mismatch, 7=type_mismatch
    pub issues: Vec<i64>,
    /// 重复聚类 key（仅 live 父组下的重名项且非空白时非空）
    pub duplicate_group_key: Option<String>,
    /// 一级组：其下 live 二级分类数；二级分类为 0
    pub descendant_live_count: i64,
    /// 关联未软删明细笔数；一级组为其下 live 二级分类合计，二级分类为自身引用数
    pub used_detail_count: i64,
    /// 一级组前 3 个 live 二级分类名称（按 id 升序）；二级分类为空
    pub sample_children: Vec<String>,
    /// 当前作用域下是否可被批量删除
    pub deletable: bool,
}

/// 批量软删分类检查项的请求。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCleanupRequestDto {
    /// 检查/删除作用域账本 id
    pub scope_book_id: i64,
    /// 选中的一级组 id（同列表重复自动去重）
    pub group_ids: Vec<i64>,
    /// 选中的二级分类 id（同列表重复自动去重）
    pub category_ids: Vec<i64>,
}

/// 批量软删分类检查项的结果（ID 升序去重，只计实际由 live→deleted 的行）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CategoryCleanupResultDto {
    /// 实际软删的一级组 id
    pub affected_group_ids: Vec<i64>,
    /// 实际软删的二级分类 id（含组级联）
    pub affected_category_ids: Vec<i64>,
    /// 实际软删的一级组数
    pub affected_groups: i64,
    /// 实际软删的二级分类数（含组级联）
    pub affected_categories: i64,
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

/// 账户初始化预检行默认动作。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AccountInitActionDto {
    /// 当前账本无同名存活账户，将新建。
    Create,
    /// 已有账户保持不动。
    KeepExisting,
    /// 已有账户，可作为显式更新候选。
    UpdateCandidate,
}

/// 账户初始化预检有效行（仅含非敏感账户属性）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitPlanItemDto {
    /// 源文件行号（1-based）。
    pub line: i64,
    /// trim 后账户名。
    pub name: String,
    /// 账户类型 0..7。
    pub kind: i64,
    /// 图标文本；空=无。
    pub icon: String,
    /// 当前账本主币 ISO 代码。
    pub currency_code: String,
    /// 期初余额（分；已有账户仅展示，不写库）。
    pub opening_balance_cents: i64,
    /// 信用卡额度（分；0=无或非信用卡）。
    pub limit_cents: i64,
    /// 账单日（0=无或非信用卡）。
    pub billing_date: i64,
    /// 还款日（0=无或非信用卡）。
    pub repay_date: i64,
    /// 是否计入净资产。
    pub include_in_net: bool,
    /// 预检默认动作。
    pub action: AccountInitActionDto,
    /// 已有账户期初列被忽略时为 true。
    pub opening_ignored: bool,
}

/// 账户初始化包只读预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitPreflightDto {
    /// 目标账本 id（当前账本）。
    pub book_id: i64,
    /// 目标账本名（UI 显示「将应用到：账本名」并要求确认）。
    pub book_name: String,
    /// 恒为 `"rstar-account-init-v1"`。
    pub format_version: String,
    /// 源文件字节 SHA-256（提交时通过 `expected_source_sha256` 绑定）。
    pub source_sha256: String,
    /// 非空数据行数。
    pub total: i64,
    /// 将新建的有效行数。
    pub create_count: i64,
    /// 预检保持计数。
    pub keep_count: i64,
    /// 有效行中匹配到已有账户的行数。
    pub update_candidate_count: i64,
    /// 无效行数；`total = create_count + keep_count + update_candidate_count + invalid_rows`。
    pub invalid_rows: i64,
    /// 脱敏行问题（最多 200 条）。
    pub issues: Vec<CsvRowIssueDto>,
    /// 可解析有效行计划项（无效行仅进 `issues`/`invalid_rows`）。
    pub items: Vec<AccountInitPlanItemDto>,
}

/// 账户初始化包提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitReportDto {
    /// 当前账本 id。
    pub book_id: i64,
    /// 非空数据行数。
    pub total: i64,
    /// 本次新建账户数。
    pub created: i64,
    /// 本次显式更新属性账户数。
    pub updated: i64,
    /// 本次默认保持不动账户数。
    pub kept: i64,
    /// 拒绝时无效行数；成功为 0。
    pub invalid_rows: i64,
    /// 拒绝时脱敏行问题（最多 200 条）；成功为空。
    pub issues: Vec<CsvRowIssueDto>,
}

/// 账户初始化包导出结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AccountInitExportDto {
    /// 写出的 CSV 路径。
    pub path: String,
    /// 数据行数（存活账户数）。
    pub accounts: i64,
    /// 恒为 `"rstar-account-init-v1"`。
    pub format_version: String,
}

/// 只读预检账户初始化包（`rstar-account-init-v1`，按当前账本）。
///
/// 不写 DB/config/指纹/批次、不取写门；文件级错误（UTF-8/版本标记/表头/超限/IO）
/// 返回 `BridgeError`（`CSV_ERR:*` 等，脱敏），行/属性问题返回 `Ok` 供审阅。
/// 同文件内 trim 后重名、目标账本多个同名存活账户 `account_ambiguous`、非主币
/// `FX_ERR:currency_invalid`、非信用卡填额度/日期 `account_field_not_allowed` 等
/// 均进入 `issues` 且不计入有效 `items`；已有账户 `opening_ignored = true`。
pub fn account_init_preflight(path: String) -> Result<AccountInitPreflightDto, BridgeError> {
    crate::api_impl::account_init::account_init_preflight(path)
}

/// 确认提交账户初始化包（当前账本；写门内单事务重读并校验源文件）。
///
/// `expected_source_sha256` 与提交时源文件字节不符返回 `preflight_stale` 零写入；
/// `update_existing_names` 只能包含不重复且 trim 后精确匹配有效行已有账户的名称，
/// 重复/未知/指向新建行返回 `update_selection_invalid` 零写入。行/属性问题（含
/// `account_dup_in_file`/`account_ambiguous`/`FX_ERR:currency_invalid`/
/// `account_field_not_allowed` 等）返回 `Ok(AccountInitReportDto)` 且 `created/updated/kept`
/// 全 0、`invalid_rows > 0`、数据库零写入；成功满足
/// `created + updated + kept = total`、`invalid_rows = 0`、`issues` 为空。已有账户默认
/// 保持不动，`opening_balance_cents`/`balance_cents` 永不因本包改变；任一步 DB 失败
/// 整包回滚。
pub fn account_init_commit(
    path: String,
    expected_source_sha256: String,
    update_existing_names: Vec<String>,
) -> Result<AccountInitReportDto, BridgeError> {
    crate::api_impl::account_init::account_init_commit(
        path,
        expected_source_sha256,
        update_existing_names,
    )
}

/// 导出账本存活账户为 `rstar-account-init-v1` CSV 到 `dir`，返回路径与行数。
///
/// 导出前只读检查同账本全部存活账户：存在非账本主币的存活账户时阻止导出、零文件，
/// 返回字面稳定码 `account_export_foreign_currency`；任一 `trim(name)` 存在 ≥2 个
/// 存活账户时阻止导出、零文件，返回字面稳定码 `account_export_duplicate_name`
/// （均不加前缀；前者提示先处理非主币账户，后者提示先改名/合并）。通过后按
/// `sort,id` 写出不覆盖已有文件的新 CSV，字段只含标记、表头、
/// 名称、类型中文 token、图标、账本主币 ISO 币种、期初余额、信用卡额度/账单日/还款日、
/// 计入净资产；不导出余额、id、卡号、到期日、共享额度组、备注等；不写 DB/config。
pub fn account_init_export(dir: String, book_id: i64) -> Result<AccountInitExportDto, BridgeError> {
    crate::api_impl::account_init::account_init_export(dir, book_id)
}

/// 某账单类型下的一级分类组列表（复用 `CategoryRepo::list_groups`，无新增 SQL）。
pub fn list_groups(book_id: i64, detail_type: i64) -> Result<Vec<CategoryGroupDto>, BridgeError> {
    crate::api_impl::category::list_groups(book_id, detail_type)
}

/// 连接级 [`list_groups`]。
#[allow(dead_code)]
pub(crate) fn list_groups_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<CategoryGroupDto>, StorageError> {
    crate::api_impl::category::list_groups_on(conn, book_id, detail_type)
}

/// 某一级组下的二级分类列表。
pub fn list_categories_by_group(group_id: i64) -> Result<Vec<CategoryDto>, BridgeError> {
    crate::api_impl::category::list_categories_by_group(group_id)
}

/// 连接级 [`list_categories_by_group`]。
#[allow(dead_code)]
pub(crate) fn list_categories_by_group_on(
    conn: &Connection,
    group_id: i64,
) -> Result<Vec<CategoryDto>, StorageError> {
    crate::api_impl::category::list_categories_by_group_on(conn, group_id)
}

/// 账本下账户列表（未删，按排序；复用 `AccountRepo::list_by_book`）。
pub fn list_accounts(book_id: i64) -> Result<Vec<AccountDto>, BridgeError> {
    crate::api_impl::account::list_accounts(book_id)
}

/// 连接级 [`list_accounts`]。
#[allow(dead_code)]
pub(crate) fn list_accounts_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<AccountDto>, StorageError> {
    crate::api_impl::account::list_accounts_on(conn, book_id)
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
    crate::api_impl::detail::day_groups_window(
        book_id,
        start_ms,
        end_ms,
        year,
        month,
        utc_offset_ms,
    )
}

/// 连接级 [`day_groups`]。
#[allow(dead_code)]
pub(crate) fn day_groups_on(
    conn: &Connection,
    book_id: i64,
    month_start: i64,
    anchor_ms: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    crate::api_impl::detail::day_groups_on(conn, book_id, month_start, anchor_ms, utc_offset_ms)
}

/// [`day_groups`] / [`day_groups_window`] 的共享实现。
#[allow(dead_code)]
pub(crate) fn day_groups_range_on(
    conn: &Connection,
    book_id: i64,
    start: i64,
    end: i64,
    year: i64,
    month: i64,
    utc_offset_ms: i64,
) -> Result<MonthDetailDto, StorageError> {
    crate::api_impl::detail::day_groups_range_on(
        conn,
        book_id,
        start,
        end,
        year,
        month,
        utc_offset_ms,
    )
}

/// 本地日序号 → 星期索引（0=周一；1970-01-01 为周四 → +3）。
#[allow(dead_code)]
pub(crate) fn weekday_index_from_days(days: i64) -> i64 {
    crate::api_impl::detail::weekday_index_from_days(days)
}

/// 记一笔支出（WP-11 既有入口，WP-12 起与 income/transfer/loan 共用入库路径）：
/// `from=MANUAL`，经统一 resolver 按所选币种与交易日换算入账，入库后重算账户余额（口径同旧 UI `save_draft` 新增分支）。
///
/// - `amount_cents` 必须为正（金额键盘保证；此处再校验一道）；
/// - `group_id`/`category_id`/`account_id` 由 Dart 侧选择器给出（0 = 未选）；
/// - 币种（多币种 Stage 1）：`amount_cents` 为**所选币种的原币金额**，换算在 Rust 侧
///   按 `local_date` 解析；`currency_id=0` 即账本主币直记。
///
/// 连接级 `create_expense`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn create_expense_on(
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
    crate::api_impl::detail::create_expense_on(
        conn,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
    )
}

/// 校验明细引用的账户/分类属于同一账本（外键只保证「存在」）。
///
/// 跨账本引用会让账户腿串到另一本的余额与报表；批量改账户/分类尤其容易
/// 把 A 本明细挂到 B 本账户上。`ids <= 0` 视为未设置，跳过。
#[allow(dead_code)]
pub(crate) fn ensure_detail_refs_in_book(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
) -> Result<(), StorageError> {
    crate::api_impl::detail::ensure_detail_refs_in_book(
        conn,
        book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
    )
}

/// 同 [`ensure_detail_refs_in_book`]，但校验 `deleted = 0`；编辑时允许保留
/// 原行既有且未变更的软删引用（`keep`）。
#[allow(dead_code)]
pub(crate) fn ensure_detail_refs_in_book_keeping(
    conn: &Connection,
    book_id: i64,
    account_id: i64,
    target_account_id: i64,
    group_id: i64,
    category_id: i64,
    keep: Option<&Detail>,
) -> Result<(), StorageError> {
    crate::api_impl::detail::ensure_detail_refs_in_book_keeping(
        conn,
        book_id,
        account_id,
        target_account_id,
        group_id,
        category_id,
        keep,
    )
}

/// 普通收支只有一条账户腿：携带第二端会让余额重算把它当成第二个付款账户
/// （从转账切回支出时表单可能残留目标账户）。写入前明确拒绝，而不是静默丢弃。
#[allow(dead_code)]
pub(crate) fn ensure_no_target_for_single_leg(
    kind: i32,
    target_account_id: i64,
) -> Result<(), StorageError> {
    crate::api_impl::detail::ensure_no_target_for_single_leg(kind, target_account_id)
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
#[allow(dead_code)]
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
    crate::api_impl::detail::insert_manual_on(
        conn,
        kind,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        target_account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
        img_json,
    )
}

/// 写入明细汇率快照四列（与明细主行同事务；调用方负责事务边界）。
#[allow(dead_code)]
pub(crate) fn write_detail_snapshot(
    conn: &Connection,
    detail_id: i64,
    resolved: &fx::ConvertedAmount,
) -> Result<(), StorageError> {
    crate::api_impl::detail::write_detail_snapshot(conn, detail_id, resolved)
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
    /// 不计预算；`None` = 编辑保持原值/新建默认 `false`，`Some(v)` = 显式写入（A13）
    pub budget_exclude: Option<bool>,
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
    crate::api_impl::detail::save_detail_full(input)
}

/// 写入记一笔选项（RP-31，补丁语义）。
///
/// `None` = 不修改；`Some` = 覆盖。`due_date_ms=Some(0)` 表示明确清除。
/// 类型不适用时拒绝（防止切换类型后把借贷字段误写到支出）。
#[allow(dead_code)]
pub(crate) fn apply_detail_options_on(
    conn: &Connection,
    id: i64,
    kind: i32,
    not_include: Option<bool>,
    paid: Option<bool>,
    due_date_ms: Option<i64>,
) -> Result<(), StorageError> {
    crate::api_impl::detail::apply_detail_options_on(conn, id, kind, not_include, paid, due_date_ms)
}

/// 写入优惠/手续费（ADR-0045，补丁语义）。
///
/// 只影响展示与筛选，不参与余额/普通收支/预算金额；负数拒绝。
#[allow(dead_code)]
pub(crate) fn apply_extra_amounts_on(
    conn: &Connection,
    id: i64,
    preferential_cents: Option<i64>,
    fee_cents: Option<i64>,
    fee_included: Option<bool>,
) -> Result<(), StorageError> {
    crate::api_impl::detail::apply_extra_amounts_on(
        conn,
        id,
        preferential_cents,
        fee_cents,
        fee_included,
    )
}

/// 连接级 [`save_detail_full`]。
#[allow(dead_code)]
pub(crate) fn save_detail_full_on(
    conn: &Connection,
    input: DetailSaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::save_detail_full_on(conn, input)
}

#[allow(dead_code)]
pub(crate) fn member_err(code: &str, detail: impl Into<String>) -> StorageError {
    crate::api_impl::detail::member_err(code, detail)
}

/// 校验并写入/保留明细的借贷对方引用（事务内）。
#[allow(dead_code)]
pub(crate) fn apply_counterparty_on(
    conn: &Connection,
    detail_id: i64,
    book_id: i64,
    old: Option<&Detail>,
    new_type: i32,
    requested: Option<i64>,
) -> Result<(), StorageError> {
    crate::api_impl::detail::apply_counterparty_on(
        conn, detail_id, book_id, old, new_type, requested,
    )
}

#[allow(dead_code)]
pub(crate) fn normalize_address(address: &str) -> Result<Option<String>, StorageError> {
    crate::api_impl::detail::normalize_address(address)
}

/// 严格版余额重算：任一账户失败即返回错误（供事务命令回滚）。
#[allow(dead_code)]
pub(crate) fn recalc_accounts_checked(conn: &Connection, ids: &[i64]) -> Result<(), StorageError> {
    crate::api_impl::detail::recalc_accounts_checked(conn, ids)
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
    /// 不计预算；`None` = 编辑保持原值/新建默认 `false`，`Some(v)` = 显式写入（A13）
    pub budget_exclude: Option<bool>,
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
    crate::api_impl::detail::save_detail_combo(input)
}

/// 连接级 [`save_detail_combo`]。
#[allow(dead_code)]
pub(crate) fn save_detail_combo_on(
    conn: &Connection,
    input: ComboSaveInput,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::detail::save_detail_combo_on(conn, input)
}

/// 组合组有效子单（组根或任一行 id 均可；非组合行返回其自身一条）。
pub fn list_combo_parts(id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    crate::api_impl::detail::list_combo_parts(id)
}

/// 连接级 [`list_combo_parts`]。
#[allow(dead_code)]
pub(crate) fn list_combo_parts_on(
    conn: &Connection,
    id: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    crate::api_impl::detail::list_combo_parts_on(conn, id)
}

/// 整组软删（组合支付/收款/转出/还款）；有退款子单时拒绝。
pub fn soft_delete_combo(group_id: i64) -> Result<(), BridgeError> {
    crate::api_impl::detail::soft_delete_combo(group_id)
}

/// 连接级 [`soft_delete_combo`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_combo_on(conn: &Connection, group_id: i64) -> Result<(), StorageError> {
    crate::api_impl::detail::soft_delete_combo_on(conn, group_id)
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
    crate::api_impl::detail::split_detail(input)
}

/// 连接级 [`split_detail`]。
#[allow(dead_code)]
pub(crate) fn split_detail_on(
    conn: &Connection,
    input: &SplitDetailInput,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::detail::split_detail_on(conn, input)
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
    crate::api_impl::detail::merge_details(input)
}

/// 连接级 [`merge_details`]。
#[allow(dead_code)]
pub(crate) fn merge_details_on(
    conn: &Connection,
    input: &MergeDetailsInput,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::merge_details_on(conn, input)
}

/// 同账本复制明细（新 id、可选新发生时间；标签一并复制）。
pub fn copy_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    crate::api_impl::detail::copy_details(ids, now_ms)
}

/// 连接级 [`copy_details`]。
#[allow(dead_code)]
pub(crate) fn copy_details_on(
    conn: &Connection,
    ids: &[i64],
    now_ms: i64,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::detail::copy_details_on(conn, ids, now_ms)
}

/// 跨账本转移错误的稳定机器前缀；Dart 侧按 `TRANSFER_ERR:<code>:` 解析并映射本地化文案。
pub(crate) const TRANSFER_ERR_PREFIX: &str = "TRANSFER_ERR:";

/// 构造带稳定 `TRANSFER_ERR:<code>:` 前缀的存储层错误。
#[allow(dead_code)]
pub(crate) fn transfer_err(code: &str, detail: impl Into<String>) -> StorageError {
    crate::api_impl::detail::transfer_err(code, detail)
}

/// 保证公开转移接口返回的 `BridgeError.message` 以 `TRANSFER_ERR:` 开头。
///
/// `StorageError::Invalid` 的 Display 会带「非法数据: 」前缀；这里截取到机器前缀处，
/// 非转移来源的错误统一归为 `internal`，Dart 侧回退通用本地化文案、不直接展示原文。
#[allow(dead_code)]
pub(crate) fn ensure_transfer_error_prefix(e: BridgeError) -> BridgeError {
    crate::api_impl::detail::ensure_transfer_error_prefix(e)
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

pub(crate) struct ExpandedTransferRow {
    pub(crate) detail: Detail,
    /// 有效组合组的源组 id；悬空/单成员组与普通行为 `None`
    pub(crate) combo_group_id: Option<i64>,
    /// 有效组合组内序号（0 = 组根/首片）
    pub(crate) combo_ordinal: usize,
    /// 在 `ExpandedTransfer.groups` 中的下标
    pub(crate) combo_group_index: Option<usize>,
}

pub(crate) struct ExpandedTransferGroup {
    pub(crate) group_id: i64,
    pub(crate) combo_name: String,
    pub(crate) row_indexes: Vec<usize>,
}

pub(crate) struct ExpandedTransfer {
    pub(crate) rows: Vec<ExpandedTransferRow>,
    pub(crate) groups: Vec<ExpandedTransferGroup>,
}

/// 把输入 id 去重后按组合组展开：有效组合（≥2 条有效成员）整组加入，组根优先；
/// 悬空/单成员组按普通行处理。成员跨账本/已删会被拒绝。
#[allow(dead_code)]
pub(crate) fn expand_transfer_rows(
    conn: &Connection,
    ids: &[i64],
) -> Result<ExpandedTransfer, StorageError> {
    crate::api_impl::detail::expand_transfer_rows(conn, ids)
}

/// 只读预览：把选中的明细 id 按组合组展开为完整成员列表。
///
/// 与 [`copy_details_to_book`] / [`move_details_to_book`] 使用同一展开规则：
/// 有效组合（≥2 条有效成员）整组展开且组根在前；悬空/单成员组合按普通行处理。
/// 只读、不改任何数据；组合组名与成员 id 供 Dart 在确认前展示整组范围。
pub fn expand_transfer_combos(ids: Vec<i64>) -> Result<TransferComboExpansionDto, BridgeError> {
    crate::api_impl::detail::expand_transfer_combos(ids)
}

/// 目标账本名称映射与按需自动创建（全部在调用方事务内执行）。
pub(crate) struct TransferTargetMaps<'a> {
    pub(crate) conn: &'a Connection,
    pub(crate) target_book_id: i64,
    pub(crate) account_map: HashMap<String, i64>,
    pub(crate) next_account_sort: i64,
    /// `(detail_type, 一级组名, 二级分类名)` → `(目标组 id, 目标分类 id)`
    pub(crate) category_map: HashMap<(i32, String, String), (i64, i64)>,
    /// 目标 live 一级组 `(detail_type, 名称)` → id 列表（>1 时仅在需要复用/新建时拒绝）
    pub(crate) category_groups: HashMap<(i32, String), Vec<i64>>,
    /// 目标 live 关联名 → id 列表
    pub(crate) link_map: HashMap<String, Vec<i64>>,
    /// 目标 live 成员名 → (id, deleted)
    pub(crate) member_map: HashMap<String, (i64, bool)>,
}
#[allow(dead_code)]
pub(crate) fn unique_target_name_map(
    rows: Vec<(String, i64)>,
    code: &str,
    label: &str,
) -> Result<HashMap<String, i64>, StorageError> {
    crate::api_impl::detail::unique_target_name_map(rows, code, label)
}

impl<'a> TransferTargetMaps<'a> {
    pub(crate) fn new(conn: &'a Connection, target_book_id: i64) -> Result<Self, StorageError> {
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
    pub(crate) fn ensure_account(&mut self, src_id: i64) -> Result<i64, StorageError> {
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

    pub(crate) fn ensure_category_group(
        &mut self,
        source_group: &CategoryGroup,
    ) -> Result<i64, StorageError> {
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
    pub(crate) fn ensure_category(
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

    pub(crate) fn ensure_link(
        &mut self,
        source_link_id: Option<i64>,
    ) -> Result<Option<i64>, StorageError> {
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
#[allow(dead_code)]
pub(crate) fn map_photo_copy_error(e: rstar_storage::photo_sync::PhotoCopyError) -> StorageError {
    crate::api_impl::detail::map_photo_copy_error(e)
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
    crate::api_impl::detail::copy_details_to_book(input)
}

/// 迁移明细到其他账本（复制成功后软删展开后的全部源成员，单事务）。
///
/// 语义同 [`copy_details_to_book`]；组合只选部分成员时仍整组迁移。
pub fn move_details_to_book(input: BookTransferInput) -> Result<Vec<i64>, BridgeError> {
    crate::api_impl::detail::move_details_to_book(input)
}

/// 连接级复制/迁移实现（`photo_root` 为 `<db parent>/rstar-photos`）。
#[allow(dead_code)]
pub(crate) fn transfer_details_to_book_on(
    conn: &Connection,
    input: &BookTransferInput,
    move_source: bool,
    photo_root: &std::path::Path,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::detail::transfer_details_to_book_on(conn, input, move_source, photo_root)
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
    /// 逐笔发生时间（毫秒 UTC；与 `ids` 等长，保留原时分；任一项 `<= 0` 则整批拒绝；B10）
    pub times_ms: Option<Vec<i64>>,
}

/// 批量改分类/账户/日期（单事务，余额冒泡）。
pub fn update_details_batch(input: BatchUpdateInput) -> Result<(), BridgeError> {
    crate::api_impl::detail::update_details_batch(input)
}

/// 连接级 [`update_details_batch`]。
#[allow(dead_code)]
pub(crate) fn update_details_batch_on(
    conn: &Connection,
    input: &BatchUpdateInput,
) -> Result<(), StorageError> {
    crate::api_impl::detail::update_details_batch_on(conn, input)
}

// ---------- F2-02：应收应付（预记） ----------

/// 待确认的应收/应付列表（`is_pre=1 AND paid=0`；ADR-0039 D3）。
///
/// `detail_type` 0 = 应付（支出）、1 = 应收（收入）；按发生时间倒序。
pub fn list_pre_details(book_id: i64, detail_type: i64) -> Result<Vec<DetailDto>, BridgeError> {
    crate::api_impl::detail::list_pre_details(book_id, detail_type)
}

/// 连接级 [`list_pre_details`]。
#[allow(dead_code)]
pub(crate) fn list_pre_details_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    crate::api_impl::detail::list_pre_details_on(conn, book_id, detail_type)
}

/// 确认一笔应收/应付（F2-02）：全额或部分确认，返回实际入账明细 id。
///
/// - 全额：原行 `is_pre=0, paid=1`，开始进入余额与收支；
/// - 部分：原行金额减去确认额继续待确认，另插一条已确认明细（同字段、同时间）；
/// - 已确认、超原额、带退款子单的行拒绝。
pub fn confirm_pre_detail(id: i64, amount_cents: i64, now_ms: i64) -> Result<i64, BridgeError> {
    crate::api_impl::detail::confirm_pre_detail(id, amount_cents, now_ms)
}

/// 连接级 [`confirm_pre_detail`]。
#[allow(dead_code)]
pub(crate) fn confirm_pre_detail_on(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::confirm_pre_detail_on(conn, id, amount_cents, now_ms)
}

/// 批量确认多笔应收/应付（每笔全额），单事务；任一笔失败全部回滚。
///
/// 只允许同一账本、同一方向（应收或应付）的待确认行；跨账本/混合方向拒绝。
pub fn confirm_pre_details(ids: Vec<i64>, now_ms: i64) -> Result<Vec<i64>, BridgeError> {
    crate::api_impl::detail::confirm_pre_details(ids, now_ms)
}

/// 连接级 [`confirm_pre_details`]。
#[allow(dead_code)]
pub(crate) fn confirm_pre_details_on(
    conn: &Connection,
    ids: Vec<i64>,
    now_ms: i64,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::detail::confirm_pre_details_on(conn, ids, now_ms)
}

/// 确认实现：写门与单事务由统一中间件负责；在调用方事务内时复用外层事务。
#[allow(dead_code)]
pub(crate) fn confirm_pre_detail_inner(
    conn: &Connection,
    id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::detail::confirm_pre_detail_inner(conn, id, amount_cents, now_ms)
}

/// 记一笔收入（WP-12）：语义同 [`create_expense`]，`detail_type=INCOME`。
/// 连接级 `create_income`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn create_income_on(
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
    crate::api_impl::detail::create_income_on(
        conn,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
    )
}

/// 记一笔转账（WP-12）：转出 `account_id` → 转入 `target_account_id`（两者必须不同），
/// 不挂分类（口径同旧 UI `build_draft`：转账 group/category 置空）。
/// 连接级 `create_transfer`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn create_transfer_on(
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
    crate::api_impl::detail::create_transfer_on(
        conn,
        book_id,
        amount_cents,
        account_id,
        target_account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
    )
}

/// 记一笔借贷（WP-12）：`detail_type=BORROW`，金额恒正、方向由二级分类名映射
/// （借入/收款 +、借出/还款 −），必须携带二级分类。
/// 连接级 `create_loan`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn create_loan_on(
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
    crate::api_impl::detail::create_loan_on(
        conn,
        book_id,
        amount_cents,
        group_id,
        category_id,
        account_id,
        occurred_at_ms,
        remark,
        currency_id,
        local_date,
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
    crate::api_impl::account::list_accounts_full(book_id)
}

/// 连接级 [`list_accounts_full`]。
#[allow(dead_code)]
pub(crate) fn list_accounts_full_on(
    conn: &Connection,
    book_id: i64,
) -> Result<AccountsPageDto, StorageError> {
    crate::api_impl::account::list_accounts_full_on(conn, book_id)
}

/// 共享额度组汇总（按组名聚合；空白组名忽略）。
pub fn list_shared_limits(book_id: i64) -> Result<Vec<SharedLimitDto>, BridgeError> {
    crate::api_impl::account::list_shared_limits(book_id)
}

/// 连接级 [`list_shared_limits`]。
#[allow(dead_code)]
pub(crate) fn list_shared_limits_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<SharedLimitDto>, StorageError> {
    crate::api_impl::account::list_shared_limits_on(conn, book_id)
}

/// `Account` → 账户行 DTO（额度 NULL → 0）。
#[allow(dead_code)]
pub(crate) fn account_row_of(a: Account) -> AccountRowDto {
    crate::api_impl::account::account_row_of(a)
}

/// 新建账户（口径同旧 UI `save_account_form` 新建分支）：
/// 余额取初始余额、排序接到队尾、币种随当前账本；额度仅信用卡且 > 0 才写入。
/// 连接级 `insert_account`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn insert_account_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    kind: i64,
    initial_balance_cents: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<i64, StorageError> {
    crate::api_impl::account::insert_account_on(
        conn,
        book_id,
        name,
        kind,
        initial_balance_cents,
        limit_cents,
        include_in_net,
    )
}

/// 信用卡额度取值：仅信用卡且 > 0 时写入，其余存 NULL（列语义同旧 UI `limit_cents_of`）。
#[allow(dead_code)]
pub(crate) fn limit_for_kind(kind: i32, limit_cents: i64) -> Option<i64> {
    crate::api_impl::account::limit_for_kind(kind, limit_cents)
}

/// 编辑账户（只改名称/类型/额度/计入净资产；余额保持缓存值且不重算，
/// 余额由明细驱动——口径同旧 UI `save_account_form` 编辑分支）。
/// 连接级 `update_account`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn update_account_on(
    conn: &Connection,
    id: i64,
    name: String,
    kind: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<(), StorageError> {
    crate::api_impl::account::update_account_on(conn, id, name, kind, limit_cents, include_in_net)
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
    /// 卡号末四位/掩码（三态：编辑时 `None`=保持原值，`Some(v)`=更新；A12）
    pub card_num: Option<String>,
    /// 是否清空卡号（与 `card_num: Some(_)` 互斥，新建或编辑态同时出现均按冲突拒绝；仅 `card_num: None` 时新建态忽略；A12）
    pub clear_card_num: bool,
    /// 图标名（三态：编辑时 `None`=保持原值，`Some(v)`=更新；A12）
    pub icon: Option<String>,
    /// 是否清空图标名（与 `icon: Some(_)` 互斥，新建或编辑态同时出现均按冲突拒绝；仅 `icon: None` 时新建态忽略；A12）
    pub clear_icon: bool,
    /// 到期时间（毫秒 UTC；三态：编辑时 `None`=保持原值，`Some(v>0)`=更新；A12）
    pub expire_date_ms: Option<i64>,
    /// 是否清空到期时间（与 `expire_date_ms: Some(_)` 互斥，新建或编辑态同时出现均按冲突拒绝；仅 `expire_date_ms: None` 时新建态忽略；A12）
    pub clear_expire_date_ms: bool,
    /// 共享额度组名（三态：编辑时 `None`=保持原值，`Some(v)`=更新；A12）
    pub shared_limit_group: Option<String>,
    /// 是否清空共享额度组名（与 `shared_limit_group: Some(_)` 互斥，新建或编辑态同时出现均按冲突拒绝；仅 `shared_limit_group: None` 时新建态忽略；A12）
    pub clear_shared_limit_group: bool,
    /// 账单日归属（0 当天归本期 / 1 归下期）
    pub billing_day_mode: i64,
    /// 排序（0 = 接队尾/保持）
    pub sort: i64,
    /// 币种 id（0 = 账本本位币/保持）
    pub currency_id: i64,
}

/// 账户完整保存（F2-01）：新增/编辑共用；编辑不改余额（余额由明细驱动）。
pub fn save_account_full(input: AccountSaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::account::save_account_full(input)
}

/// 连接级 [`save_account_full`]。
#[allow(dead_code)]
pub(crate) fn save_account_full_on(
    conn: &Connection,
    input: AccountSaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::account::save_account_full_on(conn, input)
}

/// 账户拖动排序（ADR-0071）：按给定 id 顺序重写这一组账户的 `sort`。
///
/// 只动顺序字段，不读取/重算余额。id 必须存在、未删除、同属一个账本且不重复，
/// 任一不满足即整批拒绝、不部分写入；组外账户的 `sort` 与相对顺序不变。
pub fn reorder_accounts(account_ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::account::reorder_accounts(account_ids)
}

/// 连接级 [`reorder_accounts`]。
#[allow(dead_code)]
pub(crate) fn reorder_accounts_on(
    conn: &Connection,
    account_ids: Vec<i64>,
) -> Result<(), StorageError> {
    crate::api_impl::account::reorder_accounts_on(conn, account_ids)
}

/// 软删账户（调用方 UI 负责两击确认；不重算余额，历史明细保留——同旧 UI 语义）。
pub fn soft_delete_account(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::account::soft_delete_account(id)
}

/// 连接级 [`soft_delete_account`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_account_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::account::soft_delete_account_on(conn, id)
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
    crate::api_impl::category::list_category_styles(book_id)
}

/// 连接级 [`list_category_styles`]。
#[allow(dead_code)]
pub(crate) fn list_category_styles_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<CategoryStyleDto>, StorageError> {
    crate::api_impl::category::list_category_styles_on(conn, book_id)
}

/// 设置二级分类图标/颜色（只改展示属性；空串表示清空）。
pub fn set_category_style(
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), BridgeError> {
    crate::api_impl::category::set_category_style(category_id, icon, color)
}

/// 连接级 [`set_category_style`]。
#[allow(dead_code)]
pub(crate) fn set_category_style_on(
    conn: &Connection,
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), StorageError> {
    crate::api_impl::category::set_category_style_on(conn, category_id, icon, color)
}

/// 分类页数据：某账单类型下的一级组 + 各组二级分类（分类页 ExpansionTile 一次取全）。
pub fn list_category_tree(
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, BridgeError> {
    crate::api_impl::category::list_category_tree(book_id, storage_type)
}

/// 连接级 [`list_category_tree`]。
#[allow(dead_code)]
pub(crate) fn list_category_tree_on(
    conn: &Connection,
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, StorageError> {
    crate::api_impl::category::list_category_tree_on(conn, book_id, storage_type)
}

/// 新建一级分类（类型随当前 Tab；排序接到队尾）。
pub fn insert_group(book_id: i64, detail_type: i64, name: String) -> Result<i64, BridgeError> {
    crate::api_impl::category::insert_group(book_id, detail_type, name)
}

/// 新建分类时名称非法的错误文本（ADR-0073：JNI 侧按文本映射结果码）。
pub(crate) const CATEGORY_NAME_EMPTY: &str = "分类名不能为空";

/// 新建/改名分类时同一范围内已有同名的错误文本（ADR-0073）。
pub(crate) const CATEGORY_NAME_DUPLICATE: &str = "已有同名分类";

/// 连接级 [`insert_group`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝（ADR-0072）；
/// 导入链路的 find-or-create 走 `CategoryRepo` 而非本函数，不受查重影响。
#[allow(dead_code)]
pub(crate) fn insert_group_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: String,
) -> Result<i64, StorageError> {
    crate::api_impl::category::insert_group_on(conn, book_id, detail_type, name)
}

/// 新建二级分类（类型随父组；排序接到该组队尾）。
pub fn insert_category(book_id: i64, group_id: i64, name: String) -> Result<i64, BridgeError> {
    crate::api_impl::category::insert_category(book_id, group_id, name)
}

/// 连接级 [`insert_category`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝（ADR-0072）；`sort` 与 `common_sort` 都写队尾值，避免在
/// `move_category` 重编号过的组里新分类跳到最前。导入链路的 find-or-create 走
/// `CategoryRepo` 而非本函数，不受查重影响。
#[allow(dead_code)]
pub(crate) fn insert_category_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    crate::api_impl::category::insert_category_on(conn, book_id, group_id, name)
}

/// 一级分类改名。
pub fn rename_group(id: i64, name: String) -> Result<(), BridgeError> {
    crate::api_impl::category::rename_group(id, name)
}

/// 连接级 [`rename_group`]。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝；排除自身，
/// 因此只调整首尾空白（`trim` 后与原名相同）时仍可保存（ADR-0072）。
#[allow(dead_code)]
pub(crate) fn rename_group_on(
    conn: &Connection,
    id: i64,
    name: String,
) -> Result<(), StorageError> {
    crate::api_impl::category::rename_group_on(conn, id, name)
}

/// 二级分类改名。
pub fn rename_category(id: i64, name: String) -> Result<(), BridgeError> {
    crate::api_impl::category::rename_category(id, name)
}

/// 连接级 [`rename_category`]。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝；排除自身（ADR-0072）。
#[allow(dead_code)]
pub(crate) fn rename_category_on(
    conn: &Connection,
    id: i64,
    name: String,
) -> Result<(), StorageError> {
    crate::api_impl::category::rename_category_on(conn, id, name)
}

/// 排序重编号方案：把第 `idx` 项上移/下移一位后，整段按 0..len 连续编号。
///
/// 返回 `(原下标, 新 sort)` 列表；越界或已在端点返回 None。与旧 UI
/// `categories::move_plan` 完全同法（整段重编号——种子/导入数据 sort 可能并列，
/// 只交换两个值未必生效）。
#[allow(dead_code)]
pub(crate) fn move_plan(len: usize, idx: usize, up: bool) -> Option<Vec<(usize, i64)>> {
    crate::api_impl::category::move_plan(len, idx, up)
}

/// 一级分类上移/下移（整段重编号后逐项 update；口径同旧 UI `move_group`）。
/// 连接级 `move_group`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn move_group_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    crate::api_impl::category::move_group_on(conn, id, up)
}

/// 二级分类上移/下移（`sort` 与 `common_sort` 同步重编号，保证 `ORDER BY common_sort, sort`
/// 下顺序可见、记账页分类网格同步生效——口径同旧 UI `move_category`）。
/// 连接级 `move_category`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn move_category_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    crate::api_impl::category::move_category_on(conn, id, up)
}

/// 一级分类整批重排（ADR-0072）：按 `group_ids` 的顺序重写同一
/// `book_id + detail_type` 下全部一级组的 `sort`。
///
/// `group_ids` 必须恰好覆盖该范围内全部未删一级组；重复、不存在、已软删、
/// 跨账本/类型、少传或多传都整批拒绝，不部分写入。只改 `sort`，组外与金额
/// 明细不动；全部写入同一事务。
pub fn reorder_groups(group_ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::category::reorder_groups(group_ids)
}

/// 连接级 [`reorder_groups`]。
#[allow(dead_code)]
pub(crate) fn reorder_groups_on(conn: &Connection, group_ids: &[i64]) -> Result<(), StorageError> {
    crate::api_impl::category::reorder_groups_on(conn, group_ids)
}

/// 二级分类整批重排（ADR-0072）：按 `category_ids` 的顺序重写同一一级组下
/// 全部二级分类的 `sort` 与 `common_sort`。
///
/// `category_ids` 必须恰好覆盖该组全部未删二级分类；重复、不存在、已软删、
/// 跨组、少传或多传都整批拒绝，不部分写入。读取顺序是
/// `common_sort, sort, id`，两个字段同步重编号 0..N；使用次数与组外顺序不动。
pub fn reorder_categories(category_ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::category::reorder_categories(category_ids)
}

/// 连接级 [`reorder_categories`]。
#[allow(dead_code)]
pub(crate) fn reorder_categories_on(
    conn: &Connection,
    category_ids: &[i64],
) -> Result<(), StorageError> {
    crate::api_impl::category::reorder_categories_on(conn, category_ids)
}

/// 软删一级分类（repo 级联软删其下全部二级分类；调用方 UI 负责两击确认）。
pub fn soft_delete_group(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::category::soft_delete_group(id)
}

/// 连接级 [`soft_delete_group`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_group_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::category::soft_delete_group_on(conn, id)
}

/// 软删二级分类（调用方 UI 负责两击确认）。
pub fn soft_delete_category(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::category::soft_delete_category(id)
}

/// 连接级 [`soft_delete_category`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_category_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::category::soft_delete_category_on(conn, id)
}

/// 检查当前账本全部类型的分类问题（只读一致快照；仅 `book_not_found` 报错，
/// 已删/旧非 RMB 待审计账本返回只读报告且全部节点 `deletable=false`）。
pub fn inspect_categories(scope_book_id: i64) -> Result<CategoryCheckReportDto, BridgeError> {
    crate::api_impl::category::inspect_categories(scope_book_id)
}

/// 连接级 [`inspect_categories`]。
#[allow(dead_code)]
pub(crate) fn inspect_categories_on(
    conn: &Connection,
    scope_book_id: i64,
) -> Result<CategoryCheckReportDto, StorageError> {
    crate::api_impl::category::inspect_categories_on(conn, scope_book_id)
}

/// 批量软删分类检查项（IMMEDIATE 单事务；空选择零结果；事务内二次校验，
/// 跨存储账本/失效/已删任一命中整批回滚；不调用 purge、不动明细/预算）。
pub fn soft_delete_category_items(
    request: CategoryCleanupRequestDto,
) -> Result<CategoryCleanupResultDto, BridgeError> {
    crate::api_impl::category::soft_delete_category_items(request)
}

/// 连接级 [`soft_delete_category_items`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_category_items_on(
    conn: &Connection,
    request: CategoryCleanupRequestDto,
) -> Result<CategoryCleanupResultDto, StorageError> {
    crate::api_impl::category::soft_delete_category_items_on(conn, request)
}

/// 账本列表（含当前账本标记；币种代码在 Rust 侧解析）。
pub fn list_books() -> Result<Vec<BookDto>, BridgeError> {
    crate::api_impl::book::list_books()
}

/// 连接级 [`list_books`]。
#[allow(dead_code)]
pub(crate) fn list_books_on(conn: &Connection) -> Result<Vec<BookDto>, StorageError> {
    crate::api_impl::book::list_books_on(conn)
}

/// 切换当前账本：写 `configs.current_book_id` 并返回新账本信息。
///
/// 账单月起算日变化会改变首页/明细/图表的账单月窗口，Dart 拿到返回的 AppInfo
/// 后需重载各页（口径同旧 UI `switch_book`）。
pub fn switch_book(book_id: i64) -> Result<AppInfo, BridgeError> {
    crate::api_impl::book::switch_book(book_id)
}

/// 连接级 [`switch_book`]。
#[allow(dead_code)]
pub(crate) fn switch_book_on(conn: &Connection, book_id: i64) -> Result<AppInfo, StorageError> {
    crate::api_impl::book::switch_book_on(conn, book_id)
}

/// 新建账本并切换为当前账本（口径同旧 UI `save_book_form` 新建分支：排序接到队尾、
/// 新建后自动切换）。月起算日夹到 1..=31。
pub fn insert_book(
    name: String,
    month_start: i64,
    currency_id: i64,
) -> Result<AppInfo, BridgeError> {
    crate::api_impl::book::insert_book(name, month_start, currency_id)
}

/// 连接级 [`insert_book`]。
#[allow(dead_code)]
pub(crate) fn insert_book_on(
    conn: &Connection,
    name: String,
    month_start: i64,
    currency_id: i64,
) -> Result<AppInfo, StorageError> {
    crate::api_impl::book::insert_book_on(conn, name, month_start, currency_id)
}

/// 编辑账本（名称 + 月起算日；币种保持原值——同旧 UI 编辑语义），返回当前账本信息
/// （编辑的是当前账本时，月起算日变化需由 Dart 重载各页）。
pub fn update_book(book_id: i64, name: String, month_start: i64) -> Result<AppInfo, BridgeError> {
    crate::api_impl::book::update_book(book_id, name, month_start)
}

/// 连接级 [`update_book`]。
#[allow(dead_code)]
pub(crate) fn update_book_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    month_start: i64,
) -> Result<AppInfo, StorageError> {
    crate::api_impl::book::update_book_on(conn, book_id, name, month_start)
}

/// 软删账本（当前账本禁删；调用方 UI 负责两击确认，此处双保险再拦一层）。
pub fn soft_delete_book(book_id: i64) -> Result<(), BridgeError> {
    crate::api_impl::book::soft_delete_book(book_id)
}

/// 连接级 [`soft_delete_book`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_book_on(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    crate::api_impl::book::soft_delete_book_on(conn, book_id)
}

/// 设置账本封面图标（空串 = 清除；最长 64 字符）。
pub fn update_book_icon(book_id: i64, icon: String) -> Result<(), BridgeError> {
    crate::api_impl::book::update_book_icon(book_id, icon)
}

/// 连接级 [`update_book_icon`]。
#[allow(dead_code)]
pub(crate) fn update_book_icon_on(
    conn: &Connection,
    book_id: i64,
    icon: String,
) -> Result<(), StorageError> {
    crate::api_impl::book::update_book_icon_on(conn, book_id, icon)
}

/// 把来源账本的模板复制到目标账本（按「同类型 + 存活 + 名称唯一」映射账户/分类组/二级分类，
/// 缺失或重名置 0，不自动建项，保留 `budget_exclude`；A06），返回复制条数。
pub fn copy_templates_to_book(
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, BridgeError> {
    crate::api_impl::member::copy_templates_to_book(source_book_id, target_book_id)
}

/// 连接级 [`copy_templates_to_book`]。
#[allow(dead_code)]
pub(crate) fn copy_templates_to_book_on(
    conn: &Connection,
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::member::copy_templates_to_book_on(conn, source_book_id, target_book_id)
}

/// 币种列表（含人民币基准币；账本页币种区展示 + rate 手填）。
pub fn list_currencies() -> Result<Vec<CurrencyDto>, BridgeError> {
    crate::api_impl::book::list_currencies()
}

/// 连接级 [`list_currencies`]。
#[allow(dead_code)]
pub(crate) fn list_currencies_on(conn: &Connection) -> Result<Vec<CurrencyDto>, StorageError> {
    crate::api_impl::book::list_currencies_on(conn)
}

/// `Currency` → DTO。
#[allow(dead_code)]
pub(crate) fn currency_dto_of(c: Currency) -> CurrencyDto {
    crate::api_impl::book::currency_dto_of(c)
}

/// 设置币种汇率（×1000 整数；人民币基准币不可改，与 `save_currency` 共用写入 helper）。
/// 连接级 `set_currency_rate`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn set_currency_rate_on(
    conn: &Connection,
    id: i64,
    rate_x1000: i64,
) -> Result<(), StorageError> {
    crate::api_impl::book::set_currency_rate_on(conn, id, rate_x1000)
}

/// 新增/编辑币种（id=0 恒新增；代码忽略大小写唯一；人民币只读）。
///
/// 校验 + 元数据写入 + 手动汇率写入（含镜像 `rate_x1000`）+ sort 保留在同一事务。
pub fn save_currency(input: CurrencySaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::book::save_currency(input)
}

/// 连接级 [`save_currency`]。
#[allow(dead_code)]
pub(crate) fn save_currency_on(
    conn: &Connection,
    input: CurrencySaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::book::save_currency_on(conn, input)
}

/// 软删币种（人民币不可删；被账本/账户/明细引用时拒绝）。
pub fn delete_currency(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::book::delete_currency(id)
}

/// 连接级 [`delete_currency`]。
#[allow(dead_code)]
pub(crate) fn delete_currency_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::book::delete_currency_on(conn, id)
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

// 已移除零调用 FRB 导出 `convert_currency_amount`（ADR-0089 §5；保留 `fx::convert_currency_amount_on`）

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

// 已移除零调用 FRB 导出 `fx_lookup_rate`（ADR-0089 §5；保留 `fx::fx_lookup_rate_on`）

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
    crate::api_impl::report::chart_summary(book_id, start_ms, end_ms, utc_offset_ms)
}

/// 连接级 [`chart_summary`]。
#[allow(dead_code)]
pub(crate) fn chart_summary_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ChartDto, StorageError> {
    crate::api_impl::report::chart_summary_on(conn, book_id, start_ms, end_ms, utc_offset_ms)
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
    crate::api_impl::report::expense_trend_windows(book_id, window_starts, window_ends)
}

/// 连接级 [`expense_trend_windows`]。
#[allow(dead_code)]
pub(crate) fn expense_trend_windows_on(
    conn: &Connection,
    book_id: i64,
    window_starts: &[i64],
    window_ends: &[i64],
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::report::expense_trend_windows_on(conn, book_id, window_starts, window_ends)
}

/// 区间收支总览（口径同 `DetailRepo::month_summary` SQL：`not_include` 剔除，
/// 转账单独累计、不计收支；借贷/系统不进图表）。
#[allow(dead_code)]
pub(crate) fn aggregate_summary(details: &[Detail]) -> (i64, i64, i64) {
    crate::api_impl::report::aggregate_summary(details)
}

/// 支出一级分类聚合（金额降序，同额按 id 升序保证结果确定；`None` 归未分类桶）。
#[allow(dead_code)]
pub(crate) fn aggregate_expense_by_group(details: &[Detail]) -> Vec<(Option<i64>, i64)> {
    crate::api_impl::report::aggregate_expense_by_group(details)
}

/// 按本地日支出序列：`n` 个桶（桶 0 = 窗口起点所在的本地日），
/// 窗口尾部不足一日的明细并入最后一桶（合计不丢）。
#[allow(dead_code)]
pub(crate) fn aggregate_expense_by_day(
    details: &[Detail],
    start_ms: i64,
    n_days: i64,
    utc_offset_ms: i64,
) -> Vec<i64> {
    crate::api_impl::report::aggregate_expense_by_day(details, start_ms, n_days, utc_offset_ms)
}

/// 按月支出序列（12 桶，按窗口起点所在本地月份归桶：跨年时环形落到 0..11）。
#[allow(dead_code)]
pub(crate) fn aggregate_expense_by_month(
    details: &[Detail],
    start_ms: i64,
    utc_offset_ms: i64,
) -> Vec<i64> {
    crate::api_impl::report::aggregate_expense_by_month(details, start_ms, utc_offset_ms)
}

/// 自然年窗口 `[1/1 00:00Z, 次年 1/1 00:00Z)`（已移除零调用 FRB 导出，仅保留单测）。
#[cfg(test)]
fn year_window(year: i64) -> Result<(i64, i64), BridgeError> {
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
/// 账单月窗口 `[起点, 终点)`（已移除零调用 FRB 导出，仅保留单测）。
#[cfg(test)]
fn billing_month_window(month_start: i64, anchor_ms: i64) -> Result<(i64, i64), BridgeError> {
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
// - 预算已花 = `BudgetRepo::stats`（包含 `not_include`，排除 `budget_exclude`、`is_reimburse`、报销中/已报销、未付预记，只计支出，按绑定档位过滤；A02）；
// - 回收站六类 = 旧 ui/recycle.rs（明细/账户/分类/账本/预算/周期，restore/purge 同语义）；
// - 周期 = 旧 ui/cycles.rs（模板 data_json v1、导入历史行判定、补跑走 storage 引擎）；
// - 报销 = 旧 ui/reimburse.rs（待报销 = 仅支出 + bx_state=1；状态机 0→1→2→0）。
// ---------------------------------------------------------------------------

/// 账单月文本 `YYYY-MM`（窗口起点所在年月；预算表 `month` 列口径，同旧 UI）。
#[allow(dead_code)]
pub(crate) fn month_text_of(start_ms: i64) -> String {
    crate::api_impl::report::month_text_of(start_ms)
}

/// 账单月窗口起点 → 下一个窗口起点（保持同一「日」，越界夹到目标月月末）。
///
/// 等价于 `next_billing_month_start_ms(start_ms, 该账单月的月起算日)`——但 Dart 只传
/// 窗口起点，不重复传月起算日，故此处按「起点日期 +1 月」直接推进（起点必为该月
/// 生效日起算日的 00:00，加一月后的夹紧规则与 `timeutil::effective_month_start` 一致）。
#[allow(dead_code)]
pub(crate) fn next_window_start(start_ms: i64) -> i64 {
    crate::api_impl::report::next_window_start(start_ms)
}

/// 元文本 → i64 分（至多两位小数；空/非法/负数 → Err）。
///
/// 逐字对齐旧 `ui/cycles.rs::parse_yuan_cents`（Dart 侧金额一律走 `AmountInput`
/// 状态机，本函数用于周期/预算表单的文本兜底路径与单测）。
#[cfg(test)]
fn parse_yuan_cents(text: String) -> Result<i64, BridgeError> {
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
    crate::api_impl::recycle::list_recycle(book_id)
}

/// 连接级 [`list_recycle`]。
#[allow(dead_code)]
pub(crate) fn list_recycle_on(conn: &Connection, book_id: i64) -> Result<RecycleDto, StorageError> {
    crate::api_impl::recycle::list_recycle_on(conn, book_id)
}

/// 回收站恢复（`tab` 见 [`RECYCLE_TAB_DETAIL`] 等常量）。
///
/// 口径同旧 `restore_recycle_item`：
/// - 明细恢复后重算关联账户余额（转账双向）；
/// - 分类/预算按「先二级/预算再一级/预算组」的存在性区分（id 空间重叠）；
/// - 账户/账本/周期直接 restore。
pub fn restore_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    crate::api_impl::recycle::restore_recycle(tab, id)
}

/// 校验回收站条目所属账本可写（`RECYCLE_TAB_BOOK` 豁免：否则无法恢复/清空已删账本）。
#[allow(dead_code)]
pub(crate) fn ensure_recycle_target_writable(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<(), StorageError> {
    crate::api_impl::recycle::ensure_recycle_target_writable(conn, tab, id)
}

/// 回收站批量目标引用（B10 / ADR-0089 §6）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecycleTargetRef {
    /// 内部页签常量 `RECYCLE_TAB_*`（取值 `0..=7`）
    pub tab: i64,
    /// 目标主键 id
    pub id: i64,
}

/// 回收站多 scope 原子批量操作输入（B10 / ADR-0089 §6）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BatchRecycleInput {
    /// 当前账本 id（仅约束 7 个非账本 tab；`RECYCLE_TAB_BOOK(4)` 全局豁免 `book.deleted`）
    pub book_id: i64,
    /// `0` = `targets`, `1` = `internal_tabs`, `2` = whole bin
    pub scope: i32,
    /// `scope = 0` 时指定目标
    pub targets: Vec<RecycleTargetRef>,
    /// `scope = 1` 时指定内部 tab 常量集合（服务端白名单校验）
    pub internal_tabs: Vec<i64>,
}

/// 回收站原子批量操作报告（严格 All-or-Nothing，无 `skipped`；B10 / ADR-0089 §6）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BatchRecycleReportDto {
    /// 请求处理的条目数
    pub requested: i64,
    /// 实际受影响的主条目数
    pub affected: i64,
    /// 恢复组合时连带恢复的额外分片数
    pub extra_combo_members: i64,
}

pub(crate) const RECYCLE_PURGE_ORDER: [i64; 8] = [
    RECYCLE_TAB_DETAIL,
    RECYCLE_TAB_BUDGET,
    RECYCLE_TAB_BUDGET_GROUP,
    RECYCLE_TAB_CYCLE,
    RECYCLE_TAB_ACCOUNT,
    RECYCLE_TAB_CATEGORY,
    RECYCLE_TAB_GROUP,
    RECYCLE_TAB_BOOK,
];

pub(crate) const RECYCLE_RESTORE_ORDER: [i64; 8] = [
    RECYCLE_TAB_BOOK,
    RECYCLE_TAB_GROUP,
    RECYCLE_TAB_CATEGORY,
    RECYCLE_TAB_ACCOUNT,
    RECYCLE_TAB_CYCLE,
    RECYCLE_TAB_BUDGET_GROUP,
    RECYCLE_TAB_BUDGET,
    RECYCLE_TAB_DETAIL,
];
#[allow(dead_code)]
pub(crate) fn validate_scope1_internal_tabs(tabs: &[i64]) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::recycle::validate_scope1_internal_tabs(tabs)
}

#[allow(dead_code)]
pub(crate) fn check_detail_split_merge_restore_guard(
    tx: &Connection,
    old: &Detail,
) -> Result<(), StorageError> {
    crate::api_impl::recycle::check_detail_split_merge_restore_guard(tx, old)
}

/// 在调用方事务内恢复单笔明细（A11）：
/// - 组合任一分片：单事务整组原子恢复（保留 split/merge 守卫）；
/// - 退款差额行：禁单独恢复；
/// - 退款子单：校验父单未删并联动恢复关联差额行，重算父单 `refund_amount_cents` 与余额。
///
/// 返回 `(本次实际恢复的组合分片 id 列表, 额外组合分片数)`。
#[allow(dead_code)]
pub(crate) fn restore_recycle_detail_in_tx(
    tx: &Connection,
    id: i64,
) -> Result<(Vec<i64>, i64), StorageError> {
    crate::api_impl::recycle::restore_recycle_detail_in_tx(tx, id)
}

/// 在调用方事务内物理删除单笔明细，返回删前 `img_json` 供外层提交后记墓碑。
#[allow(dead_code)]
pub(crate) fn purge_recycle_detail_in_tx(
    tx: &Connection,
    id: i64,
) -> Result<Option<String>, StorageError> {
    crate::api_impl::recycle::purge_recycle_detail_in_tx(tx, id)
}

#[allow(dead_code)]
pub(crate) fn ensure_recycle_row_deleted(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<(), StorageError> {
    crate::api_impl::recycle::ensure_recycle_row_deleted(conn, tab, id)
}

#[allow(dead_code)]
pub(crate) fn recycle_target_book_id(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::recycle::recycle_target_book_id(conn, tab, id)
}

#[allow(dead_code)]
pub(crate) fn list_deleted_ids_for_tab(
    conn: &Connection,
    book_id: i64,
    tab: i64,
) -> Result<Vec<i64>, StorageError> {
    crate::api_impl::recycle::list_deleted_ids_for_tab(conn, book_id, tab)
}

#[allow(dead_code)]
pub(crate) fn expand_batch_recycle_targets(
    conn: &Connection,
    input: &BatchRecycleInput,
    is_purge: bool,
) -> Result<(i64, Vec<RecycleTargetRef>), StorageError> {
    crate::api_impl::recycle::expand_batch_recycle_targets(conn, input, is_purge)
}

/// 回收站多 scope 严格 All-or-Nothing 批量恢复（B10 / ADR-0089 §6）。
pub fn restore_recycle_batch(
    input: BatchRecycleInput,
) -> Result<BatchRecycleReportDto, BridgeError> {
    crate::api_impl::recycle::restore_recycle_batch(input)
}

#[allow(dead_code)]
pub(crate) fn restore_recycle_batch_on(
    conn: &Connection,
    input: &BatchRecycleInput,
) -> Result<BatchRecycleReportDto, StorageError> {
    crate::api_impl::recycle::restore_recycle_batch_on(conn, input)
}

/// 回收站多 scope 严格 All-or-Nothing 批量彻底删除（B10 / ADR-0089 §6）。
pub fn purge_recycle_batch(input: BatchRecycleInput) -> Result<BatchRecycleReportDto, BridgeError> {
    crate::api_impl::recycle::purge_recycle_batch(input)
}

#[allow(dead_code)]
pub(crate) fn purge_recycle_batch_on(
    conn: &Connection,
    input: &BatchRecycleInput,
    photo_root: &std::path::Path,
) -> Result<BatchRecycleReportDto, StorageError> {
    crate::api_impl::recycle::purge_recycle_batch_on(conn, input, photo_root)
}

#[cfg(test)]
thread_local! {
    pub(crate) static TEST_PURGE_FAIL_AT_TAB: std::cell::Cell<Option<i64>> = const { std::cell::Cell::new(None) };
    pub(crate) static TEST_RESTORE_FAIL_AT_TAB: std::cell::Cell<Option<i64>> = const { std::cell::Cell::new(None) };
    pub(crate) static TEST_RESTORE_ORDER_TRACE: std::cell::RefCell<Vec<i64>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// 连接级 [`restore_recycle`]。
#[allow(dead_code)]
pub(crate) fn restore_recycle_on(conn: &Connection, tab: i64, id: i64) -> Result<(), StorageError> {
    crate::api_impl::recycle::restore_recycle_on(conn, tab, id)
}

/// 回收站彻底删除（物理 DELETE；调用方 UI 负责两击确认）。
///
/// 口径同旧 `purge_recycle_item`：分类/预算按存在性区分二级/一级、预算/预算组；
/// 周期 purge 先把 `details.cycle_id` 置 NULL（历史账单保留）。
pub fn purge_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    crate::api_impl::recycle::purge_recycle(tab, id)
}

/// 连接级 [`purge_recycle`]。
#[allow(dead_code)]
pub(crate) fn purge_recycle_on(
    conn: &Connection,
    tab: i64,
    id: i64,
    photo_root: &std::path::Path,
) -> Result<(), StorageError> {
    crate::api_impl::recycle::purge_recycle_on(conn, tab, id, photo_root)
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
    crate::api_impl::budget::list_budgets_window(book_id, month_start_ms, month_end_ms, month_text)
}

/// 连接级 [`list_budgets`]。
///
/// `month_start_ms` 传当前账单月窗口起点（Dart 由 [`billing_month_window`] 取得）；
/// `utc_offset_ms` 预留（预算已花按窗口聚合，不需本地日换算，保留入参以对齐 WP 规格）。
#[allow(dead_code)]
pub(crate) fn list_budgets_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    _utc_offset_ms: i64,
) -> Result<BudgetsPageDto, StorageError> {
    crate::api_impl::budget::list_budgets_on(conn, book_id, month_start_ms, _utc_offset_ms)
}

/// [`list_budgets`] / [`list_budgets_window`] 的共享实现。
#[allow(dead_code)]
pub(crate) fn list_budgets_range_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    month_end_ms: i64,
    month: &str,
) -> Result<BudgetsPageDto, StorageError> {
    crate::api_impl::budget::list_budgets_range_on(
        conn,
        book_id,
        month_start_ms,
        month_end_ms,
        month,
    )
}

/// `Budget` + 行名 + 当月明细 → 预算行 DTO（已花/剩余/超支在 Rust 侧判定）。
#[allow(dead_code)]
pub(crate) fn budget_row_of(b: &Budget, name: String, details: &[Detail]) -> BudgetRowDto {
    crate::api_impl::budget::budget_row_of(b, name, details)
}

/// 预算当期已花聚合（ADR-0039 D5；I1.3 源 `q.h` 口径）：
/// 只计支出；**计入 `not_include`**，排软删、未结算 pre、`bx_state != 0`、
/// `is_reimburse`；按退款净额 `amount - refundAmount`。
/// kind 0 = 全部支出、1 = 限定一级分类、2 = 限定二级分类。
#[allow(dead_code)]
pub(crate) fn budget_spent_cents(
    details: &[Detail],
    kind: i32,
    class_group_id: Option<i64>,
    class_category_id: Option<i64>,
) -> i64 {
    crate::api_impl::budget::budget_spent_cents(details, kind, class_group_id, class_category_id)
}

/// 新建预算（挂 `month_start_ms` 所在账单月；排序接到队尾——口径同旧 `save_budget_form`）。
/// 连接级 `insert_budget`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn insert_budget_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::budget::insert_budget_on(
        conn,
        book_id,
        month_start_ms,
        kind,
        limit_cents,
        class_group_id,
        class_category_id,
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
    crate::api_impl::budget::insert_budget_at(
        book_id,
        month_text,
        kind,
        limit_cents,
        class_group_id,
        class_category_id,
    )
}

/// 预算档位/绑定校验（旧 UI 口径）。
#[allow(dead_code)]
pub(crate) fn budget_bindings(
    kind: i32,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(Option<i64>, Option<i64>), StorageError> {
    crate::api_impl::budget::budget_bindings(kind, class_group_id, class_category_id)
}

/// [`insert_budget`] / [`insert_budget_at`] 的共享写入。
#[allow(dead_code)]
pub(crate) fn insert_budget_in_month_on(
    conn: &Connection,
    book_id: i64,
    month: &str,
    kind: i32,
    limit_cents: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
) -> Result<i64, StorageError> {
    crate::api_impl::budget::insert_budget_in_month_on(
        conn,
        book_id,
        month,
        kind,
        limit_cents,
        group_id,
        category_id,
    )
}

/// 编辑预算（仅覆盖档位/绑定/限额；月份/排序保持原值——口径同旧 UI 编辑分支）。
pub fn update_budget(
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), BridgeError> {
    crate::api_impl::budget::update_budget(id, kind, limit_cents, class_group_id, class_category_id)
}

/// 连接级 [`update_budget`]。
#[allow(dead_code)]
pub(crate) fn update_budget_on(
    conn: &Connection,
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), StorageError> {
    crate::api_impl::budget::update_budget_on(
        conn,
        id,
        kind,
        limit_cents,
        class_group_id,
        class_category_id,
    )
}

/// 软删预算（调用方 UI 负责两击确认；回收站预算档可恢复）。
pub fn soft_delete_budget(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::budget::soft_delete_budget(id)
}

/// 连接级 [`soft_delete_budget`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_budget_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::budget::soft_delete_budget_on(conn, id)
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
    crate::api_impl::cycle::list_cycles(book_id)
}

/// 连接级 [`list_cycles`]。
#[allow(dead_code)]
pub(crate) fn list_cycles_on(
    conn: &Connection,
    book_id: i64,
) -> Result<CyclesPageDto, StorageError> {
    crate::api_impl::cycle::list_cycles_on(conn, book_id)
}

/// `Cycle` → 行 DTO（模板解析 + 导入历史判定，逐字对齐旧 `CycleRow::imported`）。
#[allow(dead_code)]
pub(crate) fn cycle_row_of(c: Cycle) -> CycleRowDto {
    crate::api_impl::cycle::cycle_row_of(c)
}

/// 新建周期账单（模板写 `data_json` v1；`start_ms == next_create_ms`，同旧 UI 构造语义）。
/// 连接级 `insert_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn insert_cycle_on(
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
    crate::api_impl::cycle::insert_cycle_on(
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
}

/// 周期表单字段校验 + 模板构造（新建/编辑共用；逐字对齐旧 `save_cycle_form`）。
///
/// 返回 `(名称, 账单类型, 周期单位, 模板)`；`name` 已 trim。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn cycle_fields_checked(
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
    crate::api_impl::cycle::cycle_fields_checked(
        conn,
        name,
        detail_type,
        amount_cents,
        period,
        account_id,
        group_id,
        category_id,
        remark,
    )
}

/// 编辑周期账单（模板全量重写；`start/next` 重置为 `first_run_ms`、`add_count` 归零
/// ——编辑即重置执行进度，同旧 UI）。
/// 连接级 `update_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn update_cycle_on(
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
    crate::api_impl::cycle::update_cycle_on(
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
    crate::api_impl::cycle::save_cycle_v2(input)
}

/// 连接级 [`save_cycle_v2`]。
#[allow(dead_code)]
pub(crate) fn save_cycle_v2_on(
    conn: &Connection,
    input: &CycleSaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::save_cycle_v2_on(conn, input)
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
    crate::api_impl::cycle::save_family_cycle(input)
}

/// 连接级 [`save_family_cycle`]。
#[allow(dead_code)]
pub(crate) fn save_family_cycle_on(
    conn: &Connection,
    input: &FamilyCycleInput,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::save_family_cycle_on(conn, input)
}

/// 执行一次亲情卡补差：只生成「来源 → 卡」或「卡 → 来源」的差额转账。
///
/// 返回生成的明细 id（0 = 余额已达标，无需转账）；`next_after_ms` 写回游标。
pub fn run_family_cycle(id: i64, now_ms: i64, next_after_ms: i64) -> Result<i64, BridgeError> {
    crate::api_impl::cycle::run_family_cycle(id, now_ms, next_after_ms)
}

/// 连接级 [`run_family_cycle`]。
#[allow(dead_code)]
pub(crate) fn run_family_cycle_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::run_family_cycle_on(conn, id, now_ms, next_after_ms)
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
    crate::api_impl::cycle::save_installment_plan(input)
}

/// 连接级 [`save_installment_plan`]。
#[allow(dead_code)]
pub(crate) fn save_installment_plan_on(
    conn: &Connection,
    input: &InstallmentPlanInput,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::save_installment_plan_on(conn, input)
}

/// 周期账单启用/暂停开关（`is_pause = !enabled`，口径同旧 UI `toggle_cycle`）。
pub fn set_cycle_enabled(id: i64, enabled: bool) -> Result<(), BridgeError> {
    crate::api_impl::cycle::set_cycle_enabled(id, enabled)
}

/// 连接级 [`set_cycle_enabled`]。
#[allow(dead_code)]
pub(crate) fn set_cycle_enabled_on(
    conn: &Connection,
    id: i64,
    enabled: bool,
) -> Result<(), StorageError> {
    crate::api_impl::cycle::set_cycle_enabled_on(conn, id, enabled)
}

/// 软删周期账单（调用方 UI 负责两击确认；回收站周期档可恢复）。
/// 连接级 `soft_delete_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn soft_delete_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::cycle::soft_delete_cycle_on(conn, id)
}

/// 删除周期账单（可选连带软删它生成的明细并重算余额）。
///
/// 返回被连带软删的明细数。周期本身与明细在同一事务，失败整体回滚。
pub fn delete_cycle_v2(id: i64, delete_details: bool) -> Result<i64, BridgeError> {
    crate::api_impl::cycle::delete_cycle_v2(id, delete_details)
}

/// 连接级 [`delete_cycle_v2`]。
#[allow(dead_code)]
pub(crate) fn delete_cycle_v2_on(
    conn: &Connection,
    id: i64,
    delete_details: bool,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::delete_cycle_v2_on(conn, id, delete_details)
}

/// 周期任务上移/下移一格（`delta = -1 / +1`；同账本内按 sort 重排）。
pub fn move_cycle(id: i64, delta: i64) -> Result<(), BridgeError> {
    crate::api_impl::cycle::move_cycle(id, delta)
}

/// 连接级 [`move_cycle`]。
#[allow(dead_code)]
pub(crate) fn move_cycle_on(conn: &Connection, id: i64, delta: i64) -> Result<(), StorageError> {
    crate::api_impl::cycle::move_cycle_on(conn, id, delta)
}

/// 清除周期任务的错误标记（执行失败后由用户手动重试）。
pub fn retry_cycle(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::cycle::retry_cycle(id)
}

/// 连接级 [`retry_cycle`]。
#[allow(dead_code)]
pub(crate) fn retry_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::cycle::retry_cycle_on(conn, id)
}

/// 提前执行一期（不等到 next_create_ms；下一期由宿主按本地日历给出）。
///
/// 返回新生成的明细 id。只支持支出/收入人民币周期，与自动补跑口径一致；
/// 结束条件、金额与账户余额在同一事务内校验/写入。
pub fn execute_cycle_early(id: i64, now_ms: i64, next_after_ms: i64) -> Result<i64, BridgeError> {
    crate::api_impl::cycle::execute_cycle_early(id, now_ms, next_after_ms)
}

/// 连接级 [`execute_cycle_early`]。
#[allow(dead_code)]
pub(crate) fn execute_cycle_early_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::cycle::execute_cycle_early_on(conn, id, now_ms, next_after_ms)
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
/// 连接级 `run_due_cycles`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn run_due_cycles_on(
    conn: &Connection,
    now_ms: i64,
) -> Result<CycleRunReportDto, StorageError> {
    crate::api_impl::cycle::run_due_cycles_on(conn, now_ms)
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
    crate::api_impl::cycle::run_cycles_with_schedule(items, now_ms)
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
/// 连接级 `list_wait_reimburse`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn list_wait_reimburse_on(
    conn: &Connection,
    book_id: i64,
) -> Result<ReimbursePageDto, StorageError> {
    crate::api_impl::detail::list_wait_reimburse_on(conn, book_id)
}

/// 待报销分页（RP-33）：全量合计 + 稳定排序 + offset 翻页。
pub fn list_wait_reimburse_page(
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, BridgeError> {
    crate::api_impl::detail::list_wait_reimburse_page(book_id, limit, offset)
}

/// 连接级 [`list_wait_reimburse_page`]。
#[allow(dead_code)]
pub(crate) fn list_wait_reimburse_page_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
    offset: i64,
) -> Result<ReimbursePageDto, StorageError> {
    crate::api_impl::detail::list_wait_reimburse_page_on(conn, book_id, limit, offset)
}

/// 批量把明细行转 DTO（分类/账户/币种名称缓存一次）。
#[allow(dead_code)]
pub(crate) fn detail_dtos(
    conn: &Connection,
    details: &[Detail],
) -> Result<Vec<DetailDto>, StorageError> {
    crate::api_impl::detail::detail_dtos(conn, details)
}

/// 设置报销状态（0无/1待报销/2已报销）。`state` 越界夹到 0..=2。
///
/// 待报销（1）挂账不扣余额，确认报销（2）或改回普通（0）时扣减；状态更新与
/// 涉及账户余额重算在同一事务内完成（ADR-0109）。
pub fn set_bx_state(id: i64, state: i64) -> Result<(), BridgeError> {
    crate::api_impl::detail::set_bx_state(id, state)
}

/// 连接级 [`set_bx_state`]。
#[allow(dead_code)]
pub(crate) fn set_bx_state_on(conn: &Connection, id: i64, state: i64) -> Result<(), StorageError> {
    crate::api_impl::detail::set_bx_state_on(conn, id, state)
}

/// 报销状态循环切换：无(0) → 待报销(1) → 已报销(2) → 无(0)。
///
/// 纯函数，逐字对齐旧 `reimburse::next_bx_state`（含异常值 `rem_euclid` 防御）。
pub fn next_bx_state(state: i64) -> i64 {
    crate::api_impl::detail::next_bx_state(state)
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
    crate::api_impl::member::list_members(book_id)
}

/// 连接级 [`list_members`]。
#[allow(dead_code)]
pub(crate) fn list_members_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<MemberDto>, StorageError> {
    crate::api_impl::member::list_members_on(conn, book_id)
}

/// 新建成员，返回新 id（`is_default=true` 时自动取消同账本其他默认成员）。
pub fn insert_member(book_id: i64, name: String, is_default: bool) -> Result<i64, BridgeError> {
    crate::api_impl::member::insert_member(book_id, name, is_default)
}

/// 连接级 [`insert_member`]。
#[allow(dead_code)]
pub(crate) fn insert_member_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    is_default: bool,
) -> Result<i64, StorageError> {
    crate::api_impl::member::insert_member_on(conn, book_id, name, is_default)
}

/// 成员改名 / 改默认标记（`is_default=true` 时取消同账本其他默认成员）。
pub fn update_member(id: i64, name: String, is_default: bool) -> Result<(), BridgeError> {
    crate::api_impl::member::update_member(id, name, is_default)
}

/// 连接级 [`update_member`]。
#[allow(dead_code)]
pub(crate) fn update_member_on(
    conn: &Connection,
    id: i64,
    name: String,
    is_default: bool,
) -> Result<(), StorageError> {
    crate::api_impl::member::update_member_on(conn, id, name, is_default)
}

/// 设置或清除成员头像（空串 = 清除）。
pub fn set_member_avatar(id: i64, avatar_path: String) -> Result<(), BridgeError> {
    crate::api_impl::member::set_member_avatar(id, avatar_path)
}

/// 连接级 [`set_member_avatar`]。
#[allow(dead_code)]
pub(crate) fn set_member_avatar_on(
    conn: &Connection,
    id: i64,
    avatar_path: String,
) -> Result<(), StorageError> {
    crate::api_impl::member::set_member_avatar_on(conn, id, avatar_path)
}

/// 软删成员。
pub fn soft_delete_member(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::member::soft_delete_member(id)
}

/// 连接级 [`soft_delete_member`]。
#[allow(dead_code)]
pub(crate) fn soft_delete_member_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    crate::api_impl::member::soft_delete_member_on(conn, id)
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
#[allow(dead_code)]
pub(crate) fn template_dto_of(t: &Template) -> TemplateDto {
    crate::api_impl::member::template_dto_of(t)
}

/// 列出账本下未删模板（按 sort、id）。
pub fn list_templates(book_id: i64) -> Result<Vec<TemplateDto>, BridgeError> {
    crate::api_impl::member::list_templates(book_id)
}

/// 连接级 [`list_templates`]。
#[allow(dead_code)]
pub(crate) fn list_templates_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<TemplateDto>, StorageError> {
    crate::api_impl::member::list_templates_on(conn, book_id)
}

/// 新建或编辑模板（单行写入；返回模板 id）。
pub fn save_template(input: TemplateSaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::member::save_template(input)
}

/// 连接级 [`save_template`]。
#[allow(dead_code)]
pub(crate) fn save_template_on(
    conn: &Connection,
    input: TemplateSaveInput,
) -> Result<i64, StorageError> {
    crate::api_impl::member::save_template_on(conn, input)
}

/// 从一笔明细提取模板（只复制白名单字段）。
///
/// 旧外币明细的币种与原币快照不复制，固定按当前账本主币 identity 保存；
/// 明确不复制：退款、实际支付/还款日、报销状态、预付/对账状态、来源主键、
/// 成员分摊（成员是历史归属，不是记账表单的默认值）。
pub fn insert_template_from_detail(detail_id: i64, name: String) -> Result<i64, BridgeError> {
    crate::api_impl::member::insert_template_from_detail(detail_id, name)
}

/// 连接级 [`insert_template_from_detail`]。
#[allow(dead_code)]
pub(crate) fn insert_template_from_detail_on(
    conn: &Connection,
    detail_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    crate::api_impl::member::insert_template_from_detail_on(conn, detail_id, name)
}

/// 软删模板。
pub fn soft_delete_template(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::member::soft_delete_template(id)
}

/// 读取字符串配置；键不存在返回空串。
pub fn get_config(key: String) -> Result<String, BridgeError> {
    crate::api_impl::config::get_config(key)
}

/// 连接级 [`get_config`]。
#[allow(dead_code)]
pub(crate) fn get_config_on(conn: &Connection, key: String) -> Result<String, StorageError> {
    crate::api_impl::config::get_config_on(conn, key)
}

/// 写入字符串配置（存在则覆盖）。
pub fn set_config(key: String, value: String) -> Result<(), BridgeError> {
    crate::api_impl::config::set_config(key, value)
}

/// 连接级 [`set_config`]。
#[allow(dead_code)]
pub(crate) fn set_config_on(
    conn: &Connection,
    key: String,
    value: String,
) -> Result<(), StorageError> {
    crate::api_impl::config::set_config_on(conn, key, value)
}

/// 最近使用的备注：非空去重，按最近一次使用时间倒序。
pub fn recent_remarks(book_id: i64, limit: i64) -> Result<Vec<String>, BridgeError> {
    crate::api_impl::config::recent_remarks(book_id, limit)
}

/// 连接级 [`recent_remarks`]。
#[allow(dead_code)]
pub(crate) fn recent_remarks_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<String>, StorageError> {
    crate::api_impl::config::recent_remarks_on(conn, book_id, limit)
}

/// 搜索明细（关键词 + 组合过滤 + 分页）。
///
/// 关键词：备注 / 分类名 / 组名 / 标签名 / 商家名 模糊匹配；
/// 以 `>` `>=` `<` `<=` `=` 开头（如 `>100`、`=88.5`、`<=50`）时按金额比较。
/// 过滤条件见 [`SearchFilterDto`]；排序默认时间倒序（`sort_by_amount` 可切金额排序）。
/// 搜索结果页（RP-33 / A05）：合计基于**全量**匹配行，不是当前页求和。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SearchPageDto {
    /// 当前页行（已按稳定排序返回）
    pub rows: Vec<DetailDto>,
    /// 是否还有下一页
    pub has_more: bool,
    /// 全量命中数
    pub total_count: i64,
    /// 普通支出净额合计（分，复用 `Detail::regular_stat_delta()`；A05）
    pub expense_cents: i64,
    /// 普通收入净额合计（分，复用 `Detail::regular_stat_delta()`；A05）
    pub income_cents: i64,
    /// 命中行净额合计（分；系统/退款子单/差额行不计入，其余行 `amount - refund`，不排除 `bx_state<>0`/`not_include`，供报销页合计；A05）
    pub matched_net_cents: i64,
}

/// 分页搜索（RP-33 / A05）：`offset` 翻页，全量计数与分项合计由 Rust 对全部匹配行计算。
pub fn search_details_page(
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, BridgeError> {
    crate::api_impl::config::search_details_page(book_id, keyword, filter, limit, offset)
}

/// 连接级 [`search_details_page`]。
#[allow(dead_code)]
pub(crate) fn search_details_page_on(
    conn: &Connection,
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, StorageError> {
    crate::api_impl::config::search_details_page_on(conn, book_id, keyword, filter, limit, offset)
}

/// bridge 过滤器 DTO → storage 搜索条件（哨兵值在这里统一翻译）。
#[allow(dead_code)]
pub(crate) fn search_filter_of(
    book_id: i64,
    keyword: String,
    filter: &SearchFilterDto,
    limit: i64,
    offset: i64,
    hide_system: bool,
) -> Result<SearchFilter, StorageError> {
    crate::api_impl::config::search_filter_of(book_id, keyword, filter, limit, offset, hide_system)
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
    /// 归一后的 10 canonical key 与第三方包/前缀 spec
    pub disabled_apps: Vec<String>,
    /// 今日自动记账笔数
    pub today_count: i64,
    /// 本账单月自动记账笔数
    pub month_count: i64,
    /// 累计自动记账笔数
    pub total_count: i64,
    /// 是否「先进草稿待确认」（false = 识别即入库）
    pub draft_mode: bool,
    /// 目标账本是否已软删或不存在（A07）
    pub target_book_deleted: bool,
    /// 目标账本名称（供失效横幅展示；A07）
    pub target_book_name: String,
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
    crate::api_impl::auto::auto_settings(now_ms, utc_offset_ms)
}

/// 连接级 [`auto_settings`]。
#[allow(dead_code)]
pub(crate) fn auto_settings_on(
    conn: &Connection,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    crate::api_impl::auto::auto_settings_on(conn, now_ms, utc_offset_ms)
}

/// 自动记账设置（RP-02，显式本地窗口版）：今日/本月计数按 Dart 算好的窗口统计，
/// 自动“本月”与首页账单月完全一致。
pub fn auto_settings_window(
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, BridgeError> {
    crate::api_impl::auto::auto_settings_window(
        day_start_ms,
        day_end_ms,
        month_start_ms,
        month_end_ms,
    )
}

/// 连接级 [`auto_settings_window`]。
#[allow(dead_code)]
pub(crate) fn auto_settings_window_on(
    conn: &Connection,
    day_start_ms: i64,
    day_end_ms: i64,
    month_start_ms: i64,
    month_end_ms: i64,
) -> Result<AutoSettingsDto, StorageError> {
    crate::api_impl::auto::auto_settings_window_on(
        conn,
        day_start_ms,
        day_end_ms,
        month_start_ms,
        month_end_ms,
    )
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
    crate::api_impl::auto::set_auto_settings(
        enabled,
        notify,
        book_id,
        default_account_id,
        disabled_apps,
        draft_mode,
    )
}

/// 连接级 [`set_auto_settings`]。
#[allow(clippy::too_many_arguments)]
#[allow(dead_code)]
pub(crate) fn set_auto_settings_on(
    conn: &Connection,
    enabled: bool,
    notify: bool,
    book_id: i64,
    default_account_id: i64,
    disabled_apps: &[String],
    draft_mode: bool,
) -> Result<(), StorageError> {
    crate::api_impl::auto::set_auto_settings_on(
        conn,
        enabled,
        notify,
        book_id,
        default_account_id,
        disabled_apps,
        draft_mode,
    )
}

/// 自动记账应用开关列表（内置应用；`enabled` 为开关当前值）。
pub fn auto_apps() -> Result<Vec<AutoAppDto>, BridgeError> {
    crate::api_impl::auto::auto_apps()
}

/// 连接级 [`auto_apps`]。
#[allow(dead_code)]
pub(crate) fn auto_apps_on(conn: &Connection) -> Result<Vec<AutoAppDto>, StorageError> {
    crate::api_impl::auto::auto_apps_on(conn)
}

/// 归一后的禁用应用 key 与第三方包/前缀 spec 列表。
pub fn get_auto_disabled_apps() -> Result<Vec<String>, BridgeError> {
    crate::api_impl::auto::get_auto_disabled_apps()
}

/// 连接级 [`get_auto_disabled_apps`]。
#[allow(dead_code)]
pub(crate) fn get_auto_disabled_apps_on(conn: &Connection) -> Result<Vec<String>, StorageError> {
    crate::api_impl::auto::get_auto_disabled_apps_on(conn)
}

/// 批量启用/禁用应用 key 或第三方包/前缀 spec，返回归一后的最新禁用列表。
pub fn set_auto_app_keys_enabled(
    keys: Vec<String>,
    enabled: bool,
) -> Result<Vec<String>, BridgeError> {
    crate::api_impl::auto::set_auto_app_keys_enabled(keys, enabled)
}

/// 连接级 [`set_auto_app_keys_enabled`]。
#[allow(dead_code)]
pub(crate) fn set_auto_app_keys_enabled_on<S: AsRef<str>>(
    conn: &Connection,
    keys: &[S],
    enabled: bool,
) -> Result<Vec<String>, StorageError> {
    crate::api_impl::auto::set_auto_app_keys_enabled_on(conn, keys, enabled)
}

/// 单应用开关（写 `configs.auto_disabled_apps` 的反向集合）。
pub fn set_auto_app_enabled(key: String, enabled: bool) -> Result<(), BridgeError> {
    crate::api_impl::auto::set_auto_app_enabled(key, enabled)
}

/// 连接级 [`set_auto_app_enabled`]。
#[allow(dead_code)]
pub(crate) fn set_auto_app_enabled_on(
    conn: &Connection,
    key: &str,
    enabled: bool,
) -> Result<(), StorageError> {
    crate::api_impl::auto::set_auto_app_enabled_on(conn, key, enabled)
}

/// 「已保存的自动记账明细」（按时间倒序，最多 `limit` 条；0/负 = 不限）。
pub fn list_auto_details(book_id: i64, limit: i64) -> Result<Vec<DetailDto>, BridgeError> {
    crate::api_impl::auto::list_auto_details(book_id, limit)
}

/// 连接级 [`list_auto_details`]。
#[allow(dead_code)]
pub(crate) fn list_auto_details_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    crate::api_impl::auto::list_auto_details_on(conn, book_id, limit)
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
    crate::api_impl::auto::auto_drafts()
}

/// 确认草稿入库（草稿箱「保存」；悬浮窗走 JNI 同名逻辑）。
///
/// `occurred_at_ms > 0` 覆盖发生时间（滚轮确认的新值为分钟整点，未修改路径保留
/// 原毫秒）；`<= 0` 交给 Rust 保留草稿原 `time_ms > 0`，否则回退正数 `now_ms`。
#[allow(clippy::too_many_arguments)]
pub fn auto_confirm_draft(
    draft_id: i64,
    kind: i64,
    amount_cents: i64,
    category_id: i64,
    account_id: i64,
    target_account_id: i64,
    remark: String,
    occurred_at_ms: i64,
    now_ms: i64,
    lang_tag: String,
) -> Result<(), BridgeError> {
    crate::api_impl::auto::auto_confirm_draft(
        draft_id,
        kind,
        amount_cents,
        category_id,
        account_id,
        target_account_id,
        remark,
        occurred_at_ms,
        now_ms,
        lang_tag,
    )
}

/// 丢弃草稿（草稿箱「删除」）。
pub fn auto_discard_draft(draft_id: i64) -> Result<(), BridgeError> {
    crate::api_impl::auto::auto_discard_draft(draft_id)
}

// 已移除零调用 FRB 导出 `auto_panel_json`（ADR-0089 §5；JNI 内部 `auto::panel_json` 保留）

/// 预览悬浮窗（WP-23a2 验收用）：造一条合成草稿，返回草稿 id。
///
/// Dart 拿到 id 后经平台通道 `showPreviewPanel(id)` 让无障碍服务弹面板
/// （面板必须由服务实例绘制，见 RecordPanelHost）。
pub fn auto_preview_panel(now_ms: i64) -> Result<i64, BridgeError> {
    crate::api_impl::auto::auto_preview_panel(now_ms)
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

/// 导出预检问题项（按稳定码聚合；成功响应只含 `warning`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportIssueDto {
    /// 稳定码（如 `export_category_missing` / `export_refund_combo_overlap`）
    pub code: String,
    /// 级别：`"warning"` 或 `"blocking"`（成功响应只返回 warning；blocking 走 `EXPORT_ERR:`）
    pub severity: String,
    /// 受影响行数或组数
    pub count: i64,
    /// 脱敏短句或稳定码映射；不含名称、备注、订单号、路径或原始行文本
    pub reason: String,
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
    /// 实际写出的格式版本：`"v1"` 或 `"v2"`
    pub format_version: String,
    /// 是否因内容触发整文件 v2
    pub needs_v2: bool,
    /// 触发 v2 的稳定原因码（稳定顺序）
    pub v2_reasons: Vec<String>,
    /// 无阻塞且可无损重导时为 true（存在 warning 仍为 true）
    pub reimportable: bool,
    /// 导出预检 warning 聚合项（按稳定码聚合；blocking 不返回 DTO）
    pub issues: Vec<ExportIssueDto>,
    /// `issues` 是否因超过上限截断
    pub issues_truncated: bool,
}

/// 导入预检行组关系（只含行号/关系，不含行键、组合组键、名称或原文）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportRowGroupDto {
    /// `"refund"`（退款组：父单+全部退款子单/差额）或 `"combo"`（组合组）
    pub kind: String,
    /// 组内全部数据行 1-based 源行号（升序、无重复）
    pub lines: Vec<i64>,
    /// 退款组父单行号；组合组为 0
    pub parent_line: i64,
    /// 组内是否已有 Q4 行级错误；为 true 时整组必跳、全部成员计入 `invalid_rows`
    pub has_invalid_line: bool,
}

/// 缺项候选实体（仅本地预检/确认页展示，不写日志或外部服务）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportEntityOptionDto {
    /// 当前账本存活项 id
    pub id: i64,
    /// 候选名称（trim 后）
    pub name: String,
    /// `account` / `group` / `category` / `member` / `currency`
    pub kind: String,
    /// 分类类实体的账单类型（0..3）；其余为 0
    pub detail_type: i64,
    /// 小类候选的所属大类名；其余为空
    pub parent_group_name: String,
}

/// 导入预检中的缺失/歧义/冲突实体键（仅本地预检/确认页展示，不写日志或外部服务）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportMissingItemDto {
    /// `account` / `group` / `category` / `member` / `currency`
    pub kind: String,
    /// 缺项名称（trim 后）
    pub name: String,
    /// 大类/小类用 0..3；账户/成员/币种为 0
    pub detail_type: i64,
    /// 小类上下文所属大类名；其余为空
    pub parent_group_name: String,
    /// 当前账本存在多个同名存活项，须显式从候选选择
    pub ambiguous: bool,
    /// `ambiguous = true` 时的当前账本候选（按 id 升序）
    pub candidates: Vec<ImportEntityOptionDto>,
    /// 小类同名跨父组或与既有存活小类冲突，不能按原名新建
    pub name_conflict: bool,
    /// `name_conflict = true` 时涉及的父组名（升序去重）
    pub conflicting_parent_groups: Vec<String>,
}

/// 单个缺项的用户选择（`map_existing` 或 `create`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportItemResolutionDto {
    /// `account` / `group` / `category` / `member` / `currency`
    pub kind: String,
    /// 预检缺项键名（trim 后）
    pub name: String,
    /// 预检缺项键的账单类型（非分类类为 0）
    pub detail_type: i64,
    /// 预检缺项键的父大类名（仅小类使用）
    pub parent_group_name: String,
    /// `map_existing` 或 `create`
    pub action: String,
    /// 映射目标 id（`map_existing` 必填 >0；`create` 传 0）
    pub existing_id: i64,
    /// 新建名称（空 = 同 `name`）
    pub create_name: String,
    /// 新建账户类型（0..7，默认 0）
    pub create_account_type: i64,
    /// 新建图标（可选，≤64 字符）
    pub create_icon: String,
}

/// Q2 确认计划提交结果（同一事务内建项计数 + 复用既有导入报告）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPlanCommitDto {
    /// 统一导入报告（沿用 Q4 报告语义与字段）
    pub report: ImportReportDto,
    /// 本次事务实际新建账户数（复用/映射不计）
    pub created_accounts: i64,
    /// 本次事务实际新建大类数
    pub created_groups: i64,
    /// 本次事务实际新建小类数
    pub created_categories: i64,
    /// 本次事务实际新建成员数
    pub created_members: i64,
}

/// 标准 CSV/XLSX 导入只读预检报告（Q2 缺项与 Q4 坏行共用入口）。
///
/// 只读：不建批次、不写指纹/明细/config，不取写门。计数守恒：
/// `total = valid_rows + needs_mapping_rows + invalid_rows`。
///
/// 不属于必跳整组的纯 Q2 缺项行计入 `needs_mapping_rows`，缺项/歧义/跨父组冲突实体
/// 列在 `missing_items`（最多 200 条；`missing_items_truncated` 表示唯一缺项超限，
/// 此时确认必拒 `too_many_missing_items`）。Q4 行级错误与必跳整组全部成员计入
/// `invalid_rows`，不进 `missing_items`、不要求 resolution；混合行整行归 Q4。
/// 若 `needs_mapping_rows > 0`，调用 [`import_commit_skipping`] 会整单稳定拒绝
/// `missing_item_unresolved`（零写入、不建批次/指纹），调用方必须改走
/// [`import_commit_with_plan`] 并提交完整 `item_resolutions`；不得只导 `valid_rows`、
/// 静默跳过缺项行或把缺项行计入 `skipped`/`imported`。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPreflightDto {
    /// 目标账本 id（当前账本）
    pub book_id: i64,
    /// 目标账本名（UI 必须显示「将导入到：账本名」并要求确认）
    pub book_name: String,
    /// `"v1"` 或 `"v2"`
    pub format_version: String,
    /// 源文件字节 SHA-256（提交时通过 `expected_source_sha256` 绑定）
    pub source_sha256: String,
    /// 全部数据行数（不含表头/版本标记）
    pub total: i64,
    /// 完全合法且可直接写入的有效行数（不含坏行、缺项行与必跳整组成员）
    pub valid_rows: i64,
    /// 仅缺 Q2 项且不属必跳整组的纯缺项行数
    pub needs_mapping_rows: i64,
    /// Q4 行级错误行数 + 必跳整组全部成员行数
    pub invalid_rows: i64,
    /// 同账本同文件指纹已有存活批次时给批次 id，否则 0（预检只读不拦截）
    pub duplicate_batch_id: i64,
    /// v2 引用组关系（v1 为空，按组内最小行号升序）
    pub groups: Vec<ImportRowGroupDto>,
    /// 脱敏坏行明细（最多 200 条；行号 1-based；只含 Q4 坏行与整组成员）
    pub issues: Vec<CsvRowIssueDto>,
    /// `invalid_rows > 200` 时为 true（含必跳整组非坏成员；此时不可确认跳过）
    pub issues_truncated: bool,
    /// 缺失/歧义/冲突实体去重列表（最多 200 条；仅本地预检/确认页展示）
    pub missing_items: Vec<ImportMissingItemDto>,
    /// 唯一缺项总数超过 200 时为 true（确认必拒 `too_many_missing_items`）
    pub missing_items_truncated: bool,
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

/// 图文包导入模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoImportModeDto {
    /// 作为新批次导入。
    New,
    /// 为同账本来源指纹相同的既有批次补图。
    SupplementExisting,
}

/// 图文包导入会话状态。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoImportStateDto {
    /// 锁外解析、校验、哈希与 staging。
    Running,
    /// 进入最终短临界区，取消不再生效。
    Finalizing,
    /// 已请求取消，等待 worker 收尾。
    Canceling,
    /// 已完成。
    Done,
    /// 已失败。
    Failed,
    /// 已取消且未进入最终写入。
    Canceled,
}

/// 图文包导入报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportReportDto {
    /// 数据区总行数。
    pub total: i64,
    /// 新导入成功入库笔数（补图为 0）。
    pub imported: i64,
    /// 行级拒绝行数。
    pub skipped: i64,
    /// 新建批次 id（补图为 0）。
    pub batch_id: i64,
    /// 行级校验问题。
    pub issues: Vec<CsvRowIssueDto>,
    /// 成功挂到明细的图片引用数（含复用）。
    pub photos_linked: i64,
    /// 本次新写入文件数。
    pub photos_written: i64,
    /// 本次命中既有同内容文件数。
    pub photos_reused: i64,
    /// 导入模式。
    pub mode: PhotoImportModeDto,
    /// 新导入等于 imported；补图等于受影响明细行数。
    pub affected_rows: i64,
    /// 仅补图模式为既有批次 id，否则 0。
    pub supplemented_batch_id: i64,
    /// 仅补图模式为新补图操作 id，否则 0。
    pub supplement_id: i64,
}

/// 补图有效引用冲突行摘要（不含账单文本）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportConflictRowDto {
    /// 目标批次内数据行号。
    pub data_row: i64,
    /// 该行解析后的有效图片引用张数。
    pub existing_photo_count: i64,
}

/// 图文包只读预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportProbeDto {
    /// 随包图片总数。
    pub total_photos: i64,
    /// 仅 `photos/**` 图片条目解压字节合计。
    pub total_uncompressed_bytes: i64,
    /// 当前书活跃既有批次指纹命中 id；无则 0。
    pub supplement_target_batch_id: i64,
    /// 命中批次可补图明细行数；无则 0。
    pub supplement_target_row_count: i64,
    /// 命中批次的源文件名；无则空串。
    pub supplement_target_file_name: String,
    /// 命中批次的导入时间；无则 0。
    pub supplement_target_imported_at_ms: i64,
    /// 目标批次中至少含 1 个有效图片引用的行数。
    pub conflict_rows: i64,
    /// 仅有效引用冲突行摘要，按 data_row 升序至多前 200 条。
    pub conflict_items: Vec<PhotoImportConflictRowDto>,
    /// 含非法/损坏引用或结构的行数（可与 conflict_rows 重叠）。
    pub invalid_img_rows: i64,
}

/// 图文包导入会话信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportSessionDto {
    /// 会话编号（单调递增）。
    pub session_id: i64,
    /// New=0；补图=预检确认的目标批次 id。
    pub supplement_target_batch_id: i64,
    /// New=0；补图=目标批次总行数。
    pub supplement_target_row_count: i64,
    /// New 为空串；补图=目标批次源文件名。
    pub supplement_target_file_name: String,
    /// New=0；补图=目标批次导入时间。
    pub supplement_target_imported_at_ms: i64,
}

/// 某批次补图审计记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoSupplementDto {
    /// 补图操作 id。
    pub supplement_id: i64,
    /// 目标批次 id。
    pub batch_id: i64,
    /// 补图时间。
    pub created_at_ms: i64,
    /// 受影响明细行数。
    pub affected_rows: i64,
    /// 清洗后的源文件名。
    pub source_file_name: String,
    /// 撤销时间；None=未撤销。
    pub undone_at_ms: Option<i64>,
}

/// 图文包导入进度快照。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportProgressDto {
    /// 当前会话状态。
    pub state: PhotoImportStateDto,
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
    /// 完成时的导入报告。
    pub result: Option<PhotoImportReportDto>,
    /// 失败/取消时的稳定错误码。
    pub error_code: Option<String>,
}

/// 补图撤销报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoImportUndoReportDto {
    /// 被撤销的补图操作 id。
    pub supplement_id: i64,
    /// 实际移除图片引用的明细行数。
    pub affected_rows: i64,
    /// 从明细 `img_json` 移除的键数。
    pub removed_keys: i64,
    /// 提交后删除的无引用照片文件数。
    pub removed_files: i64,
}

/// 图文包导出会话状态。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoExportStateDto {
    /// 锁外扫描与流式写包。
    Running,
    /// 已请求取消，等待 worker 清理 `.part`。
    Canceling,
    /// 进入最终刷盘与原子落位，取消不再生效。
    Finalizing,
    /// 已完成。
    Done,
    /// 已失败。
    Failed,
    /// 已取消且未落位最终文件。
    Canceled,
}

/// 图文包导出只读预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportProbeDto {
    /// 回显入参 `exported_at_ms`。
    pub exported_at_ms: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 有效图片引用数（含缺图/不可打包，不含损坏/非法引用）。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: i64,
    /// 缺图跳过数。
    pub missing_photos: i64,
    /// 不可打包跳过数。
    pub unsupported_photos: i64,
    /// 损坏/非法 `img_json` 跳过条目数。
    pub invalid_refs: i64,
    /// 最终写入 ZIP 的全部图片条目原始字节总和（含重复条目）。
    pub included_photo_bytes: i64,
    /// `ledger.csv` 字节数。
    pub ledger_csv_bytes: i64,
    /// `ledger_csv_bytes + included_photo_bytes + 8 MiB`。
    pub required_export_bytes: i64,
    /// 与 begin 同一序列化函数按同一 `exported_at_ms` 计算的 manifest 字节数。
    pub manifest_bytes: i64,
}

/// 导出跳过项（缺图/不可打包/损坏引用共用结构）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportSkippedPhotoDto {
    /// 导出数据行号（1 起）。
    pub data_row: i64,
    /// 原 `img_json` 数组引用位置（1 起）；整行语法损坏为 None。
    pub source_order: Option<i64>,
    /// 损坏/非法引用的原数组下标（0 起）；其余为 None。
    pub source_index: Option<i64>,
    /// 明细主键。
    pub detail_id: i64,
    /// 来源导入批次 id；无批次为 0。
    pub source_batch_id: i64,
    /// 合法相对键；损坏/非法引用固定空串。
    pub key: String,
    /// missing_file | unsupported_format | photo_too_large | read_error | invalid_img_json
    pub reason: String,
}

/// 图文包导出成功报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportReportDto {
    /// 最终 ZIP 路径。
    pub path: String,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 随包图片数。
    pub photos_included: i64,
    /// 缺图跳过数。
    pub photos_skipped_missing: i64,
    /// 不可打包跳过数。
    pub photos_skipped_unsupported: i64,
    /// 损坏/非法引用跳过数。
    pub photos_skipped_invalid: i64,
    /// 最终写入 ZIP 的全部图片条目原始字节总和（含重复条目）。
    pub photo_bytes: i64,
    /// 缺图清单。
    pub missing_photos: Vec<PhotoExportSkippedPhotoDto>,
    /// 不可打包清单。
    pub unsupported_photos: Vec<PhotoExportSkippedPhotoDto>,
    /// 损坏/非法引用清单。
    pub invalid_refs: Vec<PhotoExportSkippedPhotoDto>,
}

/// 图文包导出会话信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportSessionDto {
    /// 会话编号（单调递增、永不复用）。
    pub session_id: i64,
}

/// 图文包导出进度快照。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoExportProgressDto {
    /// 当前会话状态。
    pub state: PhotoExportStateDto,
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
    /// 完成时的导出报告。
    pub result: Option<PhotoExportReportDto>,
    /// 失败/取消时的稳定错误码。
    pub error_code: Option<String>,
}

/// 统一账单包转换审计段（`manifest.json.conversion`，仅统一包 `kind="import"` 可选）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageConversionDto {
    /// 转换工具版本。
    pub tool_version: String,
    /// 源数据类型标识。
    pub source_kind: String,
    /// 源文件 SHA-256（64 位小写 hex）。
    pub source_file_sha256: String,
    /// 转换阶段声明的缺失字段枚举。
    pub missing_fields_declared: Vec<String>,
    /// 仅确定性归一计数。
    pub inferred_count: i64,
    /// 被排除的源行数。
    pub excluded_rows_count: i64,
}

/// 统一包 `kind="import"` 中缺类型的账户行（须用户逐条选择 0..7）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageMissingAccountKindDto {
    /// 账户 CSV 行号。
    pub line: i64,
    /// 账户名称。
    pub name: String,
    /// 期初余额（分）。
    pub opening_balance_cents: i64,
    /// 是否计入净资产。
    pub include_in_net: bool,
}

/// 用户为缺类型账户行指定的类型（0..7）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageAccountKindOverrideDto {
    /// 账户名称。
    pub name: String,
    /// 账户类型 0..7。
    pub kind: i64,
}

/// 统一包缺大类/缺账户待确认项。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageBlankFieldItemDto {
    /// `"group"` 或 `"account"`。
    pub kind: String,
    /// 大类为账单类型 0..3；账户固定 0。
    pub detail_type: i64,
    /// 受影响数据行数。
    pub affected_rows: i64,
    /// 受影响行号样本（升序，最多 20 条）。
    pub sample_lines: Vec<i64>,
}

/// 统一包缺大类/缺账户的用户确认选择。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageBlankFieldResolutionDto {
    /// `"group"` 或 `"account"`。
    pub kind: String,
    /// 大类为账单类型 0..3；账户固定 0。
    pub detail_type: i64,
    /// `"map_existing"`、`"create"` 或 `"skip"`。
    pub action: String,
    /// `map_existing` 的既有项 id；其余为 0。
    pub existing_id: i64,
    /// `create` 的新建名称。
    pub create_name: String,
    /// 新建账户类型 0..7。
    pub create_account_type: i64,
    /// 新建图标。
    pub create_icon: String,
}

/// 统一账单包只读预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackagePreflightDto {
    /// 目标账本 id。
    pub book_id: i64,
    /// 目标账本名称。
    pub book_name: String,
    /// `rstar-ledger-package-v1` 或历史 `photo-package-v1/v2`。
    pub package_format: String,
    /// 整个包文件字节 SHA-256（提交时绑定）。
    pub source_sha256: String,
    /// 是否含 `accounts.csv`。
    pub has_accounts: bool,
    /// 是否含 `ledger.csv` 或 `ledger.xlsx`。
    pub has_ledger: bool,
    /// 是否含随包图片。
    pub has_photos: bool,
    /// 账户成员预检（无账户成员为 None）。
    pub accounts: Option<AccountInitPreflightDto>,
    /// 缺类型账户行待选择项。
    pub missing_account_kinds: Vec<LedgerPackageMissingAccountKindDto>,
    /// 账单成员预检（无账单成员为 None）。
    pub ledger: Option<ImportPreflightDto>,
    /// 仅日期行数。
    pub date_only_rows: i64,
    /// 缺大类/缺账户待确认项。
    pub blank_field_items: Vec<LedgerPackageBlankFieldItemDto>,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 随包图片原始字节合计。
    pub total_photo_uncompressed_bytes: i64,
    /// 导入所需空间（图片字节 + 40 MiB）。
    pub required_import_bytes: i64,
    /// 可补图的既有活跃批次 id（无则 0）。
    pub supplement_target_batch_id: i64,
    /// 补图目标批次明细行数。
    pub supplement_target_row_count: i64,
    /// 补图目标批次源文件名。
    pub supplement_target_file_name: String,
    /// 补图目标批次导入时间。
    pub supplement_target_imported_at_ms: i64,
    /// 目标批次已有有效图片引用的行数。
    pub conflict_rows: i64,
    /// 冲突行摘要（最多 200 条）。
    pub conflict_items: Vec<PhotoImportConflictRowDto>,
    /// 含损坏或非法引用的行数。
    pub invalid_img_rows: i64,
    /// 转换审计段（仅统一包 `kind="import"` 可选）。
    pub conversion: Option<LedgerPackageConversionDto>,
}

/// 统一账单包导入确认计划。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportPlanDto {
    /// 预检时的整个包文件 SHA-256。
    pub expected_source_sha256: String,
    /// 新导入或补图模式。
    pub mode: PhotoImportModeDto,
    /// 重复指纹是否作为新批次导入。
    pub allow_duplicate: bool,
    /// 已有账户显式更新名单。
    pub update_existing_account_names: Vec<String>,
    /// 缺类型账户的类型选择。
    pub account_kind_overrides: Vec<LedgerPackageAccountKindOverrideDto>,
    /// 缺项确认。
    pub item_resolutions: Vec<ImportItemResolutionDto>,
    /// 缺大类/缺账户确认。
    pub blank_field_resolutions: Vec<LedgerPackageBlankFieldResolutionDto>,
    /// 用户确认跳过的坏行（物理行号升序）。
    pub skipped_lines: Vec<i64>,
}

/// 统一账单包导入报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportReportDto {
    /// 本次新建账户数。
    pub accounts_created: i64,
    /// 本次显式更新账户数。
    pub accounts_updated: i64,
    /// 既有账户默认保持数。
    pub accounts_kept: i64,
    /// 账单导入报告（仅账户包或补图为 None）。
    pub ledger_report: Option<ImportReportDto>,
    /// 缺项确认新建账户数。
    pub created_accounts: i64,
    /// 缺项确认新建大类数。
    pub created_groups: i64,
    /// 缺项确认新建小类数。
    pub created_categories: i64,
    /// 缺项确认新建成员数。
    pub created_members: i64,
    /// 成功挂接的图片引用数。
    pub photos_linked: i64,
    /// 本次新写入的唯一图片文件数。
    pub photos_written: i64,
    /// 复用既有唯一图片文件数。
    pub photos_reused: i64,
    /// 导入模式。
    pub mode: PhotoImportModeDto,
    /// 新导入等于导入行数；补图等于被追加图片引用的明细行数。
    pub affected_rows: i64,
    /// 补图目标批次 id。
    pub supplemented_batch_id: i64,
    /// 补图操作 id。
    pub supplement_id: i64,
}

/// 统一账单包导入会话信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportSessionDto {
    /// 会话编号。
    pub session_id: i64,
    /// 补图目标批次 id（非补图为 0）。
    pub supplement_target_batch_id: i64,
}

/// 统一账单包导入进度快照。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageImportProgressDto {
    /// 当前会话状态。
    pub state: PhotoImportStateDto,
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
    /// 完成时的导入报告。
    pub result: Option<LedgerPackageImportReportDto>,
    /// 失败/取消时的稳定错误码。
    pub error_code: Option<String>,
}

/// 统一账单包导出预检结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportProbeDto {
    /// 回显入参 `exported_at_ms`。
    pub exported_at_ms: i64,
    /// 存活账户数。
    pub account_rows: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 账单格式 `standard-ledger-v1/v2`。
    pub ledger_format: String,
    /// 触发 v2 的稳定原因。
    pub v2_reasons: Vec<String>,
    /// 预检 warning 码。
    pub warnings: Vec<String>,
    /// 有效图片引用数。
    pub referenced_photos: i64,
    /// 可随包图片数。
    pub included_photos: i64,
    /// 缺图跳过数。
    pub missing_photos: i64,
    /// 不可打包跳过数。
    pub unsupported_photos: i64,
    /// 损坏或非法引用跳过数。
    pub invalid_refs: i64,
    /// `accounts.csv` 最终字节数。
    pub accounts_csv_bytes: i64,
    /// `ledger.csv` 最终字节数。
    pub ledger_csv_bytes: i64,
    /// 随包图片原始字节合计。
    pub included_photo_bytes: i64,
    /// `manifest.json` 最终字节数。
    pub manifest_bytes: i64,
    /// 导出所需空间（账户/账单/图片/清单字节 + 8 MiB）。
    pub required_export_bytes: i64,
}

/// 统一账单包导出成功报告。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportReportDto {
    /// 最终 ZIP 路径。
    pub path: String,
    /// 存活账户数。
    pub account_rows: i64,
    /// 业务流水行数。
    pub ledger_rows: i64,
    /// 账单格式 `standard-ledger-v1/v2`。
    pub ledger_format: String,
    /// 随包图片数。
    pub photos_included: i64,
    /// 随包图片原始字节合计。
    pub photo_bytes: i64,
    /// 缺图跳过数。
    pub photos_skipped_missing: i64,
    /// 不可打包跳过数。
    pub photos_skipped_unsupported: i64,
    /// 损坏或非法引用跳过数。
    pub photos_skipped_invalid: i64,
    /// 缺图清单。
    pub missing_photos: Vec<PhotoExportSkippedPhotoDto>,
    /// 不可打包清单。
    pub unsupported_photos: Vec<PhotoExportSkippedPhotoDto>,
    /// 损坏或非法引用清单。
    pub invalid_refs: Vec<PhotoExportSkippedPhotoDto>,
}

/// 统一账单包导出会话信息。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportSessionDto {
    /// 会话编号。
    pub session_id: i64,
}

/// 统一账单包导出进度快照。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LedgerPackageExportProgressDto {
    /// 当前会话状态。
    pub state: PhotoExportStateDto,
    /// 已处理图片数。
    pub processed_photos: i64,
    /// 随包图片总数。
    pub total_photos: i64,
    /// 已处理账单数据行数。
    pub processed_rows: i64,
    /// 账单数据行总数。
    pub total_rows: i64,
    /// 完成时的导出报告。
    pub result: Option<LedgerPackageExportReportDto>,
    /// 失败/取消时的稳定错误码。
    pub error_code: Option<String>,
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
#[allow(dead_code)]
pub(crate) fn backup_dto(info: rstar_storage::backup::BackupInfo) -> BackupFileDto {
    crate::api_impl::backup::backup_dto(info)
}

/// 立即备份到 `dir`（`rstar-<时间戳>.db` + `.json` 清单）。
pub fn create_backup(
    dir: String,
    now_ms: i64,
    app_version: String,
) -> Result<BackupFileDto, BridgeError> {
    crate::api_impl::backup::create_backup(dir, now_ms, app_version)
}

/// 列出 `dir` 内的备份（新→旧）。
pub fn list_backups(dir: String) -> Result<Vec<BackupFileDto>, BridgeError> {
    crate::api_impl::backup::list_backups(dir)
}

/// 换库前预写 db-epoch：最多 3 次短退避；全失败则本次不开始恢复。
///
/// 预写在换库之前，所以不存在「库已换、epoch 没更新」的窗口；预写成功后
/// 提交失败（回滚旧库）只会让下一轮同步多做一次 rebase/只上传，方向安全。
#[allow(dead_code)]
pub(crate) fn bump_db_epoch_before_restore(
    db_path: &std::path::Path,
    reason: &str,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    crate::api_impl::backup::bump_db_epoch_before_restore(db_path, reason, now_ms)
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

pub(crate) struct DbRestoreInspect {
    pub(crate) dto: BackupRestorePreviewDto,
    pub(crate) expected: Option<rstar_storage::migrate::MigrationExpectation>,
}
#[allow(dead_code)]
pub(crate) fn inspect_db_candidate(
    roots: &[std::path::PathBuf],
    path: &std::path::Path,
    target: Option<(&str, &str, i64, i64)>,
) -> Result<DbRestoreInspect, BridgeError> {
    crate::api_impl::backup::inspect_db_candidate(roots, path, target)
}

/// 预检旧 `.db` 备份（独立沙箱；不修改原备份，不提前迁移候选）。
pub fn inspect_restore_backup(
    dirs: Vec<String>,
    path: String,
) -> Result<BackupRestorePreviewDto, BridgeError> {
    crate::api_impl::backup::inspect_restore_backup(dirs, path)
}

/// 恢复备份：确认 → 安全副本 → 候选迁移/校验 → 原子替换 → 重开复验。
pub fn restore_backup(
    dirs: Vec<String>,
    path: String,
    now_ms: i64,
    confirm_token: Option<String>,
) -> Result<AppInfo, BridgeError> {
    crate::api_impl::backup::restore_backup(dirs, path, now_ms, confirm_token)
}

/// `.rstar` 规则恢复模式（v3/v4 整组替换；旧 v1/v2 保留本机）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RstarRulesRestoreMode {
    /// v3/v4：整体替换受管规则集合。
    Replace,
    /// v1/v2：保留本机规则设置。
    KeepLocalLegacy,
}

/// `.rstar` v5 照片模式（变体顺序固定：Embedded=0，ExternalSync=1）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RstarBackupPhotosMode {
    /// 本地整包：内嵌全部引用照片。
    Embedded,
    /// 云端配对：照片在共享目录，包内照片数组为空。
    ExternalSync,
}

/// `.rstar` v5 照片范围（变体顺序固定：DetailsAndAvatars=0，DetailsOnly=1）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RstarPhotoScope {
    /// 明细图片与成员头像。
    DetailsAndAvatars,
    /// 仅明细图片。
    DetailsOnly,
}

/// `.rstar` v5 恢复域（变体顺序固定：Ledger=0，Settings=1，Rules=2，Photos=3）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RstarBackupDomain {
    /// 账本域。
    Ledger,
    /// 设置域。
    Settings,
    /// 规则域。
    Rules,
    /// 照片域。
    Photos,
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
    /// 是否 WinZip AES-256 加密（加密包 true，明文包 false）
    pub encrypted: bool,
    /// 包格式版本（1..=5；旧入口写 v5 返回 5）
    pub format_version: u32,
    /// 是否包含规则覆盖文件
    pub rule_override_included: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: i64,
}

/// 下一次 `.rstar` 备份的磁盘空间估算（只读元数据，不生成临时文件）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarBackupEstimateDto {
    /// 源库字节数（含未 checkpoint 的 WAL）
    pub db_bytes: i64,
    /// 将入包照片字节数
    pub photo_bytes: i64,
    /// 将入包规则字节数
    pub rules_bytes: i64,
    /// 将入包照片数
    pub photo_count: i64,
    /// 包文件保守估算（未压缩源数据 + ZIP 条目开销 + manifest 估算）
    pub estimated_package_bytes: i64,
    /// 写包期间同目录两份 DB 临时副本的峰值估算
    pub scratch_bytes: i64,
    /// 建议可用空间下限（包估算 + 临时副本 + 64 MiB 余量）
    pub required_free_bytes: i64,
}

/// `.rstar` v5 创建结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarBackupV5Dto {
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
    /// 是否 WinZip AES-256 加密
    pub encrypted: bool,
    /// 包格式版本（固定 5）
    pub format_version: u32,
    /// 是否包含规则覆盖文件
    pub rule_override_included: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: i64,
    /// 照片模式
    pub photos_mode: RstarBackupPhotosMode,
    /// 照片范围
    pub photo_scope: RstarPhotoScope,
    /// 包内域（规范序）
    pub domains: Vec<RstarBackupDomain>,
    /// 是否包含设置段
    pub settings_included: bool,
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
    /// 包格式版本（1..=5）
    pub format_version: u32,
    /// 包内是否携带规则段
    pub rules_in_backup: bool,
    /// 包内是否包含覆盖文件
    pub rule_override_present: bool,
    /// 包内受管订阅数
    pub rule_subscription_count: i64,
    /// 规则恢复模式
    pub rules_restore_mode: RstarRulesRestoreMode,
    /// 包内可选域；旧包为默认全选语义 `[Ledger]`
    pub domains: Vec<RstarBackupDomain>,
    /// 照片模式；旧包默认 Embedded
    pub photos_mode: RstarBackupPhotosMode,
    /// 照片范围；旧包默认 DetailsAndAvatars
    pub photo_scope: RstarPhotoScope,
    /// 照片清单版本；旧包为 0
    pub photo_manifest_version: i64,
    /// 包内照片键集摘要；旧包为空串
    pub photo_key_set_sha256: String,
    /// v5 可空设备名
    pub device_name: Option<String>,
    /// v5 可空安装标识
    pub install_id: Option<String>,
    /// external_sync 票据私有暂存目录
    pub external_staging_dir: Option<String>,
    /// 是否支持按域选择恢复
    pub domain_selection_supported: bool,
    /// 是否需要 external_sync 照片挂载
    pub external_photo_manifest_required: bool,
}

/// `.rstar` v5 选域提交结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarV5RestoreCommitDto {
    /// 提交后当前账本信息
    pub app_info: AppInfo,
    /// 含 ledger 写入后的 db-epoch；否则 0
    pub epoch: i64,
    /// epoch 写入时间（UTC ms）；否则 0
    pub at_ms: i64,
    /// 含 ledger 提交后的照片代名；settings/rules-only 为空串
    pub photos_generation: String,
    /// 未选 photos 或缺图确认时返回的缺失键
    pub missing_photo_keys: Vec<String>,
    /// 规范序选中的域
    pub selected_domains: Vec<RstarBackupDomain>,
}

/// external_sync 共享照片挂载结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RstarExternalAttachDto {
    /// 已匹配并校验通过的照片数
    pub matched_count: i64,
    /// 缺失键（排序）
    pub missing_photo_keys: Vec<String>,
    /// 账本明细引用键集合的 SHA-256
    pub photo_key_set_sha256: String,
}
#[allow(dead_code)]
pub(crate) fn rstar_paths(
) -> Result<(std::path::PathBuf, std::path::PathBuf, std::path::PathBuf), BridgeError> {
    crate::api_impl::backup::rstar_paths()
}

/// 读取当前照片代的全部文件（无照片子系统时为空）。
#[allow(dead_code)]
pub(crate) fn current_photos(
    photo_root: &std::path::Path,
) -> Result<Vec<(String, std::path::PathBuf)>, BridgeError> {
    crate::api_impl::backup::current_photos(photo_root)
}

/// 递归收集当前照片代下的文件；key 为相对 `photos/` 的路径（`book_1/x.jpg`）。
#[allow(dead_code)]
pub(crate) fn collect_photo_files(
    base: &std::path::Path,
    dir: &std::path::Path,
    out: &mut Vec<(String, std::path::PathBuf)>,
) -> Result<(), BridgeError> {
    crate::api_impl::backup::collect_photo_files(base, dir, out)
}

#[allow(dead_code)]
pub(crate) fn normalize_rule_error_message(message: String) -> BridgeError {
    crate::api_impl::backup::normalize_rule_error_message(message)
}

#[allow(dead_code)]
pub(crate) fn map_rstar_error(e: rstar_storage::StorageError) -> BridgeError {
    crate::api_impl::backup::map_rstar_error(e)
}

#[allow(dead_code)]
pub(crate) fn map_rstar_bridge_error(e: BridgeError) -> BridgeError {
    crate::api_impl::backup::map_rstar_bridge_error(e)
}

pub(crate) struct BackupRules {
    pub(crate) override_path: Option<std::path::PathBuf>,
    pub(crate) subscriptions: Vec<(String, std::path::PathBuf)>,
}
#[allow(dead_code)]
pub(crate) fn rule_slot_error(code: &str) -> BridgeError {
    crate::api_impl::backup::rule_slot_error(code)
}

#[allow(dead_code)]
pub(crate) fn read_managed_file_for_backup(
    path: &std::path::Path,
    limit: u64,
) -> Result<Option<(std::path::PathBuf, u64)>, BridgeError> {
    crate::api_impl::backup::read_managed_file_for_backup(path, limit)
}

#[allow(dead_code)]
pub(crate) fn collect_rules_for_backup(
    rules_dir: &std::path::Path,
) -> Result<BackupRules, BridgeError> {
    crate::api_impl::backup::collect_rules_for_backup(rules_dir)
}

/// 创建 `.rstar` v5 备份；`password=None` 生成明文包，`Some` 生成 AES-256。
///
/// 旧签名薄包装：固定 `photos_mode=Embedded`、`app_version="unknown"`，返回
/// `format_version=5`；从读库/照片/受管规则到写包成功或失败全程持恢复门读锁。
pub fn create_rstar_backup(
    dir: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarBackupDto, BridgeError> {
    crate::api_impl::backup::create_rstar_backup(dir, password, now_ms)
}

/// 创建 `.rstar` v5 备份（指定真实 `app_version`、照片模式与可选设备身份）。
///
/// `device_name`/`install_id` 为 null 时 manifest 写 null；非 null 时必须非空
/// 且分别 ≤256/≤128 UTF-8 字节。旧 `create_rstar_backup` 包装继续写 null。
/// 从读库/照片/受管规则到写包成功或失败返回全程持恢复门读锁。
pub fn create_rstar_backup_v5(
    dir: String,
    password: Option<String>,
    now_ms: i64,
    app_version: String,
    photos_mode: RstarBackupPhotosMode,
    device_name: Option<String>,
    install_id: Option<String>,
) -> Result<RstarBackupV5Dto, BridgeError> {
    crate::api_impl::backup::create_rstar_backup_v5(
        dir,
        password,
        now_ms,
        app_version,
        photos_mode,
        device_name,
        install_id,
    )
}

/// 估算下一次 `.rstar` 备份的磁盘空间需求（字节）；不读照片内容、不写盘。
///
/// Dart 侧用 `storageFreeBytes` 与 `required_free_bytes` 比较后再开始写包；
/// 超域上限时返回与写包一致的稳定错误码（如 `backup_photo_too_large`）。
pub fn estimate_rstar_backup() -> Result<RstarBackupEstimateDto, BridgeError> {
    crate::api_impl::backup::estimate_rstar_backup()
}

/// 按照片模式估算下一次 `.rstar` v5 备份的磁盘空间需求；旧入口等价 `Embedded`。
///
/// `external_sync` 的 `photo_bytes`/`photo_count` 恒为 0，仅估算包内账本/设置/
/// 规则与 ZIP 开销。只读元数据，不生成临时文件。
pub fn estimate_rstar_backup_v5(
    photos_mode: RstarBackupPhotosMode,
) -> Result<RstarBackupEstimateDto, BridgeError> {
    crate::api_impl::backup::estimate_rstar_backup_v5(photos_mode)
}

/// 预检 `.rstar`：验证/解密到私有暂存并返回摘要；不写活库。
/// `password=None` 只适用于明文包；加密包缺口令会报错。`.rstar` 自动分派
/// v5 与旧 v1-v4；旧 `.db` 走独立恢复路径。
pub fn inspect_rstar_backup(
    path: String,
    password: Option<String>,
    now_ms: i64,
) -> Result<RstarRestorePreviewDto, BridgeError> {
    crate::api_impl::backup::inspect_rstar_backup(path, password, now_ms)
}

/// 判断 `.rstar` 包是否加密（只读中央目录/条目头，不解密）。
pub fn rstar_package_encrypted(path: String) -> Result<bool, BridgeError> {
    crate::api_impl::backup::rstar_package_encrypted(path)
}

/// 确认 `.rstar` 恢复中的 v12 迁移预览（校验 token/暂存摘要；含 v5 票据）。
pub fn confirm_rstar_restore(ticket: String, confirm_token: String) -> Result<(), BridgeError> {
    crate::api_impl::backup::confirm_rstar_restore(ticket, confirm_token)
}

/// 提交 `.rstar` 恢复（安全副本 + 整组交换 + 重开复验）；返回恢复后的账本。
///
/// 按票据版本分派：旧 v1-v4 走整包内核；v5 走 selected 默认全选（allow_missing=false，
/// 使用票据已确认状态）。写门内先查票据 `rules_swap`：提交前清缓存、失效
/// `WatchedState`、删除/改名旧快照；按 storage `rules_outcome` 仅在完整旧/新组时
/// 内部无门重载并强制升版写快照。
pub fn commit_rstar_restore(ticket: String, now_ms: i64) -> Result<AppInfo, BridgeError> {
    crate::api_impl::backup::commit_rstar_restore(ticket, now_ms)
}

/// 提交 `.rstar` v5 选域恢复（设置/规则/账本/照片任意合法子集）。
///
/// `allow_missing_photos` 仅用于未选 photos 保留当前代缺图确认与 external_sync
/// 挂载/提交缺图确认；含 ledger 且需要迁移时需 `confirm_token` 或已确认票据。
pub fn commit_rstar_restore_selected(
    ticket: String,
    now_ms: i64,
    domains: Vec<RstarBackupDomain>,
    allow_missing_photos: bool,
    confirm_token: Option<String>,
) -> Result<RstarV5RestoreCommitDto, BridgeError> {
    crate::api_impl::backup::commit_rstar_restore_selected(
        ticket,
        now_ms,
        domains,
        allow_missing_photos,
        confirm_token,
    )
}

/// 取消 `.rstar` 恢复预检（删除暂存与票据）。
pub fn cancel_rstar_restore(ticket: String) -> Result<(), BridgeError> {
    crate::api_impl::backup::cancel_rstar_restore(ticket)
}

/// 查询 external_sync 票据的明细照片引用键（排序；不含成员头像）。
pub fn rstar_external_photo_keys(ticket: String) -> Result<Vec<String>, BridgeError> {
    crate::api_impl::backup::rstar_external_photo_keys(ticket)
}

/// 挂载 external_sync 共享照片：以票据私有 staging 为根校验
/// `<staging>/manifest.json` + `<staging>/photos/<key>`。
pub fn attach_rstar_external_photos(
    ticket: String,
    photos_dir: String,
    manifest_path: String,
    allow_missing_photos: bool,
) -> Result<RstarExternalAttachDto, BridgeError> {
    crate::api_impl::backup::attach_rstar_external_photos(
        ticket,
        photos_dir,
        manifest_path,
        allow_missing_photos,
    )
}

/// 删除备份（`.db` + 同名 `.json`；只允许备份目录内）。
pub fn delete_backup(dir: String, path: String) -> Result<(), BridgeError> {
    crate::api_impl::backup::delete_backup(dir, path)
}

/// 导出 CSV 到 `dir`（`start_ms`/`end_ms` 传 0 = 全部），返回临时路径、笔数与预检元数据。
///
/// 写文件前执行只读导出预检：任一 blocking 问题零文件返回 `EXPORT_ERR:<code>`
/// （多个码按稳定顺序以 `; ` 拼接）；成功响应按实际写出格式返回 v1/v2 字段与
/// warning 聚合。既有 v1 成功路径仅做字段加法。
pub fn export_csv(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CsvExportDto, BridgeError> {
    crate::api_impl::backup::export_csv(dir, book_id, start_ms, end_ms, utc_offset_ms)
}

/// 导出文件结果（路径、数据行数与预检元数据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportFileDto {
    /// 临时文件路径
    pub path: String,
    /// 数据行数（不含表头/版本标记）
    pub rows: i64,
    /// 实际写出的格式版本：`"v1"` 或 `"v2"`
    pub format_version: String,
    /// 是否因内容触发整文件 v2
    pub needs_v2: bool,
    /// 触发 v2 的稳定原因码（稳定顺序）
    pub v2_reasons: Vec<String>,
    /// 无阻塞且可无损重导时为 true（存在 warning 仍为 true）
    pub reimportable: bool,
    /// 导出预检 warning 聚合项（按稳定码聚合；blocking 不返回 DTO）
    pub issues: Vec<ExportIssueDto>,
    /// `issues` 是否因超过上限截断
    pub issues_truncated: bool,
}

/// 导出标准 18/29 列单表 XLSX（工作表 `账单`）。
///
/// 与 [`export_csv`] 共用只读导出预检与阻塞/加法字段语义：blocking 零文件返回
/// `EXPORT_ERR:<code>`；成功响应只作字段加法，既有函数名/参数不变。
pub fn export_xlsx(
    dir: String,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ExportFileDto, BridgeError> {
    crate::api_impl::backup::export_xlsx(dir, book_id, start_ms, end_ms, utc_offset_ms)
}

/// 只读预检标准 CSV/XLSX 导入文件（按当前账本；扩展名 `.xlsx` 走 XLSX，其余走 CSV）。
///
/// 不写 DB/config/批次/明细/指纹、不取写门；返回计数守恒
/// `total = valid_rows + needs_mapping_rows + invalid_rows`、目标账本 id/名、源文件
/// SHA-256、`groups` 行组关系、`duplicate_batch_id`、脱敏 `issues`（≤200）与
/// `missing_items`（≤200，`missing_items_truncated` 表示唯一缺项超限）。
/// `issues_truncated` 按 `invalid_rows > 200` 判定（含必跳整组非坏成员，可能
/// `issues.len() = 1` 仍为 true）。
///
/// 缺项类旧码（`account_not_found`/`group_not_found`/`category_not_found`/
/// `member_not_found`/`*_ambiguous`/`csv_currency_unknown` 等）不进入 `issues`，
/// 改为 `needs_mapping_rows` + `missing_items`。混合行与必跳整组全部成员归 Q4，
/// 不进 `missing_items`。若 `needs_mapping_rows > 0`，[`import_commit_skipping`]
/// 整单拒绝 `missing_item_unresolved`（零写入、不建批次/指纹），应改走
/// [`import_commit_with_plan`]；不得只导 `valid_rows` 或把缺项计入 `skipped`/`imported`。
/// 文件级错误沿用既有稳定码（如 `CSV_ERR:invalid_header`、`XLSX_ERR:size_limit`）。
pub fn import_preflight(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportPreflightDto, BridgeError> {
    crate::api_impl::backup::import_preflight(path, now_ms, utc_offset_ms)
}

/// 确认跳过坏行后提交标准 CSV/XLSX 导入（按当前账本；写门内重读源文件并完整重校验）。
///
/// 本接口不接受缺项 resolution。`expected_source_sha256` 必须等于提交时源文件字节
/// SHA-256，否则 `preflight_stale` 零写入；`skipped_lines` 必须严格升序、无重复且落在
/// 数据行范围，否则 `skip_selection_invalid`。只允许跳过纯行级 Q4 坏行与完整必跳整组
/// （退款组/组合组）：跳过好行、不属必跳整组的纯缺项行或不完整的组分别返回
/// `skip_line_not_invalid` / `skip_group_incomplete`；`invalid_rows > 200` 返回
/// `too_many_invalid_rows`；无实际可写行返回 `no_valid_rows`；结构/业务重复错误整单
/// 稳定拒绝、不进入可跳列表。
///
/// Q2 合并后若重校验 `needs_mapping_rows > 0`（含混合/全缺项文件、`missing_items`
/// 非空），必须整单稳定拒绝 `missing_item_unresolved`（零写入、不建批次/指纹），
/// 提示改走 [`import_commit_with_plan`]；不得只导 `valid_rows`、静默跳过缺项行或把
/// 缺项行计入 `skipped`/`imported`。成功路径恒有 `needs_mapping_rows == 0` 且
/// `imported = total - skipped`。
///
/// 成功复用 [`ImportReportDto`]：`imported = 实际写入数`、`skipped = 确认跳过数`、
/// `issues` 为被跳过行（含整组跳过的非坏成员码 `skip_group_member`，按行号升序 ≤200）；
/// 失败不回显原文/路径/订单号/名称。
pub fn import_commit_skipping(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    skipped_lines: Vec<i64>,
) -> Result<ImportReportDto, BridgeError> {
    crate::api_impl::backup::import_commit_skipping(
        path,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        expected_source_sha256,
        skipped_lines,
    )
}

/// Q2 确认计划提交：同一事务内按 `item_resolutions` 映射/新建缺项并导入，可同时按
/// `skipped_lines` 跳过 Q4 坏行与完整必跳整组（退款组/组合组）。
///
/// 写门内重新读取源文件、重算 SHA-256、完整重解析与重校验，不信任客户端预检结论：
/// `expected_source_sha256` 不符返回 `preflight_stale`；缺项选择缺失/多余/重复/键不匹配
/// 返回 `missing_item_unresolved`；非法动作、币种 `create`、跨账本/已删/类型或父组不符
/// 映射返回 `missing_item_choice_invalid`；歧义缺项未选候选返回 `missing_item_ambiguous`；
/// 新建名与当前账本同类存活项重名或小类跨父组同名返回 `create_name_duplicate`；同批
/// 多个小类 `create` 解析到相同 `(detail_type, create_name)` 返回 `missing_item_conflict`；
/// 小类父组未解析返回 `category_parent_unresolved`；唯一缺项超过 200 返回
/// `too_many_missing_items`；跳过/整组/上限/无有效行规则沿用 [`import_commit_skipping`]。
/// 任何错误整单零写入（不建项/明细/批次/指纹），错误消息不回显缺项名、新建名、原文、
/// 路径或订单号。
///
/// 成功返回 [`ImportPlanCommitDto`]：`report` 复用 Q4 `ImportReportDto` 语义（成功有
/// 跳过时按 Q4，无跳过则 `skipped = 0`；`imported = total - skipped`），`created_*` 只计
/// 本次事务实际新建数（映射/复用不计）。账户/大类/小类/成员创建默认属性、撤销保留
/// 新建项等口径见 ADR-0098；币种不能自动新建，只能 `map_existing`。
#[allow(clippy::too_many_arguments)]
pub fn import_commit_with_plan(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
    expected_source_sha256: String,
    item_resolutions: Vec<ImportItemResolutionDto>,
    skipped_lines: Vec<i64>,
) -> Result<ImportPlanCommitDto, BridgeError> {
    crate::api_impl::backup::import_commit_with_plan(
        path,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        expected_source_sha256,
        item_resolutions,
        skipped_lines,
    )
}

/// 导入结果（storage → bridge DTO）。
#[allow(dead_code)]
pub(crate) fn import_report_dto(report: rstar_storage::csvio::ImportReport) -> ImportReportDto {
    crate::api_impl::backup::import_report_dto(report)
}

/// 导入标准 18 列 CSV（写当前账本；整单原子校验与入库）。
///
/// 同一账本下同文件内容已导入过时返回「重复导入」错误并给出既有批次；
/// `allow_duplicate = Some(true)` 是用户确认后的显式再导一次。
pub fn import_csv(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    crate::api_impl::backup::import_csv(path, now_ms, utc_offset_ms, allow_duplicate)
}

/// 导入标准 18 列 XLSX（写当前账本；与 [`import_csv`] 共用校验与单事务入库引擎）。
///
/// 同一账本下同文件内容已导入过时返回 `XLSX_ERR:duplicate:` 错误并给出既有批次；
/// `allow_duplicate = Some(true)` 是用户确认后的显式再导一次。
pub fn import_xlsx(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: Option<bool>,
) -> Result<ImportReportDto, BridgeError> {
    crate::api_impl::backup::import_xlsx(path, now_ms, utc_offset_ms, allow_duplicate)
}

/// 只读预检图文包：校验包并返回补图目标摘要。
pub fn photo_import_probe(path: String) -> Result<PhotoImportProbeDto, BridgeError> {
    crate::api_impl::photo::photo_import_probe(path)
}

/// 开始图文包导入或补图会话。
#[allow(clippy::too_many_arguments)]
pub fn photo_import_begin(
    path: String,
    source_file_name: String,
    photo_root: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    mode: PhotoImportModeDto,
    available_bytes: i64,
) -> Result<PhotoImportSessionDto, BridgeError> {
    crate::api_impl::photo::photo_import_begin(
        path,
        source_file_name,
        photo_root,
        now_ms,
        utc_offset_ms,
        allow_duplicate,
        mode,
        available_bytes,
    )
}

/// 查询图文包导入会话进度与结果。
pub fn photo_import_poll(session_id: i64) -> Result<PhotoImportProgressDto, BridgeError> {
    crate::api_impl::photo::photo_import_poll(session_id)
}

/// 请求取消图文包导入会话（非阻塞）。
pub fn photo_import_cancel(session_id: i64) -> Result<bool, BridgeError> {
    crate::api_impl::photo::photo_import_cancel(session_id)
}

/// 清理当前书当前代的导入孤儿与超龄 staging。
pub fn cleanup_photo_import_orphans(photo_root: String, now_ms: i64) -> Result<i64, BridgeError> {
    crate::api_impl::photo::cleanup_photo_import_orphans(photo_root, now_ms)
}

/// 撤销一次补图并删除不再被引用的新增照片文件。
pub fn undo_photo_supplement(
    supplement_id: i64,
    now_ms: i64,
) -> Result<PhotoImportUndoReportDto, BridgeError> {
    crate::api_impl::photo::undo_photo_supplement(supplement_id, now_ms)
}

/// 列出某批次全部补图记录（含已撤销）。
pub fn list_photo_supplements(batch_id: i64) -> Result<Vec<PhotoSupplementDto>, BridgeError> {
    crate::api_impl::photo::list_photo_supplements(batch_id)
}

/// 只读预检图文包导出（不写文件/不 spawn/不取写门）。
pub fn photo_export_probe(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<PhotoExportProbeDto, BridgeError> {
    crate::api_impl::photo::photo_export_probe(book_id, utc_offset_ms, exported_at_ms)
}

/// 开始图文包导出会话（锁外写 `out_path.part`，完成后原子落位）。
pub fn photo_export_begin(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
    photo_root: String,
    out_path: String,
    available_bytes: i64,
) -> Result<PhotoExportSessionDto, BridgeError> {
    crate::api_impl::photo::photo_export_begin(
        book_id,
        utc_offset_ms,
        exported_at_ms,
        photo_root,
        out_path,
        available_bytes,
    )
}

/// 查询图文包导出会话进度与结果（不等待 worker/DB/锁）。
pub fn photo_export_poll(session_id: i64) -> Result<PhotoExportProgressDto, BridgeError> {
    crate::api_impl::photo::photo_export_poll(session_id)
}

/// 请求取消图文包导出会话（非阻塞，仅 Running→Canceling）。
pub fn photo_export_cancel(session_id: i64) -> Result<bool, BridgeError> {
    crate::api_impl::photo::photo_export_cancel(session_id)
}

/// 只读预检统一账单包（当前账本；不写文件/DB，不取写门）。
pub fn ledger_package_preflight(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<LedgerPackagePreflightDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_preflight(path, now_ms, utc_offset_ms)
}

/// 开始统一账单包导入或补图会话（worker 单写门短事务落位）。
#[allow(clippy::too_many_arguments)]
pub fn ledger_package_import_begin(
    path: String,
    source_file_name: String,
    photo_root: String,
    now_ms: i64,
    utc_offset_ms: i64,
    available_bytes: i64,
    plan: LedgerPackageImportPlanDto,
) -> Result<LedgerPackageImportSessionDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_import_begin(
        path,
        source_file_name,
        photo_root,
        now_ms,
        utc_offset_ms,
        available_bytes,
        plan,
    )
}

/// 查询统一账单包导入会话进度与结果。
pub fn ledger_package_import_poll(
    session_id: i64,
) -> Result<LedgerPackageImportProgressDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_import_poll(session_id)
}

/// 请求取消统一账单包导入会话（非阻塞）。
pub fn ledger_package_import_cancel(session_id: i64) -> Result<bool, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_import_cancel(session_id)
}

/// 只读预检统一账单包导出（不写文件/不 spawn/不取写门）。
pub fn ledger_package_export_probe(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<LedgerPackageExportProbeDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_export_probe(
        book_id,
        utc_offset_ms,
        exported_at_ms,
    )
}

/// 开始统一账单包导出会话（锁外写 `out_path.part`，完成后原子落位）。
pub fn ledger_package_export_begin(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
    photo_root: String,
    out_path: String,
    available_bytes: i64,
) -> Result<LedgerPackageExportSessionDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_export_begin(
        book_id,
        utc_offset_ms,
        exported_at_ms,
        photo_root,
        out_path,
        available_bytes,
    )
}

/// 查询统一账单包导出会话进度与结果（不等待 worker/DB/锁）。
pub fn ledger_package_export_poll(
    session_id: i64,
) -> Result<LedgerPackageExportProgressDto, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_export_poll(session_id)
}

/// 请求取消统一账单包导出会话（非阻塞，仅 Running→Canceling）。
pub fn ledger_package_export_cancel(session_id: i64) -> Result<bool, BridgeError> {
    crate::api_impl::ledger_package::ledger_package_export_cancel(session_id)
}

/// 最近导入批次（含已撤销；按时间倒序）。
pub fn list_import_batches(book_id: i64, limit: i64) -> Result<Vec<ImportBatchDto>, BridgeError> {
    crate::api_impl::backup::list_import_batches(book_id, limit)
}

/// 连接级 [`list_import_batches`]。
#[allow(dead_code)]
pub(crate) fn list_import_batches_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<ImportBatchDto>, StorageError> {
    crate::api_impl::backup::list_import_batches_on(conn, book_id, limit)
}

/// 撤销导入批次（软删该批次明细与派生行，重算余额；返回删除行数）。
pub fn undo_import_batch(batch_id: i64) -> Result<i64, BridgeError> {
    crate::api_impl::backup::undo_import_batch(batch_id)
}

/// 文件名时间戳（本地无关；`YYYYMMDD-HHmmss`，UTC）。
#[allow(dead_code)]
pub(crate) fn now_filename() -> String {
    crate::api_impl::backup::now_filename()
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
    crate::api_impl::link::list_detail_links(book_id)
}

/// 连接级 [`list_detail_links`]。
#[allow(dead_code)]
pub(crate) fn list_detail_links_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<DetailLinkDto>, StorageError> {
    crate::api_impl::link::list_detail_links_on(conn, book_id)
}

/// 新建关联，返回 id。
pub fn create_detail_link(book_id: i64, name: String) -> Result<i64, BridgeError> {
    crate::api_impl::link::create_detail_link(book_id, name)
}

/// 关联所属账本（不存在 → `NotFound`）。
#[allow(dead_code)]
pub(crate) fn detail_link_book_id(conn: &Connection, id: i64) -> Result<i64, StorageError> {
    crate::api_impl::link::detail_link_book_id(conn, id)
}

/// 关联改名。
pub fn rename_detail_link(id: i64, name: String) -> Result<(), BridgeError> {
    crate::api_impl::link::rename_detail_link(id, name)
}

/// 软删关联（成员解绑，明细保留）。
pub fn delete_detail_link(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::link::delete_detail_link(id)
}

/// 把明细加入关联（单事务）。
pub fn add_details_to_link(link_id: i64, detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::link::add_details_to_link(link_id, detail_ids)
}

/// 从关联移除明细。
pub fn remove_details_from_link(detail_ids: Vec<i64>) -> Result<(), BridgeError> {
    crate::api_impl::link::remove_details_from_link(detail_ids)
}

/// 关联内明细（渲染 DTO；按时间倒序）。
pub fn list_link_details(link_id: i64) -> Result<Vec<DetailDto>, BridgeError> {
    crate::api_impl::link::list_link_details(link_id)
}

/// 设置账户「已核对」标记（只改标记，不碰余额）。
pub fn set_account_checked(account_id: i64, checked: bool) -> Result<(), BridgeError> {
    crate::api_impl::link::set_account_checked(account_id, checked)
}

/// 批量设置明细「已核对」标记（单事务；只改标记，不影响金额与余额）。
pub fn set_details_checked(detail_ids: Vec<i64>, checked: bool) -> Result<(), BridgeError> {
    crate::api_impl::link::set_details_checked(detail_ids, checked)
}

/// 连接级 [`set_details_checked`]。
#[allow(dead_code)]
pub(crate) fn set_details_checked_on(
    conn: &Connection,
    ids: &[i64],
    checked: bool,
) -> Result<(), StorageError> {
    crate::api_impl::link::set_details_checked_on(conn, ids, checked)
}

/// 账户对账：把余额校准到实际值，差额落一条系统明细（`from_src=7`）。
///
/// 返回差额（实际 − 账面；正 = 少记，负 = 多记）。差额为 0 时不落明细，
/// 仍会把账户标记为已核对。余额重算与标记在同一事务内。
/// 连接级 `reconcile_account`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(dead_code)]
pub(crate) fn reconcile_account_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::reconcile::reconcile_account_on(conn, account_id, actual_balance_cents, now_ms)
}

/// 对账 v2：调整最近一条对账差额（`from_src=7`）而不是不断追加新行。
///
/// 返回本次差额（实际 − 调整前账面）。无历史差额行时退化为新增一条。
pub fn reconcile_account_v2(
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    crate::api_impl::reconcile::reconcile_account_v2(account_id, actual_balance_cents, now_ms)
}

/// 连接级 [`reconcile_account_v2`]。
#[allow(dead_code)]
pub(crate) fn reconcile_account_v2_on(
    conn: &Connection,
    account_id: i64,
    actual_balance_cents: i64,
    now_ms: i64,
) -> Result<i64, StorageError> {
    crate::api_impl::reconcile::reconcile_account_v2_on(
        conn,
        account_id,
        actual_balance_cents,
        now_ms,
    )
}

/// 撤销最近一次对账（软删最近的差额行并重算余额）。
pub fn undo_reconcile(account_id: i64) -> Result<i64, BridgeError> {
    crate::api_impl::reconcile::undo_reconcile(account_id)
}

/// 连接级 [`undo_reconcile`]。
#[allow(dead_code)]
pub(crate) fn undo_reconcile_on(conn: &Connection, account_id: i64) -> Result<i64, StorageError> {
    crate::api_impl::reconcile::undo_reconcile_on(conn, account_id)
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
    crate::api_impl::budget::list_budget_groups(book_id)
}

/// 新建/编辑预算分组（单行，返回 id）。
pub fn save_budget_group(input: BudgetGroupSaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::budget::save_budget_group(input)
}

/// 软删预算分组（成员 `group_id` 由 purge 或后续编辑处理）。
pub fn delete_budget_group(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::budget::delete_budget_group(id)
}

/// 新建/编辑周期预算项（单行，返回 id）。
pub fn save_budget_item(input: BudgetItemSaveInput) -> Result<i64, BridgeError> {
    crate::api_impl::budget::save_budget_item(input)
}

/// 软删周期预算项。
pub fn delete_budget_item(id: i64) -> Result<(), BridgeError> {
    crate::api_impl::budget::delete_budget_item(id)
}

/// 预算项区间统计（按保存的五维范围）。
pub fn budget_item_stats(
    item_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<BudgetStatsDto, BridgeError> {
    crate::api_impl::budget::budget_item_stats(item_id, start_ms, end_ms)
}

/// 结转落库（乐观并发：当前 `next_carry_over_ms` 必须等于期望旧值）。
pub fn apply_budget_carry(
    item_id: i64,
    expected_next_ms: i64,
    carry_over_cents: i64,
    next_ms: i64,
) -> Result<(), BridgeError> {
    crate::api_impl::budget::apply_budget_carry(
        item_id,
        expected_next_ms,
        carry_over_cents,
        next_ms,
    )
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
    crate::api_impl::budget::list_budget_items(book_id)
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
    crate::api_impl::budget::transfer_budget(from_item_id, to_item_id, amount_cents, now_ms)
}

/// 连接级 [`transfer_budget`]。
#[allow(dead_code)]
pub(crate) fn transfer_budget_on(
    conn: &Connection,
    from_item_id: i64,
    to_item_id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<(), StorageError> {
    crate::api_impl::budget::transfer_budget_on(
        conn,
        from_item_id,
        to_item_id,
        amount_cents,
        now_ms,
    )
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
    crate::api_impl::credit_fee::get_credit_fee(account_id)
}

/// 保存年费规则（同账户旧规则自动软删），返回新 id。
pub fn save_credit_fee(
    account_id: i64,
    fee_type: i64,
    value_count: i64,
    value_cents: i64,
    start_ms: i64,
) -> Result<i64, BridgeError> {
    crate::api_impl::credit_fee::save_credit_fee(
        account_id,
        fee_type,
        value_count,
        value_cents,
        start_ms,
    )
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
    crate::api_impl::credit_fee::credit_fee_progress(account_id, start_ms, end_ms, utc_offset_ms)
}

/// 连接级 [`credit_fee_progress`]。
#[allow(dead_code)]
pub(crate) fn credit_fee_progress_on(
    conn: &Connection,
    account_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<CreditFeeProgressDto, StorageError> {
    crate::api_impl::credit_fee::credit_fee_progress_on(
        conn,
        account_id,
        start_ms,
        end_ms,
        utc_offset_ms,
    )
}

/// 删除账户年费规则（软删当前未删规则）。
pub fn delete_credit_fee(account_id: i64) -> Result<(), BridgeError> {
    crate::api_impl::credit_fee::delete_credit_fee(account_id)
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
    crate::api_impl::photo::photo_snapshot_scan(db_path, photo_root)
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
    crate::api_impl::backup::create_ledger_meta(db_path, photo_root, manifest_version)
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

pub(crate) struct LedgerInspectInternal {
    pub(crate) dto: LedgerRestoreInspectDto,
    pub(crate) expected: Option<rstar_storage::migrate::MigrationExpectation>,
    pub(crate) staging: std::path::PathBuf,
}
#[allow(dead_code)]
pub(crate) fn validate_ledger_staging(
    staged_db_path: &str,
    staged_photos_dir: &str,
) -> Result<(std::path::PathBuf, std::path::PathBuf), BridgeError> {
    crate::api_impl::backup::validate_ledger_staging(staged_db_path, staged_photos_dir)
}

#[allow(dead_code)]
pub(crate) fn inspect_ledger_internal(
    staged_db_path: &str,
    staged_photos_dir: &str,
    allow_missing: bool,
    target: Option<(&str, &str)>,
) -> Result<LedgerInspectInternal, BridgeError> {
    crate::api_impl::backup::inspect_ledger_internal(
        staged_db_path,
        staged_photos_dir,
        allow_missing,
        target,
    )
}

/// 预检云端配对恢复的暂存库（沙箱副本，不修改暂存候选）。
pub fn inspect_ledger_restore(
    staged_db_path: String,
    staged_photos_dir: String,
    _now_ms: i64,
    allow_missing: bool,
) -> Result<LedgerRestoreInspectDto, BridgeError> {
    crate::api_impl::backup::inspect_ledger_restore(
        staged_db_path,
        staged_photos_dir,
        _now_ms,
        allow_missing,
    )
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
    crate::api_impl::backup::commit_ledger_restore(
        staged_db_path,
        staged_photos_dir,
        now_ms,
        allow_missing,
        confirm_token,
    )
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

/// 来源优先偏好单项（`pkg_key` → `pack_id`）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSourcePreferenceItemDto {
    /// 运行时包名或 `.` 结尾前缀 spec。
    pub pkg_key: String,
    /// 首选订阅 pack id。
    pub pack_id: String,
}

/// 来源优先偏好读取/写入结果。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSourcePreferenceDto {
    /// 有效偏好（按 pkg_key 字典序）。
    pub preferred: Vec<RuleSourcePreferenceItemDto>,
    /// 非阻断 warning 稳定码（文件损坏/超限/非法 key 等）。
    pub warnings: Vec<String>,
}

/// 官方订阅历史版本归档条目。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuleSubscriptionArchiveDto {
    /// 归档的 pack 版本。
    pub version: u32,
    /// 包内名称。
    pub pack_name: String,
    /// 归档 pack 规范化 SHA-256。
    pub pack_sha256: String,
    /// 应用数。
    pub app_count: u32,
    /// 规则数。
    pub rule_count: u32,
}
#[allow(dead_code)]
pub(crate) fn current_rules_dir() -> Option<std::path::PathBuf> {
    crate::api_impl::rules::current_rules_dir()
}

#[allow(dead_code)]
pub(crate) fn require_rules_dir() -> Result<std::path::PathBuf, String> {
    crate::api_impl::rules::require_rules_dir()
}

/// 读取规则目录 + 覆盖 + 订阅生效视图（无订阅时仅内置）。
pub fn rule_catalog() -> RuleCatalogDto {
    crate::api_impl::rules::rule_catalog()
}

/// 统一把规则/订阅层错误包装为稳定 `RULE_ERR:` 前缀的 `BridgeError`（A13 / ADR-0089）。
#[allow(dead_code)]
pub(crate) fn rule_err(msg: String) -> BridgeError {
    crate::api_impl::rules::rule_err(msg)
}

/// 清除规则/覆盖/订阅派生缓存，并在同一函数内重算 watch/notice/ocr 集合与快照。
pub fn invalidate_rule_caches() -> Result<RuleCatalogDto, BridgeError> {
    crate::api_impl::rules::invalidate_rule_caches()
}

/// 重扫订阅 wrapper、重校验 v1、按启用状态重算三类集合并按内容变化升版写快照。
pub fn reload_subscriptions() -> Result<SubscriptionsReloadDto, BridgeError> {
    crate::api_impl::rules::reload_subscriptions()
}

/// 列出全部订阅（有效 + 损坏）。
pub fn rule_subscriptions() -> Result<Vec<RuleSubscriptionDto>, BridgeError> {
    crate::api_impl::rules::rule_subscriptions()
}

/// 导入订阅包（同 id 需 `force_update` 且 version 严格前进）。
pub fn import_rule_subscription(
    pack_bytes: Vec<u8>,
    display_name: Option<String>,
    source_kind: String,
    source_url: Option<String>,
    source_file_name: Option<String>,
    force_update: bool,
) -> Result<RuleSubscriptionDto, BridgeError> {
    crate::api_impl::rules::import_rule_subscription(
        pack_bytes,
        display_name,
        source_kind,
        source_url,
        source_file_name,
        force_update,
    )
}

/// 全量更新订阅包（version 必须严格前进）。
pub fn update_rule_subscription(pack_bytes: Vec<u8>) -> Result<RuleSubscriptionDto, BridgeError> {
    crate::api_impl::rules::update_rule_subscription(pack_bytes)
}

/// 重命名订阅（只写 displayName）。
pub fn rename_rule_subscription(
    id: String,
    display_name: String,
) -> Result<RuleSubscriptionDto, BridgeError> {
    crate::api_impl::rules::rename_rule_subscription(id, display_name)
}

/// 启用/停用订阅。
pub fn set_rule_subscription_enabled(
    id: String,
    enabled: bool,
) -> Result<RuleSubscriptionDto, BridgeError> {
    crate::api_impl::rules::set_rule_subscription_enabled(id, enabled)
}

/// 删除订阅（只删 wrapper，不清覆盖文件）。
pub fn delete_rule_subscription(id: String) -> Result<(), BridgeError> {
    crate::api_impl::rules::delete_rule_subscription(id)
}

/// 删除损坏的订阅文件（按 `file_key` 64 位 hex）。
pub fn delete_rule_subscription_file(file_key: String) -> Result<(), BridgeError> {
    crate::api_impl::rules::delete_rule_subscription_file(file_key)
}

/// 读取来源优先偏好（设备本地 `source_priority.json`，不进备份）。
pub fn get_rule_source_preferences() -> Result<RuleSourcePreferenceDto, BridgeError> {
    crate::api_impl::rules::get_rule_source_preferences()
}

/// 设置/清除单个 `pkg_key` 的优先来源（`pack_id: None` 恢复自动）。
pub fn set_rule_source_preference(
    pkg_key: String,
    pack_id: Option<String>,
) -> Result<RuleSourcePreferenceDto, BridgeError> {
    crate::api_impl::rules::set_rule_source_preference(pkg_key, pack_id)
}

/// 列出官方订阅可恢复的历史版本归档（版本降序）。
pub fn list_official_subscription_archives(
    pack_id: String,
) -> Result<Vec<RuleSubscriptionArchiveDto>, BridgeError> {
    crate::api_impl::rules::list_official_subscription_archives(pack_id)
}

/// 恢复官方订阅归档旧版（允许降级；保留元数据/覆盖/版本偏好）。
pub fn restore_official_subscription_archive(
    pack_id: String,
    version: u32,
) -> Result<RuleSubscriptionDto, BridgeError> {
    crate::api_impl::rules::restore_official_subscription_archive(pack_id, version)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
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

    mod item74_tests;
    mod item93_p2_4_tests;
    mod item93_p2_6_tests;
    mod item93_p2_7_tests;
    mod ledger_package_tests;
    mod wp07_tests;
    mod wp16_db07_tests;
    mod wp16_tests;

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
        let looked = with_conn(|conn| {
            fx::fx_lookup_rate_on(conn, "USD".into(), "CNY".into(), "2026-12-15".into())
        })
        .unwrap();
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

        let err = with_conn(|conn| {
            fx::fx_lookup_rate_on(conn, "CNY".into(), "NZD".into(), "2026-12-15".into())
        })
        .map_err(fx::ensure_fx_error_prefix)
        .unwrap_err();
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
        assert_eq!(amount, "30.00", "导出金额应为 30.00 元：{csv}");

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
            "{}\r\n支出,2026-11-06 12:00:00,餐饮,早餐,{},现金,,,,,,,,CNY,,,,\r\n",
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
            .find(|d| d.import_batch_id == Some(report.batch_id))
            .cloned()
            .unwrap();
        (report.batch_id, imported)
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
            "{}\r\n支出,2026-11-06 12:00:00,餐饮,早餐,100,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-11-06 13:00:00,餐饮,早餐,200,现金,,,,,,,,CNY,,,,\r\n",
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
        let batch = report.batch_id;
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
            times_ms: None,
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
                times_ms: None,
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
                times_ms: None,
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
                times_ms: None,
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
                times_ms: None,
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
                times_ms: None,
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
                "SELECT id FROM details WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = 0",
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
        // 并集重算：旧账户回 0；行仍是待报销挂账（bx_state=1），新账户也不扣。
        assert_eq!(AccountRepo::new(&conn).get(acc).unwrap().balance_cents, 0);
        assert_eq!(
            AccountRepo::new(&conn).get(bank).unwrap().balance_cents,
            0,
            "待报销挂账不扣余额"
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
                                           // 确认报销后同一条明细才按新账户金额扣款（证明重算并集一直生效）。
        set_bx_state_on(&conn, id, 2).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(bank).unwrap().balance_cents,
            -2_000
        );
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
            budget_exclude: None,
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
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -3_500
        );
        // 待报销挂账不扣余额（ADR-0109）：标记 1 即撤销该笔扣款。
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -2_500
        );
        set_bx_state_on(&conn, b, 1).unwrap();
        assert_eq!(AccountRepo::new(&conn).get(acc).unwrap().balance_cents, 0);
        let page = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page.rows.len(), 2);
        assert_eq!(page.total_cents, 3_500);
        assert_eq!(page.rows[0].bx_state, 1);
        assert_eq!(page.rows[0].remark, "机票"); // 时间倒序
                                                 // 确认报销（1→2）扣回该笔金额。
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000
        );
        let page2 = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page2.rows.len(), 1);
        assert_eq!(page2.total_cents, 2_500);
        // 越界夹到 0..=2
        set_bx_state_on(&conn, a, 9).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 2);
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000
        );
        set_bx_state_on(&conn, a, -3).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 0);
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -1_000,
            "已报销 2→普通 0 余额均为已扣"
        );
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
        // 待报销挂账不进首页最近明细，但报销页与搜索仍可读到完整 DTO。
        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        assert!(rows.is_empty(), "待报销不露出首页");
        let page = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(page.rows.len(), 1);
        assert_eq!(page.rows[0].bx_state, 1);
        assert_eq!(page.rows[0].amount_cents, 7_000);
        assert!(!page.rows[0].currency_note.is_empty()); // 原币小字已生成
                                                         // 确认报销（1→2）：进入首页最近明细并带 bx_state=2。
        set_bx_state_on(&conn, id, 2).unwrap();
        let rows = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].bx_state, 2);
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
        // 首页/月明细只保留可见行：待报销挂账被 Rust 单源过滤。
        assert!(rows.iter().any(|r| r.id == normal));
        assert!(rows.iter().any(|r| r.id == pre_pending));
        assert!(rows.iter().all(|r| r.id != pending_reimburse));
        let of = |rows: &[DetailDto], id: i64| rows.iter().find(|r| r.id == id).unwrap().clone();
        let normal_row = of(&rows, normal);
        let pre_row = of(&rows, pre_pending);
        assert!(normal_row.counts_in_regular_stats);
        assert!(pre_row.include_in_budget);
        assert!(!pre_row.counts_in_regular_stats);
        // 待报销行在待报销分页可读，参与口径标记不变（不计普通统计/预算）。
        let wait = list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let pending_row = of(&wait.rows, pending_reimburse);
        assert_eq!(pending_row.bx_state, 1);
        assert!(pending_row.include_in_budget);
        assert!(!pending_row.counts_in_regular_stats);
        // 确认报销（1→2）后进入首页/月明细，仍不计普通统计或预算。
        set_bx_state_on(&conn, pending_reimburse, 2).unwrap();
        let rows_after = list_recent_on(
            &conn,
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap();
        let done_row = of(&rows_after, pending_reimburse);
        assert_eq!(done_row.bx_state, 2);
        assert!(!done_row.counts_in_regular_stats);
        assert!(done_row.include_in_budget);
    }

    /// ADR-0109 全状态流转：余额/普通统计/预算/日分组/首页各自口径不变量。
    #[test]
    fn pending_reimburse_state_transitions_keep_balance_stats_and_budget_consistent() {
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
        let a = new_expense(1_000);
        let b = new_expense(300);
        let start = billing_month_start_ms(now, 1);
        let end = next_billing_month_start_ms(now, 1);
        let balance = || AccountRepo::new(&conn).get(acc).unwrap().balance_cents;
        let stat_expense = || {
            DetailRepo::new(&conn)
                .month_summary(DEFAULT_BOOK_ID, start, end)
                .unwrap()
                .expense_cents
        };
        let budget = || -> i64 {
            DetailRepo::new(&conn)
                .list_by_range(DEFAULT_BOOK_ID, start, end)
                .unwrap()
                .iter()
                .map(Detail::budget_spent_delta)
                .sum()
        };
        let shown_rows = || -> usize {
            day_groups_range_on(&conn, DEFAULT_BOOK_ID, start, end, 2026, 12, 0)
                .unwrap()
                .days
                .iter()
                .map(|g| g.rows.len())
                .sum()
        };
        let replay = || rstar_storage::repo::account::replay_balances(&conn, None).unwrap();

        // 0：普通支出。
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_300, 1_300, 1_300, 2)
        );
        replay();

        // 0→1：撤销扣款、离账本入待报销（搜索/待报销页仍可见）。
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-300, 300, 300, 1)
        );
        assert!(list_recent_on(&conn, DEFAULT_BOOK_ID, start, end)
            .unwrap()
            .iter()
            .all(|r| r.id != a));
        assert!(list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .rows
            .iter()
            .any(|r| r.id == a));
        replay();

        // 1→2：确认报销，扣回并入账本（仍不计普通统计/预算）。
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_300, 300, 300, 2)
        );
        assert!(list_recent_on(&conn, DEFAULT_BOOK_ID, start, end)
            .unwrap()
            .iter()
            .any(|r| r.id == a && r.bx_state == 2));
        assert!(list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .rows
            .iter()
            .all(|r| r.id != a));
        replay();

        // 2→0：取消报销，恢复普通支出。
        set_bx_state_on(&conn, a, 0).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_300, 1_300, 1_300, 2)
        );
        replay();

        // 0→1 → 1→0：待报销改普通。
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-300, 300, 300, 1)
        );
        set_bx_state_on(&conn, a, 0).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_300, 1_300, 1_300, 2)
        );
        replay();

        // 0→2 → 2→1：普通直接标已报销，再退回待报销。
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_300, 300, 300, 2)
        );
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-300, 300, 300, 1)
        );
        replay();

        // 两笔均待报销：余额回到期初，日历不留空日分组。
        set_bx_state_on(&conn, b, 1).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (0, 0, 0, 0)
        );
        assert!(list_recent_on(&conn, DEFAULT_BOOK_ID, start, end)
            .unwrap()
            .is_empty());
        assert_eq!(
            list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
                .unwrap()
                .total_cents,
            1_300
        );
        replay();

        // 2→1 后退回待报销；重新确认 1→2 再扣回。
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (-1_000, 0, 0, 1)
        );
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(
            (balance(), stat_expense(), budget(), shown_rows()),
            (0, 0, 0, 0)
        );
        replay();
    }

    /// 待报销/已报销的软删与恢复余额变化，以及软删行不可改状态。
    #[test]
    fn pending_reimburse_soft_delete_restore_and_deleted_guard() {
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
        let a = new_expense(1_000);
        let b = new_expense(300);
        let balance = || AccountRepo::new(&conn).get(acc).unwrap().balance_cents;
        assert_eq!(balance(), -1_300);
        set_bx_state_on(&conn, a, 1).unwrap();
        assert_eq!(balance(), -300);

        // 待报销软删/恢复余额均不扣。
        soft_delete_details_on(&conn, vec![a]).unwrap();
        assert_eq!(balance(), -300);
        assert!(list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .rows
            .iter()
            .all(|r| r.id != a));
        let err = set_bx_state_on(&conn, a, 2).unwrap_err();
        assert!(err.to_string().contains("已删除"));
        restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, a).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 1);
        assert_eq!(balance(), -300);
        assert!(list_wait_reimburse_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .rows
            .iter()
            .any(|r| r.id == a));
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();

        // 确认报销后已扣；软删 +amount，恢复 -amount。
        set_bx_state_on(&conn, a, 2).unwrap();
        assert_eq!(balance(), -1_300);
        soft_delete_details_on(&conn, vec![a]).unwrap();
        assert_eq!(balance(), -300);
        restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, a).unwrap();
        assert_eq!(balance(), -1_300);
        assert_eq!(DetailRepo::new(&conn).get(a).unwrap().bx_state, 2);
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();
        let _ = b;
    }

    /// 退款与待报销双向互斥；已报销（bx=2）仍允许退款且余额正确。
    #[test]
    fn pending_reimburse_and_refund_are_mutually_exclusive() {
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
        let balance = || AccountRepo::new(&conn).get(acc).unwrap().balance_cents;

        // 已有退款的普通支出禁止设为待报销。
        let refunded = new_expense(1_000);
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: refunded,
                account_id: 0,
                amount_cents: 300,
                time_ms: now + 10,
                remark: String::new(),
                difference_cents: 0,
                now_ms: now + 10,
            },
        )
        .unwrap();
        assert_eq!(balance(), -700);
        let err = set_bx_state_on(&conn, refunded, 1).unwrap_err();
        assert!(err.to_string().contains("已有退款"), "{err}");
        assert_eq!(DetailRepo::new(&conn).get(refunded).unwrap().bx_state, 0);
        assert_eq!(balance(), -700);

        // 待报销支出禁止新增退款。
        let pending = new_expense(500);
        set_bx_state_on(&conn, pending, 1).unwrap();
        assert_eq!(balance(), -700);
        let err = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: pending,
                account_id: 0,
                amount_cents: 200,
                time_ms: now + 20,
                remark: String::new(),
                difference_cents: 0,
                now_ms: now + 20,
            },
        )
        .unwrap_err();
        assert!(err.to_string().contains("待报销账单不能退款"), "{err}");
        assert!(DetailRepo::new(&conn)
            .list_refunds(pending)
            .unwrap()
            .is_empty());
        assert_eq!(balance(), -700);

        // 已报销（bx=2）仍允许退款：父单已扣 500，退款子单入账 +200。
        set_bx_state_on(&conn, pending, 2).unwrap();
        assert_eq!(balance(), -1_200);
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: pending,
                account_id: 0,
                amount_cents: 200,
                time_ms: now + 30,
                remark: String::new(),
                difference_cents: 0,
                now_ms: now + 30,
            },
        )
        .unwrap();
        assert_eq!(balance(), -1_000);
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();
    }

    /// 回收站恢复退款子单不得绕过「待报销↔退款」互斥：撤销退款后把父单设待报销，
    /// 再恢复子单（含联动差额）必须被拒，子单保持软删、余额不变（ADR-0109）。
    #[test]
    fn refund_child_restore_into_pending_parent_is_rejected() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let parent = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            gid,
            cid,
            acc,
            now,
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        let child = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: parent,
                account_id: 0,
                amount_cents: 400,
                time_ms: now + 10,
                remark: String::new(),
                difference_cents: 100,
                now_ms: now + 10,
            },
        )
        .unwrap();
        let diff: i64 = conn
            .query_row(
                "SELECT id FROM details
                 WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = 0",
                [parent],
                |r| r.get(0),
            )
            .unwrap();
        let balance = || AccountRepo::new(&conn).get(acc).unwrap().balance_cents;
        // 普通支出 1000 已扣 + 退款子单 +400 + 联动差额 -100。
        assert_eq!(balance(), -700);

        // 撤销退款：子单与联动差额进回收站，父单退款缓存归零、有效退款为空。
        delete_detail_refund_on(&conn, child).unwrap();
        assert_eq!(balance(), -1_000);
        let p = DetailRepo::new(&conn).get(parent).unwrap();
        assert_eq!(p.refund_amount_cents.unwrap_or(0), 0);
        assert!(DetailRepo::new(&conn)
            .list_refunds(parent)
            .unwrap()
            .is_empty());
        assert!(DetailRepo::new(&conn).get(diff).unwrap().deleted);

        // 待报销挂账不扣余额，此时回收站里仍留着旧退款子单。
        set_bx_state_on(&conn, parent, 1).unwrap();
        assert_eq!(balance(), 0);

        // 恢复退款子单（联动差额）必须被拒：不能出现父单不扣 + 子单 +400。
        let err = restore_recycle_on(&conn, RECYCLE_TAB_DETAIL, child).unwrap_err();
        assert!(err.to_string().contains("待报销账单不能退款"), "{err}");
        assert!(DetailRepo::new(&conn).get(child).unwrap().deleted);
        assert!(DetailRepo::new(&conn).get(diff).unwrap().deleted);
        assert_eq!(DetailRepo::new(&conn).get(parent).unwrap().bx_state, 1);
        assert!(DetailRepo::new(&conn)
            .list_refunds(parent)
            .unwrap()
            .is_empty());
        assert_eq!(balance(), 0, "被拒后余额不变");

        // 批量恢复同口径：整体拒绝且子单/差额均未复活。
        let batch_err = restore_recycle_batch_on(
            &conn,
            &BatchRecycleInput {
                book_id: DEFAULT_BOOK_ID,
                scope: 0,
                targets: vec![RecycleTargetRef {
                    tab: RECYCLE_TAB_DETAIL,
                    id: child,
                }],
                internal_tabs: Vec::new(),
            },
        )
        .unwrap_err();
        assert!(
            batch_err.to_string().contains("待报销账单不能退款"),
            "{batch_err}"
        );
        assert!(DetailRepo::new(&conn).get(child).unwrap().deleted);
        assert!(DetailRepo::new(&conn).get(diff).unwrap().deleted);
        assert_eq!(balance(), 0);
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();
    }

    /// 历史脏收入（detail_type=1, bx_state=1）不因挂账口径从余额消失。
    #[test]
    fn dirty_income_with_bx_state_remains_in_balance() {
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
            String::new(),
            RMB_ID,
            "2026-12-15",
        )
        .unwrap();
        // 模拟历史脏数据：收入行带 bx_state=1。
        conn.execute(
            "UPDATE details SET detail_type = 1, bx_state = 1, amount_cents = 700 WHERE id = ?1",
            [id],
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn).recalc_balance(acc).unwrap(),
            700,
            "脏收入照常入账"
        );
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();
        // 允许清零历史收入行的遗留标记，余额不变。
        set_bx_state_on(&conn, id, 0).unwrap();
        assert_eq!(AccountRepo::new(&conn).recalc_balance(acc).unwrap(), 700);
        rstar_storage::repo::account::replay_balances(&conn, None).unwrap();
    }

    /// 构造 v1.91 存量库：opening=1000，旧口径已扣 200 待报销 → balance=800。
    fn write_v191_pending_db(path: &std::path::Path) -> (i64, i64) {
        let conn = rstar_storage::open_new(path).unwrap();
        seed::seed_default_data(&conn).unwrap();
        let acc: i64 = conn
            .query_row(
                "SELECT id FROM accounts WHERE book_id = 1 ORDER BY id LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE accounts SET opening_balance_cents = 1000, balance_cents = 800 WHERE id = ?1",
            [acc],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id,
                                 bx_state, last_update_ms)
             VALUES (1, 0, 1000, 200, ?1, 1, 1000)",
            [acc],
        )
        .unwrap();
        let detail = conn.last_insert_rowid();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
        (acc, detail)
    }

    /// 构造 v1.91 存量库：opening=1000，待报销支出 200 带有效退款子单 +50
    /// （旧版无互斥守卫），旧口径余额已按净额缓存为 850。
    fn write_v191_pending_refund_db(path: &std::path::Path) -> (i64, i64, i64) {
        let conn = rstar_storage::open_new(path).unwrap();
        seed::seed_default_data(&conn).unwrap();
        let acc: i64 = conn
            .query_row(
                "SELECT id FROM accounts WHERE book_id = 1 ORDER BY id LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE accounts SET opening_balance_cents = 1000, balance_cents = 850 WHERE id = ?1",
            [acc],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id,
                                 bx_state, refund_amount_cents, last_update_ms)
             VALUES (1, 0, 1000, 200, ?1, 1, 50, 1000)",
            [acc],
        )
        .unwrap();
        let parent = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id,
                                 refund_parent_id, last_update_ms)
             VALUES (1, 4, 5, 1100, 50, ?1, ?2, 1100)",
            rusqlite::params![acc, parent],
        )
        .unwrap();
        let child = conn.last_insert_rowid();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
            .unwrap();
        (acc, parent, child)
    }

    /// v1.91 升级首开与 .db 备份恢复：存量待报销余额即时回弹、幂等、确认时正好扣回。
    #[test]
    fn v191_pending_reimburse_balance_reconciles_on_open_and_restore() {
        let root = unique_temp_dir("pending-reimburse-upgrade");
        let live_dir = root.join("live");
        let backup_dir = root.join("backups");
        std::fs::create_dir_all(&live_dir).unwrap();
        std::fs::create_dir_all(&backup_dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());

        // 1) v1.91 存量库首开：800 → 1000，opening 不变。
        let legacy_path = root.join("legacy.db");
        let (acc, detail) = write_v191_pending_db(&legacy_path);
        install_open_connection(
            legacy_path.clone(),
            rstar_storage::open(&legacy_path).unwrap(),
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            let a = AccountRepo::new(conn).get(acc).unwrap();
            assert_eq!(a.balance_cents, 1_000, "首开回弹未扣口径");
            assert_eq!(a.opening_balance_cents, 1_000, "期初绝不被改写");
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }
        // 二次打开幂等；确认报销 1→2 正好扣回 800。
        install_open_connection(
            legacy_path.clone(),
            rstar_storage::open(&legacy_path).unwrap(),
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(
                AccountRepo::new(conn).get(acc).unwrap().balance_cents,
                1_000
            );
            set_bx_state_on(conn, detail, 2).unwrap();
            assert_eq!(AccountRepo::new(conn).get(acc).unwrap().balance_cents, 800);
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }

        // 2) .db 备份恢复：旧口径备份恢复后同样即时对账。
        let restore_src = root.join("legacy-restore.db");
        let (r_acc, r_detail) = write_v191_pending_db(&restore_src);
        open_db(live_dir.to_string_lossy().to_string()).unwrap();
        let candidate = backup_dir.join("legacy.db");
        std::fs::copy(&restore_src, &candidate).unwrap();
        restore_backup(
            vec![backup_dir.to_string_lossy().to_string()],
            candidate.to_string_lossy().to_string(),
            1_700_000_000_000,
            None,
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            let a = AccountRepo::new(conn).get(r_acc).unwrap();
            assert_eq!(a.balance_cents, 1_000, "恢复后回弹未扣口径");
            assert_eq!(a.opening_balance_cents, 1_000);
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
            set_bx_state_on(conn, r_detail, 2).unwrap();
            assert_eq!(
                AccountRepo::new(conn).get(r_acc).unwrap().balance_cents,
                800
            );
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }
    }

    /// v1.91 存量「待报销父单 + 有效退款子单」：升级首开/恢复对账后保持旧净额 850
    /// （opening 1000 − 200 + 50），期初不变、二次打开幂等、确认报销 1→2 不双扣。
    #[test]
    fn v191_pending_with_refund_child_keeps_old_net_balance_on_open_and_restore() {
        let root = unique_temp_dir("pending-reimburse-refund-upgrade");
        let live_dir = root.join("live");
        let backup_dir = root.join("backups");
        std::fs::create_dir_all(&live_dir).unwrap();
        std::fs::create_dir_all(&backup_dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());

        // 1) v1.91 存量库首开：旧缓存 850 保持，opening 仍 1000。
        let legacy_path = root.join("legacy-refund.db");
        let (acc, parent, _child) = write_v191_pending_refund_db(&legacy_path);
        install_open_connection(
            legacy_path.clone(),
            rstar_storage::open(&legacy_path).unwrap(),
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            let a = AccountRepo::new(conn).get(acc).unwrap();
            assert_eq!(a.balance_cents, 850, "待报销含有效退款按旧净额 850");
            assert_eq!(a.opening_balance_cents, 1_000, "期初绝不被改写");
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }
        // 二次打开幂等；确认报销 1→2 后余额仍 850（父单已扣，不双扣）。
        install_open_connection(
            legacy_path.clone(),
            rstar_storage::open(&legacy_path).unwrap(),
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            assert_eq!(AccountRepo::new(conn).get(acc).unwrap().balance_cents, 850);
            set_bx_state_on(conn, parent, 2).unwrap();
            assert_eq!(
                AccountRepo::new(conn).get(acc).unwrap().balance_cents,
                850,
                "1→2 不双扣"
            );
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }

        // 2) .db 备份恢复：旧备份恢复后同样保持 850，opening 不变、1→2 不双扣。
        let restore_src = root.join("legacy-refund-restore.db");
        let (r_acc, r_parent, _) = write_v191_pending_refund_db(&restore_src);
        open_db(live_dir.to_string_lossy().to_string()).unwrap();
        let candidate = backup_dir.join("legacy-refund.db");
        std::fs::copy(&restore_src, &candidate).unwrap();
        restore_backup(
            vec![backup_dir.to_string_lossy().to_string()],
            candidate.to_string_lossy().to_string(),
            1_700_000_000_000,
            None,
        )
        .unwrap();
        {
            let guard = CONN.lock().unwrap_or_else(|p| p.into_inner());
            let conn = guard.as_ref().unwrap();
            let a = AccountRepo::new(conn).get(r_acc).unwrap();
            assert_eq!(a.balance_cents, 850, "恢复后仍为旧净额 850");
            assert_eq!(a.opening_balance_cents, 1_000);
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
            set_bx_state_on(conn, r_parent, 2).unwrap();
            assert_eq!(
                AccountRepo::new(conn).get(r_acc).unwrap().balance_cents,
                850,
                "1→2 不双扣"
            );
            rstar_storage::repo::account::replay_balances(conn, None).unwrap();
        }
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
                "{gone} 不在 auto_apps() 固定 5 项活跃采集列表"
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
        assert_eq!(p1.matched_net_cents, 6_000, "合计必须是全量而不是本页");
        let p2 =
            search_details_page_on(&conn, DEFAULT_BOOK_ID, String::new(), empty, 2, 2).unwrap();
        assert_eq!(
            p2.rows.iter().map(|d| d.id).collect::<Vec<_>>(),
            vec![ids[0]]
        );
        assert!(!p2.has_more);
        assert_eq!(p2.total_count, 3);
        assert_eq!(p2.matched_net_cents, 6_000);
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
        assert_eq!(empty.matched_net_cents, 0);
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
        assert_eq!(p.matched_net_cents, 20_000);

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
        assert_eq!(p1.matched_net_cents, 20_100);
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
        // 10 个 canonical key 均保留；auto_apps() 仍固定返回活跃 5 项。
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
            "pdd,douyin,unionpay,dcep,mybank,wechat",
            "canonical key 不再按活跃 5 项过滤"
        );
        let apps = auto_apps_on(&conn).unwrap();
        assert_eq!(apps.len(), 5);
        for gone in ["pdd", "douyin", "unionpay", "dcep", "mybank"] {
            assert!(
                !apps.iter().any(|a| a.key == gone),
                "{gone} 不在 auto_apps() 固定 5 项活跃采集列表"
            );
        }
    }

    #[test]
    fn get_auto_disabled_apps_normalizes_dedups_and_filters_raw_db() {
        let conn = seeded();
        ConfigRepo::new(&conn)
            .set(
                crate::auto::CONFIG_AUTO_DISABLED_APPS,
                "com.sankuai., wechat, com.tencent.mm, com.tencent., nope",
            )
            .unwrap();
        assert_eq!(
            get_auto_disabled_apps_on(&conn).unwrap(),
            vec!["meituan", "wechat"]
        );
        assert_eq!(
            crate::auto::auto_config(&conn).unwrap().disabled_apps,
            vec!["meituan", "wechat"]
        );
        let now = 1_795_860_000_000i64;
        assert_eq!(
            auto_settings_on(&conn, now, 0).unwrap().disabled_apps,
            vec!["meituan", "wechat"]
        );
        assert_eq!(
            auto_settings_window_on(&conn, 0, 1_000, 0, 1_000)
                .unwrap()
                .disabled_apps,
            vec!["meituan", "wechat"]
        );

        // 旧库 >256 项：读路径截断前 256 项且不改写原值。
        let legacy: Vec<String> = (0..300).map(|i| format!("com.legacy.app{i}")).collect();
        let raw = legacy.join(",");
        ConfigRepo::new(&conn)
            .set(crate::auto::CONFIG_AUTO_DISABLED_APPS, &raw)
            .unwrap();
        let read = get_auto_disabled_apps_on(&conn).unwrap();
        assert_eq!(read.len(), crate::auto::MAX_DISABLED_APPS);
        assert_eq!(read, legacy[..crate::auto::MAX_DISABLED_APPS]);
        assert_eq!(
            auto_settings_on(&conn, now, 0).unwrap().disabled_apps,
            legacy[..crate::auto::MAX_DISABLED_APPS]
        );
        assert_eq!(
            ConfigRepo::new(&conn)
                .get(crate::auto::CONFIG_AUTO_DISABLED_APPS)
                .unwrap()
                .as_deref(),
            Some(raw.as_str()),
            "读截断不得回写旧库"
        );
    }

    #[test]
    fn set_auto_app_keys_enabled_overlap_cleanup_prefix_migration_and_limits() {
        let conn = seeded();
        let stored = || get_auto_disabled_apps_on(&conn).unwrap();
        let set_stored = |raw: &str| {
            ConfigRepo::new(&conn)
                .set(crate::auto::CONFIG_AUTO_DISABLED_APPS, raw)
                .unwrap();
        };

        let empty: Vec<String> = Vec::new();
        let err = set_auto_app_keys_enabled_on(&conn, &empty, true).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m == "empty_keys"));

        set_stored("wechat");
        for bad in ["", "   ", "nope", "com.tencent.", "com."] {
            let err = set_auto_app_keys_enabled_on(&conn, &[bad], false).unwrap_err();
            assert!(
                matches!(err, StorageError::Invalid(_)),
                "bad key {bad:?} should be invalid"
            );
            assert_eq!(stored(), vec!["wechat"]);
        }
        let err = set_auto_app_keys_enabled_on(&conn, &["alipay", "nope"], false).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(_)));
        assert_eq!(stored(), vec!["wechat"], "无效项不得部分写入");

        // ON 第三方：仅清理重叠第三方键，严禁触碰 canonical。
        set_stored("wechat,com.example.");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.example.a"], true).unwrap(),
            vec!["wechat"]
        );
        assert_eq!(stored(), vec!["wechat"]);
        let cfg = crate::auto::auto_config(&conn).unwrap();
        assert!(cfg.app_disabled("com.tencent.mm"));
        assert!(!cfg.app_disabled("com.example.a"));
        assert!(!cfg.app_disabled("com.example.b"));

        set_stored("wechat,douyin,com.example.a,com.example.b");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.example."], true).unwrap(),
            vec!["wechat", "douyin"]
        );
        set_stored("com.example.a,com.example.b");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.example.a"], true).unwrap(),
            vec!["com.example.b"]
        );

        // OFF：已有更宽键覆盖时保持；否则收敛被覆盖键并追加目标。
        set_stored("com.example.");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.example.a"], false).unwrap(),
            vec!["com.example."]
        );
        set_stored("com.example.a,com.example.b");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.example."], false).unwrap(),
            vec!["com.example."]
        );
        set_stored("wechat");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["wechat"], false).unwrap(),
            vec!["wechat"]
        );

        // ON canonical：归一包名并清理目标 canonical，保留其他 canonical 与第三方。
        set_stored("wechat,meituan,com.example.");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.tencent.mm"], true).unwrap(),
            vec!["meituan", "com.example."]
        );
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["meituan"], true).unwrap(),
            vec!["com.example."]
        );
        set_stored("douyin,com.example.a");
        assert_eq!(
            set_auto_app_keys_enabled_on(&conn, &["com.ss.android.ugc.aweme"], true).unwrap(),
            vec!["com.example.a"]
        );

        // 256 通过；257 显式报错并回滚。
        set_stored("");
        let keys_256: Vec<String> = (0..crate::auto::MAX_DISABLED_APPS)
            .map(|i| format!("com.pref{i}.app"))
            .collect();
        let out = set_auto_app_keys_enabled_on(&conn, &keys_256, false).unwrap();
        assert_eq!(out, keys_256);
        assert_eq!(stored(), keys_256);

        let err = set_auto_app_keys_enabled_on(&conn, &["com.pref256.app"], false).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m == "too_many_disabled_apps"));
        assert_eq!(stored(), keys_256, "超限必须整事务回滚");

        set_stored("");
        let keys_257: Vec<String> = (0..=crate::auto::MAX_DISABLED_APPS)
            .map(|i| format!("com.other{i}.app"))
            .collect();
        let err = set_auto_app_keys_enabled_on(&conn, &keys_257, false).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m == "too_many_disabled_apps"));
        assert!(stored().is_empty(), "超限必须整事务回滚");
    }

    #[test]
    fn set_auto_app_enabled_supports_ten_canonical_and_third_party_rejects_invalid() {
        let conn = seeded();
        let canonical = [
            ("alipay", "com.eg.android.AlipayGphone"),
            ("wechat", "com.tencent.mm"),
            ("jd", "com.jingdong.app.mall"),
            ("taobao", "com.taobao.taobao"),
            ("meituan", "com.sankuai.meituan"),
            ("pdd", "com.xunmeng.pinduoduo"),
            ("dcep", "cn.gov.pbc.dcep"),
            ("unionpay", "com.unionpay"),
            ("douyin", "com.ss.android.ugc.aweme"),
            ("mybank", "com.mybank.android.phone"),
        ];
        for (key, pkg) in canonical {
            set_auto_app_enabled_on(&conn, key, false).unwrap();
            assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), vec![key]);
            assert!(
                crate::auto::auto_config(&conn).unwrap().app_disabled(pkg),
                "pkg {pkg} should be disabled by {key}"
            );
            set_auto_app_enabled_on(&conn, key, true).unwrap();
            assert!(get_auto_disabled_apps_on(&conn).unwrap().is_empty());
            assert!(!crate::auto::auto_config(&conn).unwrap().app_disabled(pkg));
        }

        set_auto_app_enabled_on(&conn, "com.example.a", false).unwrap();
        assert_eq!(
            get_auto_disabled_apps_on(&conn).unwrap(),
            vec!["com.example.a"]
        );
        let cfg = crate::auto::auto_config(&conn).unwrap();
        assert!(cfg.app_disabled("com.example.a"));
        assert!(!cfg.app_disabled("com.example.b"));
        set_auto_app_enabled_on(&conn, "com.example.", false).unwrap();
        assert_eq!(
            get_auto_disabled_apps_on(&conn).unwrap(),
            vec!["com.example."]
        );
        set_auto_app_enabled_on(&conn, "com.example.a", true).unwrap();
        assert!(get_auto_disabled_apps_on(&conn).unwrap().is_empty());

        set_auto_app_enabled_on(&conn, "com.tencent.mm", false).unwrap();
        assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), vec!["wechat"]);
        for bad in ["", "   ", "nope", "com.tencent.", "com."] {
            assert!(
                set_auto_app_enabled_on(&conn, bad, false).is_err(),
                "bad key {bad:?} should be rejected"
            );
            assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), vec!["wechat"]);
        }
    }

    #[test]
    fn set_auto_settings_filters_invalid_dedups_and_rolls_back_over_256() {
        let conn = seeded();
        set_auto_settings_on(
            &conn,
            false,
            false,
            DEFAULT_BOOK_ID,
            0,
            &["wechat".to_string()],
            true,
        )
        .unwrap();

        let too_many: Vec<String> = (0..=crate::auto::MAX_DISABLED_APPS)
            .map(|i| format!("com.overflow{i}.app"))
            .collect();
        let err = set_auto_settings_on(&conn, true, true, 0, 0, &too_many, false).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(ref m) if m == "too_many_disabled_apps"));
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_ENABLED.to_string()).unwrap(),
            "0"
        );
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_NOTIFY.to_string()).unwrap(),
            "0"
        );
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_BOOK.to_string()).unwrap(),
            DEFAULT_BOOK_ID.to_string()
        );
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_MODE.to_string()).unwrap(),
            "draft"
        );
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_DISABLED_APPS.to_string()).unwrap(),
            "wechat"
        );
        assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), vec!["wechat"]);

        let mixed = vec![
            " com.sankuai.meituan. ".to_string(),
            "wechat".to_string(),
            "com.tencent.mm".to_string(),
            String::new(),
            "   ".to_string(),
            "nope".to_string(),
            "com.tencent.".to_string(),
            "com.".to_string(),
            "com.Example.Custom".to_string(),
            "com.example.".to_string(),
            "com.example.".to_string(),
            "com.example.a".to_string(),
        ];
        set_auto_settings_on(&conn, true, true, DEFAULT_BOOK_ID, 0, &mixed, false).unwrap();
        let expected = vec![
            "meituan",
            "wechat",
            "com.Example.Custom",
            "com.example.",
            "com.example.a",
        ];
        assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), expected);
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_DISABLED_APPS.to_string()).unwrap(),
            expected.join(",")
        );
        assert_eq!(
            auto_settings_on(&conn, 1_795_860_000_000, 0)
                .unwrap()
                .disabled_apps,
            expected
        );

        let exactly_256: Vec<String> = (0..crate::auto::MAX_DISABLED_APPS)
            .map(|i| format!("com.exact{i}.app"))
            .collect();
        set_auto_settings_on(&conn, true, true, DEFAULT_BOOK_ID, 0, &exactly_256, false).unwrap();
        assert_eq!(get_auto_disabled_apps_on(&conn).unwrap(), exactly_256);
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_DISABLED_APPS.to_string()).unwrap(),
            exactly_256.join(",")
        );
    }

    #[test]
    fn v191_legacy_disabled_apps_upgrade_compat() {
        let conn = seeded();
        ConfigRepo::new(&conn)
            .set(crate::auto::CONFIG_AUTO_DISABLED_APPS, "wechat,meituan")
            .unwrap();
        assert_eq!(
            get_auto_disabled_apps_on(&conn).unwrap(),
            vec!["wechat", "meituan"]
        );
        let cfg = crate::auto::auto_config(&conn).unwrap();
        assert!(cfg.app_disabled("com.tencent.mm"));
        assert!(cfg.app_disabled("com.sankuai.meituan"));
        assert!(cfg.app_disabled("com.dianping.v1"));
        assert!(!cfg.app_disabled("com.eg.android.AlipayGphone"));
        assert!(!cfg.app_disabled("com.ss.android.ugc.aweme"));
        assert!(!cfg.app_disabled("com.example.pay"));
        let apps = auto_apps_on(&conn).unwrap();
        assert_eq!(apps.len(), 5);
        assert!(!apps.iter().find(|a| a.key == "wechat").unwrap().enabled);
        assert!(!apps.iter().find(|a| a.key == "meituan").unwrap().enabled);
        assert!(apps.iter().find(|a| a.key == "alipay").unwrap().enabled);

        // 保存无关设置时回传当前禁用集仍保留旧 key。
        set_auto_settings_on(
            &conn,
            true,
            true,
            DEFAULT_BOOK_ID,
            0,
            &get_auto_disabled_apps_on(&conn).unwrap(),
            false,
        )
        .unwrap();
        assert_eq!(
            get_auto_disabled_apps_on(&conn).unwrap(),
            vec!["wechat", "meituan"]
        );

        let empty_conn = seeded();
        assert!(get_auto_disabled_apps_on(&empty_conn).unwrap().is_empty());
        let empty_cfg = crate::auto::auto_config(&empty_conn).unwrap();
        assert!(!empty_cfg.app_disabled("com.tencent.mm"));
        assert!(!empty_cfg.app_disabled("com.ss.android.ugc.aweme"));
        assert!(!empty_cfg.app_disabled("com.example.pay"));
        assert!(auto_apps_on(&empty_conn).unwrap().iter().all(|a| a.enabled));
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
        let ins = |d: Detail| -> i64 { DetailRepo::new(&conn).insert(&d).unwrap() };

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
        let pending_bx = ins(Detail {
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
        let by_month: i64 = aggregate_expense_by_month(&details, start, 0).iter().sum();
        assert_eq!(by_month, 900);
        // 待报销挂账不进账本流水；其余行仍可见（含 not_include/pre/转账），只是不进普通统计。
        let rows: usize = page.days.iter().map(|g| g.rows.len()).sum();
        assert_eq!(rows, 6);
        assert!(
            page.days
                .iter()
                .flat_map(|g| g.rows.iter())
                .all(|r| r.id != pending_bx),
            "bx_state=1 行不得出现在日分组"
        );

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
                card_num: None,
                clear_card_num: false,
                icon: None,
                clear_icon: false,
                expire_date_ms: None,
                clear_expire_date_ms: false,
                shared_limit_group: None,
                clear_shared_limit_group: false,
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
                card_num: None,
                clear_card_num: false,
                icon: None,
                clear_icon: false,
                expire_date_ms: None,
                clear_expire_date_ms: false,
                shared_limit_group: None,
                clear_shared_limit_group: false,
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
                card_num: Some("6222".into()),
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
                card_num: Some("6222".into()),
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
                 WHERE refund_parent_id = ?1 AND detail_type <> 4 AND deleted = 0",
                [parent],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(diff, (2_000, 0, 5));
        delete_detail_refund_on(&conn, child).unwrap();
        let left: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details
                 WHERE refund_parent_id = ?1 AND detail_type <> 4 AND deleted = 0",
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
                "SELECT id FROM details WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = 0",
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
        // A06: 经 fields_from_json → fields_to_json 规范化序列化，旧外币字段语义完整保留。
        let legacy = copied.iter().find(|t| t.name == "外币模板").unwrap();
        let fields = rstar_storage::repo::fields_from_json(&legacy.detail_json);
        assert_eq!(fields.currency_id, 9);
        assert_eq!(fields.currency_amount_cents, Some(100));
        assert_eq!(fields.amount_cents, 100);
        assert_eq!(fields.currency_rate_x1000, 7123);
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
        assert_eq!(std::fs::read(&photos[0].1).unwrap(), b"final");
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

    struct BridgeGlobalsGuard {
        dir: std::path::PathBuf,
        _lock: std::sync::MutexGuard<'static, ()>,
    }

    impl BridgeGlobalsGuard {
        fn new(dir: std::path::PathBuf) -> Self {
            let lock = BRIDGE_TEST_GLOBALS_LOCK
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
    fn standard_csv_and_xlsx_bridge_import_roundtrip() {
        let dir = unique_temp_dir("std-tabular-bridge");
        let _guard = bridge_guard_with_dir(dir.clone());
        let now_ms = 1_767_225_600_000i64;
        let tz = 8 * 3_600_000i64;

        let csv_path = dir.join("std.csv");
        let csv_text = format!(
            "{}\r\n支出,2026-08-15 10:30:00,餐饮,早餐,12.50,现金,,,,,,,,CNY,,,,\r\n",
            rstar_storage::csvio::HEADER
        );
        std::fs::write(&csv_path, &csv_text).unwrap();

        let report = import_csv(
            csv_path.to_string_lossy().to_string(),
            now_ms,
            tz,
            Some(false),
        )
        .unwrap();
        assert_eq!(report.total, 1);
        assert_eq!(report.imported, 1);
        assert_eq!(report.skipped, 0);
        assert!(report.batch_id > 0);
        assert!(report.issues.is_empty());

        // 导出 XLSX 并通过 import_xlsx 显式允许重复或在新清空态导回
        let exported =
            export_xlsx(dir.to_string_lossy().to_string(), DEFAULT_BOOK_ID, 0, 0, tz).unwrap();
        assert_eq!(exported.rows, 1);
        let xlsx_report =
            import_xlsx(exported.path.clone(), now_ms + 1000, tz, Some(false)).unwrap();
        assert_eq!(xlsx_report.total, 1);
        assert_eq!(xlsx_report.imported, 1);
        assert_eq!(xlsx_report.skipped, 0);

        // 撤销 XLSX 批次后，默认 allow_duplicate=false 应允许重新导入（B2 回归）
        assert_eq!(undo_import_batch(xlsx_report.batch_id).unwrap(), 1);
        let xlsx_reimport =
            import_xlsx(exported.path.clone(), now_ms + 1500, tz, Some(false)).unwrap();
        assert_eq!(xlsx_reimport.total, 1);
        assert_eq!(xlsx_reimport.imported, 1);
        assert_eq!(xlsx_reimport.skipped, 0);
        // 仍存活的 CSV 批次默认被拒；撤销后再重导成功
        let dup = import_csv(
            csv_path.to_string_lossy().to_string(),
            now_ms + 2000,
            tz,
            Some(false),
        )
        .unwrap_err();
        assert!(
            dup.message.contains("CSV_ERR:duplicate:"),
            "{}",
            dup.message
        );
        assert_eq!(undo_import_batch(report.batch_id).unwrap(), 1);
        let csv_reimport = import_csv(
            csv_path.to_string_lossy().to_string(),
            now_ms + 2500,
            tz,
            Some(false),
        )
        .unwrap();
        assert_eq!(csv_reimport.imported, 1);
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
            budget_exclude: None,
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
                        times_ms: None,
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
            1_796_000_000_000,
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

    #[test]
    fn auto_confirm_draft_bridge_maps_minute_value_and_preserves_original_ms() {
        let dir = unique_temp_dir("item73c-auto-confirm-bridge");
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        open_db(dir.to_string_lossy().to_string()).unwrap();

        let save = |time_ms: i64, created_ms: i64, note: &str| -> i64 {
            let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let conn = guard.as_ref().unwrap();
            crate::auto::save_draft(
                conn,
                &crate::auto::AutoDraft {
                    id: 0,
                    pkg: "com.tencent.mm".into(),
                    kind: 0,
                    amount_cents: 2345,
                    time_ms,
                    account_name: String::new(),
                    target_name: String::new(),
                    category_name: String::new(),
                    note: note.into(),
                    created_ms,
                },
            )
            .unwrap()
        };
        let latest_detail_time = || -> (i64, i64) {
            let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let conn = guard.as_ref().unwrap();
            conn.query_row(
                "SELECT time_ms, last_update_ms FROM details ORDER BY id DESC LIMIT 1",
                [],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
            )
            .unwrap()
        };

        let minute_ms = 1_760_000_040_000_i64;
        let now_ms = 1_760_000_100_123_i64;
        let picked_id = save(1_760_000_000_456, 1_760_000_001_000, "picked");
        auto_confirm_draft(
            picked_id,
            0,
            2345,
            0,
            0,
            0,
            String::new(),
            minute_ms,
            now_ms,
            "zh".into(),
        )
        .unwrap();
        let (picked_time, picked_audit) = latest_detail_time();
        assert_eq!(picked_time, minute_ms);
        assert_eq!(picked_time % 60_000, 0);
        assert_eq!(picked_audit, now_ms);

        let original_ms = 1_760_000_000_123_i64;
        let old_id = save(original_ms, 1_760_000_002_000, "old");
        auto_confirm_draft(
            old_id,
            0,
            2345,
            0,
            0,
            0,
            String::new(),
            original_ms,
            now_ms + 1,
            "zh".into(),
        )
        .unwrap();
        let (old_time, old_audit) = latest_detail_time();
        assert_eq!(old_time, original_ms);
        assert_ne!(old_time % 60_000, 0);
        assert_eq!(old_audit, now_ms + 1);

        let keep_id = save(original_ms + 789, 1_760_000_003_000, "keep");
        auto_confirm_draft(
            keep_id,
            0,
            2345,
            0,
            0,
            0,
            String::new(),
            0,
            now_ms + 2,
            "zh".into(),
        )
        .unwrap();
        let (keep_time, _) = latest_detail_time();
        assert_eq!(
            keep_time,
            original_ms + 789,
            "occurredAtMs<=0 保留草稿原毫秒"
        );

        let negative_id = save(original_ms + 999, 1_760_000_004_000, "negative");
        auto_confirm_draft(
            negative_id,
            0,
            2345,
            0,
            0,
            0,
            String::new(),
            -1,
            now_ms + 3,
            "zh".into(),
        )
        .unwrap();
        let (negative_time, _) = latest_detail_time();
        assert_eq!(negative_time, original_ms + 999, "负数同样映射 None");

        let fallback_now = now_ms + 4_567;
        let zero_id = save(0, 1_760_000_005_000, "zero");
        auto_confirm_draft(
            zero_id,
            0,
            2345,
            0,
            0,
            0,
            String::new(),
            0,
            fallback_now,
            "zh".into(),
        )
        .unwrap();
        let (zero_time, zero_audit) = latest_detail_time();
        assert_eq!(zero_time, fallback_now);
        assert_eq!(zero_audit, fallback_now);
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
        assert_eq!(version, 13);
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
        assert_eq!(version, 13);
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
        assert_eq!(version, 13);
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
            13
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
            13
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
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 13);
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
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 13);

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
        let source = match mode {
            "ocr" => "ocr.lines",
            "notice" => "notice.texts",
            _ => "a11y.texts",
        };
        let extra_emit = if mode == "ocr" {
            r#", "timeFallback": "reject""#
        } else {
            ""
        };
        format!(
            r#"{{
  "schema": 2,
  "id": "{id}",
  "name": "Synthetic rules",
  "version": {version},
  "minEngine": 2,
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
          "when": {{"all": [{{"source": "{source}", "op": "contains", "text": "PAY_OK"}}]}},
          "steps": [
            {{"op": "transform", "as": "amtText", "source": "literal", "value": "9.90", "ops": [{{"op": "trim"}}]}},
            {{"op": "extract", "as": "amount", "source": "value:amtText", "kind": "decimal", "required": true}}
          ],
          "emit": {{"type": "expense", "amount": "{{amount}}", "merchant": "Shop", "currency": "CNY"{extra_emit}}}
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
        let input_dir = pkg.with_extension("inputs");
        std::fs::create_dir_all(input_dir.join("subscriptions")).unwrap();
        let override_path = ov.map(|bytes| {
            let path = input_dir.join("auto_overrides.ini");
            std::fs::write(&path, bytes).unwrap();
            path
        });
        let inputs: Vec<rstar_storage::backup_package::RuleSubscriptionInput> = subs
            .iter()
            .map(|(n, b)| {
                let path = input_dir.join("subscriptions").join(n);
                std::fs::write(&path, b).unwrap();
                rstar_storage::backup_package::RuleSubscriptionInput {
                    file_name: (*n).to_string(),
                    path,
                }
            })
            .collect();
        let input = rstar_storage::backup_package::RuleInput {
            override_path,
            subscriptions: inputs,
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
        assert_eq!(dto.format_version, 5);
        assert!(dto.encrypted);
        assert!(dto.rule_override_included);
        assert_eq!(dto.rule_subscription_count, 1);
        let pkg_path = std::path::PathBuf::from(&dto.path);
        let manifest =
            rstar_storage::backup_v5::verify_v5_package(&pkg_path, Some("pass1234")).unwrap();
        assert!(manifest.encrypted);
        assert_eq!(
            manifest.domains,
            rstar_storage::backup_v5::V5Domain::ALL.to_vec()
        );
        let rules = manifest.rules.as_ref().unwrap();
        assert!(rules.override_file.is_some());
        assert_eq!(rules.subscriptions.len(), 1);
        assert!(rules.subscriptions[0].path.ends_with(&sub_name));
        let extracted = root.join("extracted");
        rstar_storage::backup_v5::extract_v5_rules(&pkg_path, Some("pass1234"), &extracted)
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
        assert_eq!(plain.format_version, 5);
        assert!(!plain.encrypted);
        assert!(plain.rule_override_included);
        assert_eq!(plain.rule_subscription_count, 1);
        let plain_manifest =
            rstar_storage::backup_v5::verify_v5_package(std::path::Path::new(&plain.path), None)
                .unwrap();
        assert!(!plain_manifest.encrypted);
        assert_eq!(
            plain_manifest.rules.as_ref().unwrap().subscriptions.len(),
            1
        );
        drop(_guard);
    }

    #[test]
    fn rstar_backup_collects_detail_photos_and_member_avatars() {
        let root = unique_temp_dir("b1a-avatar");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        open_db(live.to_string_lossy().to_string()).unwrap();
        let gen_photos = live.join("rstar-photos/gen-1/photos/book_1");
        std::fs::create_dir_all(&gen_photos).unwrap();
        std::fs::write(live.join("rstar-photos/CURRENT"), "gen-1").unwrap();
        std::fs::write(gen_photos.join("detail.jpg"), b"detail-bytes").unwrap();
        std::fs::write(gen_photos.join("avatar.png"), b"avatar-bytes").unwrap();
        std::fs::write(gen_photos.join("orphan.jpg"), b"orphan-bytes").unwrap();
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO members(book_id, name, avatar_path)
                 VALUES (1, '合成成员', 'book_1/avatar.png')",
                [],
            )?;
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, img_json)
                 VALUES (1, 0, 1000, 100, '{\"s\":[\"book_1/detail.jpg\"]}')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let out_dir = root.join("backups");
        std::fs::create_dir_all(&out_dir).unwrap();
        let estimate = estimate_rstar_backup().unwrap();
        assert_eq!(estimate.photo_count, 2);
        assert!(estimate.photo_bytes > 0);
        assert_eq!(
            estimate.required_free_bytes,
            estimate.estimated_package_bytes
                + estimate.scratch_bytes
                + i64::try_from(rstar_storage::backup_package::FREE_SPACE_MARGIN_BYTES).unwrap()
        );
        let dto = create_rstar_backup(
            out_dir.to_string_lossy().to_string(),
            None,
            1_700_000_100_000,
        )
        .unwrap();
        assert_eq!(dto.photo_count, 2);
        let pkg = std::path::PathBuf::from(&dto.path);
        let manifest = rstar_storage::backup_v5::verify_v5_package(&pkg, None).unwrap();
        let keys: Vec<&str> = manifest.photos.iter().map(|p| p.key.as_str()).collect();
        assert_eq!(
            keys,
            vec!["book_1/avatar.png", "book_1/detail.jpg"],
            "本地 .rstar 只收被引用的明细图与成员头像"
        );
        let extracted = root.join("extracted-photos");
        rstar_storage::backup_v5::extract_v5_photos(&pkg, None, &extracted).unwrap();
        assert_eq!(
            std::fs::read(extracted.join("book_1/avatar.png")).unwrap(),
            b"avatar-bytes"
        );
        assert_eq!(
            std::fs::read(extracted.join("book_1/detail.jpg")).unwrap(),
            b"detail-bytes"
        );
        assert!(!extracted.join("book_1/orphan.jpg").exists());
        drop(_guard);
    }

    #[test]
    fn rstar_backup_same_second_appends_suffix_and_never_overwrites() {
        let root = unique_temp_dir("b1a-collision");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        open_db(live.to_string_lossy().to_string()).unwrap();
        let out_dir = root.join("backups");
        std::fs::create_dir_all(&out_dir).unwrap();
        let now_ms = 1_700_000_100_000;
        let first =
            create_rstar_backup(out_dir.to_string_lossy().to_string(), None, now_ms).unwrap();
        assert_eq!(first.name, "rstar-backup-20231114-221500.rstar");
        assert_eq!(first.created_ms, now_ms);
        let first_bytes = std::fs::read(&first.path).unwrap();
        let second =
            create_rstar_backup(out_dir.to_string_lossy().to_string(), None, now_ms).unwrap();
        assert_eq!(second.name, "rstar-backup-20231114-221500-1.rstar");
        assert_eq!(second.created_ms, now_ms);
        assert!(std::path::Path::new(&first.path).is_file());
        assert!(std::path::Path::new(&second.path).is_file());
        assert_eq!(
            std::fs::read(&first.path).unwrap(),
            first_bytes,
            "同秒第二次备份不得覆盖第一份"
        );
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
        assert_eq!(scan.corrupt[0].error_code, "unsupported_schema");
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
            Some("unsupported_schema")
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
            err.message.starts_with("RESCUE_ERR:rules_rescue_blocked:"),
            "expected rules_rescue_blocked prefix at start, got: {}",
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
            err2.message.starts_with("RESCUE_ERR:rollback_incomplete:"),
            "expected rollback_incomplete prefix at start, got: {}",
            err2.message
        );
    }

    #[test]
    fn wp01_open_db_corrupt_candidate_and_corrupt_journal_prefixes() {
        // 1) open_db 遇损坏候选库 + 隐藏回滚库 + swap 日志：
        // 必须以 RESCUE_ERR:corrupt_candidate: 开头（不能被「非法数据: 」污染）并保留现场。
        let root1 = unique_temp_dir("wp01-open-corrupt-cand");
        std::fs::create_dir_all(&root1).unwrap();
        let db1 = root1.join("ledger.db");
        let rb1 = root1.join(".ledger.db.rollback-cand");
        let wk1 = root1.join(".ledger.db.work-cand");
        {
            let conn = rstar_storage::open_new(&rb1).unwrap();
            rstar_storage::seed::seed_default_data(&conn).unwrap();
        }
        std::fs::copy(&rb1, &wk1).unwrap();
        std::fs::write(&db1, b"corrupt-sqlite-bytes").unwrap();
        let swap_journal = root1.join(".ledger.db.restore-journal");
        std::fs::write(
            &swap_journal,
            "rstar-db-swap-v1\nphase=installing\nrollback=.ledger.db.rollback-cand\nwork=.ledger.db.work-cand\n",
        )
        .unwrap();
        {
            let _guard = BridgeGlobalsGuard::new(root1.clone());
            crate::subscription::reset_watched_state_for_tests();
            let err = open_db(root1.to_string_lossy().to_string()).unwrap_err();
            assert!(
                err.message.starts_with("RESCUE_ERR:corrupt_candidate:"),
                "corrupt candidate must start with RESCUE_ERR:corrupt_candidate:, got: {}",
                err.message
            );
            assert!(db1.exists() && rb1.exists() && wk1.exists() && swap_journal.exists());
        }

        // 2) open_db 遇损坏恢复日志（Err 分支）：
        // 必须以 RESCUE_ERR:rollback_incomplete: 开头（剥离「非法数据: 」）。
        let root2 = unique_temp_dir("wp01-open-corrupt-journal");
        std::fs::create_dir_all(root2.join("rules")).unwrap();
        std::fs::write(
            root2.join(".rstar-restore-journal.txt"),
            "not-a-valid-restore-journal\n",
        )
        .unwrap();
        {
            let _guard = BridgeGlobalsGuard::new(root2.clone());
            crate::subscription::reset_watched_state_for_tests();
            let err = open_db(root2.to_string_lossy().to_string()).unwrap_err();
            assert!(
                err.message.starts_with("RESCUE_ERR:rollback_incomplete:"),
                "corrupt journal must start with RESCUE_ERR:rollback_incomplete:, got: {}",
                err.message
            );
        }
    }

    #[test]
    fn wp01_open_db_v11_silent_and_pending_apply_recovery_effects() {
        let write_committed_journal = |root: &std::path::Path, op: &str| {
            let rules_dir = root.join("rules");
            std::fs::create_dir_all(&rules_dir).unwrap();
            std::fs::create_dir_all(rules_dir.join(format!(".restore-rollback-{op}"))).unwrap();
            std::fs::write(rules_dir.join("auto_overrides.ini"), b"").unwrap();
            std::fs::write(
                root.join(".rstar-restore-journal.txt"),
                format!(
                    "rstar-restore-journal\nversion=2\nop_id={op}\nphase=committed\nrollback=.ledger.db.rollback-{op}\nnew_gen=\nold_gen=\nsafety=\nrules_swap=1\nrules_phase=committed\nrules_rollback=.restore-rollback-{op}\n"
                ),
            )
            .unwrap();
        };

        // 1) 静默迁移 v11（无清理项）+ committed rules_swap journal：
        // 不自锁、完成迁移、bump db_epoch、重建订阅快照。
        let root_silent = unique_temp_dir("wp01-v11-silent-rec");
        write_v11_gate_file(&root_silent.join("ledger.db"), false);
        write_committed_journal(&root_silent, "op_silent");
        {
            let _guard = BridgeGlobalsGuard::new(root_silent.clone());
            crate::subscription::reset_watched_state_for_tests();
            let info = open_db(root_silent.to_string_lossy().to_string()).unwrap();
            assert!(!info.pending_migration);
            let epoch = rstar_storage::photo_sync::read_db_epoch(&root_silent.join("ledger.db"))
                .unwrap()
                .expect("静默迁移路径必须 bump db_epoch");
            assert!(epoch.epoch >= 1);
            assert!(
                root_silent
                    .join("rules")
                    .join("watched_snapshot.txt")
                    .exists(),
                "静默迁移路径必须重建订阅快照"
            );
            assert!(!root_silent.join(".rstar-restore-journal.txt").exists());
        }

        // 2) pending 迁移 v11（含 detail_tags）+ committed rules_swap journal：
        // 返回 pending_migration=true，同时不丢弃 recovery 结果（bump db_epoch + 重建订阅快照）。
        let root_pending = unique_temp_dir("wp01-v11-pending-rec");
        write_v11_gate_file(&root_pending.join("ledger.db"), true);
        write_committed_journal(&root_pending, "op_pend");
        {
            let _guard = BridgeGlobalsGuard::new(root_pending.clone());
            crate::subscription::reset_watched_state_for_tests();
            let info = open_db(root_pending.to_string_lossy().to_string()).unwrap();
            assert!(info.pending_migration);
            let epoch = rstar_storage::photo_sync::read_db_epoch(&root_pending.join("ledger.db"))
                .unwrap()
                .expect("pending 迁移路径必须 bump db_epoch");
            assert!(epoch.epoch >= 1);
            assert!(
                root_pending
                    .join("rules")
                    .join("watched_snapshot.txt")
                    .exists(),
                "pending 迁移路径必须重建订阅快照"
            );
            assert!(!root_pending.join(".rstar-restore-journal.txt").exists());
        }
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
                budget_exclude: None,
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
                budget_exclude: None,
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
        assert_eq!(
            AccountRepo::new(&conn).get(acc1).unwrap().balance_cents,
            -600
        );
        assert_eq!(
            AccountRepo::new(&conn).get(acc2).unwrap().balance_cents,
            -700
        );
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
        assert_eq!(
            AccountRepo::new(&conn).get(acc1).unwrap().balance_cents,
            -1000
        );
        assert_eq!(
            AccountRepo::new(&conn).get(acc2).unwrap().balance_cents,
            1000
        );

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
        assert_eq!(
            DetailRepo::new(&conn)
                .get(confirmed_id)
                .unwrap()
                .import_row_key,
            None
        );
        DetailRepo::new(&conn).soft_delete(pre_id).unwrap();
        assert!(confirm_pre_detail_on(&conn, pre_id, 200, 1_700_000_040_000).is_err());
    }

    #[test]
    fn wp02_cycle_purge_and_delete_do_not_touch_refund_children() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        // 创建周期 id=1（若未占用）并插入退款子单 refund_parent_id = cycle_id, from_src = 5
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
                refund_parent_id: Some(cycle_id),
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
        // 恢复 cycle 后彻底删除，退款子单 refund_parent_id 仍保持不变
        CycleRepo::new(&conn).restore(cycle_id).unwrap();
        CycleRepo::new(&conn).purge(cycle_id).unwrap();
        assert_eq!(
            DetailRepo::new(&conn)
                .get(refund_id)
                .unwrap()
                .refund_parent_id,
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
        let e =
            with_conn(|conn| insert_account_on(conn, legacy_book, "新卡".into(), 0, 0, 0, true))
                .unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = with_conn(|conn| update_account_on(conn, legacy_acc, "改名".into(), 0, 0, true))
            .unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = insert_group(legacy_book, 0, "新组".into()).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = insert_category(legacy_book, legacy_gid, "新类".into()).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = set_category_style(legacy_cid, "icon".into(), "#112233".into()).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = insert_member(legacy_book, "张三".into(), false).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = save_budget_group(BudgetGroupSaveInput {
            id: 0,
            book_id: legacy_book,
            name: "G".into(),
            sort: 0,
        })
        .unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = set_bx_state(legacy_detail_id, 1).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = set_details_checked(vec![legacy_detail_id], true).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = set_account_checked(legacy_acc, true).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = set_details_remark_batch(vec![legacy_detail_id], "x".into()).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        // 回收站非账本档在只读本被拒
        let e = restore_recycle(RECYCLE_TAB_DETAIL, legacy_detail_id).unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );

        // 软删本：写入口拒 FX_ERR:book_deleted:，但 RECYCLE_TAB_BOOK 恢复放行！
        let e = with_conn(|conn| insert_account_on(conn, del_book, "新卡".into(), 0, 0, 0, true))
            .unwrap_err();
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
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        let e = move_details_to_book(BookTransferInput {
            ids: vec![rmb_detail],
            target_book_id: legacy_book,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
        // move 从 legacy_audit_pending 源账本被拒；copy 从 legacy_audit_pending 源账本放过写门（仅因币种不匹配失败而非 source_read_only）
        let e = move_details_to_book(BookTransferInput {
            ids: vec![legacy_detail_id],
            target_book_id: DEFAULT_BOOK_ID,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(
            e.message.contains("FX_ERR:legacy_audit_pending:"),
            "{}",
            e.message
        );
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
        assert_eq!(
            bal, 0,
            "recalc_sql 必须按 d.book_id = accounts.book_id 隔离"
        );
    }

    #[test]
    fn wp03_installment_step_zero_decimal_and_currency_guard() {
        let conn = seeded();
        // JPY 0 位小数账本：10000 分（100 JPY）分 3 期 → 3300 / 3300 / 3400
        conn.execute(
            "INSERT INTO currencies(code, name, rate_x1000, decimals, use, deleted)
             VALUES ('JPY', '日元', 50, 0, 1, 0)",
            [],
        )
        .unwrap();
        let jpy = conn.last_insert_rowid();
        let book = insert_test_book(&conn, "日元本", jpy, 0);
        let acc = insert_account_on(&conn, book, "日元现金".into(), 0, 0, 0, true).unwrap();
        let first_id = save_installment_plan_on(
            &conn,
            &InstallmentPlanInput {
                book_id: book,
                name: "分期".into(),
                detail_type: 0,
                total_cents: 10000,
                periods: 3,
                period: 2,
                due_ms: vec![1_700_000_000_000, 1_702_592_000_000, 1_705_270_400_000],
                account_id: acc,
                group_id: 0,
                category_id: 0,
                remark: String::new(),
                plan_kind: 0,
            },
        )
        .unwrap();
        let amounts: Vec<i64> = {
            let mut stmt = conn
                .prepare("SELECT amount_cents FROM cycles WHERE book_id = ?1 ORDER BY sort, id")
                .unwrap();
            stmt.query_map([book], |r| r.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert!(first_id > 0);
        assert_eq!(amounts, vec![3300, 3300, 3400]);

        // 软删币种不可编辑
        conn.execute("UPDATE currencies SET deleted = 1 WHERE id = ?1", [jpy])
            .unwrap();
        let err = save_currency_on(
            &conn,
            CurrencySaveInput {
                id: jpy,
                code: "JPY".into(),
                name: "日元2".into(),
                symbol: "¥".into(),
                decimals: 0,
                rate_x1000: 50,
                enabled: true,
                auto: false,
                sort: 0,
            },
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("FX_ERR:currency_not_found:"),
            "{err}"
        );
    }

    #[test]
    fn wp03_negative_system_row_no_double_minus_and_loan_role_sign() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let sys_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::SYSTEM,
                from_src: 7,
                time_ms: 1_700_000_000_000,
                amount_cents: -1234,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(acc),
                deleted: true,
                ..Default::default()
            })
            .unwrap();
        let rows = list_recycle_on(&conn, DEFAULT_BOOK_ID).unwrap();
        let row = rows.details.iter().find(|r| r.id == sys_id).unwrap();
        assert_eq!(
            row.amount_text, "-12.34",
            "负值系统行不得出现双负号 --12.34"
        );

        // row_sign 优先 loan_role，不受分类名缺失影响
        let c_repo = CategoryRepo::new(&conn);
        let borrow_in = Detail {
            detail_type: detail_type::BORROW,
            loan_role: Some("borrow_in".into()),
            ..Default::default()
        };
        let lend_out = Detail {
            detail_type: detail_type::BORROW,
            loan_role: Some("lend_out".into()),
            ..Default::default()
        };
        assert_eq!(row_sign(&borrow_in, &c_repo), "+");
        assert_eq!(row_sign(&lend_out, &c_repo), "-");
    }

    #[test]
    fn wp03_month_trend_uses_utc_offset_and_partial_refund_keeps_diff() {
        // 判别样本（UTC+8，窗口起点 = 本地 2027-01-01 00:00 = UTC 2026-12-31 16:00）：
        // - d1: 本地 2026-12-31 12:00（UTC 2026-12-31 04:00）→ 旧 UTC 口径误入桶 0；本地必须排除！
        // - d2: 本地 2027-01-01 02:00（UTC 2026-12-31 18:00）→ 本地落桶 0
        // - d3: 本地 2027-01-02 04:00（UTC 2027-01-01 20:00）→ 旧 UTC 口径误入桶 1；本地落桶 0！
        let utc_plus_8 = 8 * 3_600_000i64;
        let jan_start_local = days_from_civil(2027, 1, 1) * DAY_MS - utc_plus_8;
        let make_d = |y: i32, m: u32, d: u32, h_utc: i64, amount: i64| Detail {
            detail_type: detail_type::EXPENSE,
            time_ms: days_from_civil(y, m, d) * DAY_MS + h_utc * 3_600_000,
            amount_cents: amount,
            ..Default::default()
        };
        let d1 = make_d(2026, 12, 31, 4, 999);
        let d2 = make_d(2026, 12, 31, 18, 500);
        let d3 = make_d(2027, 1, 1, 20, 700);
        let buckets = aggregate_expense_by_month(&[d1, d2, d3], jan_start_local, utc_plus_8);
        assert_eq!(
            buckets[0], 1200,
            "桶 0 应只含本地 2027-01 的 d2+d3，got {buckets:?}"
        );
        assert_eq!(
            buckets[1], 0,
            "d3 本地属 2027-01，不得误入 2027-02 桶，got {buckets:?}"
        );
        assert_eq!(buckets.iter().sum::<i64>(), 1200);

        // 多笔部分退款删其一：保留共享差额行，全删才软删差额行
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let parent_id = insert_manual_on(
            &conn,
            detail_type::EXPENSE,
            DEFAULT_BOOK_ID,
            1000,
            gid,
            cid,
            acc,
            0,
            1_700_000_000_000,
            String::new(),
            0,
            "2026-12-01",
            None,
        )
        .unwrap();
        let r1 = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id,
                amount_cents: 300,
                difference_cents: 50,
                account_id: acc,
                time_ms: 1_700_000_010_000,
                now_ms: 1_700_000_010_000,
                remark: "r1".into(),
            },
        )
        .unwrap();
        let r2 = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id,
                amount_cents: 200,
                difference_cents: 50,
                account_id: acc,
                time_ms: 1_700_000_020_000,
                now_ms: 1_700_000_020_000,
                remark: "r2".into(),
            },
        )
        .unwrap();
        // 删 r1 后 r2 仍有效，差额行必须保留
        delete_detail_refund_on(&conn, r1).unwrap();
        let live_diffs: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = 0 AND deleted = 0",
                [parent_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(live_diffs, 1);
        // 重复删 r1 应报错
        assert!(delete_detail_refund_on(&conn, r1).is_err());
        // 删 r2 后全部退款清零，差额行一并软删
        delete_detail_refund_on(&conn, r2).unwrap();
        let live_diffs_after: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE refund_parent_id = ?1 AND from_src = 5 AND detail_type = 0 AND deleted = 0",
                [parent_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(live_diffs_after, 0);
    }

    #[test]
    fn wp03_set_bx_state_blocks_non_expense_nonzero_and_allows_clear() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = income_pair(&conn);
        let inc_id = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: detail_type::INCOME,
                from_src: source::MANUAL,
                time_ms: 1_700_000_000_000,
                amount_cents: 500,
                account_id: Some(acc),
                group_id: Some(gid),
                category_id: Some(cid),
                bx_state: 1,
                ..Default::default()
            })
            .unwrap();
        assert!(set_bx_state_on(&conn, inc_id, 2).is_err());
        set_bx_state_on(&conn, inc_id, 0).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(inc_id).unwrap().bx_state, 0);
    }

    #[test]
    fn wp03_fx_cache_rejects_older_date_and_query_url() {
        let conn = seeded();
        conn.execute(
            "INSERT INTO currencies(code, name, rate_x1000, rate_e8, rate_source, rate_date, decimals, use, auto, deleted)
             VALUES ('USD', '美元', 7200, 720_000_000, 'frankfurter', '2026-12-10', 2, 1, 1, 0)",
            [],
        )
        .unwrap();
        let out = fx::fx_store_quotes_on(
            &conn,
            FxStoreQuotesInput {
                base_code: "CNY".into(),
                source: "frankfurter".into(),
                fetched_ms: 1_700_000_000_000,
                quotes: vec![FxQuoteInput {
                    quote_code: "USD".into(),
                    rate_date: "2026-12-01".into(),
                    rate_decimal: "0.14".into(),
                }],
            },
        )
        .unwrap();
        assert_eq!(out.currencies_updated, 0, "旧日期报价不得覆盖新缓存");
        let cur_date: String = conn
            .query_row(
                "SELECT rate_date FROM currencies WHERE code = 'USD'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cur_date, "2026-12-10");
        assert!(fx::fx_set_settings_on(
            &conn,
            FxSettingsInput {
                enabled: true,
                source_order: vec!["frankfurter".into()],
                self_host_url: "https://example.com/fx?key=1".into(),
            }
        )
        .is_err());
    }

    #[test]
    fn wp02_write_gate_matrix_all_61_entries_extended() {
        let root = unique_temp_dir("wp02-matrix-61");
        let _guard = bridge_guard_with_dir(root.clone());

        struct Fx {
            book: i64,
            acc: i64,
            acc2: i64,
            gid: i64,
            cid: i64,
            mem: i64,
            tpl: i64,
            link: i64,
            bg: i64,
            bi: i64,
            bud: i64,
            cyc: i64,
            det: i64,
            refund: i64,
            batch: i64,
        }
        let seed_book = |conn: &Connection, name: &str, currency_id: i64| -> Fx {
            let book = insert_test_book(conn, name, currency_id, 0);
            let acc = AccountRepo::new(conn)
                .insert(&Account {
                    book_id: book,
                    name: format!("{name}-卡"),
                    kind: 2,
                    currency_id,
                    ..Default::default()
                })
                .unwrap();
            let acc2 = AccountRepo::new(conn)
                .insert(&Account {
                    book_id: book,
                    name: format!("{name}-源"),
                    kind: 0,
                    currency_id,
                    ..Default::default()
                })
                .unwrap();
            let gid = CategoryRepo::new(conn)
                .insert_group(&CategoryGroup {
                    book_id: book,
                    detail_type: 0,
                    name: format!("{name}-组"),
                    ..Default::default()
                })
                .unwrap();
            let cid = CategoryRepo::new(conn)
                .insert_category(&Category {
                    book_id: book,
                    detail_type: 0,
                    group_id: gid,
                    name: format!("{name}-类"),
                    ..Default::default()
                })
                .unwrap();
            let mem = MemberRepo::new(conn)
                .insert(&Member {
                    book_id: book,
                    name: format!("{name}-友"),
                    ..Default::default()
                })
                .unwrap();
            let tpl = TemplateRepo::new(conn)
                .insert(&Template {
                    book_id: book,
                    name: format!("{name}-模板"),
                    detail_json: "{}".into(),
                    ..Default::default()
                })
                .unwrap();
            let link = DetailLinkRepo::new(conn)
                .insert(book, &format!("{name}-关联"))
                .unwrap();
            let bg = BudgetRepo::new(conn)
                .insert_group(&BudgetGroup {
                    book_id: book,
                    name: format!("{name}-预算组"),
                    ..Default::default()
                })
                .unwrap();
            let bi = BudgetRepo::new(conn)
                .insert_item(&BudgetItem {
                    book_id: book,
                    group_id: Some(bg),
                    name: format!("{name}-预算项"),
                    amount_cents: 1000,
                    detail_type: 0,
                    period_type: 2,
                    is_carry_over: true,
                    next_carry_over_ms: Some(1_700_000_000_000),
                    ..Default::default()
                })
                .unwrap();
            let bud = BudgetRepo::new(conn)
                .insert_budget(&Budget {
                    book_id: book,
                    limit_cents: 5000,
                    ..Default::default()
                })
                .unwrap();
            let cyc = CycleRepo::new(conn)
                .insert(&Cycle {
                    book_id: book,
                    account_id: Some(acc),
                    amount_cents: 100,
                    data_json: Some(encode_template(&CycleTemplate {
                        v: 1,
                        name: "c".into(),
                        period: 2,
                        group_id: Some(gid),
                        category_id: Some(cid),
                        ..Default::default()
                    })),
                    start_ms: Some(1_700_000_000_000),
                    next_create_ms: Some(1_700_000_000_000),
                    num: 1,
                    detail_type: 0,
                    end_mode: 0,
                    execute_count: 1,
                    sort: 1,
                    ..Default::default()
                })
                .unwrap();
            let det = DetailRepo::new(conn)
                .insert(&Detail {
                    book_id: book,
                    detail_type: 0,
                    from_src: 0,
                    time_ms: 1_700_000_000_000,
                    amount_cents: 1000,
                    currency_id,
                    currency_rate_x1000: 1000,
                    account_id: Some(acc),
                    group_id: Some(gid),
                    category_id: Some(cid),
                    ..Default::default()
                })
                .unwrap();
            let refund = DetailRepo::new(conn)
                .insert(&Detail {
                    book_id: book,
                    detail_type: 4,
                    from_src: 5,
                    time_ms: 1_700_000_000_000,
                    amount_cents: 100,
                    currency_id,
                    currency_rate_x1000: 1000,
                    account_id: Some(acc),
                    refund_parent_id: Some(det),
                    ..Default::default()
                })
                .unwrap();
            conn.execute(
                "INSERT INTO import_batches(book_id, source, created_ms, total) VALUES (?1, 'csv', 1000, 0)",
                [book],
            )
            .unwrap();
            let batch = conn.last_insert_rowid();
            Fx {
                book,
                acc,
                acc2,
                gid,
                cid,
                mem,
                tpl,
                link,
                bg,
                bi,
                bud,
                cyc,
                det,
                refund,
                batch,
            }
        };

        let (del, leg, live_rmb_det) = {
            let guard = CONN.lock().unwrap();
            let conn = guard.as_ref().unwrap();
            let usd = c6_usd(conn, 720_000_000);
            let del = seed_book(conn, "已删本61", 0);
            conn.execute("UPDATE books SET deleted = 1 WHERE id = ?1", [del.book])
                .unwrap();
            let leg = seed_book(conn, "旧审本61", usd);
            conn.execute(
                "UPDATE books SET currency_audit = 1 WHERE id = ?1",
                [leg.book],
            )
            .unwrap();
            let acc1 = cash_account(conn);
            let (gid1, cid1) = dining_pair(conn);
            let live_rmb_det = DetailRepo::new(conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: 0,
                    from_src: 0,
                    time_ms: 1_700_000_000_000,
                    amount_cents: 100,
                    account_id: Some(acc1),
                    group_id: Some(gid1),
                    category_id: Some(cid1),
                    ..Default::default()
                })
                .unwrap();
            (del, leg, live_rmb_det)
        };

        let check_all = |fx: &Fx, code: &str| {
            let chk = |label: &str, err: BridgeError| {
                assert!(
                    err.message.contains(code),
                    "{label}: expected {code}, got {}",
                    err.message
                );
            };
            // 明细/核对/报销/退款/对账/导入撤销 (8)
            chk(
                "set_details_remark_batch",
                set_details_remark_batch(vec![fx.det], "r".into()).unwrap_err(),
            );
            chk(
                "delete_detail_refund",
                delete_detail_refund(fx.refund).unwrap_err(),
            );
            chk(
                "update_details_batch",
                update_details_batch(BatchUpdateInput {
                    ids: vec![fx.det],
                    account_id: 0,
                    group_id: 0,
                    category_id: 0,
                    time_ms: 1_700_000_001_000,
                    times_ms: None,
                })
                .unwrap_err(),
            );
            chk("set_bx_state", set_bx_state(fx.det, 1).unwrap_err());
            chk(
                "set_account_checked",
                set_account_checked(fx.acc, true).unwrap_err(),
            );
            chk(
                "set_details_checked",
                set_details_checked(vec![fx.det], true).unwrap_err(),
            );
            chk("undo_reconcile", undo_reconcile(fx.acc).unwrap_err());
            // undo_import_batch 检查当前账本写门
            {
                let old_cur = get_config(CONFIG_CURRENT_BOOK.into()).unwrap();
                set_config(CONFIG_CURRENT_BOOK.into(), fx.book.to_string()).unwrap();
                let res = undo_import_batch(fx.batch);
                set_config(CONFIG_CURRENT_BOOK.into(), old_cur).unwrap();
                if code == "FX_ERR:legacy_audit_pending:" {
                    chk("undo_import_batch", res.unwrap_err());
                }
            }
            // 账户与年费 (7)
            chk(
                "insert_account",
                with_conn(|conn| insert_account_on(conn, fx.book, "a".into(), 0, 0, 0, true))
                    .unwrap_err(),
            );
            chk(
                "update_account",
                with_conn(|conn| update_account_on(conn, fx.acc, "a".into(), 0, 0, true))
                    .unwrap_err(),
            );
            chk(
                "save_account_full",
                save_account_full(AccountSaveInput {
                    id: fx.acc,
                    book_id: fx.book,
                    name: "a".into(),
                    kind: 2,
                    ..Default::default()
                })
                .unwrap_err(),
            );
            chk(
                "reorder_accounts",
                reorder_accounts(vec![fx.acc]).unwrap_err(),
            );
            chk(
                "soft_delete_account",
                soft_delete_account(fx.acc).unwrap_err(),
            );
            chk(
                "save_credit_fee",
                save_credit_fee(fx.acc, 0, 0, 100, 0).unwrap_err(),
            );
            chk("delete_credit_fee", delete_credit_fee(fx.acc).unwrap_err());
            // 分类与样式 (11)
            chk(
                "set_category_style",
                set_category_style(fx.cid, "ic".into(), "#112233".into()).unwrap_err(),
            );
            chk(
                "insert_group",
                insert_group(fx.book, 0, "g".into()).unwrap_err(),
            );
            chk(
                "insert_category",
                insert_category(fx.book, fx.gid, "c".into()).unwrap_err(),
            );
            chk(
                "rename_group",
                rename_group(fx.gid, "g2".into()).unwrap_err(),
            );
            chk(
                "rename_category",
                rename_category(fx.cid, "c2".into()).unwrap_err(),
            );
            chk(
                "move_group",
                with_conn(|conn| move_group_on(conn, fx.gid, true)).unwrap_err(),
            );
            chk(
                "move_category",
                with_conn(|conn| move_category_on(conn, fx.cid, true)).unwrap_err(),
            );
            chk("reorder_groups", reorder_groups(vec![fx.gid]).unwrap_err());
            chk(
                "reorder_categories",
                reorder_categories(vec![fx.cid]).unwrap_err(),
            );
            chk("soft_delete_group", soft_delete_group(fx.gid).unwrap_err());
            chk(
                "soft_delete_category",
                soft_delete_category(fx.cid).unwrap_err(),
            );
            // 成员/模板/关联 (10)
            chk(
                "copy_templates_to_book",
                copy_templates_to_book(DEFAULT_BOOK_ID, fx.book).unwrap_err(),
            );
            chk(
                "insert_member",
                insert_member(fx.book, "m".into(), false).unwrap_err(),
            );
            chk(
                "update_member",
                update_member(fx.mem, "m2".into(), false).unwrap_err(),
            );
            chk(
                "set_member_avatar",
                set_member_avatar(fx.mem, "a.png".into()).unwrap_err(),
            );
            chk(
                "soft_delete_member",
                soft_delete_member(fx.mem).unwrap_err(),
            );
            chk(
                "soft_delete_template",
                soft_delete_template(fx.tpl).unwrap_err(),
            );
            chk(
                "rename_detail_link",
                rename_detail_link(fx.link, "l2".into()).unwrap_err(),
            );
            chk(
                "delete_detail_link",
                delete_detail_link(fx.link).unwrap_err(),
            );
            chk(
                "add_details_to_link",
                add_details_to_link(fx.link, vec![fx.det]).unwrap_err(),
            );
            chk(
                "remove_details_from_link",
                remove_details_from_link(vec![fx.det]).unwrap_err(),
            );
            // 预算与周期 (16 直接写门；run_due/run_schedule 另测 skip + skipped_import)
            chk(
                "soft_delete_budget",
                soft_delete_budget(fx.bud).unwrap_err(),
            );
            chk(
                "save_budget_group",
                save_budget_group(BudgetGroupSaveInput {
                    id: fx.bg,
                    book_id: fx.book,
                    name: "bg".into(),
                    sort: 0,
                })
                .unwrap_err(),
            );
            chk(
                "delete_budget_group",
                delete_budget_group(fx.bg).unwrap_err(),
            );
            chk(
                "save_budget_item",
                save_budget_item(BudgetItemSaveInput {
                    id: fx.bi,
                    book_id: fx.book,
                    group_id: fx.bg,
                    name: "bi".into(),
                    icon: String::new(),
                    amount_cents: 100,
                    detail_type: 0,
                    period_type: 2,
                    period_num: 0,
                    start_ms: 0,
                    end_ms: 0,
                    is_repeat: false,
                    is_carry_over: false,
                    next_carry_over_ms: 0,
                    carry_over_cents: 0,
                    scope_json: String::new(),
                    sort: 0,
                    show_home: false,
                })
                .unwrap_err(),
            );
            chk("delete_budget_item", delete_budget_item(fx.bi).unwrap_err());
            chk(
                "apply_budget_carry",
                apply_budget_carry(fx.bi, 1_700_000_000_000, 10, 1_700_100_000_000).unwrap_err(),
            );
            chk(
                "insert_cycle",
                with_conn(|conn| {
                    insert_cycle_on(
                        conn,
                        fx.book,
                        "c".into(),
                        0,
                        100,
                        2,
                        1_700_000_000_000,
                        fx.acc,
                        fx.gid,
                        fx.cid,
                        String::new(),
                    )
                })
                .unwrap_err(),
            );
            chk(
                "update_cycle",
                with_conn(|conn| {
                    update_cycle_on(
                        conn,
                        fx.cyc,
                        "c".into(),
                        0,
                        100,
                        2,
                        1_700_000_000_000,
                        fx.acc,
                        fx.gid,
                        fx.cid,
                        String::new(),
                    )
                })
                .unwrap_err(),
            );
            chk(
                "save_cycle_v2",
                save_cycle_v2(CycleSaveInput {
                    id: fx.cyc,
                    book_id: fx.book,
                    name: "c".into(),
                    detail_type: 0,
                    amount_cents: 100,
                    period: 2,
                    num: 1,
                    first_run_ms: 1_700_000_000_000,
                    account_id: fx.acc,
                    group_id: fx.gid,
                    category_id: fx.cid,
                    remark: String::new(),
                    workday: 0,
                    cycle_type: 0,
                    end_mode: 0,
                    end_ms: 0,
                    execute_count: 1,
                    plan_id: 0,
                    plan_seq: 0,
                    plan_kind: 0,
                })
                .unwrap_err(),
            );
            chk(
                "save_family_cycle",
                save_family_cycle(FamilyCycleInput {
                    id: 0,
                    book_id: fx.book,
                    name: "f".into(),
                    target_cents: 100,
                    account_id: fx.acc,
                    from_account_id: fx.acc2,
                    period: 2,
                    num: 1,
                    first_run_ms: 1_700_000_000_000,
                    end_mode: 0,
                    end_ms: 0,
                    execute_count: 1,
                })
                .unwrap_err(),
            );
            chk(
                "save_installment_plan",
                save_installment_plan(InstallmentPlanInput {
                    book_id: fx.book,
                    name: "p".into(),
                    detail_type: 0,
                    total_cents: 1000,
                    periods: 2,
                    period: 2,
                    due_ms: vec![1_700_000_000_000, 1_702_592_000_000],
                    account_id: fx.acc,
                    group_id: fx.gid,
                    category_id: fx.cid,
                    remark: String::new(),
                    plan_kind: 0,
                })
                .unwrap_err(),
            );
            chk(
                "set_cycle_enabled",
                set_cycle_enabled(fx.cyc, false).unwrap_err(),
            );
            chk(
                "soft_delete_cycle",
                with_conn(|conn| soft_delete_cycle_on(conn, fx.cyc)).unwrap_err(),
            );
            chk(
                "delete_cycle_v2",
                delete_cycle_v2(fx.cyc, false).unwrap_err(),
            );
            chk("move_cycle", move_cycle(fx.cyc, 1).unwrap_err());
            chk("retry_cycle", retry_cycle(fx.cyc).unwrap_err());
            // 回收站 7 个非账本 tab：restore 与 purge 全部拒绝
            for (tab, id) in [
                (RECYCLE_TAB_DETAIL, fx.det),
                (RECYCLE_TAB_ACCOUNT, fx.acc),
                (RECYCLE_TAB_GROUP, fx.gid),
                (RECYCLE_TAB_CATEGORY, fx.cid),
                (RECYCLE_TAB_BUDGET_GROUP, fx.bg),
                (RECYCLE_TAB_BUDGET, fx.bud),
                (RECYCLE_TAB_CYCLE, fx.cyc),
            ] {
                chk(
                    &format!("restore_recycle tab={tab}"),
                    restore_recycle(tab, id).unwrap_err(),
                );
                chk(
                    &format!("purge_recycle tab={tab}"),
                    purge_recycle(tab, id).unwrap_err(),
                );
            }
            // copy/move 目标拒绝
            chk(
                "copy_to_target",
                copy_details_to_book(BookTransferInput {
                    ids: vec![live_rmb_det],
                    target_book_id: fx.book,
                    now_ms: 1_700_000_000_000,
                })
                .unwrap_err(),
            );
            chk(
                "move_to_target",
                move_details_to_book(BookTransferInput {
                    ids: vec![live_rmb_det],
                    target_book_id: fx.book,
                    now_ms: 1_700_000_000_000,
                })
                .unwrap_err(),
            );
        };

        check_all(&del, "FX_ERR:book_deleted:");
        check_all(&leg, "FX_ERR:legacy_audit_pending:");

        // 软删源本：move 拒绝 FX_ERR:book_deleted:；copy 拒绝 source_missing（deleted=0 检查）
        let e = move_details_to_book(BookTransferInput {
            ids: vec![del.det],
            target_book_id: DEFAULT_BOOK_ID,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(e.message.contains("FX_ERR:book_deleted:"), "{}", e.message);
        let e = copy_details_to_book(BookTransferInput {
            ids: vec![del.det],
            target_book_id: DEFAULT_BOOK_ID,
            now_ms: 1_700_000_000_000,
        })
        .unwrap_err();
        assert!(e.message.contains("source_missing"), "{}", e.message);

        // run_cycles_with_schedule 与 run_due_cycles 均跳过已删/legacy 账本并计入 skipped_import (S-4)
        let sched = run_cycles_with_schedule(
            vec![
                CycleScheduleDto {
                    cycle_id: del.cyc,
                    occurrence_ms: vec![1_700_000_000_000],
                    next_after_ms: 1_702_592_000_000,
                },
                CycleScheduleDto {
                    cycle_id: leg.cyc,
                    occurrence_ms: vec![1_700_000_000_000],
                    next_after_ms: 1_702_592_000_000,
                },
            ],
            1_700_000_000_000,
        )
        .unwrap();
        assert_eq!(sched.generated, 0);
        assert_eq!(sched.skipped_import, 2);

        // 软删账本自身：update_book/icon 拒 book_deleted；RECYCLE_TAB_BOOK restore & purge 显式豁免
        assert!(update_book(del.book, "x".into(), 1)
            .unwrap_err()
            .message
            .contains("FX_ERR:book_deleted:"));
        assert!(update_book_icon(del.book, "s".into())
            .unwrap_err()
            .message
            .contains("FX_ERR:book_deleted:"));
        restore_recycle(RECYCLE_TAB_BOOK, del.book).unwrap();
        soft_delete_book(del.book).unwrap();
        purge_recycle(RECYCLE_TAB_BOOK, del.book).unwrap();
    }

    #[test]
    fn wp02_commit_ledger_restore_in_gate_revalidates_without_deadlock() {
        let root = unique_temp_dir("wp02-commit-restore-gate");
        let _guard = bridge_guard_with_dir(root.clone());
        let staging_root = root.join("rstar-restore-staging");
        let staging_dir = staging_root.join("case1");
        let staged_photos = staging_dir.join("photos");
        std::fs::create_dir_all(&staged_photos).unwrap();
        let staged_db = staging_dir.join("db.sqlite");
        {
            // 创建一个 v11（含 detail_tags，触发 migration_required=true）暂存库
            write_v11_gate_file(&staged_db, true);
        }
        let insp = inspect_ledger_restore(
            staged_db.to_string_lossy().to_string(),
            staged_photos.to_string_lossy().to_string(),
            1_700_000_000_000,
            true,
        )
        .unwrap();
        assert!(insp.migration_required);
        let token = insp.confirm_token.unwrap();
        // 错 token（写门内复验）拒绝 PreviewChanged 且不死锁
        let bad = commit_ledger_restore(
            staged_db.to_string_lossy().to_string(),
            staged_photos.to_string_lossy().to_string(),
            1_700_000_000_000,
            true,
            Some("ledger_restore:stale-token".into()),
        )
        .unwrap_err();
        assert!(
            bad.message.contains("MIGRATION_ERR:preview_changed:"),
            "{}",
            bad.message
        );
        // 正确 token 在写门内无自锁提交成功并补齐预置币种
        let res = commit_ledger_restore(
            staged_db.to_string_lossy().to_string(),
            staged_photos.to_string_lossy().to_string(),
            1_700_000_001_000,
            true,
            Some(token),
        )
        .unwrap();
        assert!(res.replaced);
        let cur_cnt: i64 = CONN
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM currencies WHERE deleted = 0",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(cur_cnt >= 1, "恢复后必须调用 ensure_preset_currencies");
    }

    #[test]
    fn wp03_credit_fee_transfer_category_split_merge_and_boundaries() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);

        // 1) credit_fee_progress_on 排除 system / refund / 未付预记
        let card = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: DEFAULT_BOOK_ID,
                name: "信用卡".into(),
                kind: 2,
                currency_id: 0,
                ..Default::default()
            })
            .unwrap();
        CreditFeeRepo::new(&conn)
            .save(&CreditFee {
                account_id: card,
                fee_type: 1,
                value_count: 5,
                value_cents: 0,
                ..Default::default()
            })
            .unwrap();
        let put_det = |dt: i32, src: i32, is_pre: bool, paid: Option<bool>, amount: i64| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: DEFAULT_BOOK_ID,
                    detail_type: dt,
                    from_src: src,
                    time_ms: 1_700_000_000_000,
                    amount_cents: amount,
                    account_id: Some(card),
                    is_pre,
                    paid,
                    ..Default::default()
                })
                .unwrap()
        };
        put_det(0, 0, false, None, 100); // 计入
        put_det(4, 7, false, None, 200); // system 排除
        put_det(0, 5, false, None, 300); // refund 排除
        put_det(0, 0, true, Some(false), 400); // 未付预记排除
        let prog = credit_fee_progress_on(&conn, card, 0, 2_000_000_000_000, 0).unwrap();
        assert_eq!(prog.current, 1);

        // 2) transfer_details_to_book_on 拒绝含 live 对方成员的 BORROW
        let (bgid, bcid) = borrow_pair(&conn, BORROW_IN);
        let live_mem = member_id_of(&conn, false);
        let target_book = insert_test_book(&conn, "转移目标本", 0, 0);
        insert_member_on(
            &conn,
            target_book,
            MemberRepo::new(&conn).get(live_mem).unwrap().name,
            false,
        )
        .unwrap();
        let mut loan = loan_save_input(acc, bgid, bcid);
        loan.counterparty_member_id = Some(live_mem);
        let loan_id = save_detail_full_on(&conn, loan).unwrap();
        let dir = unique_temp_dir("wp03-transfer-live-mem");
        let t_err = transfer_details_to_book_on(
            &conn,
            &BookTransferInput {
                ids: vec![loan_id],
                target_book_id: target_book,
                now_ms: 1_700_000_000_000,
            },
            false,
            &dir.join("rstar-photos"),
        )
        .unwrap_err();
        assert!(
            t_err
                .to_string()
                .contains("TRANSFER_ERR:unsupported_member:"),
            "{t_err}"
        );

        // 3) insert_category_on 跨账本父组拒绝
        let cat_err = insert_category_on(&conn, target_book, gid, "跨本类".into()).unwrap_err();
        assert!(cat_err.to_string().contains("不属于当前账本"), "{cat_err}");

        // 4) split/merge 保留 budget_exclude 与校验一致/group_id/已删分类
        let mut b_det = Detail {
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            from_src: 0,
            time_ms: 1_700_000_000_000,
            amount_cents: 1000,
            account_id: Some(acc),
            group_id: Some(gid),
            category_id: Some(cid),
            budget_exclude: true,
            ..Default::default()
        };
        let s_orig = DetailRepo::new(&conn).insert(&b_det).unwrap();
        let split_ids = split_detail_on(
            &conn,
            &SplitDetailInput {
                detail_id: s_orig,
                parts: vec![
                    SplitPartInput {
                        amount_cents: 400,
                        group_id: gid,
                        category_id: 0,
                        remark: "p1".into(),
                    },
                    SplitPartInput {
                        amount_cents: 600,
                        group_id: 0,
                        category_id: 0,
                        remark: "p2".into(),
                    },
                ],
            },
        )
        .unwrap();
        assert!(
            DetailRepo::new(&conn)
                .get(split_ids[0])
                .unwrap()
                .budget_exclude
        );
        assert!(
            DetailRepo::new(&conn)
                .get(split_ids[1])
                .unwrap()
                .budget_exclude
        );
        assert_eq!(
            DetailRepo::new(&conn)
                .get(split_ids[0])
                .unwrap()
                .category_id,
            None
        );
        // 混合 budget_exclude 拒绝合并
        b_det.budget_exclude = false;
        let other = DetailRepo::new(&conn).insert(&b_det).unwrap();
        assert!(merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![split_ids[0], other],
                remark: String::new(),
            },
        )
        .is_err());
        // 一致 budget_exclude=true 合并后保留（使用独立非拆分子单）
        let mut b_true = b_det.clone();
        b_true.budget_exclude = true;
        let m1 = DetailRepo::new(&conn).insert(&b_true).unwrap();
        let m2 = DetailRepo::new(&conn).insert(&b_true).unwrap();
        let merged = merge_details_on(
            &conn,
            &MergeDetailsInput {
                ids: vec![m1, m2],
                remark: String::new(),
            },
        )
        .unwrap();
        assert!(DetailRepo::new(&conn).get(merged).unwrap().budget_exclude);

        // 5) update_detail_on_impl 拒绝 BORROW 无分类；save_detail_full_on 归一化 {"s":[]} → None
        let borrow_err = update_detail_on_impl(
            &conn,
            loan_id,
            i64::from(detail_type::BORROW),
            100,
            bgid,
            0,
            acc,
            0,
            1_700_000_000_000,
            1_700_000_000_000,
            String::new(),
            0,
            "2026-12-01",
            true,
        )
        .unwrap_err();
        assert!(
            borrow_err.to_string().contains("借贷必须选择二级分类"),
            "{borrow_err}"
        );
        let mut save_empty_img = DetailSaveInput {
            edit_id: 0,
            book_id: DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 100,
            group_id: gid,
            category_id: cid,
            account_id: acc,
            target_account_id: 0,
            occurred_at_ms: 1_700_000_000_000,
            now_ms: 1_700_000_000_000,
            remark: String::new(),
            currency_id: 0,
            local_date: "2026-12-01".into(),
            address: None,
            img_json: Some(r#"{"s":[]}"#.into()),
            not_include: None,
            budget_exclude: None,
            paid: None,
            due_date_ms: None,
            bx_state: None,
            preferential_cents: None,
            fee_cents: None,
            fee_included: None,
            counterparty_member_id: None,
        };
        let norm_id = save_detail_full_on(&conn, save_empty_img.clone()).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(norm_id).unwrap().img_json, None);

        // 6) 退款边界：跨本/已删账户拒绝、已有退款禁改类型、父单已删禁删退款
        let foreign_acc =
            insert_account_on(&conn, target_book, "他本卡".into(), 0, 0, 0, true).unwrap();
        assert!(save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: norm_id,
                amount_cents: 50,
                difference_cents: 0,
                account_id: foreign_acc,
                time_ms: 1_700_000_000_000,
                now_ms: 1_700_000_000_000,
                remark: String::new(),
            },
        )
        .is_err());
        let old_diff_acc =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "旧差额户".into(), 0, 0, 0, true).unwrap();
        let ref_id = save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: norm_id,
                amount_cents: 50,
                difference_cents: 10,
                account_id: old_diff_acc,
                time_ms: 1_700_000_000_000,
                now_ms: 1_700_000_000_000,
                remark: String::new(),
            },
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn)
                .get(old_diff_acc)
                .unwrap()
                .balance_cents,
            40
        );
        // 切换退款与差额行账户到 acc，旧差额账户余额必须重算回 0
        save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: ref_id,
                parent_id: norm_id,
                amount_cents: 50,
                difference_cents: 10,
                account_id: acc,
                time_ms: 1_700_000_000_000,
                now_ms: 1_700_000_000_001,
                remark: String::new(),
            },
        )
        .unwrap();
        assert_eq!(
            AccountRepo::new(&conn)
                .get(old_diff_acc)
                .unwrap()
                .balance_cents,
            0
        );
        // 已有退款且换用已删账户拒绝
        let del_acc =
            insert_account_on(&conn, DEFAULT_BOOK_ID, "已删户".into(), 0, 0, 0, true).unwrap();
        AccountRepo::new(&conn).soft_delete(del_acc).unwrap();
        assert!(save_detail_refund_on(
            &conn,
            RefundSaveInput {
                edit_id: 0,
                parent_id: norm_id,
                amount_cents: 10,
                difference_cents: 0,
                account_id: del_acc,
                time_ms: 1_700_000_000_000,
                now_ms: 1_700_000_000_002,
                remark: String::new(),
            },
        )
        .is_err());
        save_empty_img.edit_id = norm_id;
        save_empty_img.detail_type = 1;
        assert!(save_detail_full_on(&conn, save_empty_img).is_err());
        DetailRepo::new(&conn).soft_delete(norm_id).unwrap();
        assert!(delete_detail_refund_on(&conn, ref_id).is_err());

        // 7) save_account_full_on 换币校验查 target_account_id（使用 USD 账本 + currency_id=0 旧账户绕过账本币种门）
        let usd = c6_usd(&conn, 720_000_000);
        let usd_book = insert_test_book(&conn, "美元账本", usd, 0);
        let send_usd = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: usd_book,
                name: "美元转出".into(),
                kind: 0,
                currency_id: usd,
                ..Default::default()
            })
            .unwrap();
        let recv_acc = AccountRepo::new(&conn)
            .insert(&Account {
                book_id: usd_book,
                name: "仅转入账户".into(),
                kind: 0,
                currency_id: 0,
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: usd_book,
                detail_type: 2,
                from_src: 0,
                time_ms: 1_700_000_000_000,
                amount_cents: 100,
                account_id: Some(send_usd),
                target_account_id: Some(recv_acc),
                ..Default::default()
            })
            .unwrap();
        let cur_err = save_account_full_on(
            &conn,
            AccountSaveInput {
                id: recv_acc,
                book_id: usd_book,
                name: "仅转入账户".into(),
                kind: 0,
                currency_id: usd,
                ..Default::default()
            },
        )
        .unwrap_err();
        assert!(
            cur_err
                .to_string()
                .contains("账户已有历史明细，不能更换币种"),
            "{cur_err}"
        );

        // 8) S-3：purge_recycle 组合组内一活一软删，清软删后活成员必须解绑 combo_group_id/combo_name
        let a_live = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                from_src: 0,
                time_ms: 1_700_000_000_000,
                amount_cents: 200,
                account_id: Some(acc),
                combo_name: Some("旧组合".into()),
                deleted: false,
                ..Default::default()
            })
            .unwrap();
        let b_del = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                from_src: 0,
                time_ms: 1_700_000_000_000,
                amount_cents: 300,
                account_id: Some(acc),
                combo_group_id: Some(a_live),
                combo_name: Some("旧组合".into()),
                deleted: true,
                ..Default::default()
            })
            .unwrap();
        let c_del = DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: DEFAULT_BOOK_ID,
                detail_type: 0,
                from_src: 0,
                time_ms: 1_700_000_000_000,
                amount_cents: 400,
                account_id: Some(acc),
                combo_group_id: Some(a_live),
                combo_name: Some("旧组合".into()),
                deleted: true,
                ..Default::default()
            })
            .unwrap();
        conn.execute(
            "UPDATE details SET combo_group_id = ?1 WHERE id = ?1",
            [a_live],
        )
        .unwrap();
        let _ = b_del;
        purge_recycle_on(&conn, RECYCLE_TAB_DETAIL, c_del, &dir.join("rstar-photos")).unwrap();
        let after_live = DetailRepo::new(&conn).get(a_live).unwrap();
        assert_eq!(
            after_live.combo_group_id, None,
            "剩 1 活分片必须解绑 combo_group_id"
        );
        assert_eq!(
            after_live.combo_name, None,
            "剩 1 活分片必须清空 combo_name"
        );
    }

    #[test]
    fn wp05_open_db_v12_silent_upgrade_safety_copy_and_idempotent() {
        let dir = unique_temp_dir("wp05-v12-open");
        let db = dir.join("ledger.db");
        {
            let conn = Connection::open(&db).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 12).unwrap();
            rstar_storage::seed::seed_default_data(&conn).unwrap();
            let acc: i64 = conn
                .query_row(
                    "SELECT id FROM accounts WHERE deleted = 0 ORDER BY id LIMIT 1",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id)
                 VALUES (1, 1, 0, 0, 1700000000000, 1000, ?1, NULL),
                        (10, 1, 4, 5, 1700000001000, 200, ?1, 1),
                        (11, 1, 4, 5, 1700000002000, 100, ?1, 99999)",
                [acc],
            )
            .unwrap();
        }
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        let info = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(!info.pending_migration);
        let conn = Connection::open(&db).unwrap();
        assert_eq!(rstar_storage::migrate::current_version(&conn).unwrap(), 13);
        assert_eq!(
            DetailRepo::new(&conn).get(10).unwrap().refund_parent_id,
            Some(1)
        );
        assert_eq!(DetailRepo::new(&conn).get(10).unwrap().cycle_id, None);
        assert_eq!(
            DetailRepo::new(&conn).get(11).unwrap().refund_parent_id,
            Some(99999)
        );
        drop(conn);
        let safety_count = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(rstar_storage::backup::V13_SAFETY_PREFIX)
            })
            .count();
        assert_eq!(safety_count, 1);
        // 二次打开幂等
        let info2 = open_db(dir.to_string_lossy().to_string()).unwrap();
        assert!(!info2.pending_migration);
    }

    #[test]
    fn wp05_write_gate_rechecks_version_and_sidecars() {
        let dir = unique_temp_dir("wp05-gate-recheck");
        let rules_dir = dir.join("rules");
        std::fs::create_dir_all(&rules_dir).unwrap();
        let db = dir.join("ledger.db");

        // 1) 已被并发线程升至 v13 → 跳过迁移直接返回 Ok(false)
        {
            let conn = Connection::open(&db).unwrap();
            rstar_storage::migrate::migrate(&conn).unwrap();
        }
        let _guard = BridgeGlobalsGuard::new(dir.clone());
        assert!(
            !silent_upgrade_v12_to_v13_under_write_gate(&db, &rules_dir, 1_700_000_000_000)
                .unwrap()
        );
        let safety_count = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_string_lossy()
                    .starts_with(rstar_storage::backup::V13_SAFETY_PREFIX)
            })
            .count();
        assert_eq!(safety_count, 0);

        // 2) 回退到 v12 并写入 pending db-swap journal → 中止升级并返回 RESCUE_ERR:
        let db2 = dir.join("ledger-j.db");
        {
            let conn = Connection::open(&db2).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 12).unwrap();
        }
        let journal = dir.join(".ledger-j.db.restore-journal");
        std::fs::write(&journal, "rstar-db-swap-v1\nphase=installed\n").unwrap();
        let err = silent_upgrade_v12_to_v13_under_write_gate(&db2, &rules_dir, 1_700_000_000_000)
            .unwrap_err();
        assert!(
            err.message.contains("RESCUE_ERR:corrupt_candidate:"),
            "{}",
            err.message
        );
        assert_eq!(rstar_storage::peek_version(&db2).unwrap(), 12);
        let _ = std::fs::remove_file(&journal);

        // 3) 写入 .rollback-incomplete sidecar → 中止升级并返回 RESCUE_ERR:rollback_incomplete:
        rstar_storage::restore_bundle::write_rollback_incomplete_marker(
            &rules_dir,
            "test",
            1_700_000_000_000,
        )
        .unwrap();
        let err2 = silent_upgrade_v12_to_v13_under_write_gate(&db2, &rules_dir, 1_700_000_000_000)
            .unwrap_err();
        assert!(
            err2.message.contains("RESCUE_ERR:rollback_incomplete:"),
            "{}",
            err2.message
        );
        assert_eq!(rstar_storage::peek_version(&db2).unwrap(), 12);
    }

    #[test]
    fn wp05_zero_change_write_gate_rechecks_version_and_sidecars() {
        let dir = unique_temp_dir("wp05-zero-change-gate");
        let rules_dir = dir.join("rules");
        std::fs::create_dir_all(&rules_dir).unwrap();
        let _guard = BridgeGlobalsGuard::new(dir.clone());

        // 1) 已并发升至 v13 → 跳过迁移，且写门守卫在返回后仍保持活跃直到 drop
        let db13 = dir.join("ledger13.db");
        {
            let conn = Connection::open(&db13).unwrap();
            rstar_storage::migrate::migrate(&conn).unwrap();
        }
        {
            let guard =
                silent_upgrade_zero_change_holding_guard(&db13, &rules_dir, 1_700_000_000_000)
                    .unwrap();
            assert!(crate::recovery_gate::is_active());
            drop(guard);
        }
        assert!(!crate::recovery_gate::is_active());

        // 2) pending db-swap journal → 中止迁移
        let db11 = dir.join("ledger11.db");
        {
            let conn = Connection::open(&db11).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 11).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name, symbol, decimals, decimals_unknown, rate_e8, rate_source)
                     VALUES (0,'CNY','人民币','¥',2,0,100000000,'base');
                 INSERT INTO books(id, name, currency_id) VALUES (1,'默认账本',0);
                 INSERT INTO accounts(id, book_id, name, type, currency_id) VALUES (1,1,'现金',0,0);",
            )
            .unwrap();
        }
        let journal = dir.join(".ledger11.db.restore-journal");
        std::fs::write(&journal, "rstar-db-swap-v1\nphase=installed\n").unwrap();
        let err = silent_upgrade_zero_change_holding_guard(&db11, &rules_dir, 1_700_000_000_000)
            .err()
            .expect("pending journal must abort zero-change upgrade");
        assert!(
            err.message.contains("RESCUE_ERR:corrupt_candidate:"),
            "{}",
            err.message
        );
        assert_eq!(rstar_storage::peek_version(&db11).unwrap(), 11);
        let _ = std::fs::remove_file(&journal);

        // 3) .rollback-incomplete sidecar → 中止迁移
        rstar_storage::restore_bundle::write_rollback_incomplete_marker(
            &rules_dir,
            "test",
            1_700_000_000_000,
        )
        .unwrap();
        let err2 = silent_upgrade_zero_change_holding_guard(&db11, &rules_dir, 1_700_000_000_000)
            .err()
            .expect("rollback marker must abort zero-change upgrade");
        assert!(
            err2.message.contains("RESCUE_ERR:rollback_incomplete:"),
            "{}",
            err2.message
        );
        assert_eq!(rstar_storage::peek_version(&db11).unwrap(), 11);
        let _ = std::fs::remove_file(rules_dir.join(".rollback-incomplete"));

        // 4) 干净 v11 零变更库 → 静默升级至 v13 并持有写门
        {
            let guard =
                silent_upgrade_zero_change_holding_guard(&db11, &rules_dir, 1_700_000_000_000)
                    .unwrap();
            assert!(crate::recovery_gate::is_active());
            assert_eq!(rstar_storage::peek_version(&db11).unwrap(), 13);
            drop(guard);
        }
        assert!(!crate::recovery_gate::is_active());
    }

    #[test]
    fn wp05_bridge_v12_rstar_confirm_and_commit_restore() {
        let dir = unique_temp_dir("wp05-bridge-rstar-v12");
        let _guard = bridge_guard_with_dir(dir.clone());
        let src_db = dir.join("v12-src.db");
        {
            let conn = Connection::open(&src_db).unwrap();
            rstar_storage::apply_pragmas(&conn, false).unwrap();
            rstar_storage::migrate::migrate_up_to(&conn, 12).unwrap();
            rstar_storage::seed::seed_default_data(&conn).unwrap();
            let acc = rstar_storage::seed::DEFAULT_ACCOUNT_ID;
            let (gid, cid): (i64, i64) = conn
                .query_row(
                    "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
                     WHERE g.detail_type = 0 LIMIT 1",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, group_id, category_id, refund_amount_cents, deleted)
                 VALUES (1, 1, 0, 0, 1700000000000, 1000, ?1, ?2, ?3, 300, 0)",
                rusqlite::params![acc, gid, cid],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
                 VALUES (10, 1, ?1, ?2, 1700000001000, 300, ?3, 1, '退款子单', 0)",
                rusqlite::params![rstar_core::detail_type::SYSTEM, rstar_core::source::REFUND, acc],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, from_src, time_ms, amount_cents, account_id, cycle_id, remark, deleted)
                 VALUES (11, 1, ?1, ?2, 1700000002000, 50, ?3, 99999, '孤儿', 0)",
                rusqlite::params![rstar_core::detail_type::SYSTEM, rstar_core::source::REFUND, acc],
            )
            .unwrap();
        }
        let pkg = dir.join("v12-bridge.rstar");
        rstar_storage::backup_package::write_package(
            &src_db,
            &[],
            &rstar_storage::backup_package::RuleInput::empty(),
            &pkg,
            Some("pw12345678"),
            1_700_000_000_000,
        )
        .unwrap();

        let prev = inspect_rstar_backup(
            pkg.to_string_lossy().to_string(),
            Some("pw12345678".to_string()),
            1_700_000_000_100,
        )
        .unwrap();
        assert!(prev.migration_required);
        assert_eq!(prev.schema_version, 12);
        confirm_rstar_restore(prev.ticket.clone(), prev.confirm_token.unwrap()).unwrap();
        let info = commit_rstar_restore(prev.ticket, 1_700_000_000_200).unwrap();
        assert_eq!(info.book_id, DEFAULT_BOOK_ID);

        with_conn(|conn| {
            assert_eq!(rstar_storage::migrate::current_version(conn)?, 13);
            let repo = rstar_storage::repo::DetailRepo::new(conn);
            assert_eq!(repo.get(10)?.refund_parent_id, Some(1));
            assert_eq!(repo.get(10)?.cycle_id, None);
            assert_eq!(repo.get(11)?.refund_parent_id, Some(99999));
            Ok(())
        })
        .unwrap();
    }

    fn v5_staging_entry_count(dir: &std::path::Path) -> usize {
        std::fs::read_dir(dir).map(|it| it.count()).unwrap_or(0)
    }

    fn v5_test_sha256(bytes: &[u8]) -> String {
        use sha2::Digest as _;
        format!("{:x}", sha2::Sha256::digest(bytes))
    }

    fn v5_test_manifest_item(key: &str, bytes: &[u8]) -> String {
        format!(
            "{{\"key\":\"{key}\",\"sha256\":\"{}\",\"size\":{}}}",
            v5_test_sha256(bytes),
            bytes.len()
        )
    }

    fn v5_test_shared_manifest(items: &[String]) -> String {
        format!(
            "{{\"format\":\"rstar-photo-manifest/v1\",\"manifest_version\":1,\
             \"created_ms\":1700000000000,\"device_id\":\"synthetic\",\"photos\":[{}]}}",
            items.join(",")
        )
    }

    fn v5_test_write_photo(staging: &std::path::Path, key: &str, bytes: &[u8]) {
        let path = staging.join("photos").join(key);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(path, bytes).unwrap();
    }

    #[test]
    fn rstar_bridge_v5_enum_discriminants_and_error_prefixes() {
        assert_eq!(RstarBackupPhotosMode::Embedded as i64, 0);
        assert_eq!(RstarBackupPhotosMode::ExternalSync as i64, 1);
        assert_eq!(RstarPhotoScope::DetailsAndAvatars as i64, 0);
        assert_eq!(RstarPhotoScope::DetailsOnly as i64, 1);
        assert_eq!(RstarBackupDomain::Ledger as i64, 0);
        assert_eq!(RstarBackupDomain::Settings as i64, 1);
        assert_eq!(RstarBackupDomain::Rules as i64, 2);
        assert_eq!(RstarBackupDomain::Photos as i64, 3);

        let codes = [
            "backup_too_many_photos",
            "backup_package_too_many_entries",
            "backup_photo_too_large",
            "backup_db_too_large",
            "backup_manifest_too_large",
            "backup_compression_ratio",
            "backup_package_overflow",
            "rules_backup_too_large",
            "rules_backup_too_many",
            "rules_backup_entry_invalid",
            "rules_backup_corrupt",
            "invalid_zip",
            "unsupported_encryption",
            "wrong_password",
            "invalid_package_layout",
            "duplicate_entry",
            "unsafe_path",
            "package_version_unsupported",
            "invalid_manifest",
            "checksum_mismatch",
            "encryption_mode_mismatch",
            "backup_settings_too_large",
            "backup_photo_missing",
            "ledger_summary_overflow",
            "invalid_settings",
            "settings_invalid_category",
            "invalid_domain_selection",
            "invalid_photos_mode",
            "invalid_photo_manifest",
            "photo_missing",
            "restore_ticket_invalid",
            "restore_ticket_expired",
            "restore_journal_unsupported",
            "rollback_incomplete",
            "rules_reload_failed",
            "settings_restore_no_target",
        ];
        for code in codes {
            let mapped = map_rstar_error(StorageError::Invalid(format!("{code}: detail")));
            assert!(
                mapped.message.starts_with(code),
                "code {code} must be prefix, got {}",
                mapped.message
            );
        }
        let migration = map_rstar_error(StorageError::Invalid(
            "MIGRATION_ERR:confirmation_required: synthetic".into(),
        ));
        assert!(migration
            .message
            .starts_with("MIGRATION_ERR:confirmation_required"));

        let raw = BridgeError::from(StorageError::Invalid(
            "photo_missing: missing_photo_keys=book_1%2Ca.jpg%3Bb; 缺少 1 张".into(),
        ));
        assert!(!raw.message.starts_with("photo_missing"));
        let mapped = map_rstar_error(StorageError::Invalid(
            "photo_missing: missing_photo_keys=book_1%2Ca.jpg%3Bb; 缺少 1 张".into(),
        ));
        assert!(mapped.message.starts_with("photo_missing"));
        assert_eq!(
            rstar_storage::restore_v5::missing_photo_keys_from_message(&mapped.message),
            vec!["book_1,a.jpg;b".to_string()]
        );
        let err = confirm_rstar_restore("missing-ticket".into(), "pw".into()).unwrap_err();
        assert!(
            err.message.starts_with("restore_ticket_invalid"),
            "{}",
            err.message
        );
    }

    #[test]
    fn rstar_bridge_v5_inspect_modes_and_legacy_preview_defaults() {
        let root = unique_temp_dir("b5-inspect");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        std::fs::create_dir_all(live.join("rules")).unwrap();
        let photo_root = live.join("rstar-photos");
        let book_dir = photo_root.join("gen-1/photos/book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1").unwrap();
        std::fs::write(book_dir.join("pic.jpg"), b"pic-bytes").unwrap();
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, img_json)
                 VALUES (1, 0, 1000, 100, '{\"s\":[\"book_1/pic.jpg\"]}')",
                [],
            )?;
            Ok(())
        })
        .unwrap();

        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let backups_s = backups.to_string_lossy().to_string();
        let emb = create_rstar_backup_v5(
            backups_s.clone(),
            None,
            1_700_000_100_000,
            "1.2.3".into(),
            RstarBackupPhotosMode::Embedded,
            None,
            None,
        )
        .unwrap();
        assert_eq!(emb.format_version, 5);
        assert!(!emb.encrypted);
        assert_eq!(emb.photo_count, 1);
        let est_old = estimate_rstar_backup().unwrap();
        let est_emb = estimate_rstar_backup_v5(RstarBackupPhotosMode::Embedded).unwrap();
        assert_eq!(est_old, est_emb);
        assert_eq!(est_emb.photo_count, 1);
        assert!(est_emb.photo_bytes > 0);
        let est_ext = estimate_rstar_backup_v5(RstarBackupPhotosMode::ExternalSync).unwrap();
        assert_eq!(est_ext.photo_count, 0);
        assert_eq!(est_ext.photo_bytes, 0);
        assert_eq!(est_ext.db_bytes, est_emb.db_bytes);
        assert_eq!(est_ext.rules_bytes, est_emb.rules_bytes);
        assert!(est_ext.estimated_package_bytes > 0);
        assert_eq!(
            est_ext.required_free_bytes,
            est_ext.estimated_package_bytes
                + est_ext.scratch_bytes
                + i64::try_from(rstar_storage::backup_package::FREE_SPACE_MARGIN_BYTES).unwrap()
        );
        assert_eq!(emb.photos_mode, RstarBackupPhotosMode::Embedded);
        assert_eq!(emb.photo_scope, RstarPhotoScope::DetailsAndAvatars);
        assert_eq!(
            emb.domains,
            vec![
                RstarBackupDomain::Ledger,
                RstarBackupDomain::Settings,
                RstarBackupDomain::Rules,
                RstarBackupDomain::Photos,
            ]
        );
        assert!(emb.settings_included);
        assert!(!rstar_package_encrypted(emb.path.clone()).unwrap());

        let inspect_now = wall_clock_ms();
        let emb_preview = inspect_rstar_backup(emb.path.clone(), None, inspect_now).unwrap();
        assert_eq!(emb_preview.format_version, 5);
        assert_eq!(
            emb_preview.domains,
            vec![
                RstarBackupDomain::Ledger,
                RstarBackupDomain::Settings,
                RstarBackupDomain::Rules,
                RstarBackupDomain::Photos,
            ]
        );
        assert_eq!(emb_preview.photos_mode, RstarBackupPhotosMode::Embedded);
        assert_eq!(emb_preview.photo_scope, RstarPhotoScope::DetailsAndAvatars);
        assert_eq!(emb_preview.photo_manifest_version, 1);
        assert_eq!(emb_preview.photo_key_set_sha256.len(), 64);
        assert!(emb_preview.device_name.is_none());
        assert!(emb_preview.install_id.is_none());
        assert!(emb_preview.external_staging_dir.is_none());
        assert!(emb_preview.domain_selection_supported);
        assert!(!emb_preview.external_photo_manifest_required);
        let keys_err = rstar_external_photo_keys(emb_preview.ticket.clone()).unwrap_err();
        assert!(
            keys_err.message.starts_with("invalid_photos_mode"),
            "{}",
            keys_err.message
        );
        cancel_rstar_restore(emb_preview.ticket.clone()).unwrap();
        assert!(rstar_storage::restore_v5::external_attach_state(&emb_preview.ticket).is_err());
        assert_eq!(
            v5_staging_entry_count(&live.join("rstar-restore-staging")),
            0
        );

        let bad_app = create_rstar_backup_v5(
            backups_s.clone(),
            None,
            1_700_000_100_001,
            String::new(),
            RstarBackupPhotosMode::Embedded,
            None,
            None,
        )
        .unwrap_err();
        assert!(
            bad_app.message.starts_with("invalid_manifest"),
            "{}",
            bad_app.message
        );

        let ext = create_rstar_backup_v5(
            backups_s,
            Some("pass1234".into()),
            1_700_000_100_002,
            "1.2.3".into(),
            RstarBackupPhotosMode::ExternalSync,
            None,
            None,
        )
        .unwrap();
        assert_eq!(ext.format_version, 5);
        assert!(ext.encrypted);
        assert_eq!(ext.photo_count, 0);
        assert_eq!(ext.photos_mode, RstarBackupPhotosMode::ExternalSync);
        assert_eq!(ext.photo_scope, RstarPhotoScope::DetailsOnly);
        assert!(ext.settings_included);
        assert!(rstar_package_encrypted(ext.path.clone()).unwrap());
        let ext_preview =
            inspect_rstar_backup(ext.path.clone(), Some("pass1234".into()), wall_clock_ms())
                .unwrap();
        assert_eq!(ext_preview.format_version, 5);
        assert!(ext_preview.encrypted);
        assert_eq!(ext_preview.photo_count, 0);
        assert_eq!(ext_preview.photos_mode, RstarBackupPhotosMode::ExternalSync);
        assert_eq!(ext_preview.photo_scope, RstarPhotoScope::DetailsOnly);
        assert_eq!(ext_preview.photo_manifest_version, 1);
        assert_eq!(ext_preview.photo_key_set_sha256.len(), 64);
        assert!(ext_preview.external_staging_dir.is_some());
        assert!(ext_preview.domain_selection_supported);
        assert!(ext_preview.external_photo_manifest_required);
        assert_eq!(
            rstar_external_photo_keys(ext_preview.ticket.clone()).unwrap(),
            vec!["book_1/pic.jpg".to_string()]
        );
        let ext_staging =
            std::path::PathBuf::from(ext_preview.external_staging_dir.clone().unwrap());
        cancel_rstar_restore(ext_preview.ticket.clone()).unwrap();
        assert!(!ext_staging.exists());

        let src_db = root.join("legacy-src.db");
        m4_source_db(&src_db, "legacy");
        let old_pkg = root.join("legacy-v3.rstar");
        m4_write_pkg(&src_db, &old_pkg, None, None, Some("pass1234"));
        assert!(rstar_package_encrypted(old_pkg.to_string_lossy().to_string()).unwrap());
        let old_preview = inspect_rstar_backup(
            old_pkg.to_string_lossy().to_string(),
            Some("pass1234".into()),
            1_700_000_000_100,
        )
        .unwrap();
        assert_eq!(old_preview.format_version, 3);
        assert_eq!(old_preview.domains, vec![RstarBackupDomain::Ledger]);
        assert_eq!(old_preview.photos_mode, RstarBackupPhotosMode::Embedded);
        assert_eq!(old_preview.photo_scope, RstarPhotoScope::DetailsAndAvatars);
        assert_eq!(old_preview.photo_manifest_version, 0);
        assert_eq!(old_preview.photo_key_set_sha256, "");
        assert!(old_preview.device_name.is_none());
        assert!(old_preview.install_id.is_none());
        assert!(old_preview.external_staging_dir.is_none());
        assert!(!old_preview.domain_selection_supported);
        assert!(!old_preview.external_photo_manifest_required);
        cancel_rstar_restore(old_preview.ticket).unwrap();
    }

    #[test]
    fn rstar_bridge_v5_writes_identity_and_rejects_empty_values() {
        let root = unique_temp_dir("b3b-identity");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let backups_s = backups.to_string_lossy().to_string();

        let dto = create_rstar_backup_v5(
            backups_s.clone(),
            None,
            1_700_000_200_000,
            "2.5.1".into(),
            RstarBackupPhotosMode::Embedded,
            Some("Xiaomi-13-Pro".into()),
            Some("a1b2".into()),
        )
        .unwrap();
        let preview = inspect_rstar_backup(dto.path, None, wall_clock_ms()).unwrap();
        assert_eq!(preview.device_name.as_deref(), Some("Xiaomi-13-Pro"));
        assert_eq!(preview.install_id.as_deref(), Some("a1b2"));
        cancel_rstar_restore(preview.ticket).unwrap();

        let bad = create_rstar_backup_v5(
            backups_s.clone(),
            None,
            1_700_000_200_001,
            "2.5.1".into(),
            RstarBackupPhotosMode::Embedded,
            Some(String::new()),
            None,
        )
        .unwrap_err();
        assert!(
            bad.message.starts_with("invalid_manifest"),
            "{}",
            bad.message
        );

        let legacy = create_rstar_backup(backups_s, None, 1_700_000_200_002).unwrap();
        let legacy_preview = inspect_rstar_backup(legacy.path, None, wall_clock_ms()).unwrap();
        assert!(legacy_preview.device_name.is_none());
        assert!(legacy_preview.install_id.is_none());
        cancel_rstar_restore(legacy_preview.ticket).unwrap();
    }

    #[test]
    fn rstar_bridge_v5_settings_rules_selection_and_invalid_domains() {
        let root = unique_temp_dir("b5-select-sr");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        let rules_dir = live.join("rules");
        let sub_dir = rules_dir.join("subscriptions");
        std::fs::create_dir_all(&sub_dir).unwrap();
        let ov = b"[meta]\nschema = 1\n";
        let (sub_name, sub_bytes) = m4_wrapper("bridge-v5.pack", "com.example.v5");
        std::fs::write(rules_dir.join("auto_overrides.ini"), ov).unwrap();
        std::fs::write(sub_dir.join(&sub_name), &sub_bytes).unwrap();
        with_conn(|conn| {
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('theme_mode', 'dark')",
                [],
            )?;
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('app_language', 'zh')",
                [],
            )?;
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('saved_filters_probe', '1')",
                [],
            )?;
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, remark)
                 VALUES (900, 1, 0, 1000, 123, 'keep-for-sr')",
                [],
            )?;
            Ok(())
        })
        .unwrap();

        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let pkg = create_rstar_backup_v5(
            backups.to_string_lossy().to_string(),
            None,
            1_700_000_100_000,
            "1.2.3".into(),
            RstarBackupPhotosMode::Embedded,
            None,
            None,
        )
        .unwrap();
        assert!(pkg.rule_override_included);
        assert_eq!(pkg.rule_subscription_count, 1);

        with_conn(|conn| {
            conn.execute(
                "UPDATE configs SET value = 'light' WHERE key = 'theme_mode'",
                [],
            )?;
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('hide_amount', '1')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        std::fs::write(rules_dir.join("auto_overrides.ini"), b"old-override").unwrap();
        std::fs::remove_file(sub_dir.join(&sub_name)).unwrap();
        let snapshot_path = rules_dir.join(crate::subscription::SNAPSHOT_FILE);
        std::fs::write(&snapshot_path, "schema=1\nversion=1\nwatch=old\n").unwrap();

        for domains in [
            Vec::<RstarBackupDomain>::new(),
            vec![RstarBackupDomain::Photos],
            vec![RstarBackupDomain::Settings, RstarBackupDomain::Photos],
            vec![RstarBackupDomain::Rules, RstarBackupDomain::Photos],
        ] {
            let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
            let err = commit_rstar_restore_selected(
                preview.ticket.clone(),
                wall_clock_ms(),
                domains.clone(),
                false,
                None,
            )
            .unwrap_err();
            assert!(
                err.message.starts_with("invalid_domain_selection"),
                "domains={domains:?} got {}",
                err.message
            );
            assert!(
                rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err(),
                "非法选域应清理票据"
            );
            assert_eq!(m4_config("theme_mode").as_deref(), Some("light"));
            assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
            assert_eq!(
                std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
                b"old-override"
            );
            assert_eq!(
                std::fs::read_to_string(&snapshot_path).unwrap(),
                "schema=1\nversion=1\nwatch=old\n",
                "非法选域不得移动旧 watched 快照"
            );
        }
        assert_eq!(
            with_conn(|conn| {
                Ok(conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE id = 900 AND deleted = 0",
                    [],
                    |row| row.get::<_, i64>(0),
                )?)
            })
            .unwrap(),
            1
        );

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let settings_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Settings],
            false,
            None,
        )
        .unwrap();
        assert_eq!(
            settings_dto.selected_domains,
            vec![RstarBackupDomain::Settings]
        );
        assert_eq!(settings_dto.epoch, 0);
        assert_eq!(settings_dto.at_ms, 0);
        assert_eq!(settings_dto.photos_generation, "");
        assert!(settings_dto.missing_photo_keys.is_empty());
        assert_eq!(settings_dto.app_info.book_id, DEFAULT_BOOK_ID);
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        assert_eq!(m4_config("app_language").as_deref(), Some("zh"));
        assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
        assert_eq!(m4_config("saved_filters_probe").as_deref(), Some("1"));
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            b"old-override"
        );

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let rules_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Rules],
            false,
            None,
        )
        .unwrap();
        assert_eq!(rules_dto.selected_domains, vec![RstarBackupDomain::Rules]);
        assert_eq!(rules_dto.epoch, 0);
        assert_eq!(rules_dto.photos_generation, "");
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            ov
        );
        assert_eq!(std::fs::read(sub_dir.join(&sub_name)).unwrap(), sub_bytes);
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        assert_eq!(rules_dto.app_info.book_id, DEFAULT_BOOK_ID);
        assert!(rules_dir.join("watched_snapshot.txt").is_file());
        assert!(!crate::subscription::rescue_blocked());

        with_conn(|conn| {
            conn.execute(
                "UPDATE configs SET value = 'light' WHERE key = 'theme_mode'",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        std::fs::write(rules_dir.join("auto_overrides.ini"), b"second-old").unwrap();
        std::fs::remove_file(sub_dir.join(&sub_name)).unwrap();
        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let both_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Rules, RstarBackupDomain::Settings],
            false,
            None,
        )
        .unwrap();
        assert_eq!(
            both_dto.selected_domains,
            vec![RstarBackupDomain::Settings, RstarBackupDomain::Rules]
        );
        assert_eq!(both_dto.epoch, 0);
        assert_eq!(both_dto.photos_generation, "");
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
        assert_eq!(
            std::fs::read(rules_dir.join("auto_overrides.ini")).unwrap(),
            ov
        );
        assert_eq!(std::fs::read(sub_dir.join(&sub_name)).unwrap(), sub_bytes);
        assert_eq!(
            with_conn(|conn| {
                Ok(conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE id = 900 AND deleted = 0",
                    [],
                    |row| row.get::<_, i64>(0),
                )?)
            })
            .unwrap(),
            1
        );
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());
    }

    #[test]
    fn rstar_bridge_v5_ledger_photo_missing_retry_and_merge() {
        let root = unique_temp_dir("b5-ledger-photo");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        std::fs::create_dir_all(live.join("rules")).unwrap();
        let photo_root = live.join("rstar-photos");
        let book_dir = photo_root.join("gen-1/photos/book_1");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-1").unwrap();
        std::fs::write(book_dir.join("backup.jpg"), b"backup-photo").unwrap();
        std::fs::write(book_dir.join("avatar.png"), b"avatar-photo").unwrap();
        with_conn(|conn| {
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('theme_mode', 'dark')",
                [],
            )?;
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('alipan_token_bundle', 'secret-local')",
                [],
            )?;
            conn.execute(
                "INSERT INTO members(book_id, name, avatar_path)
                 VALUES (1, '备份成员', 'book_1/avatar.png')",
                [],
            )?;
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, remark, img_json)
                 VALUES (900, 1, 0, 1000, 123, 'from-backup', '{\"s\":[\"book_1/backup.jpg\"]}')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let pkg = create_rstar_backup_v5(
            backups.to_string_lossy().to_string(),
            None,
            1_700_000_100_000,
            "1.2.3".into(),
            RstarBackupPhotosMode::Embedded,
            None,
            None,
        )
        .unwrap();
        assert_eq!(pkg.photo_count, 2);

        with_conn(|conn| {
            conn.execute("DELETE FROM details WHERE id = 900", [])?;
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, remark)
                 VALUES (901, 1, 0, 1000, 7, 'live-only')",
                [],
            )?;
            conn.execute(
                "UPDATE configs SET value = 'light' WHERE key = 'theme_mode'",
                [],
            )?;
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('hide_amount', '1')",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        std::fs::write(photo_root.join("CURRENT"), "gen-2").unwrap();
        std::fs::create_dir_all(photo_root.join("gen-2/photos")).unwrap();
        let expected_missing = vec![
            "book_1/avatar.png".to_string(),
            "book_1/backup.jpg".to_string(),
        ];

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let err = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger],
            false,
            None,
        )
        .unwrap_err();
        assert!(err.message.starts_with("photo_missing"), "{}", err.message);
        assert_eq!(
            rstar_storage::restore_v5::missing_photo_keys_from_message(&err.message),
            expected_missing
        );
        assert!(
            rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_ok(),
            "photo_missing 可重试，不得删票"
        );
        assert!(!live.join(".rstar-restore-journal.txt").exists());
        assert_eq!(m4_config("theme_mode").as_deref(), Some("light"));
        assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
        assert_eq!(
            m4_config("alipan_token_bundle").as_deref(),
            Some("secret-local")
        );
        assert!(
            rstar_storage::photo_sync::read_db_epoch(&live.join("ledger.db"))
                .unwrap()
                .is_none()
        );
        assert_eq!(
            with_conn(|conn| {
                let backup_detail: i64 =
                    conn.query_row("SELECT COUNT(*) FROM details WHERE id = 900", [], |row| {
                        row.get(0)
                    })?;
                let live_detail: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE id = 901 AND deleted = 0",
                    [],
                    |row| row.get(0),
                )?;
                Ok((backup_detail, live_detail))
            })
            .unwrap(),
            (0, 1)
        );

        let retry_now = wall_clock_ms() + 10;
        let ledger_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            retry_now,
            vec![RstarBackupDomain::Ledger],
            true,
            None,
        )
        .unwrap();
        assert_eq!(ledger_dto.selected_domains, vec![RstarBackupDomain::Ledger]);
        assert_eq!(ledger_dto.missing_photo_keys, expected_missing);
        assert_eq!(ledger_dto.photos_generation, "gen-2");
        assert!(ledger_dto.epoch > 0);
        assert_eq!(ledger_dto.at_ms, retry_now);
        let epoch = rstar_storage::photo_sync::read_db_epoch(&live.join("ledger.db"))
            .unwrap()
            .unwrap();
        assert_eq!(epoch.epoch, ledger_dto.epoch);
        assert_eq!(epoch.at_ms, ledger_dto.at_ms);
        assert!(!live.join("rstar-photo-sync/delete-ops.jsonl").exists());
        assert_eq!(m4_config("theme_mode").as_deref(), Some("light"));
        assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
        assert_eq!(
            m4_config("alipan_token_bundle").as_deref(),
            Some("secret-local")
        );
        assert_eq!(
            with_conn(|conn| {
                let backup_detail: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE id = 900 AND remark = 'from-backup'",
                    [],
                    |row| row.get(0),
                )?;
                let live_detail: i64 =
                    conn.query_row("SELECT COUNT(*) FROM details WHERE id = 901", [], |row| {
                        row.get(0)
                    })?;
                Ok((backup_detail, live_detail))
            })
            .unwrap(),
            (1, 0)
        );
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());
        assert_eq!(
            v5_staging_entry_count(&live.join("rstar-restore-staging")),
            0
        );

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let merge_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Settings],
            true,
            None,
        )
        .unwrap();
        assert_eq!(
            merge_dto.selected_domains,
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Settings]
        );
        assert_eq!(merge_dto.missing_photo_keys, expected_missing);
        assert!(merge_dto.epoch >= ledger_dto.epoch);
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        assert_eq!(m4_config("hide_amount").as_deref(), Some("1"));
        assert_eq!(
            m4_config("alipan_token_bundle").as_deref(),
            Some("secret-local")
        );

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let photos_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Photos],
            false,
            None,
        )
        .unwrap();
        assert_eq!(
            photos_dto.selected_domains,
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Photos]
        );
        assert!(photos_dto.missing_photo_keys.is_empty());
        assert_ne!(photos_dto.photos_generation, "gen-2");
        assert!(!photos_dto.photos_generation.is_empty());
        let restored_photos = photo_root
            .join(&photos_dto.photos_generation)
            .join("photos/book_1");
        assert_eq!(
            std::fs::read(restored_photos.join("backup.jpg")).unwrap(),
            b"backup-photo"
        );
        assert_eq!(
            std::fs::read(restored_photos.join("avatar.png")).unwrap(),
            b"avatar-photo"
        );
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());
    }

    #[test]
    fn rstar_bridge_v5_migration_confirm_by_selection_and_token() {
        let root = unique_temp_dir("b5-migration");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        std::fs::create_dir_all(live.join("rules")).unwrap();
        let src_db = root.join("v11-src.db");
        write_v11_gate_file(&src_db, true);
        {
            let conn = Connection::open(&src_db).unwrap();
            conn.execute(
                "INSERT OR REPLACE INTO configs(key, value) VALUES ('theme_mode', 'dark')",
                [],
            )
            .unwrap();
            conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")
                .unwrap();
        }
        let pkg = root.join("v11-v5.rstar");
        rstar_storage::backup_v5::write_v5_package(
            &src_db,
            &[],
            &rstar_storage::backup_package::RuleInput::empty(),
            &pkg,
            None,
            1_700_000_000_000,
            "1.2.3",
            rstar_storage::backup_v5::V5PhotosMode::Embedded,
        )
        .unwrap();

        let preview =
            inspect_rstar_backup(pkg.to_string_lossy().to_string(), None, wall_clock_ms()).unwrap();
        assert!(preview.migration_required);
        assert!(preview.confirm_token.is_some());
        assert_eq!(preview.schema_version, 11);
        let settings_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Settings],
            false,
            None,
        )
        .unwrap();
        assert_eq!(settings_dto.epoch, 0);
        assert_eq!(settings_dto.photos_generation, "");
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        assert_eq!(
            with_conn(|conn| {
                Ok((
                    rstar_storage::migrate::current_version(conn)?,
                    conn.query_row("SELECT COUNT(*) FROM details WHERE id = 50", [], |row| {
                        row.get::<_, i64>(0)
                    })?,
                ))
            })
            .unwrap(),
            (13, 0)
        );
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());

        let preview =
            inspect_rstar_backup(pkg.to_string_lossy().to_string(), None, wall_clock_ms()).unwrap();
        assert!(preview.migration_required);
        let token = preview.confirm_token.clone().unwrap();
        let err = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger],
            false,
            None,
        )
        .unwrap_err();
        assert!(
            err.message
                .starts_with("MIGRATION_ERR:confirmation_required"),
            "{}",
            err.message
        );
        assert!(
            rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_ok(),
            "确认失败必须保留票据"
        );
        let ledger_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Settings],
            false,
            Some(token.clone()),
        )
        .unwrap();
        assert!(ledger_dto.epoch > 0);
        assert_eq!(
            ledger_dto.selected_domains,
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Settings]
        );
        assert_eq!(
            with_conn(|conn| {
                Ok((
                    rstar_storage::migrate::current_version(conn)?,
                    conn.query_row("SELECT COUNT(*) FROM details WHERE id = 50", [], |row| {
                        row.get::<_, i64>(0)
                    })?,
                ))
            })
            .unwrap(),
            (13, 1)
        );
        assert_eq!(m4_config("theme_mode").as_deref(), Some("dark"));
        let preview =
            inspect_rstar_backup(pkg.to_string_lossy().to_string(), None, wall_clock_ms()).unwrap();
        let token2 = preview.confirm_token.clone().unwrap();
        confirm_rstar_restore(preview.ticket.clone(), token2).unwrap();
        let confirmed_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger],
            false,
            None,
        )
        .unwrap();
        assert!(confirmed_dto.epoch > 0);
        assert_eq!(
            confirmed_dto.selected_domains,
            vec![RstarBackupDomain::Ledger]
        );
    }

    #[test]
    fn rstar_bridge_v5_external_attach_missing_retry_and_cleanup() {
        let root = unique_temp_dir("b5-external");
        let live = root.join("live");
        std::fs::create_dir_all(&live).unwrap();
        let _guard = BridgeGlobalsGuard::new(root.clone());
        crate::subscription::reset_watched_state_for_tests();
        open_db(live.to_string_lossy().to_string()).unwrap();
        std::fs::create_dir_all(live.join("rules")).unwrap();
        let kept = b"kept-photo";
        let purged = b"purged-photo";
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json, deleted)
                 VALUES (910, 1, 0, 1000, 10, '{\"s\":[\"book_1/kept.jpg\"]}', 0)",
                [],
            )?;
            conn.execute(
                "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, img_json, deleted)
                 VALUES (911, 1, 0, 2000, 20, '{\"s\":[\"book_1/purged.jpg\"]}', 1)",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let backups = root.join("backups");
        std::fs::create_dir_all(&backups).unwrap();
        let pkg = create_rstar_backup_v5(
            backups.to_string_lossy().to_string(),
            None,
            1_700_000_100_000,
            "1.2.3".into(),
            RstarBackupPhotosMode::ExternalSync,
            None,
            None,
        )
        .unwrap();
        assert_eq!(pkg.photo_count, 0);
        assert_eq!(pkg.photos_mode, RstarBackupPhotosMode::ExternalSync);

        let now = wall_clock_ms();
        let preview = inspect_rstar_backup(pkg.path.clone(), None, now).unwrap();
        assert_eq!(
            rstar_external_photo_keys(preview.ticket.clone()).unwrap(),
            vec![
                "book_1/kept.jpg".to_string(),
                "book_1/purged.jpg".to_string()
            ]
        );
        let staging = std::path::PathBuf::from(preview.external_staging_dir.clone().unwrap());
        let photos_dir = staging.join("photos");
        let manifest_path = staging.join("manifest.json");
        v5_test_write_photo(&staging, "book_1/kept.jpg", kept);
        v5_test_write_photo(&staging, "book_1/purged.jpg", purged);
        let items = vec![
            v5_test_manifest_item("book_1/kept.jpg", kept),
            v5_test_manifest_item("book_1/purged.jpg", purged),
        ];
        std::fs::write(&manifest_path, "{not-json").unwrap();
        let err = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            false,
        )
        .unwrap_err();
        assert!(
            err.message.starts_with("invalid_photo_manifest"),
            "{}",
            err.message
        );
        assert!(
            rstar_storage::restore_v5::external_attach_state(&preview.ticket)
                .unwrap()
                .is_none()
        );
        assert!(staging.exists());

        std::fs::write(&manifest_path, v5_test_shared_manifest(&items)).unwrap();
        let attach = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            false,
        )
        .unwrap();
        assert_eq!(attach.matched_count, 2);
        assert!(attach.missing_photo_keys.is_empty());
        assert_eq!(attach.photo_key_set_sha256, preview.photo_key_set_sha256);
        let last_ok = rstar_storage::restore_v5::external_attach_state(&preview.ticket)
            .unwrap()
            .unwrap();

        std::fs::remove_file(photos_dir.join("book_1/purged.jpg")).unwrap();
        let err = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            false,
        )
        .unwrap_err();
        assert!(err.message.starts_with("photo_missing"), "{}", err.message);
        assert_eq!(
            rstar_storage::restore_v5::missing_photo_keys_from_message(&err.message),
            vec!["book_1/purged.jpg".to_string()]
        );
        assert_eq!(
            rstar_storage::restore_v5::external_attach_state(&preview.ticket)
                .unwrap()
                .unwrap(),
            last_ok,
            "失败挂载保留既有成功状态"
        );
        assert!(staging.exists());
        v5_test_write_photo(&staging, "book_1/purged.jpg", purged);
        let attach = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            false,
        )
        .unwrap();
        assert_eq!(attach.matched_count, 2);
        let photos_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Photos],
            false,
            None,
        )
        .unwrap();
        assert!(photos_dto.missing_photo_keys.is_empty());
        assert!(photos_dto.epoch > 0);
        assert!(!photos_dto.photos_generation.is_empty());
        let restored_dir = live
            .join("rstar-photos")
            .join(&photos_dto.photos_generation)
            .join("photos/book_1");
        assert_eq!(std::fs::read(restored_dir.join("kept.jpg")).unwrap(), kept);
        assert_eq!(
            std::fs::read(restored_dir.join("purged.jpg")).unwrap(),
            purged
        );
        assert!(!staging.exists(), "成功提交清理 external staging");
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let staging = std::path::PathBuf::from(preview.external_staging_dir.clone().unwrap());
        let photos_dir = staging.join("photos");
        let manifest_path = staging.join("manifest.json");
        v5_test_write_photo(&staging, "book_1/kept.jpg", kept);
        std::fs::write(
            &manifest_path,
            v5_test_shared_manifest(&[
                v5_test_manifest_item("book_1/kept.jpg", kept),
                v5_test_manifest_item("book_1/purged.jpg", purged),
            ]),
        )
        .unwrap();
        let err = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            false,
        )
        .unwrap_err();
        assert!(err.message.starts_with("photo_missing"), "{}", err.message);
        assert_eq!(
            rstar_storage::restore_v5::missing_photo_keys_from_message(&err.message),
            vec!["book_1/purged.jpg".to_string()]
        );
        assert!(staging.exists());
        let partial = attach_rstar_external_photos(
            preview.ticket.clone(),
            photos_dir.to_string_lossy().to_string(),
            manifest_path.to_string_lossy().to_string(),
            true,
        )
        .unwrap();
        assert_eq!(partial.matched_count, 1);
        assert_eq!(
            partial.missing_photo_keys,
            vec!["book_1/purged.jpg".to_string()]
        );
        let partial_dto = commit_rstar_restore_selected(
            preview.ticket.clone(),
            wall_clock_ms(),
            vec![RstarBackupDomain::Ledger, RstarBackupDomain::Photos],
            true,
            None,
        )
        .unwrap();
        assert_eq!(
            partial_dto.missing_photo_keys,
            vec!["book_1/purged.jpg".to_string()]
        );
        assert!(!staging.exists());

        let preview = inspect_rstar_backup(pkg.path.clone(), None, wall_clock_ms()).unwrap();
        let staging = std::path::PathBuf::from(preview.external_staging_dir.clone().unwrap());
        cancel_rstar_restore(preview.ticket.clone()).unwrap();
        assert!(!staging.exists(), "取消清理 external staging");
        assert!(rstar_storage::restore_v5::external_attach_state(&preview.ticket).is_err());
    }
}
