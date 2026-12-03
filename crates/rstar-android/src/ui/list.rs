//! 明细列表（月视图，WP-06）：月导航 / 月合计卡 / 按本地日分组 + 日合计 / 行级编辑与软删。
//!
//! 聚合在本 crate 内完成（`list_by_range` 取整月后按本地日分组，见 `reload_list`），
//! 不新增 SQL。金额一律 i64 分（ADR-8），显示用 [`crate::amount::format_cents`]。

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::{strings, Strings};
use rstar_storage::repo::detail::MonthSummary;
use rstar_storage::timeutil::days_from_civil;

use crate::amount::format_cents;
use crate::timefmt::LocalFields;

/// 一行明细的展示数据（加载时把 id 解析成名称）。
#[derive(Debug)]
pub struct ListRow {
    /// 明细 id（行点击 → 编辑流；删除按钮 → 软删）
    pub id: i64,
    /// 本地时间文本 `hh:mm`
    pub time: String,
    /// 类型标签（支出/收入/转账/借贷/系统）
    pub type_name: String,
    /// 分类名（未分类时为占位文案）
    pub category: String,
    /// 账户名（转账行拼 `→转入账户名`）
    pub account: String,
    /// 金额文本（含方向符号）
    pub amount: String,
    /// 原币小字（WP-10c，如 `($1.80)`；本位币行为空串）
    pub currency_note: String,
    /// 备注（可空）
    pub remark: String,
    /// 可否进编辑流（仅支出/收入/转账三种记账类型；借贷/系统行只读）
    pub editable: bool,
    /// 报销状态（WP-10c：仅支出行 Some(0无/1待/2已)；其它类型 None = 无报销按钮）
    pub bx_state: Option<i32>,
}

/// 按本地日分组的列表段（组头 = 日期 + 周几 + 日合计）。
#[derive(Debug)]
pub struct DayGroup {
    /// 归组键（本地年月日）
    pub day_key: (i32, u32, u32),
    /// 组头日期文本 `MM-DD`（本地日）
    pub day: String,
    /// 周几标签（本地化）
    pub weekday: String,
    /// 本日支出合计（分）
    pub expense_cents: i64,
    /// 本日收入合计（分）
    pub income_cents: i64,
    /// 本日明细行（时间倒序）
    pub rows: Vec<ListRow>,
}

/// 列表页数据（进入/切换月份时由 [`super::RstarApp::reload_list`] 加载）。
#[derive(Debug, Default)]
pub struct ListData {
    /// 当前浏览账单月起点（UTC 毫秒，month_start 日 0 点）；None = 未初始化（取含今天的账单月）
    pub view_month_start: Option<i64>,
    /// 月标题 `YYYY-MM`
    pub title: String,
    /// 当月合计（月合计卡）
    pub summary: MonthSummary,
    /// 按本地日分组的明细段（时间倒序）
    pub days: Vec<DayGroup>,
    /// 等待二次确认删除的行 id（None = 无；简单两击确认）
    pub confirm_delete_id: Option<i64>,
}

