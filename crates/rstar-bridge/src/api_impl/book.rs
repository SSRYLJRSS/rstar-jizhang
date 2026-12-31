//! `api_impl::book` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;
use crate::fx;
use rstar_core::currency::MAX_RATE_E8;
use rstar_core::currency::MAX_RATE_X1000;
use rstar_core::detail_type;
use rstar_storage::repo::Book;
use rstar_storage::repo::BookRepo;
use rstar_storage::repo::ConfigRepo;
use rstar_storage::repo::Currency;
use rstar_storage::repo::CurrencyRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::seed::DEFAULT_BOOK_ID;
use rstar_storage::seed::RMB_ID;
use rstar_storage::timeutil::billing_month_start_ms;
use rstar_storage::timeutil::next_billing_month_start_ms;
use rstar_storage::timeutil::DAY_MS;
use rstar_storage::StorageError;
use rusqlite::Connection;
use std::collections::HashMap;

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
pub(crate) fn app_info_of_book(conn: &Connection, book: Book) -> Result<AppInfo, StorageError> {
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
pub(crate) fn app_info_of(conn: &Connection) -> Result<AppInfo, StorageError> {
    let id = current_book_id(conn);
    let b = BookRepo::new(conn).get(id)?;
    app_info_of_book(conn, b)
}

/// 首页汇总：今日（本地日 0 点起 24h）+ 本账单月。
///
/// 时间换算全部在 Rust 侧（`timeutil`）：Dart 只传 `now_ms` 与 `utc_offset_ms`；
/// `month_start` 为账单月起算日（来自 [`open_db`] 的 `AppInfo.month_start`）。
/// 连接级 `home_summary`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn home_summary_on(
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
pub(crate) fn home_summary_window(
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
pub(crate) fn home_summary_window_on(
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
pub(crate) fn today_window(now_ms: i64, utc_offset_ms: i64) -> (i64, i64) {
    let day_start = (now_ms + utc_offset_ms).div_euclid(DAY_MS) * DAY_MS - utc_offset_ms;
    (day_start, day_start + DAY_MS)
}

/// 首页「最近明细」：本账单月窗口内未删明细，按时间倒序。
///
/// 复用 `list_by_range`（无新增 SQL）；WP-11 仅首页展示，Rust 侧截断前 50 条
/// （完整月列表属 WP-12 明细页），阈值写死于此并注释，Dart 无需感知。
/// 连接级 `list_recent`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn list_recent_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<Vec<DetailDto>, StorageError> {
    /// 首页「最近明细」展示上限（完整月列表由 WP-12 明细页承载）
    const HOME_RECENT_MAX: usize = 50;
    let details = DetailRepo::new(conn).list_by_range(book_id, start_ms, end_ms)?;
    let hide_system = hide_system_bills(conn);
    let details: Vec<Detail> = details
        .into_iter()
        // 待报销支出挂账不进首页流水（与 day_groups_range_on 同一口径），
        // 确认报销后 bx_state=2 自动出现在账本与首页。
        .filter(|d| {
            !(d.detail_type == detail_type::EXPENSE && d.bx_state == 1)
                && !(hide_system && d.detail_type == detail_type::SYSTEM)
        })
        .take(HOME_RECENT_MAX)
        .collect();
    detail_dtos(conn, &details)
}

/// 账本列表（含当前账本标记；币种代码在 Rust 侧解析）。
pub(crate) fn list_books() -> Result<Vec<BookDto>, BridgeError> {
    with_conn(list_books_on)
}

/// 连接级 [`list_books`]。
pub(crate) fn list_books_on(conn: &Connection) -> Result<Vec<BookDto>, StorageError> {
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
pub(crate) fn switch_book(book_id: i64) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| switch_book_on(conn, book_id))
}

/// 连接级 [`switch_book`]。
pub(crate) fn switch_book_on(conn: &Connection, book_id: i64) -> Result<AppInfo, StorageError> {
    let b = BookRepo::new(conn).get(book_id)?;
    if b.deleted {
        return Err(StorageError::Invalid(format!("账本已删除 id={book_id}")));
    }
    ConfigRepo::new(conn).set_i64(CONFIG_CURRENT_BOOK, book_id)?;
    app_info_of_book(conn, b)
}

/// 新建账本并切换为当前账本（口径同旧 UI `save_book_form` 新建分支：排序接到队尾、
/// 新建后自动切换）。月起算日夹到 1..=31。
pub(crate) fn insert_book(
    name: String,
    month_start: i64,
    currency_id: i64,
) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| insert_book_on(conn, name, month_start, currency_id))
}

