// WP-14 UI-15 / UI-16：无障碍语义、48dp 触控目标、minHeight 随字号增高与对比卡收支标注。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/budget_progress.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/components/picker_sheet.dart';
import 'package:rstar_flutter/src/design/components/pill_tabs.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/format.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/accounts_page.dart';
import 'package:rstar_flutter/src/pages/books/book_form_sheet.dart';
import 'package:rstar_flutter/src/pages/budgets_page.dart';
import 'package:rstar_flutter/src/pages/categories_page.dart';
import 'package:rstar_flutter/src/pages/charts/report_data.dart';
import 'package:rstar_flutter/src/pages/charts/report_models.dart';
import 'package:rstar_flutter/src/pages/charts/report_period_bar.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/charts_page.dart';
import 'package:rstar_flutter/src/pages/create/attr_chip.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create/create_tabs.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/pages/create_settings_page.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/pages/home_settings_page.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/pages/members_page.dart';
import 'package:rstar_flutter/src/pages/recycle_page.dart';
import 'package:rstar_flutter/src/pages/search_filter_page.dart';
import 'package:rstar_flutter/src/pages/search_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const RstarStringsZh zh = RstarStringsZh();

Widget _app(
  Widget home, {
  TextScaler? scaler,
  Locale locale = const Locale('zh'),
}) => CurrencyScope(
  currency: CurrencyInfo.cny,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    locale: locale,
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

void _expectAllCategoriesHeader(WidgetTester tester, RstarStrings s) {
  final button = find.byKey(const ValueKey<String>('create.allCategories'));
  expect(button, findsOneWidget);
  final row = find.ancestor(of: button, matching: find.byType(Row)).first;
  final rowRect = tester.getRect(row);
  final buttonRect = tester.getRect(button);
  expect(buttonRect.width, greaterThanOrEqualTo(Tokens.touchTarget));
  expect(buttonRect.height, greaterThanOrEqualTo(Tokens.touchTarget));
  expect(buttonRect.right, closeTo(rowRect.right, 1.0));
  final rich = find.descendant(of: button, matching: find.byType(RichText));
  expect(rich, findsOneWidget);
  final paragraph = tester.renderObject<RenderParagraph>(rich);
  expect(paragraph.text.toPlainText(), s.allCategories);
  expect(paragraph.didExceedMaxLines, isFalse);
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(
      baseOffset: 0,
      extentOffset: paragraph.text.toPlainText().length,
    ),
  );
  expect(boxes, isNotEmpty);
  expect(boxes.any((b) => b.right > b.left && b.bottom > b.top), isTrue);
  final textRect = tester.getRect(rich);
  expect(textRect.width, greaterThan(0));
  expect(textRect.height, greaterThan(0));
  expect(textRect.left, greaterThanOrEqualTo(buttonRect.left));
  expect(textRect.right, lessThanOrEqualTo(buttonRect.right));
  expect(textRect.top, greaterThanOrEqualTo(buttonRect.top));
  expect(textRect.bottom, lessThanOrEqualTo(buttonRect.bottom));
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
  _FakeCreateSource({this.detail, List<CategoryDto>? categories})
    : categories =
          categories ??
          const <CategoryDto>[CategoryDto(id: 100, groupId: 10, name: '午餐')];

  final DetailDto? detail;
  final List<CategoryDto> categories;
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
            categories: categories,
          ),
        ]);
      case #loadCategoriesByGroup:
        return Future<List<CategoryDto>>.value(categories);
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

HomeSnapshot _homeSnapshotFix2() => HomeSnapshot(
  summary: const HomeSummary(
    todayExpenseCents: 0,
    todayIncomeCents: 0,
    monthExpenseCents: 0,
    monthIncomeCents: 0,
    monthTransferCents: 0,
    monthStartMs: 1793491200000,
    monthEndMs: 1796083200000,
  ),
  month: const MonthDetailDto(
    year: 2026,
    month: 11,
    monthStartMs: 1793491200000,
    monthEndMs: 1796083200000,
    expenseCents: 0,
    incomeCents: 0,
    transferCents: 0,
    days: <DayGroupDto>[
      DayGroupDto(
        year: 2001,
        month: 1,
        day: 1,
        weekdayIndex: 0,
        expenseCents: 0,
        incomeCents: 0,
        rows: <DetailDto>[],
      ),
    ],
  ),
  budgets: const BudgetsPageDto(
    month: '2026-11',
    rows: <BudgetRowDto>[],
    totalLimitCents: 0,
    monthSpentCents: 0,
    hasTotalBudget: false,
    groups: <CategoryGroupDto>[],
    categories: <CategoryDto>[],
  ),
  autoBackup: false,
  recycleCount: 2,
  showQuickMigratedHint: true,
);

