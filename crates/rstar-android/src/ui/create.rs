//! 记账创建页（WP-05 §2）：类型切换 / 自绘金额键盘 / 二级分类 / 账户 / 时间 / 备注。
//!
//! WP-10c 扩展：
//! - 类型档位增加「借贷」（detail_type=BORROW=3），借入/借出/还款/收款按「借贷」组下
//!   二级分类名区分，金额方向映射见 [`super::list::borrow_sign`] 与 storage 层
//!   `recalc_balance`（同口径：借入/收款 +、借出/还款 −）；
//! - 金额旁增加币种选择 chips，选中非基准币时按 `rate_x1000` 换算本位币入库
//!   （换算纯函数见本模块 [`to_base_cents`] / [`currency_amount_fields`]）。
//!
//! 本页只做展示与输入状态管理；入库在 [`super::RstarApp::save_draft`]（含余额重算）。

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::{Msg, Strings};
use rstar_storage::repo::account::Account;
use rstar_storage::repo::category::{Category, CategoryGroup};
use rstar_storage::repo::currency::Currency;
use rstar_storage::repo::detail::Detail;
use rstar_storage::seed::RMB_ID;

use crate::amount::{format_cents, Key};

/// 主题色（保存键 / 选中描边）。
const ACCENT: egui::Color32 = egui::Color32::from_rgb(0x2C, 0x7A, 0xD9);

/// 页面动作（由 [`CreatePage::show`] 返回给宿主处理）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    /// 点击「返回」。
    Back,
    /// 点击「保存」。
    Save,
}

/// 记账页类型档位（WP-10c）：在支出/收入/转账之外增加借贷档。
///
/// 不直接复用 [`rstar_core::BillKind`]：借贷（detail_type=BORROW）的资金方向由
/// 二级分类名决定（借入/收款流入、借出/还款流出），不属于单一方向语义；
/// 且 core 层枚举被自动记账引擎按三方向编码（autoparse `kind_as_u8`）冻结，不宜扩充。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryKind {
    /// 支出
    Expense,
    /// 收入
    Income,
    /// 转账（账户之间）
    Transfer,
    /// 借贷（借入/借出/还款/收款，按「借贷」组下二级分类名区分）
    Loan,
}

/// 记一笔页的待入库草稿（已通过基础校验）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DraftInput {
    /// 存储类型常量（[`rstar_core::detail_type`]：0支出/1收入/2转账/3借贷）
    pub detail_type: i32,
    /// 金额（分，恒为正；语义 = 所选币种的原币金额，入库前由 save_draft 换算基准币）
    pub amount_cents: i64,
    /// 一级分类 id（转账为 None）
    pub group_id: Option<i64>,
    /// 二级分类 id（转账为 None）
    pub category_id: Option<i64>,
    /// 账户 id
    pub account_id: i64,
    /// 转入账户 id（仅转账）
    pub target_account_id: Option<i64>,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 备注（空串归一化为 None）
    pub remark: Option<String>,
}

/// 记一笔页状态。
#[derive(Debug)]
pub struct CreatePage {
    /// 类型档位 Tab（WP-10c：支出/收入/转账/借贷四档）
    pub kind: EntryKind,
    /// 当前已加载分类/账户缓存对应的类型（None = 未加载）
    pub loaded_kind: Option<EntryKind>,
    /// 金额键盘输入（内部 i64 分）
    pub amount: crate::amount::AmountInput,
    /// 一级分类（当前类型下）
    pub groups: Vec<CategoryGroup>,
    /// 二级分类（当前类型下，按 group_id 过滤展示）
    pub cats: Vec<Category>,
    /// 账户列表（当前账本）
    pub accounts: Vec<Account>,
    /// 选中的一级分类
    pub selected_group: Option<i64>,
    /// 选中的二级分类
    pub selected_category: Option<i64>,
    /// 选中的转出账户
    pub account_id: Option<i64>,
    /// 选中的转入账户（仅转账）
    pub target_account_id: Option<i64>,
    /// 时间编辑器（默认当前，可改年月日时分）
    pub editor: crate::timefmt::TimeEditor,
    /// 备注
    pub remark: String,
    /// 校验/保存失败的提示文案（已本地化）
    pub error: Option<String>,
    /// 编辑流（WP-06）：正在编辑的明细 id；None = 新建
    pub editing_id: Option<i64>,
    /// 币种缓存（WP-10c：金额旁 chips；CurrencyRepo 全量未删）
    pub currencies: Vec<Currency>,
    /// 选中的币种 id（默认当前账本币种；入库时非基准币按 rate_x1000 换算）
    pub selected_currency: i64,
    /// 当前账本币种 id（reload 时由宿主写入，chips 默认选中与失效回落用）
    pub book_currency_id: i64,
}

