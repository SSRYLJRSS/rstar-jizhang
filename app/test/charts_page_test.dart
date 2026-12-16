// UI-08 widget 回归：顶栏几何、年模式隐藏预算/每日、全部隐藏入口、钻取参数。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/design/theme.dart';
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
  int shopId = 0,
  String shopName = '',
  List<int> tagIds = const <int>[],
  List<int> memberIds = const <int>[],
  bool includeInBudget = true,
}) {
  return DetailDto(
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
    tagIds: Int64List.fromList(tagIds),
    memberIds: Int64List.fromList(memberIds),
    hasMemberSplit: false,
    shopId: shopId,
    shopName: shopName,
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
          shopId: 1,
          shopName: '小店',
          tagIds: <int>[1, 2],
          memberIds: <int>[1],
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

  testWidgets('多账本对比旧非 RMB 目标按有效显示币种显示 ¥ CNY 且不出现美元符号与 USD', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const legacyBook = BookDto(
      id: 2,
      name: '旧账本',
      currencyId: 1,
      currencyCode: 'USD',
      monthStart: 1,
      icon: '',
      isCurrent: false,
      displayCurrencyCode: 'CNY',
      displayCurrencySymbol: '¥',
      displayCurrencyDecimals: 2,
      currencyAudit: 1,
      legacyAuditReadOnly: true,
    );
    await tester.pumpWidget(
      _host(
        ChartsPage(
          embedded: true,
          loader: _FakeLoader(),
          prefsSource: _FakePrefs(const ReportPreferences()),
          booksLoader: () async => <BookDto>[legacyBook],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('选择账本'));
    await tester.pumpAndSettle();
    expect(find.text('¥ CNY'), findsOneWidget);
    expect(find.textContaining('USD'), findsNothing);

    await tester.tap(find.text('旧账本'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.textContaining('旧账本 · CNY'), findsOneWidget);
    expect(find.text('1.80 ¥ CNY'), findsOneWidget);
    expect(find.text('9.99 ¥ CNY'), findsOneWidget);
    expect(find.textContaining(r'$'), findsNothing);
    expect(find.textContaining('USD'), findsNothing);
  });
}