const AccountRowDto _editAccount = AccountRowDto(
  id: 1,
  name: '合成账户',
  kind: 0,
  balanceCents: 123400,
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
);

RecycleRowDto _recycleRow({int id = 1}) => RecycleRowDto(
  tab: 0,
  id: id,
  title: '午餐',
  amountText: '-12.00',
  timeMs: 0,
  detailType: 0,
  remark: '',
  kind: 0,
  monthStart: 1,
  isPause: false,
  period: 0,
  imported: false,
);

const List<CategoryGroupTreeDto> _categoryTree = <CategoryGroupTreeDto>[
  CategoryGroupTreeDto(
    id: 10,
    name: '餐饮',
    detailType: 0,
    categories: <CategoryDto>[CategoryDto(id: 100, groupId: 10, name: '午餐')],
  ),
];

/// 按钮在 2.0x 下应随文字自然增高（旧固定 48 高会裁切），且标签完整落在按钮内。
void _expectButtonGrows(WidgetTester tester, Finder button, String label) {
  expect(button, findsOneWidget);
  final rect = tester.getRect(button);
  expect(
    rect.height,
    greaterThan(Tokens.actionMin + 8),
    reason: '2.0x 按钮应高于固定 48dp：$label',
  );
  final labelFinder = find.descendant(of: button, matching: find.text(label));
  expect(labelFinder, findsOneWidget);
  final labelRect = tester.getRect(labelFinder);
  expect(labelRect.top, greaterThanOrEqualTo(rect.top - 0.5));
  expect(labelRect.bottom, lessThanOrEqualTo(rect.bottom + 0.5));
  expect(
    tester.renderObject<RenderParagraph>(labelFinder).didExceedMaxLines,
    isFalse,
    reason: '按钮文字被裁切：$label',
  );
}

