// 3A-1 批 2a 页面级回归：首页 / 明细列表 / 搜索 / 高级筛选 / 日历的只读金额展示。
//
// 覆盖：页面文本树不出现符号单位且含 CurrencyPill、一卡/一汇总区最多一枚主币胶囊、
// 行级 row pill 与外币两行折算、批量摘要单枚胶囊、窄屏/大字号不溢出、语义。
// 全部使用合成数据，不触碰真实账单、数据库或原生库。

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/currency_amount_block.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/components/day_group_card.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/components/section_header.dart';
import 'package:rstar_flutter/src/design/components/stat_tile.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const CurrencyInfo _cny = CurrencyInfo.cny;
const CurrencyInfo _jpy = CurrencyInfo(
  id: 3,
  code: 'JPY',
  symbol: 'JP¥',
  decimals: 0,
);

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: 'synthetic',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

DetailDto _detail({
  required int id,
  int detailType = 0,
  String sign = '-',
  int amountCents = 1234,
  int timeMs = 1000,
  int currencyId = 0,
  int currencyAmountCents = 0,
  String categoryName = 'Food',
  String accountName = 'Cash',
}) => DetailDto(
  comboGroupId: 0,
  id: id,
  detailType: detailType,
  timeMs: timeMs,
  amountCents: amountCents,
  sign: sign,
  categoryName: categoryName,
  accountName: accountName,
  remark: '',
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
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

void _setView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _app(
  Widget home, {
  CurrencyInfo currency = _cny,
  Map<int, CurrencyInfo> currencies = const <int, CurrencyInfo>{},
  bool catalogReady = true,
  Locale locale = const Locale('en'),
  TextScaler? textScaler,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: false,
  currencies: currencies,
  catalogReady: catalogReady,
  child: MaterialApp(
    locale: locale,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
      child: child ?? const SizedBox.shrink(),
    ),
    home: home,
  ),
);

List<String> _texts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? t.textSpan?.toPlainText() ?? '')
    .toList();

void _expectNoUnitSymbols(WidgetTester tester) {
  final bad = _texts(tester)
      .where((String t) => RegExp(r'[¥$]|JP¥|US\$').hasMatch(t))
      .toList();
  expect(bad, isEmpty, reason: 'unexpected symbol/unit text: $bad');
}

Iterable<CurrencyPill> _pills(WidgetTester tester) =>
    tester.widgetList<CurrencyPill>(find.byType(CurrencyPill));

List<CurrencyPill> _descendantPills(WidgetTester tester, Finder scope) => tester
    .widgetList<CurrencyPill>(
      find.descendant(of: scope, matching: find.byType(CurrencyPill)),
    )
    .toList();

HomeSnapshot _homeSnapshot({
  int todayIncome = 0,
  int todayExpense = 0,
  int monthIncome = 0,
  int monthExpense = 0,
  bool hasTotal = false,
  int total = 0,
  int spent = 0,
  List<DayGroupDto> days = const <DayGroupDto>[],
}) => HomeSnapshot(
  summary: HomeSummary(
    todayExpenseCents: todayExpense,
    todayIncomeCents: todayIncome,
    monthExpenseCents: monthExpense,
    monthIncomeCents: monthIncome,
    monthTransferCents: 0,
    monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
  ),
  month: MonthDetailDto(
    year: 2026,
    month: 11,
    monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
    expenseCents: monthExpense,
    incomeCents: monthIncome,
    transferCents: 0,
    days: days,
  ),
  budgets: BudgetsPageDto(
    month: '2026-11',
    rows: const <BudgetRowDto>[],
    totalLimitCents: total,
    monthSpentCents: spent,
    hasTotalBudget: hasTotal,
    groups: const <CategoryGroupDto>[],
    categories: const <CategoryDto>[],
  ),
);

