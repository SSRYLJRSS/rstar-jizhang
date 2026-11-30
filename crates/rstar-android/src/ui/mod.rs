//! WP-05 UI：应用主体 + 屏幕调度（egui 内自实现导航栈，无第三方 router）。
//!
//! eframe 0.37 的 [`eframe::App`] 为 `fn ui(&mut self, ui, frame)` 形态（ADR-0012）。
//! 页面数据进入时统一从 [`rstar_storage`] 加载，UI 层不直接写 SQL。

pub mod accounts;
pub mod books;
pub mod budgets;
pub mod categories;
pub mod charts;
pub mod create;
pub mod cycles;
pub mod env;
pub mod font;
pub mod home;
pub mod list;
pub mod nav;
pub mod recycle;
pub mod reimburse;

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::{strings, Msg, Strings};
use rstar_core::source::MANUAL;
use rstar_storage::repo::account::AccountRepo;
use rstar_storage::repo::book::BookRepo;
use rstar_storage::repo::category::CategoryRepo;
use rstar_storage::repo::currency::CurrencyRepo;
use rstar_storage::repo::detail::{Detail, DetailRepo, MonthSummary};
use rstar_storage::seed::{DEFAULT_BOOK_ID, RMB_ID};
use rstar_storage::timeutil::{
    billing_month_start_ms, civil_from_days, next_billing_month_start_ms, DAY_MS,
};
use rusqlite::Connection;

use crate::amount::format_cents;
use crate::timefmt::{now_utc_ms, LocalFields};

use create::{CreatePage, EntryKind};
use nav::{Nav, Screen};

/// 应用主体：持有 SQLite 连接与各页面状态。
pub struct RstarApp {
    /// 运行环境（语言/时区偏移/安全区）
    pub env: env::UiEnv,
    /// 数据库连接（文件库或预览内存库）
    conn: Connection,
    /// 当前账本 id（M3 固定默认账本，多账本 WP-10）
    book_id: i64,
    /// 账本名（首页标题）
    book_name: String,
    /// 账本主币种 id
    book_currency_id: i64,
    /// 账单月起算日 1..31
    month_start: u32,
    /// 屏幕栈
    nav: Nav,
    /// 首页数据
    home: home::HomeData,
    /// 记一笔页状态
    create: CreatePage,
    /// 月视图明细列表数据（WP-06）
    list: list::ListData,
    /// 账户管理页状态（WP-07）
    accounts: accounts::AccountsPage,
    /// 分类管理页状态（WP-07）
    categories: categories::CategoriesPage,
    /// 账本/币种管理页状态（WP-07）
    books: books::BooksPage,
    /// 统计图表页状态（WP-08）
    charts: charts::ChartPage,
    /// 回收站页状态（WP-10a）
    recycle: recycle::RecyclePage,
    /// 预算页状态（WP-10b）
    budgets: budgets::BudgetsPage,
    /// 周期账单页状态（WP-10b）
    cycles: cycles::CyclesPage,
    /// 报销页状态（WP-10c）
    reimburse: reimburse::ReimbursePage,
    /// 主题偏好（WP-10a：默认跟随系统深浅色，账本页可覆盖；重启后回落跟随系统）
    theme_pref: env::ThemePref,
    /// 上一次应用到 egui 的主题（None = 尚未应用；变化时才调 set_theme 防重复刷新）
    applied_dark: Option<bool>,
    /// 待编辑明细 id（WP-06 编辑流：列表行点击暂存，进记账页时消费回填）
    edit_target: Option<i64>,
    /// 上一次渲染的屏幕（变化时重新加载页面数据）
    last_screen: Option<Screen>,
    /// 安卓 App 句柄（仅安卓构建；用于每帧刷新系统栏安全区 insets）
    #[cfg(target_os = "android")]
    android_app: Option<android_activity::AndroidApp>,
}

