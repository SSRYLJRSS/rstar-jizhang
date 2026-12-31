// UI-04 回归：记一笔页 v5.2 布局、四档切换、常用分类、完整分类搜索与统一保存。
//
// 依据 v5 迁移期页面规格、工作包与验收文档「记一笔」（内部文档已清理）：
// - 四档切换不清空不应丢失的输入；
// - 支出/收入常用分类恰好 8 个、两行四列，标题右侧「全部分类」始终可见；
// - 完整分类选择器跨大类搜索，结果行显示「大类 / 小类」；
// - 无结果提示 + 清除恢复双列；
// - 选择分类后金额 / 备注 / 账户仍保留；
// - 保存失败保留全部输入；
// - 再记只清金额与备注；
// - 编辑时未显式改对方，`counterpartyMemberId` 按补丁语义提交（ADR-0081）。
//
// 页面数据访问通过 CreateDataSource 注入合成数据，不触碰真实账单与 Rust。

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/category_group_tile.dart';
import 'package:rstar_flutter/src/design/components/dual_pane_picker.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/create/create_data_source.dart';
import 'package:rstar_flutter/src/pages/create_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/record/model/record_models.dart';
import 'package:rstar_flutter/src/record/widgets/record_media_section.dart';
import 'package:rstar_flutter/src/record/widgets/record_time_row.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_picker.dart';

// ---------------------------------------------------------------------------
// 合成数据
// ---------------------------------------------------------------------------

const AppInfo _appInfo = AppInfo(
  bookId: 1,
  bookName: '测试账本',
  currencyId: 1,
  monthStart: 1,
  displayCurrencyCode: 'CNY',
  displayCurrencySymbol: '¥',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
  pendingMigration: false,
);

const List<BookDto> _books = <BookDto>[
  BookDto(
    id: 1,
    name: '测试账本',
    currencyId: 1,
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

const List<MemberDto> _members = <MemberDto>[
  MemberDto(
    id: 1,
    bookId: 1,
    name: '自己',
    isDefault: true,
    avatarPath: '',
    deleted: false,
  ),
  MemberDto(
    id: 2,
    bookId: 1,
    name: '家人',
    isDefault: false,
    avatarPath: '',
    deleted: false,
  ),
];

const List<AccountDto> _accounts = <AccountDto>[
  AccountDto(id: 1, name: '现金', kind: 0, balanceCents: 0),
  AccountDto(id: 2, name: '储蓄卡', kind: 1, balanceCents: 0),
];

CategoryDto _cat(int id, int groupId, String name) =>
    CategoryDto(id: id, groupId: groupId, name: name);

/// 支出：餐饮 6 个 + 交通 4 个（共 10 个，常用只取前 8 个）。
final List<CategoryDto> _foodCats = <CategoryDto>[
  _cat(100, 10, '早餐'),
  _cat(101, 10, '午餐'),
  _cat(102, 10, '晚餐'),
  _cat(103, 10, '零食'),
  _cat(104, 10, '饮料'),
  _cat(105, 10, '水果'),
];
final List<CategoryDto> _trafficCats = <CategoryDto>[
  _cat(200, 11, '地铁'),
  _cat(201, 11, '打车'),
  _cat(202, 11, '公交'),
  _cat(203, 11, '加油'),
];
final List<CategoryDto> _incomeCats = <CategoryDto>[
  _cat(300, 20, '工资'),
  _cat(301, 20, '奖金'),
  _cat(302, 20, '红包'),
  _cat(303, 20, '利息'),
  _cat(304, 20, '退款'),
  _cat(305, 20, '报销'),
  _cat(306, 20, '投资'),
  _cat(307, 20, '兼职'),
  _cat(308, 20, '其它收入'),
];
final List<CategoryDto> _loanCats = <CategoryDto>[
  _cat(400, 30, '借入'),
  _cat(401, 30, '借出'),
];

final Map<int, List<CategoryGroupDto>> _groupsByType =
    <int, List<CategoryGroupDto>>{
      0: const <CategoryGroupDto>[
        CategoryGroupDto(id: 10, name: '餐饮', detailType: 0),
        CategoryGroupDto(id: 11, name: '交通', detailType: 0),
      ],
      1: const <CategoryGroupDto>[
        CategoryGroupDto(id: 20, name: '收入', detailType: 1),
      ],
      3: const <CategoryGroupDto>[
        CategoryGroupDto(id: 30, name: '借贷', detailType: 3),
      ],
    };

final Map<int, List<CategoryGroupTreeDto>> _treeByType =
    <int, List<CategoryGroupTreeDto>>{
      0: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 10,
          name: '餐饮',
          detailType: 0,
          categories: _foodCats,
        ),
        CategoryGroupTreeDto(
          id: 11,
          name: '交通',
          detailType: 0,
          categories: _trafficCats,
        ),
      ],
      1: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 20,
          name: '收入',
          detailType: 1,
          categories: _incomeCats,
        ),
      ],
      3: <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 30,
          name: '借贷',
          detailType: 3,
          categories: _loanCats,
        ),
      ],
    };

final Map<int, List<CategoryDto>> _catsByGroup = <int, List<CategoryDto>>{
  10: _foodCats,
  11: _trafficCats,
  20: _incomeCats,
  30: _loanCats,
};

/// 编辑态合成支出明细（旧分摊字段已退场，只保留当前 DTO 字段）。
DetailDto _editDetail({
  int amountCents = 1234,
  int refundCents = 0,
  int comboGroupId = 0,
  int preferentialCents = 0,
  int feeCents = 0,
  int? timeMs,
  String remark = '旧备注',
  String address = '',
  int photoCount = 0,
  String imgJson = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: comboGroupId,
  id: 5,
  detailType: 0,
  timeMs: timeMs ?? DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: '-',
  categoryName: '早餐',
  accountName: '现金',
  remark: remark,
  groupId: 10,
  categoryId: 100,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 1,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  preferentialCents: preferentialCents,
  refundCents: refundCents,
  feeCents: feeCents,
  includeInBudget: true,
  countsInRegularStats: true,
  paid: true,
  dueDateMs: 0,
  photoCount: photoCount,
  address: address,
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

/// 编辑态合成借贷明细：借出 12.34 / 借出分类 / 现金 / 对方「家人」/ 带还款日。
DetailDto _loanDetail({
  int counterpartyMemberId = 2,
  String counterpartyMemberName = '家人',
  bool counterpartyMemberDeleted = false,
  int amountCents = 1234,
  int categoryId = 401,
  String categoryName = '借出',
  int currencyId = 1,
  int currencyAmountCents = 0,
  int dueDateMs = 0,
  String remark = '旧借款',
  String address = '',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: 5,
  detailType: 3,
  timeMs: DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: '+',
  categoryName: categoryName,
  accountName: '现金',
  remark: remark,
  groupId: 30,
  categoryId: categoryId,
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
  comboName: '',
  splitParentId: 0,
  mergedIntoId: 0,
  importBatchId: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: false,
  paid: false,
  dueDateMs: dueDateMs,
  photoCount: 0,
  address: address,
  linkId: 0,
  checked: false,
  imgJson: '',
  counterpartyMemberId: counterpartyMemberId,
  counterpartyMemberName: counterpartyMemberName,
  counterpartyMemberDeleted: counterpartyMemberDeleted,
);

/// 合成模板：支出 9 元 / 早餐 / 现金，带备注。
TemplateDto _template({int amountCents = 900}) => TemplateDto(
  id: 1,
  bookId: 1,
  name: '早餐模板',
  sort: 0,
  detailType: 0,
  amountCents: amountCents,
  currencyAmountCents: 0,
  currencyId: 1,
  currencyRateX1000: 1000,
  groupId: 10,
  categoryId: 100,
  accountId: 1,
  targetAccountId: 0,
  remark: '模板备注',
);

// ---------------------------------------------------------------------------
// 可注入数据源
// ---------------------------------------------------------------------------
class _FakeCreateDataSource implements CreateDataSource {
  _FakeCreateDataSource({
    this.editDetail,
    AppInfo? appInfo,
    List<BookDto>? books,
    List<MemberDto>? members,
    List<AccountDto>? accounts,
  }) : appInfo = appInfo ?? _appInfo,
       books = books ?? _books,
       members = members ?? _members,
       accounts = accounts ?? _accounts;

  final DetailDto? editDetail;
  final AppInfo appInfo;
  final List<BookDto> books;
  final List<MemberDto> members;
  final List<AccountDto> accounts;

  final Map<String, String> configs = <String, String>{};

  DetailSaveInput? lastSave;
  Object? saveError;
  int saveCount = 0;
  List<TemplateDto> templates = <TemplateDto>[];
  TemplateSaveInput? lastTemplateSave;
  String? lastTemplateFromDetailName;
  final List<int> deletedTemplateIds = <int>[];
  List<RefundDto> refunds = <RefundDto>[];
  RefundSaveInput? lastRefundSave;
  final List<int> deletedRefundIds = <int>[];

  /// 分类管理返回后模拟「新建了分类」：覆盖分类树与组内二级分类。
  List<CategoryGroupTreeDto>? treeOverride;
  Map<int, List<CategoryDto>>? catsByGroupOverride;

  @override
  Future<AppInfo> openDatabase() async => appInfo;

  @override
  Future<AppInfo> switchToBook(int bookId) async => appInfo;

  @override
  Future<DetailDto> loadDetail(int id) async => editDetail!;

  @override
  Future<List<BookDto>> loadBooks() async => books;

  @override
  Future<List<MemberDto>> loadMembers(int bookId) async => members;

  @override
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10}) async =>
      const <String>[];

  @override
  Future<List<AccountDto>> loadAccounts(int bookId) async => accounts;

  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) async =>
      _groupsByType[detailType] ?? const <CategoryGroupDto>[];

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) async =>
      treeOverride ??
      _treeByType[storageType] ??
      const <CategoryGroupTreeDto>[];

  @override
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId) async =>
      catsByGroupOverride?[groupId] ??
      _catsByGroup[groupId] ??
      const <CategoryDto>[];

  /// 新建分类的合成 id（不触碰真实账本）。
  int _nextCategoryId = 9000;

  @override
  Future<int> insertGroup(int bookId, int detailType, String name) async {
    final id = _nextCategoryId++;
    final base = List<CategoryGroupTreeDto>.from(
      treeOverride ?? _treeByType[detailType] ?? const <CategoryGroupTreeDto>[],
    );
    base.add(
      CategoryGroupTreeDto(
        id: id,
        name: name,
        detailType: detailType,
        categories: const <CategoryDto>[],
      ),
    );
    treeOverride = base;
    return id;
  }

  @override
  Future<int> insertCategory(int bookId, int groupId, String name) async {
    final id = _nextCategoryId++;
    final base =
        treeOverride ??
        _treeByType.values.firstWhere(
          (tree) => tree.any((g) => g.id == groupId),
          orElse: () => const <CategoryGroupTreeDto>[],
        );
    treeOverride = <CategoryGroupTreeDto>[
      for (final g in base)
        if (g.id == groupId)
          CategoryGroupTreeDto(
            id: g.id,
            name: g.name,
            detailType: g.detailType,
            categories: <CategoryDto>[
              ...g.categories,
              CategoryDto(id: id, groupId: g.id, name: name),
            ],
          )
        else
          g,
    ];
    return id;
  }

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
  Future<int> saveTemplateFromDetail(int detailId, String name) async {
    lastTemplateFromDetailName = name;
    return 99;
  }

  @override
  Future<void> deleteTemplate(int id) async {
    deletedTemplateIds.add(id);
    templates = <TemplateDto>[
      for (final t in templates)
        if (t.id != id) t,
    ];
  }

  @override
  Future<List<RefundDto>> loadDetailRefunds(int parentId) async => refunds;

  @override
  Future<int> saveDetailRefund(RefundSaveInput input) async {
    lastRefundSave = input;
    return 7;
  }

  @override
  Future<void> deleteDetailRefund(int id) async {
    deletedRefundIds.add(id);
  }

  List<DetailDto> comboParts = <DetailDto>[];
  ComboSaveInput? lastComboSave;
  int comboSaveCount = 0;

  @override
  Future<List<DetailDto>> loadComboParts(int detailId) async => comboParts;

  @override
  Future<List<int>> saveCombo(ComboSaveInput input) async {
    comboSaveCount += 1;
    lastComboSave = input;
    final error = saveError;
    if (error != null) throw error;
    return <int>[for (var i = 0; i < input.parts.length; i++) i + 1];
  }

  @override
  Future<void> deleteCombo(int groupId) async {}
}

