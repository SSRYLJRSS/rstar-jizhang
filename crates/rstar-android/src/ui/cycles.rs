//! 周期账单页（WP-10b）：`cycles` 表列表 / 新建 / 编辑 / 软删 + 启用开关。
//!
//! - 模板存于 `data_json`（重写版自有 JSON 格式，见 storage cycle.rs）；导入的历史行
//!   data_json 为原 App 混淆 JSON 且 amount_cents=0，解析失败 → 行内标注
//!   「导入历史，需重建」且不可编辑、补跑引擎跳过；
//! - 到期生成不在本页：启动/进首页由 `run_due_cycles` 补跑（storage 引擎，
//!   from=CYCLE=3，同一 next_time 幂等）；
//! - 与原 App 差异：原版靠 DateChangedBroadcastReceiver + AlarmManager 定时触发，
//!   重写版不做定时（P2），仅启动/进首页补跑，见 storage/repo/cycle.rs 注释。
//!
//! 布局红线：`horizontal` 内不嵌 `right_to_left` 子布局。

use eframe::egui;
use rstar_core::i18n::{Msg, Strings};
use rstar_core::{detail_type, BillKind};
use rstar_storage::repo::account::{Account, AccountRepo};
use rstar_storage::repo::category::{Category, CategoryGroup, CategoryRepo};
use rstar_storage::repo::cycle::{
    encode_template, parse_template, Cycle, CycleRepo, CycleTemplate, CYCLE_TYPE_NORMAL, END_NEVER,
    PERIOD_DAY, PERIOD_MONTH, PERIOD_QUARTER, PERIOD_WEEK, PERIOD_YEAR,
};
use rstar_storage::seed::DEFAULT_ACCOUNT_ID;

use crate::amount::format_cents;
use crate::timefmt::{now_utc_ms, LocalFields, TimeEditor};

use super::list::type_label;

/// 元文本 → i64 分（至多 2 位小数；空/非法/负数 → None）。
///
/// 与 storage csvio 的 `parse_amount_cents` 同语义（该函数 pub(crate) 限 storage 内，
/// UI 侧独立实现并单测）；方向由账单类型列决定，文本不接受负号。
pub(super) fn parse_yuan_cents(s: &str) -> Option<i64> {
    let s = s.trim();
    if s.is_empty() {
        return None;
    }
    let (int_part, frac_part) = match s.split_once('.') {
        Some((i, f)) => (i, f),
        None => (s, ""),
    };
    if int_part.is_empty() && frac_part.is_empty() {
        return None;
    }
    if !int_part.is_empty() && !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if frac_part.len() > 2 || !frac_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let whole: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse().ok()?
    };
    let frac: i64 = match frac_part.len() {
        0 => 0,
        1 => frac_part.parse::<i64>().ok()? * 10,
        _ => frac_part.parse().ok()?,
    };
    whole.checked_mul(100)?.checked_add(frac)
}

/// 一行周期账单的展示数据。
#[derive(Debug)]
pub struct CycleRow {
    /// 周期账单记录
    pub cycle: Cycle,
    /// 解析出的模板（None = 导入历史 / 数据不可解析）
    pub template: Option<CycleTemplate>,
}

impl CycleRow {
    /// 是否为导入历史行（模板不可解析或金额缺失；补跑跳过、UI 标注、禁编辑）。
    pub fn imported(&self) -> bool {
        self.template.is_none() || self.cycle.amount_cents <= 0
    }
}

/// 周期账单页状态（进入页面时由 [`super::RstarApp::reload_cycles`] 加载）。
#[derive(Debug, Default)]
pub struct CyclesPage {
    /// 周期账单行（按 sort、id）
    pub rows: Vec<CycleRow>,
    /// 表单用账户缓存
    pub accounts: Vec<Account>,
    /// 表单用一级分类缓存（按当前表单收支类型）
    pub groups: Vec<CategoryGroup>,
    /// 表单用二级分类缓存（按当前表单收支类型）
    pub categories: Vec<Category>,
    /// 表单缓存对应的收支类型（类型切换后重载分类）
    pub loaded_kind: Option<BillKind>,
    /// 内嵌新建/编辑表单
    pub form: CycleForm,
    /// 等待二次确认软删的周期 id
    pub confirm_delete_id: Option<i64>,
}

