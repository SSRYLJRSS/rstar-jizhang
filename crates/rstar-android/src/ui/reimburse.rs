//! 报销页（WP-10c）：待报销（bx_state=1）支出列表 + 合计 + 单行切换「已报销」。
//!
//! - 状态机：无(0) / 待报销(1) / 已报销(2)，循环切换见 [`next_bx_state`]；
//!   明细行操作区（明细列表）与报销页共用同一切换入口（[`super::RstarApp::toggle_bx_state`]）；
//! - 切换即 `update`，**不改余额**（报销只是状态流转，不产生新账单）；
//! - 列表数据经 [`rstar_storage::repo::detail::DetailRepo::list_wait_reimburse`] 加载
//!   （仅支出、未删、bx_state=1），名称解析在 Rust 内完成，不新增其它 SQL；
//! - 金额一律 i64 分（ADR-8）；布局红线：`horizontal` 内不嵌 `right_to_left` 子布局。

use eframe::egui;
use rstar_core::i18n::strings;
use rstar_storage::repo::category::CategoryRepo;
use rstar_storage::repo::currency::CurrencyRepo;
use rstar_storage::repo::detail::{Detail, DetailRepo};

use crate::amount::format_cents;

/// 一行待报销支出的展示数据（加载时把 id 解析成名称）。
#[derive(Debug)]
pub struct ReimburseRow {
    /// 明细 id（切换按钮 → 置「已报销」）
    pub id: i64,
    /// 本地时间文本 `hh:mm`
    pub time: String,
    /// 分类名（未分类时为占位文案）
    pub category: String,
    /// 账户名
    pub account: String,
    /// 基准币金额文本（恒正，支出口径）
    pub amount_text: String,
    /// 原币小字（WP-10c，如 `($1.80)`；基准币行为空串）
    pub currency_note: String,
    /// 备注（可空）
    pub remark: String,
}

/// 报销页数据（进入页面时由 [`super::RstarApp::reload_reimburse`] 加载）。
#[derive(Debug, Default)]
pub struct ReimbursePage {
    /// 待报销支出行（时间倒序）
    pub rows: Vec<ReimburseRow>,
    /// 待报销合计（基准币分）
    pub total_cents: i64,
}

/// 报销状态循环切换：无(0) → 待报销(1) → 已报销(2) → 无(0)。
pub(crate) fn next_bx_state(state: i32) -> i32 {
    (state + 1).rem_euclid(3)
}

impl super::RstarApp {
    /// 渲染报销页。
    pub(super) fn show_reimburse(&mut self, ui: &mut egui::Ui) {
        let s = strings(self.env.lang);
        // 顶栏：返回 + 标题
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.reimburse);
        });
        ui.separator();

        // 合计行
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new(s.bx_total).strong());
            ui.label(format_cents(self.reimburse.total_cents));
        });
        ui.separator();

        if self.reimburse.rows.is_empty() {
            ui.add_space(16.0);
            ui.label(egui::RichText::new(s.empty_list).weak());
            return;
        }

        // 待报销列表：闭包内只读数据、收集点击意图，返回后再改状态（避免借用冲突）
        let mut done_click: Option<i64> = None;
        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| {
                for r in &self.reimburse.rows {
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(&r.time).weak().size(12.0));
                        ui.label(egui::RichText::new(&r.category).size(13.0));
                        ui.label(egui::RichText::new(&r.account).weak().size(12.0));
                        if !r.remark.is_empty() {
                            ui.add(
                                egui::Label::new(egui::RichText::new(&r.remark).weak().size(12.0))
                                    .truncate(),
                            );
                        }
                        ui.label(egui::RichText::new(&r.amount_text).strong());
                        if !r.currency_note.is_empty() {
                            ui.label(egui::RichText::new(&r.currency_note).weak().size(11.0));
                        }
                        // 单行切换状态：待报销 → 已报销（update，不改余额）
                        if ui.small_button(s.bx_done).clicked() {
                            done_click = Some(r.id);
                        }
                    });
                    ui.separator();
                }
            });
        if let Some(id) = done_click {
            self.toggle_bx_state(id);
            self.reload_reimburse();
        }
    }

    /// 报销页数据加载（on_enter）：待报销支出 + 名称解析 + 合计。
    pub(super) fn reload_reimburse(&mut self) {
        let super::RstarApp {
            conn,
            book_id,
            env,
            reimburse,
            ..
        } = self;
        let details: Vec<Detail> = match DetailRepo::new(conn).list_wait_reimburse(*book_id) {
            Ok(v) => v,
            Err(e) => {
                log::error!("待报销列表查询失败: {e}");
                reimburse.rows.clear();
                reimburse.total_cents = 0;
                return;
            }
        };
        let s = strings(env.lang);
        // 名称解析（懒缓存；引用失效回退「未分类」/「-」）
        let mut account_names: std::collections::HashMap<i64, String> = Default::default();
        if let Ok(accounts) =
            rstar_storage::repo::account::AccountRepo::new(conn).list_by_book(*book_id)
        {
            for a in accounts {
                account_names.insert(a.id, a.name);
            }
        }
        // 币种代码（原币小字用）
        let mut currency_codes: std::collections::HashMap<i64, String> = Default::default();
        if let Ok(currencies) = CurrencyRepo::new(conn).list_all() {
            for c in currencies {
                currency_codes.insert(c.id, c.code);
            }
        }
        let c_repo = CategoryRepo::new(conn);
        let mut cat_names: std::collections::HashMap<i64, String> = Default::default();
        let mut rows = Vec::with_capacity(details.len());
        let mut total = 0i64;
        for d in details {
            total += d.amount_cents;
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
            let account = d
                .account_id
                .and_then(|id| account_names.get(&id).cloned())
                .unwrap_or_else(|| "-".to_string());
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
            rows.push(ReimburseRow {
                id: d.id,
                time: super::list::local_hhmm(d.time_ms, env.utc_offset_ms),
                category,
                account,
                amount_text: format_cents(d.amount_cents),
                currency_note,
                remark: d.remark.unwrap_or_default(),
            });
        }
        reimburse.rows = rows;
        reimburse.total_cents = total;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn next_bx_state_cycles() {
        // 状态机：0 无 → 1 待报销 → 2 已报销 → 0 无（循环）
        assert_eq!(next_bx_state(0), 1);
        assert_eq!(next_bx_state(1), 2);
        assert_eq!(next_bx_state(2), 0);
        // 异常值防御：不 panic、值回到 0..=3 循环内
        assert_eq!(next_bx_state(7), 2);
        assert_eq!(next_bx_state(-1), 0);
    }
}
