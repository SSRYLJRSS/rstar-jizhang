// 多国货币 Stage 1 / C7：记账页币种轮盘、新换算预览与外币保存阻断回归。
//
// 全合成 DTO / 假数据源，不触碰 Rust、真实账本或网络。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create/create_tabs.dart';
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

typedef _ConvertFn = CurrencyConversionDto Function({
  required int bookId,
  required int selectedCurrencyId,
  required int inputCents,
  required String localDate,
  required int existingCurrencyId,
});

CurrencyConversionDto _dto({
  required int amountCents,
  required int selectedCurrencyId,
  int inputCents = 10000,
  String rateDate = '2026-12-15',
  String source = 'manual',
  bool est = false,
  String displayCode = 'CNY',
  String displaySymbol = '¥',
  int displayDecimals = 2,
  int currencyDecimals = 2,
}) => CurrencyConversionDto(
  amountCents: amountCents,
  currencyAmountCents: inputCents,
  currencyId: selectedCurrencyId,
  currencyRateE8: 712340000,
  currencyRateDate: rateDate,
  currencyRateSource: source,
  currencyRateEst: est,
  currencyDecimals: currencyDecimals,
  baseDecimals: displayDecimals,
  displayCurrencyCode: displayCode,
  displayCurrencySymbol: displaySymbol,
  displayCurrencyDecimals: displayDecimals,
  displayLegacyAuditReadOnly: false,
  rateLegs: const <FxRateLegDto>[],
);

class _FakeSource implements CreateDataSource {
  _FakeSource({
    this.editDetail,
    AppInfo? appInfo,
    List<CurrencyDto>? currencies,
    List<TemplateDto>? templates,
  }) : appInfo = appInfo ?? _cnyInfo,
       currencies = currencies ?? _allCurrencies,
       templates = templates ?? <TemplateDto>[];

  final DetailDto? editDetail;
  final AppInfo appInfo;
  final List<CurrencyDto> currencies;
  List<TemplateDto> templates;
  final Map<String, String> configs = <String, String>{};

  int convertCount = 0;
  final List<
    ({
      int bookId,
      int selectedCurrencyId,
      int inputCents,
      String localDate,
      int existingCurrencyId,
    })
  >
  convertCalls =
      <
        ({
          int bookId,
          int selectedCurrencyId,
          int inputCents,
          String localDate,
          int existingCurrencyId,
        })
      >[];
  _ConvertFn? onConvert;

  int saveCount = 0;
  int comboSaveCount = 0;
  DetailSaveInput? lastSave;
  ComboSaveInput? lastComboSave;
  TemplateSaveInput? lastTemplateSave;

  @override
  Future<AppInfo> openDatabase() async => appInfo;

  @override
  Future<AppInfo> switchToBook(int bookId) async => appInfo;

  @override
  Future<DetailDto> loadDetail(int id) async => editDetail!;

  @override
  Future<List<BookDto>> loadBooks() async => _books;

