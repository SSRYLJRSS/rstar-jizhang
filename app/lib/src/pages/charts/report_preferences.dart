// 报表显示偏好（UI-07 / ui-migration-v5/03-data-contracts.md §6）。
//
// 只使用现有 `getConfig/setConfig` 存纯展示偏好：不新增表、不改备份格式、
// 不进账单 DTO。key 一经实现不得改名；缺失或非法值一律回退默认。
//
// 读写在 [ReportPreferencesStore]；[ReportPreferences] 本身是纯不可变模型，
// 方便报表页和自定义报表页共享同一份解析与校验。
library;

import '../../rust/api.dart' show getConfig, setConfig;

/// 偏好 key（与数据合同逐字对齐）。
abstract final class ReportPrefKeys {
  /// 期间模式：`month` / `year`。
  static const String periodMode = 'ui_report_period_mode';

  /// 摘要卡显隐。
  static const String summaryVisible = 'ui_report_summary_visible';

  /// 本月预算卡显隐。
  static const String budgetVisible = 'ui_report_budget_visible';

  /// 支出构成卡显隐。
  static const String expenseVisible = 'ui_report_expense_visible';

  /// 逐月趋势卡显隐。
  static const String trendVisible = 'ui_report_trend_visible';

  /// 收支对比卡显隐。
  static const String compareVisible = 'ui_report_compare_visible';

  /// 每日支出卡显隐。
  static const String dailyVisible = 'ui_report_daily_visible';

  /// 收入构成卡显隐。
  static const String incomeVisible = 'ui_report_income_visible';

  /// 趋势指标：`expense` / `income` / `balance`。
  static const String trendMetric = 'ui_report_trend_metric';

  /// 趋势图形：`bar` / `line`。
  static const String trendChart = 'ui_report_trend_chart';

  /// 趋势点数：`6` / `12`。
  static const String trendMonths = 'ui_report_trend_months';

  /// 构成视图：`rank` / `donut`。
  static const String breakdownView = 'ui_report_breakdown_view';
}

/// 报表期间模式。
enum ReportPeriodMode {
  /// 月度（真实账单月，ADR-0027）。
  month,

  /// 年度（自然年，12 个自然月）。
  year,
}

/// 趋势指标。
enum TrendMetric {
  /// 支出。
  expense,

  /// 收入。
  income,

  /// 结余（收入 − 支出）。
  balance,
}

/// 趋势图形。
enum TrendChart {
  /// 柱状。
  bar,

  /// 折线。
  line,
}

/// 构成视图。
enum BreakdownView {
  /// 排行。
  rank,

  /// 占比环。
  donut,
}

/// 报表显示偏好（不可变值对象）。
class ReportPreferences {
  /// 创建偏好；所有字段都有合同默认值。
  const ReportPreferences({
    this.periodMode = ReportPeriodMode.month,
    this.summaryVisible = true,
    this.budgetVisible = true,
    this.expenseVisible = true,
    this.trendVisible = true,
    this.compareVisible = true,
    this.dailyVisible = true,
    this.incomeVisible = true,
    this.trendMetric = TrendMetric.expense,
    this.trendChart = TrendChart.bar,
    this.trendMonths = 6,
    this.breakdownView = BreakdownView.rank,
  });

  /// 期间模式。
  final ReportPeriodMode periodMode;

  /// 摘要卡。
  final bool summaryVisible;

  /// 本月预算卡（年模式只隐藏，不改保存值）。
  final bool budgetVisible;

  /// 支出构成卡。
  final bool expenseVisible;

  /// 逐月趋势卡。
  final bool trendVisible;

  /// 收支对比卡。
  final bool compareVisible;

  /// 每日支出卡（年模式只隐藏，不改保存值）。
  final bool dailyVisible;

  /// 收入构成卡。
  final bool incomeVisible;

  /// 趋势指标。
  final TrendMetric trendMetric;

  /// 趋势图形。
  final TrendChart trendChart;

  /// 趋势点数（6 / 12）。
  final int trendMonths;

  /// 构成视图。
  final BreakdownView breakdownView;

  /// 指定期间模式下所有卡片都被隐藏（用于“已在自定义报表中隐藏全部卡片”空态）。
  ///
  /// 年模式强制隐藏预算与每日支出，因此只统计另外 5 张卡。
  bool cardsHiddenIn(ReportPeriodMode mode) {
    final base =
        !summaryVisible &&
        !expenseVisible &&
        !trendVisible &&
        !compareVisible &&
        !incomeVisible;
    if (mode == ReportPeriodMode.year) return base;
    return base && !budgetVisible && !dailyVisible;
  }

