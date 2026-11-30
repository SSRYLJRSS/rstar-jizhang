//! 账户管理页（WP-07）：8 类账户列表 + 净资产合计 + 新建/编辑（同页内嵌表单）+ 两击确认软删。
//!
//! 金额一律 i64 分（ADR-8），初始余额/信用额度复用 [`crate::amount::AmountInput`] 键盘缓冲。
//! 编辑保存不触发余额重算（余额由明细驱动，与原 App 同语义）；软删同样不重算。

use eframe::egui;
use rstar_core::i18n::{Msg, Strings};
use rstar_storage::repo::account::{Account, AccountRepo};

use crate::amount::{format_cents, AmountInput, Key};

/// 账户类型常量：信用卡（schema.rs accounts.type；0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/7借款负债）。
const KIND_CREDIT_CARD: i32 = 2;

/// 账户类型 → 类型标签（越界值按借款负债兜底）。
pub(crate) fn kind_label(kind: i32, s: &Strings) -> &'static str {
    match kind {
        0 => s.kind_cash,
        1 => s.kind_bank_card,
        2 => s.kind_credit_card,
        3 => s.kind_net_asset,
        4 => s.kind_investment,
        5 => s.kind_stored_value,
        6 => s.kind_virtual,
        _ => s.kind_debt,
    }
}

/// 净资产合计：schema 有 include_in_net（原 isInclude）列，按列累计余额。
fn net_total_cents(accounts: &[Account]) -> i64 {
    accounts
        .iter()
        .filter(|a| a.include_in_net)
        .map(|a| a.balance_cents)
        .sum()
}

/// 把金额（分）灌入输入缓冲（编辑回填用）。
///
/// 与 create.rs 的 `push_cents` 同逻辑（该文件属 WP-06 验收范围禁改，故按注释复制）。
fn fill_amount(input: &mut AmountInput, cents: i64) {
    let mut txt = format_cents(cents);
    if txt.contains('.') {
        while txt.ends_with('0') {
            txt.pop();
        }
        if txt.ends_with('.') {
            txt.pop();
        }
    }
    for c in txt.chars() {
        let key = match c {
            '.' => Key::Dot,
            '0'..='9' => Key::Digit(c as u8 - b'0'),
            _ => continue,
        };
        input.push(key);
    }
}

/// 账户页状态（列表数据 + 内嵌新建/编辑表单）。
#[derive(Debug, Default)]
pub struct AccountsPage {
    /// 当前账本未删账户（按 sort、id）
    pub rows: Vec<Account>,
    /// 净资产合计（分；include_in_net 账户的余额和）
    pub net_total: i64,
    /// 等待二次确认删除的账户 id（None = 无；两击确认）
    pub confirm_delete_id: Option<i64>,
    /// 内嵌新建/编辑表单
    pub form: AccountForm,
}

/// 新建/编辑账户表单（同页内嵌面板）。
#[derive(Debug, Default)]
pub struct AccountForm {
    /// 正在编辑的账户 id；None = 新建
    pub editing_id: Option<i64>,
    /// 是否展开表单
    pub open: bool,
    /// 名称
    pub name: String,
    /// 账户类型 0..7
    pub kind: i32,
    /// 初始余额输入（仅新建时展示/生效；内部 i64 分）
    pub balance: AmountInput,
    /// 信用额度输入（仅 kind = 信用卡 时展示；内部 i64 分）
    pub limit: AmountInput,
    /// 是否计入净资产（新账户默认 true，与 schema DEFAULT 1 一致）
    pub include_in_net: bool,
    /// 校验/保存失败提示（已本地化）
    pub error: Option<String>,
}

impl AccountForm {
    /// 重置为「新建」态（include_in_net 默认计入，与原 App 一致）。
    fn open_new(&mut self) {
        *self = Self {
            open: true,
            include_in_net: true,
            ..Self::default()
        };
    }

