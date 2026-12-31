// WP-10 回归：跨账本编辑（A08）、组合边界（CT-02/A09/B05/CT-20）、模板映射置 0（A06）、
// 再记白名单与 Toast（B08/UX-02a）、复制/防误退/删除（B05/UX-07a）、转账与收入报销（B09/UI-03）、
// 计算器（UX-09a/B11-1）、记账纯 Bug、按账本默认账户（A15）、成员校验与 initialAccountId。
//
// 全部使用合成数据，不触碰真实账单、Rust 或网络。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/create/calculator_sheet.dart';
import 'package:rstar_flutter/src/pages/create/combo_account_sheet.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create/refund_sheet.dart';
import 'package:rstar_flutter/src/pages/create/template_sheet.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/pages/create_settings_page.dart';
import 'package:rstar_flutter/src/pages/members_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const CurrencyInfo _cny = CurrencyInfo(
  id: 0,
  code: 'CNY',
  symbol: '¥',
  decimals: 2,
);

const CurrencyInfo _jpy = CurrencyInfo(
  id: 4,
  code: 'JPY',
  symbol: 'JP¥',
  decimals: 0,
);

const AppInfo _cnyAppInfo = AppInfo(
  bookId: 1,
  bookName: '人民币账本',
  currencyId: 0,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

const List<BookDto> _twoBooks = <BookDto>[
  BookDto(
    id: 1,
    name: '人民币账本',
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
  BookDto(
    id: 2,
    name: '日元旅行',
    currencyId: 4,
    currencyCode: 'JPY',
    monthStart: 1,
    icon: '',
    isCurrent: false,
    displayCurrencyCode: 'JPY',
    displayCurrencySymbol: 'JP¥',
    displayCurrencyDecimals: 0,
    currencyAudit: 0,
    legacyAuditReadOnly: false,
  ),
];

const List<AccountDto> _book1Accounts = <AccountDto>[
  AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
  AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 20000),
];

const List<AccountDto> _book2Accounts = <AccountDto>[
  AccountDto(id: 21, name: 'Suica', kind: 5, balanceCents: 50000),
  AccountDto(id: 22, name: '日元现金', kind: 0, balanceCents: 100000),
];

const List<MemberDto> _book1Members = <MemberDto>[
  MemberDto(
    id: 1,
    bookId: 1,
    name: '甲',
    isDefault: true,
    avatarPath: '',
    deleted: false,
  ),
];

CategoryDto _cat(int id, int groupId, String name) =>
    CategoryDto(id: id, groupId: groupId, name: name);

DetailDto _makeDetail({
  int id = 10,
  int bookId = 1,
  int detailType = 0,
  int amountCents = 1234,
  int groupId = 10,
  int categoryId = 100,
  int accountId = 1,
  int targetAccountId = 0,
  int? timeMs,
  String remark = '测试备注',
  int bxState = 0,
  bool includeInBudget = true,
  bool budgetExclude = false,
  bool paid = true,
  int dueDateMs = 0,
  int preferentialCents = 0,
  int feeCents = 0,
  int refundCents = 0,
  int comboGroupId = 0,
  String address = '',
  String imgJson = '',
  int counterpartyMemberId = 0,
}) => DetailDto(
  id: id,
  bookId: bookId,
  detailType: detailType,
  timeMs: timeMs ?? DateTime(2026, 12, 10, 14, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: detailType == 1 ? '+' : (detailType == 2 ? '⇄' : '-'),
  categoryName: '餐饮',
  accountName: '现金',
  remark: remark,
  groupId: groupId,
  categoryId: categoryId,
  accountId: accountId,
  targetAccountId: targetAccountId,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: bxState,
  counterpartyMemberId: counterpartyMemberId,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
  preferentialCents: preferentialCents,
  refundCents: refundCents,
  comboGroupId: comboGroupId,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: feeCents,
  includeInBudget: includeInBudget,
  budgetExclude: budgetExclude,
  countsInRegularStats: true,
  paid: paid,
  dueDateMs: dueDateMs,
  checked: false,
  address: address,
  imgJson: imgJson,
  photoCount: imgJson.isEmpty ? 0 : 1,
  linkId: 0,
);

class _FakeSource implements CreateDataSource {
  _FakeSource({
    this.editDetail,
    this.comboParts = const <DetailDto>[],
    this.templates = const <TemplateDto>[],
    this.books = _twoBooks,
    this.emptyCategoriesForBook,
    this.accountsOverride,
    this.switchResults,
    Map<String, String>? configs,
  }) : configs = configs ?? <String, String>{};

  final DetailDto? editDetail;
  final List<DetailDto> comboParts;
  final List<TemplateDto> templates;
  final List<BookDto> books;
  final int? emptyCategoriesForBook;
  final List<AccountDto>? accountsOverride;
  final Map<int, AppInfo>? switchResults;
  final Map<String, String> configs;

  int switchBookCalls = 0;
  int saveCount = 0;
  DetailSaveInput? lastSave;
  ComboSaveInput? lastComboSave;
  final List<int> deletedCombos = <int>[];
  final List<int> loadedBooksForAccounts = <int>[];
  final List<int> loadedBooksForCategories = <int>[];

  List<AccountDto> _accountsFor(int bookId) =>
      accountsOverride ?? (bookId == 2 ? _book2Accounts : _book1Accounts);

  List<CategoryGroupTreeDto> _treeFor(int bookId, int type) {
    if (emptyCategoriesForBook == bookId) {
      return const <CategoryGroupTreeDto>[];
    }
    if (bookId == 2) {
      return <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 210,
          name: '旅行',
          detailType: type,
          categories: <CategoryDto>[_cat(2100, 210, '拉面')],
        ),
      ];
    }
    if (type == 1) {
      return <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 20,
          name: '收入',
          detailType: 1,
          categories: <CategoryDto>[_cat(300, 20, '工资')],
        ),
      ];
    }
    if (type == 3) {
      return <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 30,
          name: '借贷',
          detailType: 3,
          categories: <CategoryDto>[_cat(400, 30, '借出')],
        ),
      ];
    }
    return <CategoryGroupTreeDto>[
      CategoryGroupTreeDto(
        id: 10,
        name: '餐饮',
        detailType: 0,
        categories: <CategoryDto>[_cat(100, 10, '早餐'), _cat(101, 10, '午餐')],
      ),
    ];
  }

  @override
  Future<AppInfo> openDatabase() async => _cnyAppInfo;

  @override
  Future<AppInfo> switchToBook(int bookId) async {
    switchBookCalls += 1;
    final next = switchResults?[bookId];
    if (next != null) return next;
    throw StateError('WP-10/A08 forbid switchToBook in edit mode');
  }

  @override
  Future<DetailDto> loadDetail(int id) async => editDetail!;

  @override
  Future<List<BookDto>> loadBooks() async => books;

  @override
  Future<List<MemberDto>> loadMembers(int bookId) async =>
      bookId == 1 ? _book1Members : const <MemberDto>[];

  @override
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10}) async =>
      const <String>[];

  @override
  Future<List<AccountDto>> loadAccounts(int bookId) async {
    loadedBooksForAccounts.add(bookId);
    return _accountsFor(bookId);
  }

  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) async =>
      <CategoryGroupDto>[
        for (final g in _treeFor(bookId, detailType))
          CategoryGroupDto(id: g.id, name: g.name, detailType: detailType),
      ];

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) async {
    loadedBooksForCategories.add(bookId);
    return _treeFor(bookId, storageType);
  }

  @override
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId) async {
    for (final bookId in const <int>[1, 2]) {
      for (final type in const <int>[0, 1, 3]) {
        for (final g in _treeFor(bookId, type)) {
          if (g.id == groupId) return g.categories;
        }
      }
    }
    return const <CategoryDto>[];
  }

  @override
  Future<int> insertGroup(int bookId, int detailType, String name) async => 99;

  @override
  Future<int> insertCategory(int bookId, int groupId, String name) async => 999;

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
    saveCount += 1;
    lastSave = input;
    return input.editId > 0 ? input.editId.toInt() : 99;
  }

  @override
  Future<List<TemplateDto>> loadTemplates(int bookId) async => templates;

  @override
  Future<int> saveTemplate(TemplateSaveInput input) async => 1;

  @override
  Future<int> saveTemplateFromDetail(int detailId, String name) async => 1;

  @override
  Future<void> deleteTemplate(int id) async {}

  @override
  Future<List<RefundDto>> loadDetailRefunds(int parentId) async =>
      const <RefundDto>[];

  @override
  Future<int> saveDetailRefund(RefundSaveInput input) async => 1;

  @override
  Future<void> deleteDetailRefund(int id) async {}

  @override
  Future<List<DetailDto>> loadComboParts(int detailId) async => comboParts;

  @override
  Future<List<int>> saveCombo(ComboSaveInput input) async {
    saveCount += 1;
    lastComboSave = input;
    return const <int>[10, 11];
  }

  @override
  Future<void> deleteCombo(int groupId) async {
    deletedCombos.add(groupId);
  }
}

