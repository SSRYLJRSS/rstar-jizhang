// 报表布局回归（Item 92）：筛选胶囊、坐标轴、图例、底部安全区与窄屏/大字号。
//
// 只验证视觉布局：任何金额/期间口径都不在这里断言；假数据仅用于撑出真实布局。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/charts/report_charts.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const RstarStrings _zh = RstarStringsZh();
const RstarStrings _en = RstarStringsEn();

DetailDto _detail({
  required int id,
  required int detailType,
  required int amountCents,
  required int groupId,
  required String categoryName,
  required int accountId,
  required String accountName,
  required String sign,
}) {
  return DetailDto(
    bookId: 1,
    budgetExclude: false,
    comboGroupId: 0,
    id: id,
    detailType: detailType,
    timeMs: DateTime.now().millisecondsSinceEpoch,
    amountCents: amountCents,
    sign: sign,
    categoryName: categoryName,
    accountName: accountName,
    remark: '',
    groupId: groupId,
    categoryId: groupId,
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
    includeInBudget: true,
    countsInRegularStats: true,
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

class _LayoutLoader implements ReportDataLoader {
  _LayoutLoader({this.withBudget = false});

  final bool withBudget;
  final List<int> trendWindowCounts = <int>[];

  static int _monthOf(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).month;

  int expenseOf(int ms) => 100000 + _monthOf(ms) * 92345;
  int incomeOf(int ms) => 20000 + _monthOf(ms) * 31234;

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
  }) async => ChartDto(
    expenseCents: expenseOf(startMs),
    incomeCents: incomeOf(startMs),
    transferCents: 0,
    categories: const <ChartCategoryDto>[],
    trend: Int64List(0),
    trendUnit: 1,
  );

  @override
  Future<MonthDetailDto> loadMonth({
    required int bookId,
    required int startMs,
    required int endMs,
    required int year,
    required int month,
    required int utcOffsetMs,
  }) async => MonthDetailDto(
    year: year,
    month: month,
    monthStartMs: startMs,
    monthEndMs: endMs,
    expenseCents: 64875,
    incomeCents: 1675,
    transferCents: 0,
    days: <DayGroupDto>[
      DayGroupDto(
        year: year,
        month: month,
        day: 1,
        weekdayIndex: 0,
        expenseCents: 64875,
        incomeCents: 0,
        rows: <DetailDto>[
          _detail(
            id: 1,
            detailType: 0,
            amountCents: 64875,
            groupId: 1,
            categoryName: '餐饮',
            accountId: 1,
            accountName: '现金',
            sign: '-',
          ),
        ],
      ),
      DayGroupDto(
        year: year,
        month: month,
        day: 15,
        weekdayIndex: 0,
        expenseCents: 0,
        incomeCents: 1675,
        rows: <DetailDto>[
          _detail(
            id: 2,
            detailType: 1,
            amountCents: 1675,
            groupId: 2,
            categoryName: '工资',
            accountId: 1,
            accountName: '现金',
            sign: '+',
          ),
        ],
      ),
    ],
  );

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async {
    trendWindowCounts.add(windows.length);
    return <int>[for (final window in windows) expenseOf(window.startMs)];
  }

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) async => withBudget
      ? const BudgetsPageDto(
          month: '2026-12',
          rows: <BudgetRowDto>[],
          totalLimitCents: 500000,
          monthSpentCents: 64875,
          hasTotalBudget: true,
          groups: <CategoryGroupDto>[],
          categories: <CategoryDto>[],
        )
      : const BudgetsPageDto(
          month: '2026-12',
          rows: <BudgetRowDto>[],
          totalLimitCents: 0,
          monthSpentCents: 0,
          hasTotalBudget: false,
          groups: <CategoryGroupDto>[],
          categories: <CategoryDto>[],
        );

  @override
  Future<AccountsPageDto> loadAccounts({required int bookId}) async =>
      const AccountsPageDto(
        accounts: <AccountRowDto>[
          AccountRowDto(
            id: 1,
            name: '现金',
            kind: 0,
            balanceCents: 987654321,
            limitCents: 0,
            maxLimitCents: 0,
            cardNum: '',
            icon: '',
            expireDateMs: 0,
            sharedLimitGroup: '',
            billingDayMode: 0,
            includeInNet: true,
            billingDate: 0,
            repayDate: 0,
            repayDayType: 0,
            hideType: 0,
            sort: 0,
            currencyId: 0,
            checked: false,
          ),
        ],
        netTotalCents: 987654321,
      );

  @override
  Future<ReportDictionaries> loadDictionaries({required int bookId}) async =>
      const ReportDictionaries();
}

