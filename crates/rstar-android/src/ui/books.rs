//! 账本管理页（WP-07）：账本列表 / 点击行切换当前账本 / 新建（名称+月起算日+币种）/ 编辑
//! （改名 + month_start）/ 软删（仅非当前账本）；下方附带币种列表（P1：rate 手填）。
//!
//! 币种仓储（CurrencyRepo）已存在于 storage 层，故币种为「列表 + rate 手填编辑」；
//! 人民币（id=0）为基准币（rate_x1000 恒 1000），不提供编辑。汇率一律 ×1000 整数存储。

use eframe::egui;
use rstar_core::i18n::{Msg, Strings};
use rstar_storage::repo::book::{Book, BookRepo};
use rstar_storage::repo::currency::{Currency, CurrencyRepo};
use rstar_storage::seed::RMB_ID;

use super::env::ThemePref;

/// 账本页状态（列表数据 + 内嵌表单 + 汇率编辑）。
#[derive(Debug, Default)]
pub struct BooksPage {
    /// 全部未删账本（按 sort、id）
    pub books: Vec<Book>,
    /// 全部币种（含人民币，按 sort、id）
    pub currencies: Vec<Currency>,
    /// 等待二次确认删除的账本 id
    pub confirm_delete_id: Option<i64>,
    /// 内嵌新建/编辑账本表单
    pub form: BookForm,
    /// 正在编辑汇率的目标（Some = 展开内嵌汇率编辑框）
    pub rate_edit: Option<RateEdit>,
}

/// 新建/编辑账本表单。
#[derive(Debug, Default)]
pub struct BookForm {
    /// 是否展开
    pub open: bool,
    /// 正在编辑的账本 id；None = 新建
    pub editing_id: Option<i64>,
    /// 名称
    pub name: String,
    /// 账单月起算日 1..31
    pub month_start: i32,
    /// 主币种 id（新建默认 0 = 人民币；编辑态不可改，WP-07 只要求改 month_start/名称）
    pub currency_id: i64,
    /// 校验/保存失败提示（已本地化）
    pub error: Option<String>,
}

impl BookForm {
    /// 重置为「新建账本」态（月起算日 1 = 自然月，币种默认人民币）。
    fn open_new(&mut self) {
        *self = Self {
            open: true,
            month_start: 1,
            currency_id: RMB_ID,
            ..Self::default()
        };
    }

    /// 重置为「编辑账本」态（名称 + month_start 可改）。
    fn open_edit(&mut self, b: &Book) {
        *self = Self {
            open: true,
            editing_id: Some(b.id),
            name: b.name.clone(),
            month_start: b.month_start.max(1),
            currency_id: b.currency_id,
            ..Self::default()
        };
    }
}

/// 汇率编辑目标（rate_x1000 = 对人民币汇率 ×1000 的整数，杜绝浮点）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RateEdit {
    /// 币种 id
    pub id: i64,
    /// 编辑中的 rate_x1000
    pub rate_x1000: i64,
}

/// 夹紧月起算日到 1..=31。
fn clamp_month_start(v: i32) -> i32 {
    v.clamp(1, 31)
}

/// 账本行元信息文本：币种代码（查不到时回退显示 id）+ 月起算日。
fn book_meta(b: &Book, currencies: &[Currency], s: &Strings) -> String {
    let code = currencies
        .iter()
        .find(|c| c.id == b.currency_id)
        .map_or_else(|| b.currency_id.to_string(), |c| c.code.clone());
    format!("{} · {} {}", code, s.month_start_day, b.month_start.max(1))
}