MonthDetailDto _listMonth() {
  final food = _detail(
    id: 1,
    detailType: 0,
    sign: '-',
    amountCents: 12345,
    categoryName: 'Food',
  );
  final salary = _detail(
    id: 2,
    detailType: 1,
    sign: '+',
    amountCents: 8800,
    categoryName: 'Salary',
  );
  final travel = _detail(
    id: 3,
    detailType: 2,
    sign: '⇄',
    amountCents: 8640,
    timeMs: 3000,
    currencyId: 3,
    currencyAmountCents: 12400,
    categoryName: 'Travel',
  );
  return MonthDetailDto(
    year: 2026,
    month: 3,
    monthStartMs: DateTime(2026, 3).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 4).millisecondsSinceEpoch,
    expenseCents: 12345,
    incomeCents: 8800,
    transferCents: 8640,
    days: <DayGroupDto>[
      DayGroupDto(
        year: 2026,
        month: 3,
        day: 15,
        weekdayIndex: 6,
        expenseCents: 12345,
        incomeCents: 8800,
        rows: <DetailDto>[food, salary, travel],
      ),
    ],
  );
}

MonthDetailDto _calendarMonth() => MonthDetailDto(
  year: 2026,
  month: 3,
  monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
  monthEndMs: DateTime(2026, 4, 1).millisecondsSinceEpoch,
  expenseCents: 1734,
  incomeCents: 0,
  transferCents: 0,
  days: <DayGroupDto>[
    DayGroupDto(
      year: 2026,
      month: 3,
      day: 15,
      weekdayIndex: 6,
      expenseCents: 1234,
      incomeCents: 0,
      rows: <DetailDto>[
        _detail(
          id: 1,
          amountCents: 1234,
          timeMs: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
          categoryName: 'Lunch',
        ),
      ],
    ),
    DayGroupDto(
      year: 2026,
      month: 3,
      day: 3,
      weekdayIndex: 1,
      expenseCents: 500,
      incomeCents: 0,
      rows: <DetailDto>[
        _detail(
          id: 2,
          amountCents: 500,
          timeMs: DateTime(2026, 3, 3, 9).millisecondsSinceEpoch,
          categoryName: 'Coffee',
        ),
      ],
    ),
  ],
);