void _expectLabelIn(WidgetTester tester, Finder label, Rect box) {
  final rect = tester.getRect(label);
  expect(rect.top, greaterThanOrEqualTo(box.top - 0.5));
  expect(rect.bottom, lessThanOrEqualTo(box.bottom + 0.5));
  expect(
    tester.renderObject<RenderParagraph>(label).didExceedMaxLines,
    isFalse,
  );
}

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
      final iconSem = find.byWidgetPredicate(
        (Widget w) =>
            w is Semantics &&
            w.properties.label == '${zh.bookIcon} ${bookIconChoices[1]}',
      );
      expect(iconSem, findsOneWidget);
      final coverSem = find.byWidgetPredicate(
        (Widget w) =>
            w is Semantics && w.properties.label == '${zh.bookCover} 1',
      );
      expect(coverSem, findsOneWidget);
      final coverInk = find
          .descendant(of: coverSem, matching: find.byType(InkWell))
          .first;
      final coverHit = tester.getRect(coverInk);
      expect(coverHit.width, greaterThanOrEqualTo(48));
      expect(coverHit.height, greaterThanOrEqualTo(48));
      final coverVisual = tester.getRect(
        find.descendant(of: coverInk, matching: find.byType(Container)).first,
      );
      expect(coverVisual.width, 40);
      expect(coverVisual.height, 40);
      final iconInk = find
          .descendant(of: iconSem, matching: find.byType(InkWell))
          .first;
      final iconHit = tester.getRect(iconInk);
      expect(iconHit.width, greaterThanOrEqualTo(48));
      expect(iconHit.height, greaterThanOrEqualTo(48));
      final iconVisual = tester.getRect(
        find.descendant(of: iconInk, matching: find.byType(Container)).first,
      );
      expect(iconVisual.width, 44);
      expect(iconVisual.height, 44);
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
      final avatarSem = find.byWidgetPredicate(
        (Widget w) => w is Semantics && w.properties.label == zh.changeAvatar,
      );
      final avatarTap = find
          .descendant(
            of: avatarSem.first,
            matching: find.byType(GestureDetector),
          )
          .first;
      final avatarHit = tester.getRect(avatarTap);
      expect(avatarHit.width, greaterThanOrEqualTo(48));
      expect(avatarHit.height, greaterThanOrEqualTo(48));
      final avatarVisual = tester.getRect(
        find
            .descendant(of: avatarTap, matching: find.byType(CircleAvatar))
            .first,
      );
      expect(avatarVisual.width, 40);
      expect(avatarVisual.height, 40);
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
      final colorSem = find.byWidgetPredicate(
        (Widget w) =>
            w is Semantics && w.properties.label == '${zh.categoryColor} 1',
      );
      expect(colorSem, findsOneWidget);
      final colorInk = find
          .descendant(of: colorSem, matching: find.byType(InkWell))
          .first;
      final colorHit = tester.getRect(colorInk);
      expect(colorHit.width, greaterThanOrEqualTo(48));
      expect(colorHit.height, greaterThanOrEqualTo(48));
      final colorVisual = tester.getRect(
        find.descendant(of: colorInk, matching: find.byType(Container)).first,
      );
      expect(colorVisual.width, 40);
      expect(colorVisual.height, 40);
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

  group('minHeight 随大字号增高（真实改动控件）', () {
    testWidgets('AttrChip 2.0x 视觉胶囊增高、不裁字且命中区 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      Widget host(TextScaler scaler) => _app(
        Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(Tokens.s16),
            children: <Widget>[
              AttrChip(
                key: const Key('attr-chip'),
                label: '超长属性文案测试',
                icon: Icons.label_outline,
                onTap: () {},
              ),
            ],
          ),
        ),
        scaler: scaler,
      );
      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      final chip = find.byKey(const Key('attr-chip'));
      final visual = find
          .descendant(of: chip, matching: find.byType(Container))
          .first;
      final hit = find
          .descendant(of: chip, matching: find.byType(InkWell))
          .first;
      final baseHeight = tester.getSize(visual).height;
      expect(baseHeight, Tokens.chipHeight);
      final hitRect = tester.getRect(hit);
      expect(hitRect.height, greaterThanOrEqualTo(48));
      expect(hitRect.width, greaterThanOrEqualTo(48));

      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      final scaledHeight = tester.getSize(visual).height;
      expect(scaledHeight, greaterThan(baseHeight + 2));
      final scaledHit = tester.getRect(hit);
      expect(scaledHit.height, greaterThanOrEqualTo(48));
      expect(scaledHit.width, greaterThanOrEqualTo(48));
      final label = find.text('超长属性文案测试');
      _expectLabelIn(tester, label, tester.getRect(visual));
    });

    testWidgets('PillTabs 2.0x 胶囊增高、不裁字且命中区 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      Widget host(TextScaler scaler) => _app(
        Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(Tokens.s16),
            children: <Widget>[
              PillTabs(
                key: const Key('pill-tabs'),
                items: const <String>['支出', '收入'],
                selectedIndex: 0,
                onChanged: (_) {},
              ),
            ],
          ),
        ),
        scaler: scaler,
      );
      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      final tabs = find.byKey(const Key('pill-tabs'));
      final visual = find
          .descendant(of: tabs, matching: find.byType(AnimatedContainer))
          .first;
      final hit = find
          .descendant(of: tabs, matching: find.byType(InkWell))
          .first;
      final baseHeight = tester.getSize(visual).height;
      expect(baseHeight, Tokens.chipHeight);
      final baseHit = tester.getRect(hit);
      expect(baseHit.height, greaterThanOrEqualTo(48));
      expect(baseHit.width, greaterThanOrEqualTo(48));

      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.getSize(visual).height, greaterThan(baseHeight + 2));
      final scaledHit = tester.getRect(hit);
      expect(scaledHit.height, greaterThanOrEqualTo(48));
      expect(scaledHit.width, greaterThanOrEqualTo(48));
      _expectLabelIn(tester, find.text('支出'), tester.getRect(visual));
    });

    testWidgets('DetailRow 标记 2.0x 增高且不裁字', (tester) async {
      _setView(tester, const Size(393, 900));
      Widget host(TextScaler scaler) => _app(
        Scaffold(
          body: DetailRow(
            title: '午餐',
            subtitle: '今天 · 午饭',
            marks: const <String>['报销'],
            amountCents: 123400,
            amountKind: MoneyKind.expense,
          ),
        ),
        scaler: scaler,
      );
      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      final markText = find.text('报销');
      final markBox = find
          .ancestor(of: markText, matching: find.byType(Container))
          .first;
      final baseHeight = tester.getSize(markBox).height;
      expect(baseHeight, greaterThanOrEqualTo(Tokens.markHeight));
      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      final scaledHeight = tester.getSize(markBox).height;
      expect(scaledHeight, greaterThan(baseHeight + 2));
      _expectLabelIn(tester, markText, tester.getRect(markBox));
    });

    testWidgets('明细月份格 2.0x 增高、不裁字且命中区 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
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
      Widget host(TextScaler scaler) => _app(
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
        scaler: scaler,
      );
      Future<void> openMonthPicker() async {
        await tester.tap(find.text(monthTitle(now.year, now.month)));
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      await openMonthPicker();
      final monthText = find.text(two(now.month)).last;
      final baseVisual = find
          .ancestor(of: monthText, matching: find.byType(Container))
          .first;
      final baseHeight = tester.getSize(baseVisual).height;
      final ink = find
          .ancestor(of: monthText, matching: find.byType(InkWell))
          .first;
      final hit = tester.getRect(ink);
      expect(hit.width, greaterThanOrEqualTo(48));
      expect(hit.height, greaterThanOrEqualTo(48));

      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await tester.pumpAndSettle();
      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      await openMonthPicker();
      final scaledText = find.text(two(now.month)).last;
      final scaledVisual = find
          .ancestor(of: scaledText, matching: find.byType(Container))
          .first;
      expect(tester.getSize(scaledVisual).height, greaterThan(baseHeight + 2));
      final scaledInk = find
          .ancestor(of: scaledText, matching: find.byType(InkWell))
          .first;
      final scaledHit = tester.getRect(scaledInk);
      expect(scaledHit.width, greaterThanOrEqualTo(48));
      expect(scaledHit.height, greaterThanOrEqualTo(48));
      _expectLabelIn(tester, scaledText, tester.getRect(scaledVisual));
    });

    testWidgets('CreateTabs 2.0x 页签增高且不裁字', (tester) async {
      _setView(tester, const Size(393, 900));
      Widget host(TextScaler scaler) => _app(
        Scaffold(
          body: CreateTabs(
            key: const Key('create-tabs'),
            labels: const <String>['支出', '收入', '转账', '借贷'],
            selectedIndex: 0,
            onChanged: (_) {},
          ),
        ),
        scaler: scaler,
      );
      await tester.pumpWidget(host(TextScaler.noScaling));
      await tester.pumpAndSettle();
      final tabs = find.byKey(const Key('create-tabs'));
      final hit = find
          .descendant(of: tabs, matching: find.byType(InkWell))
          .first;
      final baseHeight = tester.getRect(hit).height;
      expect(baseHeight, Tokens.actionMin);

      await tester.pumpWidget(host(const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      final scaledRect = tester.getRect(hit);
      expect(scaledRect.height, greaterThan(baseHeight + 2));
      _expectLabelIn(tester, find.text('支出'), scaledRect);
    });

    testWidgets('账户表单 2.0x 保存/删除按钮增高且不裁切', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (BuildContext context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    backgroundColor: Tokens.transparent,
                    builder: (_) => AccountFormSheet(
                      bookId: 1,
                      edit: _editAccount,
                      save: (_) async {},
                    ),
                  ),
                  child: const Text('open-account'),
                ),
              ),
            ),
          ),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.tap(find.text('open-account'));
      await tester.pumpAndSettle();
      _expectButtonGrows(
        tester,
        find.widgetWithText(FilledButton, zh.save),
        zh.save,
      );
      _expectButtonGrows(
        tester,
        find.widgetWithText(TextButton, zh.deleteAccount),
        zh.deleteAccount,
      );
    });

    testWidgets('分类/分类组表单 2.0x 保存按钮增高且不裁切', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          CategoriesPage(load: (_) async => (info: _info, tree: _categoryTree)),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('午餐'));
      await tester.pumpAndSettle();
      _expectButtonGrows(
        tester,
        find
            .descendant(
              of: find.byType(PickerSheet),
              matching: find.widgetWithText(FilledButton, zh.save),
            )
            .first,
        zh.save,
      );
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('餐饮'));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('餐饮'));
      await tester.pumpAndSettle();
      _expectButtonGrows(
        tester,
        find
            .descendant(
              of: find.byType(PickerSheet),
              matching: find.widgetWithText(FilledButton, zh.save),
            )
            .first,
        zh.save,
      );
    });

    testWidgets('预算表单 2.0x 保存按钮增高且不裁切', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (BuildContext context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (_) => buildBudgetFormSheetForTest(
                      monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
                      monthText: '2026-03',
                      groups: const <CategoryGroupDto>[],
                      categories: const <CategoryDto>[],
                    ),
                  ),
                  child: const Text('open-budget'),
                ),
              ),
            ),
          ),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.tap(find.text('open-budget'));
      await tester.pumpAndSettle();
      _expectButtonGrows(
        tester,
        find.byKey(const ValueKey<String>('budget-form-save')),
        zh.save,
      );
    });
  });

  group('高频触控目标 ≥48dp', () {
    testWidgets('明细列表批量栏图标与选择框 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      final now = DateTime.now();
      final data = MonthDetailDto(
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
            }) async => data,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('餐饮').first);
      await tester.pumpAndSettle();
      for (final key in <String>['batchDelete', 'batchMore']) {
        final rect = tester.getRect(find.byKey(Key(key)));
        expect(rect.width, greaterThanOrEqualTo(48), reason: key);
        expect(rect.height, greaterThanOrEqualTo(48), reason: key);
      }
      final checkbox = find.byType(Checkbox);
      expect(checkbox, findsWidgets);
      final box = tester.getRect(checkbox.first);
      expect(box.width, greaterThanOrEqualTo(48));
      expect(box.height, greaterThanOrEqualTo(48));
    });

    testWidgets('搜索页批量删除按钮 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(id: 1)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1234,
                  incomeCents: 0,
                  matchedNetCents: 1234,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '午饭');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('searchBatchEnter')));
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.byKey(const Key('searchBatchDelete')));
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(rect.height, greaterThanOrEqualTo(48));
    });

    testWidgets('搜索页筛选芯片移除按钮 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          SearchPage(
            initialInfo: _info,
            filterDataLoader: (bookId, bookName) async =>
                const SearchFilterData(
                  accounts: <AccountDto>[
                    AccountDto(
                      id: 7,
                      name: 'VisaCard',
                      kind: 0,
                      balanceCents: 0,
                    ),
                  ],
                  tree: <CategoryGroupTreeDto>[
                    CategoryGroupTreeDto(
                      id: 1,
                      name: 'Food',
                      detailType: 0,
                      categories: <CategoryDto>[
                        CategoryDto(id: 11, groupId: 1, name: 'Coffee'),
                      ],
                    ),
                  ],
                ),
            filterCountLoader: (bookId, filter) async => 1,
            loadPage: (book, keyword, filter, limit, offset) async =>
                SearchPageDto(
                  rows: <DetailDto>[_detail(id: 1)],
                  hasMore: false,
                  totalCount: 1,
                  expenseCents: 1234,
                  incomeCents: 0,
                  matchedNetCents: 1234,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.filter_alt_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('分类'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Coffee').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('账户'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('VisaCard').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.widgetWithText(FilledButton, '查看 1 笔'));
      await tester.pumpAndSettle();
      final remove = find.byKey(const Key('searchFilterChipRemove-category'));
      expect(remove, findsOneWidget);
      final rect = tester.getRect(remove);
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(rect.height, greaterThanOrEqualTo(48));
    });

    testWidgets('回收站多选复选框 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          RecyclePage(
            bookId: 1,
            loader: () async => RecycleDto(
              details: <RecycleRowDto>[_recycleRow()],
              accounts: const <RecycleRowDto>[],
              groups: const <RecycleRowDto>[],
              categories: const <RecycleRowDto>[],
              books: const <RecycleRowDto>[],
              budgetGroups: const <RecycleRowDto>[],
              budgets: const <RecycleRowDto>[],
              cycles: const <RecycleRowDto>[],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('recycleBatchToggle')));
      await tester.pumpAndSettle();
      final checkbox = find.byType(Checkbox);
      expect(checkbox, findsOneWidget);
      final rect = tester.getRect(checkbox);
      expect(rect.width, greaterThanOrEqualTo(48));
      expect(rect.height, greaterThanOrEqualTo(48));
    });
  });

  group('R2 回归', () {
    testWidgets('账户表单 1x 窄金额右缘贴齐内容右缘', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (BuildContext context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: true,
                    backgroundColor: Tokens.transparent,
                    builder: (_) => const AccountFormSheet(bookId: 1),
                  ),
                  child: const Text('open-account'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-account'));
      await tester.pumpAndSettle();
      final label = find.text(zh.initialBalance);
      expect(label, findsOneWidget);
      final row = find.ancestor(of: label, matching: find.byType(Row)).first;
      final amount = find.descendant(of: row, matching: find.byType(Text)).last;
      final rowRect = tester.getRect(row);
      final amountRect = tester.getRect(amount);
      expect(rowRect.right - amountRect.right, lessThanOrEqualTo(0.5));
    });

    testWidgets('筛选页 PillChip 命中区 ≥48dp 且视觉胶囊仍为 32dp', (tester) async {
      _setView(tester, const Size(393, 1200));
      await tester.pumpWidget(
        _app(
          SearchFilterPage(
            initial: const SearchFilterResult(
              filter: SearchFilterDto(
                minCents: 0,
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
              bookName: '合成账本',
            ),
            loadData: (int bookId, String bookName) async =>
                const SearchFilterData(),
            loadCount: (int bookId, SearchFilterDto filter) async => 123,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(zh.moreConditions),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text(zh.moreConditions));
      await tester.pumpAndSettle();
      expect(find.byType(PillChip), findsWidgets);
      final chip = find.byType(PillChip).first;
      final hit = find
          .descendant(of: chip, matching: find.byType(InkWell))
          .first;
      final hitRect = tester.getRect(hit);
      expect(hitRect.width, greaterThanOrEqualTo(48));
      expect(hitRect.height, greaterThanOrEqualTo(48));
      final visual = find
          .descendant(of: chip, matching: find.byType(AnimatedContainer))
          .first;
      expect(tester.getSize(visual).height, Tokens.chipHeight);
    });

    testWidgets('记一笔常用分类 gridChip 填满四列单元宽且命中区 ≥48dp', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(CreatePage(dataSource: _FakeCreateSource())),
      );
      await tester.pumpAndSettle();
      final visual = find
          .ancestor(
            of: find.text('午餐'),
            matching: find.byType(AnimatedContainer),
          )
          .first;
      final hit = find
          .ancestor(of: visual, matching: find.byType(InkWell))
          .first;
      final row = find.ancestor(of: visual, matching: find.byType(Row)).first;
      final cellWidth = (tester.getSize(row).width - 3 * Tokens.s8) / 4;
      final hitRect = tester.getRect(hit);
      final visualRect = tester.getRect(visual);
      expect(hitRect.width, greaterThanOrEqualTo(48));
      expect(hitRect.height, greaterThanOrEqualTo(48));
      expect(hitRect.width, closeTo(cellWidth, 0.5));
      expect(visualRect.width, greaterThan(70));
      expect(visualRect.width, closeTo(cellWidth, 0.5));
      expect(visualRect.width, greaterThan(visualRect.height * 2));
      expect(visualRect.height, Tokens.chipHeight);
    });

    testWidgets('记一笔常用分类 gridChip 2.0x 填满单元宽且不溢出/不裁字', (tester) async {
      _setView(tester, const Size(393, 900));
      await tester.pumpWidget(
        _app(
          CreatePage(dataSource: _FakeCreateSource()),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final label = find.text('午餐');
      final visual = find
          .ancestor(of: label, matching: find.byType(AnimatedContainer))
          .first;
      final hit = find
          .ancestor(of: visual, matching: find.byType(InkWell))
          .first;
      final row = find.ancestor(of: visual, matching: find.byType(Row)).first;
      final cellWidth = (tester.getSize(row).width - 3 * Tokens.s8) / 4;
      final hitRect = tester.getRect(hit);
      final visualRect = tester.getRect(visual);
      expect(hitRect.width, greaterThanOrEqualTo(48));
      expect(hitRect.height, greaterThanOrEqualTo(48));
      expect(visualRect.width, closeTo(cellWidth, 0.5));
      expect(visualRect.height, greaterThanOrEqualTo(Tokens.chipHeight));
      final paragraphFinder = find.descendant(
        of: visual,
        matching: find.byType(RichText),
      );
      final paragraph = tester.renderObject<RenderParagraph>(paragraphFinder);
      expect(paragraph.didExceedMaxLines, isFalse);
      final textRect = tester.getRect(paragraphFinder);
      expect(textRect.left, greaterThanOrEqualTo(visualRect.left));
      expect(textRect.right, lessThanOrEqualTo(visualRect.right));
      expect(textRect.top, greaterThanOrEqualTo(visualRect.top));
      expect(textRect.bottom, lessThanOrEqualTo(visualRect.bottom));
    });
  });

  group('WP-15 fix2：320dp + 系统 2.0x 真实文本可见性', () {
    testWidgets('320dp + 2.0x 常用分类 gridChip 中英文文字可见且不裁切', (tester) async {
      _setView(tester, const Size(320, 640));
      final cases = <({Locale locale, List<String> names})>[
        (
          locale: const Locale('zh'),
          names: <String>['早餐', '午餐', '晚餐', '夜宵', '买菜', '饮料', '水果', '下馆子'],
        ),
        (
          locale: const Locale('en'),
          names: <String>[
            'Food',
            'Rent',
            'Bus',
            'Fun',
            'Bills',
            'Tea',
            'Fruit',
            'Misc',
          ],
        ),
      ];
      for (final testCase in cases) {
        await tester.pumpWidget(
          _app(
            CreatePage(
              key: ValueKey<String>('create-${testCase.locale}'),
              dataSource: _FakeCreateSource(
                categories: <CategoryDto>[
                  for (var i = 0; i < testCase.names.length; i++)
                    CategoryDto(
                      id: 100 + i,
                      groupId: 10,
                      name: testCase.names[i],
                    ),
                ],
              ),
            ),
            scaler: const TextScaler.linear(2.0),
            locale: testCase.locale,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '${testCase.locale}');
        _expectAllCategoriesHeader(
          tester,
          testCase.locale.languageCode == 'en' ? const RstarStringsEn() : zh,
        );
        for (final name in testCase.names) {
          final label = find.descendant(
            of: find.byType(AnimatedContainer),
            matching: find.text(name),
          );
          expect(label, findsOneWidget, reason: name);
          final visual = find
              .ancestor(of: label, matching: find.byType(AnimatedContainer))
              .first;
          final hit = find
              .ancestor(of: visual, matching: find.byType(InkWell))
              .first;
          final row = find
              .ancestor(of: visual, matching: find.byType(Row))
              .first;
          final cellWidth = (tester.getSize(row).width - 3 * Tokens.s8) / 4;
          final hitRect = tester.getRect(hit);
          final visualRect = tester.getRect(visual);
          expect(
            hitRect.width,
            greaterThanOrEqualTo(Tokens.touchTarget),
            reason: '$name 命中区宽',
          );
          expect(
            hitRect.height,
            greaterThanOrEqualTo(Tokens.touchTarget),
            reason: '$name 命中区高',
          );
          expect(hitRect.width, closeTo(cellWidth, 0.5), reason: name);
          expect(visualRect.width, closeTo(cellWidth, 0.5), reason: name);
          expect(
            visualRect.height,
            greaterThan(Tokens.chipHeight),
            reason: '$name 胶囊高度应随 2.0x 字号增长',
          );
          final paragraphFinder = find.descendant(
            of: visual,
            matching: find.byType(RichText),
          );
          final paragraph = tester.renderObject<RenderParagraph>(
            paragraphFinder,
          );
          expect(paragraph.text.toPlainText(), name);
          expect(paragraph.size.width, greaterThan(0), reason: '$name 宽度');
          expect(paragraph.size.height, greaterThan(0), reason: '$name 高度');
          final boxes = paragraph.getBoxesForSelection(
            TextSelection(
              baseOffset: 0,
              extentOffset: paragraph.text.toPlainText().length,
            ),
          );
          expect(boxes, isNotEmpty, reason: '$name 应有可见字形');
          expect(
            boxes.any((b) => b.right > b.left && b.bottom > b.top),
            isTrue,
            reason: '$name 字形尺寸应大于 0',
          );
          final textRect = tester.getRect(paragraphFinder);
          expect(textRect.width, greaterThan(0), reason: '$name 文本矩形宽');
          expect(textRect.height, greaterThan(0), reason: '$name 文本矩形高');
          expect(
            textRect.left,
            greaterThanOrEqualTo(visualRect.left),
            reason: name,
          );
          expect(
            textRect.right,
            lessThanOrEqualTo(visualRect.right),
            reason: name,
          );
          expect(
            textRect.top,
            greaterThanOrEqualTo(visualRect.top),
            reason: name,
          );
          expect(
            textRect.bottom,
            lessThanOrEqualTo(visualRect.bottom),
            reason: name,
          );
          for (final box in boxes) {
            expect(box.left, greaterThanOrEqualTo(0), reason: name);
            expect(
              box.right,
              lessThanOrEqualTo(paragraph.size.width + 0.01),
              reason: name,
            );
            expect(box.top, greaterThanOrEqualTo(0), reason: name);
            expect(
              box.bottom,
              lessThanOrEqualTo(paragraph.size.height + 0.01),
              reason: name,
            );
          }
        }
      }
    });

    testWidgets('393dp 1.0x 常用分类标题行按钮贴右且文本完整（中英文）', (tester) async {
      _setView(tester, const Size(393, 900));
      for (final locale in <Locale>[const Locale('zh'), const Locale('en')]) {
        await tester.pumpWidget(
          _app(
            CreatePage(
              key: ValueKey<String>('create-393-${locale.languageCode}'),
              dataSource: _FakeCreateSource(),
            ),
            locale: locale,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: locale.languageCode);
        _expectAllCategoriesHeader(
          tester,
          locale.languageCode == 'en' ? const RstarStringsEn() : zh,
        );
      }
    });

    testWidgets('英文 320dp + 2.0x 首页日期摘要完整可见且不被 FAB 遮挡', (tester) async {
      _setView(tester, const Size(320, 640));
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => _homeSnapshotFix2(),
            ),
            floatingActionButton: FloatingActionButton(
              onPressed: () {},
              child: const Icon(Icons.add),
            ),
          ),
          scaler: const TextScaler.linear(2.0),
          locale: const Locale('en'),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final today = find
          .ancestor(
            of: find.byIcon(Icons.calendar_month_outlined),
            matching: find.byType(AppCard),
          )
          .first;
      expect(today, findsOneWidget);
      final fabRect = tester.getRect(find.byType(FloatingActionButton));
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      final cardBefore = tester.getRect(today);
      // 滚动今日卡，使其底边与 FAB 底边对齐，复现真机卡片滚到 FAB 下方的场景。
      final target =
          (scrollable.position.pixels + cardBefore.bottom - fabRect.bottom)
              .clamp(0.0, scrollable.position.maxScrollExtent);
      scrollable.position.jumpTo(target);
      await tester.pumpAndSettle();
      final cardRect = tester.getRect(today);
      final viewHeight = tester.view.physicalSize.height;
      expect(cardRect.top, greaterThanOrEqualTo(0));
      expect(cardRect.bottom, lessThanOrEqualTo(viewHeight));
      expect(cardRect.bottom, greaterThan(fabRect.top));
      expect(cardRect.top, lessThan(fabRect.bottom));
      final inc = find.descendant(of: today, matching: find.text('Inc'));
      final exp = find.descendant(of: today, matching: find.text('Exp'));
      final amounts = find.descendant(of: today, matching: find.text('0.00'));
      expect(inc, findsOneWidget);
      expect(exp, findsOneWidget);
      expect(amounts, findsNWidgets(2));
      final summaryTexts = <Finder>[inc, exp, amounts.at(0), amounts.at(1)];
      for (final finder in summaryTexts) {
        final rect = tester.getRect(finder);
        expect(rect.width, greaterThan(0), reason: '$finder 宽');
        expect(rect.height, greaterThan(0), reason: '$finder 高');
        expect(
          rect.left,
          greaterThanOrEqualTo(cardRect.left),
          reason: '$finder',
        );
        expect(rect.top, greaterThanOrEqualTo(cardRect.top), reason: '$finder');
        expect(
          rect.right,
          lessThanOrEqualTo(cardRect.right),
          reason: '$finder',
        );
        expect(
          rect.bottom,
          lessThanOrEqualTo(cardRect.bottom),
          reason: '$finder',
        );
        expect(
          rect.overlaps(fabRect),
          isFalse,
          reason: '$finder 被 FAB 遮挡: $rect vs $fabRect',
        );
      }
      final paragraphs = find.descendant(
        of: today,
        matching: find.byType(RichText),
      );
      expect(paragraphs, findsWidgets);
      for (final element in paragraphs.evaluate()) {
        final finder = find.byElementPredicate(
          (Element e) => identical(e, element),
        );
        final rect = tester.getRect(finder);
        final text = (element.widget as RichText).text.toPlainText();
        expect(rect.left, greaterThanOrEqualTo(cardRect.left), reason: text);
        expect(rect.top, greaterThanOrEqualTo(cardRect.top), reason: text);
        expect(rect.right, lessThanOrEqualTo(cardRect.right), reason: text);
        expect(rect.bottom, lessThanOrEqualTo(cardRect.bottom), reason: text);
        expect(
          rect.overlaps(fabRect),
          isFalse,
          reason: '$text 被 FAB 遮挡: $rect vs $fabRect',
        );
      }
    });

    testWidgets('中文 320dp + 2.0x 首页日期摘要完整可见且不被 FAB 遮挡', (tester) async {
      _setView(tester, const Size(320, 640));
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: HomePage(
              key: UniqueKey(),
              bookId: 1,
              loadSnapshot: () async => _homeSnapshotFix2(),
            ),
            floatingActionButton: FloatingActionButton(
              onPressed: () {},
              child: const Icon(Icons.add),
            ),
          ),
          scaler: const TextScaler.linear(2.0),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final today = find
          .ancestor(
            of: find.byIcon(Icons.calendar_month_outlined),
            matching: find.byType(AppCard),
          )
          .first;
      final fabRect = tester.getRect(find.byType(FloatingActionButton));
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      final cardBefore = tester.getRect(today);
      final target =
          (scrollable.position.pixels + cardBefore.bottom - fabRect.bottom)
              .clamp(0.0, scrollable.position.maxScrollExtent);
      scrollable.position.jumpTo(target);
      await tester.pumpAndSettle();
      final cardRect = tester.getRect(today);
      expect(cardRect.bottom, greaterThan(fabRect.top));
      expect(cardRect.top, lessThan(fabRect.bottom));
      final income = find.descendant(
        of: today,
        matching: find.text(zh.incomeShort),
      );
      final expense = find.descendant(
        of: today,
        matching: find.text(zh.expenseShort),
      );
      final amounts = find.descendant(of: today, matching: find.text('0.00'));
      expect(income, findsOneWidget);
      expect(expense, findsOneWidget);
      expect(amounts, findsNWidgets(2));
      for (final finder in <Finder>[
        income,
        expense,
        amounts.at(0),
        amounts.at(1),
      ]) {
        final rect = tester.getRect(finder);
        expect(rect.width, greaterThan(0));
        expect(rect.height, greaterThan(0));
        expect(rect.left, greaterThanOrEqualTo(cardRect.left));
        expect(rect.top, greaterThanOrEqualTo(cardRect.top));
        expect(rect.right, lessThanOrEqualTo(cardRect.right));
        expect(rect.bottom, lessThanOrEqualTo(cardRect.bottom));
        expect(rect.overlaps(fabRect), isFalse, reason: '$finder vs $fabRect');
      }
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