impl RstarApp {
    /// 构造：写入建账种子（幂等）并加载默认账本信息。
    ///
    /// 存储异常时记录日志并用默认值兜底（UI 仍可浏览，保存会再次报错）。
    pub fn new(conn: Connection, env: env::UiEnv) -> Self {
        if let Err(e) = rstar_storage::seed::seed_default_data(&conn) {
            log::error!("建账种子写入失败: {e}");
        }
        // 周期账单启动补跑（WP-10b）：到期即生成（from=CYCLE=3，同一 next_time 幂等，
        // 不重生成）。失败仅记日志，不阻断 UI 启动。与原 App 差异（AlarmManager 定时）
        // 见 storage/repo/cycle.rs 注释。
        match rstar_storage::repo::cycle::run_due_cycles(&conn, now_utc_ms()) {
            Ok(r) if r.generated > 0 || r.skipped_import > 0 => {
                log::info!(
                    "周期账单启动补跑: 生成 {} 笔, 跳过导入历史 {} 条",
                    r.generated,
                    r.skipped_import
                );
            }
            Ok(_) => {}
            Err(e) => log::error!("周期账单启动补跑失败: {e}"),
        }
        let book = BookRepo::new(&conn)
            .get(DEFAULT_BOOK_ID)
            .map(|b| (b.name, b.month_start.max(1) as u32, b.currency_id));
        let (book_name, month_start, book_currency_id) = match book {
            Ok(v) => v,
            Err(e) => {
                log::error!("默认账本加载失败: {e}");
                (crate::APP_NAME.to_string(), 1, 0)
            }
        };
        Self {
            create: CreatePage::new(now_utc_ms(), env.utc_offset_ms),
            env,
            conn,
            book_id: DEFAULT_BOOK_ID,
            book_name,
            book_currency_id,
            month_start,
            nav: Nav::new(),
            home: home::HomeData::default(),
            list: list::ListData::default(),
            accounts: accounts::AccountsPage::default(),
            categories: categories::CategoriesPage::default(),
            books: books::BooksPage::default(),
            charts: charts::ChartPage::default(),
            recycle: recycle::RecyclePage::default(),
            budgets: budgets::BudgetsPage::default(),
            cycles: cycles::CyclesPage::default(),
            reimburse: reimburse::ReimbursePage::default(),
            theme_pref: env::ThemePref::default(),
            applied_dark: None,
            edit_target: None,
            last_screen: None,
            #[cfg(target_os = "android")]
            android_app: None,
        }
    }

    /// 安卓构建：注册 AndroidApp 句柄（android_main 中调用一次）。
    #[cfg(target_os = "android")]
    pub fn set_android_app(&mut self, app: android_activity::AndroidApp) {
        self.android_app = Some(app);
    }

