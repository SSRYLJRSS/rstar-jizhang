// 日历页回归（F1-07 第①步）：
// - 账单月网格按窗口展开，月合计来自 bridge；
// - 日格展示支出并作为热力强度来源；
// - 点某天只展示该日明细；默认选中今天（窗口内）。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/calendar_page.dart';
import 'package:rstar_flutter/src/pages/create/category_icon.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/material_fonts.dart';
import 'support/network_gate_test_support.dart';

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

DetailDto _detail(int id, {required int timeMs, String name = 'row'}) =>
    DetailDto(
      bookId: 1,
      budgetExclude: false,
      comboGroupId: 0,
      id: id,
      detailType: 0,
      timeMs: timeMs,
      amountCents: 1234,
      sign: '-',
      categoryName: name,
      accountName: 'cash',
      remark: '',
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
      imgJson: '',

      comboName: '',

      splitParentId: 0,

      mergedIntoId: 0,

      importBatchId: 0,
      counterpartyMemberId: 0,
      counterpartyMemberName: '',
      counterpartyMemberDeleted: false,
    );

DayGroupDto _day(int day, int expense, List<DetailDto> rows) => DayGroupDto(
  year: 2026,
  month: 3,
  day: day,
  weekdayIndex: 6,
  expenseCents: expense,
  incomeCents: 0,
  rows: rows,
);

MonthDetailDto _march({String name = 'Lunch'}) => MonthDetailDto(
  year: 2026,
  month: 3,
  monthStartMs: DateTime(2026, 3, 1).millisecondsSinceEpoch,
  monthEndMs: DateTime(2026, 4, 1).millisecondsSinceEpoch,
  expenseCents: 1734,
  incomeCents: 0,
  transferCents: 0,
  days: <DayGroupDto>[
    _day(15, 1234, <DetailDto>[
      _detail(
        1,
        timeMs: DateTime(2026, 3, 15, 12).millisecondsSinceEpoch,
        name: name,
      ),
    ]),
    _day(3, 500, <DetailDto>[
      _detail(
        2,
        timeMs: DateTime(2026, 3, 3, 9).millisecondsSinceEpoch,
        name: 'Coffee',
      ),
    ]),
  ],
);

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('en'),
  theme: buildLightTheme(),
  home: home,
);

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
  setUp(() {
    useNetworkGateForTest();
  });

  /// 日历网格 + 明细较长，测试视口加高避免懒加载未构建。
  void tallView(WidgetTester tester) {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('日历：网格展示支出并把今天明细列在下方', (tester) async {
    tallView(tester);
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
          }) async => _march(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 账单月标题与月合计。
    expect(find.text('2026-03'), findsOneWidget);
    expect(find.text('17.34'), findsOneWidget);

    // 日格上的支出小字 + 默认选中今天 → 今天明细。
    expect(find.text('12.34'), findsWidgets);
    expect(find.text('5.00'), findsOneWidget);
    expect(find.text('Lunch'), findsOneWidget);
    expect(find.text('Coffee'), findsNothing);
  });

  testWidgets('日历：点另一天切换明细，切月按窗口重新查询', (tester) async {
    tallView(tester);
    final calls = <int>[];
    await tester.pumpWidget(
      _app(
        CalendarPage(
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10),
          loadMonth:
              ({
                required int bookId,
                required int startMs,
                required int endMs,
                required int year,
                required int month,
                required int utcOffsetMs,
              }) async {
                calls.add(startMs);
                final data = _march();
                if (month == 2) {
                  return MonthDetailDto(
                    year: year,
                    month: month,
                    monthStartMs: startMs,
                    monthEndMs: endMs,
                    expenseCents: 0,
                    incomeCents: 0,
                    transferCents: 0,
                    days: const <DayGroupDto>[],
                  );
                }
                return data;
              },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    expect(find.text('Coffee'), findsOneWidget);
    expect(find.text('Lunch'), findsNothing);

    // 上一月 → 2 月窗口（自然月起点）。
    await tester.tap(find.byTooltip('Previous'));
    await tester.pumpAndSettle();
    expect(find.text('2026-02'), findsOneWidget);
    expect(calls.length, 2);
    expect(calls.last, DateTime(2026, 2, 1).millisecondsSinceEpoch);
    expect(find.text('No entries on this day'), findsOneWidget);
  });

  testWidgets('日历：注入分类样式时明细行用落库图标', (tester) async {
    tallView(tester);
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
          }) async => _march(),
          loadStyles: (int bookId) async => <CategoryStyleDto>[
            const CategoryStyleDto(id: 1, icon: '3', color: ''),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final avatar = tester.widget<CategoryAvatar>(find.byType(CategoryAvatar));
    expect(avatar.icon, categoryIconChoices[3]);
  });

  testWidgets('日历：样式加载失败只退化为按分类名取图标', (tester) async {
    tallView(tester);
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
          }) async => _march(name: '午餐'),
          loadStyles: (int bookId) async => throw StateError('style failed'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 整页不进入错误态，明细仍展示；图标按分类名匹配。
    expect(find.text('午餐'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    final avatar = tester.widget<CategoryAvatar>(find.byType(CategoryAvatar));
    expect(avatar.icon, Icons.rice_bowl_outlined);
  });

  testWidgets('日历：补记 FAB 将选中本地日传给 /create', (tester) async {
    tallView(tester);
    Object? pushedArgs;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        theme: buildLightTheme(),
        onGenerateRoute: (RouteSettings settings) {
          if (settings.name == '/create') {
            pushedArgs = settings.arguments;
            return MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('create-page')),
            );
          }
          return null;
        },
        home: CalendarPage(
          initialInfo: _info,
          now: DateTime(2026, 3, 15, 10, 30),
          loadMonth: ({
            required int bookId,
            required int startMs,
            required int endMs,
            required int year,
            required int month,
            required int utcOffsetMs,
          }) async => _march(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    expect(find.text('Coffee'), findsOneWidget);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('create-page'), findsOneWidget);
    expect(pushedArgs, isA<Map>());
    final ms = (pushedArgs! as Map)['initialOccurredMs'];
    expect(ms, isA<int>());
    final local = DateTime.fromMillisecondsSinceEpoch(ms as int);
    expect(local.year, 2026);
    expect(local.month, 3);
    expect(local.day, 3);
    expect(local.hour, 10);
    expect(local.minute, 30);
  });

  group('日历 · 金额列固定槽（Item 72B）', () {
    setUpAll(loadCachedRoboto);

    testWidgets('日历 320dp：选中日明细走对齐固定金额槽且右缘对齐', (tester) async {
      tester.view.physicalSize = const Size(320, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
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
            }) async => _march(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final rows = tester
          .widgetList<DetailRow>(find.byType(DetailRow))
          .toList();
      expect(rows, isNotEmpty);
      for (final row in rows) {
        expect(row.amountColumnWidth, isNotNull);
        expect(row.amountColumnWidth, inInclusiveRange(88, 100));
      }
      final slots = _amountSlots(tester, find.byType(CalendarPage));
      expect(slots, isNotEmpty);
      for (final slot in slots) {
        expect(slot.width, closeTo(rows.first.amountColumnWidth!, 0.001));
        expect(slot.rect.right, closeTo(slots.first.rect.right, 0.5));
      }
      final rowRect = tester.getRect(find.byType(DetailRow).first);
      final slotRect = tester.getRect(find.byType(TrailingAmountColumn).first);
      expect(slotRect.right, closeTo(rowRect.right - Tokens.s16, 0.5));
    });
  });
}
