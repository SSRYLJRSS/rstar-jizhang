//! 统计图表(WP-08):月/年收支总览 + 支出分类占比(水平横条)+ 支出趋势折线。
//!
//! 聚合在 Rust 内完成(与 WP-06 同策略,禁改 storage):[`rstar_storage::repo::detail::DetailRepo::list_by_range`]
//! 取区间全量未删明细 → 本模块纯函数聚合,不新增 SQL。
//! 金额一律 i64 分(ADR-8):聚合层全整型;浮点仅允许出现在渲染层的条长/百分比/坐标
//! 换算(见 `render_category_bars`/`bar_row`/`render_trend` 的 allow 注释)。
//! 布局红线(WP-06 验收教训):`horizontal` 内不嵌 `right_to_left` 子布局。

use eframe::egui;
use rstar_core::detail_type;
use rstar_core::i18n::strings;
use rstar_storage::repo::category::CategoryRepo;
use rstar_storage::repo::detail::{Detail, DetailRepo, MonthSummary};
use rstar_storage::timeutil::{
    billing_month_start_ms, civil_from_days, days_from_civil, next_billing_month_start_ms, DAY_MS,
};

use crate::amount::format_cents;
use crate::timefmt::now_utc_ms;

/// 分类占比横条的 Top 上限(其余合并为「其它」)。
const TOP_N: usize = 8;

/// 视图档位:账单月 / 自然年。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ChartView {
    /// 账单月(窗口由账本 month_start 划定,与明细列表同口径)。
    #[default]
    Month,
    /// 自然年。
    Year,
}

/// 分类占比切片(聚合层输出:一级分类 id + 金额;名称由加载时解析)。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatAmount {
    /// 一级分类 id(None = 明细无一级分类,归「未分类」桶)
    pub group_id: Option<i64>,
    /// 支出合计(分,恒正)
    pub amount_cents: i64,
}

/// 渲染用切片(名称已解析)。
#[derive(Debug)]
pub struct CatSlice {
    /// 分类名(None 归「未分类」文案)
    pub name: String,
    /// 支出合计(分,恒正)
    pub amount_cents: i64,
}

/// 图表页数据(进入/切档/跳档时由 [`super::RstarApp::reload_charts`] 加载)。
#[derive(Debug, Default)]
pub struct ChartPage {
    /// 当前档位(默认账单月)
    pub view: ChartView,
    /// 月视图:当前账单月窗口起点(UTC 毫秒);None = 未初始化(取含今天的账单月)
    pub view_month_start: Option<i64>,
    /// 年视图:当前自然年;None = 未初始化(取含今天的自然年)
    pub view_year: Option<i32>,
    /// 区间标题(月:`YYYY-MM`;年:`YYYY`)
    pub title: String,
    /// 区间总览(支出/收入/转出;转账不计收支)
    pub summary: MonthSummary,
    /// 支出分类切片(金额降序,名称已解析)
    pub cats: Vec<CatSlice>,
    /// 支出趋势序列(月视图 = 按日,长度 = 窗口天数;年视图 = 按月,长度 12)
    pub trend: Vec<i64>,
}

// ---------------------------------------------------------------------------
// 聚合纯函数(输入 & [Detail] → 汇总;全整型,可单测)
// ---------------------------------------------------------------------------

/// 区间收支总览:仅支出/收入计收支,转账单独累计转出(不计入收支);
/// `not_include`(不计入收支,原 isNotInclude)明细整体剔除——与
/// `DetailRepo::month_summary` 的 SQL 口径一致。
/// 输入为 `list_by_range` 的结果(SQL 已过滤软删),本函数不触碰存储。
pub fn aggregate_summary(details: &[Detail]) -> MonthSummary {
    let mut sum = MonthSummary::default();
    for d in details {
        if d.not_include {
            continue;
        }
        match d.detail_type {
            detail_type::EXPENSE => sum.expense_cents += d.amount_cents,
            detail_type::INCOME => sum.income_cents += d.amount_cents,
            detail_type::TRANSFER => sum.transfer_cents += d.amount_cents,
            // 借贷/系统行语义不同于收支,不进图表
            _ => {}
        }
    }
    sum
}

