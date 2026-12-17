// 报表图表（UI-08）：趋势、收支对比、每日支出、构成环图。
//
// 依据 `docs/ui-migration-v5/01-target-design.md` §3.4：
// - 继续用 fl_chart，不新增依赖；
// - 构成图用分类八色（按稳定 id 取色），趋势用单蓝，收支/正负用语义色；
// - 网格/零线/坐标文字深色可读，刻度 12sp；结余图保留负值与零线；
// - 图表可点区域在页面里都有等价的列表/文字金额入口。
library;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/tokens.dart';
import 'report_models.dart';
import 'report_preferences.dart';

/// 趋势图高度。
const double _trendHeight = 180;

/// 收支对比图高度。
const double _compareHeight = 160;

/// 每日支出图高度。
const double _dailyHeight = 150;

/// 构成环图直径。
const double _ringSize = 132;

/// 环宽。
const double _ringThickness = 20;

Color _bucketColor(ReportBucket bucket, ColorScheme scheme) {
  if (bucket.isOther) return scheme.outline;
  return Tokens.categoryColor(bucket.isEmpty ? 0 : bucket.id);
}

/// 坐标轴刻度数值：cents 为账本主币 1/100 主单位，`万` 只是数值缩量而非币种单位；
/// 0/2 位小数账本的刻度数值一致（tooltip/文本按作用域币种 decimals 格式化）。
String _axisAmount(double cents) {
  final yuan = (cents / 100).round();
  final abs = yuan.abs();
  if (abs >= 10000) {
    final text = (yuan / 10000).toStringAsFixed(1);
    return '$text万';
  }
  return '$yuan';
}

TextStyle _axisStyle(BuildContext context) => TextStyle(
  fontSize: Tokens.fontCaption,
  color: Theme.of(context).colorScheme.onSurfaceVariant,
);

double _niceInterval(double minY, double maxY) {
  final span = (maxY - minY).abs();
  if (span <= 0) return 1;
  final raw = span / 4;
  if (raw <= 0) return 1;
  return raw;
}

/// 趋势图（柱/线切换不重算数据，只换渲染）。
class ReportTrendChart extends StatelessWidget {
  /// 创建趋势图。
  const ReportTrendChart({
    super.key,
    required this.points,
    required this.metric,
    required this.chart,
    required this.labelOf,
    required this.onPointTap,
  });

  /// 趋势点（旧→新）。
  final List<TrendPoint> points;

  /// 指标。
  final TrendMetric metric;

  /// 图形。
  final TrendChart chart;

  /// 横轴标签。
  final String Function(int index) labelOf;

  /// 点点击（参数为点下标）。
  final ValueChanged<int> onPointTap;

  /// 点对应金额（分）。
  int _valueOf(TrendPoint point) => switch (metric) {
    TrendMetric.expense => point.expenseCents,
    TrendMetric.income => point.incomeCents,
    TrendMetric.balance => point.balanceCents,
  };

