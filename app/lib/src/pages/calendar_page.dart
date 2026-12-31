// 日历页（F1-07 / WP-12a）：账单月网格 + 支出热力 + 当日明细。
//
// 设计口径：
// - 网格按**账单月窗口**展开（月起算日非 1 时不是自然月 1 号开头），
//   与列表页/首页使用同一个 `CalendarWindows` 窗口来源；
// - 热力只表达「当天支出相对本月最大日支出的比例」，不改变任何金额/统计；
// - 点某天 → 下方只展示该日分组内的明细（点击明细进编辑、右下角补记 FAB）；
// - 农历/节气由 `tyme`（MIT、纯 Dart、离线）计算；
// - 节假日覆盖（A16）：首屏只读本地缓存（零阻塞），仅在 `holiday_online_enabled`
//   开启且缓存缺失时才在后台拉取并受 `_loadGen` 竞态保护。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:tyme/tyme.dart';

import '../calendar.dart';
import '../category_style.dart';
import '../currency.dart';
import '../db.dart';
import '../design/components/app_card.dart';
import '../design/components/category_avatar.dart';
import '../design/components/detail_row.dart';
import '../design/components/money_text.dart';
import '../design/components/section_header.dart';
import '../design/components/trailing_amount_column.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../holiday_service.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../photo/photo_viewer_page.dart';
import '../photo_store.dart';
import '../rust/api.dart';
import '../design/components/responsive_body.dart';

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
    this.loadHolidayCached,
    this.loadHolidayOnline,
    this.readConfig,
    this.onEditDetail,
    this.onAddEntry,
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

  /// 节假日只读缓存加载器（测试可注入）。
  final Future<HolidayYearData> Function(int year)? loadHolidayCached;

  /// 节假日在线加载器（仅在开关开启且缓存缺失时调用；测试可注入）。
  final Future<HolidayYearData> Function(int year)? loadHolidayOnline;

  /// 配置读取器（测试可注入 `holiday_online_enabled`）。
  final HolidayConfigReader? readConfig;

  /// 点击明细进入编辑的回调（null = `pushNamed('/create', arguments: id)`）。
  final Future<bool?> Function(DetailDto detail)? onEditDetail;

  /// 点击补记 FAB 的回调（null = 带选中日跳 `pushNamed('/create')`）。
  final Future<bool?> Function(DateTime? selectedDay)? onAddEntry;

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

  /// 异步加载代数：快速切月时丢弃过期响应，避免旧数据覆盖新月份。
  int _loadGen = 0;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    // 总开关只在离线缓存缺失时决定是否补齐；关闭后不立即补跑，也没有常驻
    // 联网控件可切换，因此这里有意不监听 gate，避免翻转时触发网络重载。
    _reload();
  }

  /// 当前账单月窗口涉及的自然年（跨年账单月同时取首尾年）。
  Set<int> _yearsForWindow(TimeWindow window) {
    final start = DateTime.fromMillisecondsSinceEpoch(window.startMs);
    final endInclusive = DateTime.fromMillisecondsSinceEpoch(window.endMs - 1);
    return <int>{for (var y = start.year; y <= endInclusive.year; y++) y};
  }

  Future<void> _reload({TimeWindow? window}) async {
    final gen = ++_loadGen;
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
      if (!mounted || gen != _loadGen) return;

      // 首屏只读本地节假日缓存（零阻塞、零联网）。
      final years = _yearsForWindow(target);
      final cachedLoader =
          widget.loadHolidayCached ??
          (widget.loadMonth != null
              ? ((int _) async => const HolidayYearData(
                  overrides: <String, bool>{},
                  available: false,
                ))
              : ((int y) => HolidayService.loadYearDataCached(
                  y,
                  readConfig: widget.readConfig,
                )));
      final cachedByYear = <int, HolidayYearData>{};
      for (final y in years) {
        cachedByYear[y] = await cachedLoader(y);
      }
      if (!mounted || gen != _loadGen) return;

      final mergedCached = <String, bool>{
        for (final d in cachedByYear.values) ...d.overrides,
      };
      final styles = await _loadStyles(info.bookId);
      if (!mounted || gen != _loadGen) return;

      setState(() {
        _info = info;
        _window = target;
        _month = month;
        _catStyles = styles;
        _holidays = mergedCached;
        _selected = _initialSelection(target, month);
        _loading = false;
      });

      // 若用户已显式开启联网且存在缺缓存年份，则后台补齐并校验代数防竞态。
      final missingYears = <int>[
        for (final y in years)
          if (cachedByYear[y]?.available != true) y,
      ];
      if (missingYears.isNotEmpty) {
        unawaited(_fetchMissingHolidays(gen, missingYears, mergedCached));
      }
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      final s = stringsOf(context);
      setState(() {
        _error = userError(e, s, fallback: s.calendarLoadFailed);
        _loading = false;
      });
    }
  }

  Future<void> _fetchMissingHolidays(
    int gen,
    List<int> missingYears,
    HolidayOverrides base,
  ) async {
    try {
      // 总开关关闭时不拉取在线数据，也不在重开后自动补跑（Q3 等自然触发）。
      if (!NetworkGate.instance.enabled) return;
      if (widget.loadMonth != null && widget.loadHolidayOnline == null) return;
      final online = await isHolidayOnlineEnabled(
        readConfig: widget.readConfig,
      );
      if (!online || !mounted || gen != _loadGen) return;
      final onlineLoader =
          widget.loadHolidayOnline ??
          ((int y) =>
              HolidayService.loadYearData(y, readConfig: widget.readConfig));
      final merged = <String, bool>{...base};
      var changed = false;
      for (final y in missingYears) {
        final data = await onlineLoader(y);
        if (!mounted || gen != _loadGen) return;
        if (data.available) {
          merged.addAll(data.overrides);
          changed = true;
        }
      }
      if (changed && mounted && gen == _loadGen) {
        setState(() => _holidays = merged);
      }
    } catch (e, st) {
      debugPrint('[calendar] fetch holidays failed: $e\n$st');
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

  Future<void> _openDetailEdit(DetailDto detail) async {
    final edited = widget.onEditDetail;
    final saved = edited != null
        ? await edited(detail)
        : await Navigator.of(context)
              .pushNamed('/create', arguments: detail.id.toInt());
    if (saved == true && mounted) {
      await _reload();
    }
  }

  Future<void> _openAddEntry() async {
    final add = widget.onAddEntry;
    final selected = _selected;
    final saved = add != null
        ? await add(selected)
        : await Navigator.of(context).pushNamed(
            '/create',
            arguments: <String, Object?>{
              'initialOccurredMs': _occurredMsForDay(selected ?? _now),
            },
          );
    if (saved == true && mounted) {
      await _reload();
    }
  }

  /// 选中本地日 + 当前时分秒转 UTC 毫秒，供补记入口保留日期。
  int _occurredMsForDay(DateTime day) {
    final now = _now;
    return DateTime(
      day.year,
      day.month,
      day.day,
      now.hour,
      now.minute,
      now.second,
      now.millisecond,
      now.microsecond,
    ).millisecondsSinceEpoch;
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
      floatingActionButton: _loading || _error != null
          ? null
          : FloatingActionButton(
              tooltip: s.calendarAddEntry,
              onPressed: _openAddEntry,
              child: const Icon(Icons.add),
            ),
      body: ResponsiveBody(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _error!,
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
      ),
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
        Tokens.s32 * 2 + Tokens.s16,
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
                      holidayOverride: _holidays[formatHolidayDateKey(day)],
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
            // trailing 有界，长金额时只缩放数字，标题仍有剩余宽度。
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
                            child: MoneyText(
                              selectedGroup.expenseCents.toInt(),
                              currency: currency,
                              size: MoneySize.label,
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
          AmountColumnLayout(
            horizontalPadding: Tokens.s16 * 2,
            leadingFixed: Tokens.avatarMd + Tokens.s12,
            trailingSlotWidth: 0,
            amountStrings: <String>[
              for (final detail in selectedGroup.rows)
                _detailAmountSample(detail, currency),
            ],
            currency: currency,
            amountStyle: amountColumnBodyStyle(context),
            builder:
                (BuildContext context, double amountColumnWidth, double _) {
                  return AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        for (
                          var i = 0;
                          i < selectedGroup.rows.length;
                          i++
                        ) ...<Widget>[
                          if (i > 0)
                            Divider(
                              height: Tokens.dividerThickness,
                              thickness: Tokens.dividerThickness,
                              color: Tokens.hairlineOf(context),
                            ),
                          _detailRow(
                            selectedGroup.rows[i],
                            s,
                            amountColumnWidth: amountColumnWidth,
                          ),
                        ],
                      ],
                    ),
                  );
                },
          ),
      ],
    );
  }

  /// 日明细金额采样文本：与 [DetailRow] 内 [MoneyText] 同口径。
  String _detailAmountSample(DetailDto detail, CurrencyInfo currency) {
    final kind = switch (detail.sign) {
      '-' => MoneyKind.expense,
      '+' => MoneyKind.income,
      _ => MoneyKind.neutral,
    };
    return detailRowAmountText(
      detail,
      amountCents: detail.amountCents,
      amountKind: kind,
      signed: kind != MoneyKind.neutral,
      currency: currency,
    );
  }

  Widget _detailRow(
    DetailDto detail,
    RstarStrings s, {
    required double amountColumnWidth,
  }) {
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
      amountColumnWidth: amountColumnWidth,
      photos: photos,
      onTap: () => _openDetailEdit(detail),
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
        MoneyText(cents, kind: kind, size: MoneySize.body),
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
    final highContrast = ratio > 0.6;
    final textColor = highContrast ? scheme.onPrimary : scheme.onSurface;
    // 高热力深底（ratio > 0.6）下休/班字改用 onPrimary，避免 error/primary 叠底低对比度。
    final subLabelColor = highContrast
        ? scheme.onPrimary
        : holidayOverride == true
        ? scheme.error
        : holidayOverride == false
        ? scheme.primary
        : inMonth
        ? textColor.withValues(alpha: 0.85)
        : scheme.onSurfaceVariant;
    final dateLabel = '${day.year}-${day.month}-${day.day}';
    // 语义只播报日期与支出纯数字（decimals 取作用域），不带币种代码/符号。
    final semanticLabel = expense <= 0
        ? dateLabel
        : '$dateLabel ${s.expenseShort} '
              '${moneyTextOf(expense, currency: currency)}';
    final subText = holidayOverride == null
        ? lunarLabelOf(day)
        : '${lunarLabelOf(day)}'
              '${holidayOverride! ? s.calendarDayRestSuffix : s.calendarDayWorkSuffix}';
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
                    subText,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: holidayOverride != null
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: subLabelColor,
                    ),
                  ),
                ),
                if (expense > 0) ...<Widget>[
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      moneyTextOf(expense, currency: currency),
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: textColor, fontSize: 10),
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