/// 支出一级分类聚合(金额降序,同金额按 id 升序保证结果确定)。
/// 与 [`aggregate_summary`] 同口径:not_include 剔除、只计支出、转账/借贷/系统不进。
pub fn aggregate_expense_by_group(details: &[Detail]) -> Vec<CatAmount> {
    let mut map: std::collections::BTreeMap<Option<i64>, i64> = Default::default();
    for d in details {
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        *map.entry(d.group_id).or_insert(0) += d.amount_cents;
    }
    let mut v: Vec<CatAmount> = map
        .into_iter()
        .map(|(group_id, amount_cents)| CatAmount {
            group_id,
            amount_cents,
        })
        .collect();
    v.sort_by(|a, b| {
        b.amount_cents
            .cmp(&a.amount_cents)
            .then_with(|| a.group_id.cmp(&b.group_id))
    });
    v
}

/// 按日支出序列:窗口 `[start_ms, end_ms)` 按 UTC 日等分,返回每天支出合计(分)。
/// 窗口与 [`rstar_storage::timeutil`] 的账单月窗口同口径(UTC 日划定)。
pub fn aggregate_expense_by_day(details: &[Detail], start_ms: i64, end_ms: i64) -> Vec<i64> {
    let n = ((end_ms - start_ms).div_euclid(DAY_MS)).max(0) as usize;
    let mut v = vec![0i64; n];
    for d in details {
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        let idx = (d.time_ms - start_ms).div_euclid(DAY_MS);
        if idx >= 0 {
            let idx = idx as usize;
            if idx < n {
                v[idx] += d.amount_cents;
            }
        }
    }
    v
}

/// 按月支出序列(自然年 12 桶,按明细发生时间的 UTC 月份归桶)。
pub fn aggregate_expense_by_month(details: &[Detail]) -> [i64; 12] {
    let mut v = [0i64; 12];
    for d in details {
        if d.not_include || d.detail_type != detail_type::EXPENSE {
            continue;
        }
        let m = civil_from_days(d.time_ms.div_euclid(DAY_MS)).1;
        if let Some(s) = v.get_mut((m as usize).saturating_sub(1)) {
            *s += d.amount_cents;
        }
    }
    v
}

// ---------------------------------------------------------------------------
// 页面渲染
// ---------------------------------------------------------------------------

impl super::RstarApp {
    /// 进入图表页/切档/跳档时重载:窗口明细全量取出 → 纯函数聚合 → 解析分类名。
    pub(super) fn reload_charts(&mut self) {
        let now = now_utc_ms();
        let super::RstarApp {
            conn,
            book_id,
            month_start,
            env,
            charts,
            ..
        } = self;
        // 窗口与标题(与明细列表同口径:窗口按 UTC 日划定,标题取窗口起点所在年月)
        let (start, end, title) = match charts.view {
            ChartView::Month => {
                let start = charts
                    .view_month_start
                    .unwrap_or_else(|| billing_month_start_ms(now, *month_start));
                let end = next_billing_month_start_ms(start, *month_start);
                let (y, m, _) = civil_from_days(start.div_euclid(DAY_MS));
                (start, end, format!("{y}-{m:02}"))
            }
            ChartView::Year => {
                let year = charts
                    .view_year
                    .unwrap_or_else(|| civil_from_days(now.div_euclid(DAY_MS)).0);
                (
                    days_from_civil(year, 1, 1) * DAY_MS,
                    days_from_civil(year + 1, 1, 1) * DAY_MS,
                    format!("{year}"),
                )
            }
        };
        charts.title = title;
        let details = match DetailRepo::new(conn).list_by_range(*book_id, start, end) {
            Ok(v) => v,
            Err(e) => {
                log::error!("图表区间明细查询失败: {e}");
                charts.summary = MonthSummary::default();
                charts.cats.clear();
                charts.trend.clear();
                return;
            }
        };
        // 总览 + 趋势(纯函数聚合)
        charts.summary = aggregate_summary(&details);
        charts.trend = match charts.view {
            ChartView::Month => aggregate_expense_by_day(&details, start, end),
            ChartView::Year => aggregate_expense_by_month(&details).to_vec(),
        };
        // 支出分类切片:聚合后解析一级分类名(懒加载缓存;None → 「未分类」文案)
        let s = strings(env.lang);
        let c_repo = CategoryRepo::new(conn);
        let mut names: std::collections::HashMap<i64, String> = Default::default();
        charts.cats = aggregate_expense_by_group(&details)
            .into_iter()
            .map(|c| {
                let name = c
                    .group_id
                    .and_then(|id| match names.get(&id) {
                        Some(n) => Some(n.clone()),
                        None => c_repo.get_group(id).ok().map(|g| {
                            names.insert(id, g.name.clone());
                            g.name
                        }),
                    })
                    .unwrap_or_else(|| s.uncategorized.to_string());
                CatSlice {
                    name,
                    amount_cents: c.amount_cents,
                }
            })
            .collect();
    }