    fn strings(&self) -> &'static Strings {
        strings(self.env.lang)
    }

    fn on_enter(&mut self, screen: Screen) {
        match screen {
            Screen::Home => self.reload_home(),
            Screen::List => self.reload_list(),
            Screen::Create => {
                self.reload_create_lists();
                // 编辑流（WP-06）：有待编辑明细时按其类型加载缓存并回填；否则清编辑态
                if let Some(id) = self.edit_target.take() {
                    self.load_edit_target(id);
                } else {
                    self.create.editing_id = None;
                }
            }
            // 管理页（WP-07）：进入时统一经 repo 加载
            Screen::Accounts => self.reload_accounts(),
            Screen::Categories => self.reload_categories(),
            Screen::Books => self.reload_books(),
            // 统计图表（WP-08）：进入时按当前档位窗口重载聚合
            Screen::Charts => self.reload_charts(),
            // 回收站（WP-10a）：进入时经 repo 加载四类软删数据
            Screen::Recycle => self.reload_recycle(),
            // 预算 / 周期账单（WP-10b）：进入时经 repo 加载
            Screen::Budgets => self.reload_budgets(),
            Screen::Cycles => self.reload_cycles(),
            // 报销（WP-10c）：待报销支出列表 + 合计
            Screen::Reimburse => self.reload_reimburse(),
        }
    }

    /// 首页汇总：今日（本地日窗口）+ 本账单月。
    fn reload_home(&mut self) {
        let now = now_utc_ms();
        let RstarApp {
            conn,
            book_id,
            month_start,
            env,
            home,
            ..
        } = self;
        // 周期账单进首页补跑（WP-10b）：启动 + 每次回首页各一次；
        // 幂等（同一 next_time 不重生成），失败仅记日志。
        match rstar_storage::repo::cycle::run_due_cycles(conn, now) {
            Ok(r) if r.generated > 0 => {
                log::info!(
                    "周期账单进首页补跑: 生成 {} 笔, 跳过导入历史 {} 条",
                    r.generated,
                    r.skipped_import
                );
            }
            Ok(_) => {}
            Err(e) => log::error!("周期账单进首页补跑失败: {e}"),
        }
        let repo = DetailRepo::new(conn);
        // 今日窗口 = 本地日的 0 点起 24 小时
        let f = LocalFields::from_utc_ms(now, env.utc_offset_ms);
        let day_start = LocalFields {
            year: f.year,
            month: f.month,
            day: f.day,
            hour: 0,
            minute: 0,
        }
        .to_utc_ms(env.utc_offset_ms);
        match (
            repo.month_summary(*book_id, day_start, day_start + DAY_MS),
            repo.month_summary(
                *book_id,
                billing_month_start_ms(now, *month_start),
                next_billing_month_start_ms(now, *month_start),
            ),
        ) {
            (Ok(today), Ok(month)) => {
                home.today_expense = today.expense_cents;
                home.today_income = today.income_cents;
                home.month_expense = month.expense_cents;
                home.month_income = month.income_cents;
                home.month_transfer = month.transfer_cents;
            }
            (e, m) => {
                log::error!("首页汇总查询失败: today={e:?} month={m:?}");
            }
        }
    }

    /// 记一笔页缓存：分类（两级）与账户列表；并维护默认选中项。
    fn reload_create_lists(&mut self) {
        let RstarApp {
            conn,
            book_id,
            book_currency_id,
            create,
            ..
        } = self;
        let want = create.storage_type();
        let c_repo = CategoryRepo::new(conn);
        let a_repo = AccountRepo::new(conn);
        match (
            c_repo.list_groups(*book_id, want),
            c_repo.list_categories_by_book(*book_id, want),
            a_repo.list_by_book(*book_id),
        ) {
            (Ok(groups), Ok(cats), Ok(accounts)) => {
                create.groups = groups;
                create.cats = cats;
                create.accounts = accounts;
            }
            (g, c, a) => {
                log::error!("记账页分类/账户加载失败: groups={g:?} cats={c:?} accounts={a:?}");
            }
        }
        // 默认选中：第一个一级分类 + 其第一个二级分类
        create.selected_group = Some(create.groups.first().map_or(0, |g| g.id));
        create.selected_category = create.visible_categories().first().map(|c| c.id);
        // 默认账户：列表第一个（现金）；保持原选择若仍有效
        let valid_ids: Vec<i64> = create.accounts.iter().map(|a| a.id).collect();
        if !create.account_id.is_some_and(|id| valid_ids.contains(&id)) {
            create.account_id = create.accounts.first().map(|a| a.id);
        }
        // 币种缓存（WP-10c）：金额旁 chips；默认/失效（币种被删）回落到当前账本币种，
        // 其余场景保持用户已选币种（切类型 Tab 重载不丢选择）
        match CurrencyRepo::new(conn).list_all() {
            Ok(v) => create.currencies = v,
            Err(e) => {
                log::error!("记账页币种加载失败: {e}");
                create.currencies.clear();
            }
        }
        create.book_currency_id = *book_currency_id;
        if !create
            .currencies
            .iter()
            .any(|c| c.id == create.selected_currency)
        {
            create.selected_currency = *book_currency_id;
        }
        create.loaded_kind = Some(create.kind);
    }

    /// 月视图明细列表：当前浏览账单月窗口，取整月后在 Rust 内按本地日分组（时间倒序）。
    fn reload_list(&mut self) {
        let now = now_utc_ms();
        let RstarApp {
            conn,
            book_id,
            month_start,
            env,
            list,
            ..
        } = self;
        let repo = DetailRepo::new(conn);
        // 月窗口：未初始化时取含 today 的账单月（账单月起算日 month_start 可能非 1）
        let start = match list.view_month_start {
            Some(v) => v,
            None => billing_month_start_ms(now, *month_start),
        };
        let end = next_billing_month_start_ms(start, *month_start);
        // 月标题：窗口起点所在年月（窗口按 UTC 日划定，与聚合口径一致）
        let (y, m, _) = civil_from_days(start.div_euclid(DAY_MS));
        list.title = format!("{y}-{m:02}");
        list.confirm_delete_id = None;
        // 月合计卡
        match repo.month_summary(*book_id, start, end) {
            Ok(sum) => list.summary = sum,
            Err(e) => {
                log::error!("月合计查询失败: {e}");
                list.summary = MonthSummary::default();
            }
        }
        // 整月明细（时间倒序）
        let details = match repo.list_by_range(*book_id, start, end) {
            Ok(v) => v,
            Err(e) => {
                log::error!("明细列表查询失败: {e}");
                list.days.clear();
                return;
            }
        };
        let s = strings(env.lang);
        // 名称解析：账户 id → 名称（懒加载）
        let mut account_names: std::collections::HashMap<i64, String> = Default::default();
        if let Ok(accounts) = AccountRepo::new(conn).list_by_book(*book_id) {
            for a in accounts {
                account_names.insert(a.id, a.name);
            }
        }
        // 币种代码（WP-10c 原币小字用；加载失败只影响小字显示，不影响列表）
        let mut currency_codes: std::collections::HashMap<i64, String> = Default::default();
        if let Ok(currencies) = CurrencyRepo::new(conn).list_all() {
            for c in currencies {
                currency_codes.insert(c.id, c.code);
            }
        }
        let c_repo = CategoryRepo::new(conn);
        let mut cat_names: std::collections::HashMap<i64, String> = Default::default();
        // 按本地日分组（输入时间倒序 → 分组段也倒序）；日合计只累计支出/收入
        let mut days: Vec<list::DayGroup> = Vec::with_capacity(details.len() / 4 + 1);
        for d in details {
            let cents = d.amount_cents;
            let dtype = d.detail_type;
            let f = LocalFields::from_utc_ms(d.time_ms, env.utc_offset_ms);
            // 账户列：转账行拼「→转入账户名」
            let account = d
                .account_id
                .and_then(|id| account_names.get(&id).cloned())
                .unwrap_or_else(|| "-".to_string());
            let account_text = if dtype == detail_type::TRANSFER {
                match d.target_account_id.and_then(|id| account_names.get(&id)) {
                    Some(t) => format!("{account} →{t}"),
                    None => account,
                }
            } else {
                account
            };
            let category = match d.category_id {
                Some(id) => {
                    let name = if let Some(n) = cat_names.get(&id) {
                        Some(n.clone())
                    } else {
                        c_repo.get_category(id).ok().map(|c| {
                            cat_names.insert(id, c.name.clone());
                            c.name
                        })
                    };
                    name.unwrap_or_else(|| s.uncategorized.to_string())
                }
                None => s.uncategorized.to_string(),
            };
            // 金额方向符号：借贷按二级分类名映射（WP-10c，与 recalc_balance 同口径），
            // 其余类型沿用固定符号
            let prefix = if dtype == detail_type::BORROW {
                list::borrow_sign(&category)
            } else {
                list::amount_prefix(dtype)
            };
            // 原币小字（WP-10c）：`($1.80)`；基准币行 currency_amount 为 None → 空串
            let currency_note = match d.currency_amount_cents {
                Some(orig) => format!(
                    "({}{})",
                    currency_codes
                        .get(&d.currency_id)
                        .cloned()
                        .unwrap_or_default(),
                    format_cents(orig)
                ),
                None => String::new(),
            };
            let row = list::ListRow {
                id: d.id,
                time: list::local_hhmm(d.time_ms, env.utc_offset_ms),
                type_name: list::type_label(dtype, s).to_string(),
                category,
                account: account_text,
                amount: format!("{}{}", prefix, format_cents(cents)),
                currency_note,
                remark: d.remark.unwrap_or_default(),
                editable: list::editable_type(dtype),
                // 报销按钮只挂支出行（WP-10c）
                bx_state: if dtype == detail_type::EXPENSE {
                    Some(d.bx_state)
                } else {
                    None
                },
            };
            // 归组：与上一段同一天则并入，否则开新组
            let key = (f.year, f.month, f.day);
            if days.last().is_some_and(|g| g.day_key == key) {
                if let Some(g) = days.last_mut() {
                    g.rows.push(row);
                    if dtype == detail_type::EXPENSE {
                        g.expense_cents += cents;
                    }
                    if dtype == detail_type::INCOME {
                        g.income_cents += cents;
                    }
                }
            } else {
                days.push(list::DayGroup {
                    day_key: key,
                    day: format!("{:02}-{:02}", f.month, f.day),
                    weekday: list::weekday_label(list::weekday_index(f.year, f.month, f.day), s)
                        .to_string(),
                    expense_cents: if dtype == detail_type::EXPENSE {
                        cents
                    } else {
                        0
                    },
                    income_cents: if dtype == detail_type::INCOME {
                        cents
                    } else {
                        0
                    },
                    rows: vec![row],
                });
            }
        }
        list.days = days;
    }

    /// 保存当前草稿：编辑态走 `update`（旧值账户也要重算），否则插入明细（from=0 手动）；
    /// 相关账户余额实时重算。
    ///
    /// 币种换算（WP-10c）：金额键盘输入 = 所选币种的原币金额；基准币 = 人民币
    /// （与 csvio 导入/汇率表全局口径一致，见 [`create::currency_amount_fields`]），
    /// 非基准币按 `rate_x1000` 换算入库并记录原币金额，换算溢出报「金额超出上限」。
    /// 借贷（detail_type=BORROW）无独立分支：资金方向由二级分类名决定
    /// （借入/收款 +、借出/还款 −），在 `recalc_balance` 的 SQL 内按分类名实现。
    fn save_draft(&mut self) -> Result<(), Msg> {
        let draft = self.create.build_draft()?;
        let editing_id = self.create.editing_id;
        let now = now_utc_ms();
        let detail_type = draft.detail_type;
        // 币种字段（WP-10c）：(基准币金额, 原币金额, 币种 id, 汇率×1000)
        let (amount_cents, currency_amount_cents, currency_id, currency_rate_x1000) =
            create::currency_amount_fields(
                RMB_ID,
                self.create.selected_currency,
                draft.amount_cents,
                self.create
                    .currencies
                    .iter()
                    .find(|c| c.id == self.create.selected_currency)
                    .map(|c| c.rate_x1000),
            )
            .ok_or(Msg::AmountTooLong)?;
        let RstarApp { conn, book_id, .. } = self;
        let repo = DetailRepo::new(conn);
        let a_repo = AccountRepo::new(conn);
        match editing_id {
            Some(eid) => {
                // 编辑流（WP-06）：先读旧值——余额重算要覆盖旧账户，再全量更新
                let old = repo.get(eid).map_err(|e| {
                    log::error!("编辑明细读取失败 id={eid}: {e}");
                    Msg::SaveFailed
                })?;
                let detail = Detail {
                    id: eid,
                    book_id: *book_id,
                    detail_type,
                    from_src: old.from_src, // 编辑不改变来源（手动/自动/导入保持原样）
                    time_ms: draft.time_ms,
                    amount_cents,
                    currency_id,
                    currency_amount_cents,
                    currency_rate_x1000,
                    group_id: draft.group_id,
                    category_id: draft.category_id,
                    account_id: Some(draft.account_id),
                    target_account_id: draft.target_account_id,
                    remark: draft.remark,
                    last_update_ms: now,
                    ..Default::default()
                };
                repo.update(&detail).map_err(|e| {
                    log::error!("明细更新失败 id={eid}: {e}");
                    Msg::SaveFailed
                })?;
                // 余额重算：旧账户 ∪ 新账户（转账双向；失败仅记日志，不影响保存结果）
                let mut ids: Vec<i64> = Vec::new();
                push_unique(&mut ids, old.account_id);
                push_unique(&mut ids, old.target_account_id);
                push_unique(&mut ids, detail.account_id);
                push_unique(&mut ids, detail.target_account_id);
                for id in ids {
                    if let Err(e) = a_repo.recalc_balance(id) {
                        log::error!("账户余额重算失败 id={id}: {e}");
                    }
                }
            }
            None => {
                let detail = Detail {
                    book_id: *book_id,
                    detail_type,
                    from_src: MANUAL,
                    time_ms: draft.time_ms,
                    amount_cents,
                    currency_id,
                    currency_amount_cents,
                    currency_rate_x1000,
                    group_id: draft.group_id,
                    category_id: draft.category_id,
                    account_id: Some(draft.account_id),
                    target_account_id: draft.target_account_id,
                    remark: draft.remark,
                    last_update_ms: now,
                    ..Default::default()
                };
                repo.insert(&detail).map_err(|e| {
                    log::error!("明细入库失败: {e}");
                    Msg::SaveFailed
                })?;
                // 余额实时重算（转账双向；失败仅记日志，不影响入库结果）
                let a = draft.account_id;
                if let Err(e) = a_repo.recalc_balance(a) {
                    log::error!("账户余额重算失败 id={a}: {e}");
                }
                if let Some(t) = draft.target_account_id {
                    if let Err(e) = a_repo.recalc_balance(t) {
                        log::error!("转入账户余额重算失败 id={t}: {e}");
                    }
                }
            }
        }
        Ok(())
    }

    /// 编辑流（WP-06）：按 id 读明细 → 按其类型加载分类缓存 → 回填记账页。
    ///
    /// 仅支出/收入/转账可编辑；借贷/系统行语义与记账页三类型不同，拦截以避免改坏。
    fn load_edit_target(&mut self, id: i64) {
        let detail = {
            let repo = DetailRepo::new(&self.conn);
            match repo.get(id) {
                Ok(d) => d,
                Err(e) => {
                    log::error!("编辑明细读取失败 id={id}: {e}");
                    self.create.editing_id = None;
                    return;
                }
            }
        };
        match detail.detail_type {
            detail_type::EXPENSE => self.create.kind = EntryKind::Expense,
            detail_type::INCOME => self.create.kind = EntryKind::Income,
            detail_type::TRANSFER => self.create.kind = EntryKind::Transfer,
            other => {
                // 借贷/系统行不进编辑流（WP-10c 借起新增后同样保持只读白名单）
                log::error!("该明细类型不支持编辑 detail_type={other} id={id}");
                self.create.editing_id = None;
                return;
            }
        }
        // 按明细类型重载分类/账户缓存后再回填（回填会设置选中项）
        self.reload_create_lists();
        self.create.prefill(&detail, self.env.utc_offset_ms);
    }

    /// 删除明细（软删）+ 旧账户余额重算 + 刷新列表（WP-06 行内删除，调用方已两击确认）。
    fn delete_detail(&mut self, id: i64) {
        // 先读旧值：软删后无法再取到关联账户
        let old = {
            let repo = DetailRepo::new(&self.conn);
            match repo.get(id) {
                Ok(d) => d,
                Err(e) => {
                    log::error!("删除明细读取失败 id={id}: {e}");
                    return;
                }
            }
        };
        {
            let repo = DetailRepo::new(&self.conn);
            if let Err(e) = repo.soft_delete(id) {
                log::error!("明细软删失败 id={id}: {e}");
                return;
            }
        }
        // 余额重算：旧明细关联的全部账户（转账双向；失败仅记日志）
        let a_repo = AccountRepo::new(&self.conn);
        for acc in [old.account_id, old.target_account_id]
            .into_iter()
            .flatten()
        {
            if let Err(e) = a_repo.recalc_balance(acc) {
                log::error!("账户余额重算失败 id={acc}: {e}");
            }
        }
        self.reload_list();
    }

    /// 报销状态循环切换（WP-10c）：仅支出行，`0无 → 1待 → 2已 → 0无`
    /// （见 [`reimburse::next_bx_state`]）。
    ///
    /// 切换即 `update` 全量回写（先读旧值），**不改余额**——报销只是状态流转，
    /// 不产生新账单；余额 SQL 只看类型/分类/金额/账户，bx_state 不参与。
    /// `is_reimburse`（是否报销单）与 bx_state 相互独立，本功能不改动。
    fn toggle_bx_state(&mut self, id: i64) {
        let mut detail = {
            let repo = DetailRepo::new(&self.conn);
            match repo.get(id) {
                Ok(d) => d,
                Err(e) => {
                    log::error!("报销切换读取明细失败 id={id}: {e}");
                    return;
                }
            }
        };
        if detail.detail_type != detail_type::EXPENSE {
            log::error!(
                "非支出行无报销状态 detail_type={} id={id}",
                detail.detail_type
            );
            return;
        }
        detail.bx_state = reimburse::next_bx_state(detail.bx_state);
        detail.last_update_ms = now_utc_ms();
        if let Err(e) = DetailRepo::new(&self.conn).update(&detail) {
            log::error!("报销状态更新失败 id={id}: {e}");
        }
    }

    /// 首页管理入口（WP-07）：账户 / 分类 / 账本三枚按钮 + 图表入口（WP-08），紧跟在首页主体之后。
    fn manage_entries(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        ui.add_space(6.0);
        if ui.button(format!("☰ {}", s.accounts)).clicked() {
            self.nav.push(Screen::Accounts);
        }
        ui.add_space(4.0);
        if ui.button(format!("☰ {}", s.categories)).clicked() {
            self.nav.push(Screen::Categories);
        }
        ui.add_space(4.0);
        if ui.button(format!("☰ {}", s.books)).clicked() {
            self.nav.push(Screen::Books);
        }
        ui.add_space(4.0);
        if ui.button(format!("📊 {}", s.charts)).clicked() {
            self.nav.push(Screen::Charts);
        }
        ui.add_space(4.0);
        if ui.button(format!("♻ {}", s.recycle)).clicked() {
            self.nav.push(Screen::Recycle);
        }
        ui.add_space(4.0);
        if ui.button(format!("🎯 {}", s.budgets)).clicked() {
            self.nav.push(Screen::Budgets);
        }
        ui.add_space(4.0);
        if ui.button(format!("🔁 {}", s.cycles)).clicked() {
            self.nav.push(Screen::Cycles);
        }
        ui.add_space(4.0);
        // 报销页（WP-10c）：待报销列表 + 合计 + 状态切换
        if ui.button(format!("🧾 {}", s.reimburse)).clicked() {
            self.nav.push(Screen::Reimburse);
        }
    }
}

