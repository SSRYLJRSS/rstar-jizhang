// UI-05 回归：/list 汇总口径、结构化钻取谓词、显式窗口与批量态入口。
//
// 依据 docs/ui-migration-v5/02-page-specs.md §4 / 03-data-contracts.md §3 §4.4 §5：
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
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/list_page.dart';
import 'package:rstar_flutter/src/photo/photo_thumb_strip.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const AppInfo _info = AppInfo(
  bookId: 7,
  bookName: 'synthetic',
  currencyId: 0,
  monthStart: 1,
);

DetailDto _detail({
  required int id,
  int detailType = 0,
  int amountCents = 100,
  int timeMs = 1000,
  int groupId = 0,
  int categoryId = 0,
  int accountId = 0,
  int shopId = 0,
  List<int> tagIds = const <int>[],
  List<int> memberIds = const <int>[],
  bool includeInBudget = true,
  bool? countsInRegularStats,
  int refundCents = 0,
  int photoCount = 0,
  String imgJson = '',
  String categoryName = 'Food',
  String accountName = 'Card',
}) => DetailDto(
  comboGroupId: 0,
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
  remark: '',
  groupId: groupId,
  categoryId: categoryId,
  accountId: accountId,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: 0,
  tagIds: Int64List.fromList(tagIds),
  memberIds: Int64List.fromList(memberIds),
  shopId: shopId,
  shopName: '',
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

  splitParentId: 0,

  mergedIntoId: 0,

  importBatchId: 0,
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
  Object? arguments,
  required MonthDetailLoader loadMonth,
  TagListLoader? loadTags,
  DetailDeleteLoader? deleteDetails,
  BatchTagLoader? addTags,
  BatchRemarkLoader? setRemark,
  BatchGroupLoader? loadGroups,
  BatchCategoryLoader? loadCategories,
  BatchAccountLoader? loadAccounts,
  BatchUpdateLoader? updateBatch,
}) => MaterialApp(
  theme: buildLightTheme(),
  onGenerateRoute: (settings) => MaterialPageRoute<void>(
    settings: RouteSettings(name: '/list', arguments: arguments),
    builder: (context) => ListPage(
      loadMonth: loadMonth,
      loadTags: loadTags ?? ((bookId) async => const <TagDto>[]),
      deleteDetails: deleteDetails,
      addTags: addTags,
      setRemark: setRemark,
      loadGroups: loadGroups,
      loadCategories: loadCategories,
      loadAccounts: loadAccounts,
      updateBatch: updateBatch,
      initialInfo: _info,
    ),
  ),
);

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

    test('标签任一命中；空值桶按 tagIds.isEmpty 判断', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 100, tagIds: <int>[1, 2]),
          _detail(id: 2, amountCents: 200, tagIds: <int>[2]),
          _detail(id: 3, amountCents: 300),
          _detail(id: 4, amountCents: 400, tagIds: <int>[3]),
        ]),
      ]);

      final hit = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, tagIds: <int>[2]),
      );
      expect(hit.days.single.rows.map((row) => row.id), <int>[1, 2]);
      expect(hit.expenseCents, 300);

      final empty = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, emptyDimension: 'tag'),
      );
      expect(empty.days.single.rows.map((row) => row.id), <int>[3]);
      expect(empty.expenseCents, 300);
    });

    test('成员任一命中与空值桶', () {
      final month = _month(<DayGroupDto>[
        _day(<DetailDto>[
          _detail(id: 1, amountCents: 100, memberIds: <int>[5, 6]),
          _detail(id: 2, amountCents: 200, memberIds: <int>[6]),
          _detail(id: 3, amountCents: 300),
        ]),
      ]);

      final hit = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, memberIds: <int>[6]),
      );
      expect(hit.days.single.rows.map((row) => row.id), <int>[1, 2]);

      final empty = filterMonthDetails(
        month,
        const ListDrillFilter(detailType: 0, emptyDimension: 'member'),
      );
      expect(empty.days.single.rows.map((row) => row.id), <int>[3]);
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
    test('0 只表示未指定，不当空值桶', () {
      final zero = ListDrillFilter.fromArguments(<String, Object>{
        'tagIds': 0,
        'memberIds': <int>[0],
      });
      expect(zero.tagIds, isEmpty);
      expect(zero.memberIds, isEmpty);
      expect(zero.isActive, isFalse);
      expect(zero.emptyDimension, '');
    });

    test('多值兼容列表与逗号串，空值维度只认白名单', () {
      final csv = ListDrillFilter.fromArguments(<String, Object>{
        'tagIds': '4, 5',
        'memberIds': <int>[6],
        'emptyDimension': 'category',
      });
      expect(csv.tagIds, <int>[4, 5]);
      expect(csv.memberIds, <int>[6]);
      expect(csv.emptyDimension, 'category');

      final bogus = ListDrillFilter.fromArguments(<String, Object>{
        'emptyDimension': 'bogus',
        'detailType': 3,
      });
      expect(bogus.emptyDimension, '');
      expect(bogus.detailType, isNull);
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

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select entries'));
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
    await tester.tap(find.widgetWithText(TextButton, 'Delete').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete').last);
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
    await tester.tap(find.widgetWithText(TextButton, 'Delete').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete').last);
    await tester.pumpAndSettle();

    expect(find.textContaining('Delete failed'), findsOneWidget);
    // 行仍在（失败不改列表）；批量态保留，允许重试。
    expect(find.text('Food'), findsOneWidget);
    expect(find.textContaining('1 selected'), findsOneWidget);
  });

  testWidgets('批量追加标签：一次提交选中 id 与标签', (tester) async {
    final calls = <(List<int>, List<int>)>[];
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
        loadTags: (bookId) async => const <TagDto>[
          TagDto(id: 5, bookId: 1, groupId: 0, name: 'Work', color: ''),
          TagDto(id: 6, bookId: 1, groupId: 0, name: 'Travel', color: ''),
        ],
        addTags: (ids, tagIds) async => calls.add((ids, tagIds)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Food').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Add tags'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, 'Work'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Save'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.$1, <int>[1, 2]);
    expect(calls.single.$2, <int>[5]);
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
    await tester.tap(find.byTooltip('Edit note'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change category'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change category'));
    await tester.pumpAndSettle();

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
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change account'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bank'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.ids.map((id) => id.toInt()).toList(), <int>[1, 2]);
    expect(calls.single.accountId, 4);
    expect(calls.single.categoryId, 0);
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
}