  /// 从 configs 原始值解析；缺失/非法一律回退默认。
  static ReportPreferences fromValues(Map<String, String> values) {
    return ReportPreferences(
      periodMode: switch (values[ReportPrefKeys.periodMode]) {
        'year' => ReportPeriodMode.year,
        _ => ReportPeriodMode.month,
      },
      summaryVisible: _flag(values[ReportPrefKeys.summaryVisible]),
      budgetVisible: _flag(values[ReportPrefKeys.budgetVisible]),
      expenseVisible: _flag(values[ReportPrefKeys.expenseVisible]),
      trendVisible: _flag(values[ReportPrefKeys.trendVisible]),
      compareVisible: _flag(values[ReportPrefKeys.compareVisible]),
      dailyVisible: _flag(values[ReportPrefKeys.dailyVisible]),
      incomeVisible: _flag(values[ReportPrefKeys.incomeVisible]),
      trendMetric: switch (values[ReportPrefKeys.trendMetric]) {
        'income' => TrendMetric.income,
        'balance' => TrendMetric.balance,
        _ => TrendMetric.expense,
      },
      trendChart: switch (values[ReportPrefKeys.trendChart]) {
        'line' => TrendChart.line,
        _ => TrendChart.bar,
      },
      trendMonths: switch (values[ReportPrefKeys.trendMonths]) {
        '12' => 12,
        _ => 6,
      },
      breakdownView: switch (values[ReportPrefKeys.breakdownView]) {
        'donut' => BreakdownView.donut,
        _ => BreakdownView.rank,
      },
    );
  }

  /// 序列化为 configs 键值（只写非空字段；空串视为未设置）。
  Map<String, String> toValues() => <String, String>{
    ReportPrefKeys.periodMode: periodMode == ReportPeriodMode.year
        ? 'year'
        : 'month',
    ReportPrefKeys.summaryVisible: _flagValue(summaryVisible),
    ReportPrefKeys.budgetVisible: _flagValue(budgetVisible),
    ReportPrefKeys.expenseVisible: _flagValue(expenseVisible),
    ReportPrefKeys.trendVisible: _flagValue(trendVisible),
    ReportPrefKeys.compareVisible: _flagValue(compareVisible),
    ReportPrefKeys.dailyVisible: _flagValue(dailyVisible),
    ReportPrefKeys.incomeVisible: _flagValue(incomeVisible),
    ReportPrefKeys.trendMetric: switch (trendMetric) {
      TrendMetric.expense => 'expense',
      TrendMetric.income => 'income',
      TrendMetric.balance => 'balance',
    },
    ReportPrefKeys.trendChart: trendChart == TrendChart.line ? 'line' : 'bar',
    ReportPrefKeys.trendMonths: trendMonths == 12 ? '12' : '6',
    ReportPrefKeys.breakdownView: breakdownView == BreakdownView.donut
        ? 'donut'
        : 'rank',
  };

  /// 复制并覆盖部分字段。
  ReportPreferences copyWith({
    ReportPeriodMode? periodMode,
    bool? summaryVisible,
    bool? budgetVisible,
    bool? expenseVisible,
    bool? trendVisible,
    bool? compareVisible,
    bool? dailyVisible,
    bool? incomeVisible,
    TrendMetric? trendMetric,
    TrendChart? trendChart,
    int? trendMonths,
    BreakdownView? breakdownView,
  }) {
    return ReportPreferences(
      periodMode: periodMode ?? this.periodMode,
      summaryVisible: summaryVisible ?? this.summaryVisible,
      budgetVisible: budgetVisible ?? this.budgetVisible,
      expenseVisible: expenseVisible ?? this.expenseVisible,
      trendVisible: trendVisible ?? this.trendVisible,
      compareVisible: compareVisible ?? this.compareVisible,
      dailyVisible: dailyVisible ?? this.dailyVisible,
      incomeVisible: incomeVisible ?? this.incomeVisible,
      trendMetric: trendMetric ?? this.trendMetric,
      trendChart: trendChart ?? this.trendChart,
      trendMonths: trendMonths ?? this.trendMonths,
      breakdownView: breakdownView ?? this.breakdownView,
    );
  }

  /// `0` / `1` → bool；缺失或非法一律 true（合同默认）。空串是“未设置”。
  static bool _flag(String? raw) => raw == '0' ? false : true;

  static String _flagValue(bool value) => value ? '1' : '0';
}

/// 偏好读写的抽象口（页面注入用；测试可替换为内存实现）。
abstract class ReportPreferencesSource {
  /// 读取偏好。
  Future<ReportPreferences> load();

  /// 写入偏好。
  Future<void> save(ReportPreferences prefs);
}

/// 偏好读写：包一层 `getConfig/setConfig`，便于页面与测试共用。
class ReportPreferencesStore implements ReportPreferencesSource {
  /// 读取全部 key（并行读，缺失回退默认）。
  @override
  Future<ReportPreferences> load() async {
    const keys = <String>[
      ReportPrefKeys.periodMode,
      ReportPrefKeys.summaryVisible,
      ReportPrefKeys.budgetVisible,
      ReportPrefKeys.expenseVisible,
      ReportPrefKeys.trendVisible,
      ReportPrefKeys.compareVisible,
      ReportPrefKeys.dailyVisible,
      ReportPrefKeys.incomeVisible,
      ReportPrefKeys.trendMetric,
      ReportPrefKeys.trendChart,
      ReportPrefKeys.trendMonths,
      ReportPrefKeys.breakdownView,
    ];
    final raws = await Future.wait(<Future<String>>[
      for (final key in keys) getConfig(key: key),
    ]);
    final values = <String, String>{
      for (var i = 0; i < keys.length; i++) keys[i]: raws[i],
    };
    return ReportPreferences.fromValues(values);
  }

  /// 顺序写入全部 key（避免并发覆盖：调用方 await 完成后再读）。
  @override
  Future<void> save(ReportPreferences prefs) async {
    for (final entry in prefs.toValues().entries) {
      await setConfig(key: entry.key, value: entry.value);
    }
  }
}