void main() {
  group('首页', () {
    testWidgets('hero/今日/预算卡各一枚胶囊，金额文本无符号单位', (tester) async {
      _setView(tester, const Size(393, 900));
      final snapshot = _homeSnapshot(
        todayIncome: 8800,
        todayExpense: 2345,
        monthIncome: 25000,
        monthExpense: 100000,
        hasTotal: true,
        total: 500000,
        spent: 120000,
      );
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => snapshot,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      _expectNoUnitSymbols(tester);
      expect(find.byType(CurrencyPill), findsNWidgets(3));

      final hero = find.byKey(homeHeroKey);
      final heroPills = _descendantPills(tester, hero);
      expect(heroPills, hasLength(1));
      expect(heroPills.single.code, 'CNY');
      expect(heroPills.single.tier, CurrencyPillTier.balance);
      expect(
        find.descendant(of: hero, matching: find.text('-750.00')),
        findsOneWidget,
      );
      final heroMoney = tester
          .widgetList<MoneyText>(
            find.descendant(of: hero, matching: find.byType(MoneyText)),
          )
          .toList();
      expect(heroMoney, isNotEmpty);
      expect(heroMoney.every((m) => !m.showUnit), isTrue);

      final today = find.ancestor(
        of: find.text('Inc'),
        matching: find.byType(AppCard),
      );
      expect(today, findsOneWidget);
      final todayPills = _descendantPills(tester, today);
      expect(todayPills, hasLength(1));
      expect(todayPills.single.tier, CurrencyPillTier.small);
      expect(
        find.descendant(of: today, matching: find.text('88.00')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: today, matching: find.text('23.45')),
        findsOneWidget,
      );

      final budget = find.ancestor(
        of: find.text('Budget this month'),
        matching: find.byType(AppCard),
      );
      expect(budget, findsOneWidget);
      final budgetPills = _descendantPills(tester, budget);
      expect(budgetPills, hasLength(1));
      expect(budgetPills.single.tier, CurrencyPillTier.small);
      final budgetMoney = tester
          .widgetList<MoneyText>(
            find.descendant(of: budget, matching: find.byType(MoneyText)),
          )
          .toList();
      expect(budgetMoney, isNotEmpty);
      expect(budgetMoney.every((m) => !m.showUnit), isTrue);
      expect(
        find.descendant(of: budget, matching: find.text('3,800.00')),
        findsWidgets,
      );
    });

    testWidgets('320dp + 1.5x 大字号长金额：今日卡与预算卡不溢出，胶囊仍一枚', (tester) async {
      _setView(tester, const Size(320, 900));
      final snapshot = _homeSnapshot(
        todayIncome: 123456789012,
        todayExpense: 987654321098,
        monthIncome: 2500000000,
        monthExpense: 10000000000,
        hasTotal: true,
        total: 50000000000,
        spent: 12000000000,
        days: <DayGroupDto>[
          DayGroupDto(
            year: 2001,
            month: 1,
            day: 1,
            weekdayIndex: 0,
            expenseCents: 12345,
            incomeCents: 0,
            rows: <DetailDto>[
              _detail(id: 1, amountCents: 12345, categoryName: 'Food'),
            ],
          ),
        ],
      );
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => snapshot,
            ),
          ),
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectNoUnitSymbols(tester);
      final today = find.ancestor(
        of: find.text('Inc').first,
        matching: find.byType(AppCard),
      );
      expect(_descendantPills(tester, today), hasLength(1));
      final budget = find.ancestor(
        of: find.text('Budget this month'),
        matching: find.byType(AppCard),
      );
      expect(_descendantPills(tester, budget), hasLength(1));
    });
  });

  group('今日卡布局回归', () {
    Finder todayDateFinder(Finder today) => find.descendant(
      of: today,
      matching: find.byWidgetPredicate(
        (Widget w) =>
            w is Text &&
            w.data != null &&
            RegExp(r'^\d{2}-\d{2} ').hasMatch(w.data!),
      ),
    );

    testWidgets('393dp 短金额：胶囊贴卡内右缘，日期不截断', (tester) async {
      _setView(tester, const Size(393, 900));
      final snapshot = _homeSnapshot();
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => snapshot,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final today = find.ancestor(
        of: find.byIcon(Icons.calendar_month_outlined),
        matching: find.byType(AppCard),
      );
      expect(today, findsOneWidget);
      final cardRect = tester.getRect(today);
      final pillRect = tester.getRect(
        find.descendant(of: today, matching: find.byType(CurrencyPill)),
      );
      expect(
        (pillRect.right - (cardRect.right - Tokens.s16)).abs(),
        lessThanOrEqualTo(1.0),
      );
      final dateFinder = todayDateFinder(today);
      expect(dateFinder, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(dateFinder).didExceedMaxLines,
        isFalse,
      );
    });

    testWidgets('320dp 常规/1.5x 短金额：胶囊贴卡内右缘，日期不截断', (tester) async {
      _setView(tester, const Size(320, 900));
      final snapshot = _homeSnapshot(
        hasTotal: true,
        total: 0,
        spent: 0,
        days: <DayGroupDto>[
          DayGroupDto(
            year: 2001,
            month: 1,
            day: 1,
            weekdayIndex: 0,
            expenseCents: 0,
            incomeCents: 0,
            rows: <DetailDto>[_detail(id: 1, amountCents: 0)],
          ),
        ],
      );
      for (final scale in <double>[1.0, 1.5]) {
        await tester.pumpWidget(
          _app(
            Scaffold(
              body: HomePage(
                key: UniqueKey(),
                bookId: 1,
                loadSnapshot: () async => snapshot,
              ),
            ),
            textScaler: TextScaler.linear(scale),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'scale=$scale');
        final today = find.ancestor(
          of: find.byIcon(Icons.calendar_month_outlined),
          matching: find.byType(AppCard),
        );
        expect(today, findsOneWidget, reason: 'scale=$scale');
        final cardRect = tester.getRect(today);
        final pillRect = tester.getRect(
          find.descendant(of: today, matching: find.byType(CurrencyPill)),
        );
        expect(
          (pillRect.right - (cardRect.right - Tokens.s16)).abs(),
          lessThanOrEqualTo(1.0),
          reason: 'scale=$scale',
        );
        final dateFinder = todayDateFinder(today);
        expect(dateFinder, findsOneWidget, reason: 'scale=$scale');
        expect(
          tester.renderObject<RenderParagraph>(dateFinder).didExceedMaxLines,
          isFalse,
          reason: 'scale=$scale',
        );
      }
    });
  });

  group('明细列表', () {
    testWidgets('Header 卡/日组头各一枚小胶囊、行级 row pill 与外币两行折算', (tester) async {
      _setView(tester, const Size(393, 1400));
      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _info,
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => _listMonth(),
            loadStyles: (int bookId) async => const <CategoryStyleDto>[],
          ),
          currencies: const <int, CurrencyInfo>{3: _jpy},
        ),
      );
      await tester.pumpAndSettle();

      _expectNoUnitSymbols(tester);
      expect(find.text('-123.45'), findsOneWidget);
      expect(find.text('+88.00'), findsOneWidget);
      expect(find.text('124'), findsOneWidget);
      expect(find.text('≈ 86.40'), findsOneWidget);

      final headerCard = find.ancestor(
        of: find.byType(StatTile).first,
        matching: find.byType(AppCard),
      );
      final headerPills = _descendantPills(tester, headerCard);
      expect(headerPills, hasLength(1));
      expect(headerPills.single.tier, CurrencyPillTier.small);
      expect(headerPills.single.code, 'CNY');
      for (final tile in find.byType(StatTile).evaluate()) {
        expect(
          find.descendant(
            of: find.byWidget(tile.widget),
            matching: find.byType(CurrencyPill),
          ),
          findsNothing,
        );
      }

      final dayCard = find.byType(DayGroupCard);
      expect(dayCard, findsOneWidget);
      final dayHeaderPills = _descendantPills(
        tester,
        dayCard,
      ).where((p) => p.tier == CurrencyPillTier.small && !p.muted).toList();
      expect(dayHeaderPills, hasLength(1));
      expect(dayHeaderPills.single.code, 'CNY');
      final rowPills = _descendantPills(
        tester,
        dayCard,
      ).where((p) => p.tier == CurrencyPillTier.row).toList();
      expect(rowPills, hasLength(3));
      expect(
        rowPills.map((p) => p.code).toList(),
        unorderedEquals(<String>['CNY', 'CNY', 'JPY']),
      );
      final convertedPills = _descendantPills(
        tester,
        dayCard,
      ).where((p) => p.muted).toList();
      expect(convertedPills, hasLength(1));
      expect(convertedPills.single.code, 'CNY');
      expect(convertedPills.single.tier, CurrencyPillTier.small);
      expect(
        find.descendant(
          of: dayCard,
          matching: find.byType(CurrencyAmountBlock),
        ),
        findsNWidgets(3),
      );
    });

    testWidgets('批量摘要数字无单位且摘要条一枚 small 胶囊', (tester) async {
      _setView(tester, const Size(393, 1400));
      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _info,
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => _listMonth(),
            loadStyles: (int bookId) async => const <CategoryStyleDto>[],
          ),
          currencies: const <int, CurrencyInfo>{3: _jpy},
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();

      final bar = find.byKey(const Key('batchBar'));
      expect(bar, findsOneWidget);
      final barPills = _descendantPills(tester, bar);
      expect(barPills, hasLength(1));
      expect(barPills.single.code, 'CNY');
      expect(barPills.single.tier, CurrencyPillTier.small);
      final summary = tester.widget<Text>(
        find.byKey(const Key('batchSummary')),
      );
      final text = summary.textSpan!.toPlainText();
      expect(text, contains('+88.00'));
      expect(text, contains('-123.45'));
      expect(text, isNot(contains('CNY')));
      expect(text, isNot(contains('¥')));
      expect(text, isNot(contains(r'$')));
      _expectNoUnitSymbols(tester);
    });

    testWidgets('320dp + 1.5x：Header/日组头不溢出，日组胶囊仍贴内右缘', (tester) async {
      _setView(tester, const Size(320, 1800));
      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _info,
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => _listMonth(),
            loadStyles: (int bookId) async => const <CategoryStyleDto>[],
          ),
          currencies: const <int, CurrencyInfo>{3: _jpy},
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectNoUnitSymbols(tester);
      final dayCard = find.byType(DayGroupCard);
      expect(dayCard, findsOneWidget);
      final dayCardRect = tester.getRect(dayCard);
      final headerPill = find.descendant(
        of: dayCard,
        matching: find.byWidgetPredicate(
          (Widget w) =>
              w is CurrencyPill && w.tier == CurrencyPillTier.small && !w.muted,
        ),
      );
      expect(headerPill, findsOneWidget);
      final pillRect = tester.getRect(headerPill);
      expect(
        (pillRect.right - (dayCardRect.right - Tokens.s16)).abs(),
        lessThanOrEqualTo(1.0),
      );
    });
  });

  group('搜索与高级筛选', () {
    testWidgets('搜索结果总计栏：无单位数字 + 一枚 small 胶囊，结果行带 row pill', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[
                    _detail(
                      id: 1,
                      amountCents: 999,
                      timeMs: 1001,
                      categoryName: 'milk',
                    ),
                  ],
                  hasMore: false,
                  totalCount: 37,
                  totalAmountCents: 123456,
                ),
          ),
        ),
      );
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'x');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();

      _expectNoUnitSymbols(tester);
      expect(find.textContaining('37 entries'), findsOneWidget);
      expect(find.text('1,234.56'), findsOneWidget);
      expect(find.text('-9.99'), findsOneWidget);
      final pills = _pills(tester).toList();
      final totalPills = pills
          .where((p) => p.tier == CurrencyPillTier.small && !p.muted)
          .toList();
      expect(totalPills, hasLength(1));
      expect(totalPills.single.code, 'CNY');
      final totalPillRect = tester.getRect(
        find.byWidgetPredicate(
          (Widget w) =>
              w is CurrencyPill && w.tier == CurrencyPillTier.small && !w.muted,
        ),
      );
      // 结果页 SliverPadding 8 + 内层 Padding 4；短金额时胶囊贴内容右缘。
      expect(
        (totalPillRect.right - (393 - Tokens.s8 - Tokens.s4)).abs(),
        lessThanOrEqualTo(1.0),
      );
      final rowPills = pills
          .where((p) => p.tier == CurrencyPillTier.row)
          .toList();
      expect(rowPills, hasLength(1));
      expect(rowPills.single.code, 'CNY');
    });

    testWidgets('筛选范围卡卡头一枚 small 胶囊，按钮内数字无单位，输入后缀保留旧', (tester) async {
      _setView(tester, const Size(800, 2000));
      const jpyBook = BookDto(
        id: 1,
        name: 'JPY Book',
        currencyId: 3,
        currencyCode: 'JPY',
        monthStart: 1,
        icon: '',
        isCurrent: true,
        displayCurrencyCode: 'JPY',
        displayCurrencySymbol: 'JP¥',
        displayCurrencyDecimals: 0,
        currencyAudit: 0,
        legacyAuditReadOnly: false,
      );
      int? lastMin;
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: SearchFilterDto(
                minCents: 12350,
                maxCents: 0,
                startMs: 0,
                endMs: 0,
                groupId: 0,
                categoryId: 0,
                accountId: 0,
                currencyId: -1,
                bxState: -1,
                hasPhoto: false,
                hasRefund: false,
                hasPreferential: false,
                notIncludeOnly: false,
                sortByAmount: 0,
              ),
              bookId: 1,
              bookName: 'JPY Book',
            ),
            loadData: (bookId, bookName) async =>
                const SearchFilterData(books: <BookDto>[jpyBook]),
            loadCount: (bookId, filter) async {
              lastMin = filter.minCents;
              return 1;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      _expectNoUnitSymbols(tester);
      expect(find.text('124'), findsOneWidget);
      expect(find.text('124 JP¥ JPY'), findsNothing);
      final rangeCard = find.ancestor(
        of: find.text('Amount range'),
        matching: find.byType(AppCard),
      );
      expect(rangeCard, findsOneWidget);
      final cardPills = _descendantPills(tester, rangeCard);
      expect(cardPills, hasLength(1));
      expect(cardPills.single.code, 'JPY');
      expect(cardPills.single.tier, CurrencyPillTier.small);
      expect(
        find.descendant(
          of: find.byType(OutlinedButton),
          matching: find.byType(CurrencyPill),
        ),
        findsNothing,
      );

      await tester.tap(find.text('124'));
      await tester.pumpAndSettle();
      expect(find.text('JP¥ JPY'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '200');
      await tester.tap(find.widgetWithText(FilledButton, 'OK'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.text('200'), findsOneWidget);
      expect(lastMin, 20000);
    });

    testWidgets('320dp + 1.5x 长金额：搜索结果总计栏不溢出、胶囊贴右', (tester) async {
      _setView(tester, const Size(320, 1200));
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[
                    _detail(
                      id: 1,
                      amountCents: 999,
                      timeMs: 1001,
                      categoryName: 'milk',
                    ),
                  ],
                  hasMore: false,
                  totalCount: 37,
                  totalAmountCents: 123456789012,
                ),
          ),
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'x');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectNoUnitSymbols(tester);
      final totalPill = find.byWidgetPredicate(
        (Widget w) =>
            w is CurrencyPill && w.tier == CurrencyPillTier.small && !w.muted,
      );
      expect(totalPill, findsOneWidget);
      final pillRect = tester.getRect(totalPill);
      expect(
        (pillRect.right - (320 - Tokens.s8 - Tokens.s4)).abs(),
        lessThanOrEqualTo(1.0),
      );
    });

    testWidgets('320dp + 1.5x：筛选范围卡不溢出，卡头仍一枚 small 胶囊', (tester) async {
      _setView(tester, const Size(320, 2400));
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: SearchFilterResult(
              filter: SearchFilterDto(
                minCents: 12350,
                maxCents: 0,
                startMs: 0,
                endMs: 0,
                groupId: 0,
                categoryId: 0,
                accountId: 0,
                currencyId: -1,
                bxState: -1,
                hasPhoto: false,
                hasRefund: false,
                hasPreferential: false,
                notIncludeOnly: false,
                sortByAmount: 0,
              ),
              bookId: 1,
              bookName: 'Synthetic',
            ),
            loadData: (bookId, bookName) async =>
                const SearchFilterData(books: <BookDto>[]),
            loadCount: (bookId, filter) async => 1,
          ),
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(tester.takeException(), isNull);
      _expectNoUnitSymbols(tester);
      final rangeCard = find.ancestor(
        of: find.text('Amount range'),
        matching: find.byType(AppCard),
      );
      expect(rangeCard, findsOneWidget);
      final cardPills = _descendantPills(tester, rangeCard);
      expect(cardPills, hasLength(1));
      expect(cardPills.single.tier, CurrencyPillTier.small);
    });
  });

  group('日历', () {
    testWidgets('月汇总/热力图/选中日各一枚胶囊，日格无 pill 无单位，语义含数值与币种', (tester) async {
      final handle = tester.ensureSemantics();
      _setView(tester, const Size(1080, 2400));
      await tester.pumpWidget(
        _app(
          CalendarPage(
            initialInfo: _info,
            now: DateTime(2026, 3, 15, 10),
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => _calendarMonth(),
            loadStyles: (int bookId) async => const <CategoryStyleDto>[],
          ),
        ),
      );
      await tester.pumpAndSettle();

      _expectNoUnitSymbols(tester);
      expect(find.text('17.34'), findsOneWidget);
      expect(find.text('12.34'), findsNWidgets(2));
      expect(find.text('-12.34'), findsOneWidget);
      expect(find.text('Lunch'), findsOneWidget);

      final monthCard = find.ancestor(
        of: find.text('Balance'),
        matching: find.byType(AppCard),
      );
      expect(monthCard, findsOneWidget);
      final monthPills = _descendantPills(tester, monthCard);
      expect(monthPills, hasLength(1));
      expect(monthPills.single.tier, CurrencyPillTier.small);
      expect(monthPills.single.code, 'CNY');
      final monthMoney = tester
          .widgetList<MoneyText>(
            find.descendant(of: monthCard, matching: find.byType(MoneyText)),
          )
          .toList();
      expect(monthMoney, hasLength(3));
      expect(monthMoney.every((m) => !m.showUnit), isTrue);

      final heatCard = find.ancestor(
        of: find.text('M'),
        matching: find.byType(AppCard),
      );
      expect(heatCard, findsOneWidget);
      final heatPills = _descendantPills(tester, heatCard);
      expect(heatPills, hasLength(1));
      expect(heatPills.single.tier, CurrencyPillTier.small);
      expect(
        find.descendant(of: heatCard, matching: find.text('Exp')),
        findsOneWidget,
      );

      final section = find.byType(SectionHeader);
      expect(section, findsOneWidget);
      expect(_descendantPills(tester, section), hasLength(1));
      expect(
        _descendantPills(tester, section).single.tier,
        CurrencyPillTier.small,
      );
      expect(
        find.descendant(
          of: section,
          matching: find.byType(CurrencyInlineAmount),
        ),
        findsOneWidget,
      );

      // 月汇总 1 + 热力图卡头 1 + 选中日行内 1 + 明细行 1；日格内不挂胶囊。
      expect(find.byType(CurrencyPill), findsNWidgets(4));
      expect(
        find.bySemanticsLabel(RegExp(r'2026-3-15.*Exp.*12\.34.*CNY')),
        findsOneWidget,
      );
      handle.dispose();
    });

    testWidgets('320dp + 1.5x 长金额：选中日 SectionHeader 不溢出，胶囊仍贴右', (tester) async {
      _setView(tester, const Size(320, 2400));
      final bigDetail = _detail(
        id: 1,
        amountCents: 123456789012,
        timeMs: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
        categoryName: 'Lunch',
      );
      final calendarMonth = MonthDetailDto(
        year: 2026,
        month: 3,
        monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
        monthEndMs: DateTime(2026, 4, 1).millisecondsSinceEpoch,
        expenseCents: 123456789012,
        incomeCents: 0,
        transferCents: 0,
        days: <DayGroupDto>[
          DayGroupDto(
            year: 2026,
            month: 3,
            day: 15,
            weekdayIndex: 6,
            expenseCents: 123456789012,
            incomeCents: 0,
            rows: <DetailDto>[bigDetail],
          ),
        ],
      );
      await tester.pumpWidget(
        _app(
          CalendarPage(
            initialInfo: _info,
            now: DateTime(2026, 3, 15, 10),
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => calendarMonth,
            loadStyles: (int bookId) async => const <CategoryStyleDto>[],
          ),
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectNoUnitSymbols(tester);
      expect(find.text('1,234,567,890.12'), findsWidgets);
      final section = find.byType(SectionHeader);
      expect(section, findsOneWidget);
      final sectionPills = _descendantPills(tester, section);
      expect(sectionPills, hasLength(1));
      expect(sectionPills.single.tier, CurrencyPillTier.small);
      final pillRect = tester.getRect(
        find.descendant(of: section, matching: find.byType(CurrencyPill)),
      );
      expect(
        (pillRect.right - (320 - Tokens.s16 - Tokens.s4)).abs(),
        lessThanOrEqualTo(1.0),
      );
      expect(
        find.ancestor(
          of: find.descendant(of: section, matching: find.byType(CurrencyPill)),
          matching: find.byType(FittedBox),
        ),
        findsNothing,
      );
      final titleParagraph = tester.renderObject<RenderParagraph>(
        find.text('03-15'),
      );
      expect(titleParagraph.didExceedMaxLines, isFalse);
    });
  });
}
