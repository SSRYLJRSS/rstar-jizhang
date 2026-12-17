// 日历页（F1-07 第①步）：账单月网格 + 支出热力 + 当日明细。
//
// 设计口径：
// - 网格按**账单月窗口**展开（月起算日非 1 时不是自然月 1 号开头），
//   与列表页/首页使用同一个 `CalendarWindows` 窗口来源；
// - 热力只表达「当天支出相对本月最大日支出的比例」，不改变任何金额/统计；
// - 点某天 → 下方只展示该日分组内的明细（数据仍来自 `dayGroupsWindow` 一次取全）；
// - 农历/节气由 `tyme`（MIT、纯 Dart、离线）计算，不依赖网络接口。
library;

import 'package:material_ui/material_ui.dart';
import 'package:tyme/tyme.dart';

import '../calendar.dart';
import '../category_style.dart';
import '../db.dart';
import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/currency_amount_block.dart';
import '../design/components/currency_pill.dart';
import '../design/components/detail_row.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../holiday_service.dart';
import '../l10n.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';

/// 农历/节气短标签：节气当天显示节气名，农历初一显示月名，其余显示农历日。
String lunarLabelOf(DateTime day) {
  try {
    final solar = SolarDay.fromYmd(day.year, day.month, day.day);
    final termDay = solar.getTermDay();
    if (termDay.getDayIndex() == 0) return termDay.getSolarTerm().getName();
    final lunar = solar.getLunarDay();
    if (lunar.day == 1) return lunar.getLunarMonth().getName();
    return lunar.getName();
  } catch (_) {
    return '';
  }
}

/// 日历月数据读取（与 `dayGroupsWindow` 同签名；测试可注入合成数据）。
typedef CalendarMonthLoader = Future<MonthDetailDto> Function({
  required int bookId,
  required int startMs,
  required int endMs,
  required int year,
  required int month,
  required int utcOffsetMs,
});

/// 日历页。
class CalendarPage extends StatefulWidget {
  /// 创建日历页。
  const CalendarPage({
    super.key,
    this.initialInfo,
    this.loadMonth,
    this.loadStyles,
    this.now,
  });

  /// 已取到的应用信息（null = 走 `ensureDb`）。
  final AppInfo? initialInfo;

  /// 月数据读取（null = bridge `dayGroupsWindow`）。
  final CalendarMonthLoader? loadMonth;

  /// 分类样式读取（null = bridge `listCategoryStyles`）。
  ///
  /// 只注入 [loadMonth] 的宿主测试不传本参数时不触发桥接，避免加载动态库。
  final CategoryStyleLoader? loadStyles;

  /// 固定「今天」（仅测试用；null = 设备当前时间）。
  final DateTime? now;

  @override
  State<CalendarPage> createState() => _CalendarPageState();
}

class _CalendarPageState extends State<CalendarPage> {
  AppInfo? _info;
  TimeWindow? _window;
  MonthDetailDto? _month;

