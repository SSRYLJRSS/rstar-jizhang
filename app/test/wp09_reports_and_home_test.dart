// WP-09 回归：UX-01 报表缓存失效 + UI-05/UX-19a 商家统计口径与排行 + UX-03 首页截断日合计。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/db.dart';
import 'package:rstar_flutter/src/design/components/day_group_card.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/rust/frb_generated.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';

const zh = RstarStringsZh();

DetailDto _detail({
  required int id,
  int detailType = 0,
  int amountCents = 0,
  int refundCents = 0,
  String categoryName = '餐饮',
  bool countsInRegularStats = true,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: DateTime(2026, 12, 10, 12, 0).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: detailType == 1 ? '+' : (detailType == 0 ? '-' : ''),
  categoryName: categoryName,
  accountName: '现金',
  remark: '',
  groupId: 1,
  categoryId: 2,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: refundCents,
  feeCents: 0,
  includeInBudget: countsInRegularStats,
  countsInRegularStats: countsInRegularStats,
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

AppInfo _appInfo() => const AppInfo(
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

class _FakeReportLoader implements ReportDataLoader {
  _FakeReportLoader({
    required this.expenseCents,
    required this.incomeCents,
    this.rows = const <DetailDto>[],
  });

  int expenseCents;
  int incomeCents;
  List<DetailDto> rows;
  int chartCalls = 0;

  @override
  Future<AppInfo> ensureInfo() async => _appInfo();

  @override
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) async {
    chartCalls++;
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
  }) async => MonthDetailDto(
    year: year,
    month: month,
    monthStartMs: startMs,
    monthEndMs: endMs,
    expenseCents: expenseCents,
    incomeCents: incomeCents,
    transferCents: 0,
    days: <DayGroupDto>[
      DayGroupDto(
        year: year,
        month: month,
        day: 10,
        weekdayIndex: 0,
        expenseCents: expenseCents,
        incomeCents: incomeCents,
        rows: rows,
      ),
    ],
  );

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async => <int>[for (final _ in windows) expenseCents];

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) async => const BudgetsPageDto(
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
      const AccountsPageDto(accounts: <AccountRowDto>[], netTotalCents: 0);

  @override
  Future<ReportDictionaries> loadDictionaries({required int bookId}) async =>
      const ReportDictionaries();
}

class _MemoryPrefsSource implements ReportPreferencesSource {
  const _MemoryPrefsSource();

  @override
  Future<ReportPreferences> load() async => const ReportPreferences();

  @override
  Future<void> save(ReportPreferences prefs) async {}
}

class _ShellMockApi implements RustLibApi {
  final Map<String, String> configs = <String, String>{};
  int expenseCents = 1000;
  int incomeCents = 5000;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #crateApiOpenDb:
        return Future<AppInfo>.value(_appInfo());
      case #crateApiGetConfig:
        final key = invocation.namedArguments[#key] as String;
        return Future<String>.value(configs[key] ?? '');
      case #crateApiSetConfig:
        final key = invocation.namedArguments[#key] as String;
        final val = invocation.namedArguments[#value] as String;
        configs[key] = val;
        return Future<void>.value();
      case #crateApiListBooks:
        return Future<List<BookDto>>.value(const <BookDto>[]);
      case #crateApiListCurrencies:
        return Future<List<CurrencyDto>>.value(const <CurrencyDto>[]);
      case #crateApiListCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
      case #crateApiListAccountsFull:
        return Future<AccountsPageDto>.value(
          const AccountsPageDto(accounts: <AccountRowDto>[], netTotalCents: 0),
        );
      case #crateApiListRecycle:
        return Future<RecycleDto>.value(
          const RecycleDto(
            details: <RecycleRowDto>[],
            accounts: <RecycleRowDto>[],
            groups: <RecycleRowDto>[],
            categories: <RecycleRowDto>[],
            books: <RecycleRowDto>[],
            budgetGroups: <RecycleRowDto>[],
            budgets: <RecycleRowDto>[],
            cycles: <RecycleRowDto>[],
          ),
        );
      case #crateApiHomeSummaryWindow:
        return Future<HomeSummary>.value(
          HomeSummary(
            todayExpenseCents: expenseCents,
            todayIncomeCents: incomeCents,
            monthExpenseCents: expenseCents,
            monthIncomeCents: incomeCents,
            monthTransferCents: 0,
            monthStartMs: 0,
            monthEndMs: 1,
          ),
        );
      case #crateApiChartSummary:
      case #crateApiChartSummaryWindow:
        return Future<ChartDto>.value(
          ChartDto(
            expenseCents: expenseCents,
            incomeCents: incomeCents,
            transferCents: 0,
            categories: const <ChartCategoryDto>[],
            trend: Int64List(0),
            trendUnit: 1,
          ),
        );
      case #crateApiExpenseTrendWindows:
        final starts = invocation.namedArguments[#windowStarts] as Int64List;
        return Future<Int64List>.value(
          Int64List.fromList(<int>[for (final _ in starts) expenseCents]),
        );
      case #crateApiListGroups:
        return Future<List<CategoryGroupDto>>.value(const <CategoryGroupDto>[]);
      case #crateApiListAccounts:
        return Future<List<AccountDto>>.value(const <AccountDto>[]);
      case #crateApiDayGroupsWindow:
        return Future<MonthDetailDto>.value(
          MonthDetailDto(
            year: 2026,
            month: 12,
            monthStartMs: 0,
            monthEndMs: 1,
            expenseCents: expenseCents,
            incomeCents: incomeCents,
            transferCents: 0,
            days: const <DayGroupDto>[],
          ),
        );
      case #crateApiListBudgetsWindow:
        return Future<BudgetsPageDto>.value(
          const BudgetsPageDto(
            month: '2026-12',
            rows: <BudgetRowDto>[],
            totalLimitCents: 0,
            monthSpentCents: 0,
            hasTotalBudget: false,
            groups: <CategoryGroupDto>[],
            categories: <CategoryDto>[],
          ),
        );
      default:
        return Future<void>.value();
    }
  }
}

Widget _host(Widget child, {Map<String, WidgetBuilder>? routes}) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  routes: routes ?? const <String, WidgetBuilder>{},
  home: CurrencyScope(
    currency: CurrencyInfo.cny,
    legacyAuditReadOnly: false,
    currencies: const <int, CurrencyInfo>{0: CurrencyInfo.cny},
    catalogReady: true,
    catalogFailed: false,
    child: child,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.cxincx.rstar_flutter/platform');

  late Future<String> Function() origDirProvider;
  late Future<AppInfo> Function(String dir) origOpener;
  final mockApi = _ShellMockApi();

  setUpAll(() {
    RustLib.initMock(api: mockApi);
  });

  setUp(() {
    mockApi.configs.clear();
    mockApi.expenseCents = 1000;
    mockApi.incomeCents = 5000;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          platformChannel,
          (MethodCall call) async => null,
        );
    origDirProvider = replaceDirectoryProviderForTest(
      () async => '/synthetic/app/files',
    );
    origOpener = replaceOpenerForTest((String dir) => openDb(dir: dir));
    resetInflightForTest();
  });

  tearDown(() {
    replaceDirectoryProviderForTest(origDirProvider);
    replaceOpenerForTest(origOpener);
    resetInflightForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
  });

  group('UX-01 报表缓存失效', () {
    testWidgets('ChartsPage reload(invalidate: true) 清除 _chartCache 并更新同屏数字', (
      tester,
    ) async {
      final key = GlobalKey<ChartsPageState>();
      final loader = _FakeReportLoader(expenseCents: 1000, incomeCents: 5000);
      await tester.pumpWidget(
        _host(
          Scaffold(
            body: ChartsPage(
              key: key,
              embedded: true,
              loader: loader,
              prefsSource: const _MemoryPrefsSource(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('10.00'), findsWidgets);

      // 模拟后端记账后金额变更
      loader.expenseCents = 2500;
      await key.currentState!.reload(invalidate: false);
      await tester.pumpAndSettle();
      // 未失效缓存仍显示旧汇总 10.00
      expect(find.textContaining('10.00'), findsWidgets);

      // 传入 invalidate: true 后缓存失效，刷新为 25.00
      await key.currentState!.reload(invalidate: true);
      await tester.pumpAndSettle();
      expect(find.textContaining('25.00'), findsWidgets);
    });

    testWidgets('AppShell 切回报表 Tab 时失效缓存，同屏数字与后端一致', (tester) async {
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Future<void> pumpUntil(bool Function() ready) async {
        for (var i = 0; i < 100; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
          if (ready()) return;
        }
      }

      await tester.pumpWidget(_host(const AppShell(initialIndex: 2)));
      await pumpUntil(() => find.textContaining('10.00').evaluate().isNotEmpty);
      expect(find.textContaining('10.00'), findsWidgets);

      // 切到首页，模拟新记一笔后切回报表 Tab
      await tester.tap(find.byType(NavigationDestination).at(0));
      await tester.pump();
      mockApi.expenseCents = 3450;

      await tester.tap(find.byType(NavigationDestination).at(2));
      await pumpUntil(() => find.textContaining('34.50').evaluate().isNotEmpty);
      expect(find.textContaining('34.50'), findsWidgets);
    });
  });

  group('UI-05 / UX-19a 商家统计口径与排行', () {
    MonthDetailDto makeMonth(List<DetailDto> rows) => MonthDetailDto(
      year: 2026,
      month: 12,
      monthStartMs: 0,
      monthEndMs: 1,
      expenseCents: 0,
      incomeCents: 0,
      transferCents: 0,
      days: <DayGroupDto>[
        DayGroupDto(
          year: 2026,
          month: 12,
          day: 10,
          weekdayIndex: 0,
          expenseCents: 0,
          incomeCents: 0,
          rows: rows,
        ),
      ],
    );

    test('computeMerchantMetrics 过滤 countsInRegularStats 并扣收入/支出退款', () {
      final month = makeMonth(<DetailDto>[
        _detail(
          id: 1,
          detailType: 1,
          amountCents: 10000,
          refundCents: 2000,
          categoryName: '外卖',
        ),
        _detail(
          id: 2,
          detailType: 1,
          amountCents: 5000,
          refundCents: 0,
          categoryName: '堂食',
        ),
        // 不计常规统计（如不计收支/待报销/未付预记/系统/退款子行）
        _detail(
          id: 3,
          detailType: 1,
          amountCents: 99999,
          refundCents: 1000,
          categoryName: '忽略收入',
          countsInRegularStats: false,
        ),
        _detail(
          id: 4,
          detailType: 0,
          amountCents: 3000,
          refundCents: 500,
          categoryName: '食材',
        ),
        _detail(
          id: 5,
          detailType: 0,
          amountCents: 88888,
          categoryName: '忽略支出',
          countsInRegularStats: false,
        ),
      ]);

      final m = computeMerchantMetrics(month);
      expect(m.sales, 15000);
      expect(m.refunds, 2000);
      expect(m.netIncome, 13000);
      expect(m.orders, 2);
      expect(m.aov, 6500);
      expect(m.expenses, 2500); // 3000 - 500
      expect(m.net, 10500); // 13000 - 2500
    });

    test('computeMerchantIncomeRank 过滤非统计行、扣退款并过滤 <=0 分类', () {
      final month = makeMonth(<DetailDto>[
        _detail(
          id: 1,
          detailType: 1,
          amountCents: 8000,
          refundCents: 3000,
          categoryName: '外卖',
        ),
        _detail(
          id: 2,
          detailType: 1,
          amountCents: 7000,
          refundCents: 0,
          categoryName: '堂食',
        ),
        _detail(
          id: 3,
          detailType: 1,
          amountCents: 4000,
          refundCents: 4000,
          categoryName: '全额退',
        ),
        _detail(
          id: 4,
          detailType: 1,
          amountCents: 99999,
          categoryName: '不计入',
          countsInRegularStats: false,
        ),
      ]);

      final rank = computeMerchantIncomeRank(month);
      expect(rank.length, 2);
      expect(rank[0].name, '堂食');
      expect(rank[0].value, 7000);
      expect(rank[1].name, '外卖');
      expect(rank[1].value, 5000);
    });

    testWidgets('ChartsPage 商家预设渲染净收入与排行一致', (tester) async {
      mockApi.configs['ui_report_preset'] = 'merchant';
      final loader = _FakeReportLoader(
        expenseCents: 2500,
        incomeCents: 13000,
        rows: <DetailDto>[
          _detail(
            id: 1,
            detailType: 1,
            amountCents: 10000,
            refundCents: 2000,
            categoryName: '堂食',
          ),
          _detail(
            id: 2,
            detailType: 1,
            amountCents: 99999,
            categoryName: '不计统计收入',
            countsInRegularStats: false,
          ),
          _detail(
            id: 3,
            detailType: 0,
            amountCents: 3000,
            refundCents: 500,
            categoryName: '采购',
          ),
        ],
      );
      await tester.pumpWidget(
        _host(
          Scaffold(
            body: ChartsPage(
              embedded: true,
              loader: loader,
              prefsSource: const _MemoryPrefsSource(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 净收入 = 100.00 - 20.00 = 80.00；不含 999.99；净结余 = 80.00 - 25.00 = 55.00
      expect(find.textContaining('80.00'), findsWidgets);
      expect(find.textContaining('55.00'), findsWidgets);
      expect(find.text('不计统计收入'), findsNothing);
    });
  });

  group('UX-03 首页截断日沿用 Rust 全日合计并提示剩余笔数', () {
    testWidgets('截断日保留 Rust 全日合计并显示 homeDayMoreEntries，点击进 /list', (
      tester,
    ) async {
      mockApi.configs[kHomeRecentLimitKey] = '2';
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var openedList = false;
      final snapshot = HomeSnapshot(
        summary: HomeSummary(
          todayExpenseCents: 4500,
          todayIncomeCents: 8000,
          monthExpenseCents: 4500,
          monthIncomeCents: 8000,
          monthTransferCents: 0,
          monthStartMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
          monthEndMs: DateTime(2027, 1, 1).millisecondsSinceEpoch,
        ),
        month: MonthDetailDto(
          year: 2026,
          month: 12,
          monthStartMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
          monthEndMs: DateTime(2027, 1, 1).millisecondsSinceEpoch,
          expenseCents: 4500,
          incomeCents: 8000,
          transferCents: 0,
          days: <DayGroupDto>[
            DayGroupDto(
              year: 2026,
              month: 12,
              day: 10,
              weekdayIndex: 3,
              // Rust 全日合计刻意不同于前 2 条的朴素求和（前 2 条 = 支出 10.00 + 收入 20.00）
              expenseCents: 4500,
              incomeCents: 8000,
              rows: <DetailDto>[
                _detail(
                  id: 1,
                  detailType: 0,
                  amountCents: 1000,
                  categoryName: '早餐',
                ),
                _detail(
                  id: 2,
                  detailType: 1,
                  amountCents: 2000,
                  categoryName: '返现',
                ),
                _detail(
                  id: 3,
                  detailType: 0,
                  amountCents: 4000,
                  refundCents: 500,
                  categoryName: '午餐',
                ),
                _detail(
                  id: 4,
                  detailType: 1,
                  amountCents: 6000,
                  categoryName: '奖金',
                ),
                _detail(
                  id: 5,
                  detailType: 0,
                  amountCents: 9999,
                  countsInRegularStats: false,
                  categoryName: '忽略',
                ),
              ],
            ),
          ],
        ),
        budgets: const BudgetsPageDto(
          month: '2026-12',
          rows: <BudgetRowDto>[],
          totalLimitCents: 0,
          monthSpentCents: 0,
          hasTotalBudget: false,
          groups: <CategoryGroupDto>[],
          categories: <CategoryDto>[],
        ),
      );

      await tester.pumpWidget(
        _host(
          Scaffold(
            body: HomePage(
              bookId: 1,
              loadSnapshot: () async => snapshot,
              loadPrefs: () async => const HomePrefs(recentLimit: 2),
            ),
          ),
          routes: <String, WidgetBuilder>{
            '/list': (_) {
              openedList = true;
              return const Scaffold(body: Text('LIST_STUB'));
            },
          },
        ),
      );
      await tester.pumpAndSettle();

      final dayCard = tester.widget<DayGroupCard>(find.byType(DayGroupCard));
      expect(dayCard.expenseCents, 4500);
      expect(dayCard.incomeCents, 8000);
      expect(find.text(zh.homeDayMoreEntries(3)), findsOneWidget);

      await tester.tap(find.text(zh.homeDayMoreEntries(3)));
      await tester.pumpAndSettle();
      expect(openedList, isTrue);
    });

    testWidgets('未截断日不显示 homeDayMoreEntries 提示', (tester) async {
      mockApi.configs[kHomeRecentLimitKey] = '6';
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final snapshot = HomeSnapshot(
        summary: HomeSummary(
          todayExpenseCents: 1000,
          todayIncomeCents: 0,
          monthExpenseCents: 1000,
          monthIncomeCents: 0,
          monthTransferCents: 0,
          monthStartMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
          monthEndMs: DateTime(2027, 1, 1).millisecondsSinceEpoch,
        ),
        month: MonthDetailDto(
          year: 2026,
          month: 12,
          monthStartMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
          monthEndMs: DateTime(2027, 1, 1).millisecondsSinceEpoch,
          expenseCents: 1000,
          incomeCents: 0,
          transferCents: 0,
          days: <DayGroupDto>[
            DayGroupDto(
              year: 2026,
              month: 12,
              day: 10,
              weekdayIndex: 3,
              expenseCents: 1000,
              incomeCents: 0,
              rows: <DetailDto>[
                _detail(id: 1, detailType: 0, amountCents: 1000),
              ],
            ),
          ],
        ),
        budgets: const BudgetsPageDto(
          month: '2026-12',
          rows: <BudgetRowDto>[],
          totalLimitCents: 0,
          monthSpentCents: 0,
          hasTotalBudget: false,
          groups: <CategoryGroupDto>[],
          categories: <CategoryDto>[],
        ),
      );

      await tester.pumpWidget(
        _host(
          Scaffold(
            body: HomePage(bookId: 1, loadSnapshot: () async => snapshot),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('home-day-more-2026-12-10')),
        findsNothing,
      );
    });
  });
}