/// 缺分类账本：所有分类查询都为空（首装/第二账本/导入后无分类）。
class _EmptyCategorySource extends _FakeCreateDataSource {
  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) async =>
      const <CategoryGroupDto>[];

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) async => const <CategoryGroupTreeDto>[];
}

/// 除当前账本外还有一本可复制来源。
class _TwoBookSource extends _EmptyCategorySource {
  @override
  Future<List<BookDto>> loadBooks() async => const <BookDto>[
    BookDto(
      id: 1,
      name: '测试账本',
      currencyId: 1,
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
      name: '旧账本',
      currencyId: 1,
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
  ];
}

Widget _host(
  Widget child, {
  CurrencyInfo currency = const CurrencyInfo(
    id: 1,
    code: 'CNY',
    symbol: '¥',
    decimals: 2,
  ),
  Locale locale = const Locale('zh'),
  TextScaler? textScaler,
  bool dark = false,
}) => CurrencyScope(
  currency: currency,
  legacyAuditReadOnly: false,
  child: MaterialApp(
    theme: dark ? buildDarkTheme() : buildLightTheme(),
    locale: locale,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    builder: (BuildContext context, Widget? child) {
      if (textScaler == null) return child!;
      return MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: textScaler),
        child: child!,
      );
    },
    home: child,
  ),
);

Future<void> _pumpPage(
  WidgetTester tester,
  _FakeCreateDataSource source, {
  int? editId,
  int? initialOccurredMs,
  Future<void> Function()? openCategories,
  Size size = const Size(393, 852),
  Locale locale = const Locale('zh'),
  TextScaler? textScaler,
  bool dark = false,
  CurrencyInfo currency = const CurrencyInfo(
    id: 1,
    code: 'CNY',
    symbol: '¥',
    decimals: 2,
  ),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    _host(
      CreatePage(
        editId: editId,
        initialOccurredMs: initialOccurredMs,
        dataSource: source,
        openCategories: openCategories,
      ),
      currency: currency,
      locale: locale,
      textScaler: textScaler,
      dark: dark,
    ),
  );
  await tester.pumpAndSettle();
}

/// 点击前先滚动到可见（页面主体可滚动）。
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Rect _keyRect(WidgetTester tester, String key) {
  final finder = find.byKey(ValueKey<String>(key));
  expect(finder, findsOneWidget, reason: key);
  return tester.getRect(finder);
}

String _kindLabel(EntryKind kind, RstarStrings s) => switch (kind) {
  EntryKind.expense => s.kindExpense,
  EntryKind.income => s.kindIncome,
  EntryKind.transfer => s.kindTransfer,
  EntryKind.loan => s.kindLoan,
};

Future<void> _selectKind(
  WidgetTester tester,
  EntryKind kind,
  RstarStrings s,
) async {
  if (kind == EntryKind.expense) return;
  await tester.tap(find.text(_kindLabel(kind, s)).first);
  await tester.pumpAndSettle();
}

void _expectTrailingAxis(
  WidgetTester tester,
  String rowKey,
  String trailingKey, {
  String? valueKey,
  List<String> actionKeys = const <String>[],
}) {
  final row = _keyRect(tester, rowKey);
  final trailing = _keyRect(tester, trailingKey);
  expect(row.height, closeTo(Tokens.rowHeight, 0.01), reason: '$rowKey 行高');
  expect(
    trailing.right,
    closeTo(row.right - Tokens.s16, 0.01),
    reason: '$rowKey trailing 右轴线',
  );
  if (valueKey == null) return;
  final expectedValueRight = actionKeys.isEmpty
      ? trailing.right - Tokens.iconMd - Tokens.s4
      : _keyRect(tester, actionKeys.first).left;
  expect(
    _keyRect(tester, valueKey).right,
    closeTo(expectedValueRight, 0.01),
    reason: '$rowKey 值区右轴线',
  );
}

void _expectLabelColumn(
  WidgetTester tester,
  String rowKey,
  String labelKey, {
  required double width,
}) {
  final row = _keyRect(tester, rowKey);
  final label = _keyRect(tester, labelKey);
  expect(label.left, closeTo(row.left + Tokens.s16, 0.01));
  expect(label.width, closeTo(width, 0.01));
}

Semantics _wheelColumn(WidgetTester tester, String name) =>
    tester.widget<Semantics>(
      find.byKey(ValueKey<String>('dateTimeWheel.column.$name')),
    );

Future<void> _stepWheel(WidgetTester tester, String name, int delta) async {
  final properties = _wheelColumn(tester, name).properties;
  if (delta > 0) {
    properties.onIncrease!();
  } else {
    properties.onDecrease!();
  }
  await tester.pumpAndSettle();
}

Future<void> _enterAmount(WidgetTester tester, String digits) async {
  for (final ch in digits.split('')) {
    await tester.tap(find.text(ch));
    await tester.pump();
  }
}

Future<void> _openAllCategories(WidgetTester tester) async {
  await _tapVisible(tester, find.text('全部分类'));
}

Future<void> _setRemark(WidgetTester tester, String text) async {
  await _tapVisible(tester, find.text('备注…'));
  await tester.enterText(find.byType(TextField), text);
  await tester.pump();
  await tester.tap(find.text('保存'));
  await tester.pumpAndSettle();
}

/// 时间行显示值随当前日期在「今天 / 当年 MM-dd / 跨年 yyyy-MM-dd」间切换；
/// 用共享文案生成断言，避免测试在跨年或恰好当天时过期。
String _timeRowLabel(int occurredMs) =>
    recordOccurredLabel(occurredMs, const RstarStringsZh());

