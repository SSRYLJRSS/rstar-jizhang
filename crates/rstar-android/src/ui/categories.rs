//! 分类管理页（WP-07）：一级组列表 → 点击展开二级；新建/改名/软删（两击确认）/上移下移排序。
//!
//! 排序字段（groups.sort / categories.sort+common_sort）均存在，提供上移/下移：
//! 因种子与导入数据 sort 可能并列（并列时按 id 排序），直接交换 sort 值未必生效，
//! 故移动时对整段重编号（二级分类同时重写 common_sort，保证在
//! `ORDER BY common_sort, sort` 下顺序可见，记账页分类网格同步生效）。

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::{Msg, Strings};
use rstar_storage::repo::category::{Category, CategoryGroup, CategoryRepo};
use rusqlite::Connection;

/// 软删目标（两击确认需区分组 / 二级分类）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DelTarget {
    /// 一级分类 id
    Group(i64),
    /// 二级分类 id
    Category(i64),
}

/// 分类页状态（列表数据 + 内嵌表单）。
#[derive(Debug, Default)]
pub struct CategoriesPage {
    /// 当前 Tab 对应账单类型（0支出/1收入/2转账/3借贷/4系统）
    pub tab: i32,
    /// 当前账本当前类型的一级分类（按 sort、id）
    pub groups: Vec<CategoryGroup>,
    /// 当前展开组下的二级分类（按 common_sort、sort、id）
    pub cats: Vec<Category>,
    /// 当前展开的一级分类 id（None = 全部收起）
    pub expanded: Option<i64>,
    /// 等待二次确认删除的目标
    pub confirm: Option<DelTarget>,
    /// 内嵌新建/改名表单
    pub form: CatForm,
}

/// 新建/改名分类表单。
#[derive(Debug, Default)]
pub struct CatForm {
    /// 是否展开
    pub open: bool,
    /// 改名的一级分类 id（与其余互斥）
    pub edit_group: Option<i64>,
    /// 改名的二级分类 id
    pub edit_cat: Option<i64>,
    /// 新建二级分类时的父组 id（新建一级分类时为 None）
    pub parent_group: Option<i64>,
    /// 名称
    pub name: String,
    /// 校验/保存失败提示（已本地化）
    pub error: Option<String>,
}

impl CatForm {
    /// 是否处于改名态。
    fn is_edit(&self) -> bool {
        self.edit_group.is_some() || self.edit_cat.is_some()
    }

    /// 重置为「新建一级分类」态。
    fn open_new_group(&mut self) {
        *self = Self {
            open: true,
            ..Self::default()
        };
    }

    /// 重置为「新建二级分类」态（挂在 `parent_group` 下）。
    fn open_new_category(&mut self, parent_group: i64) {
        *self = Self {
            open: true,
            parent_group: Some(parent_group),
            ..Self::default()
        };
    }

    /// 重置为「改名一级分类」态。
    fn open_group_rename(&mut self, g: &CategoryGroup) {
        *self = Self {
            open: true,
            edit_group: Some(g.id),
            name: g.name.clone(),
            ..Self::default()
        };
    }

    /// 重置为「改名二级分类」态。
    fn open_category_rename(&mut self, c: &Category) {
        *self = Self {
            open: true,
            edit_cat: Some(c.id),
            name: c.name.clone(),
            ..Self::default()
        };
    }
}