impl CreatePage {
    /// 新建（以 `now_ms` 初始化时间编辑器；币种缓存由 reload 填充）。
    pub fn new(now_ms: i64, offset_ms: i64) -> Self {
        Self {
            kind: EntryKind::Expense,
            loaded_kind: None,
            amount: crate::amount::AmountInput::new(),
            groups: Vec::new(),
            cats: Vec::new(),
            accounts: Vec::new(),
            selected_group: None,
            selected_category: None,
            account_id: None,
            target_account_id: None,
            editor: crate::timefmt::TimeEditor::new(now_ms, offset_ms),
            remark: String::new(),
            error: None,
            editing_id: None,
            currencies: Vec::new(),
            selected_currency: RMB_ID,
            book_currency_id: RMB_ID,
        }
    }

    /// 编辑回填（WP-06）：按已读出的明细设置各输入状态，`editing_id` 置为该明细 id。
    ///
    /// 调用方需保证分类/账户缓存已按该明细类型加载完毕（先设 `kind` 再 reload），
    /// 且明细类型为支出/收入/转账（借贷/系统行不进编辑流，由调用方拦截）。
    pub fn prefill(&mut self, d: &Detail, offset_ms: i64) {
        self.kind = match d.detail_type {
            detail_type::EXPENSE => EntryKind::Expense,
            detail_type::INCOME => EntryKind::Income,
            detail_type::TRANSFER => EntryKind::Transfer,
            _ => self.kind,
        };
        self.amount = crate::amount::AmountInput::new();
        // 币种回填（WP-10c）：原币明细回填「原币金额 + 选中该币种」，保存时按当前汇率
        // 重新换算基准币（汇率若已改动，金额随之更新——语义为「按当前汇率重记」）；
        // 基准币明细 / 币种已不存在（缓存中查不到，如已删币种）→ 回落基准币，回填基准币金额。
        let (push_cents, currency_sel) = match d.currency_amount_cents {
            Some(orig)
                if d.currency_id != RMB_ID
                    && self.currencies.iter().any(|c| c.id == d.currency_id) =>
            {
                (orig, d.currency_id)
            }
            _ => (d.amount_cents, RMB_ID),
        };
        self.selected_currency = currency_sel;
        self.push_cents(push_cents);
        self.selected_group = d.group_id;
        self.selected_category = d.category_id;
        // 二级分类已被删除时不再回填（避免脏引用）
        if !self
            .cats
            .iter()
            .any(|c| Some(c.id) == self.selected_category)
        {
            self.selected_category = None;
        }
        self.account_id = d.account_id;
        self.target_account_id = d.target_account_id;
        self.editor = crate::timefmt::TimeEditor::new(d.time_ms, offset_ms);
        self.remark = d.remark.clone().unwrap_or_default();
        self.error = None;
        self.editing_id = Some(d.id);
    }