    /// ‹ / › 前后跳转(dir < 0 上一档,dir > 0 下一档)并重载。
    pub(super) fn chart_shift(&mut self, dir: i64) {
        match self.charts.view {
            ChartView::Month => {
                // 上一账单月 = 当前起点前一时刻所在的账单月(与明细列表同算法)
                let cur = self
                    .charts
                    .view_month_start
                    .unwrap_or_else(|| billing_month_start_ms(now_utc_ms(), self.month_start));
                self.charts.view_month_start = Some(if dir < 0 {
                    billing_month_start_ms(cur - 1, self.month_start)
                } else {
                    next_billing_month_start_ms(cur, self.month_start)
                });
            }
            ChartView::Year => {
                let cur = self
                    .charts
                    .view_year
                    .unwrap_or_else(|| civil_from_days(now_utc_ms().div_euclid(DAY_MS)).0);
                let step = if dir < 0 { -1 } else { 1 };
                self.charts.view_year = Some(cur + step);
            }
        }
        self.reload_charts();
    }

    /// 切换档位(月/年)并重载(窗口重置为含今天的档位)。
    pub(super) fn chart_switch_view(&mut self, view: ChartView) {
        if self.charts.view == view {
            return;
        }
        self.charts.view = view;
        // 重置窗口:None = 取含今天的账单月/自然年
        self.charts.view_month_start = None;
        self.charts.view_year = None;
        self.reload_charts();
    }

    /// 渲染图表页:顶栏 → 档位 Tab → 区间导航 → 总览卡 → 支出分类占比横条 → 支出趋势折线。
    pub(super) fn show_charts(&mut self, ui: &mut egui::Ui) {
        let s = strings(self.env.lang);
        // 顶栏:返回 + 标题
        ui.horizontal(|ui| {
            if ui.button(s.back).clicked() {
                self.nav.pop();
            }
            ui.heading(s.charts);
        });
        // 档位 Tab(月 / 年)
        ui.horizontal(|ui| {
            if ui
                .selectable_label(self.charts.view == ChartView::Month, s.chart_month_tab)
                .clicked()
            {
                self.chart_switch_view(ChartView::Month);
            }
            if ui
                .selectable_label(self.charts.view == ChartView::Year, s.chart_year_tab)
                .clicked()
            {
                self.chart_switch_view(ChartView::Year);
            }
        });
        // 区间导航 ‹ 标题 ›
        ui.horizontal(|ui| {
            if ui.button("‹").clicked() {
                self.chart_shift(-1);
            }
            ui.label(egui::RichText::new(&self.charts.title).size(20.0).strong());
            if ui.button("›").clicked() {
                self.chart_shift(1);
            }
        });
        ui.add_space(4.0);
        // 总览卡(支出 / 收入 / 转账;转账不计收支仅展示转出合计)
        let summary = self.charts.summary.clone();
        ui.horizontal(|ui| {
            stat_card(ui, s.expense, format_cents(summary.expense_cents));
            stat_card(ui, s.income, format_cents(summary.income_cents));
            stat_card(ui, s.transfer, format_cents(summary.transfer_cents));
        });
        ui.separator();
        // 支出分类占比(Top8 + 其它,水平横条)
        ui.label(egui::RichText::new(s.expense_category_ratio).strong());
        if self.charts.cats.is_empty() {
            ui.label(egui::RichText::new(s.no_chart_data).weak());
        } else {
            render_category_bars(ui, &self.charts.cats, s.category_other);
        }
        ui.separator();
        // 支出趋势(月视图按日 / 年视图按月)
        ui.label(egui::RichText::new(s.expense_trend).strong());
        render_trend(ui, &self.charts.trend, self.charts.view);
    }
}

