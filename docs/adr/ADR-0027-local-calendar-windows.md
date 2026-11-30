# ADR-0027：本地日历窗口由 Flutter 计算，Rust 只按显式区间聚合

- 状态：接受（2026-11-30）
- 相关：RP-02 / A2 / N09、ADR-0026

## 背景

旧实现把「本地今天 / 账单月」交给 Rust 的 `timeutil`：
`billing_month_start_ms(now_ms, month_start)` 直接用 UTC 毫秒的民用日期判断归属。

- 东八区 2026-08-01 00:30 的 UTC 是 2026-07-31 16:30，Rust 判成 7 月账单月；
- Dart 的「今天」用设备本地 `DateTime`，于是首页今日/本月、明细、预算、图表、
  自动统计对不上；
- `utc_offset_ms` 只传「当前 offset」，跨 DST 时整月固定 offset 仍会错。

## 决策

1. 新增唯一日历来源 `app/lib/src/calendar.dart`（纯 Dart、可单测）：
   - `localDay(now)`：本地日 `[00:00, 次日 00:00)`；
   - `billingMonth(anchor, monthStart)`：月起算日 clamp 到目标月最后一天，
     左闭右开；
   - `lastBillingMonths(current, n, monthStart)`：逐窗口推进；
   - `civilYear(year)`。
2. 所有页面（首页、明细、预算、图表、自动记账）先用该 helper 算
   `startMs/endMs`，再调用显式窗口 bridge：
   - `home_summary_window`
   - `day_groups_window`
   - `list_budgets_window`
   - `auto_settings_window`
   - `expense_trend_windows`
   - `insert_budget_at`（显式 `YYYY-MM`）
3. Rust 只执行 `time_ms >= start AND time_ms < end` 聚合，不再自行用 UTC
   切本地账期。旧 `home_summary / day_groups / list_budgets / auto_settings`
   保留给 UTC 语义测试与兼容调用，生产页面不再使用。
4. 12 个账单月趋势改为逐窗口聚合（`expense_trend_windows`）。
   月起算日非 1 时 12 个账单月会跨 13 个自然月，逐窗口不会丢掉当前月。
5. `utc_offset_ms` 仍用于把明细归入本地日分组（`day_groups_window`）。
   窗口边界本身由 Dart 的本地 `DateTime` 给出，因此跨 DST 的**边界**正确；
   同一个月内日分组的 offset 若发生 DST 跳变，极少数跨跳变小时的明细可能
   归到相邻日，属已知限制（不影响月合计）。

## 影响

- 首页、明细、预算、图表、自动统计对同一批 fixture 得到完全一致的窗口端点。
- bridge 公共接口新增显式窗口函数，已用 `flutter_rust_bridge_codegen` 重新生成。
- 旧 UTC 函数不再出现在生产路径；后续若要删除，需先迁移完测试。