  @override
  Future<List<CurrencyDto>> loadCurrencies() async => currencies;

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
  Future<CurrencyConversionDto> convertAmount({
    required int bookId,
    required int selectedCurrencyId,
    required int inputCents,
    required String localDate,
    required int existingCurrencyId,
  }) async {
    convertCount += 1;
    convertCalls.add((
      bookId: bookId,
      selectedCurrencyId: selectedCurrencyId,
      inputCents: inputCents,
      localDate: localDate,
      existingCurrencyId: existingCurrencyId,
    ));
    final handler = onConvert;
    if (handler == null) throw StateError('unexpected convertAmount');
    return handler(
      bookId: bookId,
      selectedCurrencyId: selectedCurrencyId,
      inputCents: inputCents,
      localDate: localDate,
      existingCurrencyId: existingCurrencyId,
    );
  }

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
  Future<void> deleteTemplate(int id) async {}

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
  int currencyId = 2,
  int amountCents = 71234,
  int currencyAmountCents = 10000,
  int currencyRateX1000 = 9999,
}) => DetailDto(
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

TemplateDto _foreignTemplate({int currencyId = 2, int amountCents = 10000}) =>
    TemplateDto(
      id: 11,
      bookId: 1,
      name: '美元早餐',
      sort: 0,
      detailType: 0,
      amountCents: amountCents,
      currencyAmountCents: amountCents,
      currencyId: currencyId,
      currencyRateX1000: 9999,
      groupId: 10,
      categoryId: 100,
      accountId: 1,
      targetAccountId: 0,
      remark: '模板备注',
    );

Widget _host(
  Widget child, {
  CurrencyInfo currency = CurrencyInfo.cny,
  bool legacyAuditReadOnly = false,
  double textScale = 1.0,
  bool dark = false,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: legacyAuditReadOnly,
  child: MaterialApp(
    theme: dark ? buildDarkTheme() : buildLightTheme(),
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    builder: (BuildContext context, Widget? home) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: home ?? const SizedBox.shrink(),
    ),
    home: child,
  ),
);

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeSource source, {
  int? editId,
  Future<void> Function()? openManualRate,
  Size size = const Size(393, 852),
  CurrencyInfo scopeCurrency = CurrencyInfo.cny,
  bool legacyAuditReadOnly = false,
  double textScale = 1.0,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    _host(
      CreatePage(
        key: UniqueKey(),
        editId: editId,
        dataSource: source,
        openManualRate: openManualRate,
      ),
      currency: scopeCurrency,
      legacyAuditReadOnly: legacyAuditReadOnly,
      textScale: textScale,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _enterAmount(WidgetTester tester, String digits) async {
  for (final ch in digits.split('')) {
    await tester.tap(find.text(ch));
    await tester.pump();
  }
}

Future<void> _openWheel(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('create.currencyUnit')));
  await tester.pumpAndSettle();
}

Future<void> _chooseAllGroup(WidgetTester tester) async {
  await tester.tap(
    find.byKey(const ValueKey<String>('currencyWheel.group.all')),
  );
  await tester.pumpAndSettle();
}

Future<void> _dragWheelSteps(WidgetTester tester, int steps) async {
  if (steps == 0) return;
  await tester.drag(
    find.byKey(const ValueKey<String>('currencyWheel.wheel')),
    Offset(0, -48.0 * steps),
  );
  await tester.pumpAndSettle();
}

Future<void> _confirmWheel(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('currencyWheel.confirm')));
  await tester.pumpAndSettle();
}

Future<void> _saveShot(WidgetTester tester, GlobalKey key, String name) async {
  final object = key.currentContext?.findRenderObject();
  if (object is! RenderRepaintBoundary) {
    throw StateError('screenshot boundary missing: $name');
  }
  final dir = Directory('${Directory.current.path}/../build-cache/shots');
  final file = File('${dir.path}/$name');
  await tester.runAsync(() async {
    final image = await object.toImage(pixelRatio: 1.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) {
      throw StateError('screenshot encoding failed: $name');
    }
    dir.createSync(recursive: true);
    file.writeAsBytesSync(data.buffer.asUint8List());
  });
  expect(file.existsSync(), isTrue, reason: 'screenshot missing: $name');
  expect(file.lengthSync(), greaterThan(0), reason: 'screenshot empty: $name');
}