/// 新建/编辑周期账单表单。
///
/// 手写 [`Default`]：[`BillKind`] 与 [`TimeEditor`] 无 Default 实现
/// （前者需固定支出档，后者需时间上下文构造）；编辑器占位值在使用前必经
/// [`CycleForm::open_new`] / [`CycleForm::open_edit`] 重置。
#[derive(Debug)]
pub struct CycleForm {
    /// 是否展开
    pub open: bool,
    /// 正在编辑的周期 id；None = 新建
    pub editing_id: Option<i64>,
    /// 名称（模板内，列表显示名）
    pub name: String,
    /// 收支类型（本包支持支出/收入；转账需对方账户，周期不做）
    pub kind: BillKind,
    /// 金额文本（元）
    pub amount_text: String,
    /// 周期单位（storage cycle.rs 的 PERIOD_* 常量）
    pub period: i32,
    /// 选中的一级分类 id（0 = 未分类）
    pub group_sel: i64,
    /// 选中的二级分类 id（0 = 未分类）
    pub category_sel: i64,
    /// 选中账户 id
    pub account_sel: i64,
    /// 备注（生成账单的备注）
    pub remark: String,
    /// 首次执行时间编辑器（默认当前日 0 点，对齐原 App startTime 取当日）
    pub editor: TimeEditor,
    /// 校验/保存失败提示（已本地化）
    pub error: Option<String>,
}

impl Default for CycleForm {
    fn default() -> Self {
        // 时间编辑器默认纪元 0 点占位：真正使用前必经 open_new/open_edit 重置
        Self {
            open: false,
            editing_id: None,
            name: String::new(),
            kind: BillKind::Expense,
            amount_text: String::new(),
            period: PERIOD_MONTH,
            group_sel: 0,
            category_sel: 0,
            account_sel: 0,
            remark: String::new(),
            editor: TimeEditor::new(0, 0),
            error: None,
        }
    }
}

impl CycleForm {
    /// 重置为「新建」态：首次执行 = 今日本地 0 点。
    fn open_new(&mut self, now_ms: i64, offset_ms: i64, default_account: i64) {
        *self = Self {
            open: true,
            kind: BillKind::Expense,
            period: PERIOD_MONTH,
            account_sel: default_account,
            editor: day_floor_editor(now_ms, offset_ms),
            ..Self::default()
        };
    }

    /// 重置为「编辑」态（回填模板 + 列；导入历史行不可达此处）。
    fn open_edit(&mut self, row: &CycleRow, offset_ms: i64) {
        let c = &row.cycle;
        let t = row.template.clone().unwrap_or_default();
        self.open = true;
        self.editing_id = Some(c.id);
        self.name = t.name;
        self.kind = match c.detail_type {
            detail_type::INCOME => BillKind::Income,
            _ => BillKind::Expense,
        };
        self.amount_text = format_cents(c.amount_cents);
        self.period = t.period;
        self.group_sel = t.group_id.unwrap_or(0);
        self.category_sel = t.category_id.unwrap_or(0);
        self.account_sel = c.account_id.unwrap_or(0);
        self.remark = t.remark.unwrap_or_default();
        self.editor = day_floor_editor(c.next_create_ms.unwrap_or(now_utc_ms()), offset_ms);
        self.error = None;
    }
}

/// 以「本地日 0 点」初始化时间编辑器（对齐原 App startTime 落到当日）。
fn day_floor_editor(now_ms: i64, offset_ms: i64) -> TimeEditor {
    let mut ed = TimeEditor::new(now_ms, offset_ms);
    ed.set_hour(0);
    ed.set_minute(0);
    ed
}

