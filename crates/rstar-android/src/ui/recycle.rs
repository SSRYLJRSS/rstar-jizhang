//! 回收站（WP-10a）：明细/账户/分类/账本四类软删恢复页；WP-10b 增预算/周期账单两 Tab。
//!
//! - 行级「恢复」= deleted 置 0（软删反转）；恢复明细后重算关联账户余额；
//! - 行级「彻底删除」= 物理 DELETE（仅回收站内允许，两击确认，模式同 list.rs）；
//! - 分类 Tab 分「一级分类 / 二级分类」两段（软删时级联，恢复/彻底删除各自独立）；
//!   预算 Tab 分「预算组 / 预算」两段（id 空间重叠，按存在性区分）；
//! - 列表数据 on_enter 经 repo 加载（明细/账户/分类按当前账本，账本全局）。

use eframe::egui;
use rstar_core::i18n::{strings, Strings};
use rstar_storage::repo::account::Account;
use rstar_storage::repo::book::Book;
use rstar_storage::repo::budget::{Budget, BudgetGroup};
use rstar_storage::repo::category::{Category, CategoryGroup};
use rstar_storage::repo::cycle::Cycle;
use rstar_storage::repo::detail::Detail;

use crate::amount::format_cents;
use crate::timefmt::LocalFields;

use super::accounts::kind_label;
use super::list::{amount_prefix, local_hhmm, type_label};

/// 回收站 Tab（四类软删对象 + WP-10b 预算/周期账单）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RecycleTab {
    /// 明细（默认）。
    #[default]
    Details,
    /// 账户。
    Accounts,
    /// 分类。
    Categories,
    /// 账本。
    Books,
    /// 预算（WP-10b：预算组 / 预算两段）。
    Budgets,
    /// 周期账单（WP-10b）。
    Cycles,
}

/// 等待二次确认的彻底删除目标（Tab + 行 id；各类行 id 可能重合，需成对区分）。
type PurgeTarget = (RecycleTab, i64);

/// 回收站页数据（进入页面时由 [`super::RstarApp::reload_recycle`] 加载）。
#[derive(Debug, Default)]
pub struct RecyclePage {
    /// 当前 Tab
    pub tab: RecycleTab,
    /// 软删明细（当前账本，时间倒序）
    pub details: Vec<Detail>,
    /// 软删账户（当前账本）
    pub accounts: Vec<Account>,
    /// 软删一级分类（当前账本）
    pub groups: Vec<CategoryGroup>,
    /// 软删二级分类（当前账本）
    pub categories: Vec<Category>,
    /// 软删账本（全局）
    pub books: Vec<Book>,
    /// 软删预算组（当前账本；WP-10b）
    pub budget_groups: Vec<BudgetGroup>,
    /// 软删预算（当前账本；WP-10b）
    pub budgets: Vec<Budget>,
    /// 软删周期账单（当前账本；WP-10b）
    pub cycles: Vec<Cycle>,
    /// 等待二次确认彻底删除的目标（None = 无）
    pub confirm_purge: Option<PurgeTarget>,
}