void main() {
  test('selectableCurrencies 过滤停用 / 3 位 / 未知小数位', () {
    final ids = selectableCurrencies(_allCurrencies).map((c) => c.id).toList();
    expect(ids, <int>[0, 2, 3, 4]);
    expect(isSelectableCurrency(_bhd), isFalse);
    expect(isSelectableCurrency(_gbpDisabled), isFalse);
    expect(isSelectableCurrency(_xxxUnknown), isFalse);
  });

  testWidgets('stage1_create_page_wheel_selects_usd', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);

    expect(find.text('¥ CNY'), findsOneWidget);
    // 不再显示旧币种 chip（金额单位外不出现裸 CNY chip 文案）。
    expect(find.text('CNY'), findsNothing);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();

    await _openWheel(tester);
    expect(find.byType(CurrencyWheelPicker), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.wheel')),
      findsOneWidget,
    );
    // 自绘键盘仍在，轮盘不让位弹层覆盖。
    expect(find.byType(KeyPad), findsOneWidget);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);

    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.text(r'US$ USD'), findsWidgets);
    expect(source.convertCount, greaterThan(0));
    expect(source.convertCalls.last.selectedCurrencyId, 2);
    expect(source.configs[kFxRecentCurrencyIdsKey], '2');
  });

  testWidgets('stage1_wheel_preview_uses_new_conversion', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
          source: 'frankfurter',
          est: true,
        );
    await _pumpPage(tester, source);

    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();

    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
    expect(find.textContaining('汇率 2026-12-15'), findsOneWidget);
    expect(find.textContaining('Frankfurter'), findsOneWidget);
    expect(find.textContaining('估算'), findsOneWidget);

    final call = source.convertCalls.last;
    expect(call.bookId, 1);
    expect(call.selectedCurrencyId, 2);
    expect(call.inputCents, 10000);
    expect(call.existingCurrencyId, 0);
    expect(RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(call.localDate), isTrue);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 2);
    expect(source.lastSave!.amountCents, 10000);
    expect(source.lastSave!.localDate, call.localDate);
  });

  testWidgets('stage1_rate_missing_blocks_save_with_manual_hint', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    var manualOpened = false;
    source.onConvert = ({
      required bookId,
      required selectedCurrencyId,
      required inputCents,
      required localDate,
      required existingCurrencyId,
    }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
    await _pumpPage(
      tester,
      source,
      openManualRate: () async {
        manualOpened = true;
        source.onConvert =
            ({
              required bookId,
              required selectedCurrencyId,
              required inputCents,
              required localDate,
              required existingCurrencyId,
            }) => _dto(
              amountCents: 71234,
              selectedCurrencyId: selectedCurrencyId,
              inputCents: inputCents,
            );
      },
    );

    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();

    expect(find.textContaining('缺少可用汇率'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('create.manualRate')),
      findsOneWidget,
    );
    await tester.tap(find.text('确认'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(source.saveCount, 0);
    expect(find.text('100'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('create.manualRate')));
    await tester.pumpAndSettle();
    expect(manualOpened, isTrue);
    expect(find.textContaining('缺少可用汇率'), findsNothing);
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
  });

  testWidgets('stage1_three_decimal_currency_not_selectable', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      currencies: const <CurrencyDto>[
        _cny,
        _usd,
        _bhd,
        _gbpDisabled,
        _xxxUnknown,
      ],
    );
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);
    await _openWheel(tester);
    await _chooseAllGroup(tester);

    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-5')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-6')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-7')),
      findsNothing,
    );
    expect(find.textContaining('BHD'), findsNothing);
    expect(find.textContaining('GBP'), findsNothing);
    expect(find.textContaining('XXX'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-2')),
      findsOneWidget,
    );
  });

  testWidgets(
    'stage1_templates_foreign_use_new_conversion_and_missing_rate_blocks',
    (WidgetTester tester) async {
      final source = _FakeSource(templates: <TemplateDto>[_foreignTemplate()]);
      source.onConvert = ({
        required bookId,
        required selectedCurrencyId,
        required inputCents,
        required localDate,
        required existingCurrencyId,
      }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
      await _pumpPage(tester, source);

      await tester.tap(find.text('模板'));
      await tester.pumpAndSettle();
      // 模板列表副标题按模板自身币种（原币）显示，而不是账本主币 CNY。
      expect(find.textContaining(r'支出 · 100.00 US$ USD'), findsOneWidget);
      expect(find.textContaining('100.00 ¥ CNY'), findsNothing);
      await tester.tap(find.text('美元早餐'));
      await tester.pumpAndSettle();

      expect(find.text(r'US$ USD'), findsWidgets);
      expect(find.textContaining('缺少可用汇率'), findsOneWidget);
      await tester.tap(find.text('确认'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(source.saveCount, 0);

      source.onConvert =
          ({
            required bookId,
            required selectedCurrencyId,
            required inputCents,
            required localDate,
            required existingCurrencyId,
          }) => _dto(
            amountCents: 71234,
            selectedCurrencyId: selectedCurrencyId,
            inputCents: inputCents,
          );
      await tester.tap(find.text('模板'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('美元早餐'));
      await tester.pumpAndSettle();

      expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
      expect(find.textContaining('缺少可用汇率'), findsNothing);
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();

      expect(source.saveCount, 1);
      expect(source.lastSave!.currencyId, 2);
      expect(source.lastSave!.amountCents, 10000);
      expect(source.lastSave!.localDate, isNotEmpty);
      // 不读取模板里的旧 currency_rate_x1000。
      expect(source.convertCalls.last.inputCents, 10000);
    },
  );

  testWidgets('stage1_edit_legacy_foreign_uses_new_conversion', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      editDetail: _detail(
        currencyId: 2,
        currencyAmountCents: 10000,
        amountCents: 71234,
        currencyRateX1000: 9999,
      ),
    );
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text(r'US$ USD'), findsWidgets);
    expect(find.text('100'), findsOneWidget);
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
    final previewCall = source.convertCalls.last;
    expect(previewCall.selectedCurrencyId, 2);
    expect(previewCall.inputCents, 10000);
    expect(previewCall.localDate, '2026-12-01');
    expect(previewCall.existingCurrencyId, 2);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    expect(source.lastSave!.editId, 5);
    expect(source.lastSave!.currencyId, 2);
    expect(source.lastSave!.amountCents, 10000);
    expect(source.lastSave!.localDate, '2026-12-01');
  });

  testWidgets('stage1_edit_unknown_decimals_legacy_foreign_blocks_save', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      editDetail: _detail(
        currencyId: 7,
        currencyAmountCents: 10000,
        amountCents: 71234,
      ),
    );
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => throw const BridgeError(
          message: 'FX_ERR:decimals_unsupported: unknown decimals',
        );
    await _pumpPage(tester, source, editId: 5);

    expect(find.textContaining('不支持当前小数位'), findsOneWidget);
    await tester.tap(find.text('确认'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(source.saveCount, 0);
    // 不自动改币种、不把原币金额当主币。
    expect(find.text('100'), findsOneWidget);
  });

  testWidgets('stage1_old_convert_not_called', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);

    // 主币记账不触发换算；保存不携带旧汇率参数。
    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    expect(source.convertCount, 0);
    await tester.tap(find.text('再记'));
    await tester.pumpAndSettle();
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);

    // 外币选择只走新接口且每次带 localDate；仍无旧换算路径。
    await _pumpPage(tester, source);
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    expect(source.convertCount, greaterThan(0));
    expect(
      source.convertCalls.every(
        (c) =>
            c.localDate.isNotEmpty &&
            c.selectedCurrencyId == 2 &&
            c.bookId == 1,
      ),
      isTrue,
    );
  });

  testWidgets('stage1_non_rmb_book_create_and_save', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _usdBookInfo,
      currencies: const <CurrencyDto>[_cny, _usd, _eur],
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

    expect(find.text(r'US$ USD'), findsOneWidget);
    // 非 CNY 主币账本轮盘不暴露与主币直记冲突的 CNY 行。
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-0')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.notice')),
      findsOneWidget,
    );
    expect(find.textContaining('USD'), findsWidgets);
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.cancel')),
    );
    await tester.pumpAndSettle();

    await _enterAmount(tester, '12');
    await tester.pumpAndSettle();
    expect(source.convertCount, 0);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(source.saveCount, 1);
    expect(source.lastSave!.currencyId, 0);
    expect(source.lastSave!.amountCents, 1200);
  });

  testWidgets('stage1_non_rmb_book_wheel_common_has_main', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _usdBookInfo,
      currencies: const <CurrencyDto>[_cny, _usd, _eur],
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
    await _openWheel(tester);
    // 非 CNY 主币账本「常用」包含主币 USD，不是空组也不会禁用确定。
    expect(find.text('没有可用币种'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-2')),
      findsOneWidget,
    );
    expect(find.text(r'US$ USD · 美元'), findsOneWidget);
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey<String>('currencyWheel.confirm')),
    );
    expect(confirm.onPressed, isNotNull);
    await _confirmWheel(tester);
    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.text(r'US$ USD'), findsOneWidget);
    expect(source.convertCount, 0);
  });

  testWidgets('stage1_non_rmb_book_foreign_preview_shows_cross_source', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _usdBookInfo,
      currencies: const <CurrencyDto>[_cny, _usd, _eur],
    );
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 14400,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
          source: 'cross',
          est: true,
          displayCode: 'USD',
          displaySymbol: r'US$',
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
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    // 非 CNY 主币账本 all 组过滤后为 [USD, EUR]。
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    expect(find.text('€ EUR'), findsWidgets);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();

    expect(find.textContaining(r'≈ 144.00 US$ USD'), findsOneWidget);
    expect(find.textContaining('交叉'), findsOneWidget);
    expect(find.textContaining('未知来源'), findsNothing);
    expect(find.textContaining('估算'), findsOneWidget);
    final call = source.convertCalls.last;
    expect(call.bookId, 1);
    expect(call.selectedCurrencyId, 3);
    expect(call.inputCents, 10000);
  });

  testWidgets('stage1_switch_kind_refreshes_conversion_preview', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    source.onConvert = ({
      required bookId,
      required selectedCurrencyId,
      required inputCents,
      required localDate,
      required existingCurrencyId,
    }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
    await _pumpPage(tester, source);
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    expect(find.textContaining('缺少可用汇率'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('create.conversionError')),
      findsOneWidget,
    );

    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await tester.tap(
      find.descendant(of: find.byType(CreateTabs), matching: find.text('收入')),
    );
    await tester.pumpAndSettle();

    // 切档后不沿用上一档的旧错误/旧预览。
    expect(find.textContaining('缺少可用汇率'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.conversionError')),
      findsNothing,
    );
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsNothing);

    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
  });

  testWidgets('stage1_duplicate_refreshes_conversion_date_preview', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      editDetail: _detail(
        currencyId: 2,
        currencyAmountCents: 10000,
        amountCents: 71234,
      ),
    );
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source, editId: 5);
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
    expect(source.convertCalls.last.localDate, '2026-12-01');
    final before = source.convertCount;

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();

    expect(source.convertCount, greaterThan(before));
    expect(source.convertCalls.last.localDate, isNot('2026-12-01'));
    expect(source.convertCalls.last.existingCurrencyId, 0);
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
  });

  testWidgets('stage1_old_non_rmb_readonly_ui', (WidgetTester tester) async {
    final source = _FakeSource(
      appInfo: _legacyNonRmbInfo,
      currencies: const <CurrencyDto>[_cny, _usd],
    );
    await _pumpPage(
      tester,
      source,
      scopeCurrency: CurrencyInfo.cny,
      legacyAuditReadOnly: true,
    );

    expect(find.text('¥ CNY'), findsOneWidget);
    expect(find.textContaining('待币种审计'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      warnIfMissed: false,
    );
    await tester.pumpAndSettle();
    expect(find.byType(CurrencyWheelPicker), findsNothing);

    await _enterAmount(tester, '12');
    await tester.tap(find.text('确认'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(source.saveCount, 0);
    expect(find.text('12'), findsOneWidget);
  });

  testWidgets('stage1_recent_currency_persist', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    expect(source.configs[kFxRecentCurrencyIdsKey], '2');

    // 重新打开页面：最近列表持久化，轮盘「最近」分组包含 USD。
    final again = _FakeSource()..configs.addAll(source.configs);
    again.onConvert = source.onConvert;
    await _pumpPage(tester, again);
    await _openWheel(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.group.recent')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('currencyWheel.item-2')),
      findsOneWidget,
    );
    expect(find.text(r'US$ USD'), findsWidgets);
  });

  testWidgets('stage1_wheel_cancel_restores_unit', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);

    // 取消按钮。
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.text('¥ CNY'), findsOneWidget);
    expect(source.convertCount, 0);

    // 遮罩点击。
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.text('¥ CNY'), findsOneWidget);

    // 系统返回。
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(CurrencyWheelPicker), findsNothing);
    expect(find.text('¥ CNY'), findsOneWidget);
    expect(source.configs[kFxRecentCurrencyIdsKey], isNull);
  });

  testWidgets('stage1_wheel_a11y_rows_and_confirm', (
    WidgetTester tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);
    await _openWheel(tester);
    await _chooseAllGroup(tester);

    final confirm = tester.getSemantics(
      find.byKey(const ValueKey<String>('currencyWheel.confirm')),
    );
    expect(confirm.label, contains('确定'));
    expect(confirm.flagsCollection.isButton, isTrue);

    final row = find.byKey(const ValueKey<String>('currencyWheel.item-2'));
    final rowSemantics = tester.getSemantics(row);
    expect(rowSemantics.label, contains('USD'));
    expect(rowSemantics.label, contains('美元'));
    expect(rowSemantics.flagsCollection.isButton, isTrue);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text(r'US$ USD · 美元'), findsOneWidget);
    await _confirmWheel(tester);
    expect(find.text(r'US$ USD'), findsWidgets);
    semantics.dispose();
  });

  testWidgets('stage1_wheel_320_1_5x_layout', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source, size: const Size(320, 640), textScale: 1.5);
    expect(tester.takeException(), isNull);
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    expect(tester.takeException(), isNull);

    final wheel = find.byKey(const ValueKey<String>('currencyWheel.wheel'));
    expect(wheel, findsOneWidget);
    expect(tester.getSize(wheel).height, 3 * 48);
    final wheelPanel = tester.getRect(
      find.byKey(const ValueKey<String>('currencyWheel.panel')),
    );
    final keypad = tester.getRect(find.byType(KeyPad));
    expect(wheelPanel.bottom, lessThanOrEqualTo(keypad.top));
    expect(wheelPanel.left, greaterThanOrEqualTo(0));
    expect(wheelPanel.right, lessThanOrEqualTo(320));
  });

  testWidgets('stage1_convert_error_bar_320_1_5x', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert = ({
      required bookId,
      required selectedCurrencyId,
      required inputCents,
      required localDate,
      required existingCurrencyId,
    }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
    await _pumpPage(tester, source, size: const Size(320, 640), textScale: 1.5);
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('缺少可用汇率'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('create.manualRate')),
      findsOneWidget,
    );
    expect(find.text('100'), findsOneWidget);
  });

  testWidgets('stage1_legacy_readonly_banner_320_1_5x', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(
      appInfo: _legacyNonRmbInfo,
      currencies: const <CurrencyDto>[_cny, _usd],
    );
    await _pumpPage(
      tester,
      source,
      size: const Size(320, 640),
      textScale: 1.5,
      legacyAuditReadOnly: true,
    );
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('create.legacyAuditReadOnly')),
      findsOneWidget,
    );
    expect(find.textContaining('待币种审计'), findsOneWidget);
  });

  testWidgets('stage1_wheel_zero_decimal_currency_rebuilds_amount', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 4800,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
          currencyDecimals: 0,
        );
    await _pumpPage(tester, source);
    await _enterAmount(tester, '12.34');
    await tester.pumpAndSettle();
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    // CNY→USD→EUR→JPY（3 步；同 group 可见项顺序）。
    await _dragWheelSteps(tester, 3);
    await _confirmWheel(tester);
    await tester.pumpAndSettle();

    expect(find.text('JP¥ JPY'), findsWidgets);
    expect(find.text('12'), findsOneWidget);
    await tester.tap(find.text('.'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('12'), findsOneWidget);
  });

  testWidgets('stage1_loan_foreign_edit_echo_save', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(editDetail: _foreignLoanDetail());
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text(r'US$ USD'), findsWidgets);
    expect(find.text('100'), findsOneWidget);
    expect(find.text('借出'), findsWidgets);
    expect(find.text('自己'), findsOneWidget);
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);
    final previewCall = source.convertCalls.last;
    expect(previewCall.selectedCurrencyId, 2);
    expect(previewCall.inputCents, 10000);
    expect(previewCall.existingCurrencyId, 2);

    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(source.saveCount, 1);
    final saved = source.lastSave!;
    expect(saved.editId, 5);
    expect(saved.detailType, 3);
    expect(saved.currencyId, 2);
    expect(saved.amountCents, 10000);
    expect(saved.counterpartyMemberId, isNull);
  });

  testWidgets('stage1_loan_foreign_edit_missing_rate_blocks_save', (
    WidgetTester tester,
  ) async {
    final blocked = _FakeSource(editDetail: _foreignLoanDetail());
    blocked.onConvert = ({
      required bookId,
      required selectedCurrencyId,
      required inputCents,
      required localDate,
      required existingCurrencyId,
    }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
    await _pumpPage(tester, blocked, editId: 5);
    expect(find.textContaining('缺少可用汇率'), findsOneWidget);
    await tester.tap(find.text('确认'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(blocked.saveCount, 0);
    expect(find.text('100'), findsOneWidget);
  });

  testWidgets('stage1_loan_foreign_create_wheel_preview_and_save', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await _pumpPage(tester, source);

    await tester.tap(find.text('借贷'));
    await tester.pumpAndSettle();
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    expect(find.textContaining('≈ 712.34 ¥ CNY'), findsOneWidget);

    await tester.tap(find.text('对方'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自己').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();

    expect(source.saveCount, 1);
    final saved = source.lastSave!;
    expect(saved.editId, 0);
    expect(saved.detailType, 3);
    expect(saved.currencyId, 2);
    expect(saved.amountCents, 10000);
    expect(saved.counterpartyMemberId, 1);
  });

  testWidgets('stage1_loan_foreign_edit_320_1_5x_screenshot', (
    WidgetTester tester,
  ) async {
    final source = _FakeSource(editDetail: _foreignLoanDetail());
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final shotKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: _host(CreatePage(dataSource: source, editId: 5), textScale: 1.5),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _saveShot(tester, shotKey, 'SCOPE59_loan_foreign_edit_320_1_5x.png');
  });

  testWidgets('stage1_synthetic_screenshots', (WidgetTester tester) async {
    final source = _FakeSource();
    source.onConvert =
        ({
          required bookId,
          required selectedCurrencyId,
          required inputCents,
          required localDate,
          required existingCurrencyId,
        }) => _dto(
          amountCents: 71234,
          selectedCurrencyId: selectedCurrencyId,
          inputCents: inputCents,
        );
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final shotKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: _host(CreatePage(dataSource: source)),
      ),
    );
    await tester.pumpAndSettle();
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _saveShot(tester, shotKey, 'C7_create_393_light_currency_wheel.png');

    // 320 深色：提示条/错误条合成。
    await tester.tap(
      find.byKey(const ValueKey<String>('currencyWheel.cancel')),
    );
    await tester.pumpAndSettle();
    await tester.binding.setSurfaceSize(const Size(320, 640));
    source.onConvert = ({
      required bookId,
      required selectedCurrencyId,
      required inputCents,
      required localDate,
      required existingCurrencyId,
    }) => throw const BridgeError(message: 'FX_ERR:rate_missing: no rate');
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: _host(CreatePage(dataSource: source), dark: true),
      ),
    );
    await tester.pumpAndSettle();
    await _openWheel(tester);
    await _chooseAllGroup(tester);
    await _dragWheelSteps(tester, 1);
    await _confirmWheel(tester);
    await _enterAmount(tester, '100');
    await tester.pumpAndSettle();
    await _saveShot(
      tester,
      shotKey,
      'C7_create_320_dark_rate_missing_error_bar.png',
    );

    // 旧非 RMB 只读提示合成。
    final legacy = _FakeSource(
      appInfo: _legacyNonRmbInfo,
      currencies: const <CurrencyDto>[_cny, _usd],
    );
    await tester.binding.setSurfaceSize(const Size(320, 800));
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotKey,
        child: _host(CreatePage(dataSource: legacy), legacyAuditReadOnly: true),
      ),
    );
    await tester.pumpAndSettle();
    await _saveShot(
      tester,
      shotKey,
      'C7_create_320_light_legacy_audit_readonly.png',
    );
  });
}