/// 周期单位 → 文案（未知值按「每天」兜底；表单不产生未知值）。
fn period_label(period: i32, s: &Strings) -> &'static str {
    match period {
        PERIOD_DAY => s.period_day,
        PERIOD_WEEK => s.period_week,
        PERIOD_MONTH => s.period_month,
        PERIOD_QUARTER => s.period_quarter,
        PERIOD_YEAR => s.period_year,
        _ => s.period_day,
    }
}

/// 下次执行时间 → 本地 `YYYY-MM-DD` 文本（回收站周期行复用）。
pub(super) fn next_run_text(next_ms: Option<i64>, offset_ms: i64) -> String {
    match next_ms {
        Some(ms) => {
            let f = LocalFields::from_utc_ms(ms, offset_ms);
            format!("{:04}-{:02}-{:02}", f.year, f.month, f.day)
        }
        None => "-".to_string(),
    }
}

impl super::RstarApp {
    /// 渲染周期账单页。
    pub(super) fn show_cycles(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        // 顶栏：返回 + 标题 + 新建
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.cycles);
            let clicked = ui.button(format!("＋ {}", s.new_cycle)).clicked();
            if clicked {
                let default_account = self
                    .cycles
                    .accounts
                    .first()
                    .map_or(DEFAULT_ACCOUNT_ID, |a| a.id);
                self.cycles
                    .form
                    .open_new(now_utc_ms(), self.env.utc_offset_ms, default_account);
            }
        });
        ui.separator();

        // 表单（展开时）
        if self.cycles.form.open {
            self.cycle_form(ui, s);
            ui.separator();
        }

        // 周期账单列表：名称 / 金额 / 周期 / 下次执行 / 启用开关 / 编辑 / 删除
        if self.cycles.rows.is_empty() {
            ui.add_space(8.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
        } else {
            // 行意图收集（闭包内只读，返回后统一处理，避免借用冲突）
            let mut edit_click: Option<i64> = None;
            let mut del_click: Option<i64> = None;
            let mut pause_toggle: Option<(i64, bool)> = None;
            let offset = self.env.utc_offset_ms;
            egui::ScrollArea::vertical()
                .auto_shrink(false)
                .show(ui, |ui| {
                    for row in &self.cycles.rows {
                        let c = &row.cycle;
                        ui.horizontal(|ui| {
                            let name = row
                                .template
                                .as_ref()
                                .map_or_else(|| s.imported_history.to_string(), |t| t.name.clone());
                            ui.label(egui::RichText::new(name).size(15.0).strong());
                            // 导入历史行标注（data_json 原文保留、金额缺失）；正常行显示金额/类型
                            if row.imported() {
                                ui.label(
                                    egui::RichText::new(s.imported_history)
                                        .color(egui::Color32::from_rgb(200, 140, 0))
                                        .size(12.0),
                                );
                            } else {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "{} {}",
                                        type_label(c.detail_type, s),
                                        format_cents(c.amount_cents)
                                    ))
                                    .weak()
                                    .size(12.0),
                                );
                            }
                            let period = row
                                .template
                                .as_ref()
                                .map(|t| period_label(t.period, s).to_string())
                                .unwrap_or_else(|| "-".to_string());
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} {} · {} {}",
                                    s.cycle_period,
                                    period,
                                    s.next_run,
                                    next_run_text(c.next_create_ms, offset)
                                ))
                                .weak()
                                .size(12.0),
                            );
                            // 启用开关（is_pause 反转；导入历史行同样可暂停）
                            let mut enabled = !c.is_pause;
                            if ui.checkbox(&mut enabled, s.enabled).changed() {
                                pause_toggle = Some((c.id, enabled));
                            }
                            // 编辑仅对可运行行开放（导入历史行需重建而非编辑）
                            if !row.imported() && ui.small_button(s.edit).clicked() {
                                edit_click = Some(c.id);
                            }
                            let del_label = if self.cycles.confirm_delete_id == Some(c.id) {
                                s.confirm_delete
                            } else {
                                s.delete
                            };
                            if ui.small_button(del_label).clicked() {
                                del_click = Some(c.id);
                            }
                        });
                        ui.separator();
                    }
                });
            // 统一处理意图
            if let Some((id, enabled)) = pause_toggle {
                self.toggle_cycle(id, enabled);
            }
            if let Some(id) = del_click {
                if self.cycles.confirm_delete_id == Some(id) {
                    self.delete_cycle(id);
                } else {
                    self.cycles.confirm_delete_id = Some(id);
                    self.cycles.form = CycleForm::default();
                }
            }
            if let Some(id) = edit_click {
                self.cycles.confirm_delete_id = None;
                if let Some(row) = self.cycles.rows.iter().find(|r| r.cycle.id == id) {
                    let clone = CycleRow {
                        cycle: row.cycle.clone(),
                        template: row.template.clone(),
                    };
                    self.cycles.form.open_edit(&clone, self.env.utc_offset_ms);
                }
            }
        }
        // 表单收支类型切换后重载分类缓存
        if self.cycles.form.open && self.cycles.loaded_kind != Some(self.cycles.form.kind) {
            self.reload_cycle_lists();
        }
    }

    /// 内嵌新建/编辑周期账单表单。
    fn cycle_form(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let mut action = None;
        ui.group(|ui| {
            let form = &mut self.cycles.form;
            let title = if form.editing_id.is_some() {
                s.edit
            } else {
                s.new_cycle
            };
            ui.label(egui::RichText::new(title).strong());
            // 名称
            ui.horizontal(|ui| {
                ui.label(s.name);
                ui.add(
                    egui::TextEdit::singleline(&mut form.name)
                        .hint_text(s.name_hint)
                        .desired_width(160.0),
                );
            });
            // 收支类型（支出/收入）
            ui.horizontal(|ui| {
                for (kind, label) in [(BillKind::Expense, s.expense), (BillKind::Income, s.income)]
                {
                    if ui.selectable_label(form.kind == kind, label).clicked() {
                        form.kind = kind;
                    }
                }
            });
            // 金额（元文本）
            ui.horizontal(|ui| {
                ui.label(s.amount);
                ui.add(
                    egui::TextEdit::singleline(&mut form.amount_text)
                        .hint_text("0.00")
                        .desired_width(120.0),
                );
            });
            // 周期单位
            ui.horizontal_wrapped(|ui| {
                ui.label(s.cycle_period);
                for (p, label) in [
                    (PERIOD_DAY, s.period_day),
                    (PERIOD_WEEK, s.period_week),
                    (PERIOD_MONTH, s.period_month),
                    (PERIOD_QUARTER, s.period_quarter),
                    (PERIOD_YEAR, s.period_year),
                ] {
                    if ui.selectable_label(form.period == p, label).clicked() {
                        form.period = p;
                    }
                }
            });
            // 首次执行日（年/月/日；时分为 0 点，对齐原 App 起始日）
            ui.horizontal(|ui| {
                ui.label(s.first_run);
                let f = form.editor.fields();
                let mut y = f.year;
                let mut mo = f.month as i32;
                let mut d = f.day as i32;
                let day_max = rstar_storage::timeutil::days_in_month(f.year, f.month) as i32;
                ui.add(
                    egui::DragValue::new(&mut y)
                        .range(2000..=2100)
                        .prefix(format!("{} ", s.year)),
                );
                ui.add(
                    egui::DragValue::new(&mut mo)
                        .range(1..=12)
                        .prefix(format!("{} ", s.month)),
                );
                ui.add(
                    egui::DragValue::new(&mut d)
                        .range(1..=day_max)
                        .prefix(format!("{} ", s.day)),
                );
                form.editor.set_year(y);
                form.editor.set_month(mo);
                form.editor.set_day(d);
            });
            // 分类（一级 → 二级联动，可整段留空 = 未分类）
            ui.horizontal_wrapped(|ui| {
                ui.label(s.category);
                let groups: Vec<(i64, String)> = self
                    .cycles
                    .groups
                    .iter()
                    .map(|g| (g.id, g.name.clone()))
                    .collect();
                if ui
                    .selectable_label(form.group_sel == 0, s.uncategorized)
                    .clicked()
                {
                    form.group_sel = 0;
                    form.category_sel = 0;
                }
                for (id, name) in groups {
                    if ui.selectable_label(form.group_sel == id, name).clicked() {
                        form.group_sel = id;
                        form.category_sel = 0;
                    }
                }
            });
            ui.horizontal_wrapped(|ui| {
                let cats: Vec<(i64, String)> = self
                    .cycles
                    .categories
                    .iter()
                    .filter(|c| Some(c.group_id) == Some(form.group_sel))
                    .map(|c| (c.id, c.name.clone()))
                    .collect();
                for (id, name) in cats {
                    if ui.selectable_label(form.category_sel == id, name).clicked() {
                        form.category_sel = id;
                    }
                }
            });
            // 账户
            ui.horizontal_wrapped(|ui| {
                ui.label(s.account);
                let accounts: Vec<(i64, String)> = self
                    .cycles
                    .accounts
                    .iter()
                    .map(|a| (a.id, a.name.clone()))
                    .collect();
                for (id, name) in accounts {
                    if ui.selectable_label(form.account_sel == id, name).clicked() {
                        form.account_sel = id;
                    }
                }
            });
            // 备注
            ui.horizontal(|ui| {
                ui.label(s.remark);
                ui.add(
                    egui::TextEdit::singleline(&mut form.remark)
                        .hint_text(s.remark_hint)
                        .desired_width(ui.available_width()),
                );
            });
            ui.horizontal(|ui| {
                if ui.button(s.save).clicked() {
                    action = Some(true);
                }
                if ui.button(s.cancel).clicked() {
                    action = Some(false);
                }
            });
            if let Some(err) = &form.error {
                ui.label(egui::RichText::new(err).color(egui::Color32::RED));
            }
        });
        match action {
            Some(true) => self.save_cycle_form(),
            Some(false) => self.cycles.form = CycleForm::default(),
            None => {}
        }
    }

    /// 保存周期账单表单：新建 → insert；编辑 → update（模板随 data_json 全量重写）。
    fn save_cycle_form(&mut self) {
        let lang = self.env.lang;
        let name = self.cycles.form.name.trim().to_string();
        if name.is_empty() {
            self.cycles.form.error = Some(Msg::EnterName.tr(lang).to_string());
            return;
        }
        let Some(amount_cents) = parse_yuan_cents(&self.cycles.form.amount_text) else {
            self.cycles.form.error = Some(Msg::InvalidAmount.tr(lang).to_string());
            return;
        };
        if amount_cents <= 0 {
            self.cycles.form.error = Some(Msg::InvalidAmount.tr(lang).to_string());
            return;
        }
        if self.cycles.form.account_sel <= 0 {
            self.cycles.form.error = Some(Msg::SelectAccount.tr(lang).to_string());
            return;
        }
        let form = &self.cycles.form;
        let dtype = match form.kind {
            BillKind::Expense => detail_type::EXPENSE,
            BillKind::Income => detail_type::INCOME,
            BillKind::Transfer => detail_type::EXPENSE, // 表单不开放转账，防御性兜底
        };
        let tmpl = CycleTemplate {
            v: 1,
            name,
            period: form.period,
            group_id: (form.group_sel > 0).then_some(form.group_sel),
            category_id: (form.category_sel > 0).then_some(form.category_sel),
            remark: (!form.remark.trim().is_empty()).then(|| form.remark.trim().to_string()),
            ..Default::default()
        };
        // 首次执行 = 编辑器当前值；start 与 next 一致（对齐原 App 构造语义）
        let first_run = form.editor.value_ms();
        let data_json = encode_template(&tmpl);
        let editing_id = form.editing_id;
        let account_sel = form.account_sel;
        let amount = amount_cents;
        let book_id = self.book_id;
        let res: Result<(), rstar_storage::StorageError> = {
            let super::RstarApp { conn, cycles, .. } = self;
            let repo = CycleRepo::new(conn);
            match editing_id {
                Some(id) => match cycles.rows.iter().find(|r| r.cycle.id == id) {
                    Some(row) => {
                        let mut c = row.cycle.clone();
                        c.account_id = Some(account_sel);
                        c.amount_cents = amount;
                        c.data_json = Some(data_json.clone());
                        c.cycle_type = CYCLE_TYPE_NORMAL;
                        c.start_ms = Some(first_run);
                        c.next_create_ms = Some(first_run);
                        c.detail_type = dtype;
                        c.end_mode = END_NEVER;
                        // 编辑即重置执行进度（首次执行/推进均由用户重设）
                        c.add_count = 0;
                        c.error = false;
                        c.error_msg = None;
                        repo.update(&c)
                    }
                    None => {
                        log::error!("编辑周期账单失败：列表中找不到 id={id}");
                        Err(rstar_storage::StorageError::NotFound(id, "cycles"))
                    }
                },
                None => repo
                    .insert(&Cycle {
                        book_id,
                        account_id: Some(account_sel),
                        amount_cents: amount,
                        data_json: Some(data_json.clone()),
                        cycle_type: CYCLE_TYPE_NORMAL,
                        start_ms: Some(first_run),
                        next_create_ms: Some(first_run),
                        num: 1,
                        detail_type: dtype,
                        end_mode: END_NEVER,
                        execute_count: 1,
                        // 排序接队尾（导入行 sort 可能相同，取 max 更稳）
                        sort: cycles.rows.iter().map(|r| r.cycle.sort).max().unwrap_or(0) + 1,
                        ..Default::default()
                    })
                    .map(|_| ()),
            }
        };
        match res {
            Ok(()) => self.cycles.form = CycleForm::default(),
            Err(e) => {
                log::error!("周期账单保存失败: {e}");
                self.cycles.form.error = Some(Msg::SaveFailed.tr(lang).to_string());
            }
        }
        self.reload_cycles();
    }

    /// 启用/暂停开关（is_pause 反转写入；失败仅记日志）。
    fn toggle_cycle(&mut self, id: i64, enabled: bool) {
        let repo = CycleRepo::new(&self.conn);
        match repo.get(id) {
            Ok(mut c) => {
                c.is_pause = !enabled;
                if let Err(e) = repo.update(&c) {
                    log::error!("周期账单开关更新失败 id={id}: {e}");
                }
            }
            Err(e) => log::error!("周期账单开关读取失败 id={id}: {e}"),
        }
        self.reload_cycles();
    }

    /// 软删周期账单（调用方已两击确认）。
    fn delete_cycle(&mut self, id: i64) {
        if let Err(e) = CycleRepo::new(&self.conn).soft_delete(id) {
            log::error!("周期账单软删失败 id={id}: {e}");
            return;
        }
        self.cycles.confirm_delete_id = None;
        self.reload_cycles();
    }

    /// 周期账单页数据加载（on_enter）：列表 + 模板解析 + 账户缓存。
    pub(super) fn reload_cycles(&mut self) {
        let super::RstarApp {
            conn,
            book_id,
            cycles,
            ..
        } = self;
        match CycleRepo::new(conn).list_by_book(*book_id) {
            Ok(list) => {
                // 模板解析逐行完成：失败 = 导入历史行（UI 标注、引擎跳过）
                cycles.rows = list
                    .into_iter()
                    .map(|c| CycleRow {
                        template: c.data_json.as_deref().and_then(parse_template),
                        cycle: c,
                    })
                    .collect();
            }
            Err(e) => {
                log::error!("周期账单列表加载失败: {e}");
                cycles.rows.clear();
            }
        }
        match AccountRepo::new(conn).list_by_book(*book_id) {
            Ok(v) => cycles.accounts = v,
            Err(e) => {
                log::error!("周期账单账户缓存加载失败: {e}");
                cycles.accounts.clear();
            }
        }
    }

    /// 表单分类缓存（按当前收支类型；与记账页 reload_create_lists 同模式）。
    pub(super) fn reload_cycle_lists(&mut self) {
        let want = match self.cycles.form.kind {
            BillKind::Expense => detail_type::EXPENSE,
            BillKind::Income => detail_type::INCOME,
            BillKind::Transfer => detail_type::TRANSFER,
        };
        let super::RstarApp {
            conn,
            book_id,
            cycles,
            ..
        } = self;
        let c_repo = CategoryRepo::new(conn);
        match (
            c_repo.list_groups(*book_id, want),
            c_repo.list_categories_by_book(*book_id, want),
        ) {
            (Ok(g), Ok(c)) => {
                cycles.groups = g;
                cycles.categories = c;
            }
            (g, c) => {
                log::error!("周期表单分类缓存加载失败: groups={g:?} cats={c:?}");
                cycles.groups.clear();
                cycles.categories.clear();
            }
        }
        cycles.loaded_kind = Some(cycles.form.kind);
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use rstar_core::i18n::{strings, Lang};

    #[test]
    fn parse_yuan_cents_accepts_two_decimals() {
        assert_eq!(parse_yuan_cents("88"), Some(8_800));
        assert_eq!(parse_yuan_cents("88.5"), Some(8_850));
        assert_eq!(parse_yuan_cents("88.55"), Some(8_855));
        assert_eq!(parse_yuan_cents(" 0.07 "), Some(7));
        assert_eq!(parse_yuan_cents(".5"), Some(50));
    }

    #[test]
    fn parse_yuan_cents_rejects_bad_input() {
        assert_eq!(parse_yuan_cents(""), None);
        assert_eq!(parse_yuan_cents("   "), None);
        assert_eq!(parse_yuan_cents("12.345"), None); // 超 2 位小数
        assert_eq!(parse_yuan_cents("abc"), None);
        assert_eq!(parse_yuan_cents("-5"), None); // 不接受负号
        assert_eq!(parse_yuan_cents("1e3"), None);
        assert_eq!(parse_yuan_cents("."), None);
    }

    #[test]
    fn cycle_row_imported_detection() {
        // 正常行：模板可解析且金额 > 0
        let mut ok = CycleRow {
            cycle: Cycle {
                amount_cents: 500,
                data_json: Some(encode_template(&CycleTemplate {
                    v: 1,
                    name: "房租".into(),
                    period: PERIOD_MONTH,
                    ..Default::default()
                })),
                ..Default::default()
            },
            template: None,
        };
        ok.template = ok.cycle.data_json.as_deref().and_then(parse_template);
        assert!(!ok.imported());
        // 金额缺失（导入历史典型特征）→ 导入历史
        ok.cycle.amount_cents = 0;
        assert!(ok.imported());
        // data_json 为原 App 混淆 JSON → 解析失败 → 导入历史
        ok.cycle.amount_cents = 500;
        ok.cycle.data_json = Some("{\"混淆\":\"原App数据\"}".into());
        ok.template = ok.cycle.data_json.as_deref().and_then(parse_template);
        assert!(ok.imported());
    }

    #[test]
    fn period_and_next_run_labels() {
        let s = strings(Lang::Zh);
        assert_eq!(period_label(PERIOD_DAY, s), s.period_day);
        assert_eq!(period_label(PERIOD_WEEK, s), s.period_week);
        assert_eq!(period_label(PERIOD_MONTH, s), s.period_month);
        assert_eq!(period_label(PERIOD_QUARTER, s), s.period_quarter);
        assert_eq!(period_label(PERIOD_YEAR, s), s.period_year);
        // 东八区 2026-11-15 08:00 UTC → 本地 2026-11-15 16:00 → 显示当日
        let ms = rstar_storage::timeutil::days_from_civil(2026, 11, 15)
            * rstar_storage::timeutil::DAY_MS
            + 8 * 3_600_000;
        assert_eq!(next_run_text(Some(ms), 8 * 3_600_000), "2026-11-15");
        assert_eq!(next_run_text(None, 0), "-");
    }
}
