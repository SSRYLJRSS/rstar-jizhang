// UI-09 回归：报销页的流程状态语义与真实空态动作。
//
// 依据 v5 迁移期页面规格与工作包（内部文档已清理）：
// - 待报销 / 已报销分组清晰，用流程状态文字徽标 + 状态色，不用普通支出红代替状态；
// - 金额仍为整数分原值，不因状态改口径；
// - 空态提供真实动作（去记一笔 / 查看待报销）。
//
// 通过注入 loader 提供合成明细，不触达 bridge 与真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/amount_palette.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/pages/reimburse_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

/// 合成明细（仅测试字段，金额为分）。
DetailDto _detail({
  required int id,
  required int bxState,
  String category = 'Lunch',
  int amount = 2350,
  String account = 'Cash wallet',
  String currencyNote = '',
  String remark = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
  amountCents: amount,
  sign: '-',
  categoryName: category,
  accountName: account,
  remark: remark,
  groupId: 1,
  categoryId: 1,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: currencyNote,
  fromSrc: 0,
  bxState: bxState,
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

ReimbursePageDto _pendingPage(
  List<DetailDto> rows, {
  int totalCents = 0,
  int totalCount = 0,
}) => ReimbursePageDto(
  rows: rows,
  totalCents: totalCents,
  hasMore: false,
  totalCount: totalCount,
);

SearchPageDto _donePage(
  List<DetailDto> rows, {
  int totalAmount = 0,
  int totalCount = 0,
}) => SearchPageDto(
  rows: rows,
  hasMore: false,
  totalCount: totalCount,
  expenseCents: 0,
  incomeCents: 0,
  matchedNetCents: totalAmount,
);

Widget _app(ReimbursePage page, {double textScale = 1}) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  home: Builder(
    builder: (BuildContext context) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: page,
    ),
  ),
);