impl super::RstarApp {
    /// 渲染回收站页。
    pub(super) fn show_recycle(&mut self, ui: &mut egui::Ui) {
        let s = strings(self.env.lang);
        // 顶栏：返回 + 标题
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.recycle);
        });
        ui.separator();

        // 六类 Tab
        let mut tab_click = None;
        ui.horizontal(|ui| {
            for (tab, label) in [
                (RecycleTab::Details, s.details),
                (RecycleTab::Accounts, s.accounts),
                (RecycleTab::Categories, s.categories),
                (RecycleTab::Books, s.books),
                (RecycleTab::Budgets, s.budgets),
                (RecycleTab::Cycles, s.cycles),
            ] {
                if ui
                    .selectable_label(self.recycle.tab == tab, label)
                    .clicked()
                {
                    tab_click = Some(tab);
                }
            }
        });
        ui.separator();
        if let Some(tab) = tab_click {
            self.recycle.tab = tab;
            self.recycle.confirm_purge = None;
        }

        // 行意图收集（闭包内只读，返回后统一处理，避免借用冲突）
        let mut restore_click: Option<PurgeTarget> = None;
        let mut purge_click: Option<PurgeTarget> = None;
        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| match self.recycle.tab {
                RecycleTab::Details => {
                    detail_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
                RecycleTab::Accounts => {
                    account_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
                RecycleTab::Categories => {
                    category_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
                RecycleTab::Books => {
                    book_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
                RecycleTab::Budgets => {
                    budget_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
                RecycleTab::Cycles => {
                    cycle_rows(self, ui, s, &mut restore_click, &mut purge_click);
                }
            });

        // 统一处理行意图：先彻底删除后恢复（互斥不冲突，顺序仅约定）
        if let Some(target) = purge_click {
            if self.recycle.confirm_purge == Some(target) {
                self.purge_recycle_item(target);
            } else {
                // 第一击：进入确认态（同 list.rs 两击确认模式）
                self.recycle.confirm_purge = Some(target);
            }
        }
        if let Some(target) = restore_click {
            self.restore_recycle_item(target);
        }
    }

    /// 恢复目标行（软删反转；明细恢复后重算关联账户余额）。
    fn restore_recycle_item(&mut self, target: PurgeTarget) {
        let (tab, id) = target;
        self.recycle.confirm_purge = None;
        match tab {
            RecycleTab::Details => {
                // 先读旧值：恢复后仍可取，但保持与删除流一致的取旧值再动顺序
                let old = {
                    let repo = rstar_storage::repo::DetailRepo::new(&self.conn);
                    match repo.get(id) {
                        Ok(d) => d,
                        Err(e) => {
                            log::error!("回收站明细读取失败 id={id}: {e}");
                            return;
                        }
                    }
                };
                if let Err(e) = rstar_storage::repo::DetailRepo::new(&self.conn).restore(id) {
                    log::error!("明细恢复失败 id={id}: {e}");
                    return;
                }
                // 余额重算：旧明细关联的全部账户（转账双向；失败仅记日志）
                let a_repo = rstar_storage::repo::AccountRepo::new(&self.conn);
                for acc in [old.account_id, old.target_account_id]
                    .into_iter()
                    .flatten()
                {
                    if let Err(e) = a_repo.recalc_balance(acc) {
                        log::error!("账户余额重算失败 id={acc}: {e}");
                    }
                }
            }
            RecycleTab::Accounts => {
                if let Err(e) = rstar_storage::repo::AccountRepo::new(&self.conn).restore(id) {
                    log::error!("账户恢复失败 id={id}: {e}");
                }
            }
            RecycleTab::Categories => {
                let repo = rstar_storage::repo::CategoryRepo::new(&self.conn);
                // 先试二级分类再试一级（两类 id 空间重叠，按存在性区分）
                let res = match repo.get_category(id) {
                    Ok(_) => repo.restore_category(id),
                    Err(e) => {
                        log::error!("回收站分类读取失败 id={id}: {e}");
                        return;
                    }
                };
                if let Err(e) = res {
                    log::error!("分类恢复失败 id={id}: {e}");
                }
            }
            RecycleTab::Books => {
                if let Err(e) = rstar_storage::repo::BookRepo::new(&self.conn).restore(id) {
                    log::error!("账本恢复失败 id={id}: {e}");
                }
            }
            RecycleTab::Budgets => {
                // 预算组 / 预算两段 id 空间重叠，按存在性区分（同分类 Tab 模式）
                let repo = rstar_storage::repo::BudgetRepo::new(&self.conn);
                let res = match repo.get_budget(id) {
                    Ok(_) => repo.restore_budget(id),
                    Err(_) => repo.restore_group(id),
                };
                if let Err(e) = res {
                    log::error!("预算恢复失败 id={id}: {e}");
                }
            }
            RecycleTab::Cycles => {
                if let Err(e) = rstar_storage::repo::CycleRepo::new(&self.conn).restore(id) {
                    log::error!("周期账单恢复失败 id={id}: {e}");
                }
            }
        }
        self.reload_recycle();
    }

    /// 彻底删除目标行（物理 DELETE；调用方已两击确认）。
    fn purge_recycle_item(&mut self, target: PurgeTarget) {
        let (tab, id) = target;
        self.recycle.confirm_purge = None;
        let res = match tab {
            RecycleTab::Details => rstar_storage::repo::DetailRepo::new(&self.conn).purge(id),
            RecycleTab::Accounts => rstar_storage::repo::AccountRepo::new(&self.conn).purge(id),
            RecycleTab::Categories => {
                let repo = rstar_storage::repo::CategoryRepo::new(&self.conn);
                if repo.get_category(id).is_ok() {
                    repo.purge_category(id)
                } else {
                    repo.purge_group(id)
                }
            }
            RecycleTab::Books => rstar_storage::repo::BookRepo::new(&self.conn).purge(id),
            RecycleTab::Budgets => {
                // 预算组 / 预算按存在性区分（组 purge 先解绑 budget_items.group_id）
                let repo = rstar_storage::repo::BudgetRepo::new(&self.conn);
                if repo.get_budget(id).is_ok() {
                    repo.purge_budget(id)
                } else {
                    repo.purge_group(id)
                }
            }
            RecycleTab::Cycles => {
                // 周期 purge 先把 details.cycle_id 引用置 NULL（历史账单保留）
                rstar_storage::repo::CycleRepo::new(&self.conn).purge(id)
            }
        };
        if let Err(e) = res {
            log::error!("回收站彻底删除失败 tab={tab:?} id={id}: {e}");
        }
        self.reload_recycle();
    }

    /// 回收站数据加载（on_enter；六类对象逐一经 repo 加载，失败清空对应段）。
    pub(super) fn reload_recycle(&mut self) {
        let super::RstarApp {
            conn,
            book_id,
            recycle,
            ..
        } = self;
        let b_repo = rstar_storage::repo::BudgetRepo::new(conn);
        // 明细
        match rstar_storage::repo::DetailRepo::new(conn).list_deleted(*book_id) {
            Ok(v) => recycle.details = v,
            Err(e) => {
                log::error!("回收站明细加载失败: {e}");
                recycle.details.clear();
            }
        }
        // 账户
        match rstar_storage::repo::AccountRepo::new(conn).list_deleted(*book_id) {
            Ok(v) => recycle.accounts = v,
            Err(e) => {
                log::error!("回收站账户加载失败: {e}");
                recycle.accounts.clear();
            }
        }
        // 分类（一级 + 二级）
        match rstar_storage::repo::CategoryRepo::new(conn).list_deleted_groups(*book_id) {
            Ok(v) => recycle.groups = v,
            Err(e) => {
                log::error!("回收站一级分类加载失败: {e}");
                recycle.groups.clear();
            }
        }
        match rstar_storage::repo::CategoryRepo::new(conn).list_deleted_categories(*book_id) {
            Ok(v) => recycle.categories = v,
            Err(e) => {
                log::error!("回收站二级分类加载失败: {e}");
                recycle.categories.clear();
            }
        }
        // 账本（全局）
        match rstar_storage::repo::BookRepo::new(conn).list_deleted() {
            Ok(v) => recycle.books = v,
            Err(e) => {
                log::error!("回收站账本加载失败: {e}");
                recycle.books.clear();
            }
        }
        // 预算（组 + 预算两段；WP-10b）
        match b_repo.list_deleted_groups(*book_id) {
            Ok(v) => recycle.budget_groups = v,
            Err(e) => {
                log::error!("回收站预算组加载失败: {e}");
                recycle.budget_groups.clear();
            }
        }
        match b_repo.list_deleted_budgets(*book_id) {
            Ok(v) => recycle.budgets = v,
            Err(e) => {
                log::error!("回收站预算加载失败: {e}");
                recycle.budgets.clear();
            }
        }
        // 周期账单（WP-10b）
        match rstar_storage::repo::CycleRepo::new(conn).list_deleted(*book_id) {
            Ok(v) => recycle.cycles = v,
            Err(e) => {
                log::error!("回收站周期账单加载失败: {e}");
                recycle.cycles.clear();
            }
        }
    }
}

/// 行内「恢复 / 彻底删除」按钮组（两击确认状态在按钮文案上体现）。
fn row_actions(
    ui: &mut egui::Ui,
    s: &Strings,
    tab: RecycleTab,
    id: i64,
    confirm_purge: Option<PurgeTarget>,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if ui.small_button(s.restore).clicked() {
        *restore_click = Some((tab, id));
    }
    let label = if confirm_purge == Some((tab, id)) {
        s.confirm_purge
    } else {
        s.purge
    };
    if ui.small_button(label).clicked() {
        *purge_click = Some((tab, id));
    }
}

/// 软删明细行。
fn detail_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.details.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    for d in &app.recycle.details {
        let f = LocalFields::from_utc_ms(d.time_ms, app.env.utc_offset_ms);
        let day = format!("{:02}-{:02}", f.month, f.day);
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(day).weak().size(12.0));
            ui.label(
                egui::RichText::new(local_hhmm(d.time_ms, app.env.utc_offset_ms))
                    .weak()
                    .size(12.0),
            );
            ui.label(egui::RichText::new(type_label(d.detail_type, s)).size(13.0));
            ui.label(
                egui::RichText::new(format!(
                    "{}{}",
                    amount_prefix(d.detail_type),
                    format_cents(d.amount_cents)
                ))
                .strong(),
            );
            if let Some(remark) = &d.remark {
                ui.add(egui::Label::new(egui::RichText::new(remark).weak().size(12.0)).truncate());
            }
            row_actions(
                ui,
                s,
                RecycleTab::Details,
                d.id,
                app.recycle.confirm_purge,
                restore_click,
                purge_click,
            );
        });
        ui.separator();
    }
}