    /// 把金额（分）灌入输入缓冲（编辑回填用）：规范化成元文本后逐键压入。
    ///
    /// 明细金额不变量为非负（存储层保证）；`format_cents` 只产生 0-9 / '.' / '-'，
    /// 负号防御性跳过。
    fn push_cents(&mut self, cents: i64) {
        let mut txt = crate::amount::format_cents(cents);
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
            self.amount.push(key);
        }
    }

    /// 组装待入库草稿；不满足基础校验时返回 [`Msg`]。
    ///
    /// 注意：`amount_cents` 为**所选币种的原币金额**；基准币换算在 save_draft 里做
    /// （需要币种缓存与汇率，见 [`currency_amount_fields`]）。
    pub fn build_draft(&self) -> Result<DraftInput, Msg> {
        let amount_cents = self.amount.cents();
        if amount_cents <= 0 {
            return Err(Msg::EnterAmount);
        }
        let account_id = self.account_id.ok_or(Msg::SelectAccount)?;
        let detail_type = match self.kind {
            EntryKind::Expense => detail_type::EXPENSE,
            EntryKind::Income => detail_type::INCOME,
            EntryKind::Transfer => detail_type::TRANSFER,
            EntryKind::Loan => {
                // 借贷必须有二级分类：资金方向按分类名映射（借入/收款 +、借出/还款 −），
                // 缺分类会导致余额零影响，故拦截。
                if self.selected_category.is_none() {
                    return Err(Msg::SelectCategory);
                }
                detail_type::BORROW
            }
        };
        let transfer = self.kind == EntryKind::Transfer;
        let target_account_id = if transfer {
            let t = self.target_account_id.ok_or(Msg::SelectTargetAccount)?;
            if t == account_id {
                return Err(Msg::SameAccounts);
            }
            Some(t)
        } else {
            None
        };
        let remark = {
            let t = self.remark.trim();
            if t.is_empty() {
                None
            } else {
                Some(t.to_string())
            }
        };
        Ok(DraftInput {
            detail_type,
            amount_cents,
            group_id: if transfer { None } else { self.selected_group },
            category_id: if transfer {
                None
            } else {
                self.selected_category
            },
            account_id,
            target_account_id,
            time_ms: self.editor.value_ms(),
            remark,
        })
    }

    /// 当前类型对应的 `detail_type` 存储常量（reload 分类缓存用）。
    pub fn storage_type(&self) -> i32 {
        match self.kind {
            EntryKind::Expense => detail_type::EXPENSE,
            EntryKind::Income => detail_type::INCOME,
            EntryKind::Transfer => detail_type::TRANSFER,
            EntryKind::Loan => detail_type::BORROW,
        }
    }

    /// 当前选中一级分类下的二级分类子集。
    pub fn visible_categories(&self) -> Vec<Category> {
        self.cats
            .iter()
            .filter(|c| Some(c.group_id) == self.selected_group)
            .cloned()
            .collect()
    }

    /// 渲染整页。返回触发的 [`Action`]。
    pub fn show(&mut self, ui: &mut egui::Ui, s: &Strings) -> Option<Action> {
        let mut action = None;

        // 底部停靠：金额键盘常驻全行可见。
        // （原先 Grid 放在 bottom_up 布局里，后 3 行会被推出屏幕外，0-6/./± 无法点按）
        egui::Panel::bottom("amount_pad").show(ui, |ui| {
            self.keyboard(ui, s);
        });

        // 顶栏（WP-10c 起拆两行）：返回 + 保存一行；类型 Tab 独占一行（增至 4 档后
        // 单行放不下，wrapped 可换行——horizontal 内禁嵌 right_to_left，见布局红线）。
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                action = Some(Action::Back);
            }
            if ui
                .add(
                    egui::Button::new(egui::RichText::new(s.save).strong())
                        .fill(ACCENT)
                        .min_size(egui::vec2(72.0, 36.0)),
                )
                .clicked()
            {
                action = Some(Action::Save);
            }
        });
        self.type_tabs(ui, s);

        // 金额大字（回显输入缓冲；内部 i64 分，禁止 f64）
        ui.add_space(2.0);
        ui.label(
            egui::RichText::new(format!("{} {}", self.amount.display(), s.yuan))
                .size(32.0)
                .strong(),
        );

        // 币种选择 chips（WP-10c）：默认当前账本币种；选中非基准币时按 rate_x1000
        // 换算基准币入库，此处只做「≈ 基准币约值」展示提示（换算入库在 save_draft）。
        if !self.currencies.is_empty() {
            ui.horizontal_wrapped(|ui| {
                ui.label(egui::RichText::new(s.currency).weak().size(12.0));
                for c in &self.currencies {
                    if ui
                        .selectable_label(
                            self.selected_currency == c.id,
                            egui::RichText::new(&c.code).size(13.0),
                        )
                        .clicked()
                    {
                        self.selected_currency = c.id;
                    }
                }
                // 非基准币：按当前汇率换算的基准币约值（整型换算，除法截断见 to_base_cents）
                if self.selected_currency != RMB_ID {
                    if let Some(c) = self
                        .currencies
                        .iter()
                        .find(|c| c.id == self.selected_currency)
                    {
                        if let Some(base) = to_base_cents(self.amount.cents(), c.rate_x1000) {
                            ui.label(
                                egui::RichText::new(format!("≈ {} {}", format_cents(base), s.yuan))
                                    .weak()
                                    .size(12.0),
                            );
                        }
                    }
                }
            });
        }

        // 分类（转账无分类；借贷显示「借贷」组下的借入/借出/还款/收款）
        if self.kind != EntryKind::Transfer {
            self.category_section(ui, s);
        }

        // 账户 / 转入账户
        self.account_section(ui, s);

        // 时间 / 备注 / 错误提示
        self.time_section(ui, s);
        ui.add_space(4.0);
        ui.add(
            egui::TextEdit::singleline(&mut self.remark)
                .hint_text(s.remark_hint)
                .desired_width(ui.available_width()),
        );
        if let Some(err) = &self.error {
            ui.label(egui::RichText::new(err).color(egui::Color32::RED));
        }

        action
    }

    fn type_tabs(&mut self, ui: &mut egui::Ui, s: &Strings) {
        // 借贷档复用明细类型标签文案（s.type_borrow = 借贷/Loan）
        let tabs = [
            (EntryKind::Expense, s.expense),
            (EntryKind::Income, s.income),
            (EntryKind::Transfer, s.transfer),
            (EntryKind::Loan, s.type_borrow),
        ];
        egui::ScrollArea::horizontal().show(ui, |ui| {
            ui.horizontal(|ui| {
                for (kind, label) in tabs {
                    if ui
                        .selectable_label(self.kind == kind, egui::RichText::new(label).size(16.0))
                        .clicked()
                        && self.kind != kind
                    {
                        self.kind = kind;
                        self.error = None;
                    }
                }
            });
        });
    }

    fn category_section(&mut self, ui: &mut egui::Ui, s: &Strings) {
        ui.separator();
        ui.label(egui::RichText::new(s.category).strong());

        // 一级分类（横向滚动 chips）
        let groups: Vec<(i64, String)> =
            self.groups.iter().map(|g| (g.id, g.name.clone())).collect();
        egui::ScrollArea::horizontal().show(ui, |ui| {
            ui.horizontal(|ui| {
                for (id, name) in groups {
                    if ui
                        .selectable_label(
                            self.selected_group == Some(id),
                            egui::RichText::new(name).size(14.0),
                        )
                        .clicked()
                        && self.selected_group != Some(id)
                    {
                        self.selected_group = Some(id);
                        self.selected_category = None;
                    }
                }
            });
        });

        // 二级分类（4 列网格；icon 先用色块底色，图标库 WP-10）
        let cats = self.visible_categories();
        egui::Grid::new("category_grid")
            .min_col_width(74.0)
            .spacing([6.0, 6.0])
            .show(ui, |ui| {
                for (i, c) in cats.iter().enumerate() {
                    let sel = self.selected_category == Some(c.id);
                    let btn = egui::Button::new(egui::RichText::new(&c.name).size(13.0))
                        .min_size(egui::vec2(72.0, 46.0))
                        .fill(chip_color(c.color.as_deref(), &c.name))
                        .stroke(if sel {
                            egui::Stroke::new(2.0, ACCENT)
                        } else {
                            egui::Stroke::NONE
                        });
                    if ui.add(btn).clicked() {
                        self.selected_category = Some(c.id);
                    }
                    if (i + 1) % 4 == 0 {
                        ui.end_row();
                    }
                }
            });
    }

    fn account_section(&mut self, ui: &mut egui::Ui, s: &Strings) {
        ui.separator();
        ui.label(egui::RichText::new(s.account).strong());
        self.account_row(ui, s, false);
        if self.kind == EntryKind::Transfer {
            ui.add_space(2.0);
            ui.label(egui::RichText::new(s.to_account).strong());
            self.account_row(ui, s, true);
        }
    }

    /// 单行账户选择；`target = true` 表示「转入账户」行。
    fn account_row(&mut self, ui: &mut egui::Ui, s: &Strings, target: bool) {
        let accounts: Vec<(i64, String)> = self
            .accounts
            .iter()
            .map(|a| (a.id, a.name.clone()))
            .collect();
        if accounts.is_empty() {
            ui.label(egui::RichText::new(s.select_account).weak());
            return;
        }
        ui.horizontal_wrapped(|ui| {
            for (id, name) in accounts {
                let current = if target {
                    self.target_account_id
                } else {
                    self.account_id
                };
                if ui
                    .selectable_label(current == Some(id), egui::RichText::new(name).size(14.0))
                    .clicked()
                {
                    if target {
                        self.target_account_id = Some(id);
                    } else {
                        self.account_id = Some(id);
                    }
                }
            }
        });
    }

    fn time_section(&mut self, ui: &mut egui::Ui, s: &Strings) {
        ui.separator();
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(s.time).strong());
            let f = self.editor.fields();
            let mut y = f.year;
            let mut mo = f.month as i32;
            let mut d = f.day as i32;
            let mut h = f.hour as i32;
            let mut mi = f.minute as i32;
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
            ui.add(
                egui::DragValue::new(&mut h)
                    .range(0..=23)
                    .prefix(format!("{} ", s.hour)),
            );
            ui.add(
                egui::DragValue::new(&mut mi)
                    .range(0..=59)
                    .prefix(format!("{} ", s.minute)),
            );
            self.editor.set_year(y);
            self.editor.set_month(mo);
            self.editor.set_day(d);
            self.editor.set_hour(h);
            self.editor.set_minute(mi);
            if ui.button(s.reset_time).clicked() {
                self.editor.reset(crate::timefmt::now_utc_ms());
            }
        });
    }

    /// 自绘金额键盘（0-9 / 小数点 / 退格 / ± 收支切换；WP-05 §2）。
    fn keyboard(&mut self, ui: &mut egui::Ui, s: &Strings) {
        let rows: [[&str; 4]; 4] = [
            ["7", "8", "9", s.key_backspace],
            ["4", "5", "6", s.key_sign],
            ["1", "2", "3", ""],
            ["0", ".", "", ""],
        ];
        egui::Grid::new("amount_pad")
            .min_col_width(80.0)
            .spacing([6.0, 6.0])
            .show(ui, |ui| {
                for row in rows {
                    for label in row {
                        if label.is_empty() {
                            ui.label("");
                            continue;
                        }
                        let btn = egui::Button::new(egui::RichText::new(label).size(20.0))
                            .min_size(egui::vec2(80.0, 52.0));
                        if ui.add(btn).clicked() {
                            self.on_key(label, s);
                        }
                    }
                    ui.end_row();
                }
            });
    }

    /// 键盘按键分发（± 在支出/收入间切换；转账/借贷态无操作——借贷方向由分类名决定）。
    fn on_key(&mut self, label: &str, s: &Strings) {
        if label == s.key_sign {
            self.kind = match self.kind {
                EntryKind::Expense => EntryKind::Income,
                EntryKind::Income => EntryKind::Expense,
                EntryKind::Transfer => EntryKind::Transfer,
                EntryKind::Loan => EntryKind::Loan,
            };
            return;
        }
        let key = match label {
            "." => Key::Dot,
            l if l == s.key_backspace => Key::Backspace,
            l => l.parse::<u8>().map(Key::Digit).unwrap_or(Key::Backspace),
        };
        self.amount.push(key);
    }
}

