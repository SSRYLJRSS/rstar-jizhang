// UI-05 回归：/list 汇总口径、结构化钻取谓词、显式窗口与批量态入口。
//
// 依据 v5 迁移期页面规格与数据契约（内部文档已清理）：
// - 有显式 startMs/endMs 时原样查询 dayGroupsWindow，不按账单月反推；
// - 汇总只累计 includeInBudget 的支出/收入，且从过滤后的完整记录重算；
// - detailType 过滤；标签/成员「任一命中」；空值桶用空列表判断而不是 0；
// - 长按与「更多 → 批量管理」进入同一批量态，批量态隐藏 FAB。
//
// 页面依赖的 loader 与展示已分离注入合成数据，不触碰真实账单与原生库。

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/currency.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/components/currency_pill.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/photo/photo_thumb_strip.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/material_fonts.dart';

const AppInfo _info = AppInfo(
  bookId: 7,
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
  int amountCents = 100,
  int timeMs = 1000,
  int groupId = 0,
  int categoryId = 0,
  int accountId = 0,
  String remark = '',
  bool includeInBudget = true,
  bool? countsInRegularStats,
  int refundCents = 0,
  int fromSrc = 0,
  int comboGroupId = 0,
  int splitParentId = 0,
  int mergedIntoId = 0,
  int counterpartyMemberId = 0,
  int photoCount = 0,
  String imgJson = '',
  String categoryName = 'Food',
  String accountName = 'Card',
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: comboGroupId,
  id: id,
  detailType: detailType,
  timeMs: timeMs,
  amountCents: amountCents,
  sign: switch (detailType) {
    1 => '+',
    2 => '⇄',
    _ => '-',
  },
  categoryName: categoryName,
  accountName: accountName,
  remark: remark,
  groupId: groupId,
  categoryId: categoryId,
  accountId: accountId,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: fromSrc,
  bxState: 0,
  preferentialCents: 0,
  refundCents: refundCents,
  feeCents: 0,
  includeInBudget: includeInBudget,
  countsInRegularStats: countsInRegularStats ?? includeInBudget,
  paid: true,
  dueDateMs: 0,
  photoCount: photoCount,
  address: '',
  linkId: 0,
  checked: false,
  imgJson: imgJson,

  comboName: '',

  splitParentId: splitParentId,

  mergedIntoId: mergedIntoId,

  importBatchId: 0,
  counterpartyMemberId: counterpartyMemberId,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

BookDto _book(
  int id,
  String name, {
  int currencyId = 0,
  String currencyCode = 'CNY',
  bool isCurrent = false,
}) => BookDto(
  id: id,
  name: name,
  currencyId: currencyId,
  currencyCode: currencyCode,
  monthStart: 1,
  icon: '',
  isCurrent: isCurrent,
  displayCurrencyCode: currencyCode,
  displayCurrencySymbol: currencyId == 0 ? '¥' : '',
  displayCurrencyDecimals: 2,
  currencyAudit: 0,
  legacyAuditReadOnly: false,
);

DayGroupDto _day(List<DetailDto> rows, {int day = 15}) {
  var expense = 0;
  var income = 0;
  for (final row in rows) {
    if (!row.includeInBudget) continue;
    if (row.detailType == 0) expense += row.amountCents;
    if (row.detailType == 1) income += row.amountCents;
  }
  return DayGroupDto(
    year: 2026,
    month: 3,
    day: day,
    weekdayIndex: 6,
    expenseCents: expense,
    incomeCents: income,
    rows: rows,
  );
}

/// 故意把窗口合计填成不可信的值：过滤后必须重算，不能沿用这些总计。
MonthDetailDto _month(List<DayGroupDto> days) => MonthDetailDto(
  year: 2026,
  month: 3,
  monthStartMs: DateTime(2026, 3).millisecondsSinceEpoch,
  monthEndMs: DateTime(2026, 4).millisecondsSinceEpoch,
  expenseCents: 999999,
  incomeCents: 888888,
  transferCents: 777777,
  days: days,
);

Widget _listHost({
  Key? key,
  Object? arguments,
  Locale locale = const Locale('en'),
  TextScaler textScaler = TextScaler.noScaling,
  required MonthDetailLoader loadMonth,
  DetailDeleteLoader? deleteDetails,
  BatchRemarkLoader? setRemark,
  BatchGroupLoader? loadGroups,
  BatchCategoryLoader? loadCategories,
  BatchAccountLoader? loadAccounts,
  BatchUpdateLoader? updateBatch,
  BookListLoader? loadBooks,
  BookTransferLoader? transferToBook,
  TransferComboExpandLoader? expandTransferCombos,
  ComboPartsLoader? loadComboParts,
  BookMemberLoader? loadMembers,
  BatchLinkLoader? loadLinks,
  AppInfo? info,
  CurrencyInfo? currency,
}) {
  final app = MaterialApp(
    key: key,
    locale: locale,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: textScaler),
      child: child!,
    ),
    onGenerateRoute: (settings) => MaterialPageRoute<void>(
      settings: RouteSettings(name: '/list', arguments: arguments),
      builder: (context) => ListPage(
        loadMonth: loadMonth,
        deleteDetails: deleteDetails,
        setRemark: setRemark,
        loadGroups: loadGroups,
        loadCategories: loadCategories,
        loadAccounts: loadAccounts,
        updateBatch: updateBatch,
        loadBooks: loadBooks,
        transferToBook: transferToBook,
        expandTransferCombos: expandTransferCombos,
        loadComboParts: loadComboParts,
        loadMembers: loadMembers,
        loadLinks: loadLinks,
        initialInfo: info ?? _info,
      ),
    ),
  );
  if (currency == null) return app;
  return CurrencyScope(
    currency: currency,
    legacyAuditReadOnly: false,
    child: app,
  );
}

