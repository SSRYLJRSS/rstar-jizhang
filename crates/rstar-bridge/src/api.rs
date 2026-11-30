//! WP-11：FRB API 面 —— Flutter(Dart) ↔ Rust 的最小闭环接口。
//!
//! 本模块是给 Dart 的**唯一**数据入口（WP-11 红线：Dart 侧禁直接写 SQL）：
//! 全部为 storage/core 现有能力的薄封装，不新增 SQL、不改存储口径。
//!
//! 约定（ADR-8）：
//! - 金额一律 `i64` 分；时间一律 `i64` 毫秒 UTC；
//! - DTO 字段全 `i64`/`String`（可空语义由「空串 / 0」承载并注明）；
//! - 时间本地化换算沿用 `rstar_storage::timeutil`——Dart 只传 `now_ms` 与 `utc_offset_ms`。
//!
//! 连接模型：[`open_db`] 建立进程内单连接（FRB 线程池经互斥锁串行访问）。
//! 与旧 egui 常驻连接、自动记账 JNI 桥的「用完即关」均不同：Flutter 会话期间
//! 保持一条连接即可（单 isolate 顺序调用，无并发冲突面）。
//! 测试绕开全局态：核心逻辑在连接级私有函数（`*_on`），公开函数仅做锁 + 转发。

use std::collections::HashMap;
use std::sync::Mutex;

use rstar_core::{detail_type, source};
use rstar_storage::repo::cycle::{
    encode_template, parse_template, run_cycles_with_schedule as run_schedule_engine,
    run_due_cycles as run_due_cycles_engine, CycleSchedule, CycleTemplate, END_NEVER,
    PERIOD_CUSTOM, PERIOD_DAY,
};
use rstar_storage::repo::{
    Account, AccountRepo, Book, BookRepo, Budget, BudgetRepo, Category, CategoryGroup,
    CategoryRepo, ConfigRepo, Currency, CurrencyRepo, Cycle, CycleRepo, Detail, DetailMemberShare,
    DetailRepo, Member, MemberRepo, SearchFilter, SearchRepo, SearchSort, Shop, ShopRepo, Tag,
    TagRepo,
};
use rstar_storage::seed::{BORROW_IN, COLLECT, DEFAULT_BOOK_ID, LEND_OUT, REPAY, RMB_ID};
use rstar_storage::timeutil::{
    billing_month_start_ms, civil_from_days, days_from_civil, next_billing_month_start_ms, DAY_MS,
};
use rstar_storage::{open as open_db_file, seed, StorageError};
use rusqlite::Connection;

/// 进程内全局数据库连接（由 [`open_db`] 置入；None = 未打开）。
static CONN: Mutex<Option<Connection>> = Mutex::new(None);

/// 全局数据库文件路径（恢复备份时需要覆盖文件；WP-23b）。
static DB_PATH: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

/// FFI 层错误（消息串透传给 Dart 弹提示）。
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{message}")]
pub struct BridgeError {
    /// 人读错误消息（含存储层错误链文本）
    pub message: String,
}

impl From<StorageError> for BridgeError {
    fn from(e: StorageError) -> Self {
        BridgeError {
            message: e.to_string(),
        }
    }
}

/// 取全局连接执行 `f`；未打开报错，互斥锁中毒（历史 panic）丢弃守卫继续用连接
/// （rusqlite 连接无线程亲和，panic 后状态仍可用）。
fn with_conn<T>(f: impl FnOnce(&Connection) -> Result<T, StorageError>) -> Result<T, BridgeError> {
    let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let conn = guard.as_ref().ok_or(BridgeError {
        message: "数据库未打开：请先调用 open_db".into(),
    })?;
    f(conn).map_err(BridgeError::from)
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
/// 分类/账户名已在 Rust 侧解析，Dart 拿到即可渲染（WP-12 起扩展：id 类字段 +
/// 转账对方 + 原币小字，供行渲染与编辑回填；可空语义按 WP-11 约定由 0/空串承载）。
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
    /// 原币金额（分；0 = 基准币直记，无原币小字）
    pub currency_amount_cents: i64,
    /// 币种 id（0 = 人民币）
    pub currency_id: i64,
    /// 汇率 ×1000
    pub currency_rate_x1000: i64,
    /// 原币小字（如 `($1.80)`；基准币行 = 空串）——旧 DB 外币明细兼容展示（WP-10c 同款）
    pub currency_note: String,
    /// 来源（0手动/1语音/2自动/3周期/4导入；编辑流保持原样回传，Dart 不改）
    pub from_src: i64,
    /// 报销状态（0无/1待报销/2已报销；WP-14 明细行状态切换按钮用）
    pub bx_state: i64,
    /// 标签 id 列表（无标签 = 空）
    pub tag_ids: Vec<i64>,
    /// 成员 id 列表（无分摊 = 空）
    pub member_ids: Vec<i64>,
    /// 商家 id（0 = 无）
    pub shop_id: i64,
    /// 商家名（快照优先，缺失按 shop_id 回查；无 = 空串）
    pub shop_name: String,
    /// 优惠金额（分；v1 schema 无此列，恒 0）
    pub preferential_cents: i64,
    /// 退款金额（分；0 = 无退款）
    pub refund_cents: i64,
    /// 手续费金额（分；v1 schema 无此列，恒 0）
    pub fee_cents: i64,
    /// 是否计入收支（`details.not_include` 取反）
    pub include_in_budget: bool,
    /// 已付款/已收款（`details.paid`；NULL 历史行按已付 = true，RP-31）
    pub paid: bool,
    /// 还款日（毫秒 UTC；0 = 无，RP-31）
    pub due_date_ms: i64,
    /// 图片张数（解析 `img_json` 的 `s` 数组；0 = 无图）
    pub photo_count: i64,
    /// 商家地址（v1 schema 无此列，恒空串）
    pub address: String,
}

/// 打开（或创建）账本库：`dir/ledger.db` + 迁移 + 建账种子（幂等）+ 返回默认账本信息。
///
/// `dir` 传 Flutter 应用 files 目录（path_provider）；WP-11 固定打开默认账本 id=1
/// （多账本切换属 WP-13）。
pub fn open_db(dir: String) -> Result<AppInfo, BridgeError> {
    let path = std::path::Path::new(&dir).join("ledger.db");
    let conn = open_db_file(&path)?;
    seed::seed_default_data(&conn).map_err(|e| BridgeError {
        message: format!("建账种子写入失败: {e}"),
    })?;
    {
        let mut path_guard = DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *path_guard = Some(path);
    }
    let mut guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    *guard = Some(conn);
    drop(guard);
    with_conn(app_info_of)
}

/// 当前账本 id 的配置键（`configs` 表；WP-13 多账本切换持久化）。
const CONFIG_CURRENT_BOOK: &str = "current_book_id";

/// 读取当前账本 id：配置缺失/指向已删账本时回落默认账本（`DEFAULT_BOOK_ID`）。
fn current_book_id(conn: &Connection) -> i64 {
    let saved = ConfigRepo::new(conn)
        .get_i64(CONFIG_CURRENT_BOOK)
        .ok()
        .flatten();
    match saved {
        Some(id)
            if BookRepo::new(conn)
                .get(id)
                .map(|b| !b.deleted)
                .unwrap_or(false) =>
        {
            id
        }
        _ => DEFAULT_BOOK_ID,
    }
}

/// 非人民币账本止血（RP-04）：在多币种语义落地前，只允许人民币账本写入。
///
/// 汇率表相对人民币，直接改写 `RMB_ID` 会让「数值基准/显示符号」不一致；
/// 因此已有非人民币账本保持只读，所有金额写入路径统一在这里拒绝。
fn ensure_rmb_ledger(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    let currency: i64 = conn.query_row(
        "SELECT currency_id FROM books WHERE id = ?1",
        [book_id],
        |r| r.get(0),
    )?;
    if currency != RMB_ID {
        return Err(StorageError::Invalid(
            "该账本使用非人民币币种：当前版本仅支持人民币账本，已禁止写入（只读保护）".into(),
        ));
    }
    Ok(())
}

/// 当前账本是否允许写入（见 [`ensure_rmb_ledger`]）。
fn ensure_current_book_writable(conn: &Connection) -> Result<(), StorageError> {
    ensure_rmb_ledger(conn, current_book_id(conn))
}

/// 账本行 → AppInfo DTO（[`open_db`] / [`switch_book`] 共用）。
fn app_info_of_book(book: Book) -> AppInfo {
    AppInfo {
        book_id: book.id,
        book_name: book.name,
        currency_id: book.currency_id,
        month_start: book.month_start.max(1).into(),
    }
}

/// 读取当前账本信息（连接级；[`open_db`] 转发，测试可直测内存库）。
fn app_info_of(conn: &Connection) -> Result<AppInfo, StorageError> {
    let id = current_book_id(conn);
    let b = BookRepo::new(conn).get(id)?;
    Ok(app_info_of_book(b))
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
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    Ok(details
        .into_iter()
        .take(HOME_RECENT_MAX)
        .map(|d| detail_dto_of(&d, &c_repo, &a_repo, &codes, conn))
        .collect())
}

/// 币种 id → 代码映射（原币小字用；加载失败只影响小字，不影响数据）。
fn currency_codes(conn: &Connection) -> HashMap<i64, String> {
    let mut map = HashMap::new();
    if let Ok(list) = CurrencyRepo::new(conn).list_all() {
        for c in list {
            map.insert(c.id, c.code);
        }
    }
    map
}

