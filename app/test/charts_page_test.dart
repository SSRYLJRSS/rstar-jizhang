// UI-08 widget 回归：顶栏几何、年模式隐藏预算/每日、全部隐藏入口、钻取参数。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/charts/report_charts.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_period_bar.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

DetailDto _detail({
  required int id,
  int detailType = 0,
  int amountCents = 0,
  int groupId = 0,
  int categoryId = 0,
  String categoryName = '',
  int accountId = 0,
  String accountName = '',
  bool includeInBudget = true,
}) {
  return DetailDto(
    bookId: 1,
    budgetExclude: false,
    comboGroupId: 0,
    id: id,
    detailType: detailType,
    timeMs: DateTime.now().millisecondsSinceEpoch,
    amountCents: amountCents,
    sign: '',
    categoryName: categoryName,
    accountName: accountName,
    remark: '',
    groupId: groupId,
    categoryId: categoryId,
    accountId: accountId,
    targetAccountId: 0,
    targetAccountName: '',
    currencyAmountCents: 0,
    currencyId: 0,
    currencyRateX1000: 1000,
    currencyNote: '',
    fromSrc: 0,
    bxState: 0,
    preferentialCents: 0,
    refundCents: 0,
    feeCents: 0,
    includeInBudget: includeInBudget,
    countsInRegularStats: includeInBudget,
    paid: true,
    dueDateMs: 0,
    photoCount: 0,
    address: '',
    linkId: 0,
    checked: false,
    imgJson: '',

    comboName: '',

    splitParentId: 0,

    mergedIntoId: 0,

    importBatchId: 0,
    counterpartyMemberId: 0,
    counterpartyMemberName: '',
    counterpartyMemberDeleted: false,
  );
}

class _FakeLoader implements ReportDataLoader {
  _FakeLoader({this.rows = const <DetailDto>[]});

  final List<DetailDto> rows;
  final int expenseCents = 180;
  final int incomeCents = 999;
  final ReportDictionaries dictionaries = const ReportDictionaries(
    groups: <int, String>{7: '餐饮', 8: '购物'},
  );
  final List<String> chartCalls = <String>[];
  int expenseTrendCalls = 0;

  @override
  Future<AppInfo> ensureInfo() async => const AppInfo(
    bookId: 1,
    bookName: '测试账本',
    currencyId: 0,
    monthStart: 1,
    displayCurrencyCode: 'CNY',
    displayCurrencySymbol: '¥',
    displayCurrencyDecimals: 2,
    currencyAudit: 0,
    legacyAuditReadOnly: false,
    pendingMigration: false,
  );

  @override
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) async {
    chartCalls.add('$startMs-$endMs');
    return ChartDto(
      expenseCents: expenseCents,
      incomeCents: incomeCents,
      transferCents: 0,
      categories: const <ChartCategoryDto>[],
      trend: Int64List(0),
      trendUnit: 1,
    );
  }

  @override
  Future<MonthDetailDto> loadMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  }) async {
    final start = DateTime.fromMillisecondsSinceEpoch(startMs);
    return MonthDetailDto(
      year: year,
      month: month,
      monthStartMs: startMs,
      monthEndMs: endMs,
      expenseCents: expenseCents,
      incomeCents: incomeCents,
      transferCents: 0,
      days: <DayGroupDto>[
        DayGroupDto(
          year: start.year,
          month: start.month,
          day: start.day,
          weekdayIndex: 0,
          expenseCents: expenseCents,
          incomeCents: incomeCents,
          rows: rows,
        ),
      ],
    );
  }

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async {
    expenseTrendCalls++;
    return <int>[for (final _ in windows) expenseCents];
  }

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) async => const BudgetsPageDto(
    month: '2026-01',
    rows: <BudgetRowDto>[],
    totalLimitCents: 0,
    monthSpentCents: 0,
    hasTotalBudget: false,
    groups: <CategoryGroupDto>[],
    categories: <CategoryDto>[],
  );

  @override
  Future<AccountsPageDto> loadAccounts({required int bookId}) async =>
      const AccountsPageDto(accounts: <AccountRowDto>[], netTotalCents: 0);

  @override
  Future<ReportDictionaries> loadDictionaries({required int bookId}) async =>
      dictionaries;
}

