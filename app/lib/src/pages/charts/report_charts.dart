// 报表图表（UI-08）：趋势、收支对比、每日支出、构成环图。
//
// 依据 `docs/ui-migration-v5/01-target-design.md` §3.4：
// - 继续用 fl_chart，不新增依赖；
// - 构成图用分类八色（按稳定 id 取色），趋势用单蓝，收支/正负用语义色；
// - 网格/零线/坐标文字深色可读，刻度 12sp；结余图保留负值与零线；
// - 图表可点区域在页面里都有等价的列表/文字金额入口。
library;

import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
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

/// 坐标轴刻度数值：cents 为账本主币 1/100 主单位，缩量单位由 l10n 决定
/// （不是币种单位）；0/2 位小数账本的刻度数值一致（tooltip/文本按作用域币种
/// decimals 格式化）。
String _axisAmount(double cents, RstarStrings s) =>
    s.chartAxisAmount((cents / 100).round());

TextStyle _axisStyle(BuildContext context) => TextStyle(
  fontSize: Tokens.fontCaption,
  color: Theme.of(context).colorScheme.onSurfaceVariant,
);

/// 坐标轴刻度步长：1/2/5 × 10^n，且不小于 1 元（100 分）。
///
/// 轴标签按整元取整输出（见 `chartAxisAmount`），步长取整元倍数才能保证
/// 标签与网格线落在同一个数值上，不会出现两套错位的刻度。
double _niceStep(double span) {
  if (span <= 0) return 100;
  final raw = span / 4;
  final exponent = (math.log(raw) / math.ln10).floor();
  final base = math.pow(10, exponent).toDouble();
  final fraction = raw / base;
  final nice = fraction <= 1
      ? 1.0
      : fraction <= 2
      ? 2.0
      : fraction <= 5
      ? 5.0
      : 10.0;
  final step = nice * base;
  return step < 100 ? 100 : step.roundToDouble();
}

/// 由数据范围求「整刻度」的 y 轴边界与步长。
///
/// 留给端点少量余量，避免最高/最低点贴着绘图区边缘；含零时把零线放在
/// 刻度上，正负趋势共用同一套刻度。
({double minY, double maxY, double interval}) _axisRange({
  required double dataMin,
  required double dataMax,
  bool includeZero = true,
}) {
  var lo = includeZero ? math.min(0.0, dataMin) : dataMin;
  var hi = includeZero ? math.max(0.0, dataMax) : dataMax;
  if (hi <= lo) {
    if (lo == 0) {
      hi = 100.0;
    } else if (hi == 0) {
      lo = -100.0;
    } else {
      hi = lo + 100.0;
    }
  }
  final pad = (hi - lo) * 0.08;
  if (dataMax > 0) hi += pad;
  if (dataMin < 0) lo -= pad;
  final step = _niceStep(hi - lo);
  final minY = (lo / step).floorToDouble() * step;
  var maxY = (hi / step).ceilToDouble() * step;
  if (maxY <= minY) maxY = minY + step;
  return (minY: minY, maxY: maxY, interval: step);
}

List<double> _axisTicks(double minY, double maxY, double interval) {
  final count = ((maxY - minY) / interval).round();
  return <double>[for (var i = 0; i <= count; i++) minY + interval * i];
}