  @override
  Widget build(BuildContext context) {
    final values = <int>[for (final point in points) _valueOf(point)];
    final accent = Tokens.accentOf(context);
    final scheme = Theme.of(context).colorScheme;
    var minValue = 0;
    var maxValue = 0;
    for (final value in values) {
      if (value < minValue) minValue = value;
      if (value > maxValue) maxValue = value;
    }
    if (maxValue == minValue) maxValue = maxValue == 0 ? 1 : maxValue;
    final padding = ((maxValue - minValue).abs() * 0.15).ceil();
    final minY = (minValue < 0 ? minValue - padding : 0).toDouble();
    final maxY = (maxValue > 0 ? maxValue + padding : 1).toDouble();
    final zeroLine = ExtraLinesData(
      horizontalLines: <HorizontalLine>[
        HorizontalLine(
          y: 0,
          color: Tokens.textTertiaryOf(context),
          strokeWidth: Tokens.borderWidth,
        ),
      ],
    );
    final titles = FlTitlesData(
      topTitles: const AxisTitles(),
      rightTitles: const AxisTitles(),
      leftTitles: AxisTitles(
        sideTitles: SideTitles(
          showTitles: true,
          reservedSize: Tokens.s32 + Tokens.s8,
          interval: _niceInterval(minY, maxY),
          getTitlesWidget: (value, meta) => Padding(
            padding: const EdgeInsets.only(right: Tokens.s4),
            child: Text(
              _axisAmount(value),
              maxLines: 1,
              style: _axisStyle(context),
            ),
          ),
        ),
      ),
      bottomTitles: AxisTitles(
        sideTitles: SideTitles(
          showTitles: true,
          reservedSize: Tokens.s20,
          interval: 1,
          getTitlesWidget: (value, meta) {
            final index = value.round();
            if (index < 0 || index >= points.length) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                labelOf(index),
                maxLines: 1,
                style: _axisStyle(context),
              ),
            );
          },
        ),
      ),
    );
    final grid = FlGridData(
      show: true,
      drawVerticalLine: false,
      getDrawingHorizontalLine: (_) => FlLine(
        color: scheme.outlineVariant.withValues(alpha: Tokens.alphaMedium),
        strokeWidth: Tokens.borderWidth,
      ),
    );
    final widget = chart == TrendChart.bar
        ? BarChart(
            BarChartData(
              minY: minY,
              maxY: maxY,
              gridData: grid,
              borderData: FlBorderData(show: false),
              titlesData: titles,
              extraLinesData: metric == TrendMetric.balance
                  ? zeroLine
                  : const ExtraLinesData(),
              barTouchData: BarTouchData(
                touchCallback: (event, response) {
                  if (event is! FlTapUpEvent) return;
                  final index = response?.spot?.touchedBarGroupIndex;
                  if (index == null || index < 0 || index >= points.length) {
                    return;
                  }
                  onPointTap(index);
                },
                touchTooltipData: BarTouchTooltipData(
                  getTooltipItem: (group, groupIndex, rod, rodIndex) =>
                      BarTooltipItem(
                        moneyTextOf(
                          rod.toY.round(),
                          currency: CurrencyScope.maybeCurrencyOf(context),
                        ),
                        TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onInverseSurface,
                        ),
                      ),
                ),
              ),
              barGroups: <BarChartGroupData>[
                for (var i = 0; i < values.length; i++)
                  BarChartGroupData(
                    x: i,
                    barRods: <BarChartRodData>[
                      BarChartRodData(
                        toY: values[i].toDouble(),
                        fromY: 0,
                        color: accent,
                        width: points.length > 8 ? Tokens.s4 + 2 : Tokens.s12,
                        borderRadius: Tokens.br8,
                      ),
                    ],
                  ),
              ],
            ),
          )
        : LineChart(
            LineChartData(
              minX: 0,
              maxX: (points.length - 1).toDouble(),
              minY: minY,
              maxY: maxY,
              gridData: grid,
              borderData: FlBorderData(show: false),
              titlesData: titles,
              extraLinesData: metric == TrendMetric.balance
                  ? zeroLine
                  : const ExtraLinesData(),
              lineTouchData: LineTouchData(
                touchCallback: (event, response) {
                  if (event is! FlTapUpEvent) return;
                  final spots = response?.lineBarSpots;
                  if (spots == null || spots.isEmpty) return;
                  final index = spots.first.spotIndex;
                  if (index < 0 || index >= points.length) return;
                  onPointTap(index);
                },
                touchTooltipData: LineTouchTooltipData(
                  getTooltipItems: (spots) => <LineTooltipItem>[
                    for (final spot in spots)
                      LineTooltipItem(
                        moneyTextOf(
                          spot.y.round(),
                          currency: CurrencyScope.maybeCurrencyOf(context),
                        ),
                        TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onInverseSurface,
                        ),
                      ),
                  ],
                ),
              ),
              lineBarsData: <LineChartBarData>[
                LineChartBarData(
                  spots: <FlSpot>[
                    for (var i = 0; i < values.length; i++)
                      FlSpot(i.toDouble(), values[i].toDouble()),
                  ],
                  isCurved: false,
                  color: accent,
                  barWidth: Tokens.progressMarkerWidth,
                  dotData: const FlDotData(show: true),
                  belowBarData: BarAreaData(
                    show: metric != TrendMetric.balance,
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        accent.withValues(alpha: Tokens.alphaMedium),
                        accent.withValues(alpha: Tokens.alphaSoft),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
    return SizedBox(height: _trendHeight, child: widget);
  }
}

/// 收支对比：同一趋势数据的两根柱（支出红 / 收入绿）。
class ReportCompareChart extends StatelessWidget {
  /// 创建对比图。
  const ReportCompareChart({
    super.key,
    required this.points,
    required this.labelOf,
    this.onPointTap,
  });

  /// 趋势点。
  final List<TrendPoint> points;

  /// 横轴标签。
  final String Function(int index) labelOf;

  /// 点点击（null = 图表不可点，避免出现没有等价列表入口的可点区域）。
  final ValueChanged<int>? onPointTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final expenseColor = Tokens.expenseOf(context);
    final incomeColor = Tokens.incomeOf(context);
    var maxValue = 0;
    for (final point in points) {
      if (point.expenseCents > maxValue) maxValue = point.expenseCents;
      if (point.incomeCents > maxValue) maxValue = point.incomeCents;
    }
    if (maxValue <= 0) maxValue = 1;
    final maxY = (maxValue * 1.15).ceil().toDouble();
    return SizedBox(
      height: _compareHeight,
      child: BarChart(
        BarChartData(
          minY: 0,
          maxY: maxY,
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
            leftTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: Tokens.s32 + Tokens.s8,
                interval: _niceInterval(0, maxY),
                getTitlesWidget: (value, meta) => Padding(
                  padding: const EdgeInsets.only(right: Tokens.s4),
                  child: Text(
                    _axisAmount(value),
                    maxLines: 1,
                    style: _axisStyle(context),
                  ),
                ),
              ),
            ),
            bottomTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: Tokens.s20,
                interval: 1,
                getTitlesWidget: (value, meta) {
                  final index = value.round();
                  if (index < 0 || index >= points.length) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: Tokens.s4),
                    child: Text(
                      labelOf(index),
                      maxLines: 1,
                      style: _axisStyle(context),
                    ),
                  );
                },
              ),
            ),
          ),
          barTouchData: BarTouchData(
            enabled: onPointTap != null,
            touchCallback: (event, response) {
              final callback = onPointTap;
              if (callback == null) return;
              if (event is! FlTapUpEvent) return;
              final index = response?.spot?.touchedBarGroupIndex;
              if (index == null || index < 0 || index >= points.length) {
                return;
              }
              callback(index);
            },
          ),
          barGroups: <BarChartGroupData>[
            for (var i = 0; i < points.length; i++)
              BarChartGroupData(
                x: i,
                barsSpace: 2,
                barRods: <BarChartRodData>[
                  BarChartRodData(
                    toY: points[i].expenseCents.toDouble(),
                    color: expenseColor,
                    width: points.length > 8 ? 3 : 6,
                    borderRadius: Tokens.br8,
                  ),
                  BarChartRodData(
                    toY: points[i].incomeCents.toDouble(),
                    color: incomeColor,
                    width: points.length > 8 ? 3 : 6,
                    borderRadius: Tokens.br8,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// 每日支出柱图（仅月模式）。
class ReportDailyChart extends StatelessWidget {
  /// 创建每日支出图。
  const ReportDailyChart({
    super.key,
    required this.days,
    required this.onDayTap,
  });

  /// 每日支出点。
  final List<DailyExpensePoint> days;

  /// 点点击（参数为 days 下标）。
  final ValueChanged<int> onDayTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final expenseColor = Tokens.expenseOf(context);
    var maxValue = 0;
    for (final day in days) {
      if (day.expenseCents > maxValue) maxValue = day.expenseCents;
    }
    if (maxValue <= 0) maxValue = 1;
    final maxY = (maxValue * 1.15).ceil().toDouble();
    return SizedBox(
      height: _dailyHeight,
      child: BarChart(
        BarChartData(
          minY: 0,
          maxY: maxY,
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
                  if (index < 0 || index >= days.length) {
                    return const SizedBox.shrink();
                  }
                  final day = days[index].day.day;
                  if (day != 1 && day % 5 != 0) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: Tokens.s4),
                    child: Text(
                      '$day',
                      maxLines: 1,
                      style: _axisStyle(context),
                    ),
                  );
                },
              ),
            ),
          ),
          barTouchData: BarTouchData(
            touchCallback: (event, response) {
              if (event is! FlTapUpEvent) return;
              final index = response?.spot?.touchedBarGroupIndex;
              if (index == null || index < 0 || index >= days.length) return;
              onDayTap(index);
            },
          ),
          barGroups: <BarChartGroupData>[
            for (var i = 0; i < days.length; i++)
              BarChartGroupData(
                x: i,
                barRods: <BarChartRodData>[
                  BarChartRodData(
                    toY: days[i].expenseCents.toDouble(),
                    color: expenseColor,
                    width: 4,
                    borderRadius: Tokens.br8,
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// 构成环图（排行/占比共享 buckets）。
class ReportDonut extends StatelessWidget {
  /// 创建构成环图。
  const ReportDonut({
    super.key,
    required this.buckets,
    required this.totalCents,
    required this.centerLabel,
    required this.onBucketTap,
  });

  /// 桶（已按展示规则取 Top5 + 其他或全部）。
  final List<ReportBucket> buckets;

  /// 分母（桶合计）。
  final int totalCents;

  /// 中心标签（总支出）。
  final String centerLabel;

  /// 点击桶（参数为 buckets 下标）。
  final ValueChanged<int> onBucketTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasData = buckets.isNotEmpty && totalCents > 0;
    final sections = <PieChartSectionData>[
      if (hasData)
        for (var i = 0; i < buckets.length; i++)
          PieChartSectionData(
            value: buckets[i].amountCents.toDouble(),
            color: _bucketColor(buckets[i], scheme),
            radius: _ringThickness,
            showTitle: false,
          )
      else
        PieChartSectionData(
          value: 1,
          color: scheme.outlineVariant,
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
              sectionsSpace: hasData ? 2 : 0,
              startDegreeOffset: -90,
              pieTouchData: PieTouchData(
                enabled: hasData,
                touchCallback: (event, response) {
                  if (event is! FlTapUpEvent) return;
                  final index = response?.touchedSection?.touchedSectionIndex;
                  if (index == null || index < 0 || index >= buckets.length) {
                    return;
                  }
                  onBucketTap(index);
                },
              ),
            ),
          ),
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
                  MoneyText(totalCents, size: MoneySize.label),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
