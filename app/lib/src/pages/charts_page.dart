// 报表 Tab（UI-08）：月/年摘要、预算、构成（大类/小类/账户）、趋势、收支对比、
// 每日支出、收入构成与资产构成（ADR-0081 后仅三维）。
//
// 数据口径（v5 迁移期数据契约，内部文档已清理）：
// - 月模式用 `CalendarWindows.billingMonthAt` / `shiftBillingMonth`，年模式用
//   `CalendarWindows.civilYear` / `civilYearMonths`；
// - 三维构成输入是当前显式窗口 `dayGroupsWindow` 的完整记录，不用分页前 N 条；
// - 空值进入独立桶；
// - 趋势支出可用 `expenseTrendWindows`，收入/结余对每个显式窗口调用 `chartSummary`；
//   请求有界并发并由 generation 丢弃过期响应；
// - 金额全程 int 分，double 只用于图表坐标与百分比展示。
//
// 顶栏由外壳提供（三 Tab 报表）：上一期 / 居中日期 / 下一期，左右各 48dp；
// 本页负责期间 Sheet、卡片显隐偏好与全部钻取参数。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../calendar.dart';
import '../currency.dart';
import '../design/components/app_card.dart';
import '../design/components/budget_progress.dart';
import '../design/components/card_input.dart';
import '../design/components/empty_state.dart';
import '../design/components/money_text.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../rust/api.dart';
import 'charts/report_charts.dart';
import 'charts/report_data.dart';
import 'charts/report_models.dart';
import 'charts/report_period_bar.dart';
import 'charts/report_preferences.dart';
import '../design/components/responsive_body.dart';

/// 支出构成展示顺序（与维度胶囊下标一致；ADR-0081 后仅三维）。
const List<ReportDimension> _dimensionOrder = <ReportDimension>[
  ReportDimension.group,
  ReportDimension.category,
  ReportDimension.account,
];

/// Top5 + 其他。
const int _breakdownTopN = 5;

/// 构成桶 Key（widget 测试点击定位）。
Key reportBucketKey(ReportDimension dimension, int id) =>
    ValueKey<String>('report-bucket-${dimension.name}-$id');

/// 趋势点文字入口 Key。
Key reportTrendPointKey(int index) =>
    ValueKey<String>('report-trend-point-$index');

/// 「去设置」按钮 Key。
const Key reportGoSettingsKey = ValueKey<String>('report-go-settings');

/// 报表预设（个人视角 / 商家视角）。
enum ReportPreset {
  /// 个人：支出结构、预算、结余。
  personal,

  /// 商家：销售额、退款、客单价、收款分类。
  merchant,
}

/// 商家 KPI 聚合（收入口径：销售额 − 退款）。
class MerchantMetrics {
  const MerchantMetrics({
    required this.sales,
    required this.refunds,
    required this.expenses,
    required this.orders,
    required this.netIncome,
    required this.aov,
    required this.net,
  });

  final int sales;
  final int refunds;
  final int expenses;
  final int orders;
  final int netIncome;
  final int aov;
  final int net;
}

/// 收款分类排行的一行。
class MerchantRankRow {
  const MerchantRankRow(this.name, this.value);

  final String name;
  final int value;
}

typedef _MerchantMetrics = MerchantMetrics;
typedef _MerchantRankRow = MerchantRankRow;

/// 计算商家视角 KPI：严格过滤 `countsInRegularStats` 并扣除 `refundCents`。
MerchantMetrics computeMerchantMetrics(MonthDetailDto? month) {
  var sales = 0;
  var refunds = 0;
  var expenses = 0;
  var orders = 0;
  if (month != null) {
    for (final day in month.days) {
      for (final row in day.rows) {
        if (!row.countsInRegularStats) continue;
        final amount = row.amountCents.toInt();
        final refund = row.refundCents.toInt();
        if (row.detailType.toInt() == 1) {
          sales += amount;
          refunds += refund;
          orders++;
        } else if (row.detailType.toInt() == 0) {
          expenses += amount - refund;
        }
      }
    }
  }
  final netIncome = sales - refunds;
  return MerchantMetrics(
    sales: sales,
    refunds: refunds,
    expenses: expenses,
    orders: orders,
    netIncome: netIncome,
    aov: orders == 0 ? 0 : netIncome ~/ orders,
    net: netIncome - expenses,
  );
}

/// 计算商家视角收款分类排行：严格过滤 `countsInRegularStats` 并扣除 `refundCents`。
List<MerchantRankRow> computeMerchantIncomeRank(MonthDetailDto? month) {
  final sums = <String, int>{};
  if (month != null) {
    for (final day in month.days) {
      for (final row in day.rows) {
        if (!row.countsInRegularStats) continue;
        if (row.detailType.toInt() != 1) continue;
        final amount = row.amountCents.toInt() - row.refundCents.toInt();
        sums[row.categoryName] = (sums[row.categoryName] ?? 0) + amount;
      }
    }
  }
  final rows = <MerchantRankRow>[
    for (final e in sums.entries)
      if (e.value > 0) MerchantRankRow(e.key, e.value),
  ]..sort((a, b) => b.value.compareTo(a.value));
  return rows.take(5).toList(growable: false);
}

/// 报表页。
class ChartsPage extends StatefulWidget {
  /// 创建报表页。
  const ChartsPage({
    super.key,
    this.embedded = false,
    this.onTitleChanged,
    this.onPresetChanged,
    this.loader,
    this.prefsSource,
    this.onOpenDetails,
    this.onNavigate,
    this.booksLoader,
    this.noteLoader,
    this.noteSaver,
  });

  /// 是否嵌入外壳（无 Scaffold / AppBar）。
  final bool embedded;

  /// 期间标题变化回调（外壳顶栏据此显示）。
  final ValueChanged<String>? onTitleChanged;

  /// 预设切换回调（外壳顶栏据此显示「报表 · 个人/商家」）。
  final ValueChanged<ReportPreset>? onPresetChanged;

  /// 数据读取口（null = bridge；测试注入假实现）。
  final ReportDataLoader? loader;

  /// 偏好读取口（null = configs；测试注入内存实现）。
  final ReportPreferencesSource? prefsSource;

  /// 明细钻取导航（null = `Navigator.pushNamed('/list')`；测试注入记录器）。
  final Future<void> Function(Map<String, Object> arguments)? onOpenDetails;

  /// 其他路由跳转（预算 / 账户 / 自定义报表；测试注入记录器）。
  final Future<void> Function(String route, Object? arguments)? onNavigate;

  /// 账本列表读取（null = bridge `list_books`；测试注入）。
  final Future<List<BookDto>> Function()? booksLoader;

  /// 本月小结读取（null = `get_config`；测试注入）。
  final Future<String> Function(String key)? noteLoader;

  /// 本月小结保存（null = `set_config`；测试注入）。
  final Future<void> Function(String key, String value)? noteSaver;

  @override
  State<ChartsPage> createState() => ChartsPageState();
}