/// `Detail` → 渲染 DTO（名称/方向符号/原币小字全部在 Rust 侧解析好，Dart 只渲染）。
///
/// 可空列 → 0/空串（WP-11 约定）；原币小字口径同旧 UI `reload_list`：
/// `($代码 + format_cents(原币分))`，基准币行为空串。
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
    // 标签/成员关系（关联表；查询失败只影响这两个字段，不影响主行）
    let tag_ids = TagRepo::new(conn)
        .list_for_detail(d.id)
        .map(|tags| tags.into_iter().map(|t| t.id).collect())
        .unwrap_or_default();
    let member_ids = MemberRepo::new(conn)
        .list_detail_shares(d.id)
        .map(|shares| shares.into_iter().map(|s| s.member_id).collect())
        .unwrap_or_default();
    // 商家名：快照优先，缺失时按 shop_id 回查（软删商家仍可显示历史名）
    let shop_name = match d
        .shop_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(name) => name.to_string(),
        None => d
            .shop_id
            .and_then(|id| ShopRepo::new(conn).get(id).ok())
            .map(|s| s.name)
            .unwrap_or_default(),
    };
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
        tag_ids,
        member_ids,
        shop_id: d.shop_id.unwrap_or(0),
        shop_name,
        // v1 schema 无优惠/手续费/地址列（见 WP-22 任务书），先给默认值
        preferential_cents: 0,
        refund_cents: d.refund_amount_cents.unwrap_or(0),
        fee_cents: 0,
        include_in_budget: !d.not_include,
        paid: d.paid.unwrap_or(true),
        due_date_ms: d.due_date_ms.unwrap_or(0),
        photo_count: photo_count_of(d.img_json.as_deref()),
        address: String::new(),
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

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`。
///
/// 与 `rstar-android/src/amount.rs::format_cents` 同款整数字符串拼接（ADR-8：展示层无浮点）。
fn format_cents(cents: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let frac = abs % 100;
    let sign = if neg { "-" } else { "" };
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
/// - 币种（WP-14）：`amount_cents` 为所选币种的原币金额，经 [`currency_amount_fields`]
///   换算基准币并记录原币/汇率；传 `currency_id=0`/`rate=1000` 即人民币直记（清除原币小字）。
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
    currency_rate_x1000: i64,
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
            currency_rate_x1000,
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
    currency_rate_x1000: i64,
) -> Result<(), StorageError> {
    ensure_current_book_writable(conn)?;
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
    // 币种换算（基准币 = 人民币；选中基准币即原币直记，无原币字段）
    let (base_cents, orig_cents, cur_id, rate) =
        convert_currency(amount_cents, currency_id, currency_rate_x1000)?;
    // 先读旧值：余额重算要覆盖旧账户；未编辑列从旧值承接
    let mut d = DetailRepo::new(conn).get(id)?;
    let old_account = d.account_id;
    let old_target = d.target_account_id;
    d.detail_type = kind;
    d.time_ms = occurred_at_ms;
    d.amount_cents = base_cents;
    d.currency_id = cur_id;
    d.currency_amount_cents = orig_cents;
    d.currency_rate_x1000 = rate;
    d.group_id = (group_id > 0).then_some(group_id);
    d.category_id = (category_id > 0).then_some(category_id);
    d.account_id = (account_id > 0).then_some(account_id);
    d.target_account_id = (target_account_id > 0).then_some(target_account_id);
    d.remark = (!remark.trim().is_empty()).then(|| remark.trim().to_string());
    d.last_update_ms = now_ms;
    DetailRepo::new(conn).update(&d)?;
    // 余额重算：旧账户 ∪ 新账户（转账双向）
    recalc_accounts(
        conn,
        &[
            old_account.unwrap_or(0),
            old_target.unwrap_or(0),
            d.account_id.unwrap_or(0),
            d.target_account_id.unwrap_or(0),
        ],
    );
    Ok(())
}

/// 软删明细（WP-12 行内删除；调用方 UI 负责两击确认）。
///
/// 口径同旧 UI `delete_detail`：先读旧值（软删后取不到关联账户）→ 软删 →
/// 旧明细关联的全部账户（转账双向）重算余额。
pub fn soft_delete_detail(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_detail_on(conn, id))
}

/// 连接级 [`soft_delete_detail`]。
fn soft_delete_detail_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id: i64 = conn.query_row("SELECT book_id FROM details WHERE id = ?1", [id], |r| {
        r.get(0)
    })?;
    ensure_rmb_ledger(conn, book_id)?;
    let tx = conn.unchecked_transaction()?;
    let old = DetailRepo::new(&tx).get(id)?;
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
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    // 输入时间倒序 → 分组段也倒序（同旧 UI：与上一行同日并入，否则开新组）
    let mut days: Vec<DayGroupDto> = Vec::with_capacity(details.len() / 4 + 1);
    for d in &details {
        // 本地日键：(时间 + 时区偏移) 整除一天 = 本地日序号（与 bridge today_window 同法）
        let local_day = (d.time_ms + utc_offset_ms).div_euclid(DAY_MS);
        let (y, m, dd) = civil_from_days(local_day);
        if days.last().is_some_and(|g| {
            (g.year, g.month, g.day) == (i64::from(y), i64::from(m), i64::from(dd))
        }) {
            let g = days
                .last_mut()
                .expect("just checked last() is Some；不变量成立");
            g.rows
                .push(detail_dto_of(d, &c_repo, &a_repo, &codes, conn));
            if d.detail_type == detail_type::EXPENSE {
                g.expense_cents += d.amount_cents;
            }
            if d.detail_type == detail_type::INCOME {
                g.income_cents += d.amount_cents;
            }
        } else {
            days.push(DayGroupDto {
                year: i64::from(y),
                month: i64::from(m),
                day: i64::from(dd),
                weekday_index: weekday_index_from_days(local_day),
                expense_cents: if d.detail_type == detail_type::EXPENSE {
                    d.amount_cents
                } else {
                    0
                },
                income_cents: if d.detail_type == detail_type::INCOME {
                    d.amount_cents
                } else {
                    0
                },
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
/// `from=MANUAL`、基准币直记，入库后重算账户余额（口径同旧 UI `save_draft` 新增分支）。
///
/// - `amount_cents` 必须为正（金额键盘保证；此处再校验一道）；
/// - `group_id`/`category_id`/`account_id` 由 Dart 侧选择器给出（0 = 未选）；
/// - 币种（WP-14）：`amount_cents` 为**所选币种的原币金额**，基准币换算在 Rust 侧
///   （[`currency_amount_fields`]）；`currency_id=0` + `currency_rate_x1000=1000` 即人民币直记。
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
    currency_rate_x1000: i64,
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
            currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
        currency_rate_x1000,
    )
}

/// 手动记一笔的公共入库路径（支出/收入/借贷/转账四个 create_* 共用）。
///
/// 与旧 UI `save_draft` 新增分支同口径：`from=MANUAL`、入库后相关账户余额实时重算
/// （失败仅记日志，不影响入库结果）。转账必须有对方账户且与转出账户不同
/// （存储层 insert 再兜一道）。
///
/// 币种（WP-14）：`amount_cents` 是所选币种的原币金额，经 [`currency_amount_fields`]
/// 换算成基准币入库并记录原币/汇率——换算口径（i128 中间量、除法截断）全在 Rust 侧，
/// Dart 不重复实现。
#[allow(clippy::too_many_arguments)]
fn insert_manual_on(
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
    currency_rate_x1000: i64,
) -> Result<i64, StorageError> {
    ensure_rmb_ledger(conn, book_id)?;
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
    // 币种换算（基准币 = 人民币；选中基准币即原币直记，无原币字段）
    let (base_cents, orig_cents, cur_id, rate) =
        convert_currency(amount_cents, currency_id, currency_rate_x1000)?;
    let detail = Detail {
        book_id,
        detail_type: kind,
        from_src: source::MANUAL,
        time_ms: occurred_at_ms,
        amount_cents: base_cents,
        currency_id: cur_id,
        currency_amount_cents: orig_cents,
        currency_rate_x1000: rate,
        group_id: (group_id > 0).then_some(group_id),
        category_id: (category_id > 0).then_some(category_id),
        account_id: (account_id > 0).then_some(account_id),
        target_account_id: (target_account_id > 0).then_some(target_account_id),
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        last_update_ms: occurred_at_ms,
        ..Default::default()
    };
    let id = DetailRepo::new(conn).insert(&detail)?;
    recalc_accounts(conn, &[account_id, target_account_id]);
    Ok(id)
}

/// 币种字段换算（storage 错误类型版；口径同 [`currency_amount_fields`]）。
///
/// 返回 `(基准币分, 原币分 Option, 币种 id, 汇率×1000)`。
fn convert_currency(
    input_cents: i64,
    currency_id: i64,
    rate_x1000: i64,
) -> Result<(i64, Option<i64>, i64, i64), StorageError> {
    let rate = if rate_x1000 > 0 { rate_x1000 } else { 1000 };
    if currency_id == RMB_ID || currency_id <= 0 {
        return Ok((input_cents, None, RMB_ID, 1000));
    }
    let base = to_base_cents_inner(input_cents, rate)
        .ok_or_else(|| StorageError::Invalid("金额超出上限".into()))?;
    Ok((base, Some(input_cents), currency_id, rate))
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
    /// 币种 id
    pub currency_id: i64,
    /// 汇率 ×1000
    pub currency_rate_x1000: i64,
    /// 标签 id；`None` = 不修改，`Some`（含空）= 覆盖式写入
    pub tag_ids: Option<Vec<i64>>,
    /// 成员分摊；`None` = 不修改，`Some`（含空）= 覆盖式写入
    pub member_shares: Option<Vec<MemberShareDto>>,
    /// 报销状态；`None` = 不修改，`Some(0..=2)` = 覆盖式写入
    pub bx_state: Option<i64>,
    /// 是否计入收支；`None` = 不修改，`Some(false)` = 不计入（RP-31）
    pub not_include: Option<bool>,
    /// 已付款/已收款；`None` = 不修改（新建时按已付），`Some(false)` = 未付（RP-31）
    pub paid: Option<bool>,
    /// 还款日毫秒 UTC；`None` = 不修改，`Some(0)` = 明确清除（RP-31）
    pub due_date_ms: Option<i64>,
}

/// 记一笔完整保存（RP-11）：明细、标签、成员分摊、报销与余额重算在同一事务内，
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
    }
    if let Some(v) = due_date_ms {
        d.due_date_ms = (v > 0).then_some(v);
    }
    DetailRepo::new(conn).update(&d)?;
    Ok(())
}

/// 连接级 [`save_detail_full`]。
fn save_detail_full_on(conn: &Connection, input: DetailSaveInput) -> Result<i64, StorageError> {
    let guard_book = if input.edit_id > 0 {
        conn.query_row(
            "SELECT book_id FROM details WHERE id = ?1",
            [input.edit_id],
            |r| r.get::<_, i64>(0),
        )?
    } else {
        input.book_id
    };
    ensure_rmb_ledger(conn, guard_book)?;
    let tx = conn.unchecked_transaction()?;
    let mut affected: Vec<i64> = Vec::new();
    // 成员分摊一致性：编辑金额但未显式改分摊时，单人分摊自动跟随新金额，
    // 多人分摊无法推断如何重新切分，直接拒绝，避免保存出合计不符的分摊。
    let mut resync_share: Option<MemberShareDto> = None;
    let id = if input.edit_id > 0 {
        let old = DetailRepo::new(&tx).get(input.edit_id)?;
        affected.extend(old.account_id);
        affected.extend(old.target_account_id);
        if input.member_shares.is_none() {
            let (new_base, ..) = convert_currency(
                input.amount_cents,
                input.currency_id,
                input.currency_rate_x1000,
            )?;
            if new_base != old.amount_cents {
                let shares = list_detail_members_on(&tx, input.edit_id)?;
                match shares.len() {
                    0 => {}
                    1 => {
                        let mut share = shares[0];
                        share.amount_cents = new_base;
                        resync_share = Some(share);
                    }
                    _ => {
                        return Err(StorageError::Invalid(
                            "金额已变化且存在多人分摊，请重新确认成员分摊".into(),
                        ));
                    }
                }
            }
        }
        update_detail_on(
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
            input.currency_rate_x1000,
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
            input.currency_rate_x1000,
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
    // 关系写入用 Option 区分「未修改」与「明确清空」
    if let Some(tags) = input.tag_ids {
        set_detail_tags_on(&tx, id, tags)?;
    }
    if let Some(shares) = input.member_shares {
        set_detail_members_on(&tx, id, shares)?;
    } else if let Some(share) = resync_share {
        set_detail_members_on(&tx, id, vec![share])?;
    }
    if let Some(state) = input.bx_state {
        set_bx_state_on(&tx, id, state)?;
    }
    // 余额重算必须冒泡：失败即回滚明细与关系写入
    recalc_accounts_checked(&tx, &affected)?;
    tx.commit()?;
    Ok(id)
}

/// 对给定账户集合去重后逐一重算余额（失败仅记日志；口径同旧 UI save_draft/删除）。
fn recalc_accounts(conn: &Connection, ids: &[i64]) {
    let _ = recalc_accounts_checked(conn, ids);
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
    currency_rate_x1000: i64,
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
            currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
        currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
            currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
        currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
            currency_rate_x1000,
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
    currency_rate_x1000: i64,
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
        currency_rate_x1000,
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
    /// 是否计入净资产
    pub include_in_net: bool,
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
    /// 是否当前账本
    pub is_current: bool,
}

/// 币种行（账本页币种区：代码/名称/汇率 ×1000）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CurrencyDto {
    /// 币种 id（0 = 人民币基准币）
    pub id: i64,
    /// ISO 代码
    pub code: String,
    /// 显示名
    pub name: String,
    /// 对人民币汇率 ×1000
    pub rate_x1000: i64,
    /// 是否基准币（人民币；汇率不可改）
    pub is_base: bool,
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

/// `Account` → 账户行 DTO（额度 NULL → 0）。
fn account_row_of(a: Account) -> AccountRowDto {
    AccountRowDto {
        id: a.id,
        name: a.name,
        kind: i64::from(a.kind),
        balance_cents: a.balance_cents,
        limit_cents: a.limit_cents.unwrap_or(0),
        include_in_net: a.include_in_net,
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
    a.name = name;
    a.kind = kind;
    a.limit_cents = limit_for_kind(kind, limit_cents);
    a.include_in_net = include_in_net;
    repo.update(&a)
}

/// 软删账户（调用方 UI 负责两击确认；不重算余额，历史明细保留——同旧 UI 语义）。
pub fn soft_delete_account(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_account_on(conn, id))
}

/// 连接级 [`soft_delete_account`]。
fn soft_delete_account_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    AccountRepo::new(conn).soft_delete(id)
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

/// 连接级 [`insert_group`]。
fn insert_group_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("分类名不能为空".into()));
    }
    let dt = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    let repo = CategoryRepo::new(conn);
    let sort = repo.list_groups(book_id, dt)?.len() as i64;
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

/// 连接级 [`insert_category`]。
fn insert_category_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("分类名不能为空".into()));
    }
    let repo = CategoryRepo::new(conn);
    let parent = repo.get_group(group_id)?;
    let sort = repo.list_categories_by_group(group_id)?.len() as i64;
    repo.insert_category(&Category {
        book_id,
        detail_type: parent.detail_type,
        group_id,
        name,
        sort,
        ..Default::default()
    })
}

/// 一级分类改名。
pub fn rename_group(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_group_on(conn, id, name))
}

/// 连接级 [`rename_group`]。
fn rename_group_on(conn: &Connection, id: i64, name: String) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("分类名不能为空".into()));
    }
    let repo = CategoryRepo::new(conn);
    let mut g = repo.get_group(id)?;
    g.name = name;
    repo.update_group(&g)
}

/// 二级分类改名。
pub fn rename_category(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_category_on(conn, id, name))
}

/// 连接级 [`rename_category`]。
fn rename_category_on(conn: &Connection, id: i64, name: String) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("分类名不能为空".into()));
    }
    let repo = CategoryRepo::new(conn);
    let mut c = repo.get_category(id)?;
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

/// 软删一级分类（repo 级联软删其下全部二级分类；调用方 UI 负责两击确认）。
pub fn soft_delete_group(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_group_on(conn, id))
}

/// 连接级 [`soft_delete_group`]。
fn soft_delete_group_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    CategoryRepo::new(conn).soft_delete_group(id)
}

/// 软删二级分类（调用方 UI 负责两击确认）。
pub fn soft_delete_category(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_category_on(conn, id))
}

/// 连接级 [`soft_delete_category`]。
fn soft_delete_category_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    CategoryRepo::new(conn).soft_delete_category(id)
}

/// 账本列表（含当前账本标记；币种代码在 Rust 侧解析）。
pub fn list_books() -> Result<Vec<BookDto>, BridgeError> {
    with_conn(list_books_on)
}

/// 连接级 [`list_books`]。
fn list_books_on(conn: &Connection) -> Result<Vec<BookDto>, StorageError> {
    let current = current_book_id(conn);
    let codes: HashMap<i64, String> = CurrencyRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(|c| (c.id, c.code))
        .collect();
    Ok(BookRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(|b| BookDto {
            id: b.id,
            currency_code: codes
                .get(&b.currency_id)
                .cloned()
                .unwrap_or_else(|| b.currency_id.to_string()),
            name: b.name,
            currency_id: b.currency_id,
            month_start: b.month_start.max(1).into(),
            is_current: b.id == current,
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
    Ok(app_info_of_book(b))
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
    // RP-04 止血：多币种账本语义未落地前，只允许创建人民币账本，避免
    // 「金额按人民币存储、首页按所选币种显示」的错账。
    if currency_id != RMB_ID {
        return Err(StorageError::Invalid(
            "当前版本仅支持人民币账本，请选择人民币".into(),
        ));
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

/// `Currency` → DTO（人民币 id=0 标记为基准币）。
fn currency_dto_of(c: Currency) -> CurrencyDto {
    CurrencyDto {
        id: c.id,
        code: c.code,
        name: c.name,
        rate_x1000: c.rate_x1000,
        is_base: c.id == RMB_ID,
    }
}

/// 设置币种汇率（×1000 整数；人民币基准币不可改，同旧 UI）。
pub fn set_currency_rate(id: i64, rate_x1000: i64) -> Result<(), BridgeError> {
    with_conn(|conn| set_currency_rate_on(conn, id, rate_x1000))
}

/// 连接级 [`set_currency_rate`]。
fn set_currency_rate_on(conn: &Connection, id: i64, rate_x1000: i64) -> Result<(), StorageError> {
    if id == RMB_ID {
        return Err(StorageError::Invalid("人民币为基准币，汇率不可修改".into()));
    }
    if rate_x1000 <= 0 {
        return Err(StorageError::Invalid("汇率必须大于 0".into()));
    }
    let repo = CurrencyRepo::new(conn);
    let mut c = repo.get(id)?;
    c.rate_x1000 = rate_x1000;
    repo.update(&c)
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
        if d.not_include {
            continue;
        }
        match d.detail_type {
            detail_type::EXPENSE => expense += d.amount_cents,
            detail_type::INCOME => income += d.amount_cents,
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
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        *map.entry(d.group_id).or_insert(0) += d.amount_cents;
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
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        let idx = (d.time_ms + utc_offset_ms)
            .div_euclid(DAY_MS)
            .saturating_sub(base)
            .clamp(0, n as i64 - 1);
        v[idx as usize] += d.amount_cents;
    }
    v
}

/// 按月支出序列（12 桶，按窗口起点所在 UTC 月份归桶：跨年时环形落到 0..11）。
fn aggregate_expense_by_month(details: &[Detail], start_ms: i64) -> Vec<i64> {
    let (sy, sm, _) = civil_from_days(start_ms.div_euclid(DAY_MS));
    let start_month = i64::from(sy) * 12 + i64::from(sm) - 1;
    let mut v = vec![0i64; 12];
    for d in details {
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        let (y, m, _) = civil_from_days(d.time_ms.div_euclid(DAY_MS));
        let month_idx = i64::from(y) * 12 + i64::from(m) - 1 - start_month;
        if (0..12).contains(&month_idx) {
            v[month_idx as usize] += d.amount_cents;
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

/// 元文本 → i64 分（至多两位小数；空/非法/负数 → None）。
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
                amount_text: format!("{}{}", dto.sign, format_cents(dto.amount_cents)),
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
            amount_text: format_cents(a.balance_cents),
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
            amount_text: format_cents(b.limit_cents),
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
                amount_text: format_cents(row.amount_cents),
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

/// 连接级 [`restore_recycle`]。
fn restore_recycle_on(conn: &Connection, tab: i64, id: i64) -> Result<(), StorageError> {
    match tab {
        RECYCLE_TAB_DETAIL => {
            // 先读旧值（与删除流一致），恢复后重算旧账户余额；失败整体回滚。
            let tx = conn.unchecked_transaction()?;
            let old = DetailRepo::new(&tx).get(id)?;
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
    with_conn(|conn| purge_recycle_on(conn, tab, id))
}

/// 连接级 [`purge_recycle`]。
fn purge_recycle_on(conn: &Connection, tab: i64, id: i64) -> Result<(), StorageError> {
    match tab {
        RECYCLE_TAB_DETAIL => DetailRepo::new(conn).purge(id),
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).purge(id),
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).purge_group(id),
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).purge_category(id),
        RECYCLE_TAB_BOOK => BookRepo::new(conn).purge(id),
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
    let month_spent_cents = details
        .iter()
        .filter(|d| !d.not_include && d.detail_type == detail_type::EXPENSE)
        .map(|d| d.amount_cents)
        .sum();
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

/// 预算当期已花聚合（纯函数，逐字对齐旧 `ui/budgets.rs::spent_cents`）：
/// 只计支出、`not_include` 一票剔除；kind 0 = 全部支出、1 = 限定一级分类、2 = 限定二级分类。
fn budget_spent_cents(
    details: &[Detail],
    kind: i32,
    class_group_id: Option<i64>,
    class_category_id: Option<i64>,
) -> i64 {
    let mut sum = 0i64;
    for d in details {
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        let hit = match kind {
            1 => d.group_id == class_group_id,
            2 => d.category_id == class_category_id,
            _ => true,
        };
        if hit {
            sum += d.amount_cents;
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
    ensure_rmb_ledger(conn, book_id)?;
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
    ensure_rmb_ledger(conn, book_id)?;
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
    ensure_rmb_ledger(conn, book_id)?;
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
    let imported = tmpl.is_none() || c.amount_cents <= 0;
    let t = tmpl.unwrap_or_default();
    CycleRowDto {
        id: c.id,
        name: t.name,
        detail_type: i64::from(c.detail_type),
        amount_cents: c.amount_cents,
        period: if imported { -1 } else { i64::from(t.period) },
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
        group_id: (group_id > 0).then_some(group_id),
        category_id: (category_id > 0).then_some(category_id),
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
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
    // 导入历史行禁编辑（模板不可解析 = 需重建，同旧 UI）
    if c.data_json.as_deref().and_then(parse_template).is_none() {
        return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
    }
    c.account_id = Some(account_id);
    c.amount_cents = amount_cents;
    c.data_json = Some(encode_template(&tmpl));
    c.cycle_type = rstar_storage::repo::cycle::CYCLE_TYPE_NORMAL;
    c.start_ms = Some(first_run_ms);
    c.next_create_ms = Some(first_run_ms);
    c.detail_type = dtype;
    c.end_mode = END_NEVER;
    c.add_count = 0;
    c.error = false;
    c.error_msg = None;
    repo.update(&c)
}

/// 周期账单启用/暂停开关（`is_pause = !enabled`，口径同旧 UI `toggle_cycle`）。
pub fn set_cycle_enabled(id: i64, enabled: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_cycle_enabled_on(conn, id, enabled))
}

/// 连接级 [`set_cycle_enabled`]。
fn set_cycle_enabled_on(conn: &Connection, id: i64, enabled: bool) -> Result<(), StorageError> {
    let repo = CycleRepo::new(conn);
    let mut c = repo.get(id)?;
    c.is_pause = !enabled;
    repo.update(&c)
}

/// 软删周期账单（调用方 UI 负责两击确认；回收站周期档可恢复）。
pub fn soft_delete_cycle(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_cycle_on(conn, id))
}

/// 连接级 [`soft_delete_cycle`]。
fn soft_delete_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    CycleRepo::new(conn).soft_delete(id)
}

/// 周期补跑结果（UI 可提示「本次生成 N 笔」）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CycleRunReportDto {
    /// 本次新生成的账单数
    pub generated: i64,
    /// 因导入历史/金额缺失被跳过的周期数
    pub skipped_import: i64,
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
    ensure_current_book_writable(conn)?;
    let r = run_due_cycles_engine(conn, now_ms)?;
    Ok(CycleRunReportDto {
        generated: r.generated,
        skipped_import: r.skipped_import,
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
        let r = run_schedule_engine(conn, &schedules, now_ms)?;
        Ok(CycleRunReportDto {
            generated: r.generated,
            skipped_import: r.skipped_import,
        })
    })
}

// ---------- 报销 ----------

/// 报销页数据（待报销支出行 + 合计；口径同旧 ui/reimburse.rs）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReimbursePageDto {
    /// 当前页待报销行（时间倒序；明细 DTO 已含分类/账户名与原币小字）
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
    d.bx_state = state.clamp(0, 2) as i32;
    repo.update(&d)
}

/// 报销状态循环切换：无(0) → 待报销(1) → 已报销(2) → 无(0)。
///
/// 纯函数，逐字对齐旧 `reimburse::next_bx_state`（含异常值 `rem_euclid` 防御）。
pub fn next_bx_state(state: i64) -> i64 {
    (state + 1).rem_euclid(3)
}

// ---------- 币种换算（记账页 chips） ----------

/// 原币金额（分）→ 基准币（人民币）金额（分）；溢出返回 None。
///
/// 逐字对齐旧 `ui/create.rs::to_base_cents`：`amount × rate / 1000`，i128 中间量防溢出，
/// 最终除法截断 toward zero（金额恒正即向下取整），误差 < 1 分，全程整型无浮点（ADR-8）。
fn to_base_cents_inner(currency_amount_cents: i64, rate_x1000: i64) -> Option<i64> {
    let base = i128::from(currency_amount_cents) * i128::from(rate_x1000) / 1000;
    i64::try_from(base).ok()
}

/// 原币金额 → 基准币金额（bridge 侧换算，Dart 不重复实现符号/汇率逻辑）。
///
/// 返回 `(基准币分, 原币分, 币种 id, 汇率×1000)`；`input_cents` 为**所选币种的原币金额**。
/// 口径同旧 `currency_amount_fields`：基准币 = 人民币（id=0）——
/// 选中基准币 → 原币即基准币（`currency_amount=0`、rate=1000）；
/// 选中其它币种 → 基准币 = 原币 × rate / 1000，并记录原币与汇率。
/// 汇率缺失/非正按 1:1 防御兜底；换算溢出报错。
pub fn currency_amount_fields(
    base_currency_id: i64,
    selected_currency_id: i64,
    input_cents: i64,
    rate_x1000: i64,
) -> Result<CurrencyAmountDto, BridgeError> {
    let rate = if rate_x1000 > 0 { rate_x1000 } else { 1000 };
    if selected_currency_id == base_currency_id {
        return Ok(CurrencyAmountDto {
            amount_cents: input_cents,
            currency_amount_cents: 0,
            currency_id: base_currency_id,
            currency_rate_x1000: 1000,
        });
    }
    let base = to_base_cents_inner(input_cents, rate).ok_or(BridgeError {
        message: "金额超出上限".into(),
    })?;
    Ok(CurrencyAmountDto {
        amount_cents: base,
        currency_amount_cents: input_cents,
        currency_id: selected_currency_id,
        currency_rate_x1000: rate,
    })
}

/// 记账入库的币种字段组合（见 [`currency_amount_fields`]）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CurrencyAmountDto {
    /// 基准币金额（分；入库 `amount_cents`）
    pub amount_cents: i64,
    /// 原币金额（分；0 = 基准币直记，无原币小字）
    pub currency_amount_cents: i64,
    /// 币种 id（0 = 人民币基准币）
    pub currency_id: i64,
    /// 汇率 ×1000
    pub currency_rate_x1000: i64,
}

// ---------- WP-22：标签 / 角色 / 商家 / 配置项 / 备注历史 / 搜索 ----------

/// 标签分组（设置页与筛选器用）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TagGroupDto {
    /// 分组 id
    pub id: i64,
    /// 所属账本 id
    pub book_id: i64,
    /// 分组名
    pub name: String,
}

/// 标签（含所属分组；v1 schema 无 color 列，`color` 恒空串）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TagDto {
    /// 标签 id
    pub id: i64,
    /// 所属账本 id
    pub book_id: i64,
    /// 所属分组 id（0 = 未分组）
    pub group_id: i64,
    /// 标签名
    pub name: String,
    /// 颜色（v1 schema 无此列，恒空串）
    pub color: String,
}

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
}

/// 明细上的成员分摊行（金额单位：分）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemberShareDto {
    /// 成员 id
    pub member_id: i64,
    /// 分摊金额（分）
    pub amount_cents: i64,
    /// 是否自定义分摊额
    pub is_custom: bool,
}

/// 商家（含分组；v1 schema 无 address 列，`address` 恒空串）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShopDto {
    /// 商家 id
    pub id: i64,
    /// 所属账本 id
    pub book_id: i64,
    /// 所属分组 id（0 = 未分组）
    pub group_id: i64,
    /// 分组名（0 = 未分组 / 空串）
    pub group_name: String,
    /// 商家名
    pub name: String,
    /// 地址（v1 schema 无此列，恒空串）
    pub address: String,
    /// 排序
    pub sort: i64,
}

/// 明细搜索过滤器（WP-22）。
///
/// 空值约定：`group_id`/`category_id`/`account_id`/`shop_id` 传 0 = 不限制；
/// `currency_id` 传 -1 = 不限制（0 是人民币，可被筛选）；
/// `min_cents`/`max_cents`/`start_ms`/`end_ms` 传 0 = 不限制；
/// `bx_state` 传 -1 = 不限制（0/1/2 为具体状态）；
/// `tag_ids`/`member_ids` 空 = 不限制（非空为「任一命中」）。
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
    /// 标签 id（任一命中）
    pub tag_ids: Vec<i64>,
    /// 成员 id（任一命中）
    pub member_ids: Vec<i64>,
    /// 商家 id
    pub shop_id: i64,
    /// 币种 id（-1 = 不限制；0 = 人民币）
    pub currency_id: i64,
    /// 报销状态（-1 = 不限制）
    pub bx_state: i64,
    /// 仅有图片
    pub has_photo: bool,
    /// 有退款
    pub has_refund: bool,
    /// 有优惠（v1 schema 无优惠列，条件暂不生效）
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
            tag_ids: Vec::new(),
            member_ids: Vec::new(),
            shop_id: 0,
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

/// 列出账本下未删标签（按 sort、id）。
pub fn list_tags(book_id: i64) -> Result<Vec<TagDto>, BridgeError> {
    with_conn(|conn| list_tags_on(conn, book_id))
}

/// 连接级 [`list_tags`]。
fn list_tags_on(conn: &Connection, book_id: i64) -> Result<Vec<TagDto>, StorageError> {
    Ok(TagRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(tag_dto_of)
        .collect())
}

/// storage 标签行 → DTO（v1 无 color 列，恒空串）。
fn tag_dto_of(t: Tag) -> TagDto {
    TagDto {
        id: t.id,
        book_id: t.book_id,
        group_id: t.group_id.unwrap_or(0),
        name: t.name,
        color: String::new(),
    }
}

/// 列出账本下未删标签分组。
pub fn list_tag_groups(book_id: i64) -> Result<Vec<TagGroupDto>, BridgeError> {
    with_conn(|conn| list_tag_groups_on(conn, book_id))
}

/// 连接级 [`list_tag_groups`]。
fn list_tag_groups_on(conn: &Connection, book_id: i64) -> Result<Vec<TagGroupDto>, StorageError> {
    Ok(TagRepo::new(conn)
        .list_groups_by_book(book_id)?
        .into_iter()
        .map(|g| TagGroupDto {
            id: g.id,
            book_id: g.book_id,
            name: g.name,
        })
        .collect())
}

/// 新建标签，返回新 id（排序接到该账本队尾）。
///
/// `color` 当前仅透传占位：v1 schema 的 `tags` 表无 color 列（见任务书「没有的给默认值」）。
pub fn insert_tag(
    book_id: i64,
    group_id: i64,
    name: String,
    color: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_tag_on(conn, book_id, group_id, name, color))
}

/// 连接级 [`insert_tag`]。
fn insert_tag_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
    color: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("标签名不能为空".into()));
    }
    let _ = color; // v1 schema 无 color 列，占位不落库
    let repo = TagRepo::new(conn);
    let sort = repo.list_by_book(book_id)?.len() as i64;
    repo.insert(&Tag {
        book_id,
        group_id: (group_id > 0).then_some(group_id),
        name,
        sort,
        deleted: false,
        ..Default::default()
    })
}

/// 标签改名（`color` 同 [`insert_tag`]，仅占位）。
pub fn update_tag(id: i64, name: String, color: String) -> Result<(), BridgeError> {
    with_conn(|conn| update_tag_on(conn, id, name, color))
}

/// 连接级 [`update_tag`]。
fn update_tag_on(
    conn: &Connection,
    id: i64,
    name: String,
    color: String,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("标签名不能为空".into()));
    }
    let _ = color;
    let repo = TagRepo::new(conn);
    let mut t = repo.get(id)?;
    t.name = name;
    repo.update(&t)
}

/// 软删标签。
pub fn soft_delete_tag(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_tag_on(conn, id))
}

/// 连接级 [`soft_delete_tag`]。
fn soft_delete_tag_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    TagRepo::new(conn).soft_delete(id)
}

/// 取明细挂的标签 id 列表（按 sort、id）。
pub fn list_detail_tags(detail_id: i64) -> Result<Vec<i64>, BridgeError> {
    with_conn(|conn| list_detail_tags_on(conn, detail_id))
}

/// 连接级 [`list_detail_tags`]。
fn list_detail_tags_on(conn: &Connection, detail_id: i64) -> Result<Vec<i64>, StorageError> {
    Ok(TagRepo::new(conn)
        .list_for_detail(detail_id)?
        .into_iter()
        .map(|t| t.id)
        .collect())
}

/// 覆盖式设置明细标签（空列表 = 清空）。
pub fn set_detail_tags(detail_id: i64, tag_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| set_detail_tags_on(conn, detail_id, tag_ids))
}

/// 连接级 [`set_detail_tags`]。
fn set_detail_tags_on(
    conn: &Connection,
    detail_id: i64,
    tag_ids: Vec<i64>,
) -> Result<(), StorageError> {
    TagRepo::new(conn).set_detail_tags(detail_id, &tag_ids)
}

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
    m.name = name;
    m.is_default = is_default;
    repo.update(&m)
}

/// 软删成员。
pub fn soft_delete_member(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_member_on(conn, id))
}

/// 连接级 [`soft_delete_member`]。
fn soft_delete_member_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    MemberRepo::new(conn).soft_delete(id)
}

/// 取明细的成员分摊行。
pub fn list_detail_members(detail_id: i64) -> Result<Vec<MemberShareDto>, BridgeError> {
    with_conn(|conn| list_detail_members_on(conn, detail_id))
}

/// 连接级 [`list_detail_members`]。
fn list_detail_members_on(
    conn: &Connection,
    detail_id: i64,
) -> Result<Vec<MemberShareDto>, StorageError> {
    Ok(MemberRepo::new(conn)
        .list_detail_shares(detail_id)?
        .into_iter()
        .map(|s| MemberShareDto {
            member_id: s.member_id,
            amount_cents: s.amount_cents,
            is_custom: s.is_custom,
        })
        .collect())
}

/// 覆盖式设置明细成员分摊（空列表 = 清空）。
///
/// storage 校验：非空分摊的合计必须等于明细金额（分）。
pub fn set_detail_members(detail_id: i64, shares: Vec<MemberShareDto>) -> Result<(), BridgeError> {
    with_conn(|conn| set_detail_members_on(conn, detail_id, shares))
}

/// 连接级 [`set_detail_members`]。
fn set_detail_members_on(
    conn: &Connection,
    detail_id: i64,
    shares: Vec<MemberShareDto>,
) -> Result<(), StorageError> {
    let rows: Vec<DetailMemberShare> = shares
        .into_iter()
        .map(|s| DetailMemberShare {
            detail_id,
            member_id: s.member_id,
            amount_cents: s.amount_cents,
            is_custom: s.is_custom,
        })
        .collect();
    MemberRepo::new(conn).set_detail_shares(detail_id, &rows)
}

/// 列出账本下未删商家（按 sort、id；组名已解析）。
pub fn list_shops(book_id: i64) -> Result<Vec<ShopDto>, BridgeError> {
    with_conn(|conn| list_shops_on(conn, book_id))
}

/// 连接级 [`list_shops`]。
fn list_shops_on(conn: &Connection, book_id: i64) -> Result<Vec<ShopDto>, StorageError> {
    let repo = ShopRepo::new(conn);
    let groups: HashMap<i64, String> = repo
        .list_groups_by_book(book_id)?
        .into_iter()
        .map(|g| (g.id, g.name))
        .collect();
    Ok(repo
        .list_by_book(book_id)?
        .into_iter()
        .map(|s| ShopDto {
            id: s.id,
            book_id: s.book_id,
            group_id: s.group_id.unwrap_or(0),
            group_name: s
                .group_id
                .and_then(|gid| groups.get(&gid).cloned())
                .unwrap_or_default(),
            name: s.name,
            address: String::new(),
            sort: s.sort,
        })
        .collect())
}

/// 新建商家，返回新 id（账本内同名未删商家直接返回原 id）。
///
/// `address` 当前仅透传占位：v1 schema 的 `shops` 表无 address 列。
pub fn insert_shop(
    book_id: i64,
    group_id: i64,
    name: String,
    address: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_shop_on(conn, book_id, group_id, name, address))
}

/// 连接级 [`insert_shop`]。
fn insert_shop_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
    address: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("商家名不能为空".into()));
    }
    let _ = address; // v1 schema 无 address 列，占位不落库
    let repo = ShopRepo::new(conn);
    let sort = repo.list_by_book(book_id)?.len() as i64;
    repo.insert_unique_by_name(&Shop {
        book_id,
        group_id: (group_id > 0).then_some(group_id),
        name,
        sort,
        deleted: false,
        ..Default::default()
    })
}

/// 商家改名 / 换组（`address` 同 [`insert_shop`]，仅占位）。
pub fn update_shop(
    id: i64,
    group_id: i64,
    name: String,
    address: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| update_shop_on(conn, id, group_id, name, address))
}

/// 连接级 [`update_shop`]。
fn update_shop_on(
    conn: &Connection,
    id: i64,
    group_id: i64,
    name: String,
    address: String,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("商家名不能为空".into()));
    }
    let _ = address;
    let repo = ShopRepo::new(conn);
    let mut s = repo.get(id)?;
    s.name = name;
    s.group_id = (group_id > 0).then_some(group_id);
    repo.update(&s)
}

/// 软删商家。
pub fn soft_delete_shop(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_shop_on(conn, id))
}

/// 连接级 [`soft_delete_shop`]。
fn soft_delete_shop_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    ShopRepo::new(conn).soft_delete(id)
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
    let f = search_filter_of(book_id, keyword, &filter, limit, offset)?;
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
        tag_ids: filter
            .tag_ids
            .iter()
            .copied()
            .filter(|id| *id > 0)
            .collect(),
        member_ids: filter
            .member_ids
            .iter()
            .copied()
            .filter(|id| *id > 0)
            .collect(),
        shop_id: (filter.shop_id > 0).then_some(filter.shop_id),
        currency_id: (filter.currency_id >= 0).then_some(filter.currency_id),
        bx_state,
        has_photo: filter.has_photo,
        has_refund: filter.has_refund,
        has_preferential: filter.has_preferential,
        not_include_only: filter.not_include_only,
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
    // 去空白、去重、校验必须是内置应用 key（RP-22：拒绝永远无效的启用配置）
    let mut keys: Vec<String> = Vec::new();
    for k in disabled_apps {
        let k = k.trim();
        if k.is_empty() || keys.iter().any(|x| x == k) {
            continue;
        }
        if !crate::auto::AUTO_APPS.iter().any(|(key, _)| *key == k) {
            return Err(StorageError::Invalid(format!("未知自动记账应用: {k}")));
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

/// 自动记账应用开关列表（10 个内置应用；`enabled` 为开关当前值）。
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
            now_ms,
            rstar_core::i18n::Lang::from_tag(&lang_tag),
        )?;
        Ok(())
    })
}

/// 丢弃草稿（草稿箱「删除」）。
pub fn auto_discard_draft(draft_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| crate::auto::delete_draft(conn, draft_id))
}

/// 悬浮窗数据（JSON 字符串；JNI 层转 jstring，Java 只渲染）。
pub fn auto_panel_json(draft_id: i64) -> Result<String, BridgeError> {
    with_conn(|conn| crate::auto::panel_json(conn, draft_id))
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
    let dir = std::path::PathBuf::from(dir);
    with_conn(|conn| {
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

/// 恢复备份：校验 → 生成恢复前安全副本 → 同盘临时副本迁移/校验 → 原子替换
/// → 重开并复验；任一失败自动回滚旧库（RP-12）。
///
/// `dirs` 是显式允许的备份目录集合（新目录在前，旧品牌目录只读兼容）；
/// 恢复后 Dart 必须重新拉取所有页面数据（`AppInfo` 为起点）。
pub fn restore_backup(
    dirs: Vec<String>,
    path: String,
    now_ms: i64,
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
    // 安全副本固定写新目录（列表第一个），不写旧品牌只读目录。
    let safety_dir = roots[0].clone();
    let db_path = {
        let g = DB_PATH
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        g.clone()
            .ok_or_else(|| StorageError::Invalid("数据库未打开".into()))?
    };
    let result = {
        let mut guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        rstar_storage::backup::restore_snapshot_with(
            &mut guard,
            &db_path,
            &roots,
            std::path::Path::new(&path),
            &safety_dir,
            now_ms,
            open_db_file,
        )
    };
    result.map_err(BridgeError::from)?;
    with_conn(app_info_of)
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

/// 导入 CSV（写当前账本；异常行跳过）。
pub fn import_csv(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<ImportReportDto, BridgeError> {
    with_conn(|conn| {
        let book_id = current_book_id(conn);
        ensure_rmb_ledger(conn, book_id)?;
        let report = rstar_storage::csvio::import_book_from_path(
            conn,
            book_id,
            utc_offset_ms,
            std::path::Path::new(&path),
            now_ms,
        )?;
        Ok(ImportReportDto {
            total: i64::try_from(report.total).unwrap_or(0),
            imported: i64::try_from(report.imported).unwrap_or(0),
            skipped: i64::try_from(report.skipped).unwrap_or(0),
        })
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

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use rstar_storage::open_memory;
    use rstar_storage::repo::cycle::{PERIOD_MONTH, PERIOD_WEEK};
    use rstar_storage::seed::DEFAULT_ACCOUNT_ID;

    /// 建好 schema + 种子数据的内存库（连接级函数直测，不经全局 CONN）。
    fn seeded() -> Connection {
        let conn = open_memory().unwrap();
        seed::seed_default_data(&conn).unwrap();
        conn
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
            1000,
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
                1000,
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
            1000,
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
                1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
        )
        .unwrap();
        // 模拟旧 DB 行携带的额外标记（编辑不得清空；不动 not_include——它参与余额 SQL）
        conn.execute(
            "UPDATE details SET from_src = 2, bx_state = 1 WHERE id = ?1",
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
            1000,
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
            1000,
        )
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
            1000,
        )
        .unwrap();
        assert_eq!(
            DetailRepo::new(&conn).get(loan).unwrap().detail_type,
            detail_type::BORROW
        );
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
        // 合成一个外币（仅测试数据）
        let usd = CurrencyRepo::new(&conn)
            .insert(&Currency {
                code: "USD".into(),
                name: "美元".into(),
                rate_x1000: 7000,
                ..Default::default()
            })
            .unwrap();
        // 新建非人民币账本必须被拒绝（RP-04 止血）
        assert!(insert_book_on(&conn, "美元账本".into(), 1, usd).is_err());
        // 模拟历史已存在的非人民币账本 → 只读
        let book_id = BookRepo::new(&conn)
            .insert(&Book {
                name: "历史美元账本".into(),
                currency_id: usd,
                month_start: 1,
                ..Default::default()
            })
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
            1000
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
            currency_rate_x1000: 1000,
            tag_ids: None,
            member_shares: None,
            bx_state: None,
            not_include: None,
            paid: None,
            due_date_ms: None,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
            1000,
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
        purge_recycle_on(&conn, RECYCLE_TAB_DETAIL, id).unwrap();
        assert!(list_recycle_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .details
            .is_empty());
        assert!(DetailRepo::new(&conn).get(id).is_err());
        // 未知分档 → Invalid
        assert!(restore_recycle_on(&conn, 99, 1).is_err());
        assert!(purge_recycle_on(&conn, 99, 1).is_err());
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
                1000,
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
            1000,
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
            1000,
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
        assert_eq!(row(total).spent_cents, 1_000);
        assert_eq!(row(total).remaining_cents, 0);
        assert!(!row(total).overspent);
        assert_eq!(row(by_group).spent_cents, 300);
        assert_eq!(row(by_group).name, "餐饮");
        assert_eq!(row(by_cat).spent_cents, 300);
        assert!(!row(by_cat).name.is_empty());
        // 表单缓存：支出一级组 + 二级分类
        assert!(page.groups.iter().any(|g| g.name == "餐饮"));
        assert!(page.categories.iter().any(|c| c.id == cid));
        // 超支判定：限额调低 → overspent = true
        update_budget_on(&conn, total, 0, 500, 0, 0).unwrap();
        let page2 = list_budgets_on(&conn, DEFAULT_BOOK_ID, month_start, 0).unwrap();
        let t2 = page2.rows.iter().find(|r| r.id == total).unwrap();
        assert_eq!(t2.remaining_cents, -500);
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
            1000,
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
            1000,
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
            1000,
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
        // 基准币（人民币）：原币即基准币、无原币小字
        let base = currency_amount_fields(RMB_ID, RMB_ID, 12_345, 1000).unwrap();
        assert_eq!(base.amount_cents, 12_345);
        assert_eq!(base.currency_amount_cents, 0);
        assert_eq!(base.currency_id, RMB_ID);
        assert_eq!(base.currency_rate_x1000, 1000);
        // 外币：100 美分 @ 7.1234 → 712 分（截断）
        let usd = currency_amount_fields(RMB_ID, 3, 100, 7_123).unwrap();
        assert_eq!(usd.amount_cents, 712);
        assert_eq!(usd.currency_amount_cents, 100);
        assert_eq!(usd.currency_id, 3);
        assert_eq!(usd.currency_rate_x1000, 7_123);
        // 汇率缺失/非正 → 1:1 防御
        let fallback = currency_amount_fields(RMB_ID, 3, 500, 0).unwrap();
        assert_eq!(fallback.amount_cents, 500);
        assert_eq!(fallback.currency_rate_x1000, 1000);
        // 溢出 → 报错（不 panic、不饱和）
        assert!(currency_amount_fields(RMB_ID, 3, i64::MAX, i64::MAX).is_err());
        // 入库路径同口径：外币支出落基准金额 + 原币/汇率
        let conn = seeded();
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
            3,
            7_123,
        )
        .unwrap();
        let d = &DetailRepo::new(&conn)
            .list_by_range(DEFAULT_BOOK_ID, 0, now + 1)
            .unwrap()[0];
        assert_eq!(d.amount_cents, 712);
        assert_eq!(d.currency_id, 3);
        assert_eq!(d.currency_amount_cents, Some(100));
        assert_eq!(d.currency_rate_x1000, 7_123);
        // 余额按基准币扣减
        assert_eq!(
            AccountRepo::new(&conn).get(acc).unwrap().balance_cents,
            -712
        );
        // 编辑回人民币 → 原币字段清除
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
            1000,
        )
        .unwrap();
        let d2 = DetailRepo::new(&conn).get(id).unwrap();
        assert_eq!(d2.amount_cents, 900);
        assert_eq!(d2.currency_id, RMB_ID);
        assert_eq!(d2.currency_amount_cents, None);
        assert_eq!(d2.currency_rate_x1000, 1000);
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
            3,
            7_000,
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

    // ---------- WP-22：标签 / 角色 / 商家 / 配置 / 备注历史 / 搜索 ----------

    /// 标签组 → 建标签 → 两笔明细挂标签 → 摘除 → 软删后不可见。
    #[test]
    fn tag_group_crud_and_detail_links() {
        let conn = seeded();
        let groups = list_tag_groups_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert!(!groups.is_empty(), "种子应有「默认分组」");
        let gid = groups[0].id;
        // color 仅占位：v1 schema 无 color 列
        let tag_id =
            insert_tag_on(&conn, DEFAULT_BOOK_ID, gid, " 出差 ".into(), "#f00".into()).unwrap();
        let tags = list_tags_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(tags.len(), 1);
        assert_eq!(tags[0].name, "出差"); // 已 trim
        assert_eq!(tags[0].group_id, gid);
        assert_eq!(tags[0].color, "");
        // 两笔合成明细
        let acc = cash_account(&conn);
        let (g, c) = dining_pair(&conn);
        let now = 1_795_860_000_000;
        let d1 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            100,
            g,
            c,
            acc,
            now,
            String::new(),
            RMB_ID,
            1000,
        )
        .unwrap();
        let d2 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            200,
            g,
            c,
            acc,
            now + 1,
            String::new(),
            RMB_ID,
            1000,
        )
        .unwrap();
        set_detail_tags_on(&conn, d1, vec![tag_id]).unwrap();
        set_detail_tags_on(&conn, d2, vec![tag_id]).unwrap();
        assert_eq!(list_detail_tags_on(&conn, d1).unwrap(), vec![tag_id]);
        assert_eq!(list_detail_tags_on(&conn, d2).unwrap(), vec![tag_id]);
        assert_eq!(get_detail_on(&conn, d2).unwrap().tag_ids, vec![tag_id]);
        // 摘除 d1
        set_detail_tags_on(&conn, d1, vec![]).unwrap();
        assert!(list_detail_tags_on(&conn, d1).unwrap().is_empty());
        assert_eq!(list_detail_tags_on(&conn, d2).unwrap(), vec![tag_id]);
        // 软删标签：列表与明细关联都不再可见
        soft_delete_tag_on(&conn, tag_id).unwrap();
        assert!(list_tags_on(&conn, DEFAULT_BOOK_ID).unwrap().is_empty());
        assert!(list_detail_tags_on(&conn, d2).unwrap().is_empty());
    }

    /// 默认角色唯一；分摊覆盖写；合计必须等于明细金额。
    #[test]
    fn member_default_unique_and_shares_cover_write() {
        let conn = seeded();
        let before = list_members_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(before.iter().filter(|m| m.is_default).count(), 1);
        let new_id = insert_member_on(&conn, DEFAULT_BOOK_ID, "管家".into(), true).unwrap();
        let after = list_members_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(after.len(), before.len() + 1);
        assert_eq!(after.iter().filter(|m| m.is_default).count(), 1);
        assert_eq!(after.iter().find(|m| m.is_default).unwrap().id, new_id);
        // 合成明细金额 1000 分
        let acc = cash_account(&conn);
        let (g, c) = dining_pair(&conn);
        let did = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            1_000,
            g,
            c,
            acc,
            1_795_860_000_000,
            String::new(),
            RMB_ID,
            1000,
        )
        .unwrap();
        let shares = vec![
            MemberShareDto {
                member_id: new_id,
                amount_cents: 400,
                is_custom: true,
            },
            MemberShareDto {
                member_id: 1,
                amount_cents: 600,
                is_custom: true,
            },
        ];
        set_detail_members_on(&conn, did, shares).unwrap();
        let got = list_detail_members_on(&conn, did).unwrap();
        assert_eq!(got.len(), 2);
        assert_eq!(got.iter().map(|s| s.amount_cents).sum::<i64>(), 1_000);
        assert_eq!(
            get_detail_on(&conn, did).unwrap().member_ids,
            vec![1, new_id]
        );
        // 覆盖写：单行全额
        set_detail_members_on(
            &conn,
            did,
            vec![MemberShareDto {
                member_id: new_id,
                amount_cents: 1_000,
                is_custom: false,
            }],
        )
        .unwrap();
        let got = list_detail_members_on(&conn, did).unwrap();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].member_id, new_id);
        // 合计不符 → storage 拒绝，且旧分摊保持不变
        assert!(set_detail_members_on(
            &conn,
            did,
            vec![MemberShareDto {
                member_id: new_id,
                amount_cents: 999,
                is_custom: true,
            }],
        )
        .is_err());
        assert_eq!(
            list_detail_members_on(&conn, did).unwrap()[0].amount_cents,
            1_000
        );
        // 软删
        soft_delete_member_on(&conn, new_id).unwrap();
        assert!(!list_members_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .iter()
            .any(|m| m.id == new_id));
    }

    /// 商家按名查重：重复插入不产生第二行。
    #[test]
    fn shop_insert_is_deduped_by_name() {
        let conn = seeded();
        let groups = ShopRepo::new(&conn)
            .list_groups_by_book(DEFAULT_BOOK_ID)
            .unwrap();
        let gid = groups[0].id;
        let a = insert_shop_on(
            &conn,
            DEFAULT_BOOK_ID,
            gid,
            " 星巴克 ".into(),
            "地址A".into(),
        )
        .unwrap();
        let b =
            insert_shop_on(&conn, DEFAULT_BOOK_ID, gid, "星巴克".into(), "地址B".into()).unwrap();
        assert_eq!(a, b);
        let shops = list_shops_on(&conn, DEFAULT_BOOK_ID).unwrap();
        assert_eq!(shops.len(), 1);
        assert_eq!(shops[0].name, "星巴克");
        assert_eq!(shops[0].group_id, gid);
        assert_eq!(shops[0].group_name, groups[0].name);
        assert_eq!(shops[0].address, ""); // v1 schema 无 address 列
                                          // 改名/换组与软删
        let id = insert_shop_on(&conn, DEFAULT_BOOK_ID, gid, "全家".into(), String::new()).unwrap();
        update_shop_on(&conn, id, 0, "全家便利店".into(), String::new()).unwrap();
        let updated = list_shops_on(&conn, DEFAULT_BOOK_ID)
            .unwrap()
            .into_iter()
            .find(|s| s.id == id)
            .unwrap();
        assert_eq!(updated.name, "全家便利店");
        assert_eq!(updated.group_id, 0);
        assert_eq!(updated.group_name, "");
        soft_delete_shop_on(&conn, id).unwrap();
        assert_eq!(list_shops_on(&conn, DEFAULT_BOOK_ID).unwrap().len(), 1);
    }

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
            let file_conn = rstar_storage::open(&path).unwrap();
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
        assert_eq!(auto_apps_on(&conn).unwrap().len(), 10);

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
                1000,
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

    /// 搜索：金额表达式 / 分类名 / 标签名 / 日期区间 / 分页 / 金额排序。
    #[test]
    fn search_keyword_amount_category_tag_date_and_paging() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        let cat_name = CategoryRepo::new(&conn).get_category(cid).unwrap().name;
        let tag = insert_tag_on(&conn, DEFAULT_BOOK_ID, 0, "出差".into(), String::new()).unwrap();
        let t = 1_795_860_000_000;
        let d1 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            15_000,
            gid,
            cid,
            acc,
            t,
            "超市购物".into(),
            RMB_ID,
            1000,
        )
        .unwrap();
        let d2 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            8_850,
            gid,
            cid,
            acc,
            t + 1_000,
            "咖啡".into(),
            RMB_ID,
            1000,
        )
        .unwrap();
        let d3 = create_expense_on(
            &conn,
            DEFAULT_BOOK_ID,
            5_000,
            gid,
            cid,
            acc,
            t + 2_000,
            "公交".into(),
            RMB_ID,
            1000,
        )
        .unwrap();
        set_detail_tags_on(&conn, d1, vec![tag]).unwrap();
        let empty = SearchFilterDto::default();
        // >100 元 → 仅 d1（15000 分）
        let hit =
            search_details_on(&conn, DEFAULT_BOOK_ID, ">100".into(), empty.clone(), 20, 0).unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].id, d1);
        // =88.5 元 → 仅 d2
        let hit = search_details_on(&conn, DEFAULT_BOOK_ID, "=88.5".into(), empty.clone(), 20, 0)
            .unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].amount_cents, 8_850);
        // 分类名 → 三笔
        let hit = search_details_on(
            &conn,
            DEFAULT_BOOK_ID,
            cat_name.clone(),
            empty.clone(),
            20,
            0,
        )
        .unwrap();
        assert_eq!(hit.len(), 3);
        // 标签名 → 仅 d1
        let hit =
            search_details_on(&conn, DEFAULT_BOOK_ID, "出差".into(), empty.clone(), 20, 0).unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].id, d1);
        // 日期区间 [t, t+1001)：时间倒序 → d2, d1
        let ranged = SearchFilterDto {
            start_ms: t,
            end_ms: t + 1_001,
            ..empty.clone()
        };
        let hit = search_details_on(&conn, DEFAULT_BOOK_ID, String::new(), ranged, 20, 0).unwrap();
        assert_eq!(hit.iter().map(|d| d.id).collect::<Vec<_>>(), vec![d2, d1]);
        // 分页：limit 1 offset 1（时间倒序，中间一条）→ d2
        let page =
            search_details_on(&conn, DEFAULT_BOOK_ID, String::new(), empty.clone(), 1, 1).unwrap();
        assert_eq!(page.len(), 1);
        assert_eq!(page[0].id, d2);
        // 金额升序 → 5000, 8850, 15000
        let sorted = SearchFilterDto {
            sort_by_amount: 1,
            ..empty
        };
        let hit = search_details_on(&conn, DEFAULT_BOOK_ID, String::new(), sorted, 20, 0).unwrap();
        assert_eq!(
            hit.iter().map(|d| d.amount_cents).collect::<Vec<_>>(),
            vec![5_000, 8_850, 15_000]
        );
        let _ = d3;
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
                    1000,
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
                    1000,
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
            currency_rate_x1000: 1000,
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
    fn save_detail_full_rolls_back_on_tag_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        conn.execute("INSERT INTO tags(book_id, name) VALUES (1, 't')", [])
            .unwrap();
        let tag_id = conn.last_insert_rowid();
        conn.execute_batch(
            "CREATE TRIGGER fail_tags BEFORE INSERT ON detail_tags
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let before = detail_count(&conn);
        let mut input = save_input(acc, gid, cid);
        input.tag_ids = Some(vec![tag_id]);
        assert!(save_detail_full_on(&conn, input).is_err());
        assert_eq!(detail_count(&conn), before, "标签失败必须回滚明细");
    }

    #[test]
    fn save_detail_full_rolls_back_on_member_failure() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        conn.execute("INSERT INTO members(book_id, name) VALUES (1, 'm')", [])
            .unwrap();
        let member_id = conn.last_insert_rowid();
        conn.execute_batch(
            "CREATE TRIGGER fail_members BEFORE INSERT ON detail_members
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let before = detail_count(&conn);
        let mut input = save_input(acc, gid, cid);
        input.member_shares = Some(vec![MemberShareDto {
            member_id,
            amount_cents: 1_000,
            is_custom: false,
        }]);
        assert!(save_detail_full_on(&conn, input).is_err());
        assert_eq!(detail_count(&conn), before, "成员失败必须回滚明细");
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
    fn save_detail_edit_resyncs_single_member_share() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        conn.execute("INSERT INTO members(book_id, name) VALUES (1, 'm')", [])
            .unwrap();
        let member_id = conn.last_insert_rowid();
        let tag_id =
            insert_tag_on(&conn, DEFAULT_BOOK_ID, 0, "出差".into(), String::new()).unwrap();
        let mut create = save_input(acc, gid, cid);
        create.tag_ids = Some(vec![tag_id]);
        create.member_shares = Some(vec![MemberShareDto {
            member_id,
            amount_cents: 1_000,
            is_custom: false,
        }]);
        let id = save_detail_full_on(&conn, create).unwrap();
        // 标签与分摊都在统一事务内写入（关系仓储不得自己再 BEGIN）
        assert_eq!(list_detail_tags_on(&conn, id).unwrap(), vec![tag_id]);
        // 编辑金额但不传分摊：单人分摊必须跟随新金额，否则合计校验会失败
        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.amount_cents = 2_500;
        save_detail_full_on(&conn, edit).unwrap();
        assert_eq!(DetailRepo::new(&conn).get(id).unwrap().amount_cents, 2_500);
        let shares = list_detail_members_on(&conn, id).unwrap();
        assert_eq!(shares.len(), 1);
        assert_eq!(shares[0].member_id, member_id);
        assert_eq!(shares[0].amount_cents, 2_500);
        assert_eq!(list_detail_tags_on(&conn, id).unwrap(), vec![tag_id]);
    }

    #[test]
    fn save_detail_edit_rejects_amount_change_with_multiple_shares() {
        let conn = seeded();
        let acc = cash_account(&conn);
        let (gid, cid) = dining_pair(&conn);
        conn.execute_batch(
            "INSERT INTO members(book_id, name) VALUES (1, 'a');
             INSERT INTO members(book_id, name) VALUES (1, 'b');",
        )
        .unwrap();
        let mids: Vec<i64> = conn
            .prepare("SELECT id FROM members ORDER BY id")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        let mut create = save_input(acc, gid, cid);
        create.member_shares = Some(vec![
            MemberShareDto {
                member_id: mids[0],
                amount_cents: 400,
                is_custom: true,
            },
            MemberShareDto {
                member_id: mids[1],
                amount_cents: 600,
                is_custom: true,
            },
        ]);
        let id = save_detail_full_on(&conn, create).unwrap();
        // 多人分摊无法推断重新切分：金额变化必须拒绝，且不得留下半更新
        let mut edit = save_input(acc, gid, cid);
        edit.edit_id = id;
        edit.amount_cents = 2_000;
        let err = save_detail_full_on(&conn, edit).unwrap_err();
        assert!(matches!(err, StorageError::Invalid(_)));
        assert_eq!(DetailRepo::new(&conn).get(id).unwrap().amount_cents, 1_000);
        let shares = list_detail_members_on(&conn, id).unwrap();
        assert_eq!(
            shares.iter().map(|s| s.amount_cents).collect::<Vec<_>>(),
            vec![400, 600]
        );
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
        BookRepo::new(&conn).purge(DEFAULT_BOOK_ID).unwrap();
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM books WHERE id = 1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0);
        let mut stmt = conn.prepare("PRAGMA foreign_key_check").unwrap();
        let bad = stmt.query_map([], |_| Ok(())).unwrap().count();
        assert_eq!(bad, 0, "purge 后不得有悬空外键");
    }

    // ---- RP-22：自动配置原子写入与校验 ----

    #[test]
    fn set_auto_settings_is_atomic_and_rejects_unknown_app() {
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
        // 未知应用 key 直接拒绝
        conn.execute_batch("DROP TRIGGER fail_mode;").unwrap();
        let bad = set_auto_settings_on(
            &conn,
            true,
            true,
            DEFAULT_BOOK_ID,
            0,
            &["not_an_app".to_string()],
            false,
        );
        assert!(bad.is_err());
        assert_eq!(
            get_config_on(&conn, crate::auto::CONFIG_AUTO_ENABLED.to_string()).unwrap(),
            "0"
        );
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
}