impl super::RstarApp {
    /// 渲染月视图明细列表。
    pub(super) fn show_list(&mut self, ui: &mut egui::Ui) {
        let s = strings(self.env.lang);
        // 顶栏：返回 + 标题
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.details);
        });

        // 月导航：‹ YYYY-MM ›（账单月起算日 month_start 可能非 1，由 timeutil 换算窗口）
        ui.horizontal(|ui| {
            if ui.button("‹").clicked() {
                self.list_shift_month(-1);
            }
            ui.label(egui::RichText::new(&self.list.title).size(20.0).strong());
            if ui.button("›").clicked() {
                self.list_shift_month(1);
            }
        });

        // 月合计卡
        ui.horizontal(|ui| {
            stat_card(
                ui,
                s.month_expense,
                format_cents(self.list.summary.expense_cents),
            );
            stat_card(
                ui,
                s.month_income,
                format_cents(self.list.summary.income_cents),
            );
            stat_card(
                ui,
                s.month_transfer,
                format_cents(self.list.summary.transfer_cents),
            );
        });
        ui.separator();

        if self.list.days.is_empty() {
            ui.add_space(16.0);
            ui.label(egui::RichText::new(s.no_details).weak());
            return;
        }

        // 按日分组滚动列表。闭包内只读数据、收集点击意图，返回后再改状态（避免借用冲突）。
        let mut row_click: Option<i64> = None;
        let mut del_click: Option<i64> = None;
        let mut bx_click: Option<i64> = None;
        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| {
                for g in &self.list.days {
                    // 组头：MM-DD 周几 + 日合计（支 x / 收 y）
                    ui.horizontal(|ui| {
                        ui.label(
                            egui::RichText::new(format!("{} {}", g.day, g.weekday))
                                .strong()
                                .size(14.0),
                        );
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            let total = format!(
                                "{} {} / {} {}",
                                s.expense,
                                format_cents(g.expense_cents),
                                s.income,
                                format_cents(g.income_cents)
                            );
                            ui.label(egui::RichText::new(total).weak().size(12.0));
                        });
                    });
                    ui.separator();
                    for r in &g.rows {
                        ui.horizontal(|ui| {
                            // 行主体：时间 / 类型 / 分类 / 账户 / 备注 / 金额（整体可点 → 编辑）。
                            // 注意：不要在 horizontal 里嵌 right_to_left 子布局——它会把游标推进到
                            // 屏幕右缘，导致其后的删除按钮被推出屏幕（验收实测缺陷）。
                            let body = ui.horizontal(|ui| {
                                ui.label(egui::RichText::new(&r.time).weak().size(12.0));
                                ui.label(egui::RichText::new(&r.type_name).size(12.0));
                                ui.label(egui::RichText::new(&r.category).size(13.0));
                                ui.label(egui::RichText::new(&r.account).weak().size(12.0));
                                if !r.remark.is_empty() {
                                    ui.add(
                                        egui::Label::new(
                                            egui::RichText::new(&r.remark).weak().size(12.0),
                                        )
                                        .truncate(),
                                    );
                                }
                                ui.label(egui::RichText::new(&r.amount).strong());
                                // 原币小字（WP-10c）：金额后附 `($1.80)` 样式，仅外币明细有
                                if !r.currency_note.is_empty() {
                                    ui.label(
                                        egui::RichText::new(&r.currency_note).weak().size(11.0),
                                    );
                                }
                            });
                            if r.editable {
                                let resp = ui.interact(
                                    body.response.rect,
                                    egui::Id::unique(("detail_row", r.id)),
                                    egui::Sense::click(),
                                );
                                if resp.clicked() {
                                    row_click = Some(r.id);
                                }
                            }
                            // 报销切换按钮（WP-10c：仅支出行；文案 = 下一状态动作，
                            // 循环 0无→1待→2已→0无，见 reimburse::next_bx_state）
                            if let Some(bx) = r.bx_state {
                                let label = match bx {
                                    1 => s.bx_done,
                                    2 => s.bx_cancel,
                                    _ => s.reimburse,
                                };
                                if ui.small_button(label).clicked() {
                                    bx_click = Some(r.id);
                                }
                            }
                            // 删除按钮（两击确认：第一击变「确认删除」）
                            let label = if self.list.confirm_delete_id == Some(r.id) {
                                s.confirm_delete
                            } else {
                                s.delete
                            };
                            if ui.small_button(label).clicked() {
                                del_click = Some(r.id);
                            }
                        });
                        ui.separator();
                    }
                }
            });
        // 处理点击意图（先删后编，避免同时触发时编辑页顶掉删除）
        if let Some(id) = del_click {
            if self.list.confirm_delete_id == Some(id) {
                self.delete_detail(id);
            } else {
                self.list.confirm_delete_id = Some(id);
            }
        }
        if row_click.is_some() {
            self.list.confirm_delete_id = None;
        }
        if let Some(id) = row_click {
            self.begin_edit(id);
        }
        // 报销状态切换（WP-10c）：update 不改余额，切换后重载本页行数据
        if let Some(id) = bx_click {
            self.toggle_bx_state(id);
            self.reload_list();
        }
    }

    /// 切换上/下一个账单月（dir < 0 上一月，dir > 0 下一月）并重新加载。
    pub(super) fn list_shift_month(&mut self, dir: i64) {
        use rstar_storage::timeutil::{billing_month_start_ms, next_billing_month_start_ms};
        let cur = match self.list.view_month_start {
            Some(v) => v,
            None => billing_month_start_ms(crate::timefmt::now_utc_ms(), self.month_start),
        };
        self.list.view_month_start = Some(if dir < 0 {
            // 上一账单月 = 当前起点前一时刻所在的账单月
            billing_month_start_ms(cur - 1, self.month_start)
        } else {
            next_billing_month_start_ms(cur, self.month_start)
        });
        self.list.confirm_delete_id = None;
        self.reload_list();
    }

    /// 行点击 → 进入记账页编辑流（暂存待编辑 id，进页时由 `load_edit_target` 回填）。
    pub(super) fn begin_edit(&mut self, id: i64) {
        self.edit_target = Some(id);
        self.nav.push(super::nav::Screen::Create);
    }
}