/// 软删账户行。
fn account_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.accounts.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    for a in &app.recycle.accounts {
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(&a.name).size(14.0).strong());
            ui.label(egui::RichText::new(kind_label(a.kind, s)).weak().size(12.0));
            ui.label(egui::RichText::new(format_cents(a.balance_cents)).size(13.0));
            row_actions(
                ui,
                s,
                RecycleTab::Accounts,
                a.id,
                app.recycle.confirm_purge,
                restore_click,
                purge_click,
            );
        });
        ui.separator();
    }
}

/// 软删分类行（一级 / 二级两段）。
fn category_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.groups.is_empty() && app.recycle.categories.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    // 一级分类段
    if !app.recycle.groups.is_empty() {
        ui.label(egui::RichText::new(s.category_group_label).strong());
        for g in &app.recycle.groups {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new(&g.name).size(14.0));
                row_actions(
                    ui,
                    s,
                    RecycleTab::Categories,
                    g.id,
                    app.recycle.confirm_purge,
                    restore_click,
                    purge_click,
                );
            });
            ui.separator();
        }
    }
    // 二级分类段
    if !app.recycle.categories.is_empty() {
        ui.label(egui::RichText::new(s.category_label).strong());
        for c in &app.recycle.categories {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new(&c.name).size(14.0));
                row_actions(
                    ui,
                    s,
                    RecycleTab::Categories,
                    c.id,
                    app.recycle.confirm_purge,
                    restore_click,
                    purge_click,
                );
            });
            ui.separator();
        }
    }
}