/// 报表页状态（公开：外壳经 GlobalKey 调用 [reload] / [shift] / [openPeriodPicker]）。
class ChartsPageState extends State<ChartsPage> {
  late final ReportDataLoader _loader =
      widget.loader ?? const BridgeReportDataLoader();
  late final ReportPreferencesSource _prefsSource =
      widget.prefsSource ?? ReportPreferencesStore();
  final RequestGeneration _generation = RequestGeneration();
  final ScrollController _scroll = ScrollController();
  final Map<String, ChartDto> _chartCache = <String, ChartDto>{};
  static const int _chartCacheLimit = 24;

  /// 缓存代际：invalidate 后旧的在途请求不得把过期结果写回缓存。
  int _cacheEpoch = 0;

  ReportDictionaries? _dictionaryCache;
  int _dictionaryBookId = 0;

  ReportPreferences _prefs = const ReportPreferences();
  ReportPreset _preset = ReportPreset.personal;
  static const String _presetKey = 'ui_report_preset';
  ReportPeriodMode _mode = ReportPeriodMode.month;
  int _anchorMs = DateTime.now().millisecondsSinceEpoch;
  int _year = DateTime.now().year;

  int _bookId = 0;
  int _monthStart = 1;
  int _offsetMs = 0;

  TimeWindow? _window;
  ChartDto? _chart;
  ChartDto? _previousChart;
  MonthDetailDto? _month;
  List<TrendPoint> _trend = const <TrendPoint>[];
  BudgetsPageDto? _budget;
  AccountsPageDto? _accounts;
  ReportDictionaries _dictionaries = const ReportDictionaries();

  int _dimensionIndex = 0;
  bool _expandedBreakdown = false;

  /// 多账本对比（懒加载：只有用户点开时才读取账本列表）。
  List<BookDto> _compareBooks = const <BookDto>[];
  Set<int> _compareSelected = <int>{};
  Map<int, ChartDto> _compareCharts = <int, ChartDto>{};
  bool _compareLoading = false;

  /// 本月小结（configs，按账本 + 账单月）。
  final TextEditingController _noteController = TextEditingController();
  String _noteKey = '';
  bool _noteLoaded = false;
  bool _noteSaving = false;

  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  void dispose() {
    _scroll.dispose();
    _noteController.dispose();
    super.dispose();
  }

  // ==========================================================================
  // 期间窗口
  // ==========================================================================

  TimeWindow _currentWindow() {
    if (_mode == ReportPeriodMode.year) {
      return CalendarWindows.civilYear(_year);
    }
    return CalendarWindows.billingMonthAt(_anchorMs, _monthStart);
  }

  TimeWindow _previousWindow() {
    final current = _currentWindow();
    if (_mode == ReportPeriodMode.year) {
      return CalendarWindows.civilYear(_year - 1);
    }
    return CalendarWindows.shiftBillingMonth(current, -1, _monthStart);
  }

  List<TimeWindow> _trendWindows() {
    if (_mode == ReportPeriodMode.year) {
      return CalendarWindows.civilYearMonths(_year);
    }
    return CalendarWindows.lastBillingMonths(
      _currentWindow(),
      _prefs.trendMonths,
      _monthStart,
    );
  }

  String _titleOf(TimeWindow window, RstarStrings s) {
    if (_mode == ReportPeriodMode.year) {
      return s.reportPeriodYearTitle(_year);
    }
    return s.reportPeriodMonthTitle(
      window.startLocal.year,
      window.startLocal.month,
    );
  }

  /// 前后翻一个账单月或一个自然年。
  Future<void> shift(int dir) async {
    if (_loading || _window == null) return;
    if (_mode == ReportPeriodMode.year) {
      _year += dir;
    } else {
      final next = CalendarWindows.shiftBillingMonth(
        _window!,
        dir,
        _monthStart,
      );
      _anchorMs = next.startMs;
    }
    await reload();
  }

  /// 点击日期：打开月/年期间 Sheet。
  Future<void> openPeriodPicker() async {
    if (_loading || _window == null) return;
    final s = stringsOf(context);
    final start = _window!.startLocal;
    final choice = await ReportPeriodSheet.show(
      context,
      strings: s,
      mode: _mode,
      year: _mode == ReportPeriodMode.year ? _year : start.year,
      month: _mode == ReportPeriodMode.year ? 1 : start.month,
    );
    if (choice == null || !mounted) return;
    if (choice.mode != _mode) {
      final saved = await _savePreferences(
        _prefs.copyWith(periodMode: choice.mode),
      );
      if (!saved) return;
      _mode = choice.mode;
    }
    if (choice.mode == ReportPeriodMode.year) {
      _year = choice.year;
    } else {
      final startDay = DateTime(
        choice.year,
        choice.month,
        CalendarWindows.effectiveStart(choice.year, choice.month, _monthStart),
      );
      _anchorMs = startDay.millisecondsSinceEpoch;
    }
    await reload();
  }