  /// 分类样式（分类 id → 图标/颜色）；加载失败时为空，明细只按分类名取图标。
  Map<int, CategoryStyle> _catStyles = <int, CategoryStyle>{};
  DateTime? _selected;
  bool _loading = true;
  String? _error;
  HolidayOverrides _holidays = const <String, bool>{};

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload({TimeWindow? window}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final info = _info ?? widget.initialInfo ?? await ensureDb();
      final now = _now;
      final target =
          window ??
          _window ??
          CalendarWindows.billingMonth(now, info.monthStart);
      final startLocal = DateTime.fromMillisecondsSinceEpoch(target.startMs);
      final loader = widget.loadMonth ?? dayGroupsWindow;
      final month = await loader(
        bookId: info.bookId,
        startMs: target.startMs,
        endMs: target.endMs,
        year: startLocal.year,
        month: startLocal.month,
        utcOffsetMs: now.timeZoneOffset.inMilliseconds,
      );
      if (!mounted) return;
      // 节假日覆盖：测试注入数据源时不发网络请求。
      final holidays = widget.loadMonth != null
          ? const <String, bool>{}
          : await HolidayService.loadYear(startLocal.year);
      final styles = await _loadStyles(info.bookId);
      if (!mounted) return;
      setState(() {
        _info = info;
        _window = target;
        _month = month;
        _catStyles = styles;
        _holidays = holidays;
        _selected = _initialSelection(target, month);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.loadFailed);
        _loading = false;
      });
    }
  }

  /// 读取分类样式；失败只退化为按分类名取图标，不进入整页错误态。
  Future<Map<int, CategoryStyle>> _loadStyles(int bookId) async {
    try {
      final injected = widget.loadStyles;
      if (injected != null) {
        return parseCategoryStyles(await injected(bookId));
      }
      // 只注入月数据的宿主测试不碰桥接与动态库。
      if (widget.loadMonth != null) return const <int, CategoryStyle>{};
      return parseCategoryStyles(await listCategoryStyles(bookId: bookId));
    } catch (_) {
      return const <int, CategoryStyle>{};
    }
  }

  /// 默认选中：今天在窗口内选今天，否则选窗口第一天。
  DateTime _initialSelection(TimeWindow window, MonthDetailDto month) {
    final now = _now;
    final startLocal = DateTime.fromMillisecondsSinceEpoch(window.startMs);
    final today = DateTime(now.year, now.month, now.day);
    if (!today.isBefore(startLocal) &&
        today.isBefore(DateTime.fromMillisecondsSinceEpoch(window.endMs))) {
      return today;
    }
    return DateTime(startLocal.year, startLocal.month, startLocal.day);
  }

  /// 窗口内全部本地日（含首尾）。
  List<DateTime> _windowDays(TimeWindow window) {
    final start = DateTime.fromMillisecondsSinceEpoch(window.startMs);
    final end = DateTime.fromMillisecondsSinceEpoch(window.endMs);
    final out = <DateTime>[];
    var cursor = DateTime(start.year, start.month, start.day);
    while (cursor.isBefore(end)) {
      out.add(cursor);
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
    return out;
  }

  Map<String, DayGroupDto> _groupIndex(MonthDetailDto month) =>
      <String, DayGroupDto>{
        for (final group in month.days)
          '${group.year.toInt()}-${group.month.toInt()}-${group.day.toInt()}':
              group,
      };

  void _shift(int dir) {
    final window = _window;
    final info = _info;
    if (window == null || info == null) return;
    _reload(
      window: CalendarWindows.shiftBillingMonth(window, dir, info.monthStart),
    );
  }

  void _backToToday() {
    final info = _info;
    if (info == null) return;
    _reload(window: CalendarWindows.billingMonth(_now, info.monthStart));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Text(
          _window == null
              ? s.calendarTitle
              : CalendarWindows.monthLabel(_window!),
        ),
        actions: <Widget>[
          IconButton(
            tooltip: s.prevPeriod,
            icon: const Icon(Icons.chevron_left, size: Tokens.iconMd),
            onPressed: () => _shift(-1),
          ),
          IconButton(
            tooltip: s.nextPeriod,
            icon: const Icon(Icons.chevron_right, size: Tokens.iconMd),
            onPressed: () => _shift(1),
          ),
          IconButton(
            tooltip: s.calendarBackToToday,
            icon: const Icon(Icons.today_outlined, size: Tokens.iconSm),
            onPressed: _backToToday,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${s.loadFailed}: $_error',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium,
                    ),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(
                      onPressed: () => _reload(),
                      child: Text(s.retry),
                    ),
                  ],
                ),
              ),
            )
          : _content(s),
    );
  }

  Widget _content(RstarStrings s) {
    final window = _window!;
    final month = _month!;
    final days = _windowDays(window);
    final groups = _groupIndex(month);
    final maxExpense = month.days.isEmpty
        ? 0
        : month.days
              .map((g) => g.expenseCents.toInt())
              .reduce((a, b) => a > b ? a : b);
    final income = month.incomeCents.toInt();
    final expense = month.expenseCents.toInt();
    final currency = CurrencyScope.currencyOf(context);
    final selected = _selected;
    final selectedKey = selected == null
        ? ''
        : '${selected.year}-${selected.month}-${selected.day}';
    final selectedGroup = groups[selectedKey];

    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s16,
        Tokens.s16,
        Tokens.s32,
      ),
      children: <Widget>[
        // 月合计（收入 / 支出 / 结余）
        AppCard(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s16,
            vertical: Tokens.s12,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  CurrencyPill(currency.code, tier: CurrencyPillTier.small),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: _SummaryCell(
                      label: s.incomeShort,
                      cents: income,
                      kind: MoneyKind.income,
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: s.expenseShort,
                      cents: expense,
                      kind: MoneyKind.expense,
                    ),
                  ),
                  Expanded(
                    child: _SummaryCell(
                      label: s.summaryBalance,
                      cents: income - expense,
                      kind: MoneyKind.neutral,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        AppCard(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s8,
            Tokens.s12,
            Tokens.s8,
            Tokens.s8,
          ),
          child: Column(
            children: <Widget>[
              Row(
                children: <Widget>[
                  Text(
                    s.expenseShort,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                  const Spacer(),
                  CurrencyPill(currency.code, tier: CurrencyPillTier.small),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              Row(
                children: <Widget>[
                  for (var i = 0; i < 7; i++)
                    Expanded(
                      child: Center(
                        child: Text(
                          s.weekdayShort(i),
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: 7,
                childAspectRatio: 0.82,
                mainAxisSpacing: 2,
                crossAxisSpacing: 2,
                children: <Widget>[
                  // 首日前的空位，保证列与星期对齐。
                  for (var i = 0; i < days.first.weekday - 1; i++)
                    const SizedBox.shrink(),
                  for (final day in days)
                    _DayCell(
                      day: day,
                      group: groups['${day.year}-${day.month}-${day.day}'],
                      currency: currency,
                      maxExpenseCents: maxExpense,
                      inMonth:
                          day.month == window.startLocal.month ||
                          day.month == window.endLocal.month,
                      isToday: _isSameDay(day, _now),
                      selected: _isSameDay(day, selected),
                      holidayOverride:
                          _holidays['${day.month.toString().padLeft(2, '0')}-'
                              '${day.day.toString().padLeft(2, '0')}'],
                      onTap: () => setState(() => _selected = day),
                    ),
                ],
              ),
              const SizedBox(height: Tokens.s8),
              Row(
                children: <Widget>[
                  Icon(
                    Icons.gradient_outlined,
                    size: Tokens.iconSm,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s4),
                  Expanded(
                    child: Text(
                      s.calendarHeatmapHint,
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: Tokens.s12),
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // trailing 有界，长金额时只缩放数字（胶囊不缩放），标题仍有剩余宽度。
            final maxTrailing = constraints.maxWidth * 0.6;
            return SectionHeader(
              selected == null
                  ? ''
                  : dayHeaderText(selected.month, selected.day),
              trailing: selectedGroup == null
                  ? null
                  : ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxTrailing),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            '${s.expenseShort} ',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                          Flexible(
                            child: CurrencyInlineAmount(
                              selectedGroup.expenseCents.toInt(),
                              currency: currency,
                            ),
                          ),
                        ],
                      ),
                    ),
              padding: const EdgeInsets.fromLTRB(
                Tokens.s4,
                Tokens.s8,
                Tokens.s4,
                Tokens.s8,
              ),
            );
          },
        ),
        if (selectedGroup == null || selectedGroup.rows.isEmpty)
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: Tokens.s24),
            child: Center(
              child: Text(
                s.calendarNoDetails,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          )
        else
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                for (final detail in selectedGroup.rows) _detailRow(detail, s),
              ],
            ),
          ),
      ],
    );
  }

  Widget _detailRow(DetailDto detail, RstarStrings s) {
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };
    final meta = <String>[localHhmm(detail.timeMs)];
    if (detail.remark.isNotEmpty) meta.add(detail.remark);
    if (detail.accountName.isNotEmpty) meta.add(accountText(detail));
    final colorId = detail.categoryId != 0 ? detail.categoryId : detail.groupId;
    final style = _catStyles[detail.categoryId.toInt()];
    final photos = parsePhotoPaths(detail.imgJson);
    return DetailRow(
      avatar: CategoryAvatar(
        icon: categoryIconOf(style, detail.categoryName),
        color: style?.color ?? Tokens.categoryColor(colorId),
        size: Tokens.avatarMd,
      ),
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: meta.join(' · '),
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      detail: detail,
      photos: photos,
      onPhotoTap: photos.isEmpty
          ? null
          : (index) => _openPhotoViewer(detail, photos, index),
    );
  }

  Future<void> _openPhotoViewer(
    DetailDto detail,
    List<String> photos,
    int index,
  ) async {
    final bookId = _info?.bookId ?? widget.initialInfo?.bookId ?? 0;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => PhotoViewerPage(
          detailId: detail.id.toInt(),
          bookId: bookId,
          photos: photos,
          initialIndex: index,
        ),
      ),
    );
    // 查看器可增删排序，返回后刷新缩略图与张数。
    if (mounted) await _reload();
  }

  static bool _isSameDay(DateTime a, DateTime? b) =>
      b != null && a.year == b.year && a.month == b.month && a.day == b.day;
}

