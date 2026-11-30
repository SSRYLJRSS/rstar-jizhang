// 报表 Tab（WP-20 重做）：支出卡（维度胶囊 + 环形图 + 图例）+ 逐月支出折线 + 支出排行 + 收入卡。
//
// 规格：`docs/ui-spec/06-spec-account-report.md` §3；对照 `build-cache/orig-ui/24-tab-chart.*`
// （bounds 以 .txt 为准，密度 2.75px/dp）。
//
// 顶栏由外壳提供（`‹ 2026-11 ›` + 选择账本），本页内**不再画顶栏**；月份翻档由外壳经
// GlobalKey 调 [ChartsPageState.shift]，当前区间标题经 [ChartsPage.onTitleChanged] 回传外壳。
//
// 数据口径（金额一律 i64 分，无浮点存储；浮点只用于图表坐标换算）：
// - 区间总览 / 大类占比 / 收入合计 / 逐月序列：bridge `chart_summary`（Rust 侧聚合，
//   `not_include` 剔除、只计对应类型；逐月序列 = 12 桶的月窗口）。Dart 不重算业务口径；
// - 小类（二级分类）与收入「类别」切片：bridge 只给一级分类，故用同月 `day_groups` 明细
//   在 Dart 侧按 `categoryName` 聚合（过滤条件与 Rust 一致：`includeInBudget`，类型匹配）；
// - 占比：金额 ×1000 整除总额得千分位，末档吸收四舍五入误差，保证排行占比之和恒为 100.0%。
//
// 维度缺口（TODO WP-22）：bridge `chart_summary` 只有一级分类聚合，标签 / 角色 / 商家 /
// 账户四个维度无数据来源，故**隐藏**这些页签（不用假数据填充）。
library;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/money_text.dart';
import '../design/components/pill_tabs.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';

/// 逐月支出卡的桶数（12 个月，以当前账单月为末桶）。
const int _monthBuckets = 12;

/// 环形图直径（原版实测 330px / 2.75 = 120dp）。
const double _ringSize = 120;

/// 环形图环宽（原版视觉约 20dp，取 18dp 保证中心留出金额位置）。
const double _ringThickness = 18;

/// 环形扇区间隙（有数据时 2dp，与设计语言「连续圆角」留白一致）。
const double _ringSectionSpace = 2;

/// 逐月折线高度（原版 440px / 2.75 = 160dp）。
const double _monthlyChartHeight = 160;

/// 支出维度页签下标：小类（二级分类）。
const int _dimSubcategory = 0;

/// 支出维度页签下标：大类（一级分类）。
const int _dimCategory = 1;

/// 环形图右侧图例最多显示条数（其余进下方排行榜）。
const int _legendLimit = 5;

/// 明细类型：支出。
const int _typeExpense = 0;

/// 明细类型：收入。
const int _typeIncome = 1;

/// 报表页。
///
/// [embedded] 为 true 时（外壳「报表」Tab）不再自带 Scaffold / AppBar。
class ChartsPage extends StatefulWidget {
  /// 创建报表页。
  const ChartsPage({super.key, this.embedded = false, this.onTitleChanged});

  /// 是否嵌入外壳（无 Scaffold / AppBar）。
  final bool embedded;

  /// 当前区间标题变化回调（如 `2026-11`）；外壳顶栏据此显示月份。
  final ValueChanged<String>? onTitleChanged;

  @override
  State<ChartsPage> createState() => ChartsPageState();
}

/// 报表页状态（公开：外壳经 GlobalKey 调用 [reload] / [shift]）。
class ChartsPageState extends State<ChartsPage> {
  /// 月视图锚点（毫秒 UTC；null = 含今天的账单月）。
  int? _anchorMs;

  /// 当前区间窗口（毫秒 UTC，左闭右开）与标题。
  int _startMs = 0;
  int _endMs = 0;
  String _title = '';

  /// 当月聚合结果（bridge）。
  ChartDto? _chart;

  /// 支出「小类」切片（Dart 侧按明细聚合，降序）。
  List<ChartCategoryDto> _expenseSlices = const <ChartCategoryDto>[];

  /// 收入「类别」切片（Dart 侧按明细聚合，降序）。
  List<ChartCategoryDto> _incomeSlices = const <ChartCategoryDto>[];

  /// 逐月支出（12 桶，分；末桶 = 当前账单月）。
  List<int> _monthlyCents = const <int>[];