// ---------------------------------------------------------------------------
// 自绘图元(egui Painter,无第三方图表库)
// ---------------------------------------------------------------------------

/// 一个「标签 + 数值」小卡片(与首页/明细列表同款样式;文件私有故按注释复制)。
fn stat_card(ui: &mut egui::Ui, label: &str, value: String) {
    ui.group(|ui| {
        ui.set_min_width(96.0);
        ui.label(egui::RichText::new(label).small().weak());
        ui.label(egui::RichText::new(value).size(16.0).strong());
    });
}

/// 支出分类占比:Top8 水平横条 + 其余合并为「其它」。
/// 占比(百分比文本)在渲染层换算 f32;金额与最大值仍以 i64 传入。
#[allow(clippy::float_arithmetic)] // 渲染占比换算,与金额聚合无关(ADR-8 只约束聚合/存储)
fn render_category_bars(ui: &mut egui::Ui, cats: &[CatSlice], other_label: &str) {
    let total: i64 = cats.iter().map(|c| c.amount_cents).sum();
    let max = cats
        .iter()
        .map(|c| c.amount_cents)
        .max()
        .unwrap_or(0)
        .max(1);
    let split = TOP_N.min(cats.len());
    let mut rows: Vec<(&str, i64)> = cats[..split]
        .iter()
        .map(|c| (c.name.as_str(), c.amount_cents))
        .collect();
    let rest: i64 = cats[split..].iter().map(|c| c.amount_cents).sum();
    if rest > 0 {
        rows.push((other_label, rest));
    }
    for (name, amount) in rows {
        let pct = if total > 0 {
            amount as f32 / total as f32 * 100.0
        } else {
            0.0
        };
        bar_row(ui, name, amount, pct, max);
    }
}

/// 单行占比:分类名(定宽截断)+ 横条(底槽 + 填充,条长 = 金额/最大值)+ 右侧百分比。
/// 单行左到右布局(红线:horizontal 内不嵌 right_to_left 子布局)。
#[allow(clippy::float_arithmetic)] // 条长换算,渲染层专用
fn bar_row(ui: &mut egui::Ui, name: &str, amount_cents: i64, pct: f32, max: i64) {
    let name_w = 96.0;
    let pct_w = 52.0;
    let bar_w = (ui.available_width() - name_w - pct_w - 24.0).max(48.0);
    ui.horizontal(|ui| {
        ui.add_sized(
            egui::vec2(name_w, 18.0),
            egui::Label::new(egui::RichText::new(name).size(12.0)).truncate(),
        );
        let (rect, _) = ui.allocate_exact_size(egui::vec2(bar_w, 14.0), egui::Sense::hover());
        let p = ui.painter_at(rect);
        // 底槽 + 填充(填充色取主题选中色,深浅主题自适应)
        p.rect_filled(rect, 4.0, ui.visuals().extreme_bg_color);
        if amount_cents > 0 {
            let frac = amount_cents as f32 / max as f32;
            let w = (rect.width() * frac).clamp(4.0, rect.width());
            let bar = egui::Rect::from_min_size(rect.min, egui::vec2(w, rect.height()));
            p.rect_filled(bar, 4.0, ui.visuals().selection.bg_fill);
        }
        ui.label(egui::RichText::new(format!("{pct:.1}%")).weak().size(12.0));
    });
}

