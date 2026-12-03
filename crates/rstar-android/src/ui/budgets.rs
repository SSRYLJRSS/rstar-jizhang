//! 预算页（WP-10b）：`budgets` 表月度预算列表 + 当期已花/剩余对比 + 超支红字。
//!
//! - 列表行 = 当前账单月的一条预算（总预算 / 绑定一级分类 / 绑定二级分类），
//!   行名取绑定对象名（无独立名称列，见偏差说明 WP-10b 报告）；
//! - 已花聚合口径同 charts.rs：`list_by_range` 取当月全量 → 纯函数聚合
//!   （not_include 剔除、只计支出，转账/借贷/系统不进），不新增 SQL；
//! - 新建/编辑：绑定（总预算/一级分类/二级分类）+ 金额（元文本 → i64 分）；
//! - 软删进回收站（Budgets Tab：预算组/预算两段，restore/purge 见 recycle.rs）。
//!
//! 布局红线：`horizontal` 内不嵌 `right_to_left` 子布局。

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::{strings, Msg, Strings};
use rstar_storage::repo::budget::{Budget, BudgetRepo};
use rstar_storage::repo::category::{Category, CategoryGroup, CategoryRepo};
use rstar_storage::repo::detail::{Detail, DetailRepo};
use rstar_storage::timeutil::{billing_month_start_ms, civil_from_days, DAY_MS};

use crate::amount::format_cents;
use crate::timefmt::now_utc_ms;

use super::cycles::parse_yuan_cents;

/// 一行预算的展示数据（加载时解析名称与当期已花）。
#[derive(Debug)]
pub struct BudgetRow {
    /// 预算记录
    pub budget: Budget,
    /// 行名（总预算 / 绑定的一级或二级分类名；引用失效时回退「未分类」）
    pub name: String,
    /// 当期已花（分）
    pub spent_cents: i64,
}

/// 预算页状态（进入页面时由 [`super::RstarApp::reload_budgets`] 加载）。
#[derive(Debug, Default)]
pub struct BudgetsPage {
    /// 当前账单月文本 `YYYY-MM`（与明细列表/图表同口径的窗口起点年月）
    pub month_text: String,
    /// 本月预算行（按 sort、id）
    pub rows: Vec<BudgetRow>,
    /// 表单用一级分类缓存（支出）
    pub groups: Vec<CategoryGroup>,
    /// 表单用二级分类缓存（支出）
    pub categories: Vec<Category>,
    /// 内嵌新建/编辑表单
    pub form: BudgetForm,
    /// 等待二次确认软删的预算 id
    pub confirm_delete_id: Option<i64>,
}

/// 新建/编辑预算表单。
#[derive(Debug, Default)]
pub struct BudgetForm {
    /// 是否展开
    pub open: bool,
    /// 正在编辑的预算 id；None = 新建
    pub editing_id: Option<i64>,
    /// 预算类型 0 总预算 / 1 一级分类 / 2 二级分类（同 budgets.type 列）
    pub kind: i32,
    /// 金额文本（元；保存时解析成分）
    pub limit_text: String,
    /// 选中的一级分类 id（kind = 1 时生效）
    pub group_sel: i64,
    /// 选中的二级分类 id（kind = 2 时生效）
    pub category_sel: i64,
    /// 校验/保存失败提示（已本地化）
    pub error: Option<String>,
}

impl BudgetForm {
    /// 重置为「新建预算」态。
    fn open_new(&mut self) {
        *self = Self {
            open: true,
            ..Self::default()
        };
    }

    /// 重置为「编辑预算」态（回填类型/绑定/金额）。
    fn open_edit(&mut self, b: &Budget) {
        *self = Self {
            open: true,
            editing_id: Some(b.id),
            kind: b.kind,
            limit_text: format_cents(b.limit_cents),
            group_sel: b.class_group_id.unwrap_or(0),
            category_sel: b.class_category_id.unwrap_or(0),
            error: None,
        };
    }
}