/// 月合计单元格。
class _SummaryCell extends StatelessWidget {
  const _SummaryCell({
    required this.label,
    required this.cents,
    required this.kind,
  });

  final String label;
  final int cents;
  final MoneyKind kind;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(label, style: Theme.of(context).textTheme.labelSmall),
        const SizedBox(height: Tokens.s4),
        MoneyText(cents, kind: kind, size: MoneySize.body, showUnit: false),
      ],
    );
  }
}

/// 单日格：日期数字 + 热力底色 + 支出小字。
class _DayCell extends StatelessWidget {
  const _DayCell({
    required this.day,
    required this.group,
    required this.currency,
    required this.maxExpenseCents,
    required this.inMonth,
    required this.isToday,
    required this.selected,
    required this.onTap,
    this.holidayOverride,
  });

  final DateTime day;
  final DayGroupDto? group;
  final CurrencyInfo currency;
  final int maxExpenseCents;
  final bool inMonth;
  final bool isToday;
  final bool selected;
  final VoidCallback onTap;

  /// `true` = 法定放假、`false` = 调休补班、`null` = 无覆盖（周末/普通工作日）。
  final bool? holidayOverride;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final s = stringsOf(context);
    final expense = group?.expenseCents.toInt() ?? 0;
    final ratio = maxExpenseCents <= 0
        ? 0.0
        : (expense / maxExpenseCents).clamp(0.0, 1.0);
    final fill = expense <= 0
        ? scheme.surfaceContainerHighest.withValues(alpha: 0.35)
        : scheme.primary.withValues(alpha: 0.10 + 0.55 * ratio);
    final textColor = ratio > 0.6 ? scheme.onPrimary : scheme.onSurface;
    final dateLabel = '${day.year}-${day.month}-${day.day}';
    // 格内不放胶囊，语义补上支出数值与币种口径。
    final semanticLabel = expense <= 0
        ? dateLabel
        : '$dateLabel ${s.expenseShort} '
              '${moneyTextOf(expense, currency: currency, showUnit: false)} '
              '${currency.code}';
    return Semantics(
      selected: selected,
      button: true,
      label: semanticLabel,
      child: InkWell(
        onTap: onTap,
        borderRadius: Tokens.br8,
        child: Container(
          decoration: BoxDecoration(
            color: fill,
            borderRadius: Tokens.br8,
            border: Border.all(
              color: selected
                  ? scheme.primary
                  : isToday
                  ? scheme.primary.withValues(alpha: 0.5)
                  : Tokens.transparent,
              width: selected ? Tokens.borderWidth * 2 : Tokens.borderWidth,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '${day.day}',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: inMonth ? textColor : scheme.onSurfaceVariant,
                    fontWeight: isToday ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    holidayOverride == null
                        ? lunarLabelOf(day)
                        : '${lunarLabelOf(day)}${holidayOverride! ? ' 休' : ' 班'}',
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 8,
                      color: holidayOverride == true
                          ? scheme.error
                          : holidayOverride == false
                          ? scheme.primary
                          : inMonth
                          ? textColor.withValues(alpha: 0.8)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (expense > 0) ...<Widget>[
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      moneyTextOf(expense, currency: currency, showUnit: false),
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: textColor, fontSize: 9),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