/// 支出趋势折线(简单 polyline):月视图 = 按日,年视图 = 按月;值全为 0 时仅画基线。
/// 坐标换算在渲染层用 f32;下方预留 16px 标注带画首/中/尾刻度。
#[allow(clippy::float_arithmetic)] // 坐标换算,与金额聚合无关
fn render_trend(ui: &mut egui::Ui, values: &[i64], view: ChartView) {
    let chart_h = 108.0;
    let label_h = 16.0;
    let (rect, _) = ui.allocate_exact_size(
        egui::vec2(ui.available_width(), chart_h + label_h),
        egui::Sense::hover(),
    );
    let p = ui.painter_at(rect);
    let chart = egui::Rect::from_min_size(rect.left_top(), egui::vec2(rect.width(), chart_h));
    // 基线(空数据也画,给占位感)
    p.line_segment(
        [chart.left_bottom(), chart.right_bottom()],
        egui::Stroke::new(1.0, ui.visuals().widgets.inactive.bg_stroke.color),
    );
    let max = values.iter().copied().max().unwrap_or(0);
    let n = values.len();
    if max <= 0 || n < 2 {
        return;
    }
    // 折线:顶/底各留少量内边距,避免峰值贴边
    let pad = 6.0;
    let usable_h = chart_h - pad - pad;
    let step_x = chart.width() / (n - 1) as f32;
    let points: Vec<egui::Pos2> = values
        .iter()
        .enumerate()
        .map(|(i, &v)| {
            let frac = v as f32 / max as f32;
            egui::pos2(
                chart.left() + i as f32 * step_x,
                chart.bottom() - pad - frac * usable_h,
            )
        })
        .collect();
    p.line(
        points,
        egui::Stroke::new(1.5, ui.visuals().selection.bg_fill),
    );
    // x 轴刻度:首 / 中 / 尾
    let font = egui::FontId::proportional(10.0);
    let color = ui.visuals().weak_text_color();
    for i in [0usize, (n - 1) / 2, n - 1] {
        p.text(
            egui::pos2(chart.left() + i as f32 * step_x, chart.bottom() + 2.0),
            egui::Align2::CENTER_TOP,
            axis_label(view, i),
            font.clone(),
            color,
        );
    }
}