class _LayoutPrefs implements ReportPreferencesSource {
  _LayoutPrefs();

  ReportPreferences prefs = const ReportPreferences();

  @override
  Future<ReportPreferences> load() async => prefs;

  @override
  Future<void> save(ReportPreferences next) async {
    prefs = next;
  }
}

Widget _host(
  Widget home, {
  Locale locale = const Locale('zh'),
  double textScale = 1,
  Brightness brightness = Brightness.light,
}) {
  return CurrencyScope(
    currency: CurrencyInfo.cny,
    legacyAuditReadOnly: false,
    child: MaterialApp(
      locale: locale,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      theme: brightness == Brightness.dark
          ? buildDarkTheme()
          : buildLightTheme(),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child ?? const SizedBox.shrink(),
      ),
      home: home,
    ),
  );
}

void _setView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _page(_LayoutLoader loader, _LayoutPrefs prefs) => Scaffold(
  body: ChartsPage(embedded: true, loader: loader, prefsSource: prefs),
);

Finder _trendCard() => find.ancestor(
  of: find.byKey(reportTrendPointKey(0)),
  matching: find.byType(AppCard),
);

bool _overlapsAny(Rect rect, List<Rect> others) =>
    others.any((other) => rect.overlaps(other));

Future<void> _scrollThrough(WidgetTester tester, {String? reason}) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull, reason: reason);
  final states = <ScrollableState>[
    for (final element in find.byType(Scrollable).evaluate())
      if (element is StatefulElement &&
          element.state is ScrollableState &&
          (element.state as ScrollableState).position.axisDirection ==
              AxisDirection.down)
        element.state as ScrollableState,
  ];
  for (final state in states) {
    final position = state.position;
    if (!position.hasContentDimensions) continue;
    final max = position.maxScrollExtent;
    if (!max.isFinite || max <= 0) continue;
    final step = position.viewportDimension * 0.8;
    for (var offset = 0.0; offset < max; offset += step) {
      position.jumpTo(offset.clamp(0.0, max));
      await tester.pump();
      expect(
        tester.takeException(),
        isNull,
        reason: '${reason ?? ''} 滚动到 $offset/$max 时溢出',
      );
    }
    position.jumpTo(max);
    await tester.pump();
    expect(tester.takeException(), isNull, reason: reason);
  }
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), _zh),
    (const Locale('en'), _en),
  ]) {
    testWidgets('趋势筛选胶囊不重叠且全部可点（${locale.languageCode}，320 宽，2.0x）', (
      WidgetTester tester,
    ) async {
      _setView(tester, const Size(320, 2800));
      final loader = _LayoutLoader();
      final prefs = _LayoutPrefs();
      await tester.pumpWidget(
        _host(_page(loader, prefs), locale: locale, textScale: 2.0),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final card = _trendCard();
      expect(card, findsOneWidget);
      final cardRect = tester.getRect(card);
      final labels = <String>[
        strings.kindExpense,
        strings.kindIncome,
        strings.summaryBalance,
        strings.reportMonths6Short,
        strings.reportMonths12Short,
      ];
      final chipRects = <String, Rect>{};
      for (final label in labels) {
        final text = find.descendant(of: card, matching: find.text(label));
        expect(text, findsOneWidget, reason: label);
        final ink = find
            .ancestor(of: text, matching: find.byType(InkWell))
            .first;
        final rect = tester.getRect(ink);
        expect(rect.width, greaterThanOrEqualTo(48), reason: label);
        expect(rect.height, greaterThanOrEqualTo(48), reason: label);
        // 胶囊按文案收窄，不被 Wrap 的父宽拉成整行。
        expect(
          rect.width,
          lessThan(cardRect.width * 0.85),
          reason: '$label 宽度未按内容收缩',
        );
        expect(
          rect.left,
          greaterThanOrEqualTo(cardRect.left),
          reason: '$label 左侧被裁切',
        );
        expect(
          rect.right,
          lessThanOrEqualTo(cardRect.right),
          reason: '$label 右侧被裁切',
        );
        final others = chipRects.values.toList();
        expect(_overlapsAny(rect, others), isFalse, reason: '$label 与其它胶囊重叠');
        chipRects[label] = rect;
      }
      // 中文短文案（支出/收入）在窄屏 2.0x 下仍应同排，而不是逐个占满整行。
      if (locale.languageCode == 'zh') {
        expect(
          (chipRects[strings.kindExpense]!.top -
                  chipRects[strings.kindIncome]!.top)
              .abs(),
          lessThan(0.5),
          reason: '支出/收入未排在同一行',
        );
      }

      // 选中态与选择逻辑都可用：近12个月 → 重新拉 12 个窗口；收入 → 指标切换。
      await tester.tap(
        find.descendant(
          of: card,
          matching: find.text(strings.reportMonths12Short),
        ),
      );
      await tester.pumpAndSettle();
      expect(prefs.prefs.trendMonths, 12);
      expect(loader.trendWindowCounts.last, 12);
      expect(tester.takeException(), isNull);

      final refreshed = _trendCard();
      final refreshedCardRect = tester.getRect(refreshed);
      final selected12 = find.descendant(
        of: refreshed,
        matching: find.text(strings.reportMonths12Short),
      );
      final selectedInk = find
          .ancestor(of: selected12, matching: find.byType(InkWell))
          .first;
      final selectedRect = tester.getRect(selectedInk);
      expect(selectedInk, findsOneWidget);
      expect(selectedRect.left, greaterThanOrEqualTo(refreshedCardRect.left));
      expect(selectedRect.right, lessThanOrEqualTo(refreshedCardRect.right));
      // 12 个逐月入口全部生成，末项可点也完整显示。
      expect(find.byKey(reportTrendPointKey(11)), findsOneWidget);
      final lastRect = tester.getRect(find.byKey(reportTrendPointKey(11)));
      expect(lastRect.left, greaterThanOrEqualTo(refreshedCardRect.left));
      expect(lastRect.right, lessThanOrEqualTo(refreshedCardRect.right));

      await tester.tap(
        find.descendant(of: refreshed, matching: find.text(strings.kindIncome)),
      );
      await tester.pumpAndSettle();
      expect(prefs.prefs.trendMetric, TrendMetric.income);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), _zh),
    (const Locale('en'), _en),
  ]) {
    testWidgets('逐月图例数值完整、月份不重复（${locale.languageCode}，320 宽）', (
      WidgetTester tester,
    ) async {
      _setView(tester, const Size(320, 2800));
      final loader = _LayoutLoader();
      final prefs = _LayoutPrefs();
      await tester.pumpWidget(_host(_page(loader, prefs), locale: locale));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final card = _trendCard();
      final cardRect = tester.getRect(card);
      final windows = CalendarWindows.lastBillingMonths(
        CalendarWindows.billingMonthAt(
          DateTime.now().millisecondsSinceEpoch,
          1,
        ),
        6,
        1,
      );
      expect(find.byKey(reportTrendPointKey(5)), findsOneWidget);
      for (var i = 0; i < windows.length; i++) {
        final cell = find.byKey(reportTrendPointKey(i));
        final cellRect = tester.getRect(cell);
        expect(cellRect.left, greaterThanOrEqualTo(cardRect.left));
        expect(cellRect.right, lessThanOrEqualTo(cardRect.right));
        expect(cellRect.top, greaterThanOrEqualTo(cardRect.top));
        expect(cellRect.bottom, lessThanOrEqualTo(cardRect.bottom));

        final month = windows[i].startLocal.month;
        final monthLabel = strings.reportMonthOnly(month);
        // 同一张趋势卡里每个月只出现一次（横轴不再重复画月份）。
        expect(
          find.descendant(of: card, matching: find.text(monthLabel)),
          findsOneWidget,
          reason: '$monthLabel 在趋势卡里重复出现',
        );

        final amount = moneyTextOf(
          loader.expenseOf(windows[i].startMs),
          kind: MoneyKind.expense,
          signed: true,
        );
        final amountFinder = find.descendant(
          of: cell,
          matching: find.text(amount),
        );
        expect(amountFinder, findsOneWidget, reason: amount);
        final amountText = tester.widget<Text>(amountFinder);
        expect(amountText.overflow, isNot(TextOverflow.ellipsis));
        final amountRect = tester.getRect(amountFinder);
        expect(amountRect.left, greaterThanOrEqualTo(cellRect.left - 0.01));
        expect(amountRect.right, lessThanOrEqualTo(cellRect.right + 0.01));
        expect(amountRect.top, greaterThanOrEqualTo(cellRect.top - 0.01));
        expect(amountRect.bottom, lessThanOrEqualTo(cellRect.bottom + 0.01));
      }
    });
  }

  testWidgets('收支对比横轴月份自动抽稀、不重叠不裁切（320 宽，2.0x，12 个月）', (
    WidgetTester tester,
  ) async {
    _setView(tester, const Size(320, 400));
    TrendPoint point(int index) {
      final start = DateTime(2026, index + 1);
      return TrendPoint(
        window: TimeWindow(
          start.millisecondsSinceEpoch,
          DateTime(2026, index + 2).millisecondsSinceEpoch,
        ),
        expenseCents: 100000 + index * 45000,
        incomeCents: 50000 + index * 21000,
      );
    }

    await tester.pumpWidget(
      _host(
        Center(
          child: SizedBox(
            width: 288,
            child: ReportCompareChart(
              points: <TrendPoint>[for (var i = 0; i < 12; i++) point(i)],
              labelOf: (int index) => '${index + 1}月',
            ),
          ),
        ),
        textScale: 2.0,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final chartRect = tester.getRect(find.byType(ReportCompareChart));
    final bottomLabels = <String, Rect>{};
    for (final element
        in find
            .descendant(
              of: find.byType(ReportCompareChart),
              matching: find.byType(Text),
            )
            .evaluate()) {
      final text = element.widget as Text;
      final data = text.data ?? '';
      if (!data.endsWith('月')) continue;
      final rect = tester.getRect(find.byWidget(element.widget));
      expect(bottomLabels.containsKey(data), isFalse, reason: '横轴标签重复：$data');
      bottomLabels[data] = rect;
      expect(
        rect.left,
        greaterThanOrEqualTo(chartRect.left - 0.01),
        reason: '$data 左侧被裁切',
      );
      expect(
        rect.right,
        lessThanOrEqualTo(chartRect.right + 0.01),
        reason: '$data 右侧被裁切',
      );
      expect(
        rect.bottom,
        lessThanOrEqualTo(chartRect.bottom + 0.01),
        reason: '$data 底部被裁切',
      );
    }
    expect(bottomLabels, isNotEmpty);
    expect(bottomLabels.containsKey('1月'), isTrue);
    expect(bottomLabels.containsKey('12月'), isTrue);
    expect(bottomLabels.length, lessThan(12));
    final entries = bottomLabels.entries.toList();
    for (var i = 0; i < entries.length; i++) {
      for (var j = i + 1; j < entries.length; j++) {
        expect(
          entries[i].value.overlaps(entries[j].value),
          isFalse,
          reason: '${entries[i].key} 与 ${entries[j].key} 重叠',
        );
      }
    }
  });

  testWidgets('趋势图横轴自带标签时同样抽稀且贴边不裁切（360 宽）', (WidgetTester tester) async {
    _setView(tester, const Size(360, 400));
    final points = <TrendPoint>[
      for (var i = 0; i < 12; i++)
        TrendPoint(
          window: TimeWindow(1000 + i, 2000 + i),
          expenseCents: 100000 + i * 31000,
          incomeCents: 50000 + i * 9000,
        ),
    ];
    await tester.pumpWidget(
      _host(
        Center(
          child: SizedBox(
            width: 328,
            child: ReportTrendChart(
              points: points,
              metric: TrendMetric.expense,
              chart: TrendChart.line,
              labelOf: (int index) => '${index + 1}月',
              onPointTap: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final chartRect = tester.getRect(find.byType(ReportTrendChart));
    final rects = <Rect>[];
    for (final element
        in find
            .descendant(
              of: find.byType(ReportTrendChart),
              matching: find.byType(Text),
            )
            .evaluate()) {
      final data = (element.widget as Text).data ?? '';
      if (!data.endsWith('月')) continue;
      final rect = tester.getRect(find.byWidget(element.widget));
      expect(rect.left, greaterThanOrEqualTo(chartRect.left - 0.01));
      expect(rect.right, lessThanOrEqualTo(chartRect.right + 0.01));
      expect(rect.bottom, lessThanOrEqualTo(chartRect.bottom + 0.01));
      expect(_overlapsAny(rect, rects), isFalse, reason: '$data 重叠');
      rects.add(rect);
    }
    expect(rects.length, greaterThanOrEqualTo(2));
    expect(rects.length, lessThan(12));
  });

  testWidgets('底部导航栏不遮挡最后一张卡；独立路由保留系统底部安全区', (WidgetTester tester) async {
    _setView(tester, const Size(360, 640));
    final loader = _LayoutLoader();
    final prefs = _LayoutPrefs();
    await tester.pumpWidget(
      _host(
        Scaffold(
          body: ChartsPage(embedded: true, loader: loader, prefsSource: prefs),
          bottomNavigationBar: NavigationBar(
            selectedIndex: 1,
            destinations: <NavigationDestination>[
              NavigationDestination(
                icon: const Icon(Icons.home_outlined),
                label: _zh.tabHome,
              ),
              NavigationDestination(
                icon: const Icon(Icons.pie_chart_outline),
                label: _zh.tabReport,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byType(ListView);
    final listWidget = tester.widget<ListView>(list);
    expect(listWidget.padding!.resolve(TextDirection.ltr).bottom, Tokens.s32);
    await tester.drag(list, const Offset(0, -8000));
    await tester.pumpAndSettle();
    final navTop = tester.getRect(find.byType(NavigationBar)).top;
    final lastCard = find.ancestor(
      of: find.text(_zh.reportAssetTitle),
      matching: find.byType(AppCard),
    );
    expect(lastCard, findsOneWidget);
    expect(
      tester.getRect(lastCard).bottom,
      lessThanOrEqualTo(navTop),
      reason: '最后内容被底部导航栏遮挡',
    );
    // 列表末尾的留白把最后一张卡与导航栏隔开。
    expect(
      navTop - tester.getRect(lastCard).bottom,
      greaterThanOrEqualTo(Tokens.s16),
    );
    expect(tester.takeException(), isNull);

    // 独立路由（无底部导航）+ 系统手势条：底部内边距叠加安全区高度。
    await tester.pumpWidget(
      _host(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 640),
            padding: EdgeInsets.only(bottom: 24),
          ),
          child: Scaffold(
            body: ChartsPage(
              embedded: true,
              loader: _LayoutLoader(),
              prefsSource: _LayoutPrefs(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final standaloneList = tester.widget<ListView>(find.byType(ListView));
    expect(
      standaloneList.padding!.resolve(TextDirection.ltr).bottom,
      Tokens.s32 + 24,
    );
    expect(tester.takeException(), isNull);
  });

  for (final (locale, strings) in <(Locale, RstarStrings)>[
    (const Locale('zh'), _zh),
    (const Locale('en'), _en),
  ]) {
    for (final size in <Size>[const Size(320, 640), const Size(360, 800)]) {
      testWidgets('报表页 ${size.width.toInt()} 宽 2.0x 英文/中文滚动无 overflow'
          '（${locale.languageCode}）', (WidgetTester tester) async {
        _setView(tester, size);
        final loader = _LayoutLoader(withBudget: size.width == 360);
        final prefs = _LayoutPrefs();
        await tester.pumpWidget(
          _host(
            Scaffold(
              body: ChartsPage(
                embedded: true,
                loader: loader,
                prefsSource: prefs,
              ),
            ),
            locale: locale,
            textScale: 2.0,
            brightness: size.width == 320 ? Brightness.dark : Brightness.light,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await _scrollThrough(tester, reason: strings.tabReport);
        // 切到近 12 个月再扫一遍（12 个逐月入口是最宽的图例形态）。
        final scrollables = find.byType(Scrollable);
        tester.state<ScrollableState>(scrollables.first).position.jumpTo(0);
        await tester.pumpAndSettle();
        final month12 = find.text(strings.reportMonths12Short);
        await tester.scrollUntilVisible(
          month12,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(month12, findsOneWidget);
        await tester.tap(month12);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await _scrollThrough(tester, reason: '12 个月');
      });
    }
  }
}