    /// 回填为「编辑」态：名称/类型/额度/计入净资产可改；余额由明细驱动不回填输入框。
    fn open_edit(&mut self, a: &Account) {
        let mut limit = AmountInput::new();
        if a.kind == KIND_CREDIT_CARD {
            if let Some(cents) = a.limit_cents {
                fill_amount(&mut limit, cents);
            }
        }
        *self = Self {
            editing_id: Some(a.id),
            open: true,
            name: a.name.clone(),
            kind: a.kind,
            limit,
            include_in_net: a.include_in_net,
            ..Self::default()
        };
    }
}

impl super::RstarApp {
    /// 渲染账户管理页。
    pub(super) fn show_accounts(&mut self, ui: &mut egui::Ui) {
        let s = self.strings();
        // 顶栏：返回 + 标题 + 新建入口
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.accounts);
            if ui.button(format!("＋ {}", s.new_account)).clicked() {
                self.accounts.form.open_new();
            }
        });
        // 净资产合计行（include_in_net 账户的余额和）
        ui.label(
            egui::RichText::new(format!(
                "{}: {}",
                s.net_assets,
                format_cents(self.accounts.net_total)
            ))
            .size(16.0)
            .strong(),
        );
        ui.separator();

        // 内嵌表单
        if self.accounts.form.open {
            self.account_form(ui, s);
            ui.separator();
        }

        if self.accounts.rows.is_empty() {
            ui.add_space(8.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
            return;
        }

        // 列表。闭包内只读数据、收集点击意图，返回后再改状态（避免借用冲突）。
        // 布局为左到右单行 horizontal：不嵌 right_to_left 子布局（WP-06 验收实测缺陷）。
        let mut edit_click: Option<i64> = None;
        let mut del_click: Option<i64> = None;
        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| {
                for a in &self.accounts.rows {
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(&a.name).size(15.0).strong());
                        ui.label(egui::RichText::new(kind_label(a.kind, s)).weak().size(12.0));
                        ui.label(
                            egui::RichText::new(format_cents(a.balance_cents))
                                .size(14.0)
                                .strong(),
                        );
                        if ui.small_button(s.edit).clicked() {
                            edit_click = Some(a.id);
                        }
                        let del_label = if self.accounts.confirm_delete_id == Some(a.id) {
                            s.confirm_delete
                        } else {
                            s.delete
                        };
                        if ui.small_button(del_label).clicked() {
                            del_click = Some(a.id);
                        }
                    });
                    ui.separator();
                }
            });

        // 处理点击意图
        if let Some(id) = del_click {
            if self.accounts.confirm_delete_id == Some(id) {
                self.delete_account(id);
            } else {
                self.accounts.confirm_delete_id = Some(id);
                self.accounts.form.open = false;
            }
        }
        if let Some(id) = edit_click {
            self.accounts.confirm_delete_id = None;
            if let Some(a) = self.accounts.rows.iter().find(|a| a.id == id).cloned() {
                self.accounts.form.open_edit(&a);
            }
        }
    }

    /// 内嵌新建/编辑表单。保存/取消意图收集后交给宿主处理（repo 操作需要 &mut self）。
    fn account_form(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let mut action = None;
        ui.group(|ui| {
            let form = &mut self.accounts.form;
            let title = if form.editing_id.is_some() {
                s.edit_account
            } else {
                s.new_account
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
            // 类型选择（8 类横向 chips）
            ui.label(egui::RichText::new(s.account_kind).strong());
            ui.horizontal_wrapped(|ui| {
                for kind in 0..8 {
                    if ui
                        .selectable_label(form.kind == kind, kind_label(kind, s))
                        .clicked()
                    {
                        form.kind = kind;
                    }
                }
            });
            if form.editing_id.is_none() {
                // 初始余额（仅新建；复用金额键盘缓冲）
                ui.horizontal(|ui| {
                    ui.label(s.initial_balance);
                    ui.label(
                        egui::RichText::new(format!("{} {}", form.balance.display(), s.yuan))
                            .size(18.0)
                            .strong(),
                    );
                });
                compact_pad(ui, "account_balance_pad", &mut form.balance);
            } else {
                ui.label(egui::RichText::new(s.balance_by_details).weak().small());
            }
            // 信用额度：有列（limit_cents）且类型为信用卡才显示
            if form.kind == KIND_CREDIT_CARD {
                ui.horizontal(|ui| {
                    ui.label(s.credit_limit);
                    ui.label(
                        egui::RichText::new(format!("{} {}", form.limit.display(), s.yuan))
                            .size(18.0)
                            .strong(),
                    );
                });
                compact_pad(ui, "account_limit_pad", &mut form.limit);
            }
            ui.checkbox(&mut form.include_in_net, s.include_in_net);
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
            Some(true) => self.save_account_form(),
            Some(false) => self.accounts.form = AccountForm::default(),
            None => {}
        }
    }

    /// 保存表单：新建 → insert；编辑 → update（只改名称/类型/额度/计入净资产；
    /// 余额保持缓存值且不触发重算——余额由明细驱动，与原 App 同语义）。
    fn save_account_form(&mut self) {
        let name = self.accounts.form.name.trim().to_string();
        if name.is_empty() {
            self.accounts.form.error = Some(Msg::EnterName.tr(self.env.lang).to_string());
            return;
        }
        let lang = self.env.lang;
        {
            let super::RstarApp {
                conn,
                book_id,
                book_currency_id,
                accounts,
                ..
            } = self;
            let form = &mut accounts.form;
            let repo = AccountRepo::new(conn);
            let res = match form.editing_id {
                Some(id) => match accounts.rows.iter().find(|a| a.id == id).cloned() {
                    // 编辑：从加载列表取原值全量 update，仅覆盖表单可编辑字段
                    Some(mut a) => {
                        a.name = name;
                        a.kind = form.kind;
                        a.include_in_net = form.include_in_net;
                        a.limit_cents = limit_cents_of(form);
                        repo.update(&a)
                    }
                    None => {
                        log::error!("编辑账户失败：列表中找不到 id={id}");
                        form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                        return;
                    }
                },
                None => {
                    // 新建：余额取初始余额输入（非负）；排序接到队尾；币种随当前账本
                    let sort = accounts.rows.last().map_or(0, |a| a.sort + 1);
                    repo.insert(&Account {
                        id: 0,
                        book_id: *book_id,
                        books_json: None,
                        kind: form.kind,
                        name,
                        icon: None,
                        icon_res: None,
                        currency_id: *book_currency_id,
                        balance_cents: form.balance.cents(),
                        opening_balance_cents: form.balance.cents(),
                        limit_cents: limit_cents_of(form),
                        max_limit_cents: None,
                        billing_date: None,
                        repay_date: None,
                        repay_day_type: None,
                        include_in_net: form.include_in_net,
                        hide_type: 0,
                        delete_state: 0,
                        card_num: None,
                        other_info: None,
                        remark: None,
                        sort,
                        expire_date: None,
                        recent_used_at: None,
                        deleted: false,
                    })
                    .map(|_| ())
                }
            };
            match res {
                Ok(_) => *form = AccountForm::default(),
                Err(e) => {
                    log::error!("账户保存失败: {e}");
                    form.error = Some(Msg::SaveFailed.tr(lang).to_string());
                }
            }
        }
        self.reload_accounts();
    }

    /// 软删账户（调用方已两击确认）。
    ///
    /// 与原 App 同语义：删除不触发余额重算——历史明细保留，账户从列表移除。
    fn delete_account(&mut self, id: i64) {
        let repo = AccountRepo::new(&self.conn);
        if let Err(e) = repo.soft_delete(id) {
            log::error!("账户软删失败 id={id}: {e}");
            return;
        }
        self.accounts.confirm_delete_id = None;
        self.reload_accounts();
    }

    /// 账户列表 + 净资产合计（进入页面时经 repo 加载）。
    pub(super) fn reload_accounts(&mut self) {
        let super::RstarApp {
            conn,
            book_id,
            accounts,
            ..
        } = self;
        match AccountRepo::new(conn).list_by_book(*book_id) {
            Ok(rows) => {
                accounts.net_total = net_total_cents(&rows);
                accounts.rows = rows;
            }
            Err(e) => {
                log::error!("账户列表加载失败: {e}");
                accounts.rows.clear();
                accounts.net_total = 0;
            }
        }
        accounts.confirm_delete_id = None;
        accounts.form = AccountForm::default();
    }
}

/// 信用卡额度取值：仅信用卡且输入 > 0 时写入（其余情形存 NULL，与列语义一致）。
fn limit_cents_of(form: &AccountForm) -> Option<i64> {
    if form.kind == KIND_CREDIT_CARD {
        let cents = form.limit.cents();
        if cents > 0 {
            return Some(cents);
        }
    }
    None
}

/// 紧凑数字键盘（0-9 / 小数点 / 退格），供表单金额缓冲输入。
fn compact_pad(ui: &mut egui::Ui, id: &str, input: &mut AmountInput) {
    let rows: [[&str; 3]; 4] = [
        ["7", "8", "9"],
        ["4", "5", "6"],
        ["1", "2", "3"],
        ["0", ".", "⌫"],
    ];
    egui::Grid::new(id)
        .min_col_width(64.0)
        .spacing([6.0, 6.0])
        .show(ui, |ui| {
            for row in rows {
                for label in row {
                    let btn = egui::Button::new(egui::RichText::new(label).size(16.0))
                        .min_size(egui::vec2(64.0, 40.0));
                    if ui.add(btn).clicked() {
                        let key = match label {
                            "." => Key::Dot,
                            "⌫" => Key::Backspace,
                            d => d.parse::<u8>().map_or(Key::Backspace, Key::Digit),
                        };
                        input.push(key);
                    }
                }
                ui.end_row();
            }
        });
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use rstar_core::i18n::{strings, Lang};

    /// 合成账户快捷构造（测试数据，不触库）。
    fn account(id: i64, balance: i64, include: bool) -> Account {
        Account {
            id,
            balance_cents: balance,
            include_in_net: include,
            ..Account::default()
        }
    }

    #[test]
    fn kind_labels_cover_all_kinds() {
        let s = strings(Lang::Zh);
        for kind in 0..8 {
            assert!(!kind_label(kind, s).is_empty(), "kind {kind} 缺标签");
        }
        // 越界值按借款负债兜底
        assert_eq!(kind_label(9, s), s.kind_debt);
    }

    #[test]
    fn net_total_only_counts_included_accounts() {
        let rows = [
            account(1, 10_000, true),
            account(2, -2_500, true),
            account(3, 999_999, false),
        ];
        assert_eq!(net_total_cents(&rows), 7_500);
        assert_eq!(net_total_cents(&[]), 0);
    }

    #[test]
    fn fill_amount_roundtrip() {
        let mut input = AmountInput::new();
        fill_amount(&mut input, 12_345);
        assert_eq!(input.cents(), 12_345);
        let mut zero = AmountInput::new();
        fill_amount(&mut zero, 0);
        assert_eq!(zero.cents(), 0);
    }

    #[test]
    fn limit_only_for_credit_card() {
        let mut form = AccountForm {
            kind: KIND_CREDIT_CARD,
            ..AccountForm::default()
        };
        fill_amount(&mut form.limit, 50_000);
        assert_eq!(limit_cents_of(&form), Some(50_000));
        // 非信用卡：有输入也不写额度
        form.kind = 0;
        assert_eq!(limit_cents_of(&form), None);
        // 信用卡但额度为 0：存 NULL
        form.kind = KIND_CREDIT_CARD;
        form.limit = AmountInput::new();
        assert_eq!(limit_cents_of(&form), None);
    }
}
