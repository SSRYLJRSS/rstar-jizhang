//! 占位首页：今日收支汇总 + 记一笔/明细入口（WP-05 §1）。

use eframe::egui;
use rstar_core::i18n::strings;

use crate::amount::format_cents;

use super::nav::Screen;

/// 首页汇总数据（进入首页时由 [`super::RstarApp::reload_home`] 加载）。
#[derive(Debug, Default)]
pub struct HomeData {
    /// 今日支出（分）
    pub today_expense: i64,
    /// 今日收入（分）
    pub today_income: i64,
    /// 本月支出（分）
    pub month_expense: i64,
    /// 本月收入（分）
    pub month_income: i64,
    /// 本月转账（分）
    pub month_transfer: i64,
}

impl super::RstarApp {
    /// 渲染首页。
    pub(super) fn show_home(&mut self, ui: &mut egui::Ui) {
        let s = strings(self.env.lang);
        ui.heading(&self.book_name);
        ui.add_space(6.0);

        ui.horizontal(|ui| {
            stat_card(ui, s.today_expense, format_cents(self.home.today_expense));
            stat_card(ui, s.today_income, format_cents(self.home.today_income));
        });
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            stat_card(ui, s.month_expense, format_cents(self.home.month_expense));
            stat_card(ui, s.month_income, format_cents(self.home.month_income));
            stat_card(ui, s.month_transfer, format_cents(self.home.month_transfer));
        });
        ui.add_space(12.0);

        if ui
            .add_sized(
                [ui.available_width(), 56.0],
                egui::Button::new(egui::RichText::new(format!("＋ {}", s.new_entry)).size(20.0)),
            )
            .clicked()
        {
            self.nav.push(Screen::Create);
        }
        ui.add_space(6.0);
        if ui.button(format!("☰ {}", s.details)).clicked() {
            self.nav.push(Screen::List);
        }
    }
}

/// 一个「标签 + 数值」小卡片。
fn stat_card(ui: &mut egui::Ui, label: &str, value: String) {
    ui.group(|ui| {
        ui.set_min_width(96.0);
        ui.label(egui::RichText::new(label).small().weak());
        ui.label(egui::RichText::new(value).size(16.0).strong());
    });
}
