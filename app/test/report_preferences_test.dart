// UI-07 纯逻辑测试：报表显示偏好的 key、默认、非法回退与序列化。
//
// 依据 docs/ui-migration-v5/03-data-contracts.md §6（key 不得改名，非法回退默认）。

import 'package:flutter_test/flutter_test.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';

void main() {
  group('ReportPreferences · 默认与回退', () {
    test('空 map → 全部合同默认值', () {
      final p = ReportPreferences.fromValues(const <String, String>{});
      expect(p.periodMode, ReportPeriodMode.month);
      expect(p.summaryVisible, isTrue);
      expect(p.budgetVisible, isTrue);
      expect(p.expenseVisible, isTrue);
      expect(p.trendVisible, isTrue);
      expect(p.compareVisible, isTrue);
      expect(p.dailyVisible, isTrue);
      expect(p.incomeVisible, isTrue);
      expect(p.trendMetric, TrendMetric.expense);
      expect(p.trendChart, TrendChart.bar);
      expect(p.trendMonths, 6);
      expect(p.breakdownView, BreakdownView.rank);
    });

    test('非法值一律回退默认，不抛异常', () {
      final p = ReportPreferences.fromValues(const <String, String>{
        ReportPrefKeys.periodMode: 'week',
        ReportPrefKeys.trendMetric: 'profit',
        ReportPrefKeys.trendChart: 'pie',
        ReportPrefKeys.trendMonths: '3',
        ReportPrefKeys.breakdownView: 'table',
        ReportPrefKeys.summaryVisible: 'yes',
      });
      expect(p.periodMode, ReportPeriodMode.month);
      expect(p.trendMetric, TrendMetric.expense);
      expect(p.trendChart, TrendChart.bar);
      expect(p.trendMonths, 6);
      expect(p.breakdownView, BreakdownView.rank);
      // 只有 '0' 表示关闭；其它任何值按默认显示。
      expect(p.summaryVisible, isTrue);
    });

    test('显式关闭只认 0', () {
      final p = ReportPreferences.fromValues(const <String, String>{
        ReportPrefKeys.summaryVisible: '0',
        ReportPrefKeys.budgetVisible: '0',
        ReportPrefKeys.dailyVisible: '0',
      });
      expect(p.summaryVisible, isFalse);
      expect(p.budgetVisible, isFalse);
      expect(p.dailyVisible, isFalse);
      expect(p.expenseVisible, isTrue);
    });

    test('合法枚举值解析', () {
      final p = ReportPreferences.fromValues(const <String, String>{
        ReportPrefKeys.periodMode: 'year',
        ReportPrefKeys.trendMetric: 'balance',
        ReportPrefKeys.trendChart: 'line',
        ReportPrefKeys.trendMonths: '12',
        ReportPrefKeys.breakdownView: 'donut',
      });
      expect(p.periodMode, ReportPeriodMode.year);
      expect(p.trendMetric, TrendMetric.balance);
      expect(p.trendChart, TrendChart.line);
      expect(p.trendMonths, 12);
      expect(p.breakdownView, BreakdownView.donut);
    });
  });

  group('ReportPreferences · 序列化', () {
    test('toValues → fromValues 往返一致', () {
      const source = ReportPreferences(
        periodMode: ReportPeriodMode.year,
        summaryVisible: false,
        budgetVisible: true,
        expenseVisible: false,
        trendVisible: true,
        compareVisible: false,
        dailyVisible: true,
        incomeVisible: false,
        trendMetric: TrendMetric.income,
        trendChart: TrendChart.line,
        trendMonths: 12,
        breakdownView: BreakdownView.donut,
      );
      final round = ReportPreferences.fromValues(source.toValues());
      expect(round.toValues(), source.toValues());
      expect(round.periodMode, ReportPeriodMode.year);
      expect(round.trendMonths, 12);
    });

    test('key 与合同逐字一致', () {
      expect(ReportPrefKeys.periodMode, 'ui_report_period_mode');
      expect(ReportPrefKeys.summaryVisible, 'ui_report_summary_visible');
      expect(ReportPrefKeys.budgetVisible, 'ui_report_budget_visible');
      expect(ReportPrefKeys.expenseVisible, 'ui_report_expense_visible');
      expect(ReportPrefKeys.trendVisible, 'ui_report_trend_visible');
      expect(ReportPrefKeys.compareVisible, 'ui_report_compare_visible');
      expect(ReportPrefKeys.dailyVisible, 'ui_report_daily_visible');
      expect(ReportPrefKeys.incomeVisible, 'ui_report_income_visible');
      expect(ReportPrefKeys.trendMetric, 'ui_report_trend_metric');
      expect(ReportPrefKeys.trendChart, 'ui_report_trend_chart');
      expect(ReportPrefKeys.trendMonths, 'ui_report_trend_months');
      expect(ReportPrefKeys.breakdownView, 'ui_report_breakdown_view');
    });
  });

  group('ReportPreferences · 全部隐藏空态', () {
    test('月模式需要 7 张卡全关才判定为全隐藏', () {
      const onlyBaseOff = ReportPreferences(
        summaryVisible: false,
        expenseVisible: false,
        trendVisible: false,
        compareVisible: false,
        incomeVisible: false,
      );
      // 月模式：预算/每日仍开 → 不是全隐藏
      expect(onlyBaseOff.cardsHiddenIn(ReportPeriodMode.month), isFalse);
      // 年模式：预算/每日本身不显示 → 全隐藏
      expect(onlyBaseOff.cardsHiddenIn(ReportPeriodMode.year), isTrue);

      const allOff = ReportPreferences(
        summaryVisible: false,
        budgetVisible: false,
        expenseVisible: false,
        trendVisible: false,
        compareVisible: false,
        dailyVisible: false,
        incomeVisible: false,
      );
      expect(allOff.cardsHiddenIn(ReportPeriodMode.month), isTrue);
    });
  });
}