impl super::RstarApp {
    /// 渲染账本管理页。
    pub(super) fn show_books(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        // 顶栏：返回 + 标题 + 新建
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.books);
            if ui.button(format!("＋ {}", s.new_book)).clicked() {
                self.books.form.open_new();
            }
        });
        ui.separator();

        // 内嵌账本表单
        if self.books.form.open {
            self.book_form(ui, s);
            ui.separator();
        }

        // 账本列表。点击行（名称）= 切换当前账本；行内编辑/删除按钮走两击确认。
        if self.books.books.is_empty() {
            ui.add_space(8.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
        } else {
            let mut switch_click: Option<i64> = None;
            let mut edit_click: Option<i64> = None;
            let mut del_click: Option<i64> = None;
            egui::ScrollArea::vertical()
                .auto_shrink(false)
                .show(ui, |ui| {
                    for b in &self.books.books {
                        let current = b.id == self.book_id;
                        ui.horizontal(|ui| {
                            // 左到右单行布局：不嵌 right_to_left 子布局（WP-06 验收实测缺陷）
                            if ui
                                .selectable_label(
                                    current,
                                    egui::RichText::new(&b.name).size(15.0).strong(),
                                )
                                .clicked()
                            {
                                switch_click = Some(b.id);
                            }
                            if current {
                                ui.label(egui::RichText::new(s.current_book).weak().size(12.0));
                            }
                            ui.label(
                                egui::RichText::new(book_meta(b, &self.books.currencies, s))
                                    .weak()
                                    .size(12.0),
                            );
                            if ui.small_button(s.edit).clicked() {
                                edit_click = Some(b.id);
                            }
                            // 当前账本禁删（UI 层禁用 + delete_book 双保险）
                            if current {
                                ui.label(
                                    egui::RichText::new(s.cannot_delete_current).weak().small(),
                                );
                            } else {
                                let del_label = if self.books.confirm_delete_id == Some(b.id) {
                                    s.confirm_delete
                                } else {
                                    s.delete
                                };
                                if ui.small_button(del_label).clicked() {
                                    del_click = Some(b.id);
                                }
                            }
                        });
                        ui.separator();
                    }
                });
            // 处理意图
            if let Some(id) = del_click {
                if self.books.confirm_delete_id == Some(id) {
                    self.delete_book(id);
                } else {
                    self.books.confirm_delete_id = Some(id);
                    self.books.form = BookForm::default();
                    self.books.rate_edit = None;
                }
            }
            if let Some(id) = edit_click {
                self.books.confirm_delete_id = None;
                if let Some(b) = self.books.books.iter().find(|b| b.id == id).cloned() {
                    self.books.form.open_edit(&b);
                }
            }
            if let Some(id) = switch_click {
                self.switch_book(id);
            }
        }

        // 币种列表（P1：repo 存在 → 展示 + rate 手填；人民币为基准币不可改）
        ui.separator();
        ui.label(egui::RichText::new(s.currency).strong());
        let mut rate_click: Option<i64> = None;
        for c in &self.books.currencies {
            ui.horizontal(|ui| {
                ui.label(egui::RichText::new(format!("{} {}", c.code, c.name)).size(14.0));
                ui.label(
                    egui::RichText::new(format!("{} = {}", s.rate, c.rate_x1000))
                        .weak()
                        .size(12.0),
                );
                if c.id == RMB_ID {
                    // 基准币：对自身汇率恒为 1（×1000），无编辑意义
                    ui.label(egui::RichText::new("×1000").weak().small());
                } else if ui.small_button(s.edit_rate).clicked() {
                    rate_click = Some(c.id);
                }
            });
        }
        if let Some(id) = rate_click {
            if let Some(c) = self.books.currencies.iter().find(|c| c.id == id).cloned() {
                self.books.rate_edit = Some(RateEdit {
                    id: c.id,
                    rate_x1000: c.rate_x1000,
                });
            }
        }
        // 内嵌汇率编辑框（保存 / 取消）
        if let Some(re) = self.books.rate_edit {
            let mut done = false;
            ui.group(|ui| {
                let mut rate = re.rate_x1000;
                ui.horizontal(|ui| {
                    ui.label(egui::RichText::new(s.rate).strong());
                    ui.add(
                        egui::DragValue::new(&mut rate)
                            .range(1..=100_000_000)
                            .suffix(" ×1000"),
                    );
                    if ui.button(s.save).clicked() {
                        self.books.rate_edit = Some(RateEdit {
                            id: re.id,
                            rate_x1000: rate,
                        });
                        done = true;
                    }
                    if ui.button(s.cancel).clicked() {
                        self.books.rate_edit = None;
                    }
                });
            });
            if done {
                self.save_rate();
            }
        }

        // 主题切换（WP-10a，简单优先：入口放账本页；内存态，重启后回落跟随系统）
        ui.separator();
        ui.label(egui::RichText::new(s.theme).strong());
        ui.horizontal(|ui| {
            for (pref, label) in [
                (ThemePref::FollowSystem, s.theme_follow_system),
                (ThemePref::Light, s.theme_light),
                (ThemePref::Dark, s.theme_dark),
            ] {
                if ui
                    .selectable_label(self.theme_pref == pref, label)
                    .clicked()
                {
                    self.theme_pref = pref;
                }
            }
        });
    }

    /// 内嵌新建/编辑账本表单。
    fn book_form(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let mut action = None;
        ui.group(|ui| {
            let form = &mut self.books.form;
            let title = if form.editing_id.is_some() {
                s.edit
            } else {
                s.new_book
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
            // 月起算日 1..31（账单月窗口由此划定，明细列表/首页汇总共用）
            ui.horizontal(|ui| {
                ui.label(s.month_start_day);
                let mut ms = form.month_start;
                ui.add(egui::DragValue::new(&mut ms).range(1..=31));
                form.month_start = clamp_month_start(ms);
            });
            // 币种：仅新建可选（编辑态 WP-07 只改名称/month_start，币种保持原值）
            if form.editing_id.is_none() {
                ui.label(egui::RichText::new(s.currency).strong());
                let currencies: Vec<(i64, String)> = self
                    .books
                    .currencies
                    .iter()
                    .map(|c| (c.id, c.code.clone()))
                    .collect();
                if currencies.is_empty() {
                    // 币种列表异常时兜底为手填 id（0 = 人民币）
                    let mut cid = form.currency_id;
                    ui.add(egui::DragValue::new(&mut cid).range(0..=1_000_000));
                    form.currency_id = cid;
                } else {
                    ui.horizontal_wrapped(|ui| {
                        for (id, code) in currencies {
                            if ui.selectable_label(form.currency_id == id, code).clicked() {
                                form.currency_id = id;
                            }
                        }
                    });
                }
            }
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
            Some(true) => self.save_book_form(),
            Some(false) => self.books.form = BookForm::default(),
            None => {}
        }
    }

    /// 保存表单：新建 → insert → 切换到新账本；编辑 → update（名称 + month_start）。
    fn save_book_form(&mut self) {
        let name = self.books.form.name.trim().to_string();
        if name.is_empty() {
            self.books.form.error = Some(Msg::EnterName.tr(self.env.lang).to_string());
            return;
        }
        let lang = self.env.lang;
        let mut inserted_id: Option<i64> = None;
        let mut editing_id: Option<i64> = None;
        {
            let super::RstarApp { conn, books, .. } = self;
            let form = &mut books.form;
            let month_start = clamp_month_start(form.month_start);
            let repo = BookRepo::new(conn);
            // 统一返回类型：update → Ok(None)，insert → Ok(新 id)
            let res: Result<Option<i64>, rstar_storage::StorageError> = match form.editing_id {
                Some(id) => {
                    editing_id = Some(id);
                    match books.books.iter().find(|b| b.id == id).cloned() {
                        // 编辑：从加载列表取原值，仅覆盖名称/月起算日（币种保持原值）
                        Some(mut b) => {
                            b.name = name;
                            b.month_start = month_start;
                            repo.update(&b).map(|_| None)
                        }
                        None => {
                            log::error!("编辑账本失败：列表中找不到 id={id}");
                            form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                            return;
                        }
                    }
                }
                None => {
                    // 新建：排序接到队尾；主题/停用/隐藏取默认值
                    let sort = books.books.last().map_or(0, |b| b.sort + 1);
                    repo.insert(&Book {
                        id: 0,
                        name,
                        icon: None,
                        currency_id: form.currency_id,
                        month_start,
                        theme: 0,
                        sort,
                        disabled: false,
                        hidden: false,
                        deleted: false,
                    })
                    .map(Some)
                }
            };
            match res {
                Ok(new_id) => {
                    inserted_id = new_id;
                    *form = BookForm::default();
                }
                Err(e) => {
                    log::error!("账本保存失败: {e}");
                    form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                }
            }
        }
        self.reload_books();
        // 新建成功 → 切换到新账本（WP-07 §账本页 3）
        if let Some(id) = inserted_id {
            self.switch_book(id);
        } else if editing_id == Some(self.book_id) {
            // 编辑的是当前账本：month_start 影响账单月窗口，重载全部页面数据
            self.switch_book(self.book_id);
        }
    }

    /// 软删账本（调用方已两击确认；仅非当前账本可达，双保险再拦一层）。
    fn delete_book(&mut self, id: i64) {
        if id == self.book_id {
            log::error!("当前账本不可删除 id={id}");
            return;
        }
        let repo = BookRepo::new(&self.conn);
        if let Err(e) = repo.soft_delete(id) {
            log::error!("账本软删失败 id={id}: {e}");
            return;
        }
        self.books.confirm_delete_id = None;
        self.reload_books();
    }

    /// 保存汇率编辑（rate_x1000 手填整数；范围已由 DragValue 限制 ≥ 1）。
    fn save_rate(&mut self) {
        let Some(re) = self.books.rate_edit else {
            return;
        };
        {
            let super::RstarApp { conn, books, .. } = self;
            match books.currencies.iter().find(|c| c.id == re.id).cloned() {
                Some(mut c) => {
                    c.rate_x1000 = re.rate_x1000;
                    if let Err(e) = CurrencyRepo::new(conn).update(&c) {
                        log::error!("汇率更新失败 id={}: {e}", c.id);
                    }
                }
                None => log::error!("汇率更新失败：币种不存在 id={}", re.id),
            }
        }
        self.books.rate_edit = None;
        self.reload_books();
    }

    /// 切换当前账本：更新账本四元组并重载全部页面数据。
    ///
    /// 账单月起算日（month_start）变化会改变明细列表/首页汇总的账单月窗口，
    /// 因此 list 的浏览月重置为「含今天的账单月」；记账页分类/账户缓存标记过期
    /// （进页时 on_enter 会重载）。
    pub(super) fn switch_book(&mut self, id: i64) {
        let Some(b) = self.books.books.iter().find(|b| b.id == id).cloned() else {
            log::error!("切换账本失败：找不到 id={id}");
            return;
        };
        self.book_id = b.id;
        self.book_name = b.name.clone();
        self.month_start = b.month_start.max(1) as u32;
        self.book_currency_id = b.currency_id;
        self.list.view_month_start = None;
        self.list.confirm_delete_id = None;
        self.create.loaded_kind = None;
        self.reload_home();
        self.reload_list();
    }

    /// 账本列表 + 币种列表（进入页面时经 repo 加载）。
    pub(super) fn reload_books(&mut self) {
        let super::RstarApp { conn, books, .. } = self;
        match BookRepo::new(conn).list_all() {
            Ok(v) => books.books = v,
            Err(e) => {
                log::error!("账本列表加载失败: {e}");
                books.books.clear();
            }
        }
        // 币种 repo 存在（WP-07 P1）：列表 + rate 手填
        match CurrencyRepo::new(conn).list_all() {
            Ok(v) => books.currencies = v,
            Err(e) => {
                log::error!("币种列表加载失败: {e}");
                books.currencies.clear();
            }
        }
        books.confirm_delete_id = None;
        books.rate_edit = None;
        books.form = BookForm::default();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rstar_core::i18n::{strings, Lang};

    #[test]
    fn month_start_clamped() {
        assert_eq!(clamp_month_start(0), 1);
        assert_eq!(clamp_month_start(1), 1);
        assert_eq!(clamp_month_start(31), 31);
        assert_eq!(clamp_month_start(32), 31);
        assert_eq!(clamp_month_start(-5), 1);
    }

    #[test]
    fn book_meta_shows_code_and_month_start() {
        let s = strings(Lang::Zh);
        let cny = Currency {
            id: 0,
            code: "CNY".into(),
            name: "人民币".into(),
            rate_x1000: 1000,
            enabled: true,
            ..Currency::default()
        };
        let mut b = Book {
            id: 2,
            name: "旅行账本".into(),
            currency_id: 0,
            month_start: 25,
            ..Book::default()
        };
        assert_eq!(
            book_meta(&b, std::slice::from_ref(&cny), s),
            "CNY · 月起算日 25"
        );
        // 查不到币种时回退显示 id
        b.currency_id = 7;
        assert_eq!(book_meta(&b, &[cny], s), "7 · 月起算日 25");
    }
}