/// 连接级 [`insert_book`]。
pub(crate) fn insert_book_on(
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
pub(crate) fn update_book(
    book_id: i64,
    name: String,
    month_start: i64,
) -> Result<AppInfo, BridgeError> {
    with_conn(|conn| update_book_on(conn, book_id, name, month_start))
}

/// 连接级 [`update_book`]。
pub(crate) fn update_book_on(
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
        return Err(fx::fx_err(
            "book_deleted",
            format!("book id={book_id} is deleted"),
        ));
    }
    b.name = name;
    b.month_start = month_start.clamp(1, 31) as i32;
    repo.update(&b)?;
    app_info_of(conn)
}

/// 软删账本（当前账本禁删；调用方 UI 负责两击确认，此处双保险再拦一层）。
pub(crate) fn soft_delete_book(book_id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_book_on(conn, book_id))
}

/// 连接级 [`soft_delete_book`]。
pub(crate) fn soft_delete_book_on(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    if book_id == current_book_id(conn) {
        return Err(StorageError::Invalid("当前账本不可删除".into()));
    }
    BookRepo::new(conn).soft_delete(book_id)
}

/// 设置账本封面图标（空串 = 清除；最长 64 字符）。
pub(crate) fn update_book_icon(book_id: i64, icon: String) -> Result<(), BridgeError> {
    with_conn(|conn| update_book_icon_on(conn, book_id, icon))
}

/// 连接级 [`update_book_icon`]。
pub(crate) fn update_book_icon_on(
    conn: &Connection,
    book_id: i64,
    icon: String,
) -> Result<(), StorageError> {
    let icon = icon.trim();
    if icon.chars().count() > 64 {
        return Err(StorageError::Invalid("图标不能超过 64 字".into()));
    }
    let repo = BookRepo::new(conn);
    let mut b = repo.get(book_id)?;
    if b.deleted {
        return Err(fx::fx_err(
            "book_deleted",
            format!("book id={book_id} is deleted"),
        ));
    }
    b.icon = (!icon.is_empty()).then(|| icon.to_string());
    repo.update(&b)
}

/// 币种列表（含人民币基准币；账本页币种区展示 + rate 手填）。
pub(crate) fn list_currencies() -> Result<Vec<CurrencyDto>, BridgeError> {
    with_conn(list_currencies_on)
}

/// 连接级 [`list_currencies`]。
pub(crate) fn list_currencies_on(conn: &Connection) -> Result<Vec<CurrencyDto>, StorageError> {
    Ok(CurrencyRepo::new(conn)
        .list_all()?
        .into_iter()
        .map(currency_dto_of)
        .collect())
}

/// `Currency` → DTO。
pub(crate) fn currency_dto_of(c: Currency) -> CurrencyDto {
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
/// 连接级 `set_currency_rate`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn set_currency_rate_on(
    conn: &Connection,
    id: i64,
    rate_x1000: i64,
) -> Result<(), StorageError> {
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
pub(crate) fn save_currency(input: CurrencySaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_currency_on(conn, input)).map_err(fx::ensure_fx_error_prefix)
}

/// 连接级 [`save_currency`]。
pub(crate) fn save_currency_on(
    conn: &Connection,
    input: CurrencySaveInput,
) -> Result<i64, StorageError> {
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
        if existing.deleted {
            return Err(fx::fx_err(
                "currency_not_found",
                format!("currency id={} is deleted", input.id),
            ));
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
pub(crate) fn delete_currency(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| delete_currency_on(conn, id))
}

/// 连接级 [`delete_currency`]。
pub(crate) fn delete_currency_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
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