/// 分类色块底色：`#RRGGBB` 直读，否则按名称哈希出稳定淡色。
fn chip_color(color: Option<&str>, name: &str) -> egui::Color32 {
    if let Some(c) = color.and_then(parse_hex_color) {
        return c;
    }
    let mut h: u32 = 0;
    for b in name.bytes() {
        h = h.wrapping_mul(31).wrapping_add(u32::from(b));
    }
    egui::Color32::from_rgb(
        100 + (h % 120) as u8,
        100 + ((h >> 8) % 120) as u8,
        100 + ((h >> 16) % 120) as u8,
    )
}

/// 解析 `#RRGGBB` / `RRGGBB`。
fn parse_hex_color(hex: &str) -> Option<egui::Color32> {
    let s = hex.strip_prefix('#').unwrap_or(hex);
    if s.len() != 6 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let v = u32::from_str_radix(s, 16).ok()?;
    Some(egui::Color32::from_rgb(
        (v >> 16) as u8,
        (v >> 8) as u8,
        v as u8,
    ))
}

/// 原币金额（分）→ 基准币（人民币）金额（分）（WP-10c，口径与 csvio 导入一致）。
///
/// `rate_x1000` = 1 原币单位兑人民币 ×1000（如 USD=7210 → $1 = ¥7.21）。
/// 计算 `amount × rate / 1000`：i128 中间量防溢出；最终除法**截断 toward zero**
/// （金额恒正即向下取整），误差 < 1 分——换取全程整型无浮点（ADR-8）。
/// 溢出超 i64 时返回 `None`（调用方报「金额超出上限」）。
pub(crate) fn to_base_cents(currency_amount_cents: i64, rate_x1000: i64) -> Option<i64> {
    let base = i128::from(currency_amount_cents) * i128::from(rate_x1000) / 1000;
    i64::try_from(base).ok()
}