void main() {
  group('报销 · 流程状态语义', () {
    testWidgets('待报销与已报销各有文字徽标，金额不再套用支出红', (tester) async {
      final pending = _detail(id: 1, bxState: 1, category: 'Lunch');
      final done = _detail(id: 2, bxState: 2, category: 'Taxi', amount: 4000);
      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            loadPending: (book, limit, offset) async => _pendingPage(
              <DetailDto>[pending],
              totalCents: 2350,
              totalCount: 1,
            ),
            loadDone: (book, filter, limit, offset) async =>
                _donePage(<DetailDto>[done], totalAmount: 4000, totalCount: 1),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 待报销：文字徽标「Pending」+ 警示色
      final pendingBadge = tester.widget<Text>(
        find.descendant(
          of: find.byKey(bxBadgeKey(1)),
          matching: find.byType(Text),
        ),
      );
      expect(pendingBadge.data, 'Pending');
      expect(pendingBadge.style?.color, Tokens.warnLight);
      // 金额为中性色（不把支出红当作待报销状态）
      final pendingMoney = tester.widgetList<MoneyText>(
        find.descendant(
          of: find.byKey(bxRowKey(1)),
          matching: find.byType(MoneyText),
        ),
      );
      expect(pendingMoney, isNotEmpty);
      expect(
        pendingMoney.every((money) => money.kind == MoneyKind.neutral),
        isTrue,
      );

      // 合计与行金额都贴右：右缘落在同一竖线（卡片右缘减内边距）。
      final pendingCard = tester.getRect(find.byKey(bxPendingTotalKey));
      final contentRight = pendingCard.right - Tokens.s16;
      final pendingTotalMoney = tester.getRect(
        find.descendant(
          of: find.byKey(bxPendingTotalKey),
          matching: find.byType(MoneyText),
        ),
      );
      final pendingRowMoney = tester.getRect(
        find.descendant(
          of: find.byKey(bxRowKey(1)),
          matching: find.byType(MoneyText),
        ),
      );
      expect(pendingTotalMoney.right, closeTo(contentRight, 0.5));
      expect(pendingRowMoney.right, closeTo(contentRight, 0.5));

      // 底栏紧凑胶囊：左状态徽标与右主色按钮同行；整卡压到约 100dp。
      final pendingAction = find.widgetWithText(
        FilledButton,
        'Mark reimbursed',
      );
      expect(pendingAction, findsOneWidget);
      expect(
        tester.getSize(find.byKey(bxRowKey(1))).height,
        lessThanOrEqualTo(120),
      );
      expect(
        tester.getCenter(find.byKey(bxBadgeKey(1))).dy,
        closeTo(tester.getCenter(pendingAction).dy, 1),
      );

      // 切到已报销页签
      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();

      final doneBadge = tester.widget<Text>(
        find.descendant(
          of: find.byKey(bxBadgeKey(2)),
          matching: find.byType(Text),
        ),
      );
      expect(doneBadge.data, 'Reimbursed');
      final income = buildLightTheme().extension<AmountPalette>()!.income;
      expect(doneBadge.style?.color, income);
      final doneMoney = tester.widgetList<MoneyText>(
        find.descendant(
          of: find.byKey(bxRowKey(2)),
          matching: find.byType(MoneyText),
        ),
      );
      expect(doneMoney, isNotEmpty);
      expect(
        doneMoney.every((money) => money.kind == MoneyKind.neutral),
        isTrue,
      );
      // 全量合计仍来自 DTO（不是本页求和）
      expect(find.byKey(bxDoneTotalKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(bxDoneTotalKey),
          matching: find.text('40.00'),
        ),
        findsOneWidget,
      );

      // 已报销底栏：细描边胶囊「取消报销」带撤销图标；合计/行金额同竖线贴右。
      final doneAction = find.widgetWithText(OutlinedButton, 'Cancel');
      expect(doneAction, findsOneWidget);
      expect(
        find.descendant(of: doneAction, matching: find.byIcon(Icons.undo)),
        findsOneWidget,
      );
      expect(
        tester.getCenter(find.byKey(bxBadgeKey(2))).dy,
        closeTo(tester.getCenter(doneAction).dy, 1),
      );
      final doneCard = tester.getRect(find.byKey(bxDoneTotalKey));
      final doneContentRight = doneCard.right - Tokens.s16;
      expect(
        tester
            .getRect(
              find.descendant(
                of: find.byKey(bxDoneTotalKey),
                matching: find.byType(MoneyText),
              ),
            )
            .right,
        closeTo(doneContentRight, 0.5),
      );
      expect(
        tester
            .getRect(
              find.descendant(
                of: find.byKey(bxRowKey(2)),
                matching: find.byType(MoneyText),
              ),
            )
            .right,
        closeTo(doneContentRight, 0.5),
      );
      expect(
        tester.getSize(find.byKey(bxRowKey(2))).height,
        lessThanOrEqualTo(120),
      );
    });
  });

  group('报销 · 空态真实动作', () {
    testWidgets('待报销空态提供「去记一笔」', (tester) async {
      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            loadPending: (book, limit, offset) async =>
                _pendingPage(const <DetailDto>[]),
            loadDone: (book, filter, limit, offset) async =>
                _donePage(const <DetailDto>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Nothing pending'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Add an entry'), findsOneWidget);
    });

    testWidgets('已报销空态在有待报销时提供「查看待报销」并真实切换', (tester) async {
      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            loadPending: (book, limit, offset) async => _pendingPage(
              <DetailDto>[_detail(id: 1, bxState: 1)],
              totalCents: 2350,
              totalCount: 1,
            ),
            loadDone: (book, filter, limit, offset) async =>
                _donePage(const <DetailDto>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Tab).at(1));
      await tester.pumpAndSettle();
      expect(find.text('Nothing reimbursed yet'), findsOneWidget);

      final viewPending = find.widgetWithText(OutlinedButton, 'View pending');
      expect(viewPending, findsOneWidget);
      await tester.tap(viewPending);
      await tester.pumpAndSettle();

      // 已切回待报销页签，行可见
      expect(find.byKey(bxRowKey(1)), findsOneWidget);
    });
  });

  group('报销 · 窄屏', () {
    testWidgets('320dp 下长分类名与大额金额不横向溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _app(
          ReimbursePage(
            initialBookId: 1,
            loadPending: (book, limit, offset) async => _pendingPage(
              <DetailDto>[
                _detail(
                  id: 1,
                  bxState: 1,
                  category: 'A very long reimbursement category name',
                  amount: 999999999,
                  account: 'A very long account name',
                ),
              ],
              totalCents: 999999999,
              totalCount: 1,
            ),
            loadDone: (book, filter, limit, offset) async =>
                _donePage(const <DetailDto>[]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    for (final (double width, double textScale) in <(double, double)>[
      (320, 1),
      (390, 1),
      (320, 2),
      (390, 2),
    ]) {
      testWidgets('${width.toInt()}dp ${textScale}x 字号：两栏长文案与大额均无溢出', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final pending = _detail(
          id: 1,
          bxState: 1,
          category: 'A very long reimbursement category name',
          amount: 999999999,
          account: 'A very long account name',
          remark: 'A very long remark that should wrap at most two lines',
        );
        final done = _detail(
          id: 2,
          bxState: 2,
          category: 'Another very long reimbursement category',
          amount: 987654321,
          account: 'Another very long account name',
          remark: 'Another long reimbursement remark for layout coverage',
        );
        await tester.pumpWidget(
          _app(
            ReimbursePage(
              initialBookId: 1,
              loadPending: (book, limit, offset) async => _pendingPage(
                <DetailDto>[pending],
                totalCents: 999999999,
                totalCount: 1,
              ),
              loadDone: (book, filter, limit, offset) async => _donePage(
                <DetailDto>[done],
                totalAmount: 987654321,
                totalCount: 1,
              ),
            ),
            textScale: textScale,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.tap(find.byType(Tab).at(1));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  });

  testWidgets('报销行不展示旧外币备注 currencyNote，金额仍为纯数字', (tester) async {
    await tester.pumpWidget(
      _app(
        ReimbursePage(
          initialBookId: 1,
          loadPending: (book, limit, offset) async => _pendingPage(
            <DetailDto>[
              _detail(
                id: 1,
                bxState: 1,
                category: 'Lunch',
                amount: 2350,
                currencyNote: 'USD 100 @ 7.1 legacy',
              ),
            ],
            totalCents: 2350,
            totalCount: 1,
          ),
          loadDone: (book, filter, limit, offset) async =>
              _donePage(const <DetailDto>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('USD 100'), findsNothing);
    expect(find.textContaining('7.1'), findsNothing);
    expect(find.text('23.50'), findsWidgets);
    expect(find.textContaining('¥'), findsNothing);
  });

  testWidgets('已报销徽标固定收入绿：不随红涨绿跌互换，深色取 incomeDark', (tester) async {
    final cases = <(ThemeData, Color)>[
      (buildLightTheme(swapAmountColors: true), Tokens.incomeLight),
      (buildDarkTheme(swapAmountColors: true), Tokens.incomeDark),
    ];
    for (final (theme, expected) in cases) {
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey<Brightness>(theme.brightness),
          theme: theme,
          themeAnimationDuration: Duration.zero,
          home: const Scaffold(
            body: Center(child: ReimburseStatusBadge(done: true)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byType(ReimburseStatusBadge),
          matching: find.byType(Text),
        ),
      );
      expect(text.style?.color, expected);
    }
  });

  testWidgets('去记一笔直达待报销入口的 CreatePage（支出档 + initialBxState=1）', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        ReimbursePage(
          initialBookId: 1,
          loadPending: (book, limit, offset) async =>
              _pendingPage(const <DetailDto>[]),
          loadDone: (book, filter, limit, offset) async =>
              _donePage(const <DetailDto>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Add an entry'));
    // 默认 CreatePage 会尝试打开真实库（widget 测试无 bridge 插件），
    // 只推进路由动画并核对入口参数，不等加载完成。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final page = tester.widget<CreatePage>(find.byType(CreatePage));
    expect(page.initialKind, EntryKind.expense);
    expect(page.initialBxState, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('待报销入口保存 bxState=1，返回后待报销页签出现新行', (tester) async {
    final source = _ReimburseCreateSource();
    var pendingCalls = 0;
    await tester.pumpWidget(
      _app(
        ReimbursePage(
          initialBookId: 1,
          openCreate: (BuildContext ctx) => Navigator.of(ctx).push<bool>(
            MaterialPageRoute<bool>(
              builder: (_) => CreatePage(
                initialKind: EntryKind.expense,
                initialBxState: 1,
                dataSource: source,
              ),
            ),
          ),
          loadPending: (book, limit, offset) async {
            pendingCalls++;
            final input = source.lastSave;
            if (input == null) return _pendingPage(const <DetailDto>[]);
            return _pendingPage(
              <DetailDto>[
                _detail(
                  id: 7,
                  bxState: input.bxState ?? 0,
                  amount: input.amountCents,
                ),
              ],
              totalCents: input.amountCents,
              totalCount: 1,
            );
          },
          loadDone: (book, filter, limit, offset) async =>
              _donePage(const <DetailDto>[]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(pendingCalls, 1);

    await tester.tap(find.widgetWithText(FilledButton, 'Add an entry'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('create.pendingReimburseBanner')),
      findsOneWidget,
    );

    // 输入 12.00 后保存。
    final pad = find.byType(KeyPad);
    await tester.tap(find.descendant(of: pad, matching: find.text('1')));
    await tester.tap(find.descendant(of: pad, matching: find.text('2')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: pad, matching: find.text('Confirm')));
    await tester.pumpAndSettle();

    expect(source.lastSave, isNotNull);
    expect(source.lastSave!.bxState, 1, reason: '待报销入口保存必须落 bx_state=1');
    expect(source.lastSave!.detailType, 0);
    expect(source.lastSave!.amountCents, 1200);

    await tester.pumpAndSettle();
    expect(pendingCalls, 2, reason: '返回后刷新待报销列表');
    expect(find.byKey(bxRowKey(7)), findsOneWidget);
  });
}

/// 待报销入口 widget 回归用最小数据源（合成数据，不触碰 bridge）。
class _ReimburseCreateSource implements CreateDataSource {
  DetailSaveInput? lastSave;
  final Map<String, String> configs = <String, String>{};

  static const AppInfo _info = AppInfo(
    bookId: 1,
    bookName: 'Book',
    currencyId: 0,
    monthStart: 1,
    displayCurrencyCode: 'CNY',
    displayCurrencySymbol: '¥',
    displayCurrencyDecimals: 2,
    currencyAudit: 0,
    legacyAuditReadOnly: false,
    pendingMigration: false,
  );

  static const List<BookDto> _books = <BookDto>[
    BookDto(
      id: 1,
      name: 'Book',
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
  ];

  static const List<CategoryGroupTreeDto> _expenseTree = <CategoryGroupTreeDto>[
    CategoryGroupTreeDto(
      id: 10,
      name: 'Food',
      detailType: 0,
      categories: <CategoryDto>[
        CategoryDto(id: 100, groupId: 10, name: 'Lunch'),
      ],
    ),
  ];

  @override
  Future<AppInfo> openDatabase() async => _info;

  @override
  Future<AppInfo> switchToBook(int bookId) async => _info;

  @override
  Future<DetailDto> loadDetail(int id) async =>
      throw UnimplementedError('new create flow only');

  @override
  Future<List<BookDto>> loadBooks() async => _books;

  @override
  Future<List<MemberDto>> loadMembers(int bookId) async => const <MemberDto>[];

  @override
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10}) async =>
      const <String>[];

  @override
  Future<List<AccountDto>> loadAccounts(int bookId) async => const <AccountDto>[
    AccountDto(id: 1, name: 'Cash', kind: 0, balanceCents: 0),
  ];

  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) async =>
      const <CategoryGroupDto>[
        CategoryGroupDto(id: 10, name: 'Food', detailType: 0),
      ];

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) async => storageType == 0 ? _expenseTree : const <CategoryGroupTreeDto>[];

  @override
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId) async =>
      const <CategoryDto>[CategoryDto(id: 100, groupId: 10, name: 'Lunch')];

  @override
  Future<int> insertGroup(int bookId, int detailType, String name) async => 99;

  @override
  Future<int> insertCategory(int bookId, int groupId, String name) async => 98;

  @override
  Future<List<CategoryStyleDto>> loadCategoryStyles(int bookId) async =>
      const <CategoryStyleDto>[];

  @override
  Future<String> loadConfig(String key) async => configs[key] ?? '';

  @override
  Future<void> saveConfig(String key, String value) async {
    configs[key] = value;
  }

  @override
  Future<int> saveDetail(DetailSaveInput input) async {
    lastSave = input;
    return 7;
  }

  @override
  Future<List<TemplateDto>> loadTemplates(int bookId) async =>
      const <TemplateDto>[];

  @override
  Future<int> saveTemplate(TemplateSaveInput input) async => 99;

  @override
  Future<int> saveTemplateFromDetail(int detailId, String name) async => 99;

  @override
  Future<void> deleteTemplate(int id) async {}

  @override
  Future<List<RefundDto>> loadDetailRefunds(int parentId) async =>
      const <RefundDto>[];

  @override
  Future<int> saveDetailRefund(RefundSaveInput input) async => 99;

  @override
  Future<void> deleteDetailRefund(int id) async {}

  @override
  Future<List<DetailDto>> loadComboParts(int detailId) async =>
      const <DetailDto>[];

  @override
  Future<List<int>> saveCombo(ComboSaveInput input) async => const <int>[];

  @override
  Future<void> deleteCombo(int groupId) async {}
}