  /// 逐月桶对应的月份数字（1~12，仅用于横轴文案）。
  List<int> _monthlyMonths = const <int>[];

  /// 当前选中的支出维度（小类 / 大类）。
  int _expenseDim = _dimSubcategory;

  String? _error;

  @override
  void initState() {
    super.initState();
    reload();
  }

  /// 加载当前账单月的图表数据 + 12 个月支出序列。
  Future<void> reload() async {
    try {
      final info = await ensureDb();
      final now = DateTime.now();
      final anchor = _anchorMs ?? now.millisecondsSinceEpoch;
      final offset = now.timeZoneOffset.inMilliseconds;
      final window = await billingMonthWindow(
        monthStart: info.monthStart,
        anchorMs: anchor,
      );
      final start = window.$1;
      final end = window.$2;
      final chart = await chartSummary(
        bookId: info.bookId,
        startMs: start,
        endMs: end,
        utcOffsetMs: offset,
      );
      final month = await dayGroups(
        bookId: info.bookId,
        monthStart: info.monthStart,
        anchorMs: anchor,
        utcOffsetMs: offset,
      );
      // 12 个月窗口：日历运算仍走 bridge（Dart 不做日历计算），
      // 以当前账单月为末桶向前取 11 个账单月窗口起点。
      final monthStarts = <int>[start];
      var cursor = start;
      for (var i = 1; i < _monthBuckets; i++) {
        final prev = await billingMonthWindow(
          monthStart: info.monthStart,
          anchorMs: cursor - 1,
        );
        cursor = prev.$1;
        monthStarts.insert(0, cursor);
      }
      final yearChart = await chartSummary(
        bookId: info.bookId,
        startMs: monthStarts.first,
        endMs: end,
        utcOffsetMs: offset,
      );
      // 跨 12 个月窗口时 Rust 按月分桶（trend_unit = 1，恒 12 桶）；
      // 桶 i 的口径 = 窗口起点所在 UTC 月份 + i（月起算日非 1 时按自然月归桶，
      // 与原版「逐月支出」同法）。
      final monthly = <int>[];
      if (yearChart.trendUnit == 1 && yearChart.trend.length == _monthBuckets) {
        for (final v in yearChart.trend) {
          monthly.add(v.toInt());
        }
      } else {
        // 防御：bridge 口径变化时不造假数据，留空并标注缺口
        // TODO(WP-22)：补 bridge 月度序列后移除本兜底
        monthly.addAll(List<int>.filled(_monthBuckets, 0));
      }
      final monthlyMonths = <int>[
        for (final ms in monthStarts)
          // 标签口径与 Rust 分桶一致：账单月窗口按 UTC 自然日划定
          // （`timeutil::billing_month_start_ms`），故月份取 UTC 口径。
          DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).month,
      ];
      // 标题同用 UTC 口径（窗口起点所在月），与桥的月窗口语义一致
      final titleDate = DateTime.fromMillisecondsSinceEpoch(start, isUtc: true);
      final title = monthTitle(titleDate.year, titleDate.month);
      if (!mounted) return;
      setState(() {
        _startMs = start;
        _endMs = end;
        _title = title;
        _chart = chart;
        _expenseSlices = _aggregateByCategory(month, _typeExpense);
        _incomeSlices = _aggregateByCategory(month, _typeIncome);
        _monthlyCents = monthly;
        _monthlyMonths = monthlyMonths;
        _error = null;
      });
      // 外壳顶栏 `‹ 2026-11 ›` 跟随当前区间（异步回调，不在 build 期触发 setState）
      widget.onTitleChanged?.call(title);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _chart = null;
      });
    }
  }

  /// ‹ › 前后翻一个账单月（上一月以窗口起点 -1 为锚，下一月以窗口终点为锚，
  /// 与明细列表 `day_groups` 完全同法）。
  Future<void> shift(int dir) async {
    if (_chart == null) return;
    setState(() => _anchorMs = dir < 0 ? _startMs - 1 : _endMs);
    await reload();
  }

  /// 按月明细在 Dart 侧聚合到分类（口径与 Rust `chart_summary` 对齐：
  /// `include_in_budget` = 未标记不计入，类型必须匹配；空分类名 = 未分类）。
  List<ChartCategoryDto> _aggregateByCategory(
    MonthDetailDto month,
    int detailType,
  ) {
    final sums = <String, int>{};
    for (final day in month.days) {
      for (final row in day.rows) {
        if (!row.includeInBudget) continue;
        if (row.detailType != detailType) continue;
        sums[row.categoryName] = (sums[row.categoryName] ?? 0) + row.amountCents;
      }
    }
    final out = <ChartCategoryDto>[
      for (final entry in sums.entries)
        ChartCategoryDto(name: entry.key, amountCents: entry.value),
    ];
    out.sort((a, b) {
      final byAmount = b.amountCents.compareTo(a.amountCents);
      return byAmount != 0 ? byAmount : a.name.compareTo(b.name);
    });
    return out;
  }

  /// 切片合计（分）。
  int _totalOf(List<ChartCategoryDto> slices) =>
      slices.fold<int>(0, (sum, slice) => sum + slice.amountCents);

  /// 千分位占比（末档吸收取整误差，保证之和 = 1000）。
  List<int> _permille(List<ChartCategoryDto> slices) {
    final total = _totalOf(slices);
    if (total <= 0) return List<int>.filled(slices.length, 0);
    final out = <int>[];
    var used = 0;
    for (var i = 0; i < slices.length; i++) {
      if (i == slices.length - 1) {
        out.add(1000 - used);
        break;
      }
      final part = slices[i].amountCents * 1000 ~/ total;
      out.add(part);
      used += part;
    }
    return out;
  }

  /// 千分位整数 → `12.3%`。
  String _percentText(int permille) => '${permille ~/ 10}.${permille % 10}%';

  /// 切片名（空串 = 未分类，走 l10n）。
  String _sliceName(String name, RstarStrings s) =>
      name.isEmpty ? s.uncategorized : name;

  /// 进入明细列表（`/list` 尚不支持筛选参数 → 只跳列表，见交付报告缺口）。
  ///
  /// 返回后重载一次：明细页可能改过账目。
  Future<void> _openDetails(String categoryName) async {
    await Navigator.of(context).pushNamed(
      '/list',
      // 预留：WP-19 明细页接入筛选参数后即可生效（当前路由忽略 arguments）
      arguments: <String, Object>{'categoryName': categoryName},
    );
    if (mounted) await reload();
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final chart = _chart;
    final body = _error != null
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(Tokens.s24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('${s.loadFailed}: $_error', textAlign: TextAlign.center),
                  const SizedBox(height: Tokens.s12),
                  FilledButton(onPressed: reload, child: Text(s.retry)),
                ],
              ),
            ),
          )
        : chart == null
        ? const Center(child: CircularProgressIndicator())
        : RefreshIndicator(
            onRefresh: reload,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s8,
                vertical: Tokens.s8,
              ),
              children: <Widget>[
                if (!widget.embedded) _periodNav(s),
                _expenseCard(s, chart),
                const SizedBox(height: Tokens.s12),
                _monthlyCard(s),
                const SizedBox(height: Tokens.s12),
                _incomeCard(s, chart),
                const SizedBox(height: Tokens.s32 * 2),
              ],
            ),
          );
    if (widget.embedded) return body;
    return Scaffold(
      appBar: AppBar(title: Text(s.entryCharts)),
      body: body,
    );
  }

  /// 独立路由（`/charts`）用的页内月份导航：‹ 标题 ›。
  ///
  /// 嵌入外壳时顶栏由外壳提供，本行不渲染（避免两处月份导航）。
  Widget _periodNav(RstarStrings s) {
    final theme = Theme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        IconButton(
          icon: const Icon(Icons.chevron_left),
          tooltip: s.prevPeriod,
          onPressed: () => shift(-1),
        ),
        Text(
          _title,
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        IconButton(
          icon: const Icon(Icons.chevron_right),
          tooltip: s.nextPeriod,
          onPressed: () => shift(1),
        ),
      ],
    );
  }

  /// 支出卡：维度胶囊（小类 / 大类）+ 环形图 + 右侧提示条与图例。
  Widget _expenseCard(RstarStrings s, ChartDto chart) {
    final slices = _expenseDim == _dimCategory
        ? chart.categories
        : _expenseSlices;
    final total = _expenseDim == _dimCategory
        ? chart.expenseCents
        : _totalOf(slices);
    final percents = _permille(slices);
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // TODO(WP-22)：标签 / 角色 / 商家 / 账户 维度待 bridge 扩展后补页签
          PillTabs(
            items: <String>[s.dimSubcategory, s.dimCategory],
            selectedIndex: _expenseDim,
            onChanged: (index) => setState(() => _expenseDim = index),
          ),
          const SizedBox(height: Tokens.s12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _DonutChart(
                  slices: slices,
                  totalCents: total,
                  amountKind: MoneyKind.expense,
                  ringColor: Tokens.expenseOf(context),
                  centerLabel: s.totalExpense,
                  onSectionTap: (index) =>
                      _openDetails(slices[index].name),
                ),
                const SizedBox(width: Tokens.s16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      _tipBar(s.chartTipTap),
                      const SizedBox(height: Tokens.s12),
                      if (slices.isEmpty)
                        Text(
                          s.noExpenseData,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        )
                      else
                        for (var i = 0; i < slices.length; i++)
                          if (i < _legendLimit)
                            _legendRow(i, slices[i], percents[i], s),
                      if (slices.length > _legendLimit)
                        Padding(
                          padding: const EdgeInsets.only(top: Tokens.s4),
                          child: Text(
                            s.moreCount(slices.length - _legendLimit),
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 逐月支出卡：标题 + 12 个月折线（渐变填充）。
  Widget _monthlyCard(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final expenseColor = Tokens.expenseOf(context);
    final values = _monthlyCents;
    final spots = <FlSpot>[
      for (var i = 0; i < values.length; i++)
        FlSpot(i.toDouble(), values[i].toDouble()),
    ];
    var maxCents = 0;
    for (final v in values) {
      if (v > maxCents) maxCents = v;
    }
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.monthlyExpense, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s16),
          SizedBox(
            height: _monthlyChartHeight,
            child: LineChart(
              LineChartData(
                minX: 0,
                maxX: (_monthBuckets - 1).toDouble(),
                minY: 0,
                // 全 0 时给一个虚拟上限，避免贴底/除零
                maxY: maxCents > 0 ? maxCents * 1.15 : 1,
                gridData: FlGridData(
                  show: true,
                  drawVerticalLine: false,
                  getDrawingHorizontalLine: (_) => FlLine(
                    color: scheme.outlineVariant.withValues(
                      alpha: Tokens.alphaMedium,
                    ),
                    strokeWidth: Tokens.borderWidth,
                  ),
                ),
                borderData: FlBorderData(show: false),
                titlesData: FlTitlesData(
                  topTitles: const AxisTitles(),
                  rightTitles: const AxisTitles(),
                  leftTitles: const AxisTitles(),
                  bottomTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: Tokens.s20,
                      interval: 1,
                      getTitlesWidget: (value, meta) {
                        final index = value.round();
                        if (index < 0 || index >= _monthlyMonths.length) {
                          return const SizedBox.shrink();
                        }
                        return Padding(
                          padding: const EdgeInsets.only(top: Tokens.s4),
                          child: Text(
                            s.monthLabel(_monthlyMonths[index]),
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                lineTouchData: const LineTouchData(enabled: false),
                lineBarsData: <LineChartBarData>[
                  LineChartBarData(
                    spots: spots,
                    isCurved: false,
                    barWidth: Tokens.progressMarkerWidth,
                    color: expenseColor,
                    dotData: const FlDotData(show: false),
                    belowBarData: BarAreaData(
                      show: true,
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[
                          expenseColor.withValues(alpha: Tokens.alphaStrong),
                          expenseColor.withValues(alpha: Tokens.alphaSoft),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 收入卡：维度胶囊（仅类别）+ 环形图 + 图例 + 排行。
  Widget _incomeCard(RstarStrings s, ChartDto chart) {
    final slices = _incomeSlices;
    final total = chart.incomeCents;
    final percents = _permille(slices);
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // TODO(WP-22)：标签 / 角色 / 商家 / 账户 收入维度待 bridge 扩展
          PillTabs(
            items: <String>[s.dimType],
            selectedIndex: 0,
            onChanged: (_) {},
          ),
          const SizedBox(height: Tokens.s12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _DonutChart(
                  slices: slices,
                  totalCents: total,
                  amountKind: MoneyKind.income,
                  ringColor: Tokens.incomeOf(context),
                  centerLabel: s.totalIncome,
                  onSectionTap: (index) => _openDetails(slices[index].name),
                ),
                const SizedBox(width: Tokens.s16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (slices.isEmpty)
                        Text(
                          s.noIncomeData,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        )
                      else
                        for (var i = 0; i < slices.length; i++)
                          if (i < _legendLimit)
                            _legendRow(i, slices[i], percents[i], s)
                          else if (i == _legendLimit)
                            Padding(
                              padding: const EdgeInsets.only(top: Tokens.s4),
                              child: Text(
                                s.moreCount(slices.length - _legendLimit),
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.onSurfaceVariant,
                                    ),
                              ),
                            ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 环形图右侧的一行图例（色点 + 名称 + 金额 + 占比，整行可点进明细）。
  ///
  /// 早期另有「支出排行卡」把同一批数据再列一遍（截图里 3 行出现两次），
  /// 2026-11-29 装机验收发现重复，合并回图例：原版也是环图右侧直接列排行。
  Widget _legendRow(
    int index,
    ChartCategoryDto slice,
    int permille,
    RstarStrings s,
  ) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: () => _openDetails(slice.name),
      borderRadius: Tokens.br8,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
        child: Row(
          children: <Widget>[
            _dot(Tokens.categoryColor(index)),
            const SizedBox(width: Tokens.s8),
            Expanded(
              child: Text(
                _sliceName(slice.name, s),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ),
            const SizedBox(width: Tokens.s8),
            MoneyText(slice.amountCents, size: MoneySize.label),
            const SizedBox(width: Tokens.s8),
            SizedBox(
              width: Tokens.s32 * 2,
              child: Text(
                _percentText(permille),
                textAlign: TextAlign.right,
                maxLines: 1,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: theme.colorScheme.onSurfaceVariant,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 色点（与环形图扇区同色）。
  Widget _dot(Color color) => Container(
    width: Tokens.s8,
    height: Tokens.s8,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );

  /// 提示条「所有图表均可点击查看详情」（原版为粉色胶囊，这里走容器色阶）。
  Widget _tipBar(String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s12,
        vertical: Tokens.s8,
      ),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: Tokens.br12,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.touch_app_outlined,
            size: Tokens.iconSm,
            color: scheme.onSecondaryContainer,
          ),
          const SizedBox(width: Tokens.s4),
          Flexible(
            child: Text(
              text,
              maxLines: 2,
              style: TextStyle(
                fontSize: Tokens.fontCaption,
                color: scheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 环形图：fl_chart `PieChart` + 中心「总支出 / 金额」。
///
/// 无数据时画一整圈单色环（原版空态同款），有数据时按切片金额分配角度。
class _DonutChart extends StatelessWidget {
  const _DonutChart({
    required this.slices,
    required this.totalCents,
    required this.amountKind,
    required this.ringColor,
    required this.centerLabel,
    required this.onSectionTap,
  });

  /// 切片（金额降序）。
  final List<ChartCategoryDto> slices;

  /// 合计（分，用于中心金额与占比锚点）。
  final int totalCents;

  /// 中心金额语义色（支出红 / 收入绿）。
  final MoneyKind amountKind;

  /// 空态整圈颜色（支出红 / 收入绿）。
  final Color ringColor;

  /// 中心标签（总支出 / 总收入）。
  final String centerLabel;

  /// 扇区点击回调（参数为切片下标）。
  final ValueChanged<int> onSectionTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasData = slices.isNotEmpty && totalCents > 0;
    final sections = hasData
        ? <PieChartSectionData>[
            for (var i = 0; i < slices.length; i++)
              PieChartSectionData(
                value: slices[i].amountCents.toDouble(),
                color: Tokens.categoryColor(i),
                radius: _ringThickness,
                showTitle: false,
              ),
          ]
        : <PieChartSectionData>[
            PieChartSectionData(
              value: 1,
              color: ringColor,
              radius: _ringThickness,
              showTitle: false,
            ),
          ];
    return SizedBox(
      width: _ringSize,
      height: _ringSize,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          PieChart(
            PieChartData(
              sections: sections,
              centerSpaceRadius: _ringSize / 2 - _ringThickness,
              sectionsSpace: hasData ? _ringSectionSpace : 0,
              startDegreeOffset: -90,
              pieTouchData: PieTouchData(
                enabled: hasData,
                touchCallback: (event, response) {
                  if (event is! FlTapUpEvent) return;
                  final index = response?.touchedSection?.touchedSectionIndex;
                  if (index == null || index < 0 || index >= slices.length) {
                    return;
                  }
                  onSectionTap(index);
                },
              ),
            ),
          ),
          // 中心文案：定宽 + scaleDown，长金额不会溢出环心
          SizedBox(
            width: _ringSize - _ringThickness * 2 - Tokens.s8,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    centerLabel,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: Tokens.fontCaption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                  MoneyText(
                    totalCents,
                    kind: amountKind,
                    size: MoneySize.label,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