/// 记账入库的币种字段组合（WP-10c）。
///
/// 返回 `(基准币金额分, 原币金额分, 币种 id, 汇率×1000)`；`None` = 换算溢出。
/// 口径：**基准币 = 人民币（id=0）**——与 csvio 导入、汇率表（rate_x1000 对人民币）
/// 全局一致；「当前账本币种」仅作为 chips 默认选中项（对人民币账本两者无差异，
/// 口径说明见 WP-10c 报告）。
/// - 选中基准币：原币即基准币，`currency_amount=None`、rate=1000（与既有本位币明细一致）；
/// - 选中其它币种：基准币金额 = 原币 × rate / 1000（[`to_base_cents`]），并记录原币与汇率；
/// - 汇率缺失或 ≤0：防御性按 1:1 处理（正常数据不会出现，账本页已保证 rate ≥ 1）。
pub(crate) fn currency_amount_fields(
    base_currency_id: i64,
    selected_currency_id: i64,
    input_cents: i64,
    rate_x1000: Option<i64>,
) -> Option<(i64, Option<i64>, i64, i64)> {
    let rate = rate_x1000.filter(|r| *r > 0).unwrap_or(1000);
    if selected_currency_id == base_currency_id {
        return Some((input_cents, None, base_currency_id, 1000));
    }
    let base = to_base_cents(input_cents, rate)?;
    Some((base, Some(input_cents), selected_currency_id, rate))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn to_base_cents_converts_and_truncates() {
        // $7.21 × 7.21 = ¥51.9841 → 截断 5198 分（误差 < 1 分）
        assert_eq!(to_base_cents(721, 7210), Some(5_198));
        // 基准币自身 rate=1000：恒等
        assert_eq!(to_base_cents(12_345, 1000), Some(12_345));
        // 0 元 / 0 汇率防御
        assert_eq!(to_base_cents(0, 7210), Some(0));
        assert_eq!(to_base_cents(100, 0), Some(0));
        // 溢出保护：i64::MAX × 汇率超 i64 → None
        assert_eq!(to_base_cents(i64::MAX, 7210), None);
    }

    #[test]
    fn currency_fields_base_identity() {
        // 选中基准币：原币即基准币，无原币记录
        assert_eq!(
            currency_amount_fields(0, 0, 500, Some(1000)),
            Some((500, None, 0, 1000))
        );
    }

    #[test]
    fn currency_fields_foreign_conversion() {
        // 选中 USD（rate 7210）：$7.21 → ¥51.98（截断），记录原币与汇率
        assert_eq!(
            currency_amount_fields(0, 3, 721, Some(7210)),
            Some((5_198, Some(721), 3, 7210))
        );
        // 汇率缺失 / 非正 → 防御性 1:1
        assert_eq!(
            currency_amount_fields(0, 3, 500, None),
            Some((500, Some(500), 3, 1000))
        );
        assert_eq!(
            currency_amount_fields(0, 3, 500, Some(0)),
            Some((500, Some(500), 3, 1000))
        );
        // 换算溢出 → None（调用方报「金额超出上限」）
        assert_eq!(currency_amount_fields(0, 3, i64::MAX, Some(7210)), None);
    }

    #[test]
    fn build_draft_loan_requires_category() {
        // 借贷档缺二级分类 → SelectCategory（方向映射依赖分类名）
        let mut page = CreatePage::new(1_000, 0);
        page.kind = EntryKind::Loan;
        page.account_id = Some(1);
        page.selected_group = Some(9);
        page.selected_category = None;
        page.amount.push(Key::Digit(8));
        page.amount.push(Key::Digit(8));
        assert_eq!(page.build_draft(), Err(Msg::SelectCategory));
        page.selected_category = Some(91);
        let draft = page.build_draft().unwrap();
        assert_eq!(draft.detail_type, detail_type::BORROW);
        assert_eq!(draft.amount_cents, 8_800);
        assert_eq!(draft.category_id, Some(91));
    }

    #[test]
    fn build_draft_types_map_to_detail_type() {
        let mut page = CreatePage::new(1_000, 0);
        page.account_id = Some(1);
        page.amount.push(Key::Digit(1));
        page.kind = EntryKind::Expense;
        page.selected_category = Some(11);
        assert_eq!(
            page.build_draft().unwrap().detail_type,
            detail_type::EXPENSE
        );
        page.kind = EntryKind::Income;
        page.selected_category = Some(51);
        assert_eq!(page.build_draft().unwrap().detail_type, detail_type::INCOME);
        // 转账：分类置空 + 需对方账户（与转出账户不同）
        page.kind = EntryKind::Transfer;
        page.selected_category = Some(11);
        page.target_account_id = Some(2);
        let draft = page.build_draft().unwrap();
        assert_eq!(draft.detail_type, detail_type::TRANSFER);
        assert_eq!(draft.category_id, None);
    }
}