class _FakePrefs implements ReportPreferencesSource {
  _FakePrefs(this.prefs);

  ReportPreferences prefs;
  int saves = 0;

  @override
  Future<ReportPreferences> load() async => prefs;

  @override
  Future<void> save(ReportPreferences next) async {
    prefs = next;
    saves++;
  }
}

Widget _host(ChartsPage page) {
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    home: Scaffold(body: page),
  );
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  testWidgets('顶栏左右各 48dp、标题居中且没有齿轮', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        theme: buildLightTheme(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 400,
              child: ReportPeriodBar(
                title: '2026年11月',
                onPrev: () {},
                onNext: () {},
                onTapTitle: () {},
              ),
            ),
          ),
        ),
      ),
    );
    final prev = tester.getRect(find.byKey(reportPeriodPrevKey));
    final next = tester.getRect(find.byKey(reportPeriodNextKey));
    expect(prev.width, 48);
    expect(next.width, 48);
    expect(prev.height, 48);
    expect(next.height, 48);
    final titleCenter = tester.getCenter(find.byKey(reportPeriodTitleKey)).dx;
    expect(titleCenter, closeTo(400, 1));
    expect(find.byIcon(Icons.settings), findsNothing);
    expect(find.byIcon(Icons.menu_book_outlined), findsNothing);
  });

  testWidgets('图表缓存超过 24 个窗口后淘汰最早项', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = GlobalKey<ChartsPageState>();
    final loader = _FakeLoader();
    await tester.pumpWidget(
      _host(
        ChartsPage(
          key: key,
          embedded: true,
          loader: loader,
          prefsSource: _FakePrefs(const ReportPreferences()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (var i = 0; i < 24; i++) {
      await key.currentState!.shift(1);
      await tester.pump();
    }
    final beforeReturn = loader.chartCalls.length;
    for (var i = 0; i < 24; i++) {
      await key.currentState!.shift(-1);
      await tester.pump();
    }
    expect(loader.chartCalls.length, greaterThan(beforeReturn));
  });

  testWidgets('构成维度只保留大类/小类/账户，标签/成员/商家入口隐藏', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: _FakeLoader(),
          prefsSource: _FakePrefs(const ReportPreferences()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('大类'), findsOneWidget);
    expect(find.text('小类'), findsOneWidget);
    expect(find.text('账户'), findsOneWidget);
    expect(find.text('标签'), findsNothing);
    expect(find.text('成员'), findsNothing);
    expect(find.text('商家'), findsNothing);
  });

  testWidgets('年模式隐藏预算与每日支出卡', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prefs = _FakePrefs(
      const ReportPreferences(periodMode: ReportPeriodMode.year),
    );
    final loader = _FakeLoader(
      rows: <DetailDto>[
        _detail(
          id: 1,
          amountCents: 100,
          groupId: 7,
          categoryId: 71,
          categoryName: '早餐',
        ),
      ],
    );
    await tester.pumpWidget(
      _host(ChartsPage(embedded: true, loader: loader, prefsSource: prefs)),
    );
    await tester.pumpAndSettle();
    expect(find.text('支出构成'), findsOneWidget);
    expect(find.text('本月预算'), findsNothing);
    expect(find.text('每日支出'), findsNothing);
  });

  testWidgets('全部卡片关闭时显示去设置入口', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prefs = _FakePrefs(
      const ReportPreferences(
        summaryVisible: false,
        budgetVisible: false,
        expenseVisible: false,
        trendVisible: false,
        compareVisible: false,
        dailyVisible: false,
        incomeVisible: false,
      ),
    );
    String? route;
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: _FakeLoader(),
          prefsSource: prefs,
          onNavigate: (String r, Object? args) async => route = r,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已在自定义报表中隐藏全部卡片'), findsOneWidget);
    await tester.tap(find.byKey(reportGoSettingsKey));
    await tester.pumpAndSettle();
    expect(route, '/report-custom');
  });

  testWidgets('点击有效构成桶产生正确 /list 参数', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final loader = _FakeLoader(
      rows: <DetailDto>[
        _detail(
          id: 1,
          amountCents: 100,
          groupId: 7,
          categoryId: 71,
          categoryName: '早餐',
          accountId: 1,
          accountName: '现金',
        ),
        _detail(id: 2, amountCents: 50, groupId: 8, categoryId: 81),
      ],
    );
    Map<String, Object>? captured;
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: loader,
          prefsSource: _FakePrefs(const ReportPreferences()),
          onOpenDetails: (Map<String, Object> arguments) async {
            captured = arguments;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(reportBucketKey(ReportDimension.group, 7)));
    await tester.pump();
    expect(captured, isNotNull);
    final arguments = captured!;
    expect(arguments['bookId'], 1);
    expect(arguments['detailType'], 0);
    expect(arguments['groupId'], 7);
    final start = arguments['startMs']! as int;
    final end = arguments['endMs']! as int;
    expect(start, greaterThan(0));
    expect(end, greaterThan(start));
  });

  testWidgets('空值桶钻取使用 emptyDimension，不用 0 冒充条件', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final loader = _FakeLoader(
      rows: <DetailDto>[
        _detail(id: 1, amountCents: 100, groupId: 7),
        _detail(id: 2, amountCents: 50),
      ],
    );
    Map<String, Object>? captured;
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: loader,
          prefsSource: _FakePrefs(const ReportPreferences()),
          onOpenDetails: (Map<String, Object> arguments) async {
            captured = arguments;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(reportBucketKey(ReportDimension.group, 0)));
    await tester.pump();
    expect(captured, isNotNull);
    expect(captured!['emptyDimension'], 'group');
    expect(captured!.containsKey('groupId'), isFalse);
  });

  testWidgets('本月小结读取/保存，多账本对比独立加载', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final loader = _FakeLoader();
    String? savedKey;
    String? savedValue;
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: loader,
          prefsSource: _FakePrefs(const ReportPreferences()),
          noteLoader: (String key) async => '本月小结',
          noteSaver: (String key, String value) async {
            savedKey = key;
            savedValue = value;
          },
          booksLoader: () async => <BookDto>[
            BookDto(
              id: 2,
              name: '第二本',
              currencyId: 0,
              currencyCode: 'CNY',
              monthStart: 1,
              icon: '',
              isCurrent: false,
              displayCurrencyCode: 'CNY',
              displayCurrencySymbol: '¥',
              displayCurrencyDecimals: 2,
              currencyAudit: 0,
              legacyAuditReadOnly: false,
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('本月小结'), findsWidgets);
    await tester.enterText(find.byType(TextField).last, '新的总结');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(savedKey, contains('report_month_note:1:'));
    expect(savedValue, '新的总结');

    final before = loader.chartCalls.length;
    await tester.tap(find.text('选择账本'));
    await tester.pumpAndSettle();
    expect(find.text('第二本'), findsOneWidget);
    await tester.tap(find.text('第二本'));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('第二本'), findsOneWidget);
    expect(loader.chartCalls.length, before + 1);
  });

  BookDto book(
    int id,
    String name, {
    required int currencyId,
    required String currencyCode,
    required String displayCode,
    required String displaySymbol,
    required int displayDecimals,
    int currencyAudit = 0,
    bool legacyAuditReadOnly = false,
  }) => BookDto(
    id: id,
    name: name,
    currencyId: currencyId,
    currencyCode: currencyCode,
    monthStart: 1,
    icon: '',
    isCurrent: false,
    displayCurrencyCode: displayCode,
    displayCurrencySymbol: displaySymbol,
    displayCurrencyDecimals: displayDecimals,
    currencyAudit: currencyAudit,
    legacyAuditReadOnly: legacyAuditReadOnly,
  );

  Future<void> selectCompareBooks(
    WidgetTester tester,
    List<BookDto> books,
    List<String> names,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: _FakeLoader(),
          prefsSource: _FakePrefs(const ReportPreferences()),
          booksLoader: () async => books,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择账本'));
    await tester.pumpAndSettle();
    // 选择器不再显示币种单位/代码。
    expect(find.textContaining('¥ CNY'), findsNothing);
    expect(find.textContaining('JP¥ JPY'), findsNothing);
    for (final name in names) {
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
  }

  testWidgets('多账本对比同币种：仅账本名+纯数字，无混合提示、无 · code/单位', (tester) async {
    final books = <BookDto>[
      book(
        2,
        '第二本',
        currencyId: 0,
        currencyCode: 'CNY',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
      ),
      book(
        3,
        '第三本',
        currencyId: 0,
        currencyCode: 'CNY',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
      ),
    ];
    await selectCompareBooks(tester, books, <String>['第二本', '第三本']);
    expect(find.text('第二本'), findsOneWidget);
    expect(find.text('第三本'), findsOneWidget);
    expect(find.textContaining(' · '), findsNothing);
    expect(find.textContaining('¥ CNY'), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);
    expect(find.text('1.80'), findsWidgets);
    expect(find.text('9.99'), findsWidgets);
    expect(
      find.text(const RstarStringsZh().reportCompareMixedCurrencyNotice),
      findsNothing,
    );
  });

  testWidgets('多账本对比 CNY↔JPY：有效显示币种不同显示混合提示，0 位无小数', (tester) async {
    final books = <BookDto>[
      book(
        2,
        '人民币账本',
        currencyId: 0,
        currencyCode: 'CNY',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
      ),
      book(
        3,
        '日元账本',
        currencyId: 3,
        currencyCode: 'JPY',
        displayCode: 'JPY',
        displaySymbol: 'JP¥',
        displayDecimals: 0,
      ),
    ];
    await selectCompareBooks(tester, books, <String>['人民币账本', '日元账本']);
    expect(
      find.text(const RstarStringsZh().reportCompareMixedCurrencyNotice),
      findsOneWidget,
    );
    expect(find.textContaining('JPY'), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);
    expect(find.textContaining('JP¥'), findsNothing);
    // 180 分：CNY 1.80 / JPY 124? 实际 180 分按 0 位 half-up 为 2；999 分 -> 10。
    expect(find.text('1.80'), findsWidgets);
    expect(find.text('2'), findsWidgets);
    expect(find.text('9.99'), findsWidgets);
    expect(find.text('10'), findsWidgets);
  });

  testWidgets('多账本对比旧 audit=1 USD（有效 CNY）+ 普通 CNY：同 key 不显示混合提示', (
    tester,
  ) async {
    final books = <BookDto>[
      book(
        2,
        '旧账本',
        currencyId: 1,
        currencyCode: 'USD',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
        currencyAudit: 1,
        legacyAuditReadOnly: true,
      ),
      book(
        3,
        '人民币账本',
        currencyId: 0,
        currencyCode: 'CNY',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
      ),
    ];
    await selectCompareBooks(tester, books, <String>['旧账本', '人民币账本']);
    expect(
      find.text(const RstarStringsZh().reportCompareMixedCurrencyNotice),
      findsNothing,
    );
    expect(find.textContaining('USD'), findsNothing);
    expect(find.textContaining(r'$'), findsNothing);
    expect(find.textContaining('¥ CNY'), findsNothing);
    expect(find.text('1.80'), findsWidgets);
    expect(find.text('9.99'), findsWidgets);
  });

  testWidgets('多账本对比旧 audit=1 USD（有效 CNY）+ 普通 USD：key 不同显示混合提示', (
    tester,
  ) async {
    final books = <BookDto>[
      book(
        2,
        '旧账本',
        currencyId: 1,
        currencyCode: 'USD',
        displayCode: 'CNY',
        displaySymbol: '¥',
        displayDecimals: 2,
        currencyAudit: 1,
        legacyAuditReadOnly: true,
      ),
      book(
        3,
        '美元账本',
        currencyId: 1,
        currencyCode: 'USD',
        displayCode: 'USD',
        displaySymbol: r'$',
        displayDecimals: 2,
      ),
    ];
    await selectCompareBooks(tester, books, <String>['旧账本', '美元账本']);
    expect(
      find.text(const RstarStringsZh().reportCompareMixedCurrencyNotice),
      findsOneWidget,
    );
    expect(find.textContaining('USD'), findsNothing);
    expect(find.textContaining(r'$'), findsNothing);
    // 每行只显示账本名 + 纯数字。
    expect(find.text('旧账本'), findsOneWidget);
    expect(find.text('美元账本'), findsOneWidget);
    expect(find.text('1.80'), findsWidgets);
    expect(find.text('9.99'), findsWidgets);
  });

  testWidgets('0 位趋势图：轴刻度为整数纯数字，柱/线 tooltip 按 scope decimals 输出', (
    tester,
  ) async {
    const jpy = CurrencyInfo(id: 3, code: 'JPY', symbol: 'JP¥', decimals: 0);
    final points = <TrendPoint>[
      const TrendPoint(
        window: TimeWindow(1000, 2000),
        expenseCents: 12350,
        incomeCents: 0,
      ),
      const TrendPoint(
        window: TimeWindow(2000, 3000),
        expenseCents: 2000000,
        incomeCents: 0,
      ),
    ];
    Future<void> pumpChart(TrendChart chart) async {
      await tester.pumpWidget(
        CurrencyScope(
          currency: jpy,
          legacyAuditReadOnly: false,
          child: MaterialApp(
            locale: const Locale('zh'),
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            theme: buildLightTheme(),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 240,
                child: ReportTrendChart(
                  points: points,
                  metric: TrendMetric.expense,
                  chart: chart,
                  labelOf: (int index) => 'M${index + 1}',
                  onPointTap: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // 柱图：tooltip 走 scope currency，12350 分按 0 位 half-up 显示 124。
    await pumpChart(TrendChart.bar);
    final bar = tester.widget<BarChart>(find.byType(BarChart));
    final barTip = bar.data.barTouchData.touchTooltipData.getTooltipItem(
      bar.data.barGroups.first,
      0,
      bar.data.barGroups.first.barRods.first,
      0,
    );
    expect(barTip!.text, '124');
    expect(barTip.text, isNot(contains('.00')));
    final barAxis = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? '')
        .toList();
    expect(barAxis.where((t) => t.contains('¥') || t.contains('JPY')), isEmpty);

    // 折线图：tooltip 同样按 scope currency 输出纯数字。
    await pumpChart(TrendChart.line);
    final line = tester.widget<LineChart>(find.byType(LineChart));
    final bars = line.data.lineBarsData.first;
    final spots = <LineBarSpot>[LineBarSpot(bars, 0, const FlSpot(0, 12350))];
    final lineTip = line.data.lineTouchData.touchTooltipData
        .getTooltipItems(spots)
        .single;
    expect(lineTip!.text, '124');
    expect(lineTip.text, isNot(contains('.00')));
    // 轴刻度为纯数值（含「万」数值缩量），不带币种符号/代码。
    await pumpChart(TrendChart.bar);
    final axisBar = tester.widget<BarChart>(find.byType(BarChart));
    final side = axisBar.data.titlesData.leftTitles.sideTitles;
    final meta = TitleMeta(
      min: 0,
      max: 100,
      parentAxisSize: 100,
      axisPosition: 0,
      appliedInterval: 1,
      sideTitles: side,
      formattedValue: '',
      axisSide: AxisSide.left,
      rotationQuarterTurns: 0,
    );
    final small = side.getTitlesWidget(12350, meta);
    expect(_titleText(small), '124');
    final big = side.getTitlesWidget(2000000, meta);
    expect(_titleText(big), '2.0万');
  });
}

String? _titleText(Widget widget) {
  return switch (widget) {
    Text() => widget.data,
    Padding() => _titleText(widget.child!),
    Align() => _titleText(widget.child!),
    FittedBox() => _titleText(widget.child!),
    SideTitleWidget() => _titleText(widget.child),
    _ => null,
  };
}