  /// 顶栏标题点击：切换个人 / 商家预设。
  Future<void> openPresetPicker() async {
    if (!mounted) return;
    final s = stringsOf(context);
    final picked = await showModalBottomSheet<ReportPreset>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s16,
                vertical: Tokens.s8,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  s.reportPresetTitle,
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
            ),
            for (final p in ReportPreset.values)
              ListTile(
                leading: Icon(
                  p == ReportPreset.merchant
                      ? Icons.storefront_outlined
                      : Icons.person_outline,
                ),
                title: Text(
                  p == ReportPreset.merchant
                      ? s.reportPresetMerchant
                      : s.reportPresetPersonal,
                ),
                trailing: p == _preset
                    ? Icon(
                        Icons.check,
                        color: Theme.of(ctx).colorScheme.primary,
                      )
                    : null,
                selected: p == _preset,
                onTap: () => Navigator.of(ctx).pop(p),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked == _preset || !mounted) return;
    try {
      await setConfig(
        key: _presetKey,
        value: picked == ReportPreset.merchant ? 'merchant' : 'personal',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(userError(e, s, fallback: s.settingsSaveFailed)),
          ),
        );
      }
      return;
    }
    setState(() => _preset = picked);
    widget.onPresetChanged?.call(picked);
  }

  /// 预设标签（外壳顶栏复用）。
  String presetLabel(RstarStrings s) => _preset == ReportPreset.merchant
      ? s.reportPresetMerchant
      : s.reportPresetPersonal;

  // ==========================================================================
  // 数据
  // ==========================================================================

  String _chartKey(TimeWindow window) =>
      '$_bookId:${window.startMs}:${window.endMs}';

  Future<ChartDto> _chartFor(TimeWindow window) async {
    final key = _chartKey(window);
    final cached = _chartCache[key];
    if (cached != null) return cached;
    final epoch = _cacheEpoch;
    final chart = await _loader.loadChart(
      bookId: _bookId,
      startMs: window.startMs,
      endMs: window.endMs,
      utcOffsetMs: _offsetMs,
    );
    if (epoch == _cacheEpoch) {
      if (_chartCache.length >= _chartCacheLimit) {
        _chartCache.remove(_chartCache.keys.first);
      }
      _chartCache[key] = chart;
    }
    return chart;
  }

  Future<ReportDictionaries> _dictionariesFor(int bookId) async {
    final cached = _dictionaryCache;
    if (cached != null && _dictionaryBookId == bookId) return cached;
    final epoch = _cacheEpoch;
    final dictionaries = await _loader.loadDictionaries(bookId: bookId);
    if (epoch == _cacheEpoch) {
      _dictionaryCache = dictionaries;
      _dictionaryBookId = bookId;
    }
    return dictionaries;
  }

  /// 读取当前期间全部数据。
  ///
  /// [invalidate] 为 true 时清空窗口/字典缓存（从明细返回或下拉刷新后数据可能变化）。
  Future<void> reload({bool invalidate = false}) async {
    final generation = _generation.next();
    if (invalidate) {
      _cacheEpoch++;
      _chartCache.clear();
      _dictionaryCache = null;
      _dictionaryBookId = 0;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      // 偏好每次重读：设置页修改后返回报表立即生效。
      var prefs = _prefs;
      try {
        prefs = await _prefsSource.load();
      } catch (_) {
        // 读取失败沿用当前内存值，不阻断报表。
      }
      try {
        final rawPreset = await getConfig(key: _presetKey);
        _preset = rawPreset == 'merchant'
            ? ReportPreset.merchant
            : ReportPreset.personal;
      } catch (_) {}
      if (!mounted || !_generation.isCurrent(generation)) return;

      final info = await _loader.ensureInfo();
      final bookId = info.bookId.toInt();
      if (bookId != _bookId) {
        _cacheEpoch++;
        _chartCache.clear();
        _dictionaryCache = null;
        _dictionaryBookId = 0;
      }
      _bookId = bookId;
      _monthStart = info.monthStart.toInt();
      final now = DateTime.now();
      _offsetMs = now.timeZoneOffset.inMilliseconds;

      final previousMode = _mode;
      if (previousMode != prefs.periodMode) {
        if (prefs.periodMode == ReportPeriodMode.year) {
          _year = _window?.startLocal.year ?? now.year;
        } else if (_window != null) {
          _anchorMs = _window!.startMs;
        }
      }
      _prefs = prefs;
      _mode = prefs.periodMode;

      final window = _currentWindow();
      final previousWindow = _previousWindow();
      final trendWindows = _trendWindows();

      // 当前期与上一期两个汇总并行；相同 key 走缓存。
      final chartPair = await Future.wait(<Future<ChartDto>>[
        _chartFor(window),
        _chartFor(previousWindow),
      ]);
      final chart = chartPair[0];
      final previousChart = chartPair[1];

      final month = await _loader.loadMonth(
        bookId: bookId,
        startMs: window.startMs,
        endMs: window.endMs,
        year: window.startLocal.year,
        month: window.startLocal.month,
        utcOffsetMs: _offsetMs,
      );
      final expenses = await _loader.loadExpenseTrend(
        bookId: bookId,
        windows: trendWindows,
      );

      // 趋势窗口的收入/结余逐窗口取 chartSummary，有界并发 3。
      final trendCharts = await runBounded<ChartDto>(
        <Future<ChartDto> Function()>[
          for (final trendWindow in trendWindows) () => _chartFor(trendWindow),
        ],
        limit: 3,
      );

      final dictionaries = await _dictionariesFor(bookId);
      final accounts = await _loader.loadAccounts(bookId: bookId);
      BudgetsPageDto? budget;
      if (_mode == ReportPeriodMode.month && prefs.budgetVisible) {
        budget = await _loader.loadBudgets(bookId: bookId, window: window);
      }

      if (!mounted || !_generation.isCurrent(generation)) return;
      final trend = buildTrendPoints(
        windows: trendWindows,
        expenses: expenses,
        incomes: <int>[
          for (final point in trendCharts) point.incomeCents.toInt(),
        ],
      );
      setState(() {
        _window = window;
        _chart = chart;
        _previousChart = previousChart;
        _month = month;
        _trend = trend;
        _budget = budget;
        _accounts = accounts;
        _dictionaries = dictionaries;
        _loading = false;
      });
      widget.onTitleChanged?.call(_titleOf(window, stringsOf(context)));
      widget.onPresetChanged?.call(_preset);
      unawaited(_loadMonthNote());
    } catch (e) {
      if (!mounted || !_generation.isCurrent(generation)) return;
      setState(() {
        _loading = false;
        _error = userError(e, stringsOf(context));
      });
    }
  }

  // ==========================================================================
  // 多账本对比与本月小结
  // ==========================================================================

  /// 读取当前账本 + 账单月的小结（configs；失败按空处理，不阻塞报表）。
  Future<void> _loadMonthNote() async {
    final window = _window;
    if (window == null) return;
    final key =
        'report_month_note:$_bookId:'
        '${window.startLocal.year}-${window.startLocal.month}';
    if (key == _noteKey && _noteLoaded) return;
    _noteKey = key;
    _noteLoaded = false;
    String text = '';
    try {
      final loader = widget.noteLoader;
      text = loader != null ? await loader(key) : await getConfig(key: key);
    } catch (_) {
      text = '';
    }
    if (!mounted || _noteKey != key) return;
    _noteController.text = text;
    setState(() => _noteLoaded = true);
  }

  Future<void> _saveMonthNote() async {
    if (_noteKey.isEmpty || _noteSaving) return;
    final s = stringsOf(context);
    setState(() => _noteSaving = true);
    try {
      final saver = widget.noteSaver;
      if (saver != null) {
        await saver(_noteKey, _noteController.text);
      } else {
        await setConfig(key: _noteKey, value: _noteController.text);
      }
      if (mounted) _toast(s.reportMonthNoteSaved);
    } catch (e) {
      if (mounted) _toast(userError(e, s, fallback: s.msgSaveFailed));
    } finally {
      if (mounted) setState(() => _noteSaving = false);
    }
  }

  /// 选择对比账本并加载同一期间的汇总（各账本独立展示，不跨币种相加）。
  Future<void> _openCompareBooks() async {
    final s = stringsOf(context);
    List<BookDto> books;
    try {
      final loader = widget.booksLoader;
      final all = loader != null ? await loader() : await listBooks();
      books = <BookDto>[
        for (final b in all)
          if (b.id.toInt() != _bookId) b,
      ];
    } catch (e) {
      if (mounted) _toast(userError(e, s, fallback: s.loadFailed));
      return;
    }
    if (!mounted) return;
    if (books.isEmpty) {
      _toast(s.reportCompareBooksEmpty);
      return;
    }
    final local = <int>{..._compareSelected};
    final selected = await showModalBottomSheet<Set<int>>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          return SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.6,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: Text(
                    s.reportCompareBooks,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                const SizedBox(height: Tokens.s4),
                Expanded(
                  child: ListView(
                    children: <Widget>[
                      for (final book in books)
                        ListTile(
                          leading: Checkbox(
                            value: local.contains(book.id.toInt()),
                            onChanged: (bool? on) => setSheetState(() {
                              final id = book.id.toInt();
                              if (on == true) {
                                local.add(id);
                              } else {
                                local.remove(id);
                              }
                            }),
                          ),
                          title: Text(book.name),
                          onTap: () => setSheetState(() {
                            final id = book.id.toInt();
                            if (!local.remove(id)) local.add(id);
                          }),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(<int>{...local}),
                    child: Text(s.save),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (selected == null || !mounted) return;
    final window = _window;
    if (window == null) return;
    setState(() {
      _compareBooks = books;
      _compareSelected = selected;
      _compareLoading = true;
      _compareCharts = <int, ChartDto>{};
    });
    final charts = <int, ChartDto>{};
    try {
      for (final id in selected) {
        final book = books.firstWhere((b) => b.id.toInt() == id);
        final target = _mode == ReportPeriodMode.year
            ? window
            : CalendarWindows.billingMonthAt(
                _anchorMs,
                book.monthStart.toInt(),
              );
        charts[id] = await _loader.loadChart(
          bookId: id,
          startMs: target.startMs,
          endMs: target.endMs,
          utcOffsetMs: _offsetMs,
        );
      }
    } catch (e) {
      if (mounted) _toast(userError(e, s, fallback: s.loadFailed));
    }
    if (!mounted) return;
    setState(() {
      _compareCharts = charts;
      _compareLoading = false;
    });
  }

  // ==========================================================================
  // 偏好
  // ==========================================================================

  Future<bool> _savePreferences(ReportPreferences next) async {
    final previous = _prefs;
    if (next == previous) return true;
    setState(() => _prefs = next);
    try {
      await _prefsSource.save(next);
      return true;
    } catch (_) {
      if (!mounted) return false;
      setState(() => _prefs = previous);
      _toast(stringsOf(context).reportPrefSaveFailed);
      return false;
    }
  }

  Future<void> _applyPreference(
    ReportPreferences next, {
    bool reload = false,
  }) async {
    final saved = await _savePreferences(next);
    if (!saved) return;
    if (reload && mounted) await this.reload();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  // ==========================================================================
  // 钻取
  // ==========================================================================

  Future<void> _openDetails(Map<String, Object> arguments) async {
    final callback = widget.onOpenDetails;
    if (callback != null) {
      await callback(arguments);
    } else {
      await Navigator.of(context).pushNamed('/list', arguments: arguments);
    }
    if (mounted) await reload(invalidate: true);
  }

  Future<void> _openRoute(String route, {Object? arguments}) async {
    final callback = widget.onNavigate;
    if (callback != null) {
      await callback(route, arguments);
      return;
    }
    await Navigator.of(context).pushNamed(route, arguments: arguments);
    if (mounted) await reload(invalidate: true);
  }

  Map<String, Object> _windowArguments({
    required int? detailType,
    required String title,
  }) => <String, Object>{
    'bookId': _bookId,
    'startMs': _window!.startMs,
    'endMs': _window!.endMs,
    'detailType': ?detailType,
    'title': title,
  };

  void _openBucket(ReportBucket bucket, String title) {
    if (bucket.isOther) {
      setState(() => _expandedBreakdown = true);
      return;
    }
    final arguments = _windowArguments(detailType: 0, title: title);
    if (bucket.isEmpty) {
      arguments['emptyDimension'] = bucket.dimension.emptyDimensionKey;
    } else {
      switch (bucket.dimension) {
        case ReportDimension.group:
          arguments['groupId'] = bucket.id;
        case ReportDimension.category:
          arguments['categoryId'] = bucket.id;
        case ReportDimension.account:
          arguments['accountId'] = bucket.id;
      }
    }
    _openDetails(arguments);
  }

  void _openTrendPoint(int index) {
    if (index < 0 || index >= _trend.length) return;
    final point = _trend[index];
    final s = stringsOf(context);
    final detailType = switch (_prefs.trendMetric) {
      TrendMetric.expense => 0,
      TrendMetric.income => 1,
      TrendMetric.balance => null,
    };
    final title = s.reportPeriodMonthTitle(
      point.window.startLocal.year,
      point.window.startLocal.month,
    );
    _openDetails(<String, Object>{
      'bookId': _bookId,
      'startMs': point.window.startMs,
      'endMs': point.window.endMs,
      'detailType': ?detailType,
      'title': title,
    });
  }

  void _openDay(DailyExpensePoint point, String title) {
    final window = CalendarWindows.localDay(point.day);
    _openDetails(<String, Object>{
      'bookId': _bookId,
      'startMs': window.startMs,
      'endMs': window.endMs,
      'detailType': 0,
      'title': title,
    });
  }

  // ==========================================================================
  // 构建
  // ==========================================================================

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final body = _buildBody(s);
    if (widget.embedded) return ResponsiveBody(child: body);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: InkWell(
          onTap: openPresetPicker,
          borderRadius: Tokens.br8,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s8,
              vertical: Tokens.s4,
            ),
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    s.tabReport,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                Flexible(
                  child: Text(
                    ' · ${presetLabel(s)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const Icon(Icons.arrow_drop_down, size: Tokens.iconLg),
              ],
            ),
          ),
        ),
      ),
      body: ResponsiveBody(child: body),
    );
  }

  Widget _buildBody(RstarStrings s) {
    if (_error != null) {
      return Center(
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
      );
    }
    if (_window == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final periodBar = Padding(
      padding: const EdgeInsets.fromLTRB(Tokens.s8, Tokens.s4, Tokens.s8, 0),
      child: ReportPeriodBar(
        title: _titleOf(_window!, s),
        prevTooltip: s.prevPeriod,
        nextTooltip: s.nextPeriod,
        onPrev: () => shift(-1),
        onNext: () => shift(1),
        onTapTitle: openPeriodPicker,
      ),
    );
    final Widget content;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    if (_prefs.cardsHiddenIn(_mode)) {
      content = ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s16,
          Tokens.s16,
          Tokens.s16 + bottomInset,
        ),
        children: <Widget>[
          periodBar,
          const SizedBox(height: Tokens.s8),
          EmptyState(
            message: s.reportAllHidden,
            action: FilledButton(
              key: reportGoSettingsKey,
              onPressed: () => _openRoute('/report-custom'),
              child: Text(s.reportGoSettings),
            ),
          ),
        ],
      );
    } else {
      final monthMode = _mode == ReportPeriodMode.month;
      content = RefreshIndicator(
        onRefresh: () => reload(invalidate: true),
        child: ListView(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s12,
            Tokens.s16,
            Tokens.s32 + bottomInset,
          ),
          children: <Widget>[
            periodBar,
            const SizedBox(height: Tokens.s8),
            if (_prefs.summaryVisible) ...<Widget>[
              _preset == ReportPreset.merchant
                  ? _merchantSummaryCard(s)
                  : _summaryCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_preset == ReportPreset.merchant) ...<Widget>[
              _merchantIncomeRankCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (monthMode && _prefs.budgetVisible) ...<Widget>[
              _budgetCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_prefs.expenseVisible) ...<Widget>[
              _breakdownCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_prefs.trendVisible) ...<Widget>[
              _trendCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_prefs.compareVisible) ...<Widget>[
              _compareCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (monthMode && _prefs.dailyVisible) ...<Widget>[
              _dailyCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_prefs.incomeVisible) ...<Widget>[
              _incomeCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            _compareBooksCard(s),
            const SizedBox(height: Tokens.s12),
            if (monthMode) ...<Widget>[
              _monthNoteCard(s),
              const SizedBox(height: Tokens.s12),
            ],
            _assetCard(s),
          ],
        ),
      );
    }
    if (!_loading) return content;
    // 重新加载时保留列表挂载（滚动位置不丢），用不透明底色遮住旧期间数字。
    return Stack(
      children: <Widget>[
        content,
        Positioned.fill(
          child: ColoredBox(
            color: Tokens.pageBackgroundOf(context),
            child: const Center(child: CircularProgressIndicator()),
          ),
        ),
      ],
    );
  }

  // ==========================================================================
  // 摘要
  // ==========================================================================

  Widget _merchantSummaryCard(RstarStrings s) {
    final m = _merchantMetrics();
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.merchantNetIncome,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s4),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: MoneyText(
              m.netIncome,
              kind: MoneyKind.income,
              size: MoneySize.display,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Row(
            children: <Widget>[
              Expanded(
                child: _merchantMetric(
                  s.merchantSales,
                  m.sales,
                  MoneyKind.income,
                ),
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: _merchantMetric(
                  s.merchantRefunds,
                  m.refunds,
                  MoneyKind.expense,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          Row(
            children: <Widget>[
              Expanded(child: _merchantText(s.merchantOrders, '${m.orders}')),
              Expanded(
                child: _merchantText(
                  s.merchantAov,
                  m.orders == 0
                      ? '—'
                      : moneyTextOf(
                          m.aov,
                          currency: CurrencyScope.maybeCurrencyOf(context),
                        ),
                ),
              ),
              Expanded(
                child: _merchantText(
                  s.merchantRefundRate,
                  m.sales == 0 ? '—' : '${(m.refunds * 1000 ~/ m.sales) / 10}%',
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Text(
            '${s.merchantNet}：${moneyTextOf(m.net, currency: CurrencyScope.maybeCurrencyOf(context))}',
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _merchantMetric(String label, int cents, MoneyKind kind) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: MoneyText(cents, kind: kind, size: MoneySize.title),
        ),
      ],
    );
  }

  Widget _merchantText(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(value, style: Theme.of(context).textTheme.titleMedium),
        ),
      ],
    );
  }

  Widget _merchantIncomeRankCard(RstarStrings s) {
    final rows = _merchantIncomeRank();
    final max = rows.isEmpty ? 0 : rows.first.value;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.merchantIncomeRank,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s12),
          if (rows.isEmpty)
            Text(
              s.merchantNoIncome,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            )
          else
            for (final row in rows) ...<Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      row.name.isEmpty ? s.uncategorized : row.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: Tokens.s8),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        moneyTextOf(
                          row.value,
                          currency: CurrencyScope.maybeCurrencyOf(context),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Tokens.s4),
              ClipRRect(
                borderRadius: BorderRadius.circular(Tokens.r8),
                child: LinearProgressIndicator(
                  value: max == 0 ? 0 : row.value / max,
                  minHeight: 6,
                ),
              ),
              const SizedBox(height: Tokens.s8),
            ],
        ],
      ),
    );
  }

  _MerchantMetrics _merchantMetrics() => computeMerchantMetrics(_month);

  List<_MerchantRankRow> _merchantIncomeRank() =>
      computeMerchantIncomeRank(_month);

  Widget _summaryCard(RstarStrings s) {
    final expense = _chart!.expenseCents.toInt();
    final income = _chart!.incomeCents.toInt();
    final balance = income - expense;
    final previous = _previousChart?.expenseCents.toInt() ?? 0;
    final delta = deltaPermille(expense, previous);
    final compareText = delta == null
        ? (expense == 0 ? s.reportSameAsPrev : s.reportNoPrevExpense)
        : delta == 0
        ? s.reportSameAsPrev
        : '${s.reportCompareWithPrev} '
              '${delta > 0 ? '+' : '-'}'
              '${delta.abs() ~/ 10}.${delta.abs() % 10}%';
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.totalExpense,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s4),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: MoneyText(
              expense,
              kind: MoneyKind.expense,
              size: MoneySize.display,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Row(
            children: <Widget>[
              Expanded(
                child: _summaryMetric(s.kindIncome, income, MoneyKind.income),
              ),
              const SizedBox(width: Tokens.s16),
              Expanded(
                child: _summaryMetric(
                  s.summaryBalance,
                  balance,
                  balance < 0 ? MoneyKind.expense : MoneyKind.income,
                  signed: true,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Text(
            compareText,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryMetric(
    String label,
    int cents,
    MoneyKind kind, {
    bool signed = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: Tokens.fontCaption,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Tokens.s4),
        // 三联卡每列约 99dp（320dp 屏更窄）：长金额按比例缩小，不省略成「-601,549.…」
        FittedBox(
          fit: BoxFit.scaleDown,
          child: MoneyText(
            cents,
            kind: kind,
            size: MoneySize.title,
            signed: signed,
          ),
        ),
      ],
    );
  }

  // ==========================================================================
  // 预算
  // ==========================================================================

  Widget _budgetCard(RstarStrings s) {
    final budget = _budget;
    if (budget == null) return const SizedBox.shrink();
    final total = budget.totalLimitCents.toInt();
    final spent = budget.monthSpentCents.toInt();
    final remaining = total - spent;
    return AppCard(
      onTap: () => _openRoute('/budgets'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.monthBudget,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (!budget.hasTotalBudget)
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      s.homeSetBudget,
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                )
              else ...<Widget>[
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          s.budgetRemaining,
                          style: TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: Tokens.s4),
                        MoneyText(
                          remaining,
                          kind: remaining < 0
                              ? MoneyKind.expense
                              : MoneyKind.neutral,
                          size: MoneySize.title,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(width: Tokens.s4),
              Icon(
                Icons.chevron_right,
                size: Tokens.iconSm,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ],
          ),
          if (budget.hasTotalBudget) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            BudgetProgressBar(usedCents: spent, totalCents: total),
            const SizedBox(height: Tokens.s8),
            Row(
              children: <Widget>[
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        MoneyText(spent, size: MoneySize.label),
                        Text(
                          ' / ',
                          style: TextStyle(
                            fontSize: Tokens.fontCaption,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                        MoneyText(total, size: MoneySize.label),
                      ],
                    ),
                  ),
                ),
                if (remaining < 0) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            s.budgetOverspentBy,
                            style: TextStyle(
                              fontSize: Tokens.fontCaption,
                              color: Tokens.expenseOf(context),
                            ),
                          ),
                          const SizedBox(width: Tokens.s4),
                          MoneyText(
                            remaining.abs(),
                            kind: MoneyKind.expense,
                            size: MoneySize.label,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==========================================================================
  // 支出构成（三维）
  // ==========================================================================

  Widget _breakdownCard(RstarStrings s) {
    final month = _month;
    if (month == null) return const SizedBox.shrink();
    final dimension = _dimensionOrder[_dimensionIndex];
    final rows = flattenMonth(month);
    final full = aggregateBreakdown(
      rows: rows,
      dimension: dimension,
      dictionaries: _dictionaries,
    );
    final shown = _expandedBreakdown
        ? full
        : topWithOther(full, topN: _breakdownTopN);
    final percents = integerPercents(<int>[
      for (final bucket in shown) bucket.amountCents,
    ]);
    final total = sumAmounts(<int>[for (final b in shown) b.amountCents]);
    final donut = _prefs.breakdownView == BreakdownView.donut;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.reportExpenseBreakdown,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                _viewToggle(s),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
            child: ReportChipGroup(
              items: <String>[s.dimCategory, s.dimSubcategory, s.dimAccount],
              selectedIndex: _dimensionIndex,
              onChanged: (index) => setState(() {
                _dimensionIndex = index;
                _expandedBreakdown = false;
              }),
            ),
          ),
          const SizedBox(height: Tokens.s12),
          if (full.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: Text(
                s.noExpenseData,
                style: TextStyle(
                  fontSize: Tokens.fontBody,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            )
          else ...<Widget>[
            if (donut) ...<Widget>[
              Center(
                child: ReportDonut(
                  buckets: shown,
                  totalCents: total,
                  centerLabel: s.totalExpense,
                  onBucketTap: (index) =>
                      _openBucket(shown[index], _bucketLabel(shown[index], s)),
                ),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: Column(
                children: <Widget>[
                  for (var i = 0; i < shown.length; i++)
                    _bucketRow(s, shown[i], percents[i]),
                ],
              ),
            ),
            if (full.length > _breakdownTopN)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () =>
                      setState(() => _expandedBreakdown = !_expandedBreakdown),
                  child: Text(
                    _expandedBreakdown ? s.reportCollapse : s.reportShowAll,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _viewToggle(RstarStrings s) {
    final donut = _prefs.breakdownView == BreakdownView.donut;
    return IconButton(
      tooltip: donut ? s.reportViewRank : s.reportViewDonut,
      icon: Icon(donut ? Icons.list_alt : Icons.donut_large),
      onPressed: () => _applyPreference(
        _prefs.copyWith(
          breakdownView: donut ? BreakdownView.rank : BreakdownView.donut,
        ),
      ),
    );
  }

  Widget _bucketRow(RstarStrings s, ReportBucket bucket, int percent) {
    final label = _bucketLabel(bucket, s);
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      key: reportBucketKey(bucket.dimension, bucket.id),
      onTap: () => _openBucket(bucket, label),
      borderRadius: Tokens.br8,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
        child: Row(
          children: <Widget>[
            Container(
              width: Tokens.s8,
              height: Tokens.s8,
              decoration: BoxDecoration(
                color: bucket.isOther
                    ? scheme.outline
                    : Tokens.categoryColor(bucket.isEmpty ? 0 : bucket.id),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: Tokens.s8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            const SizedBox(width: Tokens.s8),
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: MoneyText(bucket.amountCents, size: MoneySize.label),
              ),
            ),
            const SizedBox(width: Tokens.s8),
            SizedBox(
              width: Tokens.s32 * 2,
              child: Text(
                '$percent%',
                textAlign: TextAlign.right,
                maxLines: 1,
                style: TextStyle(
                  fontSize: Tokens.fontCaption,
                  color: scheme.onSurfaceVariant,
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

  String _bucketLabel(ReportBucket bucket, RstarStrings s) {
    if (bucket.isOther) return s.reportOther;
    if (bucket.isEmpty) {
      return switch (bucket.dimension) {
        ReportDimension.group ||
        ReportDimension.category => s.reportEmptyCategory,
        ReportDimension.account => s.reportEmptyAccount,
      };
    }
    if (bucket.name.isNotEmpty) return bucket.name;
    return s.reportUnknownItem;
  }

  // ==========================================================================
  // 趋势与收支对比
  // ==========================================================================

  Widget _trendCard(RstarStrings s) {
    final monthMode = _mode == ReportPeriodMode.month;
    final metricLabels = <String>[
      s.kindExpense,
      s.kindIncome,
      s.summaryBalance,
    ];
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.reportTrendTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              _chartToggle(s),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          // 全部筛选胶囊放进同一个 Wrap 紧凑换行：窄屏/英文/大字号下不会互相
          // 挤压或裁掉选中态，也不会因为每组各自换行多占好几行高度。
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              for (var i = 0; i < TrendMetric.values.length; i++)
                ReportChip(
                  label: metricLabels[i],
                  selected: i == _prefs.trendMetric.index,
                  onTap: () => _applyPreference(
                    _prefs.copyWith(trendMetric: TrendMetric.values[i]),
                  ),
                ),
              if (monthMode) ...<Widget>[
                ReportChip(
                  label: s.reportMonths6Short,
                  selected: _prefs.trendMonths != 12,
                  onTap: () => _applyPreference(
                    _prefs.copyWith(trendMonths: 6),
                    reload: true,
                  ),
                ),
                ReportChip(
                  label: s.reportMonths12Short,
                  selected: _prefs.trendMonths == 12,
                  onTap: () => _applyPreference(
                    _prefs.copyWith(trendMonths: 12),
                    reload: true,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: Tokens.s8),
          ReportTrendChart(
            points: _trend,
            metric: _prefs.trendMetric,
            chart: _prefs.trendChart,
            labelOf: (index) => _compactMonthLabel(index, s),
            onPointTap: _openTrendPoint,
            // 下方逐月金额入口已经带月份，横轴不再重复画一排月份。
            showBottomTitles: false,
          ),
          const SizedBox(height: Tokens.s8),
          _trendLegend(s),
        ],
      ),
    );
  }

  /// 逐月金额入口：等宽网格换行（不横向滚动），每格月份 + 完整金额。
  ///
  /// 金额放进 [MoneyText] 的 FittedBox，只有超出列宽时才等比缩小，默认完整显示。
  Widget _trendLegend(RstarStrings s) {
    final captionStyle = TextStyle(
      fontSize: Tokens.fontCaption,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 每格至少留出月份+完整金额的宽度；窄屏 3 列两行，避免图例把卡片拉得过高。
        final columns = (constraints.maxWidth ~/ 84).clamp(2, 6);
        final rows = <Widget>[];
        for (var start = 0; start < _trend.length; start += columns) {
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (var column = 0; column < columns; column++) ...<Widget>[
                  if (column > 0) const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: start + column < _trend.length
                        ? _trendLegendCell(start + column, s, captionStyle)
                        : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }

  Widget _trendLegendCell(int index, RstarStrings s, TextStyle captionStyle) {
    return InkWell(
      key: reportTrendPointKey(index),
      onTap: () => _openTrendPoint(index),
      borderRadius: Tokens.br8,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s8,
            vertical: Tokens.s4,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(_legendMonthLabel(index, s), style: captionStyle),
              const SizedBox(height: Tokens.s4),
              _trendValue(index),
            ],
          ),
        ),
      ),
    );
  }

  String _legendMonthLabel(int index, RstarStrings s) {
    if (index < 0 || index >= _trend.length) return '';
    return s.reportMonthOnly(_trend[index].window.startLocal.month);
  }

  Widget _chartToggle(RstarStrings s) {
    final bar = _prefs.trendChart == TrendChart.bar;
    return IconButton(
      tooltip: bar ? s.reportChartLine : s.reportChartBar,
      icon: Icon(bar ? Icons.show_chart : Icons.bar_chart),
      onPressed: () => _applyPreference(
        _prefs.copyWith(trendChart: bar ? TrendChart.line : TrendChart.bar),
      ),
    );
  }

  Widget _trendValue(int index) {
    final point = _trend[index];
    final (cents, kind) = switch (_prefs.trendMetric) {
      TrendMetric.expense => (point.expenseCents, MoneyKind.expense),
      TrendMetric.income => (point.incomeCents, MoneyKind.income),
      TrendMetric.balance => (
        point.balanceCents,
        point.balanceCents < 0 ? MoneyKind.expense : MoneyKind.income,
      ),
    };
    return MoneyText(cents, kind: kind, size: MoneySize.label, signed: true);
  }

  String _compactMonthLabel(int index, RstarStrings s) {
    if (index < 0 || index >= _trend.length) return '';
    final month = _trend[index].window.startLocal.month;
    return _trend.length > 6 ? '$month' : s.reportMonthOnly(month);
  }

  Widget _compareCard(RstarStrings s) {
    // 当前期收支从同一趋势数据派生：月模式取最后一个（当前账单月）点，
    // 年模式汇总 12 个自然月（与年度总窗口一致）。
    final int expense;
    final int income;
    if (_trend.isNotEmpty && _mode == ReportPeriodMode.year) {
      expense = _trend.fold<int>(0, (sum, point) => sum + point.expenseCents);
      income = _trend.fold<int>(0, (sum, point) => sum + point.incomeCents);
    } else if (_trend.isNotEmpty) {
      expense = _trend.last.expenseCents;
      income = _trend.last.incomeCents;
    } else {
      expense = _chart!.expenseCents.toInt();
      income = _chart!.incomeCents.toInt();
    }
    final diff = income - expense;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.reportCompareTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s8),
          ReportCompareChart(
            points: _trend,
            labelOf: (index) => _compactMonthLabel(index, s),
          ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Tokens.s12,
            runSpacing: Tokens.s4,
            children: <Widget>[
              _legendValueRow(
                label: s.kindExpense,
                labelColor: Tokens.expenseOf(context),
                dotColor: Tokens.expenseOf(context),
                cents: expense,
                kind: MoneyKind.expense,
              ),
              _legendValueRow(
                label: s.kindIncome,
                labelColor: Tokens.incomeOf(context),
                dotColor: Tokens.incomeOf(context),
                cents: income,
                kind: MoneyKind.income,
              ),
              _legendValueRow(
                label: s.reportBalanceDiff,
                labelColor: Theme.of(context).colorScheme.onSurfaceVariant,
                cents: diff,
                kind: diff < 0 ? MoneyKind.expense : MoneyKind.income,
                signed: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 多账本对比卡的单条标注行：标签固定，金额在剩余宽度内用 FittedBox 缩放。
  ///
  /// Wrap 给的是有界 maxWidth，但 Row 对非 Flex 子项传无界主轴约束；
  /// MoneyText 必须放进 Flexible + FittedBox 才能拿到剩余宽度上限并缩字，
  /// 否则 2.0x 长金额会撑破行（只能靠颜色之外再标「支出/收入」）。
  Widget _compareBookLegend(
    BuildContext context, {
    required String label,
    required Color color,
    required int cents,
    required MoneyKind kind,
    required CurrencyInfo? currency,
  }) {
    return _legendValueRow(
      label: label,
      labelColor: color,
      cents: cents,
      kind: kind,
      currency: currency,
    );
  }

  /// 图例/汇总单条：可选圆点 + 标签 + 金额；金额在剩余宽度内缩放，不截断。
  Widget _legendValueRow({
    required String label,
    required Color labelColor,
    required int cents,
    required MoneyKind kind,
    bool signed = false,
    Color? dotColor,
    CurrencyInfo? currency,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (dotColor != null) ...<Widget>[
          Container(
            width: Tokens.s8,
            height: Tokens.s8,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: Tokens.s4),
        ],
        Text(
          label,
          style: TextStyle(fontSize: Tokens.fontCaption, color: labelColor),
        ),
        const SizedBox(width: Tokens.s4),
        Flexible(
          child: MoneyText(
            cents,
            kind: kind,
            size: MoneySize.label,
            signed: signed,
            currency: currency,
          ),
        ),
      ],
    );
  }

  /// 多账本对比：每本账本独立一行，只显示账本名与纯数字（不拼代码、绝不求和）。
  ///
  /// 混合判定用有效显示币种身份 `code/decimals`（不能用名义 id：旧
  /// `currency_audit=1` 非 RMB 账本显示 CNY 但名义 id 仍是原外币）；
  /// 仅当所选账本有效显示币种身份 >1 种时显示无币种文字提示。
  Widget _compareBooksCard(RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final rows = <Widget>[];
    final effectiveKeys = <String>{
      for (final id in _compareSelected)
        for (final b in _compareBooks)
          if (b.id.toInt() == id)
            effectiveCurrencyKey(displayCurrencyForBookDto(b)),
    };
    final mixedCurrency = effectiveKeys.length > 1;
    for (final id in _compareSelected) {
      BookDto? book;
      for (final b in _compareBooks) {
        if (b.id.toInt() == id) book = b;
      }
      final effective = book == null ? null : displayCurrencyForBookDto(book);
      final chart = _compareCharts[id];
      rows.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                book == null ? '$id' : book.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: Tokens.fontBody,
                  color: scheme.onSurface,
                ),
              ),
              if (chart != null) ...<Widget>[
                const SizedBox(height: Tokens.s4),
                // UI-16：不能只靠颜色区分收支，显式标注「支 / 收」。
                Wrap(
                  spacing: Tokens.s12,
                  runSpacing: Tokens.s4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    _compareBookLegend(
                      context,
                      label: s.kindExpense,
                      color: Tokens.expenseOf(context),
                      cents: chart.expenseCents.toInt(),
                      kind: MoneyKind.expense,
                      currency: effective,
                    ),
                    _compareBookLegend(
                      context,
                      label: s.kindIncome,
                      color: Tokens.incomeOf(context),
                      cents: chart.incomeCents.toInt(),
                      kind: MoneyKind.income,
                      currency: effective,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      );
    }
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final title = Text(
                s.reportCompareBooks,
                style: theme.textTheme.titleMedium,
              );
              final button = TextButton(
                onPressed: _compareLoading ? null : _openCompareBooks,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(s.reportCompareChoose),
                ),
              );
              final stacked =
                  MediaQuery.textScalerOf(context).scale(10) > 14 ||
                  constraints.maxWidth < 360;
              if (stacked) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    title,
                    Align(alignment: Alignment.centerRight, child: button),
                  ],
                );
              }
              return Row(
                children: <Widget>[
                  Expanded(child: title),
                  button,
                ],
              );
            },
          ),
          Text(
            s.reportCompareBooksHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (mixedCurrency) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.reportCompareMixedCurrencyNotice,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (_compareLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Tokens.s12),
              child: Center(
                child: SizedBox(
                  width: Tokens.iconMd,
                  height: Tokens.iconMd,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (rows.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            ...rows,
          ],
        ],
      ),
    );
  }

  /// 本月小结：按账本 + 账单月存 configs，切换期间重新读取。
  Widget _monthNoteCard(RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(s.reportMonthNoteTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s8),
          TextField(
            controller: _noteController,
            minLines: 2,
            maxLines: 5,
            enabled: _noteLoaded,
            decoration: cardInputDecoration(hint: s.reportMonthNoteHint),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _noteSaving ? null : _saveMonthNote,
              child: Text(s.save),
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================================
  // 每日支出
  // ==========================================================================

  Widget _dailyCard(RstarStrings s) {
    final month = _month;
    final window = _window;
    if (month == null || window == null) return const SizedBox.shrink();
    final days = dailyExpenses(rows: flattenMonth(month), window: window);
    final total = sumAmounts(days.map((day) => day.expenseCents));
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            s.reportDailyTitle,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s12),
          if (total <= 0)
            Text(
              s.reportDailyEmpty,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            )
          else ...<Widget>[
            ReportDailyChart(
              days: days,
              onDayTap: (index) =>
                  _openDay(days[index], _dayTitle(days[index].day)),
            ),
            const SizedBox(height: Tokens.s8),
            Wrap(
              spacing: Tokens.s8,
              runSpacing: Tokens.s4,
              children: <Widget>[
                for (final day in days)
                  if (day.expenseCents > 0)
                    InkWell(
                      onTap: () => _openDay(day, _dayTitle(day.day)),
                      borderRadius: Tokens.br8,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Tokens.s8,
                          vertical: Tokens.s4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              _dayTitle(day.day),
                              style: TextStyle(
                                fontSize: Tokens.fontCaption,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(width: Tokens.s4),
                            Flexible(
                              child: MoneyText(
                                day.expenseCents,
                                kind: MoneyKind.expense,
                                size: MoneySize.label,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String _dayTitle(DateTime day) =>
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  // ==========================================================================
  // 收入构成
  // ==========================================================================

  Widget _incomeCard(RstarStrings s) {
    final month = _month;
    if (month == null) return const SizedBox.shrink();
    final total = _chart!.incomeCents.toInt();
    final buckets = aggregateBreakdown(
      rows: flattenMonth(month),
      dimension: ReportDimension.group,
      dictionaries: _dictionaries,
      detailType: 1,
    );
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.reportIncomeBreakdown,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: MoneyText(
                    total,
                    kind: MoneyKind.income,
                    size: MoneySize.title,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          if (buckets.isEmpty)
            Text(
              s.noIncomeData,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            )
          else ...<Widget>[
            for (final bucket in buckets.take(3))
              InkWell(
                onTap: () => _openDetails(<String, Object>{
                  ..._windowArguments(
                    detailType: 1,
                    title: _bucketLabel(bucket, s),
                  ),
                  if (!bucket.isEmpty) 'groupId': bucket.id,
                  if (bucket.isEmpty) 'emptyDimension': 'group',
                }),
                borderRadius: Tokens.br8,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: Tokens.touchTarget,
                  ),
                  child: Row(
                    children: <Widget>[
                      Container(
                        width: Tokens.s8,
                        height: Tokens.s8,
                        decoration: BoxDecoration(
                          color: Tokens.categoryColor(
                            bucket.isEmpty ? 0 : bucket.id,
                          ),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: Tokens.s8),
                      Expanded(
                        child: Text(
                          _bucketLabel(bucket, s),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: Tokens.s8),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: MoneyText(
                            bucket.amountCents,
                            kind: MoneyKind.income,
                            size: MoneySize.label,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => _openDetails(
                  _windowArguments(detailType: 1, title: s.kindIncome),
                ),
                child: Text(s.reportViewDetails),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ==========================================================================
  // 资产构成
  // ==========================================================================

  Widget _assetCard(RstarStrings s) {
    final page = _accounts;
    if (page == null || page.accounts.isEmpty) {
      return AppCard(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final hint = Text(
              s.reportNoAccounts,
              style: TextStyle(
                fontSize: Tokens.fontBody,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            );
            final button = TextButton(
              onPressed: () => _openRoute('/accounts'),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(s.reportOpenAccounts),
              ),
            );
            final stacked =
                MediaQuery.textScalerOf(context).scale(10) > 14 ||
                constraints.maxWidth < 360;
            if (stacked) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  hint,
                  Align(alignment: Alignment.centerRight, child: button),
                ],
              );
            }
            return Row(
              children: <Widget>[
                Expanded(child: hint),
                button,
              ],
            );
          },
        ),
      );
    }
    var assets = 0;
    var liabilities = 0;
    for (final account in page.accounts) {
      if (!account.includeInNet) continue;
      final balance = account.balanceCents.toInt();
      if (balance > 0) {
        assets += balance;
      } else if (balance < 0) {
        liabilities += -balance;
      }
    }
    final net = page.netTotalCents.toInt();
    return AppCard(
      onTap: () => _openRoute('/accounts'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.reportAssetTitle,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    s.reportOpenAccounts,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Tokens.s4),
              Icon(
                Icons.chevron_right,
                size: Tokens.iconSm,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          Row(
            children: <Widget>[
              Expanded(
                child: _summaryMetric(s.netAssets, net, MoneyKind.neutral),
              ),
              const SizedBox(width: Tokens.s16),
              Expanded(
                child: _summaryMetric(s.totalAssets, assets, MoneyKind.neutral),
              ),
              const SizedBox(width: Tokens.s16),
              Expanded(
                child: _summaryMetric(
                  s.totalLiabilities,
                  liabilities,
                  MoneyKind.neutral,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s12),
          Text(
            s.reportAssetTrendEmpty,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