/// 账户 id 去重收集（余额重算取并集用）。
fn push_unique(v: &mut Vec<i64>, id: Option<i64>) {
    if let Some(id) = id {
        if !v.contains(&id) {
            v.push(id);
        }
    }
}

/// 触控友好的全局样式（M3 简单适配，主题 WP-10）。
pub fn apply_base_style(ctx: &egui::Context) {
    for theme in [egui::Theme::Light, egui::Theme::Dark] {
        ctx.style_mut_of(theme, |style| {
            style.spacing.interact_size = egui::vec2(44.0, 34.0);
            style.spacing.button_padding = egui::vec2(14.0, 9.0);
        });
    }
}

impl eframe::App for RstarApp {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        // 系统栏 insets 在启动时（窗口未挂载）取样恒为 0，挂载后才有真实值；
        // 因此每帧刷新（JNI 查询微秒级；失败保留上次值）。修复内容顶入状态栏/键盘被导航条裁切。
        // WP-10a：系统夜间模式同样每帧刷新（跟随系统深浅色切换）。
        #[cfg(target_os = "android")]
        {
            let app = self.android_app.clone();
            if let Some(app) = app {
                if let Some((top, bottom)) = crate::jni_bridge::system_bar_insets_px(&app) {
                    self.env.inset_top_px = top.max(0);
                    self.env.inset_bottom_px = bottom.max(0);
                }
                if let Some(dark) = crate::jni_bridge::system_night_mode(&app) {
                    self.env.dark = dark;
                }
            }
        }
        // 主题应用（WP-10a）：偏好 × 系统夜间 → egui 双主题；仅变化时 set_theme 防每帧重绘
        let dark = self.theme_pref.is_dark(self.env.dark);
        if self.applied_dark != Some(dark) {
            ui.ctx().set_theme(if dark {
                egui::Theme::Dark
            } else {
                egui::Theme::Light
            });
            self.applied_dark = Some(dark);
        }
        let margin = self.env.inset_margin(ui.ctx());
        let screen = self.nav.top();
        if self.last_screen != Some(screen) {
            self.on_enter(screen);
            self.last_screen = Some(screen);
        }
        egui::CentralPanel::default()
            .frame(egui::Frame::central_panel(ui.style()).inner_margin(margin))
            .show(ui, |ui| {
                let s = self.strings();
                match screen {
                    Screen::Home => {
                        self.show_home(ui);
                        // 管理页入口（WP-07）：账户 / 分类 / 账本
                        self.manage_entries(ui);
                    }
                    Screen::Create => {
                        let action = self.create.show(ui, s);
                        match action {
                            Some(create::Action::Back) => {
                                self.nav.pop();
                            }
                            Some(create::Action::Save) => match self.save_draft() {
                                Ok(()) => {
                                    self.nav.pop();
                                }
                                Err(m) => {
                                    self.create.error = Some(m.tr(self.env.lang).to_string());
                                }
                            },
                            None => {}
                        }
                        // 类型 Tab / ± 切换后重载分类缓存
                        if self.create.loaded_kind != Some(self.create.kind) {
                            self.reload_create_lists();
                        }
                    }
                    Screen::List => self.show_list(ui),
                    Screen::Accounts => self.show_accounts(ui),
                    Screen::Categories => self.show_categories(ui),
                    Screen::Books => self.show_books(ui),
                    Screen::Charts => self.show_charts(ui),
                    Screen::Recycle => self.show_recycle(ui),
                    Screen::Budgets => self.show_budgets(ui),
                    Screen::Cycles => self.show_cycles(ui),
                    Screen::Reimburse => self.show_reimburse(ui),
                }
            });
    }
}