MonthDetailLoader _monthLoader(List<DetailDto> rows) =>
    ({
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
      expenseCents: 0,
      incomeCents: 0,
      transferCents: 0,
      days: <DayGroupDto>[_day(rows)],
    );

Future<void> _tapBatchAction(WidgetTester tester, String action) async {
  final finder = find.byKey(Key('batchAction_$action'));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _dismissSheet(WidgetTester tester) async {
  await tester.tapAt(const Offset(4, 4));
  await tester.pumpAndSettle();
}

List<({double width, Rect rect})> _amountSlots(
  WidgetTester tester,
  Finder scope,
) {
  final slots = find.descendant(
    of: scope,
    matching: find.byType(TrailingAmountColumn),
  );
  final out = <({double width, Rect rect})>[];
  for (var i = 0; i < slots.evaluate().length; i++) {
    final slot = slots.at(i);
    final width = tester.widget<TrailingAmountColumn>(slot).width;
    final rich = find.descendant(of: slot, matching: find.byType(RichText));
    expect(rich, findsOneWidget);
    out.add((width: width, rect: tester.getRect(rich)));
  }
  return out;
}

void main() {
  group('filterMonthDetails（完整窗口记录上的过滤与重算）', () {
    test('detailType 只保留对应类型，收入/支出/结余由过滤后记录重算', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 1000),
          _detail(id: 2, detailType: 1, amountCents: 500),
          _detail(id: 3, detailType: 2, amountCents: 700),
        ]),
      ]);

      final filtered = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0),
      );

      expect(filtered.days.single.rows.map((row) => row.id), <int>[1]);
      expect(filtered.expenseCents, 1000);
      expect(filtered.incomeCents, 0);
      expect(filtered.transferCents, 0);
      // 未沿用窗口接口给出的总计（999999/888888）。
      expect(filtered.expenseCents, isNot(999999));
    });

    test('includeInBudget=false 不进汇总；钻取态下同时从列表移除', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 1000),
          _detail(id: 2, amountCents: 500, includeInBudget: false),
        ]),
      ]);

      // 普通按月浏览：保留行（后续置灰），但合计只算计入收支的记录。
      final plain = filterMonthDetails(month, const ListDrillFilter());
      expect(plain.days.single.rows.length, 2);
      expect(plain.expenseCents, 1000);

      // 钻取态：不计入收支的记录不出现，保证「列表金额 = 汇总口径」。
      final drilled = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0),
      );
      expect(drilled.days.single.rows.map((row) => row.id), <int>[1]);
      expect(drilled.expenseCents, 1000);
    });

    test('待报销/未结算预记不进合计，退款按净额', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 1000, refundCents: 300),
          // 待报销/预记在普通浏览里仍是真实行，但不进合计。
          _detail(id: 2, amountCents: 5000, countsInRegularStats: false),
        ]),
      ]);

      final plain = filterMonthDetails(month, const ListDrillFilter());
      expect(plain.days.single.rows.length, 2);
      expect(plain.expenseCents, 700);
      expect(plain.days.single.expenseCents, 700);
    });

    test('账户空值桶按 accountId==0 判断（ADR-0081 仅三维）', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 100, accountId: 5),
          _detail(id: 2, amountCents: 200),
          _detail(id: 3, amountCents: 300, accountId: 6),
        ]),
      ]);

      final empty = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, emptyDimension: 'account'),
      );
      expect(empty.days.single.rows.map((row) => row.id), <int>[2]);
      expect(empty.expenseCents, 200);
    });

    test('普通维度按 id 过滤，日小计同步重算', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 1000, groupId: 10, categoryId: 11),
          _detail(id: 2, amountCents: 2000, groupId: 20, categoryId: 21),
        ], day: 15),
        _day(<DetailDto>[
          _detail(id: 3, amountCents: 3000, groupId: 10, categoryId: 12),
        ], day: 16),
      ]);

      final filtered = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, groupId: 10),
      );
      expect(filtered.days.length, 2);
      expect(filtered.days.first.expenseCents, 1000);
      expect(filtered.days.last.expenseCents, 3000);
      expect(filtered.expenseCents, 4000);
    });
  });

  group('ListDrillFilter.fromArguments（路由参数健壮解析）', () {
    test('旧标签/成员/商家参数忽略；空值维度只认三维白名单', () {
      final ignored = ListDrillFilter.fromArguments(<String, Object>{
        'tagIds': 0,
        'memberIds': <int>[0],
        'shopId': 0,
      });
      expect(ignored.isActive, isFalse);
      expect(ignored.emptyDimension, '');

      final csv = ListDrillFilter.fromArguments(<String, Object>{
        'emptyDimension': 'category',
      });
      expect(csv.emptyDimension, 'category');

      for (final old in const <String>['tag', 'member', 'shop', 'bogus']) {
        final bogus = ListDrillFilter.fromArguments(<String, Object>{
          'emptyDimension': old,
          'detailType': 3,
        });
        expect(bogus.emptyDimension, '', reason: old);
        expect(bogus.detailType, isNull);
      }
    });

    test('显式窗口、账本与标题', () {
      final drill = ListDrillFilter.fromArguments(<String, Object>{
        'bookId': '9',
        'startMs': 100,
        'endMs': 200,
        'title': '  早餐  ',
        'detailType': '1',
      });
      expect(drill.bookId, 9);
      expect(drill.hasWindow, isTrue);
      expect(drill.detailType, 1);
      expect(drill.title, '早餐');
    });
  });

  testWidgets('显式 startMs/endMs 原样进入窗口查询（不按账单月反推）', (tester) async {
    final calls = <Map<String, int>>[];
    final start = DateTime(2026, 3, 15).millisecondsSinceEpoch;
    final end = DateTime(2026, 3, 16).millisecondsSinceEpoch;

    await tester.pumpWidget(
      _listHost(
        arguments: <String, Object>{
          'bookId': 42,
          'startMs': start,
          'endMs': end,
          'title': 'Day',
          'detailType': 0,
        },
        loadMonth:
            ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async {
              calls.add(<String, int>{
                'bookId': bookId,
                'startMs': startMs,
                'endMs': endMs,
                'year': year,
                'month': month,
              });
              return MonthDetailDto(
                year: year,
                month: month,
                monthStartMs: startMs,
                monthEndMs: endMs,
                expenseCents: 0,
                incomeCents: 0,
                transferCents: 0,
                days: <DayGroupDto>[
                  _day(<DetailDto>[
                    _detail(id: 1, amountCents: 1234, categoryName: 'Food'),
                    _detail(
                      id: 2,
                      detailType: 1,
                      amountCents: 5000,
                      categoryName: 'Salary',
                    ),
                  ]),
                ],
              );
            },
      ),
    );
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single['bookId'], 42);
    expect(calls.single['startMs'], start);
    expect(calls.single['endMs'], end);
    expect(calls.single['year'], 2026);
    expect(calls.single['month'], 3);
    // 不是账单月起点反推出来的窗口。
    expect(
      calls.single['startMs'],
      isNot(DateTime(2026, 3, 1).millisecondsSinceEpoch),
    );
    // 标题带钻取条件，detailType=0 只显示支出行。
    expect(find.text('Details · Day'), findsOneWidget);
    expect(find.text('Food'), findsOneWidget);
    expect(find.text('Salary'), findsNothing);
    expect(find.text('12.34'), findsWidgets);
  });

  testWidgets('长按明细行进入批量态并隐藏 FAB', (tester) async {
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 1234,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[_detail(id: 1, amountCents: 1234)]),
              ],
            ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FloatingActionButton), findsOneWidget);

    await tester.longPress(find.text('Food'));
    await tester.pumpAndSettle();

    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.textContaining('1 selected'), findsOneWidget);
  });

  testWidgets('「更多 → 批量管理」进入同一批量态', (tester) async {
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 1234,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[_detail(id: 1, amountCents: 1234)]),
              ],
            ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FloatingActionButton), findsOneWidget);

    await tester.tap(find.byKey(const Key('listBatchToggle')));
    await tester.pumpAndSettle();

    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.textContaining('0 selected'), findsOneWidget);
  });

  testWidgets('批量删除只发一次批量命令，成功后刷新列表', (tester) async {
    final calls = <List<int>>[];
    var loads = 0;
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
              required int bookId,
              required int startMs,
              required int endMs,
              required int year,
              required int month,
              required int utcOffsetMs,
            }) async {
              loads += 1;
              return MonthDetailDto(
                year: year,
                month: month,
                monthStartMs: startMs,
                monthEndMs: endMs,
                expenseCents: 300,
                incomeCents: 0,
                transferCents: 0,
                days: <DayGroupDto>[
                  _day(<DetailDto>[
                    _detail(id: 1, amountCents: 100),
                    _detail(id: 2, amountCents: 200),
                  ]),
                ],
              );
            },
        deleteDetails: (ids) async => calls.add(ids),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 1);

    // 进入批量态 → 全选 → 删除并确认。
    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchDelete')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(calls, <List<int>>[
      <int>[1, 2],
    ]);
    // 成功后会重载一次（列表以真实库为准）。
    expect(loads, 2);
    expect(find.textContaining('selected'), findsNothing);
  });

  testWidgets('批量删除失败保留列表并提示，不静默清空选择', (tester) async {
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 100,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[_detail(id: 1, amountCents: 100)]),
              ],
            ),
        deleteDetails: (ids) async => throw StateError('boom'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchDelete')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Delete failed'), findsOneWidget);
    // 行仍在（失败不改列表）；批量态保留，允许重试。
    expect(find.text('Food'), findsOneWidget);
    expect(find.textContaining('1 selected'), findsOneWidget);
  });

  testWidgets('批量更多弹层不再提供追加标签动作（ADR-0081 标签退场）', (tester) async {
    await tester.pumpWidget(
      _listHost(
        loadMonth: _monthLoader(<DetailDto>[
          _detail(id: 1, amountCents: 100),
          _detail(id: 2, amountCents: 200),
        ]),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('batchAction_addTags')), findsNothing);
    expect(find.byKey(const Key('batchAction_setRemark')), findsOneWidget);
  });

  testWidgets('退款子单与含退款父单可选中，但删除被本地拦下并给具体原因', (tester) async {
    final cases = <(String, DetailDto, String)>[
      (
        'child',
        _detail(id: 2, amountCents: 50, categoryName: '退款子单', fromSrc: 5),
        '退款记录请在退款管理中撤销',
      ),
      (
        'parent',
        _detail(
          id: 3,
          amountCents: 300,
          categoryName: '含退款支出',
          refundCents: 100,
        ),
        '这笔支出有退款，请先撤销退款再删除',
      ),
    ];
    for (final (label, row, expected) in cases) {
      final calls = <List<int>>[];
      await tester.pumpWidget(
        _listHost(
          key: ValueKey<String>(label),
          locale: const Locale('zh'),
          loadMonth: _monthLoader(<DetailDto>[row]),
          deleteDetails: (ids) async => calls.add(ids),
        ),
      );
      await tester.pumpAndSettle();

      await tester.longPress(find.text(row.categoryName));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsOneWidget, reason: label);

      await tester.tap(find.byKey(const Key('batchDelete')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing, reason: label);
      expect(find.text(expected), findsOneWidget, reason: label);
      expect(calls, isEmpty, reason: label);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('批量删除失败时把退款守卫错误映射为具体原因（子单 / 父单）', (tester) async {
    final messages = <String, (DetailDto, String)>{
      'child': (
        _detail(id: 1, amountCents: 100, categoryName: 'Food'),
        '数据库/文件错误: 非法数据: 退款记录请在退款管理中撤销',
      ),
      'parent': (
        _detail(id: 1, amountCents: 100, categoryName: 'Food'),
        '数据库/文件错误: 非法数据: 这笔支出有退款，请先撤销退款再删除',
      ),
    };
    for (final entry in messages.entries) {
      await tester.pumpWidget(
        _listHost(
          key: ValueKey<String>(entry.key),
          locale: const Locale('zh'),
          loadMonth: _monthLoader(<DetailDto>[entry.value.$1]),
          deleteDetails: (ids) async => throw StateError(entry.value.$2),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchDelete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();
      final expected = entry.key == 'child'
          ? '退款记录请在退款管理中撤销'
          : '这笔支出有退款，请先撤销退款再删除';
      expect(find.text(expected), findsOneWidget, reason: entry.key);
      expect(find.textContaining('删除失败'), findsNothing, reason: entry.key);
    }
  });

  testWidgets('批量修改备注：覆盖选中明细的备注', (tester) async {
    final calls = <(List<int>, String)>[];
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 200,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[
                  _detail(id: 1, amountCents: 100),
                  _detail(id: 2, amountCents: 100),
                ]),
              ],
            ),
        setRemark: (ids, remark) async => calls.add((ids, remark)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'setRemark');
    await tester.enterText(find.byType(TextField), '统一备注');
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.$1, <int>[1, 2]);
    expect(calls.single.$2, '统一备注');
  });

  testWidgets('批量改分类：组+分类一次提交选中明细', (tester) async {
    final calls = <BatchUpdateInput>[];
    final groupQueries = <int>[];
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 300,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[
                  _detail(id: 1, amountCents: 100),
                  _detail(id: 2, amountCents: 200),
                ]),
              ],
            ),
        loadGroups: (bookId, detailType) async {
          groupQueries.add(detailType);
          return const <CategoryGroupDto>[
            CategoryGroupDto(id: 11, name: 'Dining', detailType: 0),
          ];
        },
        loadCategories: (groupId) async => const <CategoryDto>[
          CategoryDto(id: 101, groupId: 11, name: 'Lunch'),
        ],
        updateBatch: (input) async => calls.add(input),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'category');
    await tester.tap(find.text('Dining'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Lunch'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();

    // 分类查询按支出档加载；提交只带分类 id（组由后端按分类回填）。
    expect(groupQueries, <int>[0]);
    expect(calls, hasLength(1));
    expect(calls.single.ids.map((id) => id.toInt()).toList(), <int>[1, 2]);
    expect(calls.single.categoryId, 101);
    expect(calls.single.groupId, 0);
    expect(calls.single.accountId, 0);
    expect(calls.single.timeMs, 0);
  });

  testWidgets('批量改分类：混合收支或转账在本地拦下，不发命令', (tester) async {
    final calls = <BatchUpdateInput>[];
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 100,
              incomeCents: 200,
              transferCents: 300,
              days: <DayGroupDto>[
                _day(<DetailDto>[
                  _detail(id: 1, amountCents: 100),
                  _detail(id: 2, detailType: 1, amountCents: 200),
                  _detail(id: 3, detailType: 2, amountCents: 300),
                ]),
              ],
            ),
        loadGroups: (bookId, detailType) async => const <CategoryGroupDto>[],
        loadCategories: (groupId) async => const <CategoryDto>[],
        updateBatch: (input) async => calls.add(input),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'category');

    expect(
      find.text('Transfers and loans must be edited one by one'),
      findsOneWidget,
    );
    expect(find.byType(AlertDialog), findsNothing);
    expect(calls, isEmpty);
  });

  testWidgets('批量改账户：选择账户后提交选中 id', (tester) async {
    final calls = <BatchUpdateInput>[];
    await tester.pumpWidget(
      _listHost(
        loadMonth:
            ({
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
              expenseCents: 300,
              incomeCents: 0,
              transferCents: 0,
              days: <DayGroupDto>[
                _day(<DetailDto>[
                  _detail(id: 1, amountCents: 100),
                  _detail(id: 2, amountCents: 200),
                ]),
              ],
            ),
        loadAccounts: (bookId) async => const <AccountDto>[
          AccountDto(id: 3, name: 'Cash', kind: 0, balanceCents: 0),
          AccountDto(id: 4, name: 'Bank', kind: 1, balanceCents: 0),
        ],
        updateBatch: (input) async => calls.add(input),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'account');
    await tester.tap(find.text('Bank'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.ids.map((id) => id.toInt()).toList(), <int>[1, 2]);
    expect(calls.single.accountId, 4);
    expect(calls.single.categoryId, 0);
  });

  group('批量态底栏与更多弹层（UI-05）', () {
    testWidgets('批量加入关联弹窗展示说明与选中笔数', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, remark: 'Food'),
            _detail(id: 2, remark: 'Taxi'),
          ]),
          loadLinks: (bookId) async => <DetailLinkDto>[],
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await _tapBatchAction(tester, 'addToLink');

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byKey(const Key('batchLinkHint')), findsOneWidget);
      expect(
        find.text(
          'Pick an existing group or enter a new name; 1 selected entry will be added to it.',
        ),
        findsOneWidget,
      );
    });

    List<DetailDto> summaryRows() => <DetailDto>[
      // 支出 1.50 退 0.50 → 净支出 1.00（受退款保护行，单行点选）。
      _detail(id: 1, amountCents: 150, refundCents: 50, categoryName: '退支出'),
      // 收入 3.50 退 0.50 → 净收入 3.00（受退款保护行，单行点选）。
      _detail(
        id: 2,
        detailType: 1,
        amountCents: 350,
        refundCents: 50,
        categoryName: '退收入',
      ),
      _detail(id: 3, detailType: 2, amountCents: 500, categoryName: '转账'),
      // 不计入收支，不参与摘要。
      _detail(
        id: 4,
        amountCents: 9999,
        includeInBudget: false,
        countsInRegularStats: false,
        categoryName: '待报销',
      ),
    ];

    testWidgets('底栏恰一个、无 FAB，退出恢复，两条入口渲染同一结构', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, amountCents: 150, categoryName: 'Food'),
            _detail(id: 2, amountCents: 250, categoryName: 'Taxi'),
          ]),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      // 长按入口。
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
      expect(find.byKey(const Key('batchSummary')), findsOneWidget);
      expect(find.byKey(const Key('batchDelete')), findsOneWidget);
      expect(find.byKey(const Key('batchMore')), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing);

      // 退出恢复 FAB。
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      // 顶栏提权批量入口（B10）。
      await tester.tap(find.byKey(const Key('listBatchToggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
      expect(find.byKey(const Key('batchSummary')), findsOneWidget);
      expect(find.byKey(const Key('batchDelete')), findsOneWidget);
      expect(find.byKey(const Key('batchMore')), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing);
      final summary = tester.widget<Text>(
        find.byKey(const Key('batchSummary')),
      );
      expect(summary.textSpan!.toPlainText(), '0 selected');
    });

    testWidgets('摘要按计入收支与退款净额汇总（英文）', (tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _listHost(loadMonth: _monthLoader(summaryRows())),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('退支出'));
      await tester.pumpAndSettle();
      // 退款行被全选排除；逐行点选把 4 笔都选上以验证净额摘要口径。
      for (final name in <String>['退收入', '转账', '待报销']) {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }

      final summary = tester.widget<Text>(
        find.byKey(const Key('batchSummary')),
      );
      final text = summary.textSpan!.toPlainText();
      expect(text, '4 selected · Income +3.00 · Expense -1.00 · Net 2.00');
      expect(text, isNot(contains('5.00')));
      expect(text, isNot(contains('99.99')));
    });

    testWidgets('摘要按计入收支与退款净额汇总（中文）', (tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _listHost(
          locale: const Locale('zh'),
          loadMonth: _monthLoader(summaryRows()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('退支出'));
      await tester.pumpAndSettle();
      // 退款行被全选排除；逐行点选把 4 笔都选上以验证净额摘要口径。
      for (final name in <String>['退收入', '转账', '待报销']) {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }

      final summary = tester.widget<Text>(
        find.byKey(const Key('batchSummary')),
      );
      final text = summary.textSpan!.toPlainText();
      expect(text, '已选 4 笔 · 收入 +3.00 · 支出 -1.00 · 净额 2.00');
      expect(text, isNot(contains('5.00')));
      expect(text, isNot(contains('99.99')));
    });

    testWidgets('全选跳过受保护退款行，立即变为可清空，批量删除只删普通行', (tester) async {
      final calls = <List<int>>[];
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, amountCents: 100, categoryName: 'Normal A'),
            _detail(
              id: 2,
              amountCents: 50,
              categoryName: 'Refund child',
              fromSrc: 5,
            ),
            _detail(
              id: 3,
              amountCents: 300,
              categoryName: 'Refunded parent',
              refundCents: 100,
            ),
            _detail(id: 4, amountCents: 200, categoryName: 'Normal B'),
          ]),
          deleteDetails: (ids) async => calls.add(ids),
        ),
      );
      await tester.pumpAndSettle();

      // 长按普通行进入批量态；全选只选普通行 id 1、4。
      await tester.longPress(find.text('Normal A'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();

      String summaryText() => tester
          .widget<Text>(find.byKey(const Key('batchSummary')))
          .textSpan!
          .toPlainText();
      expect(find.text('Clear'), findsOneWidget);
      expect(
        summaryText(),
        '2 selected · Income 0.00 · Expense -3.00 · Net -3.00',
      );

      // 清空后再次全选仍只含普通行，批量删除不再被退款守卫拦下。
      await tester.tap(find.text('Clear'));
      await tester.pumpAndSettle();
      expect(find.text('Select all'), findsOneWidget);
      expect(summaryText(), '0 selected');
      await tester.tap(find.text('Select all'));
      await tester.pumpAndSettle();
      expect(find.text('Clear'), findsOneWidget);

      await tester.tap(find.byKey(const Key('batchDelete')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(calls, <List<int>>[
        <int>[1, 4],
      ]);
      expect(find.textContaining('selected'), findsNothing);
    });

    for (final width in <double>[320, 360]) {
      testWidgets('${width.toInt()}dp + 1.5x 字号：摘要单行省略，弹层不溢出', (tester) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final start = DateTime(2026, 3, 15).millisecondsSinceEpoch;
        final end = DateTime(2026, 3, 16).millisecondsSinceEpoch;
        await tester.pumpWidget(
          _listHost(
            arguments: <String, Object>{
              'bookId': 7,
              'startMs': start,
              'endMs': end,
              'title': '日',
              'detailType': 0,
            },
            locale: const Locale('zh'),
            textScaler: const TextScaler.linear(1.5),
            loadMonth: _monthLoader(<DetailDto>[
              _detail(id: 1, amountCents: 100, categoryName: '餐饮'),
              _detail(id: 2, amountCents: 200, categoryName: '交通'),
              _detail(id: 3, amountCents: 300, categoryName: '购物'),
            ]),
          ),
        );
        await tester.pumpAndSettle();
        await tester.longPress(find.text('餐饮'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final summary = tester.widget<Text>(
          find.byKey(const Key('batchSummary')),
        );
        expect(summary.maxLines, 1);
        expect(summary.overflow, TextOverflow.ellipsis);
        expect(find.byKey(const Key('batchBar')), findsOneWidget);

        await tester.tap(find.byKey(const Key('batchMore')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('batchAction_addTags')), findsNothing);
        expect(find.byKey(const Key('batchAction_setRemark')), findsOneWidget);
        expect(find.byKey(const Key('batchAction_moveBook')), findsOneWidget);
      });
    }

    testWidgets('空选禁用两按钮不弹层；单笔/多笔时合并与拆分禁用并给原因', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, amountCents: 100, categoryName: 'Food'),
            _detail(id: 2, amountCents: 200, categoryName: 'Taxi'),
          ]),
        ),
      );
      await tester.pumpAndSettle();

      // 顶栏提权批量入口（空选进入）：摘要 0 笔，两按钮禁用，不自动弹层。
      await tester.tap(find.byKey(const Key('listBatchToggle')));
      await tester.pumpAndSettle();
      final summary = tester.widget<Text>(
        find.byKey(const Key('batchSummary')),
      );
      expect(summary.textSpan!.toPlainText(), '0 selected');
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('batchDelete')))
            .onPressed,
        isNull,
      );
      expect(
        tester.widget<IconButton>(find.byKey(const Key('batchMore'))).onPressed,
        isNull,
      );
      expect(find.byKey(const Key('batchAction_addTags')), findsNothing);

      await tester.tap(find.byKey(const Key('batchMore')), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('batchAction_addTags')), findsNothing);

      // 长按进入选中 1 笔：合并禁用（至少 2 笔），拆分可用。
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();

      var merge = tester.widget<GroupedListTile>(
        find.byKey(const Key('batchAction_merge')),
      );
      expect(merge.onTap, isNull);
      expect(merge.subtitle, 'Select at least 2 entries');
      var split = tester.widget<GroupedListTile>(
        find.byKey(const Key('batchAction_split')),
      );
      expect(split.onTap, isNotNull);
      expect(split.subtitle, isNull);
      await _dismissSheet(tester);

      // 再选一笔：合并可用，拆分禁用（仅可选 1 笔）。
      await tester.tap(find.text('Taxi'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      merge = tester.widget<GroupedListTile>(
        find.byKey(const Key('batchAction_merge')),
      );
      expect(merge.onTap, isNotNull);
      expect(merge.subtitle, isNull);
      split = tester.widget<GroupedListTile>(
        find.byKey(const Key('batchAction_split')),
      );
      expect(split.onTap, isNull);
      expect(split.subtitle, 'Select only 1 entry');
    });

    testWidgets('更多弹层 11 个动作齐全，可逐项触发对应对话框或错误提示', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, amountCents: 100, categoryName: 'Food'),
          ]),
          setRemark: (ids, remark) async {},
          loadGroups: (bookId, detailType) async => const <CategoryGroupDto>[
            CategoryGroupDto(id: 11, name: 'Dining', detailType: 0),
          ],
          loadCategories: (groupId) async => const <CategoryDto>[
            CategoryDto(id: 101, groupId: 11, name: 'Lunch'),
          ],
          loadAccounts: (bookId) async => const <AccountDto>[
            AccountDto(id: 3, name: 'Cash', kind: 0, balanceCents: 0),
          ],
          updateBatch: (input) async {},
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();

      for (final action in <String>[
        'setRemark',
        'addToLink',
        'check',
        'date',
        'category',
        'account',
        'merge',
        'copy',
        'split',
        'copyBook',
        'moveBook',
      ]) {
        expect(find.byKey(Key('batchAction_$action')), findsOneWidget);
      }
      expect(find.byKey(const Key('batchAction_addTags')), findsNothing);
      expect(find.text('Batch actions'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Structure & copy'), findsOneWidget);
      expect(find.text('Books'), findsOneWidget);

      Future<void> openMore() async {
        await tester.tap(find.byKey(const Key('batchMore')));
        await tester.pumpAndSettle();
      }

      Future<void> expectSnackBarAndWait() async {
        expect(find.byType(SnackBar), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }

      // 弹层里的动作逐个点开预期对话框/提示。
      await _tapBatchAction(tester, 'setRemark');
      expect(find.byType(AlertDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();

      await openMore();
      await _tapBatchAction(tester, 'addToLink');
      await expectSnackBarAndWait();

      await openMore();
      await _tapBatchAction(tester, 'check');
      await expectSnackBarAndWait();

      await openMore();
      await _tapBatchAction(tester, 'date');
      expect(find.byType(DatePickerDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(DatePickerDialog))).pop();
      await tester.pumpAndSettle();

      await openMore();
      await _tapBatchAction(tester, 'category');
      expect(find.byType(AlertDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();

      await openMore();
      await _tapBatchAction(tester, 'account');
      expect(find.byType(SimpleDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(SimpleDialog))).pop();
      await tester.pumpAndSettle();

      await openMore();
      await _tapBatchAction(tester, 'copy');
      await expectSnackBarAndWait();

      await openMore();
      await _tapBatchAction(tester, 'split');
      expect(find.byType(AlertDialog), findsOneWidget);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();

      await openMore();
      await _tapBatchAction(tester, 'copyBook');
      await expectSnackBarAndWait();

      await openMore();
      await _tapBatchAction(tester, 'moveBook');
      await expectSnackBarAndWait();
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
    });

    testWidgets('批量合并：选中 2 笔后可打开确认对话框', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, amountCents: 100, categoryName: 'Food'),
            _detail(id: 2, amountCents: 200, categoryName: 'Taxi'),
          ]),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Taxi'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();

      await _tapBatchAction(tester, 'merge');
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Merge'), findsWidgets);
    });
  });

  group('跨账本转移（ADR-0075）', () {
    Future<void> enterBatchAndTap(
      WidgetTester tester,
      String action, {
      String row = 'Food',
    }) async {
      await tester.longPress(find.text(row));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await _tapBatchAction(tester, action);
    }

    testWidgets('结构预检：退款/系统行/组合退款/拆分合并/借贷对方本地拦下，不查账本不发命令', (tester) async {
      final cases = <(String, DetailDto, String)>[
        (
          'fromSrc=5 退款来源',
          _detail(id: 1, categoryName: 'Food', fromSrc: 5),
          'Refunded entries cannot be transferred',
        ),
        (
          'detailType=4 系统行',
          _detail(id: 1, categoryName: 'Food', detailType: 4),
          'System entries cannot be transferred',
        ),
        (
          'refundCents>0 普通行',
          _detail(id: 1, categoryName: 'Food', refundCents: 10),
          'Refunded entries cannot be transferred',
        ),
        (
          'refundCents>0 组合成员',
          _detail(
            id: 1,
            categoryName: 'Food',
            refundCents: 10,
            comboGroupId: 5,
          ),
          'A combo account contains a refund; the whole group cannot be transferred',
        ),
        (
          'splitParentId>0',
          _detail(id: 1, categoryName: 'Food', splitParentId: 9),
          'Split or merged entries cannot be transferred',
        ),
        (
          'mergedIntoId>0',
          _detail(id: 1, categoryName: 'Food', mergedIntoId: 9),
          'Split or merged entries cannot be transferred',
        ),
        (
          'counterpartyMemberId!=0 借贷对方',
          _detail(id: 1, categoryName: 'Food', counterpartyMemberId: 2),
          'Entries with a loan counterparty cannot be transferred',
        ),
      ];
      for (final (label, row, expected) in cases) {
        var loadBooksCalls = 0;
        var transferCalls = 0;
        await tester.pumpWidget(
          _listHost(
            key: ValueKey<String>(label),
            loadMonth: _monthLoader(<DetailDto>[row]),
            loadBooks: () async {
              loadBooksCalls++;
              return const <BookDto>[];
            },
            transferToBook: (input, move) async => transferCalls++,
          ),
        );
        await tester.pumpAndSettle();
        await enterBatchAndTap(tester, 'moveBook');
        expect(find.text(expected), findsOneWidget, reason: label);
        expect(
          find.byKey(const Key('targetBook_7')),
          findsNothing,
          reason: label,
        );
        expect(loadBooksCalls, 0, reason: label);
        expect(transferCalls, 0, reason: label);
      }
    });

    testWidgets('无借贷对方本地预检放行，进入目标账本选择器', (tester) async {
      var loadBooksCalls = 0;
      await tester.pumpWidget(
        _listHost(
          arguments: const <String, Object>{'bookId': 8},
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
          ]),
          loadBooks: () async {
            loadBooksCalls++;
            return <BookDto>[
              _book(7, 'Home', isCurrent: true),
              _book(8, 'Drilled'),
            ];
          },
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      expect(loadBooksCalls, 2);
      expect(
        find.text('Entries with a loan counterparty cannot be transferred'),
        findsNothing,
      );
      expect(find.byKey(const Key('targetBook_7')), findsOneWidget);
    });

    testWidgets('借贷无对方迁往有 live 成员的账本：目标选定后拦截并提示', (tester) async {
      final queried = <int>[];
      final transfers = <(BookTransferInput, bool)>[];
      await tester.pumpWidget(
        _listHost(
          arguments: const <String, Object>{'bookId': 8},
          loadMonth: _monthLoader(<DetailDto>[_detail(id: 1, detailType: 3)]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Drilled'),
          ],
          loadMembers: (int bookId) async {
            queried.add(bookId);
            return const <MemberDto>[
              MemberDto(
                id: 1,
                bookId: 7,
                name: 'Self',
                isDefault: true,
                avatarPath: '',
                deleted: false,
              ),
            ];
          },
          transferToBook: (input, move) async => transfers.add((input, move)),
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      await tester.tap(find.byKey(const Key('targetBook_7')));
      await tester.pumpAndSettle();

      expect(queried, <int>[7]);
      expect(
        find.text(
          'Select a counterparty for loans before transferring to a book with members',
        ),
        findsOneWidget,
      );
      expect(find.byType(AlertDialog), findsNothing);
      expect(transfers, isEmpty);
    });

    testWidgets('借贷无对方迁往无 live 成员的账本：放行到确认弹窗', (tester) async {
      await tester.pumpWidget(
        _listHost(
          arguments: const <String, Object>{'bookId': 8},
          loadMonth: _monthLoader(<DetailDto>[_detail(id: 1, detailType: 3)]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Drilled'),
          ],
          loadMembers: (int bookId) async => const <MemberDto>[
            MemberDto(
              id: 1,
              bookId: 7,
              name: 'Old',
              isDefault: true,
              avatarPath: '',
              deleted: true,
            ),
          ],
          transferToBook: (input, move) async {},
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      await tester.tap(find.byKey(const Key('targetBook_7')));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.textContaining('This will include 1 entries.'),
        findsOneWidget,
      );
    });

    testWidgets('目标账本选择器：排除钻取的源账本，非人民币目标置灰并显示原因', (tester) async {
      final transfers = <(BookTransferInput, bool)>[];
      await tester.pumpWidget(
        _listHost(
          arguments: const <String, Object>{'bookId': 8},
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
          ]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Drilled'),
            _book(9, 'Dollar', currencyId: 2, currencyCode: 'USD'),
          ],
          transferToBook: (input, move) async => transfers.add((input, move)),
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');

      // 源账本是钻取的 8（非当前），候选按 id 排除，当前账本 7 仍可选为目标。
      expect(find.byKey(const Key('targetBook_8')), findsNothing);
      expect(find.byKey(const Key('targetBook_7')), findsOneWidget);
      expect(find.byKey(const Key('targetBook_9')), findsOneWidget);
      final disabled = tester.widget<GroupedListTile>(
        find.byKey(const Key('targetBook_9')),
      );
      expect(disabled.onTap, isNull);
      expect(disabled.subtitle, contains('Target book is not an RMB book'));
      // 目标行副标题只保留账本起始日（非 RMB 追加原因），不拼币种代码/单位。
      expect(disabled.subtitle, isNot(contains('USD')));
      expect(disabled.subtitle, isNot(contains('CNY')));
      expect(disabled.subtitle, isNot(contains('¥')));
      expect(find.textContaining('USD'), findsNothing);
      expect(find.textContaining('€'), findsNothing);
      final enabled = tester.widget<GroupedListTile>(
        find.byKey(const Key('targetBook_7')),
      );
      expect(enabled.onTap, isNotNull);
      // 可转入行副标题只剩账本起始日，不再拼 `${effective.code} · `。
      expect(enabled.subtitle, 'Month starts on 1');
      expect(enabled.subtitle, isNot(contains('CNY')));
      expect(enabled.subtitle, isNot(contains('¥')));

      // 置灰行点不动，sheet 仍停留在选择器。
      await tester.tap(
        find.byKey(const Key('targetBook_9')),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('targetBook_7')), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);

      // 选可用的目标后进入确认弹窗；取消不发 transfer。
      await tester.tap(find.byKey(const Key('targetBook_7')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.textContaining('This will include 1 entries.'),
        findsOneWidget,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Cancel'),
        ),
      );
      await tester.pumpAndSettle();
      expect(transfers, isEmpty);
    });

    testWidgets('无其他账本提示 noOtherBook；源账本非人民币提示 transferRmbOnly', (
      tester,
    ) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
          ]),
          loadBooks: () async => <BookDto>[_book(7, 'Home', isCurrent: true)],
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      expect(find.text('No other book available'), findsOneWidget);

      await tester.pumpWidget(
        _listHost(
          key: const ValueKey<String>('non-rmb'),
          arguments: const <String, Object>{'bookId': 8},
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
          ]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Dollar', currencyId: 2, currencyCode: 'USD'),
            _book(9, 'Cny'),
          ],
          transferToBook: (input, move) async {},
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      expect(
        find.text('Transfers are only supported between RMB books'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('targetBook_9')), findsNothing);
    });

    testWidgets('listBooks 失败显示本地化 booksLoadFailed，不泄露原始技术串', (tester) async {
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
          ]),
          loadBooks: () async => throw const BridgeError(
            message: '数据库错误: disk I/O error at /secret/path',
          ),
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      expect(
        find.text('Failed to load books. Please try again.'),
        findsOneWidget,
      );
      expect(find.textContaining('disk I/O error'), findsNothing);
      expect(find.textContaining('数据库错误'), findsNothing);
    });

    testWidgets('组合展开：先展开再确认准确笔数，提交原始 ids + nowMs=0 + move 标志，成功后退出批量', (
      tester,
    ) async {
      final expandedWith = <List<int>>[];
      final transfers = <(BookTransferInput, bool)>[];
      var monthCalls = 0;
      final rows = <DetailDto>[
        _detail(id: 1, categoryName: 'Food', comboGroupId: 1),
      ];
      await tester.pumpWidget(
        _listHost(
          loadMonth:
              ({
                required int bookId,
                required int startMs,
                required int endMs,
                required int year,
                required int month,
                required int utcOffsetMs,
              }) async {
                monthCalls++;
                return _month(<DayGroupDto>[_day(rows, day: 15)]);
              },
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Target'),
          ],
          expandTransferCombos: (ids) async {
            expandedWith.add(ids);
            return TransferComboExpansionDto(
              detailIds: Int64List.fromList(<int>[1, 3]),
              totalCount: 2,
              groups: <TransferComboGroupDto>[
                TransferComboGroupDto(
                  groupId: 1,
                  comboName: 'Lunch',
                  memberIds: Int64List.fromList(<int>[1, 3]),
                  memberCount: 2,
                ),
              ],
            );
          },
          transferToBook: (input, move) async => transfers.add((input, move)),
        ),
      );
      await tester.pumpAndSettle();
      expect(monthCalls, 1);
      await enterBatchAndTap(tester, 'moveBook');
      await tester.tap(find.byKey(const Key('targetBook_8')));
      await tester.pumpAndSettle();

      expect(expandedWith, hasLength(1));
      expect(expandedWith.single, <int>[1]);
      expect(find.byType(AlertDialog), findsOneWidget);
      final content = tester.widget<AlertDialog>(find.byType(AlertDialog));
      final text = (content.content! as Text).data!;
      expect(text, contains('Moves these entries to "Target"'));
      expect(text, contains('created automatically'));
      expect(
        text,
        contains(
          'This will include 2 entries (including 1 combo groups with 2 entries).',
        ),
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, 'Move to another book'),
        ),
      );
      await tester.pumpAndSettle();

      expect(transfers, hasLength(1));
      final (input, move) = transfers.single;
      expect(input.ids.map((id) => id.toInt()).toList(), <int>[1]);
      expect(input.targetBookId, 8);
      expect(input.nowMs, 0);
      expect(move, isTrue);
      // 成功后退出批量并重载。
      expect(find.byKey(const Key('batchBar')), findsNothing);
      expect(monthCalls, 2);
    });

    testWidgets('组合展开确认取消不发 transfer；展开出错映射转移错误', (tester) async {
      final transfers = <(BookTransferInput, bool)>[];
      var expandCalls = 0;
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food', comboGroupId: 1),
          ]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Target'),
          ],
          expandTransferCombos: (ids) async {
            expandCalls++;
            return TransferComboExpansionDto(
              detailIds: Int64List.fromList(<int>[1, 3]),
              totalCount: 2,
              groups: <TransferComboGroupDto>[
                TransferComboGroupDto(
                  groupId: 1,
                  comboName: 'Lunch',
                  memberIds: Int64List.fromList(<int>[1, 3]),
                  memberCount: 2,
                ),
              ],
            );
          },
          transferToBook: (input, move) async => transfers.add((input, move)),
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      await tester.tap(find.byKey(const Key('targetBook_8')));
      await tester.pumpAndSettle();
      expect(expandCalls, 1);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Cancel'),
        ),
      );
      await tester.pumpAndSettle();
      expect(transfers, isEmpty);
      expect(find.byKey(const Key('batchBar')), findsOneWidget);

      await tester.pumpWidget(
        _listHost(
          key: const ValueKey<String>('expand-error'),
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food', comboGroupId: 1),
          ]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Target'),
          ],
          expandTransferCombos: (ids) async => throw const BridgeError(
            message: '非法数据: TRANSFER_ERR:unsupported_combo_refund: member 3',
          ),
          transferToBook: (input, move) async => transfers.add((input, move)),
        ),
      );
      await tester.pumpAndSettle();
      await enterBatchAndTap(tester, 'moveBook');
      await tester.tap(find.byKey(const Key('targetBook_8')));
      await tester.pumpAndSettle();
      expect(transfers, isEmpty);
      expect(
        find.text(
          'A combo account contains a refund; the whole group cannot be transferred',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
    });

    testWidgets('复制到账本也先确认准确笔数；失败映射本地化文案并保留批量态', (tester) async {
      final transfers = <(BookTransferInput, bool)>[];
      var expandCalls = 0;
      await tester.pumpWidget(
        _listHost(
          loadMonth: _monthLoader(<DetailDto>[
            _detail(id: 1, categoryName: 'Food'),
            _detail(id: 2, categoryName: 'Taxi'),
          ]),
          loadBooks: () async => <BookDto>[
            _book(7, 'Home', isCurrent: true),
            _book(8, 'Target'),
          ],
          expandTransferCombos: (ids) async {
            expandCalls++;
            return TransferComboExpansionDto(
              detailIds: Int64List.fromList(const <int>[]),
              totalCount: 0,
              groups: <TransferComboGroupDto>[],
            );
          },
          transferToBook: (input, move) async {
            transfers.add((input, move));
            throw const BridgeError(
              message: '非法数据: TRANSFER_ERR:photo_invalid_path: bad link',
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Taxi'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('batchMore')));
      await tester.pumpAndSettle();
      await _tapBatchAction(tester, 'copyBook');
      await tester.tap(find.byKey(const Key('targetBook_8')));
      await tester.pumpAndSettle();

      // 非组合不调用展开接口；确认文案给出准确笔数。
      expect(expandCalls, 0);
      final content = tester.widget<AlertDialog>(find.byType(AlertDialog));
      final text = (content.content! as Text).data!;
      expect(text, contains('Copies these entries to "Target"'));
      expect(text, contains('This will include 2 entries.'));
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, 'Copy to another book'),
        ),
      );
      await tester.pumpAndSettle();

      expect(transfers, hasLength(1));
      final (input, move) = transfers.single;
      expect(input.ids.map((id) => id.toInt()).toList(), <int>[1, 2]);
      expect(input.targetBookId, 8);
      expect(input.nowMs, 0);
      expect(move, isFalse);
      expect(
        find.text('Photo path is invalid; transfer cancelled'),
        findsOneWidget,
      );
      expect(find.textContaining('bad link'), findsNothing);
      // 失败保留批量态与选择。
      expect(find.byKey(const Key('batchBar')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('batchSummary')))
            .textSpan!
            .toPlainText(),
        contains('2 selected'),
      );
    });
  });

  testWidgets('明细行停用标签与商家展示：副标题回落备注，不显示 #标签/商家名', (tester) async {
    await tester.pumpWidget(
      _listHost(
        locale: const Locale('zh'),
        loadMonth: _monthLoader(<DetailDto>[
          _detail(id: 1, amountCents: 100, categoryName: '餐饮', remark: '合成备注'),
        ]),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('合成备注'), findsOneWidget);
    expect(find.textContaining('合成商家'), findsNothing);
    expect(find.textContaining('#'), findsNothing);
  });

  group('明细行图片缩略条', () {
    setUp(resetPhotoPathCacheForTest);
    tearDown(resetPhotoPathCacheForTest);

    Widget rowHost(Widget child) => MaterialApp(
      locale: const Locale('en'),
      theme: buildLightTheme(),
      home: Scaffold(body: child),
    );

    testWidgets('有图显示缩略条，无图不占位，行尾不再有数字角标', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');

      await tester.pumpWidget(
        rowHost(
          DetailListRow(
            detail: _detail(
              id: 1,
              photoCount: 2,
              imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
            ),
          ),
        ),
      );

      expect(find.byType(PhotoThumbStrip), findsOneWidget);
      expect(find.text('2 photos'), findsNothing);

      await tester.pumpWidget(rowHost(DetailListRow(detail: _detail(id: 2))));

      expect(find.byType(PhotoThumbStrip), findsNothing);
    });

    testWidgets('点按缩略图回调带正确 index', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final taps = <int>[];

      await tester.pumpWidget(
        rowHost(
          DetailListRow(
            detail: _detail(
              id: 1,
              photoCount: 2,
              imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
            ),
            onPhotoTap: taps.add,
          ),
        ),
      );

      await tester.tap(find.byKey(photoThumbKey(1)));
      expect(taps, <int>[1]);
    });

    testWidgets('批量态不显示缩略条', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');

      await tester.pumpWidget(
        rowHost(
          DetailListRow(
            detail: _detail(
              id: 1,
              photoCount: 2,
              imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
            ),
            selectable: true,
            onSelectChanged: () {},
          ),
        ),
      );

      expect(find.byType(PhotoThumbStrip), findsNothing);
    });
  });

  testWidgets('跨账本钻取旧非 RMB 目标按有效显示币种显示 CNY 并提示只读', (tester) async {
    const legacyBook = BookDto(
      id: 8,
      name: 'Legacy Book',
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
      _listHost(
        arguments: const <String, Object>{'bookId': 8},
        loadMonth: _monthLoader(<DetailDto>[
          _detail(id: 1, amountCents: 12345, categoryName: 'Food'),
        ]),
        loadBooks: () async => <BookDto>[legacyBook],
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(const RstarStringsEn().currencyNonRmbReadOnly),
      findsOneWidget,
    );
    expect(find.text('-123.45'), findsWidgets);
    // ADR-0083：列表不再显示币种胶囊/代码/单位，只保留纯数字。
    expect(find.byType(CurrencyPill), findsNothing);
    expect(find.textContaining('¥'), findsNothing);
    // 只读提示横幅本身说明「以 CNY 显示」，属元数据；金额/行/标题不得拼代码。
    expect(find.textContaining('· CNY'), findsNothing);
    expect(find.textContaining('CNY ·'), findsNothing);
    expect(find.textContaining(r'$'), findsNothing);
    expect(find.textContaining('USD'), findsNothing);
  });

  testWidgets('组合组详情分片行：单行纯数字（主币 amountCents），不读旧外币快照且无胶囊/代码', (tester) async {
    final partA = _detail(
      id: 11,
      categoryName: 'Lunch',
      accountName: 'Card',
      amountCents: 300,
      comboGroupId: 5,
    );
    final partB = DetailDto(
      bookId: 1,
      budgetExclude: false,
      comboGroupId: 5,
      id: 12,
      detailType: 0,
      timeMs: 1000,
      amountCents: 700,
      sign: '-',
      categoryName: 'Coffee',
      accountName: 'Cash',
      remark: '',
      groupId: 0,
      categoryId: 0,
      accountId: 0,
      targetAccountId: 0,
      targetAccountName: '',
      currencyAmountCents: 99999,
      currencyId: 1,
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
      comboName: '套餐',
      splitParentId: 0,
      mergedIntoId: 0,
      importBatchId: 0,
      counterpartyMemberId: 0,
      counterpartyMemberName: '',
      counterpartyMemberDeleted: false,
    );
    await tester.pumpWidget(
      _listHost(
        loadMonth: _monthLoader(<DetailDto>[
          _detail(
            id: 1,
            categoryName: '套餐',
            accountName: 'Card',
            amountCents: 1000,
            comboGroupId: 5,
          ),
        ]),
        loadComboParts: (int id) async => <DetailDto>[partA, partB],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.account_tree_outlined));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('-3.00'), findsOneWidget);
    expect(find.text('-7.00'), findsOneWidget);
    // 旧外币快照 currencyAmountCents=99999 不再展示。
    expect(find.text('-999.99'), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(find.byType(CurrencyPill), findsNothing);
    final sheetTexts = tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.byType(Text),
          ),
        )
        .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
        .toList();
    expect(
      sheetTexts.where(
        (t) =>
            t.contains('¥') ||
            t.contains(r'$') ||
            t.contains('CNY') ||
            t.contains('USD'),
      ),
      isEmpty,
    );
  });

  testWidgets('批量拆分：≥1000 CNY 预填无千分位且可直接提交', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const cny = CurrencyInfo(id: 0, code: 'CNY', symbol: '¥', decimals: 2);
    await tester.pumpWidget(
      _listHost(
        currency: cny,
        loadMonth: _monthLoader(<DetailDto>[
          _detail(id: 1, amountCents: 200000, categoryName: 'Food'),
        ]),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.text('Food'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'split');

    expect(find.byType(AlertDialog), findsOneWidget);
    final fields = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((TextField f) => f.controller?.text)
        .toList();
    expect(fields, <String?>['1000.00', '1000.00']);
    await tester.tap(find.widgetWithText(TextButton, 'Save').last);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('批量拆分 JPY 0 位：按主单位整数拆分且可直接提交', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const jpy = CurrencyInfo(id: 3, code: 'JPY', symbol: 'JP¥', decimals: 0);
    await tester.pumpWidget(
      _listHost(
        currency: jpy,
        loadMonth: _monthLoader(<DetailDto>[
          _detail(id: 1, amountCents: 300, categoryName: 'Food'),
        ]),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.text('Food'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('batchMore')));
    await tester.pumpAndSettle();
    await _tapBatchAction(tester, 'split');

    expect(find.byType(AlertDialog), findsOneWidget);
    final fields = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((TextField f) => f.controller?.text)
        .toList();
    expect(fields, <String?>['2', '1']);
    await tester.tap(find.widgetWithText(TextButton, 'Save').last);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  group('明细列表 · 金额列固定槽（Item 72B）', () {
    setUpAll(loadCachedRoboto);

    testWidgets('320dp：各行共用同一 A、右缘对齐、账户在副行不入金额槽', (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _listHost(
          locale: const Locale('en'),
          loadMonth: _monthLoader(<DetailDto>[
            _detail(
              id: 1,
              amountCents: 1234,
              categoryName: 'Food',
              accountName: 'Cash',
              remark: 'Lunch',
            ),
            _detail(
              id: 2,
              amountCents: 1234567,
              categoryName: 'A very long category name for narrow screens',
              accountName: 'Credit card',
              remark: '',
            ),
          ]),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final rows = tester
          .widgetList<DetailListRow>(find.byType(DetailListRow))
          .toList();
      expect(rows, hasLength(2));
      for (final row in rows) {
        expect(row.amountColumnWidth, isNotNull);
        expect(row.amountColumnWidth, inInclusiveRange(88, 100));
      }
      expect(rows[0].amountColumnWidth, rows[1].amountColumnWidth);
      final slots = _amountSlots(tester, find.byType(ListPage));
      expect(slots, hasLength(2));
      for (final slot in slots) {
        expect(slot.width, closeTo(rows.first.amountColumnWidth!, 0.001));
        expect(slot.rect.right, closeTo(slots.first.rect.right, 0.5));
      }
      final rowRect = tester.getRect(find.byType(DetailListRow).first);
      final slotRect = tester.getRect(find.byType(TrailingAmountColumn).first);
      expect(slotRect.right, closeTo(rowRect.right - Tokens.s16, 0.5));
      final slotFinder = find.byType(TrailingAmountColumn);
      expect(
        find.descendant(of: slotFinder, matching: find.textContaining('Cash')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: slotFinder,
          matching: find.textContaining('Credit card'),
        ),
        findsNothing,
      );
      expect(find.textContaining('Cash · Lunch'), findsOneWidget);
      final longTitle = tester.widget<Text>(
        find.text('A very long category name for narrow screens'),
      );
      expect(longTitle.maxLines, 1);
      expect(longTitle.overflow, TextOverflow.ellipsis);
    });

    testWidgets('正常态：组合入口 48×48 可点一次、周期 16dp 不可点、无重复组合 mark', (tester) async {
      const s = RstarStringsEn();
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var comboPartsCalls = 0;
      await tester.pumpWidget(
        _listHost(
          locale: const Locale('en'),
          loadMonth: _monthLoader(<DetailDto>[
            _detail(
              id: 1,
              amountCents: 1234,
              categoryName: 'Food',
              accountName: 'Cash',
              remark: 'Lunch',
              comboGroupId: 7,
              fromSrc: 3,
            ),
          ]),
          loadComboParts: (int detailId) async {
            comboPartsCalls++;
            return <DetailDto>[
              _detail(
                id: 1,
                amountCents: 1234,
                categoryName: 'Food',
                accountName: 'Cash',
                comboGroupId: 7,
              ),
            ];
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final comboIcon = find.byIcon(Icons.account_tree_outlined);
      expect(comboIcon, findsOneWidget);
      final comboTooltip = find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == s.comboAccountTitle,
      );
      expect(comboTooltip, findsOneWidget);
      final comboInk = find.descendant(
        of: comboTooltip,
        matching: find.byType(InkWell),
      );
      expect(comboInk, findsOneWidget);
      final comboRect = tester.getRect(comboInk);
      expect(comboRect.width, greaterThanOrEqualTo(48));
      expect(comboRect.height, greaterThanOrEqualTo(48));
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel(s.comboAccountTitle), findsOneWidget);
      semantics.dispose();
      expect(find.text(s.comboAccount), findsNothing);

      final cycleIcon = find.byIcon(Icons.autorenew);
      expect(cycleIcon, findsOneWidget);
      expect(tester.getSize(cycleIcon), const Size(16, 16));
      final cycleTooltip = find.byWidgetPredicate(
        (Widget w) => w is Tooltip && w.message == s.markCycle,
      );
      expect(cycleTooltip, findsOneWidget);
      expect(
        find.descendant(of: cycleTooltip, matching: find.byType(InkWell)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(TrailingAmountColumn),
          matching: cycleIcon,
        ),
        findsNothing,
      );

      await tester.tap(comboIcon);
      await tester.pumpAndSettle();
      expect(comboPartsCalls, 1);
    });

    testWidgets('批量态 320dp 1x/2x：Checkbox-only 前导、无组合按钮、只读组合 mark、A∈[88,92]', (
      tester,
    ) async {
      const s = RstarStringsEn();
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final scale in const <double>[1.0, 2.0]) {
        await tester.pumpWidget(
          _listHost(
            key: UniqueKey(),
            locale: const Locale('en'),
            textScaler: TextScaler.linear(scale),
            loadMonth: _monthLoader(<DetailDto>[
              _detail(
                id: 1,
                amountCents: 1234,
                categoryName:
                    'An extremely long category name that should be ellipsized',
                accountName: 'Cash',
                remark: 'Lunch',
                comboGroupId: 9,
                fromSrc: 3,
              ),
            ]),
          ),
        );
        await tester.pumpAndSettle();
        await tester.longPress(find.byType(DetailListRow).first);
        await tester.pumpAndSettle();
        final exception = tester.takeException();
        // 批量标题栏文本不在金额列契约内，回退字体的宽字模不应放大为页面失败。
        if (scale == 1.0 || isRobotoLoaded) {
          expect(exception, isNull, reason: 'scale=$scale');
        }
        expect(find.byKey(const Key('batchBar')), findsOneWidget);

        final checkbox = find.byType(Checkbox);
        expect(checkbox, findsOneWidget);
        expect(tester.getSize(checkbox).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(checkbox).height, greaterThanOrEqualTo(48));
        expect(find.byType(CategoryAvatar), findsNothing);
        expect(find.byIcon(Icons.account_tree_outlined), findsNothing);
        expect(find.text(s.comboAccount), findsOneWidget);
        final cycle = find.byIcon(Icons.autorenew);
        expect(cycle, findsOneWidget);
        expect(tester.getSize(cycle), const Size(16, 16));

        final rows = tester
            .widgetList<DetailListRow>(find.byType(DetailListRow))
            .toList();
        expect(rows, isNotEmpty);
        for (final row in rows) {
          expect(row.selectable, isTrue);
          expect(row.amountColumnWidth, isNotNull);
          expect(row.amountColumnWidth, inInclusiveRange(88, 92));
        }
        final slots = _amountSlots(tester, find.byType(ListPage));
        expect(slots, isNotEmpty);
        for (final slot in slots) {
          expect(slot.width, closeTo(rows.first.amountColumnWidth!, 0.001));
          expect(slot.rect.right, closeTo(slots.first.rect.right, 0.5));
        }
        final titleFinder = find.text(
          'An extremely long category name that should be ellipsized',
        );
        final title = tester.widget<Text>(titleFinder);
        expect(title.maxLines, 1);
        expect(title.overflow, TextOverflow.ellipsis);
        expect(tester.getSize(titleFinder).width, greaterThanOrEqualTo(96));
        expect(
          find.descendant(
            of: find.byType(TrailingAmountColumn),
            matching: find.textContaining('Cash'),
          ),
          findsNothing,
        );
      }
    });
  });
}