Widget _wrapApp(
  Widget home, {
  CurrencyInfo currency = _cny,
  bool legacyReadOnly = false,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: legacyReadOnly,
  child: MaterialApp(
    theme: buildLightTheme(),
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: home,
  ),
);

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enterDigits(WidgetTester tester, String digits) async {
  final pad = find.byType(KeyPad);
  for (final ch in digits.split('')) {
    await tester.tap(find.descendant(of: pad, matching: find.text(ch)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('A08 跨账本编辑：CNY 全局下编辑 JPY 明细不切账本、按 0 位显示并保留 budgetExclude', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final detail = _makeDetail(
      id: 42,
      bookId: 2,
      amountCents: 150000, // 1500 JPY
      groupId: 210,
      categoryId: 2100,
      accountId: 21,
      budgetExclude: true,
    );
    final source = _FakeSource(editDetail: detail);
    await tester.pumpWidget(
      _wrapApp(CreatePage(editId: 42, dataSource: source), currency: _cny),
    );
    await tester.pumpAndSettle();

    expect(source.switchBookCalls, 0);
    expect(source.loadedBooksForAccounts, contains(2));
    expect(source.loadedBooksForCategories, contains(2));
    expect(find.text('正在编辑「日元旅行」中的明细'), findsOneWidget);
    expect(find.text('1500'), findsOneWidget);
    expect(find.text('Suica'), findsOneWidget);
    expect(find.text('拉面'), findsWidgets);

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave, isNotNull);
    expect(source.lastSave!.bookId, 2);
    expect(source.lastSave!.budgetExclude, isTrue);
    expect(source.lastSave!.amountCents, 150000);
    expect(source.switchBookCalls, 0);
  });

  testWidgets('CT-02/A09/CT-20 组合编辑预填合计并保留 budgetExclude，双向禁转且拒 0 分片', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final part1 = _makeDetail(
      id: 50,
      accountId: 1,
      amountCents: 3000,
      comboGroupId: 50,
      budgetExclude: true,
    );
    final part2 = _makeDetail(
      id: 51,
      accountId: 2,
      amountCents: 2000,
      comboGroupId: 50,
      budgetExclude: true,
    );
    final comboSource = _FakeSource(
      editDetail: part1,
      comboParts: <DetailDto>[part1, part2],
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('combo-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 50, dataSource: comboSource),
                ),
              ),
              child: const Text('go-combo'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-combo'));
    await tester.pumpAndSettle();

    // 总额预填为分片合计 50（不是首片 30；prefillCents 去尾随 .00）。
    expect(find.text('50'), findsOneWidget);
    expect(find.text('编辑组合账单时不支持切回单账户'), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    expect(comboSource.lastComboSave, isNotNull);
    expect(comboSource.lastComboSave!.totalCents, 5000);
    expect(comboSource.lastComboSave!.budgetExclude, isTrue);

    // 编辑单笔明细：禁用组合入口并提示。
    final singleSource = _FakeSource(editDetail: _makeDetail(id: 60));
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('single-edit'),
          editId: 60,
          dataSource: singleSource,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('付款账户'));
    expect(find.text('编辑单笔明细时不支持转为组合账户'), findsOneWidget);
    // 先关闭账户选择器弹层，再进入新建组合弹层用例。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // 新建组合：底栏有「改回单账户」，且禁止提交 <= 0 分片。
    var reverted = false;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('new-combo-host'),
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => ComboAccountSheet.show(
                  context: context,
                  accounts: _book1Accounts,
                  totalCents: 1000,
                  initial: const <ComboPartInput>[
                    ComboPartInput(
                      accountId: 1,
                      amountCents: 1000,
                      targetAccountId: 0,
                    ),
                    ComboPartInput(
                      accountId: 2,
                      amountCents: 0,
                      targetAccountId: 0,
                    ),
                  ],
                  onRevertToSingle: () => reverted = true,
                ),
                child: const Text('open-combo'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open-combo'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('每个分片账户金额须大于 0'), findsOneWidget);

    await tester.tap(find.text('改回单账户'));
    await tester.pumpAndSettle();
    expect(reverted, isTrue);
  });

  testWidgets('A06 模板映射项缺失/置 0 时给出明确提示', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final source = _FakeSource(
      templates: const <TemplateDto>[
        TemplateDto(
          id: 7,
          bookId: 2,
          name: '跨本模板',
          sort: 0,
          detailType: 0,
          amountCents: 500,
          currencyAmountCents: 0,
          currencyId: 0,
          currencyRateX1000: 1000,
          groupId: 0,
          categoryId: 0,
          accountId: 0,
          targetAccountId: 0,
          remark: '',
        ),
      ],
    );
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: source)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('跨本模板'));
    await tester.pumpAndSettle();

    expect(find.textContaining('模板中以下项目在当前账本缺失或重名，已置空'), findsOneWidget);
  });

  testWidgets('B08/UX-02a 再记清空完整白名单、仅再记弹 Toast，返回 pop(true)', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final source = _FakeSource();
    Object? poppedResult;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                poppedResult = await Navigator.of(context).push<Object?>(
                  MaterialPageRoute<Object?>(
                    builder: (_) => CreatePage(dataSource: source),
                  ),
                );
              },
              child: const Text('go-create'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-create'));
    await tester.pumpAndSettle();

    await _enterDigits(tester, '12');
    // 切换报销、计入收支、展开优惠并输入 1 元。
    await _tapVisible(tester, find.text('非报销'));
    expect(find.text('待报销'), findsOneWidget);
    await _tapVisible(tester, find.text('计入收支和预算'));
    expect(find.text('不计入收支和预算'), findsOneWidget);
    await _tapVisible(tester, find.text('更多'));
    await _tapVisible(tester, find.text('优惠'));
    await tester.enterText(find.byType(TextField).first, '1');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('优惠 1.00'), findsOneWidget);

    await _tapVisible(tester, find.text('再记'));
    expect(find.text('已保存'), findsOneWidget);
    expect(find.text('非报销'), findsOneWidget);
    expect(find.text('计入收支和预算'), findsOneWidget);
    expect(find.text('优惠'), findsNothing);
    expect(find.text('优惠 1.00'), findsNothing);

    // 再记后直接返回：不应弹丢弃弹窗，且返回 true 刷新上层。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的更改？'), findsNothing);
    expect(poppedResult, isTrue);
  });

  testWidgets('B05/UX-07a PopScope 脏检查、_duplicate 白名单与编辑态删除按钮', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. PopScope 脏检查：继续编辑停留，放弃更改退出。
    final source = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(dataSource: source),
                ),
              ),
              child: const Text('go-create'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-create'));
    await tester.pumpAndSettle();
    await _enterDigits(tester, '5');
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的更改？'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(find.byType(CreatePage), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃更改'));
    await tester.pumpAndSettle();
    expect(find.byType(CreatePage), findsNothing);

    // 2. 编辑态复制清完整残留白名单（经 push 进入，避免 pop 根路由）。
    final richDetail = _makeDetail(
      id: 77,
      bxState: 1,
      preferentialCents: 200,
      feeCents: 50,
      includeInBudget: false,
      paid: false,
      address: '上海',
      imgJson: '{"s":["book_1/a.jpg"]}',
    );
    final dupSource = _FakeSource(editDetail: richDetail);
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('dup-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 77, dataSource: dupSource),
                ),
              ),
              child: const Text('go-dup'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-dup'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));
    final dupSave = dupSource.lastSave!;
    expect(dupSave.editId, 0);
    expect(dupSave.preferentialCents, 0);
    expect(dupSave.feeCents, 0);
    expect(dupSave.address, '');
    expect(dupSave.imgJson, '');
    expect(dupSave.paid, isTrue);
    expect(dupSave.notInclude, isFalse);
    expect(dupSave.bxState, isNull);

    // 3. 编辑态顶栏删除按钮触发删除回调。
    final deletedIds = <int>[];
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('del-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(
                    editId: 77,
                    dataSource: _FakeSource(editDetail: _makeDetail(id: 77)),
                    deleteDetail: (int id) async => deletedIds.add(id),
                  ),
                ),
              ),
              child: const Text('go-del'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-del'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('create.editDelete')));
    await tester.pumpAndSettle();
    expect(find.text('确认删除'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();
    expect(deletedIds, <int>[77]);
  });

  testWidgets('B09/UI-03 转账隐藏优惠保留手续费、显示 _accountError、历史优惠只读不崩溃', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 转账缺少转出账户时错误槽显示转出错误。
    final missingSource = _FakeSource(
      editDetail: _makeDetail(
        id: 80,
        detailType: 2,
        accountId: 0,
        targetAccountId: 2,
        groupId: 0,
        categoryId: 0,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(CreatePage(editId: 80, dataSource: missingSource)),
    );
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));
    expect(find.text('请选择转出账户'), findsOneWidget);

    // 2. 历史转账带优惠：只读提示且不展示可编辑优惠行；保存置 0。
    final legacyTransfer = _FakeSource(
      editDetail: _makeDetail(
        id: 81,
        detailType: 2,
        accountId: 1,
        targetAccountId: 2,
        groupId: 0,
        categoryId: 0,
        preferentialCents: 300,
        feeCents: 50,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('legacy-transfer'),
          editId: 81,
          dataSource: legacyTransfer,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('历史转账包含优惠金额，重新保存后优惠将清零，统计保留原记录'), findsOneWidget);
    expect(find.text('优惠 3.00'), findsNothing);
    expect(find.text('手续费 0.50'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    expect(legacyTransfer.lastSave?.preferentialCents, 0);
    expect(legacyTransfer.lastSave?.feeCents, 50);
  });

  testWidgets('收入报销收口：新建隐藏、支出切收入清空、历史带报销未改传 null/可清空', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final createSource = _FakeSource();
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: createSource)));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('非报销'));
    expect(find.text('待报销'), findsOneWidget);
    await _tapVisible(tester, find.text('收入'));
    expect(find.text('仅支出支持报销，切换档位已清空报销标记'), findsOneWidget);
    expect(find.text('待报销'), findsNothing);
    expect(find.text('非报销'), findsNothing);

    // 等待切换档位的提示 SnackBar 消散后再切入后续历史收入用例。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // 历史收入带 bx_state=1：未改传 null 保留原值不崩溃。
    final legacyIncome1 = _FakeSource(
      editDetail: _makeDetail(
        id: 82,
        detailType: 1,
        groupId: 20,
        categoryId: 300,
        bxState: 1,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('legacy-income-keep'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 82, dataSource: legacyIncome1),
                ),
              ),
              child: const Text('go-keep'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-keep'));
    await tester.pumpAndSettle();
    expect(find.text('历史收入包含报销状态，未修改时将保留原值，也可手动清空'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    expect(legacyIncome1.lastSave?.bxState, isNull);

    // 历史收入主动清空：传 0。
    final legacyIncome2 = _FakeSource(
      editDetail: _makeDetail(
        id: 83,
        detailType: 1,
        groupId: 20,
        categoryId: 300,
        bxState: 1,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('legacy-income-clear'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 83, dataSource: legacyIncome2),
                ),
              ),
              child: const Text('go-clear'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-clear'));
    await tester.pumpAndSettle();
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.incomeBxClear')),
    );
    await _tapVisible(tester, find.text('确认'));
    expect(legacyIncome2.lastSave?.bxState, 0);
  });

  testWidgets('UX-09a/B11-1 计算器：120 × + 换运算符、预填、C 清空与自动填入', (tester) async {
    int? result;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await CalculatorSheet.show(
                  context: context,
                  initialCents: 12000,
                );
              },
              child: const Text('open-calc'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-calc'));
    await tester.pumpAndSettle();
    // 预填 120.00
    expect(find.text('120'), findsOneWidget);

    // 120 × + 5 → 直接点填入金额自动求值返回 12500（不乘 0 清零）。
    await tester.tap(find.text('×'));
    await tester.pump();
    await tester.tap(find.text('+'));
    await tester.pump();
    await tester.tap(find.text('5'));
    await tester.pump();
    await tester.tap(find.text('填入金额'));
    await tester.pumpAndSettle();
    expect(result, 12500);

    // C 键清空全部状态；退格在空输入时撤回运算符。
    await tester.tap(find.text('open-calc'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('C'));
    await tester.pump();
    expect(find.text('0'), findsWidgets);
    await tester.tap(find.text('9'));
    await tester.pump();
    await tester.tap(find.text('×'));
    await tester.pump();
    await tester.tap(find.text('⌫'));
    await tester.pump();
    expect(find.text('9'), findsWidgets);
  });

  testWidgets('纯 Bug 回归：跨年日期、还款日清除、定位 tooltip、金额弹窗非法报错与地址弹窗', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final crossYear = DateTime(2024, 3, 15, 9, 5).millisecondsSinceEpoch;
    final dueMs = DateTime(2027, 1, 20).millisecondsSinceEpoch;
    final loanSource = _FakeSource(
      editDetail: _makeDetail(
        id: 90,
        detailType: 3,
        groupId: 30,
        categoryId: 400,
        accountId: 1,
        timeMs: crossYear,
        dueDateMs: dueMs,
        counterpartyMemberId: 1,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('bugs-loan-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 90, dataSource: loanSource),
                ),
              ),
              child: const Text('go-loan'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-loan'));
    await tester.pumpAndSettle();

    expect(find.textContaining('2024-03-15'), findsOneWidget);
    final locateTooltip = tester.widget<Tooltip>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('create.locateButton')),
        matching: find.byType(Tooltip),
      ),
    );
    expect(locateTooltip.message, '获取当前位置');

    // 还款日一键清除。
    expect(find.text('2027-01-20'), findsOneWidget);
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.clearDueDate')),
    );
    expect(find.text('2027-01-20'), findsNothing);
    await _tapVisible(tester, find.text('确认'));
    expect(loanSource.lastSave?.dueDateMs, 0);

    // 金额弹窗非法文本保留输入并报红；地址弹窗可保存。
    final expSource = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('bugs-exp'),
          dataSource: expSource,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('更多'));
    await _tapVisible(tester, find.text('优惠'));
    await tester.enterText(find.byType(TextField).first, 'abc');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('请输入有效金额'), findsOneWidget);
    expect(find.text('abc'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消').last);
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('地址'));
    await tester.enterText(find.byType(TextField).first, '测试地址');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('测试地址'), findsOneWidget);
  });

  testWidgets('TemplatePickerSheet 与 RefundManageSheet 错误不吞且安全捕获', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: Column(
              children: <Widget>[
                TextButton(
                  onPressed: () => TemplatePickerSheet.show(
                    context: context,
                    templates: const <TemplateDto>[],
                    mainCurrency: _cny,
                    onDelete: (_) async {},
                    onRename: (_, _) async {},
                    reload: () async => throw StateError('boom'),
                    onCreateFromDetail: (_) async => throw StateError('boom'),
                  ),
                  child: const Text('open-tpl'),
                ),
                TextButton(
                  onPressed: () => RefundManageSheet.show(
                    context: context,
                    parentId: 1,
                    parentAmountCents: 1000,
                    parentAccountId: 1,
                    defaultTimeMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
                    accounts: _book1Accounts,
                    initial: const <RefundDto>[],
                    reload: () async => throw StateError('boom'),
                    onSave: (_) async => throw StateError('boom'),
                    onDelete: (_) async => throw StateError('boom'),
                  ),
                  child: const Text('open-ref'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-tpl'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('存为模板'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '测试模板');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('A15 按账本默认账户键、CreateSettingsPage 错误处理与 MembersPage 校验重试', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 1. CreatePage 读取 create_default_account_<bookId>。
    final source = _FakeSource(
      configs: <String, String>{createDefaultAccountKeyForBook(1): '2'},
    );
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: source)));
    await tester.pumpAndSettle();
    expect(find.text('储蓄卡'), findsOneWidget);

    // 2. CreateSettingsPage 读写按账本键、保存失败回滚并弹错误。
    final store = <String, String>{};
    await tester.pumpWidget(
      _wrapApp(
        CreateSettingsPage(
          bookId: 2,
          loadAccounts: (_) async => const <AccountRowDto>[
            AccountRowDto(
              id: 21,
              name: 'Suica',
              kind: 5,
              balanceCents: 0,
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
              currencyId: 4,
              checked: false,
            ),
          ],
          loadConfig: (k) async => store[k] ?? '',
          saveConfig: (k, v) async => throw StateError('boom'),
        ),
        currency: _jpy,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('默认账户按当前账本单独保存，切换账本互不影响'), findsNothing);

    final segmented = find.byType(SegmentedButton<int>);
    expect(segmented, findsOneWidget);
    expect(
      find.ancestor(of: segmented, matching: find.byType(AppCard)),
      findsNothing,
    );

    final resetCard = find.ancestor(
      of: find.text('「再记一笔」时清空金额'),
      matching: find.byType(AppCard),
    );
    final categoryCard = find.ancestor(
      of: find.text('常用分类数量'),
      matching: find.byType(AppCard),
    );
    expect(resetCard, findsOneWidget);
    expect(categoryCard, findsOneWidget);
    expect(
      tester.element(resetCard),
      same(tester.element(categoryCard)),
      reason: '清空金额与常用分类数量应共处一张 AppCard',
    );

    expect(find.text('这些备注会与最近备注一起出现在备注弹层中。'), findsNothing);
    final remarkField = tester.widget<TextField>(find.byType(TextField));
    expect(remarkField.decoration?.hintText, '备注（选填）');
    expect(remarkField.decoration?.labelText, isNull);

    await tester.tap(find.text('Suica'));
    await tester.pumpAndSettle();
    expect(find.text('保存默认账户设置失败'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 3. MembersPage 空名报错不关窗、加载失败带重试按钮。
    var calls = 0;
    await tester.pumpWidget(
      _wrapApp(
        MembersPage(
          bookId: 1,
          loadMembers: (_) async {
            calls += 1;
            if (calls == 1) throw StateError('boom');
            return _book1Members;
          },
          insertMember: ({
            required int bookId,
            required String name,
            required bool isDefault,
          }) async => 2,
          updateMember: ({
            required int id,
            required String name,
            required bool isDefault,
          }) async {},
          deleteMember: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('重试'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('甲'), findsOneWidget);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入成员名称'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('CreatePage initialAccountId：新建预选本账本账户、忽略异账本、编辑态不覆盖', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 新建传入本账本账户 2 → 预选储蓄卡。
    final s1 = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(CreatePage(initialAccountId: 2, dataSource: s1)),
    );
    await tester.pumpAndSettle();
    expect(find.text('储蓄卡'), findsOneWidget);

    // 2. 新建传入异账本账户 999 → 忽略，回落默认首个账户「现金」。
    final s2 = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('foreign-init-acc'),
          initialAccountId: 999,
          dataSource: s2,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('现金'), findsOneWidget);

    // 3. 编辑态传入 initialAccountId=2，但明细原账户为 1 → 编辑态优先保持「现金」。
    final s3 = _FakeSource(editDetail: _makeDetail(id: 91, accountId: 1));
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('edit-ignores-init-acc'),
          editId: 91,
          initialAccountId: 2,
          dataSource: s3,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('现金'), findsOneWidget);
  });

  testWidgets('B-1 编辑已有组合点模板：拒绝清掉组合并提示，保存仍走 saveCombo', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final part1 = _makeDetail(
      id: 50,
      accountId: 1,
      amountCents: 3000,
      comboGroupId: 50,
    );
    final part2 = _makeDetail(
      id: 51,
      accountId: 2,
      amountCents: 2000,
      comboGroupId: 50,
    );
    final source = _FakeSource(
      editDetail: part1,
      comboParts: <DetailDto>[part1, part2],
      templates: const <TemplateDto>[
        TemplateDto(
          id: 9,
          bookId: 1,
          name: '单笔模板',
          sort: 0,
          detailType: 0,
          amountCents: 900,
          currencyAmountCents: 0,
          currencyId: 0,
          currencyRateX1000: 1000,
          groupId: 10,
          categoryId: 100,
          accountId: 1,
          targetAccountId: 0,
          remark: '单笔',
        ),
      ],
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b1-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 50, dataSource: source),
                ),
              ),
              child: const Text('go-b1'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-b1'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('单笔模板'));
    await tester.pumpAndSettle();

    expect(find.text('编辑组合账单时不支持切回单账户'), findsWidgets);
    expect(find.text('50'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));
    expect(source.lastComboSave, isNotNull);
    expect(source.lastSave, isNull);
    expect(source.lastComboSave!.totalCents, 5000);
  });

  testWidgets('B-2 从非组根分片编辑组合：保留根行手续费/优惠及历史转账优惠只读提示', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final root = _makeDetail(
      id: 50,
      accountId: 1,
      amountCents: 3000,
      comboGroupId: 50,
      preferentialCents: 300,
      feeCents: 150,
      budgetExclude: true,
    );
    final nonRoot = _makeDetail(
      id: 51,
      accountId: 2,
      amountCents: 2000,
      comboGroupId: 50,
      preferentialCents: 0,
      feeCents: 0,
      budgetExclude: false,
    );
    final expenseSource = _FakeSource(
      editDetail: nonRoot,
      comboParts: <DetailDto>[root, nonRoot],
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b2-exp-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 51, dataSource: expenseSource),
                ),
              ),
              child: const Text('go-b2-exp'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-b2-exp'));
    await tester.pumpAndSettle();

    expect(find.text('优惠 3.00'), findsOneWidget);
    expect(find.text('手续费 1.50'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    expect(expenseSource.lastComboSave, isNotNull);
    expect(expenseSource.lastComboSave!.preferentialCents, 300);
    expect(expenseSource.lastComboSave!.feeCents, 150);
    expect(expenseSource.lastComboSave!.budgetExclude, isTrue);

    // 历史转账组合从非组根分片编辑：显示只读提示且保存置 0 优惠、保留手续费。
    final txRoot = _makeDetail(
      id: 60,
      detailType: 2,
      groupId: 0,
      categoryId: 0,
      accountId: 1,
      targetAccountId: 3,
      amountCents: 4000,
      comboGroupId: 60,
      preferentialCents: 200,
      feeCents: 80,
    );
    final txNonRoot = _makeDetail(
      id: 61,
      detailType: 2,
      groupId: 0,
      categoryId: 0,
      accountId: 2,
      targetAccountId: 3,
      amountCents: 1000,
      comboGroupId: 60,
      preferentialCents: 0,
      feeCents: 0,
    );
    final txSource = _FakeSource(
      editDetail: txNonRoot,
      comboParts: <DetailDto>[txNonRoot, txRoot],
      accountsOverride: const <AccountDto>[
        AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 10000),
        AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 20000),
        AccountDto(id: 3, name: '理财账户', kind: 4, balanceCents: 50000),
      ],
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b2-tx-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 61, dataSource: txSource),
                ),
              ),
              child: const Text('go-b2-tx'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-b2-tx'));
    await tester.pumpAndSettle();
    expect(find.text('历史转账包含优惠金额，重新保存后优惠将清零，统计保留原记录'), findsOneWidget);
    expect(find.text('手续费 0.80'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    expect(txSource.lastComboSave?.preferentialCents, 0);
    expect(txSource.lastComboSave?.feeCents, 80);
  });

  testWidgets('B-3 退款编辑弹窗 build 使用 _effectiveCurrency（CNY 全局下 JPY 0 位）', (
    tester,
  ) async {
    RefundSaveInput? saved;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => RefundManageSheet.show(
                context: context,
                parentId: 10,
                parentAmountCents: 150000, // 1500 JPY
                parentAccountId: 21,
                defaultTimeMs: DateTime(2026, 12, 10).millisecondsSinceEpoch,
                accounts: _book2Accounts,
                initial: const <RefundDto>[],
                currency: _jpy,
                reload: () async => const <RefundDto>[],
                onSave: (RefundSaveInput input) async {
                  saved = input;
                },
                onDelete: (_) async {},
              ),
              child: const Text('open-jpy-refund'),
            ),
          ),
        ),
        currency: _cny,
      ),
    );
    await tester.tap(find.text('open-jpy-refund'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新增退款'));
    await tester.pumpAndSettle();

    expect(find.text('可退 1,500'), findsOneWidget);
    expect(find.text('可退 1,500.00'), findsNothing);
    final amountField = tester.widget<TextField>(find.byType(TextField).first);
    expect(amountField.keyboardType.decimal, isFalse);

    await tester.enterText(find.byType(TextField).first, '100');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(saved, isNotNull);
    expect(saved!.amountCents, 10000);
  });

  testWidgets('B-4 跨账本复制保留所属 bookId、0 位小数与只读审计态', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. CNY 全局下复制 JPY 账本明细：保持 0 位小数并保存 bookId=2。
    final jpyDetail = _makeDetail(
      id: 42,
      bookId: 2,
      amountCents: 150000,
      groupId: 210,
      categoryId: 2100,
      accountId: 21,
    );
    final jpySource = _FakeSource(editDetail: jpyDetail);
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b4-jpy-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 42, dataSource: jpySource),
                ),
              ),
              child: const Text('go-b4-jpy'),
            ),
          ),
        ),
        currency: _cny,
      ),
    );
    await tester.tap(find.text('go-b4-jpy'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isFalse);
    expect(find.text('正在编辑「日元旅行」中的明细'), findsOneWidget);
    // B-6：跨账本复制态顶栏以纯文本展示所属账本名，无下拉箭头且不可点击切账本。
    final appBar = find.byType(AppBar);
    expect(
      find.descendant(of: appBar, matching: find.byIcon(Icons.arrow_drop_down)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: appBar,
        matching: find.ancestor(
          of: find.text('日元旅行'),
          matching: find.byType(InkWell),
        ),
      ),
      findsNothing,
    );
    await tester.tap(find.descendant(of: appBar, matching: find.text('日元旅行')));
    await tester.pumpAndSettle();
    expect(jpySource.switchBookCalls, 0);
    await _tapVisible(tester, find.text('确认'));
    expect(jpySource.lastSave, isNotNull);
    expect(jpySource.lastSave!.editId, 0);
    expect(jpySource.lastSave!.bookId, 2);
    expect(jpySource.switchBookCalls, 0);

    // 2. CNY 全局下复制旧只读审计账本明细：保持只读横幅并禁保存。
    const readonlyBooks = <BookDto>[
      BookDto(
        id: 1,
        name: '人民币账本',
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
      BookDto(
        id: 3,
        name: '旧只读账本',
        currencyId: 2,
        currencyCode: 'USD',
        monthStart: 1,
        icon: '',
        isCurrent: false,
        displayCurrencyCode: 'CNY',
        displayCurrencySymbol: '¥',
        displayCurrencyDecimals: 2,
        currencyAudit: 1,
        legacyAuditReadOnly: true,
      ),
    ];
    final roSource = _FakeSource(
      books: readonlyBooks,
      editDetail: _makeDetail(
        id: 43,
        bookId: 3,
        amountCents: 1200,
        groupId: 10,
        categoryId: 100,
        accountId: 1,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b4-ro-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 43, dataSource: roSource),
                ),
              ),
              child: const Text('go-b4-ro'),
            ),
          ),
        ),
        currency: _cny,
      ),
    );
    await tester.tap(find.text('go-b4-ro'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.text('该明细所属账本处于只读审计状态，仅可查看'), findsOneWidget);
    final pad = tester.widget<KeyPad>(find.byType(KeyPad));
    expect(pad.onSave, isNull);
    expect(pad.onSaveAndAgain, isNull);
  });

  testWidgets('B-5 跨账本编辑禁用跳往全局 /categories 的管理与创建入口', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 分类树非空：选择器隐藏「管理分类」。
    var openCatCalls = 0;
    final nonEmptySource = _FakeSource(
      editDetail: _makeDetail(
        id: 44,
        bookId: 2,
        amountCents: 150000,
        groupId: 210,
        categoryId: 2100,
        accountId: 21,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('b5-non-empty'),
          editId: 44,
          dataSource: nonEmptySource,
          openCategories: () async => openCatCalls += 1,
        ),
        currency: _cny,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('create.allCategories')),
    );
    await tester.pumpAndSettle();
    expect(find.text('管理分类'), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(openCatCalls, 0);

    // 2. 分类树为空：「去创建分类」禁用且展示所属账本提示。
    final emptySource = _FakeSource(
      emptyCategoriesForBook: 2,
      editDetail: _makeDetail(
        id: 45,
        bookId: 2,
        amountCents: 150000,
        groupId: 0,
        categoryId: 0,
        accountId: 21,
      ),
    );
    await tester.pumpWidget(
      _wrapApp(
        CreatePage(
          key: const ValueKey<String>('b5-empty'),
          editId: 45,
          dataSource: emptySource,
          openCategories: () async => openCatCalls += 1,
        ),
        currency: _cny,
      ),
    );
    await tester.pumpAndSettle();
    final btn = tester.widget<TextButton>(
      find.byKey(const ValueKey<String>('create.createCategory')),
    );
    expect(btn.onPressed, isNull);
    expect(
      find.byKey(const ValueKey<String>('create.crossBookCategoryHint')),
      findsOneWidget,
    );
    expect(openCatCalls, 0);
  });

  testWidgets('S-1 模板映射项置 0 后保持未选，不自动补默认账户/首账户', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final source = _FakeSource(
      configs: <String, String>{createDefaultAccountKeyForBook(1): '2'},
      templates: const <TemplateDto>[
        TemplateDto(
          id: 8,
          bookId: 2,
          name: '空映射模板',
          sort: 0,
          detailType: 0,
          amountCents: 500,
          currencyAmountCents: 0,
          currencyId: 0,
          currencyRateX1000: 1000,
          groupId: 0,
          categoryId: 0,
          accountId: 0,
          targetAccountId: 0,
          remark: '',
        ),
      ],
    );
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: source)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('空映射模板'));
    await tester.pumpAndSettle();

    expect(find.text('储蓄卡'), findsNothing);
    expect(find.text('现金'), findsNothing);
    expect(find.text('未选择'), findsOneWidget);
  });

  testWidgets('S-2 显式 per-book 默认账户 0 不回退旧全局键', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final source = _FakeSource(
      configs: <String, String>{
        createDefaultAccountKeyForBook(1): '0',
        kCreateDefaultAccountKey: '2',
      },
    );
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: source)));
    await tester.pumpAndSettle();

    // 显式 '0' 代表自动首户（现金），不能回退旧全局值 2（储蓄卡）。
    expect(find.text('现金'), findsOneWidget);
    expect(find.text('储蓄卡'), findsNothing);
  });

  testWidgets('S-3 MembersPage 异步保存期间销毁页面不抛 setState after dispose 且不触发重载', (
    tester,
  ) async {
    final completer = Completer<int>();
    var loadMembersCalls = 0;
    await tester.pumpWidget(
      _wrapApp(
        MembersPage(
          bookId: 1,
          loadMembers: (_) async {
            loadMembersCalls += 1;
            return _book1Members;
          },
          insertMember: ({
            required int bookId,
            required String name,
            required bool isDefault,
          }) => completer.future,
          updateMember: ({
            required int id,
            required String name,
            required bool isDefault,
          }) async {},
          deleteMember: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loadMembersCalls, 1);
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新成员');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pump();

    // 在 insertMember 仍挂起时卸载 MembersPage，再完成 Future。
    await tester.pumpWidget(const SizedBox.shrink());
    completer.complete(2);
    await tester.pumpAndSettle();
    expect(loadMembersCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('B-6 同账本复制后仍可切账本，且保存 bookId/币种/只读态按新账本', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const jpyAppInfo = AppInfo(
      bookId: 2,
      bookName: '日元旅行',
      currencyId: 4,
      monthStart: 1,
      displayCurrencyCode: 'JPY',
      displayCurrencySymbol: 'JP¥',
      displayCurrencyDecimals: 0,
      currencyAudit: 0,
      legacyAuditReadOnly: false,
      pendingMigration: false,
    );
    final source = _FakeSource(
      editDetail: _makeDetail(id: 95, bookId: 1, amountCents: 1200),
      switchResults: const <int, AppInfo>{2: jpyAppInfo},
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('b6-same-book-host'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(editId: 95, dataSource: source),
                ),
              ),
              child: const Text('go-b6'),
            ),
          ),
        ),
        currency: _cny,
      ),
    );
    await tester.tap(find.text('go-b6'));
    await tester.pumpAndSettle();

    // 同账本复制：顶栏保留可点击账本名与下拉箭头。
    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    final appBar = find.byType(AppBar);
    expect(
      find.descendant(of: appBar, matching: find.byIcon(Icons.arrow_drop_down)),
      findsOneWidget,
    );
    await tester.tap(find.descendant(of: appBar, matching: find.text('人民币账本')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日元旅行'));
    await tester.pumpAndSettle();

    expect(source.switchBookCalls, 1);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isFalse);
    expect(
      find.byKey(const ValueKey<String>('create.crossBookBadge')),
      findsNothing,
    );
    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave, isNotNull);
    expect(source.lastSave!.editId, 0);
    expect(source.lastSave!.bookId, 2);
  });

  testWidgets('ADR-0109 待报销入口：胶囊在金额区下方可见，点按切回非报销并提交 0', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final pendingSource = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(
                    dataSource: pendingSource,
                    initialKind: EntryKind.expense,
                    initialBxState: 1,
                  ),
                ),
              ),
              child: const Text('go-pending-entry'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-pending-entry'));
    await tester.pumpAndSettle();
    final banner = find.byKey(
      const ValueKey<String>('create.pendingReimburseBanner'),
    );
    expect(banner, findsOneWidget);
    expect(find.text('待报销 · 确认报销前不扣余额'), findsOneWidget);
    expect(find.text('待报销'), findsOneWidget);
    // 胶囊在金额区下方，不用滚动即可见。
    expect(tester.getRect(banner).bottom, lessThanOrEqualTo(852));

    await tester.tap(banner);
    await tester.pumpAndSettle();
    expect(banner, findsNothing);
    expect(find.text('非报销'), findsOneWidget);
    await _enterDigits(tester, '12');
    await _tapVisible(tester, find.text('确认'));
    expect(pendingSource.lastSave?.bxState, 0);
    expect(pendingSource.lastSave?.detailType, 0);
  });

  testWidgets('ADR-0109 待报销入口保存 bxState=1；再记保持待报销，普通入口归 0', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 待报销入口保存为 bxState=1；「再记一笔」后仍保持待报销态与胶囊。
    final againSource = _FakeSource();
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => CreatePage(
                    dataSource: againSource,
                    initialKind: EntryKind.expense,
                    initialBxState: 1,
                  ),
                ),
              ),
              child: const Text('go-pending-again'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-pending-again'));
    await tester.pumpAndSettle();
    await _enterDigits(tester, '12');
    await _tapVisible(tester, find.text('再记'));
    expect(againSource.lastSave?.bxState, 1);
    expect(
      find.byKey(const ValueKey<String>('create.pendingReimburseBanner')),
      findsOneWidget,
    );
    expect(find.text('待报销'), findsOneWidget);

    // 等「已保存」Toast 消退后再录第二笔；第二次保存仍是 bxState=1。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await _enterDigits(tester, '8');
    await _tapVisible(tester, find.text('确认'));
    expect(againSource.lastSave?.bxState, 1);
    expect(againSource.lastSave?.amountCents, 800);
  });

  testWidgets('ADR-0109 普通入口无待报销胶囊，再记后仍归 0', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final normalSource = _FakeSource();
    await tester.pumpWidget(_wrapApp(CreatePage(dataSource: normalSource)));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('create.pendingReimburseBanner')),
      findsNothing,
    );
    await _enterDigits(tester, '5');
    await _tapVisible(tester, find.text('再记'));
    // 普通入口不显式写 bx_state（库内默认 0），界面回到非报销。
    expect(normalSource.lastSave?.bxState, isNull);
    expect(find.text('非报销'), findsOneWidget);
  });

  testWidgets('ADR-0109 编辑待报销：未改保留原值，切收入档显式提交 bxState=0 清空', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. 编辑待报销支出：胶囊可见，未触碰不改写 bx_state（payload=null 保留原值）。
    final keepSource = _FakeSource(editDetail: _makeDetail(id: 91, bxState: 1));
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('edit-pending-keep'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 91, dataSource: keepSource),
                ),
              ),
              child: const Text('go-edit-keep'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-edit-keep'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('create.pendingReimburseBanner')),
      findsOneWidget,
    );
    expect(find.text('待报销'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    expect(keepSource.lastSave, isNotNull);
    expect(
      keepSource.lastSave!.bxState,
      isNull,
      reason: '未触碰不回写，保留库内 bx_state=1',
    );

    // 2. 编辑待报销支出切到收入档：显式提交 bxState=0，清掉库内旧状态。
    final clearSource = _FakeSource(
      editDetail: _makeDetail(id: 92, bxState: 1),
    );
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          key: const ValueKey<String>('edit-pending-clear'),
          builder: (BuildContext context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) =>
                      CreatePage(editId: 92, dataSource: clearSource),
                ),
              ),
              child: const Text('go-edit-clear'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go-edit-clear'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('收入'));
    expect(
      find.byKey(const ValueKey<String>('create.pendingReimburseBanner')),
      findsNothing,
    );
    expect(find.text('仅支出支持报销，切换档位已清空报销标记'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    // 收入档金额独立缓冲，重新录入后才能保存。
    await _enterDigits(tester, '5');
    await _tapVisible(tester, find.text('确认'));
    expect(clearSource.lastSave, isNotNull);
    expect(clearSource.lastSave!.detailType, 1);
    expect(clearSource.lastSave!.bxState, 0, reason: '编辑态切非支出必须回写 0 清空');
  });
}