/// 计算把第 `idx` 项上移/下移一位后整段的重新编号方案（sort 从 0 连续编号）。
///
/// 返回 (原下标, 新 sort) 列表（含未变化的项，调用方可按需跳过相同值）；
/// 越界或已在端点时返回 None。
fn move_plan(len: usize, idx: usize, up: bool) -> Option<Vec<(usize, i64)>> {
    if idx >= len {
        return None;
    }
    if up && idx == 0 {
        return None;
    }
    if !up && idx + 1 == len {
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

/// 加载 `categories.expanded` 指向组的二级分类（组已不存在时收起并清空）。
fn load_expanded_cats(conn: &Connection, categories: &mut CategoriesPage) {
    let expanded = categories
        .expanded
        .filter(|id| categories.groups.iter().any(|g| g.id == *id));
    categories.expanded = expanded;
    categories.cats = match expanded {
        Some(id) => CategoryRepo::new(conn)
            .list_categories_by_group(id)
            .unwrap_or_else(|e| {
                log::error!("二级分类加载失败 group_id={id}: {e}");
                Vec::new()
            }),
        None => Vec::new(),
    };
}

/// 组行点击意图（闭包内收集，帧末统一处理）。
enum GroupIntent {
    /// 展开/收起该组
    Toggle(i64),
    /// 改名
    Rename(i64),
    /// 在该组下新建二级分类
    AddCat(i64),
    /// 上移
    MoveUp(i64),
    /// 下移
    MoveDown(i64),
    /// 删除（两击确认）
    Del(i64),
}

/// 二级分类行点击意图。
enum CatIntent {
    Rename(i64),
    MoveUp(i64),
    MoveDown(i64),
    Del(i64),
}

impl super::RstarApp {
    /// 渲染分类管理页。
    pub(super) fn show_categories(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        // 顶栏：返回 + 标题 + 新建一级分类
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.categories);
            if ui.button(format!("＋ {}", s.new_group)).clicked() {
                self.categories.form.open_new_group();
            }
        });
        // 类型 Tab（种子含转账/借贷/系统组，全部给出）
        ui.horizontal(|ui| {
            let tabs = [
                (detail_type::EXPENSE, s.expense),
                (detail_type::INCOME, s.income),
                (detail_type::TRANSFER, s.transfer),
                (detail_type::BORROW, s.type_borrow),
                (detail_type::SYSTEM, s.type_system),
            ];
            for (dt, label) in tabs {
                // 渲染选中态；点击其它 Tab 才切换并重载
                if ui
                    .selectable_label(self.categories.tab == dt, label)
                    .clicked()
                    && self.categories.tab != dt
                {
                    self.categories.tab = dt;
                    self.reload_categories();
                }
            }
        });
        ui.separator();

        // 内嵌表单
        if self.categories.form.open {
            self.category_form(ui, s);
            ui.separator();
        }

        if self.categories.groups.is_empty() {
            ui.add_space(8.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
            return;
        }

        // 一级组列表 + 展开的二级列表。闭包内收集意图，帧末处理（避免借用冲突）。
        // 左到右单行布局：不嵌 right_to_left 子布局（WP-06 验收实测缺陷）。
        let mut g_intent: Option<GroupIntent> = None;
        let mut c_intent: Option<CatIntent> = None;
        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| {
                for g in &self.categories.groups {
                    ui.horizontal(|ui| {
                        let expanded = self.categories.expanded == Some(g.id);
                        if ui
                            .selectable_label(
                                expanded,
                                egui::RichText::new(&g.name).size(15.0).strong(),
                            )
                            .clicked()
                        {
                            g_intent = Some(GroupIntent::Toggle(g.id));
                        }
                        if ui.small_button("＋").clicked() {
                            g_intent = Some(GroupIntent::AddCat(g.id));
                        }
                        if ui.small_button(s.edit).clicked() {
                            g_intent = Some(GroupIntent::Rename(g.id));
                        }
                        if ui.small_button(s.move_up).clicked() {
                            g_intent = Some(GroupIntent::MoveUp(g.id));
                        }
                        if ui.small_button(s.move_down).clicked() {
                            g_intent = Some(GroupIntent::MoveDown(g.id));
                        }
                        let del_label = if self.categories.confirm == Some(DelTarget::Group(g.id)) {
                            s.confirm_delete
                        } else {
                            s.delete
                        };
                        if ui.small_button(del_label).clicked() {
                            g_intent = Some(GroupIntent::Del(g.id));
                        }
                    });
                    // 展开的组：列出其二级分类（缩进一档）
                    if self.categories.expanded == Some(g.id) {
                        for c in &self.categories.cats {
                            ui.horizontal(|ui| {
                                ui.label("　");
                                ui.label(egui::RichText::new(&c.name).size(14.0));
                                if ui.small_button(s.edit).clicked() {
                                    c_intent = Some(CatIntent::Rename(c.id));
                                }
                                if ui.small_button(s.move_up).clicked() {
                                    c_intent = Some(CatIntent::MoveUp(c.id));
                                }
                                if ui.small_button(s.move_down).clicked() {
                                    c_intent = Some(CatIntent::MoveDown(c.id));
                                }
                                let del_label =
                                    if self.categories.confirm == Some(DelTarget::Category(c.id)) {
                                        s.confirm_delete
                                    } else {
                                        s.delete
                                    };
                                if ui.small_button(del_label).clicked() {
                                    c_intent = Some(CatIntent::Del(c.id));
                                }
                            });
                        }
                    }
                    ui.separator();
                }
            });

        // 处理意图
        match g_intent {
            Some(GroupIntent::Toggle(id)) => {
                self.categories.expanded = if self.categories.expanded == Some(id) {
                    None
                } else {
                    Some(id)
                };
                self.reload_expanded_cats();
            }
            Some(GroupIntent::Rename(id)) => {
                if let Some(g) = self.categories.groups.iter().find(|g| g.id == id).cloned() {
                    self.categories.form.open_group_rename(&g);
                }
            }
            Some(GroupIntent::AddCat(id)) => {
                self.categories.confirm = None;
                self.categories.form.open_new_category(id);
            }
            Some(GroupIntent::MoveUp(id)) => self.move_group(id, true),
            Some(GroupIntent::MoveDown(id)) => self.move_group(id, false),
            Some(GroupIntent::Del(id)) => {
                if self.categories.confirm == Some(DelTarget::Group(id)) {
                    // 软删组：repo 级联软删其下全部二级分类
                    if let Err(e) = CategoryRepo::new(&self.conn).soft_delete_group(id) {
                        log::error!("一级分类软删失败 id={id}: {e}");
                        return;
                    }
                    self.reload_categories();
                } else {
                    self.categories.confirm = Some(DelTarget::Group(id));
                    self.categories.form = CatForm::default();
                }
            }
            None => {}
        }
        match c_intent {
            Some(CatIntent::Rename(id)) => {
                if let Some(c) = self.categories.cats.iter().find(|c| c.id == id).cloned() {
                    self.categories.form.open_category_rename(&c);
                }
            }
            Some(CatIntent::MoveUp(id)) => self.move_category(id, true),
            Some(CatIntent::MoveDown(id)) => self.move_category(id, false),
            Some(CatIntent::Del(id)) => {
                if self.categories.confirm == Some(DelTarget::Category(id)) {
                    if let Err(e) = CategoryRepo::new(&self.conn).soft_delete_category(id) {
                        log::error!("二级分类软删失败 id={id}: {e}");
                        return;
                    }
                    self.categories.confirm = None;
                    self.reload_expanded_cats();
                } else {
                    self.categories.confirm = Some(DelTarget::Category(id));
                    self.categories.form = CatForm::default();
                }
            }
            None => {}
        }
    }

    /// 内嵌新建/改名表单。
    fn category_form(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let mut action = None;
        ui.group(|ui| {
            let form = &mut self.categories.form;
            let title = if form.is_edit() {
                s.edit
            } else if form.parent_group.is_some() {
                s.new_category
            } else {
                s.new_group
            };
            ui.label(egui::RichText::new(title).strong());
            ui.horizontal(|ui| {
                ui.label(s.name);
                ui.add(
                    egui::TextEdit::singleline(&mut form.name)
                        .hint_text(s.name_hint)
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
            Some(true) => self.save_category_form(),
            Some(false) => self.categories.form = CatForm::default(),
            None => {}
        }
    }

    /// 保存表单：改名 → update；新建一级/二级 → insert（类型随 Tab / 父组）。
    fn save_category_form(&mut self) {
        let name = self.categories.form.name.trim().to_string();
        if name.is_empty() {
            self.categories.form.error = Some(Msg::EnterName.tr(self.env.lang).to_string());
            return;
        }
        let lang = self.env.lang;
        {
            let super::RstarApp {
                conn,
                book_id,
                categories,
                ..
            } = self;
            let form = &mut categories.form;
            let repo = CategoryRepo::new(conn);
            let res = if let Some(gid) = form.edit_group {
                match categories.groups.iter().find(|g| g.id == gid).cloned() {
                    Some(mut g) => {
                        g.name = name;
                        repo.update_group(&g)
                    }
                    None => {
                        log::error!("改名一级分类失败：列表中找不到 id={gid}");
                        form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                        return;
                    }
                }
            } else if let Some(cid) = form.edit_cat {
                match categories.cats.iter().find(|c| c.id == cid).cloned() {
                    Some(mut c) => {
                        c.name = name;
                        repo.update_category(&c)
                    }
                    None => {
                        log::error!("改名二级分类失败：列表中找不到 id={cid}");
                        form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                        return;
                    }
                }
            } else if let Some(pid) = form.parent_group {
                // 新建二级分类：类型随父组；排序接到该组队尾
                match categories.groups.iter().find(|g| g.id == pid).cloned() {
                    Some(parent) => repo
                        .insert_category(&Category {
                            id: 0,
                            book_id: *book_id,
                            detail_type: parent.detail_type,
                            group_id: pid,
                            icon: None,
                            name,
                            color: None,
                            sort: categories.cats.len() as i64,
                            common_sort: 0,
                            use_count: 0,
                            deleted: false,
                        })
                        .map(|_| ()),
                    None => {
                        log::error!("新建二级分类失败：父组不存在 id={pid}");
                        form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                        return;
                    }
                }
            } else {
                // 新建一级分类：类型随当前 Tab；排序接到队尾
                repo.insert_group(&CategoryGroup {
                    id: 0,
                    book_id: *book_id,
                    detail_type: categories.tab,
                    icon: None,
                    name,
                    color: None,
                    sort: categories.groups.len() as i64,
                    deleted: false,
                })
                .map(|_| ())
            };
            match res {
                Ok(_) => *form = CatForm::default(),
                Err(e) => {
                    log::error!("分类保存失败: {e}");
                    form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                }
            }
        }
        self.reload_categories();
    }

    /// 一级分类上移/下移（整段重编号后逐项 update；详见模块注释）。
    fn move_group(&mut self, id: i64, up: bool) {
        let idx = match self.categories.groups.iter().position(|g| g.id == id) {
            Some(i) => i,
            None => return,
        };
        let Some(plan) = move_plan(self.categories.groups.len(), idx, up) else {
            return;
        };
        let repo = CategoryRepo::new(&self.conn);
        for (orig, sort) in plan {
            let mut g = match self.categories.groups.get(orig).cloned() {
                Some(g) => g,
                None => continue,
            };
            if g.sort == sort {
                continue; // 未变化，跳过写入
            }
            g.sort = sort;
            if let Err(e) = repo.update_group(&g) {
                log::error!("一级分类排序更新失败 id={}: {e}", g.id);
                return;
            }
        }
        self.reload_categories();
    }

    /// 二级分类上移/下移（sort 与 common_sort 同步重编号，保证显示顺序生效）。
    fn move_category(&mut self, id: i64, up: bool) {
        let idx = match self.categories.cats.iter().position(|c| c.id == id) {
            Some(i) => i,
            None => return,
        };
        let Some(plan) = move_plan(self.categories.cats.len(), idx, up) else {
            return;
        };
        let repo = CategoryRepo::new(&self.conn);
        for (orig, sort) in plan {
            let mut c = match self.categories.cats.get(orig).cloned() {
                Some(c) => c,
                None => continue,
            };
            if c.sort == sort && c.common_sort == sort {
                continue; // 未变化，跳过写入
            }
            c.sort = sort;
            c.common_sort = sort;
            if let Err(e) = repo.update_category(&c) {
                log::error!("二级分类排序更新失败 id={}: {e}", c.id);
                return;
            }
        }
        self.reload_expanded_cats();
    }

    /// 分类页数据加载：当前类型的一级组 + 展开组的二级（进入页面 / 切 Tab 时）。
    pub(super) fn reload_categories(&mut self) {
        let super::RstarApp {
            conn,
            book_id,
            categories,
            ..
        } = self;
        match CategoryRepo::new(conn).list_groups(*book_id, categories.tab) {
            Ok(groups) => categories.groups = groups,
            Err(e) => {
                log::error!("一级分类加载失败: {e}");
                categories.groups.clear();
            }
        }
        load_expanded_cats(conn, categories);
        categories.confirm = None;
        categories.form = CatForm::default();
    }

    /// 仅刷新展开组的二级分类（增删改二级后局部重载）。
    pub(super) fn reload_expanded_cats(&mut self) {
        let super::RstarApp {
            conn, categories, ..
        } = self;
        load_expanded_cats(conn, categories);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn move_plan_rejects_ends_and_out_of_range() {
        assert_eq!(move_plan(3, 0, true), None, "首项不可上移");
        assert_eq!(move_plan(3, 2, false), None, "末项不可下移");
        assert_eq!(move_plan(3, 3, true), None, "越界");
        assert_eq!(move_plan(0, 0, true), None, "空段");
    }

    #[test]
    fn move_plan_swaps_adjacent() {
        // 3 项中第 1 项（0 起）上移：新顺序 1,0,2 → 原下标 1 得 sort 0、原下标 0 得 sort 1
        assert_eq!(move_plan(3, 1, true), Some(vec![(1, 0), (0, 1), (2, 2)]));
        // 第 1 项下移：新顺序 0,2,1 → 原下标 2 得 sort 1、原下标 1 得 sort 2
        assert_eq!(move_plan(3, 1, false), Some(vec![(0, 0), (2, 1), (1, 2)]));
    }
}
