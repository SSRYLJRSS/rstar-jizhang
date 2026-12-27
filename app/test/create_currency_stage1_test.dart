// 单币种写入口径（ADR-0083 / B2）：记一笔页不再有币种轮盘、换算预览或单位，
// 保存固定主币 identity（currencyId 0）；旧外币明细按主币金额回填并在保存时归一，
// 旧外币模板走 legacy 提示重存；小数位随账本有效显示币种（0/2）切换。
//
// 全合成 DTO / 假数据源，不触碰 Rust、真实账本或网络。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/widgets/currency_wheel_picker.dart';

const AppInfo _cnyInfo = AppInfo(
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

const AppInfo _usdBookInfo = AppInfo(
  bookId: 1,
  bookName: '美元账本',
  currencyId: 2,
  monthStart: 1,
  displayCurrencyCode: 'USD',
  displayCurrencySymbol: r'US$',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

const AppInfo _jpyBookInfo = AppInfo(
  bookId: 2,
  bookName: '日元账本',
  currencyId: 4,
  monthStart: 1,
  displayCurrencyCode: 'JPY',
  displayCurrencySymbol: 'JP¥',
  displayCurrencyDecimals: 0,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

const AppInfo _legacyNonRmbInfo = AppInfo(
  bookId: 1,
  bookName: '旧非人民币账本',
  currencyId: 2,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 1,
  legacyAuditReadOnly: true,
  pendingMigration: false,
);

const List<BookDto> _books = <BookDto>[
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
  BookDto(
    id: 2,
    name: '日元账本',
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

const CurrencyDto _cny = CurrencyDto(
  id: 0,
  code: 'CNY',
  name: '人民币',
  rateX1000: 1000,
  isBase: true,
  symbol: '¥',
  decimals: 2,
  decimalsUnknown: false,
  enabled: true,
  auto: false,
  custom: false,
  rateE8: 100000000,
  rateSource: 'base',
  rateDate: '',
  rateUpdatedMs: 0,
);

const CurrencyDto _usd = CurrencyDto(
  id: 2,
  code: 'USD',
  name: '美元',
  rateX1000: 7123,
  isBase: false,
  symbol: r'US$',
  decimals: 2,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 712340000,
  rateSource: 'manual',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _eur = CurrencyDto(
  id: 3,
  code: 'EUR',
  name: '欧元',
  rateX1000: 8235,
  isBase: false,
  symbol: '€',
  decimals: 2,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 823450000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _jpy = CurrencyDto(
  id: 4,
  code: 'JPY',
  name: '日元',
  rateX1000: 48,
  isBase: false,
  symbol: 'JP¥',
  decimals: 0,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 4800000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _bhd = CurrencyDto(
  id: 5,
  code: 'BHD',
  name: '第纳尔',
  rateX1000: 18000,
  isBase: false,
  symbol: '',
  decimals: 3,
  decimalsUnknown: false,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 1800000000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _gbpDisabled = CurrencyDto(
  id: 6,
  code: 'GBP',
  name: '英镑',
  rateX1000: 9000,
  isBase: false,
  symbol: '£',
  decimals: 2,
  decimalsUnknown: false,
  enabled: false,
  auto: true,
  custom: false,
  rateE8: 900000000,
  rateSource: 'frankfurter',
  rateDate: '2026-12-15',
  rateUpdatedMs: 0,
);

const CurrencyDto _xxxUnknown = CurrencyDto(
  id: 7,
  code: 'XXX',
  name: '未知币',
  rateX1000: 5000,
  isBase: false,
  symbol: '',
  decimals: 2,
  decimalsUnknown: true,
  enabled: true,
  auto: true,
  custom: false,
  rateE8: 500000000,
  rateSource: 'legacy_invalid',
  rateDate: '',
  rateUpdatedMs: 0,
);

const List<CurrencyDto> _allCurrencies = <CurrencyDto>[
  _cny,
  _usd,
  _eur,
  _jpy,
  _bhd,
  _gbpDisabled,
  _xxxUnknown,
];

class _FakeSource implements CreateDataSource {
  _FakeSource({
    this.editDetail,
    AppInfo? appInfo,
    List<TemplateDto>? templates,
    Map<int, AppInfo>? switchInfos,
  }) : appInfo = appInfo ?? _cnyInfo,
       templates = templates ?? <TemplateDto>[],
       switchInfos = switchInfos ?? const <int, AppInfo>{};

  final DetailDto? editDetail;
  final AppInfo appInfo;
  List<TemplateDto> templates;
  final Map<int, AppInfo> switchInfos;
  final Map<String, String> configs = <String, String>{};

  int saveCount = 0;
  int comboSaveCount = 0;
  DetailSaveInput? lastSave;
  Object? saveError;
  ComboSaveInput? lastComboSave;
  TemplateSaveInput? lastTemplateSave;
  final List<int> deletedTemplateIds = <int>[];

  @override
  Future<AppInfo> openDatabase() async => appInfo;

  @override
  Future<AppInfo> switchToBook(int bookId) async =>
      switchInfos[bookId] ?? appInfo;

  @override
  Future<DetailDto> loadDetail(int id) async => editDetail!;

  @override
  Future<List<BookDto>> loadBooks() async => _books;

  @override
  Future<List<MemberDto>> loadMembers(int bookId) async => const <MemberDto>[
    MemberDto(
      id: 1,
      bookId: 1,
      name: '自己',
      isDefault: true,
      avatarPath: '',
      deleted: false,
    ),
  ];

  @override
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10}) async =>
      const <String>[];

  @override
  Future<List<AccountDto>> loadAccounts(int bookId) async => const <AccountDto>[
    AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 0),
  ];

  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) async {
    if (detailType == 0) {
      return const <CategoryGroupDto>[
        CategoryGroupDto(id: 10, name: '餐饮', detailType: 0),
      ];
    }
    if (detailType == 3) {
      return const <CategoryGroupDto>[
        CategoryGroupDto(id: 30, name: '借贷', detailType: 3),
      ];
    }
    return const <CategoryGroupDto>[];
  }

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) async {
    if (storageType == 0) {
      return const <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 10,
          name: '餐饮',
          detailType: 0,
          categories: <CategoryDto>[
            CategoryDto(id: 100, groupId: 10, name: '早餐'),
          ],
        ),
      ];
    }
    if (storageType == 3) {
      return const <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 30,
          name: '借贷',
          detailType: 3,
          categories: <CategoryDto>[
            CategoryDto(id: 400, groupId: 30, name: '借出'),
            CategoryDto(id: 401, groupId: 30, name: '借入'),
          ],
        ),
      ];
    }
    return const <CategoryGroupTreeDto>[];
  }

  @override
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId) async {
    if (groupId == 10) {
      return const <CategoryDto>[CategoryDto(id: 100, groupId: 10, name: '早餐')];
    }
    if (groupId == 30) {
      return const <CategoryDto>[
        CategoryDto(id: 400, groupId: 30, name: '借出'),
        CategoryDto(id: 401, groupId: 30, name: '借入'),
      ];
    }
    return const <CategoryDto>[];
  }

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
    saveCount += 1;
    lastSave = input;
    final error = saveError;
    if (error != null) throw error;
    return 1;
  }

  @override
  Future<List<TemplateDto>> loadTemplates(int bookId) async => templates;

  @override
  Future<int> saveTemplate(TemplateSaveInput input) async {
    lastTemplateSave = input;
    return input.editId > 0 ? input.editId : 99;
  }

  @override
  Future<int> saveTemplateFromDetail(int detailId, String name) async => 99;

  @override
  Future<void> deleteTemplate(int id) async {
    deletedTemplateIds.add(id);
    templates = <TemplateDto>[
      for (final t in templates)
        if (t.id != id) t,
    ];
  }

  @override
  Future<List<RefundDto>> loadDetailRefunds(int parentId) async =>
      const <RefundDto>[];

  @override
  Future<int> saveDetailRefund(RefundSaveInput input) async => 7;

  @override
  Future<void> deleteDetailRefund(int id) async {}

  @override
  Future<List<DetailDto>> loadComboParts(int detailId) async =>
      const <DetailDto>[];

  @override
  Future<List<int>> saveCombo(ComboSaveInput input) async {
    comboSaveCount += 1;
    lastComboSave = input;
    return <int>[for (var i = 0; i < input.parts.length; i++) i + 1];
  }

  @override
  Future<void> deleteCombo(int groupId) async {}
}

