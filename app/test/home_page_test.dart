// UI-03 回归：首页账本上下文、Hero、最近记录 3 个日分组、空态/失败态与预算入口。
//
// 依据 v5 迁移期页面规格与工作包（内部文档已清理）：
// - 页面只展示真实快照；加载/失败不得用 0.00 冒充真实空账；
// - 空态为「本月还没有记录 + 记一笔」；
// - 最近记录固定 3 个日分组，并提供明确的「全部明细」链接行；
// - 无总预算显示「设置本月预算」，有总预算显示预算卡；
// - 账本 id 变化时重新加载；普通 Tab/父级重建不重置首页。
//
// 测试注入合成 HomeSnapshot（展示层与 bridge 加载已分离），不触碰真实账单。

import 'dart:async';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/day_group_card.dart';
import 'package:rstar_flutter/src/design/components/detail_row.dart';
import 'package:rstar_flutter/src/design/components/trailing_amount_column.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/photo/photo_thumb_strip.dart';
import 'package:rstar_flutter/src/photo/photo_viewer_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'support/material_fonts.dart';

/// 合成明细（支出 1 笔，金额 12.34）。
DetailDto _detail({
  required int id,
  String category = '餐饮',
  int photoCount = 0,
  String imgJson = '',
  int amountCents = 1234,
  String account = '现金',
  String remark = '',
  int bxState = 0,
}) => DetailDto(
  bookId: 1,
  budgetExclude: false,
  comboGroupId: 0,
  id: id,
  detailType: 0,
  timeMs: DateTime(2026, 11, 28, 12, 30).millisecondsSinceEpoch,
  amountCents: amountCents,
  sign: '-',
  categoryName: category,
  accountName: account,
  remark: remark,
  groupId: 1,
  categoryId: 2,
  accountId: 1,
  targetAccountId: 0,
  targetAccountName: '',
  currencyAmountCents: 0,
  currencyId: 0,
  currencyRateX1000: 1000,
  currencyNote: '',
  fromSrc: 0,
  bxState: bxState,
  preferentialCents: 0,
  refundCents: 0,
  feeCents: 0,
  includeInBudget: true,
  countsInRegularStats: true,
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
  counterpartyMemberId: 0,
  counterpartyMemberName: '',
  counterpartyMemberDeleted: false,
);

DayGroupDto _day(int day, {DetailDto? row}) => DayGroupDto(
  year: 2026,
  month: 11,
  day: day,
  weekdayIndex: 0,
  expenseCents: 1234,
  incomeCents: 0,
  rows: <DetailDto>[row ?? _detail(id: day)],
);

MonthDetailDto _month(List<DayGroupDto> days) => MonthDetailDto(
  year: 2026,
  month: 11,
  monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
  monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
  expenseCents: 1234,
  incomeCents: 0,
  transferCents: 0,
  days: days,
);

BudgetsPageDto _budgets({
  bool hasTotal = false,
  int total = 0,
  int spent = 0,
}) => BudgetsPageDto(
  month: '2026-11',
  rows: const <BudgetRowDto>[],
  totalLimitCents: total,
  monthSpentCents: spent,
  hasTotalBudget: hasTotal,
  groups: const <CategoryGroupDto>[],
  categories: const <CategoryDto>[],
);

HomeSnapshot _snapshot({
  int income = 0,
  int expense = 0,
  List<DayGroupDto> days = const <DayGroupDto>[],
  bool hasTotal = false,
  int total = 0,
  int spent = 0,
}) => HomeSnapshot(
  summary: HomeSummary(
    todayExpenseCents: 0,
    todayIncomeCents: 0,
    monthExpenseCents: expense,
    monthIncomeCents: income,
    monthTransferCents: 0,
    monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
  ),
  month: _month(days),
  budgets: _budgets(hasTotal: hasTotal, total: total, spent: spent),
);