/// 明细类型 → 类型标签。
pub(crate) fn type_label(detail_type: i32, s: &Strings) -> &'static str {
    match detail_type {
        detail_type::EXPENSE => s.expense,
        detail_type::INCOME => s.income,
        detail_type::TRANSFER => s.transfer,
        detail_type::BORROW => s.type_borrow,
        _ => s.type_system,
    }
}

/// 明细类型 → 金额方向符号。
pub(crate) fn amount_prefix(detail_type: i32) -> &'static str {
    match detail_type {
        detail_type::EXPENSE => "-",
        detail_type::INCOME => "+",
        detail_type::TRANSFER => "⇄ ",
        _ => "",
    }
}

/// 借贷（detail_type=BORROW）二级分类名 → 金额方向符号（WP-10c）。
///
/// 映射表（与 storage 层 `recalc_balance` 借贷分支**同口径**）：
/// | 二级分类名 | 资金方向 | 符号 |
/// |---|---|---|
/// | 借入 | 流入（借钱进账） | `+` |
/// | 收款 | 流入（收回借出款） | `+` |
/// | 借出 | 流出（借钱出去） | `-` |
/// | 还款 | 流出（还钱出去） | `-` |
/// 其它分类名（导入异常/自定义）→ 空串（只展示绝对值，余额侧同样按 0 处理）。
pub(crate) fn borrow_sign(category_name: &str) -> &'static str {
    use rstar_storage::seed::{BORROW_IN, COLLECT, LEND_OUT, REPAY};
    match category_name {
        BORROW_IN | COLLECT => "+",
        LEND_OUT | REPAY => "-",
        _ => "",
    }
}

/// 明细类型是否支持编辑流（记账三类型；借贷/系统行不进编辑，避免被记账页改坏语义）。
pub(crate) fn editable_type(detail_type: i32) -> bool {
    matches!(
        detail_type,
        detail_type::EXPENSE | detail_type::INCOME | detail_type::TRANSFER
    )
}

/// UTC 毫秒 → 本地 `hh:mm`。
pub(crate) fn local_hhmm(ms: i64, offset_ms: i64) -> String {
    let f = LocalFields::from_utc_ms(ms, offset_ms);
    format!("{:02}:{:02}", f.hour, f.minute)
}

/// 本地年月日 → 周几索引（0 = 周一；1970-01-01 为周四）。
pub(crate) fn weekday_index(y: i32, m: u32, d: u32) -> usize {
    (days_from_civil(y, m, d) + 3).rem_euclid(7) as usize
}

/// 周几索引 → 本地化标签。
pub(crate) fn weekday_label(idx: usize, s: &Strings) -> &'static str {
    match idx {
        0 => s.weekday_1,
        1 => s.weekday_2,
        2 => s.weekday_3,
        3 => s.weekday_4,
        4 => s.weekday_5,
        5 => s.weekday_6,
        _ => s.weekday_7,
    }
}

/// 一个「标签 + 数值」小卡片（与首页同款样式）。
fn stat_card(ui: &mut egui::Ui, label: &str, value: String) {
    ui.group(|ui| {
        ui.set_min_width(96.0);
        ui.label(egui::RichText::new(label).small().weak());
        ui.label(egui::RichText::new(value).size(16.0).strong());
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn weekday_index_matches_1970_anchor() {
        // 1970-01-01 为周四（索引 3 = weekday_4）
        assert_eq!(weekday_index(1970, 1, 1), 3);
        assert_eq!(weekday_index(1970, 1, 5), 0); // 周一
        assert_eq!(weekday_index(1970, 1, 10), 5); // 周六
                                                   // 已知日期：2026-11-28 为周六、11-30 为周一
        assert_eq!(weekday_index(2026, 11, 28), 5);
        assert_eq!(weekday_index(2026, 11, 30), 0);
    }

    #[test]
    fn editable_type_only_three_kinds() {
        // 借贷/系统行语义与记账页三类型不同，禁止进编辑流
        assert!(editable_type(detail_type::EXPENSE));
        assert!(editable_type(detail_type::INCOME));
        assert!(editable_type(detail_type::TRANSFER));
        assert!(!editable_type(detail_type::BORROW));
        assert!(!editable_type(detail_type::SYSTEM));
    }

    #[test]
    fn borrow_sign_matches_recalc_mapping() {
        // 借入/收款流入 +，借出/还款流出 −（与 storage 层 recalc_balance 借贷分支同口径）
        assert_eq!(borrow_sign("借入"), "+");
        assert_eq!(borrow_sign("收款"), "+");
        assert_eq!(borrow_sign("借出"), "-");
        assert_eq!(borrow_sign("还款"), "-");
        // 异常分类名：只展示绝对值
        assert_eq!(borrow_sign("其它"), "");
        assert_eq!(borrow_sign(""), "");
    }
}