void main() {
  testWidgets('四档切换保留金额输入且不清空', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    expect(find.text('12'), findsOneWidget);
    // 单币种记账：金额区不显示币种单位/代码，也没有币种轮盘入口。
    expect(find.textContaining('CNY'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.currencyUnit')),
      findsNothing,
    );

    await _tapVisible(tester, find.text('收入'));
    // 收入档是独立金额缓冲，初始仍为 0.00
    expect(find.text('0.00'), findsOneWidget);

    await _tapVisible(tester, find.text('支出'));
    expect(find.text('12'), findsOneWidget);
  });

  testWidgets('支出/收入常用分类恰好 8 个两行四列，「全部分类」始终可见', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    expect(find.text('常用分类'), findsOneWidget);
    expect(find.text('全部分类'), findsOneWidget);

    // 前 8 个（跨组顺序）：餐饮 6 + 交通前 2
    for (final name in <String>[
      '早餐',
      '午餐',
      '晚餐',
      '零食',
      '饮料',
      '水果',
      '地铁',
      '打车',
    ]) {
      expect(find.text(name), findsWidgets, reason: '常用分类应包含 $name');
    }
    // 第 9/10 个不能进入常用网格（也不能用「全部」占第 9 格）
    expect(find.text('公交'), findsNothing);
    expect(find.text('加油'), findsNothing);

    // 收入档同样 8 个常用分类，标题与「全部分类」仍可见
    await _tapVisible(tester, find.text('收入'));
    expect(find.text('常用分类'), findsOneWidget);
    expect(find.text('全部分类'), findsOneWidget);
    for (final name in <String>[
      '工资',
      '奖金',
      '红包',
      '利息',
      '退款',
      '报销',
      '投资',
      '兼职',
    ]) {
      expect(find.text(name), findsWidgets, reason: '收入常用分类应包含 $name');
    }
    expect(find.text('其它收入'), findsNothing);
  });

  testWidgets('常用分类预排与 Rust payload 同输入 parity（组序优先、组内 common_sort/sort）', (
    WidgetTester tester,
  ) async {
    final source = _FakeCreateDataSource()
      ..treeOverride = <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 701,
          name: '第一组',
          detailType: 0,
          categories: const <CategoryDto>[
            CategoryDto(id: 7102, groupId: 701, name: '组一·十早'),
            CategoryDto(id: 7101, groupId: 701, name: '组一·十'),
            CategoryDto(id: 7103, groupId: 701, name: '组一·十一'),
          ],
        ),
        CategoryGroupTreeDto(
          id: 702,
          name: '第二组',
          detailType: 0,
          categories: <CategoryDto>[
            for (var i = 0; i < 12; i++)
              CategoryDto(
                id: 7200 + i,
                groupId: 702,
                name: '组二${i.toString().padLeft(2, '0')}',
              ),
          ],
        ),
      ];
    await _pumpPage(tester, source);

    expect(find.text('常用分类'), findsOneWidget);
    const expected = <String>[
      '组一·十早',
      '组一·十',
      '组一·十一',
      '组二00',
      '组二01',
      '组二02',
      '组二03',
      '组二04',
    ];
    final positions = <Offset>[];
    for (final name in expected) {
      final finder = find.text(name);
      expect(finder, findsWidgets, reason: name);
      positions.add(tester.getTopLeft(finder.first));
    }
    for (var i = 1; i < positions.length; i++) {
      final prev = positions[i - 1];
      final cur = positions[i];
      final sameRow = (cur.dy - prev.dy).abs() <= 0.5;
      final inOrder = sameRow ? cur.dx > prev.dx : cur.dy > prev.dy + 0.5;
      expect(
        inOrder,
        isTrue,
        reason: '${expected[i - 1]} 应在 ${expected[i]} 之前: $prev -> $cur',
      );
    }
    expect(find.text('组二05'), findsNothing);
  });

  testWidgets('320dp 下页面与完整分类双列仍可用且不溢出', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(CreatePage(dataSource: _FakeCreateDataSource())),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await _openAllCategories(tester);
    expect(find.byKey(DualPanePicker.groupListKey), findsOneWidget);
    expect(find.byKey(DualPanePicker.itemListKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('照片缩略图与预览按边界约束解码宽度', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    debugSetPhotoPathCacheForTest('/synthetic/gen-1', generationName: 'gen-1');
    addTearDown(resetPhotoPathCacheForTest);
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(
        photoCount: 1,
        imgJson: encodePhotoPaths(const <String>['book_1/photo.jpg']),
      ),
    );
    await _pumpPage(tester, source, editId: 5);

    final thumb = find.descendant(
      of: find.byType(RecordMediaSection),
      matching: find.byType(Image),
    );
    expect(thumb, findsOneWidget);
    final thumbImage = tester.widget<Image>(thumb);
    expect((thumbImage.image as ResizeImage).width, 72 * 2);

    await tester.ensureVisible(thumb);
    await tester.pumpAndSettle();
    final photoTap = tester.widget<GestureDetector>(
      find.ancestor(of: thumb, matching: find.byType(GestureDetector)).first,
    );
    photoTap.onTap!();
    await tester.pumpAndSettle();
    final preview = find.descendant(
      of: find.byType(InteractiveViewer),
      matching: find.byType(Image),
    );
    expect(preview, findsOneWidget);
    final previewImage = tester.widget<Image>(preview);
    final resized = previewImage.image as ResizeImage;
    expect(resized.width, 2048);
    expect(resized.height, isNull);
  });

  testWidgets('转账/借贷不显示普通收支常用分类，借贷显示对方与还款日表单行', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('转账'));
    expect(find.text('常用分类'), findsNothing);
    expect(find.text('全部分类'), findsNothing);

    await _tapVisible(tester, find.text('借贷'));
    expect(find.text('常用分类'), findsNothing);
    expect(find.text('对方'), findsOneWidget);
    expect(find.text('还款日'), findsOneWidget);
    // item 54 方案 B：借贷「对方」仍保留最小成员选择器。
    await _tapVisible(tester, find.text('对方'));
    expect(find.text('家人'), findsOneWidget);
    await tester.tap(find.text('家人'));
    await tester.pumpAndSettle();
    expect(find.text('家人'), findsOneWidget);
  });

  testWidgets('完整分类选择器跨大类搜索，结果行显示「大类 / 小类」', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _openAllCategories(tester);
    expect(find.byKey(DualPanePicker.groupListKey), findsOneWidget);

    // 当前展开餐饮，搜索「地铁」应命中交通组
    await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '地铁');
    await tester.pumpAndSettle();

    expect(find.byKey(DualPanePicker.groupListKey), findsNothing);
    expect(find.byKey(DualPanePicker.searchResultListKey), findsOneWidget);
    expect(find.text('交通 / 地铁', findRichText: true), findsOneWidget);

    await tester.tap(find.text('交通 / 地铁', findRichText: true));
    await tester.pumpAndSettle();
    // 选择后立即返回同一分类（分类行 + 常用网格都会显示该名称）
    expect(find.text('地铁'), findsWidgets);
  });

  testWidgets('完整分类选择器共用直角分组行，左右两列无行间横线', (WidgetTester tester) async {
    await _pumpPage(tester, _FakeCreateDataSource());
    await _openAllCategories(tester);
    final context = tester.element(find.byKey(DualPanePicker.groupListKey));
    final hairline = Tokens.hairlineOf(context);
    final hairlineFinder = find.byWidgetPredicate(
      (Widget widget) =>
          widget is Container &&
          (widget.color == hairline ||
              (widget.decoration is BoxDecoration &&
                  (widget.decoration! as BoxDecoration).color == hairline)),
    );

    expect(find.byType(CategoryGroupTile), findsNWidgets(2));
    // 选择器内只剩两列之间的竖向分隔（Sheet 顶部的拖拽把手不属于双列）。
    expect(
      find.descendant(
        of: find.byType(DualPanePicker<RecordCategory>),
        matching: hairlineFinder,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(DualPanePicker.groupListKey),
        matching: hairlineFinder,
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(DualPanePicker.itemListKey),
        matching: hairlineFinder,
      ),
      findsNothing,
    );

    final foodFinder = find.widgetWithText(CategoryGroupTile, '餐饮');
    expect(tester.widget<CategoryGroupTile>(foodFinder).selected, isTrue);
    final bg =
        tester
                .widgetList<Container>(
                  find.descendant(
                    of: foodFinder,
                    matching: find.byType(Container),
                  ),
                )
                .firstWhere((Container c) => c.decoration is BoxDecoration)
                .decoration!
            as BoxDecoration;
    expect(bg.color, Tokens.fillOf(context));
    expect(bg.borderRadius, isNull);

    final ink = find
        .ancestor(of: find.text('餐饮'), matching: find.byType(InkWell))
        .first;
    expect(
      tester.getSize(ink).height,
      greaterThanOrEqualTo(Tokens.touchTarget),
    );
  });

  testWidgets('分类选择器「+」菜单两项：新建一级 / 在当前一级下新建二级', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);
    await _openAllCategories(tester);

    await tester.tap(find.byKey(const ValueKey<String>('categoryPicker.add')));
    await tester.pumpAndSettle();

    expect(find.text('新建一级分类'), findsOneWidget);
    expect(find.textContaining('下新建二级分类'), findsOneWidget);
  });

  testWidgets('选择器「管理分类」返回后重载并重开，新建分类可选', (WidgetTester tester) async {
    var opened = 0;
    final source = _FakeCreateDataSource();
    Future<void> openCategories() async {
      opened += 1;
      // 模拟在分类管理页新建了「夜宵」：返回时数据源已含新分类。
      final food = <CategoryDto>[..._foodCats, _cat(106, 10, '夜宵')];
      source.treeOverride = <CategoryGroupTreeDto>[
        CategoryGroupTreeDto(
          id: 10,
          name: '餐饮',
          detailType: 0,
          categories: food,
        ),
        CategoryGroupTreeDto(
          id: 11,
          name: '交通',
          detailType: 0,
          categories: _trafficCats,
        ),
      ];
      source.catsByGroupOverride = <int, List<CategoryDto>>{
        10: food,
        11: _trafficCats,
      };
    }

    await _pumpPage(tester, source, openCategories: openCategories);
    await _openAllCategories(tester);

    await tester.tap(find.text('管理分类'));
    await tester.pumpAndSettle();

    expect(opened, 1);
    // 返回后选择器已重开，新建分类出现在当前组内（页面常用网格里也有一份）。
    expect(find.byKey(DualPanePicker.itemListKey), findsOneWidget);
    final newCategoryInPicker = find.descendant(
      of: find.byKey(DualPanePicker.itemListKey),
      matching: find.text('夜宵'),
    );
    expect(newCategoryInPicker, findsOneWidget);

    await tester.tap(newCategoryInPicker);
    await tester.pumpAndSettle();
    expect(find.text('夜宵'), findsWidgets);
  });

  testWidgets('搜索无结果显示提示，清除后恢复双列', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _openAllCategories(tester);
    await tester.enterText(find.byKey(DualPanePicker.searchFieldKey), '不存在的分类');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配分类'), findsOneWidget);

    await tester.tap(find.byKey(DualPanePicker.emptyClearButtonKey));
    await tester.pumpAndSettle();

    expect(find.text('没有匹配分类'), findsNothing);
    expect(find.byKey(DualPanePicker.groupListKey), findsOneWidget);
    final field = tester.widget<TextField>(
      find.byKey(DualPanePicker.searchFieldKey),
    );
    expect(field.controller!.text, isEmpty);
  });

  testWidgets('选择分类后金额 / 备注 / 账户仍保留', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    await _setRemark(tester, '午饭');
    expect(find.text('午饭'), findsOneWidget);

    await _openAllCategories(tester);
    await tester.tap(find.text('交通'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(DualPanePicker.itemListKey),
        matching: find.text('地铁'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('地铁'), findsWidgets);
    expect(find.text('12'), findsOneWidget);
    expect(find.text('午饭'), findsOneWidget);
    expect(find.text('现金'), findsOneWidget);
  });

  testWidgets('保存失败保留全部输入并提示', (WidgetTester tester) async {
    final source = _FakeCreateDataSource()..saveError = StateError('boom');
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('确认'));

    expect(find.text('保存失败'), findsOneWidget);
    expect(find.text('12'), findsOneWidget);
    expect(find.text('现金'), findsOneWidget);
    expect(find.text('早餐'), findsWidgets);
  });

  testWidgets('再记只清金额与备注，保留分类 / 账户 / 日期', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    await _setRemark(tester, '午饭');

    await _tapVisible(tester, find.text('再记'));

    expect(find.text('0.00'), findsOneWidget);
    expect(find.text('午饭'), findsNothing);
    expect(find.text('备注…'), findsOneWidget);
    // 分类与账户保留
    expect(find.text('早餐'), findsWidgets);
    expect(find.text('现金'), findsOneWidget);
    expect(source.saveCount, 1);
  });

  testWidgets('编辑态复制：改为新建并默认用当前时间', (WidgetTester tester) async {
    final source = _FakeCreateDataSource(editDetail: _editDetail());
    await _pumpPage(tester, source, editId: 5);

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    // 已脱离编辑态：标题不再是「编辑明细」，保存走新建。
    expect(find.text('编辑明细'), findsNothing);
    // 复制提示 SnackBar 会短暂盖住底部保存按钮，等它消失。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('确认'));
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 0);
    final originalMs = DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch;
    final savedMs = input.occurredAtMs.toInt();
    expect(savedMs, isNot(originalMs));
    expect(
      (savedMs - DateTime.now().millisecondsSinceEpoch).abs(),
      lessThan(60 * 1000),
    );
  });

  testWidgets('编辑支出未改成员：不写旧分摊/标签/商家字段，显式清除对方为 0', (WidgetTester tester) async {
    final source = _FakeCreateDataSource(editDetail: _editDetail());
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('12.34'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));

    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.counterpartyMemberId, 0);
  });

  testWidgets('编辑旧分摊支出改金额：不做分摊合计校验，只提交对方补丁 0', (WidgetTester tester) async {
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(amountCents: 1001),
    );
    await _pumpPage(tester, source, editId: 5);

    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byIcon(Icons.backspace_outlined));
      await tester.pump();
    }
    await _enterAmount(tester, '10');
    await _tapVisible(tester, find.text('确认'));

    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.amountCents, 1000);
    expect(input.counterpartyMemberId, 0);
  });

  testWidgets('新建支出/收入停用成员/标签/商家入口：不写分摊与隐藏字段', (WidgetTester tester) async {
    for (final kindLabel in <String>['支出', '收入']) {
      final source = _FakeCreateDataSource();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await _pumpPage(tester, source);
      if (kindLabel == '收入') {
        await _tapVisible(tester, find.text('收入'));
      }
      expect(find.text('自己'), findsNothing, reason: kindLabel);
      expect(find.text('成员分摊'), findsNothing, reason: kindLabel);
      expect(find.text('无标签'), findsNothing, reason: kindLabel);
      expect(find.text('无商家'), findsNothing, reason: kindLabel);
      expect(find.text('对方'), findsNothing, reason: kindLabel);

      await _enterAmount(tester, '12');
      await _tapVisible(tester, find.text('确认'));
      final input = source.lastSave;
      expect(input, isNotNull, reason: kindLabel);
      expect(input!.counterpartyMemberId, 0, reason: kindLabel);
    }
  });

  testWidgets('组合账户：平均分配后整组提交，不走单账户保存', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '10.01');
    // 付款账户 → 账户选择器 → 组合。
    await tester.tap(find.text('现金').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('组合'));
    await tester.pumpAndSettle();
    expect(find.text('组合账户'), findsOneWidget);

    await tester.tap(find.text('平均分摊'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    // 账户行显示组合摘要；页面保存整组提交。
    expect(find.textContaining('组合 · '), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));

    final combo = source.lastComboSave;
    expect(combo, isNotNull);
    expect(combo!.totalCents, 1001);
    expect(combo.parts.length, 2);
    expect(
      combo.parts.fold<int>(0, (int s, ComboPartInput p) => s + p.amountCents),
      1001,
    );
    expect(combo.parts.first.amountCents, 501);
    expect(combo.parts.last.amountCents, 500);
    expect(source.comboSaveCount, 1);
    expect(source.saveCount, 0, reason: '组合不能另发一条单账户明细');
  });

  testWidgets('组合账户：分片合计不等于金额时拒绝提交', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '10.01');
    await tester.tap(find.text('现金').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('组合'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('平均分摊'));
    await tester.pumpAndSettle();

    // 改成 4.00 + 5.01 = 9.01，少于 10.01。
    await tester.enterText(find.byType(TextField).first, '4.00');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('各账户金额合计需等于账单金额'), findsOneWidget);
    expect(find.text('组合账户'), findsOneWidget, reason: '停留编辑层');
    expect(source.comboSaveCount, 0);
  });

  testWidgets('编辑组合：回显分片并整组替换', (tester) async {
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(amountCents: 1001, comboGroupId: 7),
    );
    source.comboParts = <DetailDto>[
      _editDetail(amountCents: 400),
      _editDetail(amountCents: 601),
    ];
    await _pumpPage(tester, source, editId: 5);

    expect(find.textContaining('组合 · '), findsOneWidget);
    await _tapVisible(tester, find.textContaining('组合 · '));
    expect(find.text('组合账户'), findsOneWidget);

    await tester.tap(find.text('平均分摊'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));

    final combo = source.lastComboSave;
    expect(combo, isNotNull);
    expect(combo!.editGroupId, 7);
    expect(combo.parts.length, 2);
    expect(
      combo.parts.fold<int>(0, (int s, ComboPartInput p) => s + p.amountCents),
      1001,
    );
  });

  testWidgets('应用模板只回填表单，不产生明细/余额变化', (WidgetTester tester) async {
    final source = _FakeCreateDataSource()
      ..templates = <TemplateDto>[_template()];
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('模板'));
    expect(find.text('早餐模板'), findsOneWidget);
    await tester.tap(find.text('早餐模板'));
    await tester.pumpAndSettle();

    // 预填：金额 9 元、分类早餐、账户现金、备注。
    final amountTexts = tester.widgetList<Text>(find.text('9'));
    expect(
      amountTexts.any((Text t) => t.style?.fontSize == Tokens.fontAmount),
      isTrue,
    );
    expect(find.text('早餐'), findsWidgets);
    expect(find.text('现金'), findsOneWidget);
    expect(find.text('模板备注'), findsOneWidget);
    expect(source.saveCount, 0);
    expect(source.deletedTemplateIds, isEmpty);
  });

  testWidgets('编辑态可从明细存为模板，取消不写库', (WidgetTester tester) async {
    final source = _FakeCreateDataSource(editDetail: _editDetail());
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('模板'));
    await tester.tap(find.text('存为模板'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '早餐模板');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();

    expect(source.lastTemplateFromDetailName, '早餐模板');
  });

  testWidgets('模板面板软删模板后列表刷新', (WidgetTester tester) async {
    final source = _FakeCreateDataSource()
      ..templates = <TemplateDto>[_template()];
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('模板'));
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    // 确认删除
    await tester.tap(find.widgetWithText(TextButton, '删除').last);
    await tester.pumpAndSettle();

    expect(source.deletedTemplateIds, <int>[1]);
    expect(find.text('早餐模板'), findsNothing);
    expect(find.text('暂无模板'), findsOneWidget);
  });

  testWidgets('编辑支出可新增/删除退款子单', (WidgetTester tester) async {
    final source =
        _FakeCreateDataSource(
            editDetail: _editDetail(amountCents: 10000, refundCents: 500),
          )
          ..refunds = <RefundDto>[
            RefundDto(
              id: 3,
              parentId: 5,
              accountId: 1,
              accountName: '现金',
              amountCents: 500,
              differenceCents: 0,
              timeMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
              remark: '部分退',
            ),
          ];
    await _pumpPage(tester, source, editId: 5);

    // 退款行显示已退累计。
    expect(find.text('5.00'), findsOneWidget);
    await _tapVisible(tester, find.text('退款'));
    expect(find.text('新增退款'), findsOneWidget);

    // 删除已有退款（先取消一次，验证不写库；再确认）。
    final refundDeleteBtn = find.descendant(
      of: find.byType(ListTile),
      matching: find.byIcon(Icons.delete_outline),
    );
    await tester.tap(refundDeleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '取消').last);
    await tester.pumpAndSettle();
    expect(source.deletedRefundIds, isEmpty);

    await tester.tap(refundDeleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除').last);
    await tester.pumpAndSettle();
    expect(source.deletedRefundIds, <int>[3]);

    // 新增退款 1.00 元。
    await tester.tap(find.text('新增退款'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '1');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();

    expect(source.lastRefundSave, isNotNull);
    expect(source.lastRefundSave!.parentId, 5);
    expect(source.lastRefundSave!.amountCents, 100);
    expect(source.lastRefundSave!.accountId, 1);
  });

  testWidgets('优惠/手续费录入并随保存提交', (WidgetTester tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _enterAmount(tester, '12');
    // 未设置时隐藏，底部「更多」行展开为未设置态。
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsNothing);
    await _tapVisible(tester, find.text('更多'));
    await _tapVisible(tester, find.text('优惠'));
    await tester.enterText(find.byType(TextField).first, '1');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('优惠 1.00'), findsOneWidget);

    await _tapVisible(tester, find.text('手续费'));
    await tester.enterText(find.byType(TextField).first, '0.5');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('手续费 0.50'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.preferentialCents, 100);
    expect(input.feeCents, 50);
    expect(input.counterpartyMemberId, 0);
  });

  testWidgets('缺分类账本显示「创建分类」可达入口', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildLightTheme(),
        locale: const Locale('zh'),
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        routes: <String, WidgetBuilder>{
          '/categories': (_) => const Scaffold(body: Text('categories-page')),
        },
        home: CreatePage(dataSource: _EmptyCategorySource()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前账本还没有分类'), findsOneWidget);
    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.createCategory')),
    );
    expect(find.text('categories-page'), findsOneWidget);
  });

  testWidgets('缺分类账本可从其他账本复制分类', (tester) async {
    final copiedFrom = <int>[];
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        CreatePage(
          dataSource: _TwoBookSource(),
          categoryCopier: (fromBookId) async {
            copiedFrom.add(fromBookId);
            return (groups: 2, categories: 5, skipped: 0);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.copyCategory')),
    );
    expect(find.text('选择来源账本'), findsOneWidget);
    await tester.tap(find.text('旧账本'));
    await tester.pumpAndSettle();

    expect(copiedFrom, <int>[2]);
    expect(find.text('已复制 2 个分类组、5 个分类'), findsOneWidget);
  });

  testWidgets('复制分类默认通道覆盖支出/收入/转账/借贷四档', (tester) async {
    expect(kCategoryCopyDetailTypes, <int>[0, 1, 2, 3]);
  });

  testWidgets('复制分类有跳过项时提示跳过数量', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        CreatePage(
          dataSource: _TwoBookSource(),
          categoryCopier: (fromBookId) async =>
              (groups: 1, categories: 2, skipped: 3),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.copyCategory')),
    );
    await tester.tap(find.text('旧账本'));
    await tester.pumpAndSettle();

    expect(find.text('已复制 1 个分类组、2 个分类，已跳过 3 项重名或空白分类'), findsOneWidget);
  });

  testWidgets('复制分类失败不展示原始存储错误，提示目标账本与可重试', (tester) async {
    final originalDebugPrint = debugPrint;
    final logs = <String>[];
    debugPrint = (String? message, {int? wrapWidth}) => logs.add(message ?? '');
    addTearDown(() => debugPrint = originalDebugPrint);
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _host(
        CreatePage(
          dataSource: _TwoBookSource(),
          categoryCopier: (fromBookId) async =>
              throw const BridgeError(message: '非法数据: 已有同名分类'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.copyCategory')),
    );
    await tester.tap(find.text('旧账本'));
    await tester.pumpAndSettle();

    expect(
      find.text('复制分类未完成，已写入的部分会保留；可重试，若持续失败请查看诊断日志（目标账本：测试账本）'),
      findsOneWidget,
    );
    expect(find.textContaining('非法数据'), findsNothing);
    expect(find.textContaining('已有同名分类'), findsNothing);
    expect(logs, hasLength(1));
    expect(logs.single, contains('已有同名分类'));
  });

  testWidgets('0 位币种 JPY 输入页纯数字且小数点键禁用', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final source = _FakeCreateDataSource();
    await tester.pumpWidget(
      CurrencyScope(
        currency: const CurrencyInfo(
          id: 3,
          code: 'JPY',
          symbol: 'JP¥',
          decimals: 0,
        ),
        legacyAuditReadOnly: false,
        child: MaterialApp(
          theme: buildLightTheme(),
          locale: const Locale('zh'),
          supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: CreatePage(dataSource: source),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('JPY'), findsNothing);
    expect(find.textContaining('JP¥'), findsNothing);
    expect(find.text('0'), findsWidgets);
    expect(find.text('0.00'), findsNothing);

    await tester.tap(find.text('1'));
    await tester.pump();
    await tester.tap(find.text('2'));
    await tester.pump();
    expect(find.text('12'), findsOneWidget);

    await tester.tap(find.text('.'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('12'), findsOneWidget);

    await tester.tap(find.text('3'));
    await tester.pump();
    expect(find.text('123'), findsOneWidget);
  });

  testWidgets('优惠金额对话框 ≥1000 CNY 预填无千分位且可直接保存', (tester) async {
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(amountCents: 123456, preferentialCents: 123456),
    );
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('优惠 1,234.56'));
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller?.text, '1234.56');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('优惠 1,234.56'), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave?.preferentialCents, 123456);
  });

  testWidgets('优惠金额对话框 JPY 0 位：纯数字预填无后缀单位，按主单位保存', (tester) async {
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(amountCents: 123456, preferentialCents: 12350),
    );
    await _pumpPage(
      tester,
      source,
      editId: 5,
      currency: const CurrencyInfo(
        id: 3,
        code: 'JPY',
        symbol: 'JP¥',
        decimals: 0,
      ),
    );

    await _tapVisible(tester, find.text('优惠 124'));
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller?.text, '124');
    expect(field.decoration?.suffixText, isNull);
    expect(find.textContaining('JPY'), findsNothing);
    expect(find.textContaining('¥'), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    expect(find.text('优惠 124'), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave?.preferentialCents, 12400);
  });

  testWidgets('优惠/手续费金额对话框拒绝负数（非负域）', (tester) async {
    final source = _FakeCreateDataSource(editDetail: _editDetail());
    await _pumpPage(tester, source, editId: 5);

    // 未设时行隐藏；先证明隐藏口径，再经「更多」展开证明行已上树。
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsNothing);
    await _tapVisible(tester, find.text('更多'));
    expect(find.text('优惠'), findsOneWidget);
    expect(find.text('手续费'), findsOneWidget);
    await _tapVisible(tester, find.text('优惠'));
    expect(find.byType(KeyPad), findsNothing);
    await tester.enterText(find.byType(TextField).first, '-1');
    await tester.tap(find.widgetWithText(TextButton, '保存').last);
    await tester.pumpAndSettle();
    // WP-10 / UI-13：非法/负数输入保留在弹窗内并显示红字 errorText，不静默关窗清零。
    expect(find.text('金额须大于 0'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('-1'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消').last);
    await tester.pumpAndSettle();
    // 取消后行仍在树上且保持未设态（无负号、无金额）。
    expect(find.text('优惠'), findsOneWidget);
    expect(find.textContaining('优惠 -'), findsNothing);
    expect(find.textContaining('优惠 '), findsNothing);
    expect(find.byType(KeyPad), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave?.preferentialCents, 0);
  });

  testWidgets('时间行直接打开日期时间滚轮；取消/遮罩/返回逐毫秒保留原值，键盘让位', (tester) async {
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(timeMs: originalMs),
    );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('时间'), findsOneWidget);
    expect(find.text(_timeRowLabel(originalMs)), findsOneWidget);
    expect(find.byType(KeyPad), findsOneWidget);

    await _tapVisible(tester, find.text('时间'));
    // 不再有日期/时间二选一菜单与 Material 全屏日历/时钟；直接是两行五列滚轮。
    expect(find.byType(KeyPad), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('create.timeMenu.date')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('create.timeMenu.time')),
      findsNothing,
    );
    expect(find.byType(DatePickerDialog), findsNothing);
    expect(find.byType(TimePickerDialog), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    final wheel = tester.widget<DateTimeWheelSheet>(
      find.byType(DateTimeWheelSheet),
    );
    expect(wheel.exitController.sessionId, 0);
    expect(find.text('选择日期时间'), findsOneWidget);
    expect(find.byType(ListWheelScrollView), findsNWidgets(5));
    expect(_wheelColumn(tester, 'year').properties.value, '2026');
    expect(_wheelColumn(tester, 'month').properties.value, '12');
    expect(_wheelColumn(tester, 'day').properties.value, '01');
    expect(_wheelColumn(tester, 'hour').properties.value, '12');
    expect(_wheelColumn(tester, 'minute').properties.value, '30');

    // 取消：原值逐毫秒保留（含秒/毫秒），自绘键盘恢复。
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(KeyPad), findsOneWidget);
    expect(find.text(_timeRowLabel(originalMs)), findsOneWidget);

    // 遮罩关闭：不改值，键盘恢复。
    await _tapVisible(tester, find.text('时间'));
    expect(find.byType(KeyPad), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(KeyPad), findsOneWidget);

    // 系统返回：不改值，键盘恢复。
    await _tapVisible(tester, find.text('时间'));
    expect(find.byType(KeyPad), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(KeyPad), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave!.occurredAtMs.toInt(), originalMs);
  });

  testWidgets('滚轮确认写所选分钟整点毫秒（秒/毫秒清零），历史精度到分钟', (tester) async {
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(timeMs: originalMs),
    );
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('时间'));
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    expect(find.byType(KeyPad), findsNothing);

    await _stepWheel(tester, 'hour', 1); // 12 → 13
    await _stepWheel(tester, 'minute', 1); // 30 → 31
    expect(_wheelColumn(tester, 'hour').properties.value, '13');
    expect(_wheelColumn(tester, 'minute').properties.value, '31');
    expect(find.textContaining('2026-12-01 周二 13:31'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(KeyPad), findsOneWidget);
    expect(
      find.text(
        _timeRowLabel(DateTime(2026, 12, 1, 13, 31).millisecondsSinceEpoch),
      ),
      findsOneWidget,
    );

    await _tapVisible(tester, find.text('确认'));
    final saved = source.lastSave!.occurredAtMs.toInt();
    expect(saved, DateTime(2026, 12, 1, 13, 31).millisecondsSinceEpoch);
    expect(saved % 60000, 0);
    expect(saved, isNot(originalMs));
  });

  testWidgets('滚轮未改动直接确认同样归零到分钟（已接受历史秒精度丢失）', (tester) async {
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(timeMs: originalMs),
    );
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('时间'));
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));
    final saved = source.lastSave!.occurredAtMs.toInt();
    expect(saved, DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch);
    expect(saved % 60000, 0);
  });

  testWidgets('新建态时间行默认今天并直接滚轮改时分保存', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);
    final now = DateTime.now();

    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('时间'));
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    expect(_wheelColumn(tester, 'year').properties.value, now.year.toString());
    expect(
      _wheelColumn(tester, 'month').properties.value,
      now.month.toString().padLeft(2, '0'),
    );
    expect(
      _wheelColumn(tester, 'day').properties.value,
      now.day.toString().padLeft(2, '0'),
    );
    expect(
      _wheelColumn(tester, 'hour').properties.value,
      now.hour.toString().padLeft(2, '0'),
    );
    expect(
      _wheelColumn(tester, 'minute').properties.value,
      now.minute.toString().padLeft(2, '0'),
    );

    final hourDelta = now.hour < 23 ? 1 : -1;
    final minuteDelta = now.minute < 59 ? 1 : -1;
    await _stepWheel(tester, 'hour', hourDelta);
    await _stepWheel(tester, 'minute', minuteDelta);
    final expectedHour = now.hour + hourDelta;
    final expectedMinute = now.minute + minuteDelta;
    final weekday = const <String>[
      '周一',
      '周二',
      '周三',
      '周四',
      '周五',
      '周六',
      '周日',
    ][now.weekday - 1];
    final expectedTime =
        '${expectedHour.toString().padLeft(2, '0')}:'
        '${expectedMinute.toString().padLeft(2, '0')}';
    expect(
      find.textContaining(
        '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} $weekday $expectedTime',
      ),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text('今天 $weekday $expectedTime'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    final saved = source.lastSave;
    expect(saved, isNotNull);
    final savedMs = saved!.occurredAtMs.toInt();
    final dt = DateTime.fromMillisecondsSinceEpoch(savedMs);
    expect(dt.hour, expectedHour);
    expect(dt.minute, expectedMinute);
    expect(dt.second, 0);
    expect(dt.millisecond, 0);
    expect(savedMs % 60000, 0);
    expect(dt.year, now.year);
    expect(dt.month, now.month);
    expect(dt.day, now.day);
  });

  testWidgets('新建态 initialOccurredMs 保留传入本地日并原样保存', (tester) async {
    final source = _FakeCreateDataSource();
    final initialMs = DateTime(2026, 3, 3, 10, 30).millisecondsSinceEpoch;
    await _pumpPage(tester, source, initialOccurredMs: initialMs);

    final valueText = tester
        .widget<Text>(
          find.byKey(const ValueKey<String>('create.timeRow.value')),
        )
        .data!;
    expect(valueText, contains('03-03'));
    expect(valueText, contains('10:30'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('确认'));

    final saved = source.lastSave;
    expect(saved, isNotNull);
    expect(saved!.occurredAtMs.toInt(), initialMs);
    expect(saved.localDate, '2026-03-03');
  });

  testWidgets('编辑态复制在 copy_save_time=1 时逐毫秒保留原时间', (tester) async {
    final originalMs = DateTime(
      2026,
      12,
      1,
      12,
      30,
      45,
      678,
    ).millisecondsSinceEpoch;
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(timeMs: originalMs),
    );
    source.configs['copy_save_time'] = '1';
    await _pumpPage(tester, source, editId: 5);

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave!.occurredAtMs.toInt(), originalMs);
  });

  testWidgets('四档属性可见性矩阵与「更多」展开/再记折叠', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    // 支出：时间行 + 付款/报销/计入收支胶囊 + 更多入口；优惠/手续费默认隐藏。
    expect(find.text('时间'), findsOneWidget);
    expect(find.text('已付款'), findsOneWidget);
    expect(find.text('非报销'), findsOneWidget);
    expect(find.text('计入收支和预算'), findsOneWidget);
    expect(find.text('更多'), findsOneWidget);
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsNothing);
    await _tapVisible(tester, find.text('更多'));
    expect(find.text('优惠'), findsOneWidget);
    expect(find.text('手续费'), findsOneWidget);

    // 收入：已收款替代表述，计入收支保持，隐藏报销胶囊（WP-10），展开态切档后复位。
    await _tapVisible(tester, find.text('收入'));
    expect(find.text('时间'), findsOneWidget);
    expect(find.text('已收款'), findsOneWidget);
    expect(find.text('已付款'), findsNothing);
    expect(find.text('非报销'), findsNothing);
    expect(find.text('计入收支和预算'), findsOneWidget);
    expect(find.text('更多'), findsOneWidget);
    expect(find.text('优惠'), findsNothing);

    // 转账：无任何布尔胶囊，时间行与手续费/更多入口保留，隐藏优惠行（B09）。
    await _tapVisible(tester, find.text('转账'));
    expect(find.text('时间'), findsOneWidget);
    expect(find.text('已收款'), findsNothing);
    expect(find.text('未收款'), findsNothing);
    expect(find.text('已付款'), findsNothing);
    expect(find.text('未付款'), findsNothing);
    expect(find.text('非报销'), findsNothing);
    expect(find.text('计入收支和预算'), findsNothing);
    expect(find.text('更多'), findsOneWidget);
    await _tapVisible(tester, find.text('更多'));
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsOneWidget);

    // 借贷：仅付款态胶囊 + 时间行；无报销/计入收支/优惠/手续费/更多。
    await _tapVisible(tester, find.text('借贷'));
    expect(find.text('时间'), findsOneWidget);
    expect(find.text('已付款'), findsOneWidget);
    expect(find.text('非报销'), findsNothing);
    expect(find.text('计入收支和预算'), findsNothing);
    expect(find.text('更多'), findsNothing);
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsNothing);

    // 「更多」展开态在「再记」后折叠回默认干净态。
    await _tapVisible(tester, find.text('支出'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('更多'));
    expect(find.text('优惠'), findsOneWidget);
    await _tapVisible(tester, find.text('再记'));
    expect(find.text('优惠'), findsNothing);
    expect(find.text('手续费'), findsNothing);
    expect(find.text('更多'), findsOneWidget);
  });

  testWidgets('还款日行打开日期选择器时隐藏自绘键盘', (tester) async {
    final source = _FakeCreateDataSource(editDetail: _loanDetail());
    await _pumpPage(tester, source, editId: 5);

    expect(find.byType(KeyPad), findsOneWidget);
    await _tapVisible(tester, find.text('还款日'));
    expect(find.byType(DatePickerDialog), findsOneWidget);
    expect(find.byType(KeyPad), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(KeyPad), findsOneWidget);
  });

  testWidgets('320dp 与 1.5 倍字体下新行不溢出、时间值不截断且确认可达', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final source = _FakeCreateDataSource(
      editDetail: _editDetail(
        amountCents: 1234,
        preferentialCents: 123456,
        feeCents: 50,
      ),
    );
    await tester.pumpWidget(_host(CreatePage(editId: 5, dataSource: source)));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final timeText = find.text(
      _timeRowLabel(DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch),
    );
    expect(timeText, findsOneWidget);
    expect(
      tester.widget<Text>(timeText).overflow,
      isNot(TextOverflow.ellipsis),
    );
    expect(
      find.ancestor(of: timeText, matching: find.byType(FittedBox)),
      findsOneWidget,
    );
    await _tapVisible(tester, find.text('确认'));
    expect(source.lastSave, isNotNull);
  });

  testWidgets('小数位 0↔2 切换后重建金额缓冲并保持键位规则', (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final currency = ValueNotifier<CurrencyInfo>(
      const CurrencyInfo(id: 1, code: 'USD', symbol: r'$', decimals: 2),
    );
    addTearDown(currency.dispose);
    final source = _FakeCreateDataSource();
    await tester.pumpWidget(
      ValueListenableBuilder<CurrencyInfo>(
        valueListenable: currency,
        builder: (BuildContext context, CurrencyInfo value, _) => CurrencyScope(
          currency: value,
          legacyAuditReadOnly: false,
          child: MaterialApp(
            theme: buildLightTheme(),
            locale: const Locale('zh'),
            supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: CreatePage(dataSource: source),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('0.00'), findsOneWidget);

    // 2 → 0 位：空态从 0.00 变 0，小数点键禁用。
    currency.value = const CurrencyInfo(
      id: 3,
      code: 'JPY',
      symbol: 'JP¥',
      decimals: 0,
    );
    await tester.pumpAndSettle();
    expect(find.text('0'), findsWidgets);
    expect(find.text('0.00'), findsNothing);
    expect(find.textContaining('JPY'), findsNothing);

    await tester.tap(find.text('.'), warnIfMissed: false);
    await tester.pump();
    await tester.tap(find.text('1'));
    await tester.pump();
    await tester.tap(find.text('2'));
    await tester.pump();
    expect(find.text('12'), findsOneWidget);

    // 0 → 2 位：已有 12 主单位按分迁移后仍显示 12，且小数点恢复可用。
    currency.value = const CurrencyInfo(
      id: 2,
      code: 'EUR',
      symbol: '€',
      decimals: 2,
    );
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
    expect(find.textContaining('EUR'), findsNothing);

    await tester.tap(find.text('.'));
    await tester.pump();
    await tester.tap(find.text('3'));
    await tester.pump();
    await tester.tap(find.text('4'));
    await tester.pump();
    expect(find.text('12.34'), findsOneWidget);

    // 2 → 0 位：1234 分按 half-up 迁移为 12 主单位（1200 分）。
    currency.value = const CurrencyInfo(
      id: 3,
      code: 'JPY',
      symbol: 'JP¥',
      decimals: 0,
    );
    await tester.pumpAndSettle();
    expect(find.text('12'), findsOneWidget);
  });

  testWidgets('借贷编辑入口回显金额/分类/对方/还款日/收付状态并走 saveDetailFull', (tester) async {
    final due = DateTime(2026, 12, 20).millisecondsSinceEpoch;
    final source = _FakeCreateDataSource(
      editDetail: _loanDetail(
        counterpartyMemberId: 2,
        counterpartyMemberName: '家人',
        amountCents: 1234,
        dueDateMs: due,
      ),
    );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('编辑明细'), findsOneWidget);
    expect(find.text('12.34'), findsOneWidget);
    expect(find.text('借出'), findsWidgets);
    expect(find.text('家人'), findsOneWidget);
    expect(find.text('2026-12-20'), findsOneWidget);
    expect(find.text('未付款'), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.detailType, 3);
    expect(input.categoryId, 401);
    expect(input.counterpartyMemberId, isNull, reason: '未改对方按补丁语义保持');
    expect(input.paid, isFalse);
    expect(input.dueDateMs, due);
  });

  testWidgets('借贷编辑改分类与金额保留对方，保存走 saveDetailFull', (tester) async {
    final source = _FakeCreateDataSource(editDetail: _loanDetail());
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('借出').first);
    await tester.tap(find.text('借入').last);
    await tester.pumpAndSettle();

    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byIcon(Icons.backspace_outlined));
      await tester.pump();
    }
    await _enterAmount(tester, '20');
    await _tapVisible(tester, find.text('确认'));

    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.detailType, 3);
    expect(input.categoryId, 400);
    expect(input.amountCents, 2000);
    expect(input.counterpartyMemberId, isNull);
  });

  testWidgets('借贷已删对方回显已删除，未改可直接保存', (tester) async {
    final source = _FakeCreateDataSource(
      editDetail: _loanDetail(
        counterpartyMemberId: 2,
        counterpartyMemberName: '旧友',
        counterpartyMemberDeleted: true,
      ),
      members: const <MemberDto>[
        MemberDto(
          id: 1,
          bookId: 1,
          name: '自己',
          isDefault: true,
          avatarPath: '',
          deleted: false,
        ),
      ],
    );
    await _pumpPage(tester, source, editId: 5);

    expect(find.text('旧友（已删除）'), findsOneWidget);
    await _tapVisible(tester, find.text('确认'));
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.detailType, 3);
    expect(input.counterpartyMemberId, isNull);
  });

  testWidgets('有 live 成员时新建借贷必选对方，选定后提交 member id', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('借贷'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('确认'));

    expect(find.text('请选择借贷对方'), findsOneWidget);
    expect(source.saveCount, 0);

    await _tapVisible(tester, find.text('对方'));
    await tester.tap(find.text('家人'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));

    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.detailType, 3);
    expect(input.counterpartyMemberId, 2);
    expect(source.saveCount, 1);
  });

  testWidgets('无 live 成员时新建借贷允许不选对方并保存', (tester) async {
    final source = _FakeCreateDataSource(members: const <MemberDto>[]);
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('借贷'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('确认'));

    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.detailType, 3);
    expect(input.counterpartyMemberId, 0);
    expect(source.saveCount, 1);
  });

  testWidgets('借贷保存 MEMBER_ERR 本地化且保留输入', (tester) async {
    final source = _FakeCreateDataSource()
      ..saveError = const BridgeError(
        message: '非法数据: MEMBER_ERR:counterparty_deleted: secret detail',
      );
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('借贷'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('对方'));
    await tester.tap(find.text('家人'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));

    expect(find.text('所选对方成员已删除'), findsOneWidget);
    expect(find.textContaining('secret detail'), findsNothing);
    expect(find.textContaining('MEMBER_ERR'), findsNothing);
    expect(find.text('12'), findsOneWidget);
    expect(source.saveCount, 1);
  });

  testWidgets('借贷账户选择器禁用组合并显示组合不支持借贷提示', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await _tapVisible(tester, find.text('借贷'));
    await _enterAmount(tester, '12');
    await _tapVisible(tester, find.text('现金'));

    expect(find.text('组合账户不支持借贷'), findsOneWidget);
    final segment = tester.widget<SegmentedButton<bool>>(
      find.byType(SegmentedButton<bool>),
    );
    expect(
      segment.segments.where((s) => s.value).single.enabled,
      isFalse,
      reason: '借贷档组合选项必须禁用',
    );
    await tester.tap(find.text('现金').last);
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('对方'));
    await tester.tap(find.text('家人'));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.text('确认'));

    expect(source.comboSaveCount, 0);
    expect(source.lastSave?.detailType, 3);
  });

  testWidgets('借贷带对方切非借贷需确认：取消保留，确认清除并传 0', (tester) async {
    final source = _FakeCreateDataSource(editDetail: _loanDetail());
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('支出'));
    expect(find.text('请先清除借贷对方再切换类型'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('对方'), findsOneWidget);
    expect(find.text('家人'), findsOneWidget);

    await _tapVisible(tester, find.text('支出'));
    await tester.tap(find.text('确认').last);
    await tester.pumpAndSettle();
    expect(find.text('对方'), findsNothing);
    expect(find.text('付款账户'), findsOneWidget);
    await _enterAmount(tester, '12');

    await _tapVisible(tester, find.text('确认').last);
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.detailType, 0);
    expect(input.counterpartyMemberId, 0);
  });

  testWidgets('借贷编辑改选 live 对方提交新 member id', (tester) async {
    final source = _FakeCreateDataSource(editDetail: _loanDetail());
    await _pumpPage(tester, source, editId: 5);

    await _tapVisible(tester, find.text('家人'));
    await tester.tap(find.text('自己'));
    await tester.pumpAndSettle();
    expect(find.text('自己'), findsOneWidget);

    await _tapVisible(tester, find.text('确认'));
    final input = source.lastSave;
    expect(input, isNotNull);
    expect(input!.editId, 5);
    expect(input.counterpartyMemberId, 1);
  });

  for (final kind in EntryKind.values) {
    testWidgets('四类记账页字段行统一标签列与右侧轴线：${kind.name}', (tester) async {
      const s = RstarStringsZh();
      final source = _FakeCreateDataSource();
      await _pumpPage(tester, source);
      await _selectKind(tester, kind, s);

      final timeRow = _keyRect(tester, 'create.timeRow');
      final labelWidth = _keyRect(tester, 'create.timeRow.label').width;
      _expectLabelColumn(
        tester,
        'create.timeRow',
        'create.timeRow.label',
        width: labelWidth,
      );

      double? arrowRight;
      void expectArrow(
        String rowKey,
        String trailingKey, {
        String? valueKey,
        List<String> actionKeys = const <String>[],
      }) {
        _expectTrailingAxis(
          tester,
          rowKey,
          trailingKey,
          valueKey: valueKey,
          actionKeys: actionKeys,
        );
        final right = _keyRect(tester, trailingKey).right;
        arrowRight ??= right;
        expect(right, closeTo(arrowRight!, 0.01), reason: '$rowKey 箭头右缘');
      }

      expectArrow(
        'create.timeRow',
        'create.timeRow.trailing',
        valueKey: 'create.timeRow.value',
      );
      if (kind != EntryKind.loan) {
        expectArrow('create.moreActions', 'create.moreActions.trailing');
      }

      if (kind == EntryKind.expense || kind == EntryKind.income) {
        expectArrow('create.categoryRow', 'create.categoryRow.trailing');
      }

      if (kind == EntryKind.transfer) {
        final row = _keyRect(tester, 'create.transferAccountRow');
        expect(row.height, closeTo(Tokens.rowHeight, 0.01));
        expect(row.left, closeTo(timeRow.left, 0.01));
        expect(row.right, closeTo(timeRow.right, 0.01));
        expect(
          _keyRect(tester, 'create.transferAccountRow.fromValue').left,
          closeTo(row.left + Tokens.s16, 0.01),
        );
        expect(
          _keyRect(tester, 'create.transferAccountRow.toValue').right,
          closeTo(row.right - Tokens.s16, 0.01),
        );
      } else {
        final row = _keyRect(tester, 'create.accountRow');
        expect(row.height, closeTo(Tokens.rowHeight, 0.01));
        expect(row.left, closeTo(timeRow.left, 0.01));
        expect(row.right, closeTo(timeRow.right, 0.01));
        expect(
          _keyRect(tester, 'create.accountRow.value').right,
          closeTo(row.right - Tokens.s16, 0.01),
        );
        _expectLabelColumn(
          tester,
          'create.accountRow',
          'create.accountRow.label',
          width: labelWidth,
        );
      }

      if (kind == EntryKind.loan) {
        for (final row in <String>[
          'create.counterpartyRow',
          'create.dueDateRow',
        ]) {
          _expectLabelColumn(tester, row, '$row.label', width: labelWidth);
          expect(_keyRect(tester, row).left, closeTo(timeRow.left, 0.01));
          expect(_keyRect(tester, row).right, closeTo(timeRow.right, 0.01));
        }
        expectArrow(
          'create.counterpartyRow',
          'create.counterpartyRow.trailing',
          valueKey: 'create.counterpartyRow.value',
        );
        expectArrow(
          'create.dueDateRow',
          'create.dueDateRow.trailing',
          valueKey: 'create.dueDateRow.value',
        );
      }

      final address = _keyRect(tester, 'create.addressRow');
      expect(address.height, closeTo(Tokens.rowHeight, 0.01));
      expect(address.left, closeTo(timeRow.left, 0.01));
      expect(address.right, closeTo(timeRow.right, 0.01));
      final camera = tester.getRect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('create.addPhotoButton')),
          matching: find.byIcon(Icons.add_a_photo_outlined),
        ),
      );
      expect(camera.right, closeTo(address.right - Tokens.s16, 0.01));
      expect(camera.right, closeTo(arrowRight!, 0.01));
      expect(
        _keyRect(tester, 'create.locateButton').height,
        closeTo(Tokens.touchTarget, 0.01),
      );
      expect(
        _keyRect(tester, 'create.addPhotoButton').height,
        closeTo(Tokens.touchTarget, 0.01),
      );

      final remark = _keyRect(tester, 'create.remarkRow');
      expect(remark.height, closeTo(Tokens.rowHeight, 0.01));
      expect(remark.left, closeTo(timeRow.left, 0.01));
      expect(remark.right, closeTo(timeRow.right, 0.01));
      expect(
        _keyRect(tester, 'create.remarkRow.value').left,
        closeTo(remark.left + Tokens.s16, 0.01),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('未选择占位在三类字段行统一字号与次要色', (tester) async {
    final source = _FakeCreateDataSource(accounts: const <AccountDto>[]);
    await _pumpPage(tester, source);
    await _selectKind(tester, EntryKind.loan, const RstarStringsZh());

    final keys = <String>[
      'create.accountRow.value',
      'create.counterpartyRow.value',
      'create.dueDateRow.value',
    ];
    final colors = <Color?>[];
    for (final key in keys) {
      final text = tester.widget<Text>(find.byKey(ValueKey<String>(key)));
      expect(text.data, '未选择');
      expect(text.style?.fontSize, Tokens.fontBody);
      colors.add(text.style?.color);
    }
    expect(colors.toSet(), <Color?>{
      buildLightTheme().colorScheme.onSurfaceVariant,
    });
  });

  testWidgets('字段行点击区域覆盖整行空白区', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);
    await _selectKind(tester, EntryKind.loan, const RstarStringsZh());

    final counterparty = _keyRect(tester, 'create.counterpartyRow');
    await tester.tapAt(Offset(counterparty.left + 2, counterparty.center.dy));
    await tester.pumpAndSettle();
    expect(find.text('家人'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    final remark = _keyRect(tester, 'create.remarkRow');
    await tester.tapAt(Offset(remark.right - 2, remark.center.dy));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
  });

  final responsiveConfigs =
      <({String name, Locale locale, double scale, bool dark})>[
        (
          name: 'zh-1.5-light',
          locale: const Locale('zh'),
          scale: 1.5,
          dark: false,
        ),
        (
          name: 'en-2.0-dark',
          locale: const Locale('en'),
          scale: 2.0,
          dark: true,
        ),
      ];
  for (final kind in EntryKind.values) {
    for (final config in responsiveConfigs) {
      testWidgets('320dp 长文本与放大字体不溢出：${kind.name}-${config.name}', (
        tester,
      ) async {
        const longAccount = '超长主要储蓄账户名称用于验证窄屏放大字体截断不会越过右侧轴线';
        const longOtherAccount = '超长转入账户名称用于验证转账两端同时截断且保持各自对齐';
        const longMember = '超长借贷对方成员名称用于验证放大字体下仍留在箭头左侧';
        const longRemark = '超长备注内容用于验证窄屏和大字体下省略截断不会横向溢出字段行';
        const longAddress = '超长地址内容用于验证定位与拍照按钮保持固定右轴且文本不溢出';
        const longCategory = '超长分类名称用于验证分类行在窄屏与放大字体下仍可完整布局';
        const longAccounts = <AccountDto>[
          AccountDto(id: 1, name: longAccount, kind: 1, balanceCents: 0),
          AccountDto(id: 2, name: longOtherAccount, kind: 1, balanceCents: 0),
        ];

        late _FakeCreateDataSource source;
        int? editId;
        switch (kind) {
          case EntryKind.expense:
            final category = CategoryDto(
              id: 100,
              groupId: 10,
              name: longCategory,
            );
            source =
                _FakeCreateDataSource(
                    accounts: longAccounts,
                    editDetail: _editDetail(
                      remark: longRemark,
                      address: longAddress,
                    ),
                  )
                  ..treeOverride = <CategoryGroupTreeDto>[
                    CategoryGroupTreeDto(
                      id: 10,
                      name: '餐饮',
                      detailType: 0,
                      categories: <CategoryDto>[category],
                    ),
                  ]
                  ..catsByGroupOverride = <int, List<CategoryDto>>{
                    10: <CategoryDto>[category],
                  };
            editId = 5;
            break;
          case EntryKind.income:
            final category = CategoryDto(
              id: 300,
              groupId: 20,
              name: longCategory,
            );
            source = _FakeCreateDataSource(accounts: longAccounts)
              ..treeOverride = <CategoryGroupTreeDto>[
                CategoryGroupTreeDto(
                  id: 20,
                  name: '收入',
                  detailType: 1,
                  categories: <CategoryDto>[category],
                ),
              ]
              ..catsByGroupOverride = <int, List<CategoryDto>>{
                20: <CategoryDto>[category],
              };
            break;
          case EntryKind.transfer:
            source = _FakeCreateDataSource(accounts: longAccounts);
            break;
          case EntryKind.loan:
            source = _FakeCreateDataSource(
              accounts: longAccounts,
              members: const <MemberDto>[
                MemberDto(
                  id: 1,
                  bookId: 1,
                  name: '自己',
                  isDefault: true,
                  avatarPath: '',
                  deleted: false,
                ),
                MemberDto(
                  id: 2,
                  bookId: 1,
                  name: longMember,
                  isDefault: false,
                  avatarPath: '',
                  deleted: false,
                ),
              ],
              editDetail: _loanDetail(
                counterpartyMemberName: longMember,
                remark: longRemark,
                address: longAddress,
                dueDateMs: DateTime(2026, 12, 20).millisecondsSinceEpoch,
              ),
            );
            editId = 5;
            break;
        }

        final strings = config.locale.languageCode == 'en'
            ? const RstarStringsEn()
            : const RstarStringsZh();
        await _pumpPage(
          tester,
          source,
          editId: editId,
          size: const Size(320, 640),
          locale: config.locale,
          textScaler: TextScaler.linear(config.scale),
          dark: config.dark,
        );
        await _selectKind(tester, kind, strings);

        void expectTruncatedWithinRow(
          String rowKey,
          Finder valueFinder,
          String reason,
        ) {
          expect(valueFinder, findsOneWidget, reason: reason);
          final paragraph = tester.renderObject<RenderParagraph>(valueFinder);
          expect(paragraph.didExceedMaxLines, isTrue, reason: '$reason 应省略截断');
          final row = _keyRect(tester, rowKey);
          final value = tester.getRect(valueFinder);
          expect(value.left, greaterThanOrEqualTo(row.left - 0.01));
          expect(value.right, lessThanOrEqualTo(row.right + 0.01));
        }

        final timeRow = _keyRect(tester, 'create.timeRow');
        final labelWidth = _keyRect(tester, 'create.timeRow.label').width;
        _expectLabelColumn(
          tester,
          'create.timeRow',
          'create.timeRow.label',
          width: labelWidth,
        );
        _expectTrailingAxis(
          tester,
          'create.timeRow',
          'create.timeRow.trailing',
          valueKey: 'create.timeRow.value',
        );

        if (kind == EntryKind.transfer) {
          final row = _keyRect(tester, 'create.transferAccountRow');
          expect(row.height, closeTo(Tokens.rowHeight, 0.01));
          expectTruncatedWithinRow(
            'create.transferAccountRow',
            find.descendant(
              of: find.byKey(
                const ValueKey<String>('create.transferAccountRow'),
              ),
              matching: find.text(longAccount),
            ),
            '转出账户',
          );
          expectTruncatedWithinRow(
            'create.transferAccountRow',
            find.descendant(
              of: find.byKey(
                const ValueKey<String>('create.transferAccountRow'),
              ),
              matching: find.text(longOtherAccount),
            ),
            '转入账户',
          );
          expect(
            _keyRect(tester, 'create.transferAccountRow.toValue').right,
            closeTo(row.right - Tokens.s16, 0.01),
          );
        } else {
          final row = _keyRect(tester, 'create.accountRow');
          expect(row.height, closeTo(Tokens.rowHeight, 0.01));
          _expectLabelColumn(
            tester,
            'create.accountRow',
            'create.accountRow.label',
            width: labelWidth,
          );
          expectTruncatedWithinRow(
            'create.accountRow',
            find.descendant(
              of: find.byKey(const ValueKey<String>('create.accountRow')),
              matching: find.text(longAccount),
            ),
            '账户名',
          );
          expect(
            _keyRect(tester, 'create.accountRow.value').right,
            closeTo(row.right - Tokens.s16, 0.01),
          );
        }

        if (kind == EntryKind.expense || kind == EntryKind.income) {
          expectTruncatedWithinRow(
            'create.categoryRow',
            find.descendant(
              of: find.byKey(const ValueKey<String>('create.categoryRow')),
              matching: find.text(longCategory),
            ),
            '分类名',
          );
        }

        if (kind == EntryKind.loan) {
          expectTruncatedWithinRow(
            'create.counterpartyRow',
            find.descendant(
              of: find.byKey(const ValueKey<String>('create.counterpartyRow')),
              matching: find.text(longMember),
            ),
            '对方名',
          );
          _expectTrailingAxis(
            tester,
            'create.counterpartyRow',
            'create.counterpartyRow.trailing',
            valueKey: 'create.counterpartyRow.value',
          );
          _expectTrailingAxis(
            tester,
            'create.dueDateRow',
            'create.dueDateRow.trailing',
            valueKey: 'create.dueDateRow.value',
            actionKeys: const <String>['create.clearDueDate'],
          );
          _expectLabelColumn(
            tester,
            'create.counterpartyRow',
            'create.counterpartyRow.label',
            width: labelWidth,
          );
          _expectLabelColumn(
            tester,
            'create.dueDateRow',
            'create.dueDateRow.label',
            width: labelWidth,
          );
        }

        if (editId != null) {
          expectTruncatedWithinRow(
            'create.remarkRow',
            find.byKey(const ValueKey<String>('create.remarkRow.value')),
            '备注',
          );
        }
        if (editId != null) {
          expectTruncatedWithinRow(
            'create.addressRow',
            find.byKey(const ValueKey<String>('create.addressRow.value')),
            '地址',
          );
        }
        final address = _keyRect(tester, 'create.addressRow');
        final camera = tester.getRect(
          find.descendant(
            of: find.byKey(const ValueKey<String>('create.addPhotoButton')),
            matching: find.byIcon(Icons.add_a_photo_outlined),
          ),
        );
        expect(camera.right, closeTo(address.right - Tokens.s16, 0.01));
        expect(timeRow.height, closeTo(Tokens.rowHeight, 0.01));
        expect(
          tester.takeException(),
          isNull,
          reason: '${kind.name}-${config.name} 不得出现布局溢出',
        );
      });
    }
  }

  testWidgets('弹层关闭后焦点返回首页对应触发控件', (tester) async {
    final source = _FakeCreateDataSource();
    await _pumpPage(tester, source);

    await tester.tap(find.byKey(const ValueKey<String>('create.categoryRow')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(DualPanePicker.itemListKey),
        matching: find.text('早餐'),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'create.categoryRow',
    );

    await tester.tap(find.byKey(const ValueKey<String>('create.accountRow')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('储蓄卡').last);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'create.accountRow');

    await _tapVisible(tester, find.text('转账'));
    await tester.tap(
      find.byKey(const ValueKey<String>('create.transferAccountRow.fromValue')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('现金').last);
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'create.transferFrom',
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('create.transferAccountRow.toValue')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('储蓄卡').last);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'create.transferTo');

    await tester.tap(find.byKey(const ValueKey<String>('create.remarkRow')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'create.remarkRow');

    await _tapVisible(
      tester,
      find.byKey(const ValueKey<String>('create.timeRow')),
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'create.timeRow');

    await tester.tap(
      find.byKey(const ValueKey<String>('create.addPhotoButton')),
    );
    await tester.pumpAndSettle();
    expect(find.text('拍照'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('拍照'), findsNothing);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'create.addPhotoButton',
    );
  });
}