/// 趋势横轴刻度文本:月视图 = 当月第 `i+1` 天;年视图 = 第 `i+1` 月。
fn axis_label(view: ChartView, i: usize) -> String {
    match view {
        ChartView::Month => format!("{:02}", i + 1),
        ChartView::Year => format!("{}", i + 1),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 构造一条明细(其余字段按 Default;金额分/时间毫秒 UTC)。
    fn d(
        detail_type: i32,
        cents: i64,
        time_ms: i64,
        group_id: Option<i64>,
        not_include: bool,
    ) -> Detail {
        Detail {
            detail_type,
            amount_cents: cents,
            time_ms,
            group_id,
            not_include,
            ..Default::default()
        }
    }

    /// 2026-11-01 与 2026-12-01 的 UTC 毫秒(月窗口 [nov, dec) 共 30 天)。
    fn nov1() -> i64 {
        days_from_civil(2026, 11, 1) * DAY_MS
    }
    fn dec1() -> i64 {
        days_from_civil(2026, 12, 1) * DAY_MS
    }

    #[test]
    fn empty_details_yield_zero_aggregates() {
        // 空集:总览全 0、分类为空、趋势序列全 0(长度正确)
        let v: Vec<Detail> = Vec::new();
        assert_eq!(aggregate_summary(&v), MonthSummary::default());
        assert!(aggregate_expense_by_group(&v).is_empty());
        let day = aggregate_expense_by_day(&v, nov1(), dec1());
        assert_eq!(day, vec![0i64; 30]);
        assert_eq!(aggregate_expense_by_month(&v), [0i64; 12]);
    }

    #[test]
    fn transfer_and_not_include_never_count_into_income_expense() {
        // 转账只进转出合计;not_include 明细整体剔除(总览/分类/趋势一致)
        let t0 = nov1() + DAY_MS;
        let details = vec![
            d(detail_type::EXPENSE, 1_000, t0, Some(1), false), // 支出 10.00
            d(detail_type::INCOME, 2_500, t0, Some(2), false),  // 收入 25.00
            d(detail_type::TRANSFER, 3_000, t0, None, false),   // 转账 30.00 → 仅转出
            d(detail_type::EXPENSE, 9_999, t0, Some(1), true),  // not_include 支出 → 剔除
            d(detail_type::TRANSFER, 500, t0, None, true),      // not_include 转账 → 剔除
        ];
        let s = aggregate_summary(&details);
        assert_eq!(s.expense_cents, 1_000);
        assert_eq!(s.income_cents, 2_500);
        assert_eq!(s.transfer_cents, 3_000);
        let cats = aggregate_expense_by_group(&details);
        assert_eq!(
            cats,
            vec![CatAmount {
                group_id: Some(1),
                amount_cents: 1_000
            }]
        );
        assert_eq!(
            aggregate_expense_by_day(&details, nov1(), dec1())
                .iter()
                .sum::<i64>(),
            1_000
        );
        assert_eq!(
            aggregate_expense_by_month(&details).iter().sum::<i64>(),
            1_000
        );
    }

    #[test]
    fn groups_sorted_desc_and_uncategorized_grouped() {
        // 同组累计 + 金额降序;同金额按 group_id 升序(None 视为最小)保证结果确定;
        // group_id = None 归「未分类」桶(名称由渲染层解析)
        let t0 = nov1() + DAY_MS;
        let details = vec![
            d(detail_type::EXPENSE, 100, t0, Some(1), false),
            d(detail_type::EXPENSE, 700, t0, Some(3), false),
            d(detail_type::EXPENSE, 300, t0, None, false),
            d(detail_type::EXPENSE, 200, t0, Some(1), false), // 与第一条同组累计
        ];
        assert_eq!(
            aggregate_expense_by_group(&details),
            vec![
                CatAmount {
                    group_id: Some(3),
                    amount_cents: 700
                },
                CatAmount {
                    group_id: None,
                    amount_cents: 300
                },
                CatAmount {
                    group_id: Some(1),
                    amount_cents: 300
                },
            ]
        );
    }

    #[test]
    fn day_and_month_buckets_place_expense_by_time() {
        // 按日:11-01 与 11-30 各一笔,长度 30(11 月天数)、桶位正确;收入不进支出趋势
        let details = vec![
            d(detail_type::EXPENSE, 200, nov1() + 1_000, Some(1), false),
            d(detail_type::EXPENSE, 50, dec1() - 1, Some(2), false),
            d(detail_type::INCOME, 9_999, nov1() + DAY_MS, None, false),
        ];
        let day = aggregate_expense_by_day(&details, nov1(), dec1());
        assert_eq!(day.len(), 30);
        assert_eq!(day[0], 200);
        assert_eq!(day[29], 50);
        assert_eq!(day.iter().sum::<i64>(), 250);
        // 按月:两笔都落在 11 月桶(索引 10)
        let month = aggregate_expense_by_month(&details);
        assert_eq!(month[10], 250);
        assert_eq!(month.iter().sum::<i64>(), 250);
    }

    #[test]
    fn top_n_split_keeps_first_eight_and_sums_rest() {
        // 渲染层 Top8+其它 截断逻辑:9 组时前 8 保留、第 9 组并入其它
        let t0 = nov1() + DAY_MS;
        let details: Vec<Detail> = (1..=9)
            .map(|g| d(detail_type::EXPENSE, g * 100, t0, Some(g), false))
            .collect();
        let cats = aggregate_expense_by_group(&details);
        assert_eq!(cats.len(), 9);
        let split = TOP_N.min(cats.len());
        let rest: i64 = cats[split..].iter().map(|c| c.amount_cents).sum();
        assert_eq!(rest, 100); // 金额最小的一组(降序后排最后)
        assert_eq!(
            cats[..split].iter().map(|c| c.amount_cents).sum::<i64>() + rest,
            4_500
        );
    }

    #[test]
    fn axis_labels_month_day_year_month() {
        // 月视图刻度 = 第 i+1 天(两位补零);年视图 = 第 i+1 月
        assert_eq!(axis_label(ChartView::Month, 0), "01");
        assert_eq!(axis_label(ChartView::Month, 14), "15");
        assert_eq!(axis_label(ChartView::Year, 11), "12");
    }
}