/// 预算当期已花聚合（纯函数，口径同 charts.rs）：
/// 只计支出、`not_include` 一票剔除；kind 0 = 全部支出、1 = 限定一级分类、2 = 限定二级分类。
/// 输入为 `list_by_range` 的结果（SQL 已过滤软删），本函数不触碰存储。
pub fn spent_cents(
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

impl super::RstarApp {
    /// 渲染预算页。
    pub(super) fn show_budgets(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        // 顶栏：返回 + 标题 + 本月 + 新建
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.budgets);
            ui.label(
                egui::RichText::new(&self.budgets.month_text)
                    .weak()
                    .size(14.0),
            );
            if ui.button(format!("＋ {}", s.new_budget)).clicked() {
                self.budgets.form.open_new();
            }
        });
        ui.separator();

        // 内嵌表单
        if self.budgets.form.open {
            self.budget_form(ui, s);
            ui.separator();
        }

        // 预算列表：名称 / 限额 / 已花-剩余（超支红字）
        if self.budgets.rows.is_empty() {
            ui.add_space(8.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
        } else {
            let mut edit_click: Option<i64> = None;
            let mut del_click: Option<i64> = None;
            egui::ScrollArea::vertical()
                .auto_shrink(false)
                .show(ui, |ui| {
                    for row in &self.budgets.rows {
                        let b = &row.budget;
                        let remaining = b.limit_cents - row.spent_cents;
                        let overspent = row.spent_cents > b.limit_cents;
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(&row.name).size(15.0).strong());
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} {}",
                                    s.budget_spent,
                                    format_cents(row.spent_cents)
                                ))
                                .size(13.0),
                            );
                            // 超支红字提示（WP-10b：仅提示，不通知不拦截）
                            if overspent {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "{} {}",
                                        s.budget_overspent,
                                        format_cents(row.spent_cents - b.limit_cents)
                                    ))
                                    .color(egui::Color32::RED)
                                    .size(13.0),
                                );
                            } else {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "{} {}",
                                        s.budget_remaining,
                                        format_cents(remaining)
                                    ))
                                    .weak()
                                    .size(13.0),
                                );
                            }
                            if ui.small_button(s.edit).clicked() {
                                edit_click = Some(b.id);
                            }
                            let del_label = if self.budgets.confirm_delete_id == Some(b.id) {
                                s.confirm_delete
                            } else {
                                s.delete
                            };
                            if ui.small_button(del_label).clicked() {
                                del_click = Some(b.id);
                            }
                        });
                        ui.separator();
                    }
                });
            // 处理意图
            if let Some(id) = del_click {
                if self.budgets.confirm_delete_id == Some(id) {
                    self.delete_budget(id);
                } else {
                    self.budgets.confirm_delete_id = Some(id);
                    self.budgets.form = BudgetForm::default();
                }
            }
            if let Some(id) = edit_click {
                self.budgets.confirm_delete_id = None;
                if let Some(row) = self.budgets.rows.iter().find(|r| r.budget.id == id) {
                    let b = row.budget.clone();
                    self.budgets.form.open_edit(&b);
                }
            }
        }
    }

    /// 内嵌新建/编辑预算表单：绑定（总预算/一级分类/二级分类）+ 金额。
    fn budget_form(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let mut action = None;
        ui.group(|ui| {
            let form = &mut self.budgets.form;
            let title = if form.editing_id.is_some() {
                s.edit
            } else {
                s.new_budget
            };
            ui.label(egui::RichText::new(title).strong());
            // 绑定档位
            ui.horizontal(|ui| {
                ui.label(s.budget_bind);
                for (kind, label) in [
                    (0i32, s.budget_total),
                    (1, s.category_group_label),
                    (2, s.category_label),
                ] {
                    if ui.selectable_label(form.kind == kind, label).clicked() {
                        form.kind = kind;
                    }
                }
            });
            // 一级分类选择（kind = 1）
            if form.kind == 1 {
                ui.horizontal_wrapped(|ui| {
                    let groups: Vec<(i64, String)> = self
                        .budgets
                        .groups
                        .iter()
                        .map(|g| (g.id, g.name.clone()))
                        .collect();
                    for (id, name) in groups {
                        if ui.selectable_label(form.group_sel == id, name).clicked() {
                            form.group_sel = id;
                        }
                    }
                });
            }
            // 二级分类选择（kind = 2）
            if form.kind == 2 {
                ui.horizontal_wrapped(|ui| {
                    let cats: Vec<(i64, String)> = self
                        .budgets
                        .categories
                        .iter()
                        .map(|c| (c.id, c.name.clone()))
                        .collect();
                    for (id, name) in cats {
                        if ui.selectable_label(form.category_sel == id, name).clicked() {
                            form.category_sel = id;
                        }
                    }
                });
            }
            // 金额（元文本，保存时校验）
            ui.horizontal(|ui| {
                ui.label(s.amount);
                ui.add(
                    egui::TextEdit::singleline(&mut form.limit_text)
                        .hint_text("0.00")
                        .desired_width(120.0),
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
            Some(true) => self.save_budget_form(),
            Some(false) => self.budgets.form = BudgetForm::default(),
            None => {}
        }
    }

    /// 保存预算表单：新建 → insert（挂当前账单月）；编辑 → update。
    fn save_budget_form(&mut self) {
        let Some(limit_cents) = parse_yuan_cents(&self.budgets.form.limit_text) else {
            self.budgets.form.error = Some(Msg::InvalidAmount.tr(self.env.lang).to_string());
            return;
        };
        if limit_cents <= 0 {
            self.budgets.form.error = Some(Msg::InvalidAmount.tr(self.env.lang).to_string());
            return;
        }
        let form = &self.budgets.form;
        // 绑定校验：一级/二级档位必须选中对应分类
        let (group_id, category_id) = match form.kind {
            1 => {
                if form.group_sel <= 0 {
                    self.budgets.form.error = Some(Msg::EnterName.tr(self.env.lang).to_string());
                    return;
                }
                (Some(form.group_sel), None)
            }
            2 => {
                if form.category_sel <= 0 {
                    self.budgets.form.error = Some(Msg::EnterName.tr(self.env.lang).to_string());
                    return;
                }
                (None, Some(form.category_sel))
            }
            _ => (None, None),
        };
        let kind = form.kind;
        let limit = limit_cents;
        let editing_id = form.editing_id;
        let month = self.budgets.month_text.clone();
        let book_id = self.book_id;
        let res: Result<Option<i64>, rstar_storage::StorageError> = {
            let super::RstarApp { conn, budgets, .. } = self;
            let repo = BudgetRepo::new(conn);
            match editing_id {
                Some(id) => {
                    // 编辑：从加载列表取原值，仅覆盖类型/绑定/限额
                    match budgets.rows.iter().find(|r| r.budget.id == id) {
                        Some(row) => {
                            let mut b = row.budget.clone();
                            b.kind = kind;
                            b.limit_cents = limit;
                            b.class_group_id = group_id;
                            b.class_category_id = category_id;
                            repo.update_budget(&b).map(|_| None)
                        }
                        None => {
                            log::error!("编辑预算失败：列表中找不到 id={id}");
                            Err(rstar_storage::StorageError::NotFound(id, "budgets"))
                        }
                    }
                }
                None => repo
                    .insert_budget(&Budget {
                        id: 0,
                        book_id,
                        month,
                        kind,
                        limit_cents: limit,
                        class_group_id: group_id,
                        class_category_id: category_id,
                        sort: budgets.rows.last().map_or(0, |r| r.budget.sort + 1),
                        deleted: false,
                    })
                    .map(Some),
            }
        };
        match res {
            Ok(_) => self.budgets.form = BudgetForm::default(),
            Err(e) => {
                log::error!("预算保存失败: {e}");
                self.budgets.form.error = Some(Msg::SaveFailed.tr(self.env.lang).to_string());
            }
        }
        self.reload_budgets();
    }

    /// 软删预算（调用方已两击确认）。
    fn delete_budget(&mut self, id: i64) {
        if let Err(e) = BudgetRepo::new(&self.conn).soft_delete_budget(id) {
            log::error!("预算软删失败 id={id}: {e}");
            return;
        }
        self.budgets.confirm_delete_id = None;
        self.reload_budgets();
    }

    /// 预算页数据加载（on_enter）：当前账单月窗口 + 预算列表 + 已花聚合 + 表单分类缓存。
    pub(super) fn reload_budgets(&mut self) {
        let now = now_utc_ms();
        let super::RstarApp {
            conn,
            book_id,
            month_start,
            env,
            budgets,
            ..
        } = self;
        // 月窗口与文本（口径同明细列表：窗口按 UTC 日划定，标题取起点年月）
        let start = billing_month_start_ms(now, *month_start);
        let (y, m, _) = civil_from_days(start.div_euclid(DAY_MS));
        let month_text = format!("{y}-{m:02}");
        let end = rstar_storage::timeutil::next_billing_month_start_ms(now, *month_start);
        budgets.month_text = month_text.clone();
        // 当月全量明细 → 每条预算的已花（纯函数聚合）
        let details = match DetailRepo::new(conn).list_by_range(*book_id, start, end) {
            Ok(v) => v,
            Err(e) => {
                log::error!("预算页明细查询失败: {e}");
                budgets.rows.clear();
                return;
            }
        };
        let b_repo = BudgetRepo::new(conn);
        let list = match b_repo.list_budgets_by_month(*book_id, &month_text) {
            Ok(v) => v,
            Err(e) => {
                log::error!("预算列表查询失败: {e}");
                budgets.rows.clear();
                return;
            }
        };
        // 名称解析（懒缓存；引用失效回退「未分类」文案）
        let s = strings(env.lang);
        let c_repo = CategoryRepo::new(conn);
        let mut group_names: std::collections::HashMap<i64, String> = Default::default();
        let mut cat_names: std::collections::HashMap<i64, String> = Default::default();
        budgets.rows = list
            .into_iter()
            .map(|b| {
                let name = match (b.kind, b.class_group_id, b.class_category_id) {
                    (_, Some(gid), _) if b.kind == 1 => match group_names.get(&gid) {
                        Some(n) => n.clone(),
                        None => {
                            let n = c_repo
                                .get_group(gid)
                                .map(|g| g.name)
                                .unwrap_or_else(|_| s.uncategorized.to_string());
                            group_names.insert(gid, n.clone());
                            n
                        }
                    },
                    (_, _, Some(cid)) if b.kind == 2 => match cat_names.get(&cid) {
                        Some(n) => n.clone(),
                        None => {
                            let n = c_repo
                                .get_category(cid)
                                .map(|c| c.name)
                                .unwrap_or_else(|_| s.uncategorized.to_string());
                            cat_names.insert(cid, n.clone());
                            n
                        }
                    },
                    _ => s.budget_total.to_string(),
                };
                let spent = spent_cents(&details, b.kind, b.class_group_id, b.class_category_id);
                BudgetRow {
                    budget: b,
                    name,
                    spent_cents: spent,
                }
            })
            .collect();
        // 表单分类缓存（支出口径）
        match (
            c_repo.list_groups(*book_id, detail_type::EXPENSE),
            c_repo.list_categories_by_book(*book_id, detail_type::EXPENSE),
        ) {
            (Ok(g), Ok(c)) => {
                budgets.groups = g;
                budgets.categories = c;
            }
            (g, c) => {
                log::error!("预算表单分类缓存加载失败: groups={g:?} cats={c:?}");
                budgets.groups.clear();
                budgets.categories.clear();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use rstar_core::detail_type;

    /// 构造一条明细（其余字段按 Default）。
    fn d(
        detail_type: i32,
        cents: i64,
        group_id: Option<i64>,
        category_id: Option<i64>,
        not_include: bool,
    ) -> Detail {
        Detail {
            detail_type,
            amount_cents: cents,
            group_id,
            category_id,
            not_include,
            ..Default::default()
        }
    }

    #[test]
    fn spent_cents_total_and_scopes() {
        let details = vec![
            d(detail_type::EXPENSE, 100, Some(1), Some(11), false),
            d(detail_type::EXPENSE, 200, Some(1), Some(12), false),
            d(detail_type::EXPENSE, 300, Some(2), None, false),
            d(detail_type::EXPENSE, 400, None, None, false),
            // 口径剔除：not_include、收入、转账、借贷、系统
            d(detail_type::EXPENSE, 9_999, Some(1), None, true),
            d(detail_type::INCOME, 9_999, Some(1), None, false),
            d(detail_type::TRANSFER, 9_999, Some(1), None, false),
            d(detail_type::BORROW, 9_999, Some(1), None, false),
            d(detail_type::SYSTEM, 9_999, Some(1), None, false),
        ];
        // 总预算：全部有效支出
        assert_eq!(spent_cents(&details, 0, None, None), 1_000);
        // 一级分类：group_id = 1 的两条（含未指定二级的）
        assert_eq!(spent_cents(&details, 1, Some(1), None), 300);
        // 二级分类：category_id = 12
        assert_eq!(spent_cents(&details, 2, None, Some(12)), 200);
        // 绑定失效（分类无明细）→ 0
        assert_eq!(spent_cents(&details, 1, Some(99), None), 0);
    }

    #[test]
    fn spent_cents_empty_details() {
        assert_eq!(spent_cents(&[], 0, None, None), 0);
        assert_eq!(spent_cents(&[], 2, None, Some(1)), 0);
    }
}