DetailDto _detail({
  int id = 5,
  int bookId = 1,
  int currencyId = 2,
  int amountCents = 71234,
  int currencyAmountCents = 10000,
  int currencyRateX1000 = 9999,
}) => DetailDto(
  bookId: bookId,
  budgetExclude: false,
  id: id,
  detailType: 0,
  timeMs: DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: '-',
  categoryName: '早餐',
  accountName: '现金',
  remark: '',
  groupId: 10,
  categoryId: 100,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
  currencyRateX1000: currencyRateX1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: 0,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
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
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

DetailDto _foreignLoanDetail({
  int currencyId = 2,
  int amountCents = 71234,
  int currencyAmountCents = 10000,
  int counterpartyMemberId = 1,
  String counterpartyMemberName = '自己',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  id: 5,
  detailType: 3,
  timeMs: DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: '+',
  categoryName: '借出',
  accountName: '现金',
  remark: '外币借款',
  groupId: 30,
  categoryId: 400,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: currencyAmountCents,
  currencyId: currencyId,
  currencyRateX1000: 9999,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: 0,
  refundCents: 0,
  comboGroupId: 0,
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: false,
  paid: false,
  dueDateMs: 0,
  photoCount: 0,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: '',
  counterpartyMemberId: counterpartyMemberId,
  counterpartyMemberName: counterpartyMemberName,
  counterpartyMemberDeleted: false,
);

TemplateDto _template({
  int id = 11,
  String name = '模板',
  int currencyId = 0,
  int amountCents = 10000,
  String remark = '模板备注',
}) => TemplateDto(
  id: id,
  bookId: 1,
  name: name,
  sort: 0,
  detailType: 0,
  amountCents: amountCents,
  currencyAmountCents: amountCents,
  currencyId: currencyId,
  currencyRateX1000: 1000,
  groupId: 10,
  categoryId: 100,
  accountId: 1,
  targetAccountId: 0,
  remark: remark,
);

Widget _host(
  Widget child, {
  bool wrapScope = true,
  CurrencyInfo currency = CurrencyInfo.cny,
  bool legacyAuditReadOnly = false,
}) {
  final app = MaterialApp(
    theme: buildLightTheme(),
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: child,
  );
  if (!wrapScope) return app;
  return CurrencyScope(
    currency: currency,
    legacyAuditReadOnly: legacyAuditReadOnly,
    child: app,
  );
}

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeSource source, {
  int? editId,
  bool wrapScope = true,
  Size size = const Size(393, 852),
  CurrencyInfo scopeCurrency = CurrencyInfo.cny,
  bool legacyAuditReadOnly = false,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    _host(
      CreatePage(key: UniqueKey(), editId: editId, dataSource: source),
      wrapScope: wrapScope,
      currency: scopeCurrency,
      legacyAuditReadOnly: legacyAuditReadOnly,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _enterAmount(WidgetTester tester, String digits) async {
  for (final ch in digits.split('')) {
    await tester.tap(find.text(ch).last);
    await tester.pump();
  }
}

IconButton _tileButton(WidgetTester tester, String title, IconData icon) {
  final iconFinder = find.descendant(
    of: find.widgetWithText(ListTile, title),
    matching: find.byIcon(icon),
  );
  return tester.widget<IconButton>(
    find.ancestor(of: iconFinder, matching: find.byType(IconButton)),
  );
}

void main() {
  test('selectableCurrencies 过滤停用 / 3 位 / 未知小数位', () {
    final ids = selectableCurrencies(_allCurrencies).map((c) => c.id).toList();
    expect(ids, <int>[0, 2, 3, 4]);
    expect(isSelectableCurrency(_bhd), isFalse);
    expect(isSelectableCurrency(_gbpDisabled), isFalse);
    expect(isSelectableCurrency(_xxxUnknown), isFalse);
  });

  testWidgets('记账入口无币种轮盘/单位/换算预览，保存固定主币 identity', (WidgetTester tester) async {
    final source = _FakeSource();
    await _pumpPage(tester, source);

    // 金额区只有纯数字：没有单位/代码/轮盘入口/换算预留；空态也允许保存置灰。
    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );
    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);
    expect(find.textContaining('¥'), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.conversionError')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('create.manualRate')),
      findsNothing,
    );
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).onSave, isNull);

    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    expect(find.text('100'), findsOneWidget);
    expect(find.textContaining('CNY'), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).onSave, isNotNull);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 10000);
    expect(source.lastSave!.localDate, isNotEmpty);
  });

  testWidgets('非人民币主币账本同样纯数字，保存 currencyId 0 且金额按主币输入', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(appInfo: _usdBookInfo);
    await _pumpPage(
      tester,
      source,
      scopeCurrency: const CurrencyInfo(
        id: 2,
        code: 'USD',
        symbol: r'US$',
        decimals: 2,
      ),
    );

    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );
    expect(find.textContaining('USD'), findsNothing);
    expect(find.textContaining(r'US$'), findsNothing);

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);
  });

  testWidgets('无根作用域时按 AppInfo 有效显示币种小数位输入与保存', (WidgetTester tester) async {
    final source = _FakeSource(appInfo: _jpyBookInfo);
    await _pumpPage(tester, source, wrapScope: false);

    expect(find.text('0'), findsWidgets);
    expect(find.text('0.00'), findsNothing);
    expect(find.textContaining('JPY'), findsNothing);
    expect(find.textContaining('JP¥'), findsNothing);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isFalse);

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);
  });

  testWidgets('旧外币明细编辑按主币金额回填（不显示原币/换算预览）并归一保存', (WidgetTester tester) async {
    final source = _FakeSource(
      editDetail: _detail(
        currencyId: 2,
        currencyAmountCents: 10000,
        amountCents: 71234,
        currencyRateX1000: 9999,
      ),
    );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('712.34'), findsOneWidget);
    expect(find.text('100'), findsNothing);
    expect(find.textContaining('USD'), findsNothing);
    expect(find.textContaining(r'US$'), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    expect(source.lastSave!.editId, 5);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 71234);
    expect(source.lastSave!.localDate, '2026-12-01');
  });

  testWidgets('旧外币借贷明细编辑按主币回填并归一保存', (WidgetTester tester) async {
    final source = _FakeSource(editDetail: _foreignLoanDetail());
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('712.34'), findsOneWidget);
    expect(find.text('100'), findsNothing);
    expect(find.textContaining('USD'), findsNothing);
    expect(find.text('借出'), findsWidgets);
    expect(find.text('自己'), findsOneWidget);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    final saved = source.lastSave!;
    expect(saved.editId, 5);
    expect(saved.detailType, 3);
    expect(saved.currencyId, 0);
    expect(saved.amountCents, 71234);
    expect(saved.counterpartyMemberId, isNull);
  });

  testWidgets('0 位主币账本编辑旧外币明细：先同步小数位再回填主币金额', (WidgetTester tester) async {
    final source = _FakeSource(
      appInfo: _jpyBookInfo,
      editDetail: _detail(bookId: 2, currencyId: 2, amountCents: 12350),
    );
    await _pumpPage(
      tester,
      source,
      editId: 5,
      scopeCurrency: const CurrencyInfo(
        id: 4,
        code: 'JPY',
        symbol: 'JP¥',
        decimals: 0,
      ),
    );

    expect(find.text('124'), findsOneWidget);
    expect(find.text('123.50'), findsNothing);
    expect(find.textContaining('JPY'), findsNothing);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isFalse);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 12400);
  });

  testWidgets('切书 2↔0 位小数重建金额缓冲并保持纯数字', (WidgetTester tester) async {
    final source = _FakeSource(
      switchInfos: const <int, AppInfo>{2: _jpyBookInfo},
    );
    await _pumpPage(tester, source);
    expect(find.text('0.00'), findsOneWidget);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isTrue);

    await tester.tap(find.text('合成账本'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日元账本'));
    await tester.pumpAndSettle();

    expect(find.text('0'), findsWidgets);
    expect(find.text('0.00'), findsNothing);
    expect(find.textContaining('JPY'), findsNothing);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).allowDecimal, isFalse);

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);
  });

  testWidgets('主币模板纯数字显示/应用，改名保存归一为 identity', (WidgetTester tester) async {
    final source = _FakeSource(
      templates: <TemplateDto>[_template(name: '主币模板')],
    );
    await _pumpPage(tester, source);

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    expect(find.textContaining('支出 · 100.00'), findsOneWidget);
    expect(find.textContaining('¥'), findsNothing);
    expect(find.textContaining('CNY'), findsNothing);

    // 改名：旧主币模板改名后金额/币种归一为 identity。
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新名字');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();
    expect(source.lastTemplateSave, isNotNull);
    expect(source.lastTemplateSave!.name, '新名字');
    expect(source.lastTemplateSave!.amountCents, 10000);
    expect(source.lastTemplateSave!.currencyAmountCents, 0);
    expect(source.lastTemplateSave!.currencyId, 0);

    await tester.tap(find.text('主币模板'));
    await tester.pumpAndSettle();
    expect(find.text('100'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 10000);
  });

  testWidgets('旧外币模板：提示重存、不显示/不沿用原金额、不可改名', (WidgetTester tester) async {
    final source = _FakeSource(
      templates: <TemplateDto>[_template(id: 12, name: '旧外币模板', currencyId: 2)],
    );
    await _pumpPage(tester, source);

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    expect(find.text('旧外币模板'), findsOneWidget);
    expect(find.text('旧外币模板，需重新保存'), findsOneWidget);
    expect(find.textContaining('100.00'), findsNothing);
    expect(find.textContaining('USD'), findsNothing);
    expect(find.textContaining(r'US$'), findsNothing);

    // legacy 模板禁用改名，但保留删除。
    expect(_tileButton(tester, '旧外币模板', Icons.edit_outlined).onPressed, isNull);
    expect(
      _tileButton(tester, '旧外币模板', Icons.delete_outline).onPressed,
      isNotNull,
    );

    // 点 legacy 模板：不沿用原金额（清空为 0.00），保留非金额字段并提示重填。
    await tester.tap(find.text('旧外币模板'));
    await tester.pumpAndSettle();
    expect(find.text('0.00'), findsOneWidget);
    expect(find.text('100.00'), findsNothing);
    expect(find.text('模板备注'), findsOneWidget);
    expect(find.text('旧外币模板的金额不再沿用，请按当前账本金额重新填写'), findsOneWidget);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).onSave, isNull);

    // 等提示条消失后再输入并保存。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await _enterAmount(tester, '50');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 5000);
  });

  testWidgets('旧外币模板可删除（legacy 仅禁改名）', (WidgetTester tester) async {
    final source = _FakeSource(
      templates: <TemplateDto>[_template(id: 12, name: '旧外币模板', currencyId: 2)],
    );
    await _pumpPage(tester, source);

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, '旧外币模板'),
        matching: find.byIcon(Icons.delete_outline),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();
    expect(source.deletedTemplateIds, <int>[12]);
    expect(find.text('旧外币模板'), findsNothing);
  });

  testWidgets('外币主币账本：模板同主币 id / identity 为主币，其他币种 id 为 legacy', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _usdBookInfo,
      templates: <TemplateDto>[
        _template(id: 21, name: '同主币模板', currencyId: 2),
        _template(id: 22, name: '身份模板', currencyId: 0, amountCents: 5000),
        _template(id: 23, name: '欧元旧模板', currencyId: 3, amountCents: 70000),
      ],
    );
    await _pumpPage(
      tester,
      source,
      scopeCurrency: const CurrencyInfo(
        id: 2,
        code: 'USD',
        symbol: r'US$',
        decimals: 2,
      ),
    );

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    expect(find.textContaining('支出 · 100.00'), findsOneWidget);
    expect(find.textContaining('支出 · 50.00'), findsOneWidget);
    expect(find.text('欧元旧模板'), findsOneWidget);
    expect(find.text('旧外币模板，需重新保存'), findsOneWidget);
    expect(find.textContaining('700.00'), findsNothing);

    expect(_tileButton(tester, '欧元旧模板', Icons.edit_outlined).onPressed, isNull);
    expect(
      _tileButton(tester, '同主币模板', Icons.edit_outlined).onPressed,
      isNotNull,
    );

    await tester.tap(find.text('同主币模板'));
    await tester.pumpAndSettle();
    expect(find.text('100'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 10000);
  });

  testWidgets('无根作用域 JPY 模板：显式 mainCurrency 判定与 0 位显示', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _jpyBookInfo,
      templates: <TemplateDto>[
        _template(id: 31, name: '日元主币模板', currencyId: 4, amountCents: 12350),
        _template(id: 32, name: '日元身份模板', currencyId: 0, amountCents: 5000),
        _template(id: 33, name: '旧美元模板', currencyId: 2, amountCents: 10000),
      ],
    );
    await _pumpPage(tester, source, wrapScope: false);

    await tester.tap(find.text('模板'));
    await tester.pumpAndSettle();
    // 0 位按 half-up 显示 124；不会被误判为 CNY 2 位而显示 123.50。
    expect(find.textContaining('支出 · 124'), findsOneWidget);
    expect(find.textContaining('支出 · 50'), findsOneWidget);
    expect(find.textContaining('123.50'), findsNothing);
    expect(find.text('旧外币模板，需重新保存'), findsOneWidget);
    expect(find.textContaining('100.00'), findsNothing);

    await tester.tap(find.text('日元主币模板'));
    await tester.pumpAndSettle();
    expect(find.text('124'), findsOneWidget);
    expect(find.text('123.50'), findsNothing);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 12400);
  });

  testWidgets('旧非 RMB 只读账本：保留提示与禁存，无币种单位/轮盘', (WidgetTester tester) async {
    final source = _FakeSource(appInfo: _legacyNonRmbInfo);
    await _pumpPage(
      tester,
      source,
      scopeCurrency: CurrencyInfo.cny,
      legacyAuditReadOnly: true,
    );

    expect(
      find.byKey(const ValueKey<String>('create.legacyAuditReadOnly')),
      findsOneWidget,
    );
    expect(find.textContaining('待币种审计'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );
    expect(find.textContaining('¥'), findsNothing);
    expect(find.byType(CurrencyWheelPicker), findsNothing);

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    expect(tester.widget<KeyPad>(find.byType(KeyPad)).onSave, isNull);
    expect(source.saveCount, 0);
  });

  testWidgets('保存失败保留输入并提示，重试可成功；错误条与币种无关', (WidgetTester tester) async {
    final source = _FakeSource()
      ..saveError = const BridgeError(message: 'boom');
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(source.saveCount, 1);
    expect(find.text('保存失败'), findsOneWidget);
    expect(find.text('12'), findsOneWidget);
    expect(find.textContaining('CNY'), findsNothing);

    source.saveError = null;
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 2);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);
  });

  testWidgets('320dp 布局无溢出且无币种单位入口', (WidgetTester tester) async {
    final source = _FakeSource();
    await _pumpPage(tester, source, size: const Size(320, 640));
    expect(tester.takeException(), isNull);
    await _enterAmount(tester, '123456');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('CNY'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );
  });
}