Widget _host(
  Widget child, {
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  builder: textScale == 1.0
      ? null
      : (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
  home: Scaffold(body: child),
);

Future<void> _pump(
  WidgetTester tester,
  Future<HomeSnapshot> Function() loader, {
  HomeDetailDelete? deleteDetail,
  Locale locale = const Locale('zh'),
  Size size = const Size(393, 900),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    _host(
      HomePage(
        key: UniqueKey(),
        bookId: 1,
        loadSnapshot: loader,
        deleteDetail: deleteDetail,
      ),
      locale: locale,
      textScale: textScale,
    ),
  );
  await tester.pumpAndSettle();
}

/// 预算入口标题必须完整显示：不限制行数、不省略、渲染未截断。
void _expectBudgetTitleFull(WidgetTester tester, String title) {
  final finder = find.text(title);
  expect(finder, findsOneWidget);
  final text = tester.widget<Text>(finder);
  expect(text.maxLines, isNull);
  expect(text.overflow, isNot(TextOverflow.ellipsis));
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  expect(paragraph.didExceedMaxLines, isFalse);
  expect(paragraph.size.width, greaterThan(0));
  expect(paragraph.size.height, greaterThan(0));
}

void _expectBudgetActionRightAligned(WidgetTester tester, String action) {
  final link = find.text(action);
  expect(link, findsOneWidget);
  final row = find.ancestor(of: link, matching: find.byType(Row)).last;
  expect(
    tester.getRect(link).right,
    closeTo(tester.getRect(row).right - Tokens.s4 - Tokens.iconSm, 0.5),
  );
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
  group('首页 · 空态与失败态', () {
    testWidgets('空账本显示「本月还没有记录」和「记一笔」，不是占位 0.00 假数据', (tester) async {
      await _pump(tester, () async => _snapshot());
      expect(find.byKey(homeEmptyStateKey), findsOneWidget);
      expect(find.text('本月还没有记录'), findsOneWidget);
      expect(find.text('记一笔'), findsOneWidget);
    });

    testWidgets('加载中只显示进度，不显示 0.00', (tester) async {
      final completer = Completer<HomeSnapshot>();
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _host(
          HomePage(
            key: UniqueKey(),
            bookId: 1,
            loadSnapshot: () => completer.future,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('0.00'), findsNothing);
      completer.complete(_snapshot());
      await tester.pumpAndSettle();
    });

    testWidgets('加载失败显示重试，不显示 0.00', (tester) async {
      await _pump(tester, () async => throw Exception('合成失败'));
      expect(find.textContaining('加载失败'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('0.00'), findsNothing);
    });
  });

  group('首页 · 内容', () {
    testWidgets('最近记录固定 3 个日分组，并提供「全部明细」链接行', (tester) async {
      await _pump(
        tester,
        () async => _snapshot(
          income: 100000,
          expense: 25000,
          days: <DayGroupDto>[_day(28), _day(27), _day(26), _day(25)],
        ),
      );
      expect(find.byType(DayGroupCard), findsNWidgets(3));
      // 第 4 个日分组不展示（固定只取最新 3 组）。
      expect(find.textContaining('11-25'), findsNothing);
      expect(find.byKey(homeAllDetailsKey), findsOneWidget);
      expect(find.text('全部明细'), findsOneWidget);
    });

    testWidgets('无总预算显示「设置本月预算」，有总预算显示预算卡', (tester) async {
      await _pump(tester, () async => _snapshot());
      expect(find.text('设置本月预算'), findsOneWidget);

      await _pump(
        tester,
        () async => _snapshot(hasTotal: true, total: 500000, spent: 120000),
      );
      expect(find.text('设置本月预算'), findsNothing);
      expect(find.text('本月预算'), findsOneWidget);
      expect(find.text('剩余'), findsOneWidget);
    });

    testWidgets('「设置本月预算」严格贴右（行尾 4dp + 箭头图标）', (tester) async {
      await _pump(tester, () async => _snapshot());
      final link = find.text('设置本月预算');
      expect(link, findsOneWidget);
      final row = find.ancestor(of: link, matching: find.byType(Row)).last;
      expect(
        tester.getRect(link).right,
        closeTo(tester.getRect(row).right - Tokens.s4 - Tokens.iconSm, 0.5),
      );
    });

    testWidgets('320dp + 2.0x：「设置本月预算」贴右且不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2.0)),
              child: HomePage(
                key: UniqueKey(),
                bookId: 1,
                loadSnapshot: () async => _snapshot(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final link = find.text('设置本月预算');
      expect(link, findsOneWidget);
      final row = find.ancestor(of: link, matching: find.byType(Row)).last;
      expect(
        tester.getRect(link).right,
        closeTo(tester.getRect(row).right - Tokens.s4 - Tokens.iconSm, 0.5),
      );
    });

    testWidgets('英文：预算入口标题完整显示且入口贴右', (tester) async {
      await _pump(tester, () async => _snapshot(), locale: const Locale('en'));
      expect(tester.takeException(), isNull);
      _expectBudgetTitleFull(tester, 'Budget this month');
      _expectBudgetActionRightAligned(tester, 'Set budget');
      expect(
        tester
            .getRect(find.text('Budget this month'))
            .overlaps(tester.getRect(find.text('Set budget'))),
        isFalse,
      );
    });

    testWidgets('320dp 英文窄屏：标题完整显示、入口贴右且不溢出', (tester) async {
      await _pump(
        tester,
        () async => _snapshot(),
        locale: const Locale('en'),
        size: const Size(320, 2000),
      );
      expect(tester.takeException(), isNull);
      _expectBudgetTitleFull(tester, 'Budget this month');
      _expectBudgetActionRightAligned(tester, 'Set budget');
      expect(
        tester
            .getRect(find.text('Budget this month'))
            .overlaps(tester.getRect(find.text('Set budget'))),
        isFalse,
      );
    });

    testWidgets('2.0x 英文（393dp / 320dp）：标题完整显示、入口贴右且不溢出', (tester) async {
      for (final size in <Size>[const Size(393, 3000), const Size(320, 3000)]) {
        await _pump(
          tester,
          () async => _snapshot(),
          locale: const Locale('en'),
          size: size,
          textScale: 2.0,
        );
        expect(tester.takeException(), isNull, reason: '$size');
        _expectBudgetTitleFull(tester, 'Budget this month');
        _expectBudgetActionRightAligned(tester, 'Set budget');
        expect(
          tester
              .getRect(find.text('Budget this month'))
              .overlaps(tester.getRect(find.text('Set budget'))),
          isFalse,
          reason: '$size',
        );
      }
    });

    testWidgets('Hero 结余为收入减支出（负数用支出色与负号）', (tester) async {
      await _pump(tester, () async => _snapshot(income: 10000, expense: 25000));
      // 100.00 - 250.00 = -150.00
      expect(find.text('-150.00'), findsOneWidget);
    });
  });

  group('首页 · 展示偏好', () {
    testWidgets('关闭预算卡且最近记录只取 1 天', (tester) async {
      tester.view.physicalSize = const Size(393, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _host(
          HomePage(
            bookId: 1,
            loadSnapshot: () async =>
                _snapshot(days: <DayGroupDto>[_day(28), _day(27), _day(26)]),
            loadPrefs: () async =>
                const HomePrefs(showBudget: false, recentDays: 1),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(DayGroupCard), findsOneWidget);
      expect(find.text('设置本月预算'), findsNothing);
    });
  });

  group('首页 · 账本变化', () {
    testWidgets('bookId 变化触发重新加载并显示新账本数据', (tester) async {
      final hostKey = GlobalKey<_SwitchHostState>();
      await tester.pumpWidget(
        _host(_SwitchHost(key: hostKey, initialBookId: 1)),
      );
      await tester.pumpAndSettle();
      expect(find.text('1,000.00'), findsWidgets);
      expect(hostKey.currentState!.loads, 1);

      await tester.tap(find.byKey(_SwitchHostState.switchKey));
      await tester.pumpAndSettle();

      expect(hostKey.currentState!.loads, 2);
      expect(find.text('2,000.00'), findsWidgets);
      expect(find.text('1,000.00'), findsNothing);
    });

    testWidgets('同一 bookId 的父级重建不触发加载、不重建首页 State', (tester) async {
      final hostKey = GlobalKey<_RebuildHostState>();
      await tester.pumpWidget(_host(_RebuildHost(key: hostKey)));
      await tester.pumpAndSettle();
      expect(hostKey.currentState!.loads, 1);
      final homeState = tester.state<HomePageState>(find.byType(HomePage));

      await tester.tap(find.byKey(_RebuildHostState.rebuildKey));
      await tester.pumpAndSettle();

      expect(hostKey.currentState!.loads, 1);
      expect(
        tester.state<HomePageState>(find.byType(HomePage)),
        same(homeState),
      );
    });
  });

  group('首页 · 记录长按删除', () {
    testWidgets('长按 → 确认 → 调用删除并刷新列表与汇总', (tester) async {
      final calls = <int>[];
      final deleted = <int>{};
      var loads = 0;
      Future<HomeSnapshot> loader() async {
        loads += 1;
        return _snapshot(
          income: 100000,
          expense: deleted.isEmpty ? 25000 : 1234,
          days: deleted.isEmpty
              ? <DayGroupDto>[
                  _day(28, row: _detail(id: 28, category: '餐饮')),
                  _day(27, row: _detail(id: 27, category: '虚拟充值')),
                ]
              : <DayGroupDto>[_day(27, row: _detail(id: 27, category: '虚拟充值'))],
        );
      }

      await _pump(
        tester,
        loader,
        deleteDetail: (id) async {
          calls.add(id);
          deleted.add(id);
        },
      );
      expect(find.text('餐饮'), findsOneWidget);
      expect(find.text('虚拟充值'), findsOneWidget);
      expect(find.text('750.00'), findsOneWidget);
      expect(loads, 1);

      await tester.longPress(find.text('餐饮'));
      await tester.pumpAndSettle();
      expect(find.text('删除后可在回收站找回'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();

      expect(calls, <int>[28]);
      expect(loads, 2);
      expect(find.text('餐饮'), findsNothing);
      expect(find.text('虚拟充值'), findsOneWidget);
      expect(find.text('987.66'), findsOneWidget);
    });

    testWidgets('长按 → 取消不删除、不刷新', (tester) async {
      final calls = <int>[];
      var loads = 0;
      Future<HomeSnapshot> loader() async {
        loads += 1;
        return _snapshot(
          days: <DayGroupDto>[_day(28, row: _detail(id: 28, category: '餐饮'))],
        );
      }

      await _pump(tester, loader, deleteDetail: (id) async => calls.add(id));
      await tester.longPress(find.text('餐饮'));
      await tester.pumpAndSettle();
      expect(find.text('删除后可在回收站找回'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(calls, isEmpty);
      expect(loads, 1);
      expect(find.text('餐饮'), findsOneWidget);
      expect(find.text('删除后可在回收站找回'), findsNothing);
    });

    testWidgets('删除失败提示并刷新对齐真实数据', (tester) async {
      var loads = 0;
      Future<HomeSnapshot> loader() async {
        loads += 1;
        return _snapshot(
          days: <DayGroupDto>[_day(28, row: _detail(id: 28, category: '餐饮'))],
        );
      }

      await _pump(
        tester,
        loader,
        deleteDetail: (id) async => throw StateError('boom'),
      );
      await tester.longPress(find.text('餐饮'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '删除'));
      await tester.pumpAndSettle();

      expect(loads, 2);
      expect(find.text('删除失败'), findsOneWidget);
      expect(find.text('餐饮'), findsOneWidget);
    });
  });

  group('首页 · 图片缩略条', () {
    setUp(resetPhotoPathCacheForTest);
    tearDown(resetPhotoPathCacheForTest);

    testWidgets('有图行显示缩略条，点击打开查看器并带正确初始下标', (tester) async {
      debugSetPhotoPathCacheForTest('C:/tmp/gen-1', generationName: 'gen-1');
      final row = _detail(
        id: 7,
        photoCount: 2,
        imgJson: '{"s":["book_1/a.jpg","book_1/b.jpg"]}',
      );
      await _pump(
        tester,
        () async => _snapshot(days: <DayGroupDto>[_day(28, row: row)]),
      );

      expect(find.byType(PhotoThumbStrip), findsOneWidget);
      await tester.tap(find.byKey(photoThumbKey(1)));
      await tester.pumpAndSettle();

      expect(find.byType(PhotoViewerPage), findsOneWidget);
      expect(find.text('2 / 2'), findsOneWidget);
    });

    testWidgets('无图行不占位', (tester) async {
      await _pump(tester, () async => _snapshot(days: <DayGroupDto>[_day(28)]));

      expect(find.byType(PhotoThumbStrip), findsNothing);
    });
  });

  group('首页 · 明细金额列固定槽（Item 72B）', () {
    setUpAll(loadCachedRoboto);

    DayGroupDto twoRowDay() => DayGroupDto(
      year: 2026,
      month: 11,
      day: 28,
      weekdayIndex: 0,
      expenseCents: 1234,
      incomeCents: 0,
      rows: <DetailDto>[
        _detail(
          id: 1,
          category: 'Food',
          amountCents: 1234,
          account: 'Cash',
          remark: 'Lunch',
        ),
        _detail(
          id: 2,
          category: 'A very long category name for narrow screens',
          amountCents: 1234567,
          account: 'Credit card',
          remark: 'Dinner with a long note',
        ),
      ],
    );

    testWidgets('320dp：日分组明细共用同一 A、右缘对齐且 amountColumnWidth 非空', (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        _host(
          HomePage(
            key: UniqueKey(),
            bookId: 1,
            loadSnapshot: () async =>
                _snapshot(expense: 1234, days: <DayGroupDto>[twoRowDay()]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final rows = tester
          .widgetList<DetailRow>(find.byType(DetailRow))
          .toList();
      expect(rows, hasLength(2));
      for (final row in rows) {
        expect(row.amountColumnWidth, isNotNull);
      }
      final slots = _amountSlots(tester, find.byType(DayGroupCard));
      expect(slots, hasLength(2));
      final a = slots.first.width;
      expect(a, inInclusiveRange(88, 100));
      for (final s in slots) {
        expect(s.width, closeTo(a, 0.001));
        expect(s.rect.right, closeTo(slots.first.rect.right, 0.5));
      }
      // 账户名在副行，不进入金额槽。
      final slot = find.byType(TrailingAmountColumn);
      expect(
        find.descendant(of: slot, matching: find.textContaining('Cash')),
        findsNothing,
      );
      expect(
        find.descendant(of: slot, matching: find.textContaining('Credit card')),
        findsNothing,
      );
      expect(find.textContaining('Lunch'), findsOneWidget);
      expect(
        tester.widget<TrailingAmountColumn>(slot.at(0)).width,
        closeTo(rows.first.amountColumnWidth!, 0.001),
      );
      // 长标题省略不溢出。
      final longTitle = tester.widget<Text>(
        find.text('A very long category name for narrow screens'),
      );
      expect(longTitle.maxLines, 1);
      expect(longTitle.overflow, TextOverflow.ellipsis);
    });

    testWidgets('320dp 2.0x：日分组明细不溢出且金额槽右缘对齐', (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final day = DayGroupDto(
        year: 2026,
        month: 11,
        day: 28,
        weekdayIndex: 0,
        expenseCents: 1234,
        incomeCents: 0,
        rows: <DetailDto>[
          _detail(
            id: 1,
            category: 'A very long category name for narrow screens',
            amountCents: 987654321098,
            account: 'Cash',
            remark: 'Lunch',
          ),
          _detail(
            id: 2,
            category: 'Food',
            amountCents: 1234,
            account: 'Credit card',
            remark: '',
          ),
        ],
      );
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2.0)),
              child: HomePage(
                key: UniqueKey(),
                bookId: 1,
                loadSnapshot: () async =>
                    _snapshot(expense: 1234, days: <DayGroupDto>[day]),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final slots = _amountSlots(tester, find.byType(DayGroupCard));
      expect(slots, hasLength(2));
      expect(slots.first.width, inInclusiveRange(88, 100));
      for (final s in slots) {
        expect(
          s.rect.right,
          closeTo(slots.first.rect.right, 0.5),
          reason: '2.0x 金额槽右缘必须对齐',
        );
      }
    });

    testWidgets('已报销行展示「已报销」标；待报销由 Rust 过滤不会到达首页', (tester) async {
      await _pump(
        tester,
        () async => _snapshot(
          days: <DayGroupDto>[
            _day(28, row: _detail(id: 1, bxState: 2, remark: '已报销打车')),
          ],
        ),
      );
      expect(find.text('已报销'), findsOneWidget);
      expect(find.text('待报销'), findsNothing);
      expect(find.textContaining('已报销打车'), findsOneWidget);
    });
  });
}

/// 模拟外壳切换账本：bookId 变化 → 首页重新加载。
class _SwitchHost extends StatefulWidget {
  const _SwitchHost({super.key, required this.initialBookId});

  final int initialBookId;

  @override
  State<_SwitchHost> createState() => _SwitchHostState();
}

class _SwitchHostState extends State<_SwitchHost> {
  static const Key switchKey = ValueKey<String>('switch-book');

  late int _bookId = widget.initialBookId;
  int loads = 0;

  @override
  Widget build(BuildContext context) => Column(
    children: <Widget>[
      SizedBox(
        height: 48,
        child: TextButton(
          key: switchKey,
          onPressed: () => setState(() => _bookId = 2),
          child: const Text('switch'),
        ),
      ),
      Expanded(
        child: HomePage(
          bookId: _bookId,
          loadSnapshot: () async {
            loads++;
            return _bookId == 1
                ? _snapshot(income: 100000, days: <DayGroupDto>[_day(28)])
                : _snapshot(income: 200000, days: <DayGroupDto>[_day(28)]);
          },
        ),
      ),
    ],
  );
}

/// 模拟普通 Tab/父级重建：bookId 不变，首页 State 与数据都不应重置。
class _RebuildHost extends StatefulWidget {
  const _RebuildHost({super.key});

  @override
  State<_RebuildHost> createState() => _RebuildHostState();
}

class _RebuildHostState extends State<_RebuildHost> {
  static const Key rebuildKey = ValueKey<String>('rebuild');

  int loads = 0;
  int tick = 0;

  @override
  Widget build(BuildContext context) {
    // tick 只影响外层文本，不改变 HomePage 的 bookId。
    return Column(
      children: <Widget>[
        SizedBox(
          height: 48,
          child: TextButton(
            key: rebuildKey,
            onPressed: () => setState(() => tick++),
            child: Text('rebuild $tick'),
          ),
        ),
        Expanded(
          child: HomePage(
            bookId: 1,
            loadSnapshot: () async {
              loads++;
              return _snapshot(income: 100000, days: <DayGroupDto>[_day(28)]);
            },
          ),
        ),
      ],
    );
  }
}
