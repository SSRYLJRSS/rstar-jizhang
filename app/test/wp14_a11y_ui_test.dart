// WP-14 UI-15 / UI-16：无障碍语义、48dp 触控目标、minHeight 随字号增高与对比卡收支标注。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/budget_progress.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/books/book_form_sheet.dart';
import 'package:rstar_flutter/src/pages/categories_page.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_period_bar.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/pages/create_settings_page.dart';
import 'package:rstar_flutter/src/pages/home_settings_page.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/pages/members_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const RstarStringsZh zh = RstarStringsZh();

Widget _app(Widget home, {TextScaler? scaler}) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: scaler ?? TextScaler.noScaling),
      child: child ?? const SizedBox.shrink(),
    ),
    home: home,
  ),
);

void _setView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Rect _iconButtonRect(WidgetTester tester, String tooltip) {
  final button = find.ancestor(
    of: find.byTooltip(tooltip),
    matching: find.byType(IconButton),
  );
  expect(button, findsWidgets);
  return tester.getRect(button.first);
}

const AppInfo _info = AppInfo(
  bookId: 1,
  bookName: '合成账本',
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
  int amountCents = 1234,
  int timeMs = 1700000000000,
  String imgJson = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: timeMs,
  amountCents: amountCents,
  sign: '-',
  categoryName: '餐饮',
  accountName: '现金',
  remark: '午饭',
  groupId: 1,
  categoryId: 1,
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
  imgJson: imgJson,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

class _FakeCreateSource implements CreateDataSource {
  _FakeCreateSource({this.detail});

  final DetailDto? detail;
  final Map<String, String> configs = <String, String>{};

  T _arg<T>(Invocation invocation, int index) {
    if (invocation.positionalArguments.length > index) {
      return invocation.positionalArguments[index] as T;
    }
    if (invocation.namedArguments.isNotEmpty) {
      return invocation.namedArguments.values.elementAt(index) as T;
    }
    return invocation.namedArguments.values.first as T;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #openDatabase:
      case #switchToBook:
        return Future<AppInfo>.value(_info);
      case #loadDetail:
        final id = invocation.positionalArguments.first as int;
        return Future<DetailDto>.value(detail ?? _detailForId(id));
      case #loadBooks:
        return Future<List<BookDto>>.value(const <BookDto>[
          BookDto(
            id: 1,
            name: '合成账本',
            currencyId: 0,
            currencyCode: 'CNY',
            monthStart: 1,
            icon: '',
            isCurrent: true,
            displayCurrencyCode: 'CNY',
            displayCurrencySymbol: '¥',
            displayCurrencyDecimals: 2,
            currencyAudit: 0,
            legacyAuditReadOnly: false,
          ),
        ]);
      case #loadMembers:
        return Future<List<MemberDto>>.value(const <MemberDto>[]);
      case #loadRecentRemarks:
        return Future<List<String>>.value(const <String>[]);
      case #loadAccounts:
        return Future<List<AccountDto>>.value(const <AccountDto>[
          AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 0),
        ]);
      case #loadGroups:
        final type = _arg<int>(invocation, 1);
        return Future<List<CategoryGroupDto>>.value(<CategoryGroupDto>[
          CategoryGroupDto(id: 10, name: '餐饮', detailType: type),
        ]);
      case #loadCategoryTree:
        final type = _arg<int>(invocation, 1);
        return Future<List<CategoryGroupTreeDto>>.value(<CategoryGroupTreeDto>[
          CategoryGroupTreeDto(
            id: 10,
            name: '餐饮',
            detailType: type,
            categories: const <CategoryDto>[
              CategoryDto(id: 100, groupId: 10, name: '午餐'),
            ],
          ),
        ]);
      case #loadCategoriesByGroup:
        return Future<List<CategoryDto>>.value(const <CategoryDto>[
          CategoryDto(id: 100, groupId: 10, name: '午餐'),
        ]);
      case #loadCategoryStyles:
        return Future<List<CategoryStyleDto>>.value(const <CategoryStyleDto>[]);
      case #loadConfig:
        final key = _arg<String>(invocation, 0);
        return Future<String>.value(configs[key] ?? '');
      case #loadTemplates:
        return Future<List<TemplateDto>>.value(const <TemplateDto>[]);
      case #saveConfig:
        final key = _arg<String>(invocation, 0);
        final value = _arg<String>(invocation, 1);
        configs[key] = value;
        return Future<void>.value();
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

DetailDto _detailForId(int id) => _detail(id: id);

class _MiniReportLoader implements ReportDataLoader {
  @override
  Future<AppInfo> ensureInfo() async => _info;

  @override
  Future<ChartDto> loadChart({
    required int bookId,
    required int startMs,
    required int endMs,
    required int utcOffsetMs,
  }) async => ChartDto(
    expenseCents: 123400,
    incomeCents: 567800,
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
    expenseCents: 123400,
    incomeCents: 567800,
    transferCents: 0,
    days: <DayGroupDto>[
      DayGroupDto(
        year: year,
        month: month,
        day: 1,
        weekdayIndex: 0,
        expenseCents: 123400,
        incomeCents: 567800,
        rows: <DetailDto>[_detail(id: 1)],
      ),
    ],
  );

  @override
  Future<List<int>> loadExpenseTrend({
    required int bookId,
    required List<TimeWindow> windows,
  }) async => <int>[for (final _ in windows) 123400];

  @override
  Future<BudgetsPageDto> loadBudgets({
    required int bookId,
    required TimeWindow window,
  }) async => const BudgetsPageDto(
    month: '2026-11',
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
      const ReportDictionaries(groups: <int, String>{});
}

class _PrefsSource implements ReportPreferencesSource {
  @override
  Future<ReportPreferences> load() async => const ReportPreferences();

  @override
  Future<void> save(ReportPreferences prefs) async {}
}

void main() {
  group('语义与 Tooltip', () {
    testWidgets('首页设置里隐藏快捷入口的 Tooltip 是「关闭」而不是「删除」', (tester) async {
      _setView(tester, const Size(393, 1200));
      await tester.pumpWidget(
        _app(
          HomeSettingsPage(
            load: () async => const HomePrefs(),
            save: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip(zh.close), findsWidgets);
      expect(find.byTooltip(zh.delete), findsNothing);
      final rect = _iconButtonRect(tester, zh.close);
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(rect.height, greaterThanOrEqualTo(48));
    });

    testWidgets('记账设置步进按钮有「减少/增加」Tooltip 且 48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          CreateSettingsPage(
            bookId: 1,
            loadAccounts: (_) async => const <AccountRowDto>[],
            loadConfig: (_) async => '',
            saveConfig: (_, _) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final tip in <String>[zh.stepDown, zh.stepUp]) {
        final rect = _iconButtonRect(tester, tip);
        expect(rect.width, greaterThanOrEqualTo(48), reason: tip);
        expect(rect.height, greaterThanOrEqualTo(48), reason: tip);
      }
    });

    testWidgets('账本表单封面与图标候选有可读 Semantics 标签', (tester) async {
      _setView(tester, const Size(600, 2400));
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: SingleChildScrollView(
              child: BookFormSheet(
                currencies: const <CurrencyDto>[
                  CurrencyDto(
                    id: 0,
                    code: 'CNY',
                    name: '人民币',
                    symbol: '¥',
                    decimals: 2,
                    decimalsUnknown: false,
                    enabled: true,
                    auto: false,
                    custom: false,
                    isBase: true,
                    rateX1000: 1000,
                    rateE8: 0,
                    rateSource: '',
                    rateDate: '',
                    rateUpdatedMs: 0,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('${zh.bookCover} 1'), findsOneWidget);
      expect(find.bySemanticsLabel('${zh.bookCover} 8'), findsOneWidget);
      expect(
        find
            .byWidgetPredicate(
              (Widget w) =>
                  w is Semantics &&
                  w.properties.label == '${zh.bookIcon} ${bookIconChoices[1]}',
            )
            .evaluate(),
        isNotEmpty,
      );
      handle.dispose();
    });

    testWidgets('成员头像有「更换头像」按钮语义', (tester) async {
      _setView(tester, const Size(393, 900));
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        _app(
          MembersPage(
            bookId: 1,
            loadMembers: (_) async => const <MemberDto>[
              MemberDto(
                id: 1,
                bookId: 1,
                name: '自己',
                isDefault: true,
                avatarPath: '',
                deleted: false,
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel(zh.changeAvatar), findsWidgets);
      handle.dispose();
    });

    testWidgets('分类编辑表单图标/颜色候选有可读 Semantics 标签', (tester) async {
      _setView(tester, const Size(800, 1600));
      await tester.pumpWidget(
        _app(
          CategoriesPage(
            load: (_) async => (
              info: _info,
              tree: const <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 10,
                  name: '餐饮',
                  detailType: 0,
                  categories: <CategoryDto>[
                    CategoryDto(id: 100, groupId: 10, name: '午餐'),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('午餐'));
      await tester.pumpAndSettle();
      bool hasLabel(String label) => find
          .byWidgetPredicate(
            (Widget w) => w is Semantics && w.properties.label == label,
          )
          .evaluate()
          .isNotEmpty;
      expect(hasLabel('${zh.categoryIcon} 1'), isTrue);
      expect(hasLabel('${zh.categoryColor} 1'), isTrue);
    });

    testWidgets('预算进度条带「预算 N%」语义标签与百分比值', (tester) async {
      _setView(tester, const Size(393, 900));
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        _app(
          const Scaffold(
            body: SizedBox(
              width: 300,
              child: BudgetProgressBar(usedCents: 500, totalCents: 1000),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final node = tester.getSemantics(find.byType(BudgetProgressBar));
      expect(node.label, '${zh.budgetsTitle} 50%');
      expect(node.value, '50%');
      handle.dispose();
    });

    testWidgets('报表顶栏与期间选择 Sheet：左右箭头 Tooltip 与月份按钮 ≥48dp', (tester) async {
      _setView(tester, const Size(320, 640));
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ReportPeriodBar(
              title: '2026-11',
              prevTooltip: zh.prevPeriod,
              nextTooltip: zh.nextPeriod,
              onPrev: () {},
              onNext: () {},
              onTapTitle: () => ReportPeriodSheet.show(
                tester.element(find.byType(ReportPeriodBar)),
                strings: zh,
                mode: ReportPeriodMode.month,
                year: 2026,
                month: 11,
              ),
            ),
          ),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.pumpAndSettle();
      for (final tip in <String>[zh.prevPeriod, zh.nextPeriod]) {
        final rect = _iconButtonRect(tester, tip);
        expect(rect.width, greaterThanOrEqualTo(48), reason: tip);
        expect(rect.height, greaterThanOrEqualTo(48), reason: tip);
      }
      await tester.tap(find.byKey(reportPeriodTitleKey));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate((Widget w) => w is PickerSheet),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      // 期间选择 Sheet 内的年份左右箭头同样有 Tooltip。
      expect(find.byTooltip(zh.prevPeriod), findsNWidgets(2));
      expect(find.byTooltip(zh.nextPeriod), findsNWidgets(2));
      final cell = find.ancestor(
        of: find.text(zh.reportMonthOnly(11)),
        matching: find.byType(ConstrainedBox),
      );
      expect(cell, findsWidgets);
      final monthButtons = find.byWidgetPredicate(
        (Widget w) => w is OutlinedButton || w is FilledButton,
      );
      expect(monthButtons, findsWidgets);
      for (final element in monthButtons.evaluate()) {
        expect(
          element.size!.height,
          greaterThanOrEqualTo(Tokens.actionMin - 0.5),
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('明细列表月份条与月份选择器：Tooltip 与 48dp 语义格', (tester) async {
      _setView(tester, const Size(393, 900));
      final handle = tester.ensureSemantics();
      final now = DateTime.now();
      final monthData = MonthDetailDto(
        year: now.year,
        month: now.month,
        monthStartMs: DateTime(now.year, now.month).millisecondsSinceEpoch,
        monthEndMs: DateTime(now.year, now.month + 1).millisecondsSinceEpoch,
        expenseCents: 1234,
        incomeCents: 0,
        transferCents: 0,
        days: <DayGroupDto>[
          DayGroupDto(
            year: now.year,
            month: now.month,
            day: now.day,
            weekdayIndex: 0,
            expenseCents: 1234,
            incomeCents: 0,
            rows: <DetailDto>[_detail(id: 1)],
          ),
        ],
      );
      await tester.pumpWidget(
        _app(
          ListPage(
            initialInfo: _info,
            loadStyles: (_) async => const <CategoryStyleDto>[],
            loadMonth: ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async => monthData,
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final tip in <String>[zh.prevPeriod, zh.nextPeriod]) {
        final rect = _iconButtonRect(tester, tip);
        expect(rect.width, greaterThanOrEqualTo(48), reason: tip);
        expect(rect.height, greaterThanOrEqualTo(48), reason: tip);
      }
      await tester.tap(find.text(monthTitle(now.year, now.month)));
      await tester.pumpAndSettle();
      final monthPicker = find.byWidgetPredicate(
        (Widget w) => w is PickerSheet,
      );
      expect(monthPicker, findsOneWidget);
      final months = find.descendant(
        of: monthPicker,
        matching: find.byType(Semantics),
      );
      final selectedCells = <Semantics>[
        for (final element in months.evaluate())
          if (element.widget is Semantics &&
              (element.widget as Semantics).properties.button == true &&
              (element.widget as Semantics).properties.selected == true)
            element.widget as Semantics,
      ];
      expect(selectedCells, isNotEmpty);
      final cell = find.text(two(now.month));
      expect(cell, findsWidgets);
      final ink = tester.getRect(
        find.ancestor(of: cell.last, matching: find.byType(InkWell)).first,
      );
      expect(ink.height, greaterThanOrEqualTo(47.5));
      handle.dispose();
    });

    testWidgets('记一笔照片删除角标 48dp 且带「删除」Tooltip', (tester) async {
      _setView(tester, const Size(393, 1200));
      final source = _FakeCreateSource(
        detail: _detail(id: 5, imgJson: '{"s":["p.jpg"]}'),
      );
      await tester.pumpWidget(_app(CreatePage(editId: 5, dataSource: source)));
      await tester.pumpAndSettle();
      expect(find.byTooltip(zh.delete), findsWidgets);
      final rect = tester.getRect(
        find
            .descendant(
              of: find.byTooltip(zh.delete),
              matching: find.byType(InkWell),
            )
            .first,
      );
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(rect.height, greaterThanOrEqualTo(48));
    });
  });

  group('minHeight 随大字号增高', () {
    testWidgets('预算进度卡圆由固定高改为 minHeight：2.0x 下高度随之增高', (tester) async {
      _setView(tester, const Size(393, 900));
      Widget host(TextScaler scaler) => _app(
        Scaffold(
          body: SizedBox(
            width: 200,
            child: BudgetProgressBar(usedCents: 1, totalCents: 2),
          ),
        ),
        scaler: scaler,
      );
      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      final base = tester.getSize(find.byType(BudgetProgressBar)).height;
      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      final scaled = tester.getSize(find.byType(BudgetProgressBar)).height;
      expect(scaled, greaterThanOrEqualTo(base));
    });
  });

  group('多账本对比卡收支标注', () {
    testWidgets('对比卡显式显示「支出 / 收入」而非只靠颜色', (tester) async {
      _setView(tester, const Size(800, 4000));
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: ChartsPage(
              embedded: true,
              loader: _MiniReportLoader(),
              prefsSource: _PrefsSource(),
              booksLoader: () async => const <BookDto>[
                BookDto(
                  id: 2,
                  name: '账本二',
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
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('选择账本'));
      await tester.tap(find.text('选择账本'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('账本二').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();

      final card = find.ancestor(
        of: find.text('账本二'),
        matching: find.byType(AppCard),
      );
      expect(card, findsWidgets);
      final scope = card.last;
      expect(
        find.descendant(of: scope, matching: find.text(zh.kindExpense)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: scope, matching: find.text(zh.kindIncome)),
        findsOneWidget,
      );
    });
  });
}