double _measureTextWidth(BuildContext context, String text, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

double _widestLabelWidth(BuildContext context, Iterable<String> labels) {
  final style = _axisStyle(context);
  var widest = 0.0;
  for (final label in labels) {
    if (label.isEmpty) continue;
    widest = math.max(widest, _measureTextWidth(context, label, style));
  }
  return widest;
}

/// y 轴标签预留宽度：按当前字号测量最宽刻度，窄屏封顶后由 FittedBox 缩放。
double _leftAxisReservedWidth(
  BuildContext context,
  Iterable<String> labels,
  double maxWidth,
) {
  final minWidth = Tokens.s32 + Tokens.s8;
  final natural = _widestLabelWidth(context, labels) + Tokens.s8;
  if (!maxWidth.isFinite) return math.max(minWidth, natural);
  final cap = math.max(minWidth, maxWidth * 0.42);
  return natural.clamp(minWidth, cap);
}

double _bottomAxisReservedHeight(BuildContext context) {
  final scaler = MediaQuery.textScalerOf(context);
  return scaler.scale(Tokens.fontCaption) * 1.4 + Tokens.s8;
}

/// 横轴标签下标：按可用宽度抽稀，末项必须保留；与上一项太近时让位给末项。
Set<int> _axisLabelIndices({
  required int count,
  required double axisWidth,
  required double labelWidth,
  required double gap,
}) {
  if (count <= 0) return const <int>{};
  if (count == 1) return <int>{0};
  final slot = axisWidth / count;
  if (slot <= 0) return <int>{0, count - 1};
  final needed = labelWidth + gap;
  final step = needed <= slot ? 1 : (needed / slot).ceil();
  final indices = <int>{for (var i = 0; i < count; i += step) i};
  final last = count - 1;
  if (!indices.contains(last)) {
    int? previous;
    for (final index in indices) {
      if (index < last && (previous == null || index > previous)) {
        previous = index;
      }
    }
    if (previous != null && (last - previous) * slot < needed) {
      indices.remove(previous);
    }
    indices.add(last);
  }
  return indices;
}

/// y 轴金额刻度；标签被限制在预留列内并按需等比缩小，不裁字也不压绘图区。
AxisTitles _amountLeftTitles(
  BuildContext context, {
  required double reservedSize,
  required double interval,
}) {
  final style = _axisStyle(context);
  return AxisTitles(
    sideTitles: SideTitles(
      showTitles: true,
      reservedSize: reservedSize,
      interval: interval,
      getTitlesWidget: (double value, TitleMeta meta) {
        final strings = stringsOf(context);
        return Padding(
          padding: const EdgeInsets.only(right: Tokens.s4),
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                _axisAmount(value, strings),
                maxLines: 1,
                softWrap: false,
                style: style,
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 横轴月份标签：只画抽稀后的下标，首个/末个贴边时收进绘图区，不裁切。
AxisTitles _monthBottomTitles(
  BuildContext context, {
  required int count,
  required String Function(int index) labelOf,
  required Set<int> labelIndexes,
  required double reservedSize,
  bool show = true,
}) {
  final style = _axisStyle(context);
  return AxisTitles(
    sideTitles: SideTitles(
      showTitles: show,
      reservedSize: reservedSize,
      interval: 1,
      getTitlesWidget: (double value, TitleMeta meta) {
        if (!show) return const SizedBox.shrink();
        final index = value.round();
        if (index < 0 || index >= count) return const SizedBox.shrink();
        if ((value - index).abs() > 1e-6) return const SizedBox.shrink();
        if (!labelIndexes.contains(index)) return const SizedBox.shrink();
        final label = labelOf(index);
        if (label.isEmpty) return const SizedBox.shrink();
        return SideTitleWidget(
          meta: meta,
          space: Tokens.s4,
          fitInside: SideTitleFitInsideData.fromTitleMeta(
            meta,
            distanceFromEdge: 0,
          ),
          child: Text(label, maxLines: 1, softWrap: false, style: style),
        );
      },
    ),
  );
}

/// 报表卡片里的可换行胶囊选择器。
///
/// 视觉与 `PillTabs` 对齐（选中主色填充、未选描边、最小触控高度 48dp），
/// 但按可用宽度换行而不是横向滚动：多个筛选组并排时每个选项都完整可见、
/// 可点，不被邻组或滚动边界裁掉。
class ReportChipGroup extends StatelessWidget {
  /// 创建胶囊选择器。
  const ReportChipGroup({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onChanged,
  });

  /// 选项文案。
  final List<String> items;

  /// 当前选中下标。
  final int selectedIndex;

  /// 点击回调。
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: Tokens.s8,
      runSpacing: Tokens.s4,
      children: <Widget>[
        for (var i = 0; i < items.length; i++)
          ReportChip(
            label: items[i],
            selected: i == selectedIndex,
            onTap: () => onChanged(i),
          ),
      ],
    );
  }
}

/// 单枚筛选胶囊：按文案收窄、超宽时等比缩小，命中区不小于 48dp。
class ReportChip extends StatelessWidget {
  /// 创建胶囊。
  const ReportChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  /// 文案。
  final String label;

  /// 是否选中。
  final bool selected;

  /// 点击回调。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: Tokens.brFull,
          // 透明命中区扩到 48dp 高，视觉胶囊仍按 chipHeight 居中绘制。
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            child: Align(
              widthFactor: 1,
              heightFactor: 1,
              child: AnimatedContainer(
                duration: Tokens.chipDuration,
                curve: Tokens.chipCurve,
                constraints: const BoxConstraints(minHeight: Tokens.chipHeight),
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s4,
                ),
                decoration: BoxDecoration(
                  color: selected ? scheme.primary : Tokens.transparent,
                  borderRadius: Tokens.brFull,
                  border: Border.all(
                    color: selected
                        ? Tokens.transparent
                        : scheme.outlineVariant,
                    width: Tokens.borderWidth,
                  ),
                ),
                child: Align(
                  alignment: Alignment.center,
                  widthFactor: 1,
                  heightFactor: 1,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.center,
                    child: Text(
                      label,
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected
                            ? scheme.onPrimary
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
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
    this.showBottomTitles = true,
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

  /// 是否在图表下方绘制横轴标签。
  ///
  /// 趋势卡在图表下方已有逐月金额入口（带月份），关掉横轴月份可避免同一张
  /// 卡里出现两排重复的月份。
  final bool showBottomTitles;

  /// 点对应金额（分）。
  int _valueOf(TrendPoint point) => switch (metric) {
    TrendMetric.expense => point.expenseCents,
    TrendMetric.income => point.incomeCents,
    TrendMetric.balance => point.balanceCents,
  };

  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) return const SizedBox(height: _trendHeight);
    final values = <int>[for (final point in points) _valueOf(point)];
    final accent = Tokens.accentOf(context);
    final scheme = Theme.of(context).colorScheme;
    var minValue = 0;
    var maxValue = 0;
    for (final value in values) {
      if (value < minValue) minValue = value;
      if (value > maxValue) maxValue = value;
    }
    final range = _axisRange(
      dataMin: minValue.toDouble(),
      dataMax: maxValue.toDouble(),
    );
    final strings = stringsOf(context);
    final tickLabels = <String>[
      for (final tick in _axisTicks(range.minY, range.maxY, range.interval))
        _axisAmount(tick, strings),
    ];
    final zeroLine = ExtraLinesData(
      horizontalLines: <HorizontalLine>[
        HorizontalLine(
          y: 0,
          color: Tokens.textTertiaryOf(context),
          strokeWidth: Tokens.borderWidth,
        ),
      ],
    );
    return SizedBox(
      height: _trendHeight,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final width = constraints.maxWidth;
          final leftReserved = _leftAxisReservedWidth(
            context,
            tickLabels,
            width,
          );
          final bottomReserved = showBottomTitles
              ? _bottomAxisReservedHeight(context)
              : 0.0;
          final labelIndexes = showBottomTitles
              ? _axisLabelIndices(
                  count: points.length,
                  axisWidth: math.max(0, width - leftReserved),
                  labelWidth: _widestLabelWidth(context, <String>[
                    for (var i = 0; i < points.length; i++) labelOf(i),
                  ]),
                  gap: Tokens.s8,
                )
              : const <int>{};
          final titles = FlTitlesData(
            topTitles: const AxisTitles(),
            rightTitles: const AxisTitles(),
            leftTitles: _amountLeftTitles(
              context,
              reservedSize: leftReserved,
              interval: range.interval,
            ),
            bottomTitles: _monthBottomTitles(
              context,
              count: points.length,
              labelOf: labelOf,
              labelIndexes: labelIndexes,
              reservedSize: bottomReserved,
              show: showBottomTitles,
            ),
          );
          final grid = FlGridData(
            show: true,
            drawVerticalLine: false,
            horizontalInterval: range.interval,
            getDrawingHorizontalLine: (_) => FlLine(
              color: scheme.outlineVariant.withValues(
                alpha: Tokens.alphaMedium,
              ),
              strokeWidth: Tokens.borderWidth,
            ),
          );
          if (chart == TrendChart.bar) {
            return BarChart(
              BarChartData(
                minY: range.minY,
                maxY: range.maxY,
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
            );
          }
          return LineChart(
            LineChartData(
              // 折线端点内缩半个槽位，点不被绘图区边缘裁掉。
              minX: -0.5,
              maxX: points.length - 0.5,
              minY: range.minY,
              maxY: range.maxY,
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
        },
      ),
    );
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
    if (points.isEmpty) return const SizedBox(height: _compareHeight);
    final scheme = Theme.of(context).colorScheme;
    final expenseColor = Tokens.expenseOf(context);
    final incomeColor = Tokens.incomeOf(context);
    var maxValue = 0;
    for (final point in points) {
      if (point.expenseCents > maxValue) maxValue = point.expenseCents;
      if (point.incomeCents > maxValue) maxValue = point.incomeCents;
    }
    final range = _axisRange(dataMin: 0, dataMax: maxValue.toDouble());
    final tickLabels = <String>[
      for (final tick in _axisTicks(range.minY, range.maxY, range.interval))
        _axisAmount(tick, stringsOf(context)),
    ];
    return SizedBox(
      height: _compareHeight,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final width = constraints.maxWidth;
          final leftReserved = _leftAxisReservedWidth(
            context,
            tickLabels,
            width,
          );
          final labelIndexes = _axisLabelIndices(
            count: points.length,
            axisWidth: math.max(0, width - leftReserved),
            labelWidth: _widestLabelWidth(context, <String>[
              for (var i = 0; i < points.length; i++) labelOf(i),
            ]),
            gap: Tokens.s8,
          );
          return BarChart(
            BarChartData(
              minY: range.minY,
              maxY: range.maxY,
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: range.interval,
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
                leftTitles: _amountLeftTitles(
                  context,
                  reservedSize: leftReserved,
                  interval: range.interval,
                ),
                bottomTitles: _monthBottomTitles(
                  context,
                  count: points.length,
                  labelOf: labelOf,
                  labelIndexes: labelIndexes,
                  reservedSize: _bottomAxisReservedHeight(context),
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
          );
        },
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
    if (days.isEmpty) return const SizedBox(height: _dailyHeight);
    final scheme = Theme.of(context).colorScheme;
    final expenseColor = Tokens.expenseOf(context);
    var maxValue = 0;
    for (final day in days) {
      if (day.expenseCents > maxValue) maxValue = day.expenseCents;
    }
    final range = _axisRange(dataMin: 0, dataMax: maxValue.toDouble());
    return SizedBox(
      height: _dailyHeight,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final width = constraints.maxWidth;
          final slot = width / days.length;
          final labelWidth = _widestLabelWidth(context, <String>[
            '${days.last.day.day}',
          ]);
          final needed = labelWidth + Tokens.s8;
          final labelIndexes = <int>{};
          var lastShown = -1000;
          for (var i = 0; i < days.length; i++) {
            final day = days[i].day.day;
            if (day != 1 && day % 5 != 0) continue;
            if (i != 0 && (i - lastShown) * slot < needed) continue;
            labelIndexes.add(i);
            lastShown = i;
          }
          return BarChart(
            BarChartData(
              minY: range.minY,
              maxY: range.maxY,
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: range.interval,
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
                    reservedSize: _bottomAxisReservedHeight(context),
                    interval: 1,
                    getTitlesWidget: (value, meta) {
                      final index = value.round();
                      if (index < 0 || index >= days.length) {
                        return const SizedBox.shrink();
                      }
                      if (!labelIndexes.contains(index)) {
                        return const SizedBox.shrink();
                      }
                      return SideTitleWidget(
                        meta: meta,
                        space: Tokens.s4,
                        fitInside: SideTitleFitInsideData.fromTitleMeta(
                          meta,
                          distanceFromEdge: 0,
                        ),
                        child: Text(
                          '${days[index].day.day}',
                          maxLines: 1,
                          softWrap: false,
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
                  if (index == null || index < 0 || index >= days.length) {
                    return;
                  }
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
          );
        },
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