/// 软删账本行。
fn book_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.books.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    for b in &app.recycle.books {
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(&b.name).size(14.0).strong());
            ui.label(
                egui::RichText::new(format!("{} {}", s.month_start_day, b.month_start.max(1)))
                    .weak()
                    .size(12.0),
            );
            row_actions(
                ui,
                s,
                RecycleTab::Books,
                b.id,
                app.recycle.confirm_purge,
                restore_click,
                purge_click,
            );
        });
        ui.separator();
    }
}

/// 软删预算行（预算组 / 预算两段；WP-10b）。
fn budget_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.budget_groups.is_empty() && app.recycle.budgets.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    // 预算组段
    if !app.recycle.budget_groups.is_empty() {
        ui.label(egui::RichText::new(s.budget_group_label).strong());
        for g in &app.recycle.budget_groups {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new(&g.name).size(14.0));
                row_actions(
                    ui,
                    s,
                    RecycleTab::Budgets,
                    g.id,
                    app.recycle.confirm_purge,
                    restore_click,
                    purge_click,
                );
            });
            ui.separator();
        }
    }
    // 预算段（行名按绑定类型展示；导入历史偏差同周期页无名称列，此处仅展示月份/限额）
    if !app.recycle.budgets.is_empty() {
        ui.label(egui::RichText::new(s.budgets).strong());
        for b in &app.recycle.budgets {
            ui.horizontal(|ui| {
                ui.label(
                    egui::RichText::new(format!("{} {}", b.month, budget_kind_label(b.kind, s)))
                        .size(14.0),
                );
                ui.label(egui::RichText::new(format_cents(b.limit_cents)).size(13.0));
                row_actions(
                    ui,
                    s,
                    RecycleTab::Budgets,
                    b.id,
                    app.recycle.confirm_purge,
                    restore_click,
                    purge_click,
                );
            });
            ui.separator();
        }
    }
}

/// 软删周期账单行（WP-10b；模板名解析失败显示「导入历史」标注）。
fn cycle_rows(
    app: &mut super::RstarApp,
    ui: &mut egui::Ui,
    s: &Strings,
    restore_click: &mut Option<PurgeTarget>,
    purge_click: &mut Option<PurgeTarget>,
) {
    if app.recycle.cycles.is_empty() {
        ui.add_space(8.0);
        ui.label(egui::RichText::new(s.empty_list).weak());
        return;
    }
    for c in &app.recycle.cycles {
        let name = c
            .data_json
            .as_deref()
            .and_then(rstar_storage::repo::cycle::parse_template)
            .map(|t| t.name)
            .unwrap_or_else(|| s.imported_history.to_string());
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(name).size(14.0).strong());
            ui.label(
                egui::RichText::new(format!(
                    "{} · {} {}",
                    type_label(c.detail_type, s),
                    s.next_run,
                    super::cycles::next_run_text(c.next_create_ms, app.env.utc_offset_ms)
                ))
                .weak()
                .size(12.0),
            );
            row_actions(
                ui,
                s,
                RecycleTab::Cycles,
                c.id,
                app.recycle.confirm_purge,
                restore_click,
                purge_click,
            );
        });
        ui.separator();
    }
}

/// 预算绑定类型标签（0 总预算 / 1 一级分类 / 2 二级分类）。
fn budget_kind_label(kind: i32, s: &Strings) -> &'static str {
    match kind {
        1 => s.category_group_label,
        2 => s.category_label,
        _ => s.budget_total,
    }
}
