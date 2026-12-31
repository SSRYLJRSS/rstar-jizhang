// UI-09 回归：预算页 v5.2 布局与账期口径。
//
// 依据 v5 迁移期页面规格与工作包（内部文档已清理）：
// - 剩余 Hero + 总预算 / 已支出 / 日均可用三列；
// - 6dp 进度条带「今天」刻度；超支用风险色与文字；
// - 总预算行不重复出现在分类行列表，已花只取 Rust 单次聚合值；
// - 无预算显示事实与「设置预算」真实动作；
// - 账单月起算日非 1 日时窗口与刻度正确；12 个账单月跨 13 个自然月不漏不重。
//
// 全部使用合成数据，直接注入 BudgetsPageDto，不触达 bridge 与真实账单。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/calendar.dart';
import 'package:rstar_flutter/src/design/components/budget_progress.dart';
import 'package:rstar_flutter/src/design/components/key_pad.dart';
import 'package:rstar_flutter/src/design/components/money_text.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/pages/budget_items_view.dart';
import 'package:rstar_flutter/src/pages/budgets_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';

/// 合成预算行。
BudgetRowDto _row({
  required int id,
  required int kind,
  required int limit,
  required int spent,
  String name = '',
}) => BudgetRowDto(
  id: id,
  month: '2026-03',
  kind: kind,
  limitCents: limit,
  spentCents: spent,
  remainingCents: limit - spent,
  overspent: spent > limit,
  classGroupId: 0,
  classCategoryId: 0,
  name: name,
);

/// 合成预算页（总预算限额默认取 kind=0 行合计）。
BudgetsPageDto _page({
  required List<BudgetRowDto> rows,
  required int monthSpent,
  bool? hasTotal,
}) => BudgetsPageDto(
  month: '2026-03',
  rows: rows,
  totalLimitCents: rows
      .where((row) => row.kind == 0)
      .fold(0, (sum, row) => sum + row.limitCents.toInt()),
  monthSpentCents: monthSpent,
  hasTotalBudget: hasTotal ?? rows.any((row) => row.kind == 0),
  groups: const <CategoryGroupDto>[],
  categories: const <CategoryDto>[],
);

Widget _host(Widget child) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  home: Scaffold(body: child),
);

Future<void> _pumpView(
  WidgetTester tester,
  BudgetsPageDto page, {
  required int startMs,
  required int endMs,
  required DateTime now,
  Size size = const Size(393, 900),
  VoidCallback? onSetBudget,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    _host(
      BudgetsView(
        page: page,
        monthStartMs: startMs,
        monthEndMs: endMs,
        now: now,
        onSetBudget: onSetBudget ?? () {},
        onEditTotal: (_) {},
        onAddCategory: () {},
        onOpenRow: (_) {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final marchStart = DateTime(2026, 3, 1);
  final aprilStart = DateTime(2026, 4, 1);
  final marchStartMs = marchStart.millisecondsSinceEpoch;
  final aprilStartMs = aprilStart.millisecondsSinceEpoch;

  test('预算范围仅三维：旧 scope_json 的成员/商家/标签字段忽略且不再写出', () {
    final scope = BudgetScopeDto.parse(
      '{"groups":[1],"categories":[2],"accounts":[3],'
      '"members":[4],"shops":[5],"tags":[6]}',
    );
    expect(scope.groups, <int>[1]);
    expect(scope.categories, <int>[2]);
    expect(scope.accounts, <int>[3]);
    final encoded = scope.encode();
    expect(encoded, contains('"groups":[1]'));
    expect(encoded, contains('"categories":[2]'));
    expect(encoded, contains('"accounts":[3]'));
    expect(encoded, isNot(contains('members')));
    expect(encoded, isNot(contains('shops')));
    expect(encoded, isNot(contains('tags')));
  });

  group('预算 · Hero 与三列', () {
    testWidgets('剩余 Hero、总预算/已支出/日均可用三列与今天刻度', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[_row(id: 1, kind: 0, limit: 200000, spent: 50000)],
        monthSpent: 50000,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
      );

      expect(find.byKey(budgetsHeroCardKey), findsOneWidget);
      expect(find.text('Budget left'), findsOneWidget);
      // 三列标签
      expect(find.text('Total budget'), findsOneWidget);
      expect(find.text('Spent'), findsOneWidget);
      expect(find.text('Per day'), findsOneWidget);
      // 2,000.00 总预算 / 500.00 已支出 / 1,500.00 剩余（都只在 Hero 内出现一次）
      expect(
        find.descendant(
          of: find.byKey(budgetsHeroCardKey),
          matching: find.text('2,000.00'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(budgetsHeroCardKey),
          matching: find.text('500.00'),
        ),
        findsOneWidget,
      );
      expect(find.text('1,500.00'), findsOneWidget);
      // 日均可用 = 1500.00 / 22 天（3/10 → 4/1）
      expect(find.text('68.18'), findsOneWidget);

      final bar = tester.widget<BudgetProgressBar>(
        find.byType(BudgetProgressBar),
      );
      expect(bar.height, Tokens.progressBarHeight);
      expect(bar.markerLabel, 'Today');
      // 3/1 起 31 天，3/10 为第 9 天结束后的比例 9/31
      expect(bar.markerRatio, closeTo(9 / 31, 1e-6));
    });

    testWidgets('超支使用风险色 + 文字，不只靠颜色', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[
          _row(id: 1, kind: 0, limit: 100000, spent: 120000),
        ],
        monthSpent: 120000,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 20),
      );

      final risk = buildLightTheme().colorScheme.error;
      final overBy = tester.widget<Text>(find.text('Over budget by 200.00'));
      expect(overBy.style?.color, risk);
      // 超支时 Hero 金额本身也用风险色
      final heroAmount = tester.widgetList<Text>(find.text('-200.00'));
      expect(heroAmount, isNotEmpty);
      expect(heroAmount.first.style?.color, risk);
    });
  });

  group('预算 · 不重复计算', () {
    test('总预算行不进入分类行列表', () {
      final page = _page(
        rows: <BudgetRowDto>[
          _row(id: 1, kind: 0, limit: 200000, spent: 50000),
          _row(id: 2, kind: 1, limit: 80000, spent: 30000, name: 'Food'),
          _row(id: 3, kind: 2, limit: 50000, spent: 20000, name: 'Lunch'),
        ],
        monthSpent: 50000,
      );

      final categories = budgetCategoryRows(page);
      expect(categories.map((row) => row.id.toInt()), <int>[2, 3]);
      expect(budgetTotalRow(page)?.id.toInt(), 1);
    });

    testWidgets('Hero 总预算与已花只出现一次，分类行独立展示', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[
          _row(id: 1, kind: 0, limit: 200000, spent: 50000),
          _row(id: 2, kind: 1, limit: 80000, spent: 30000, name: 'Food'),
          _row(id: 3, kind: 2, limit: 50000, spent: 20000, name: 'Lunch'),
        ],
        monthSpent: 50000,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
      );

      // 总预算行不重复出现在分类行列表
      expect(find.byKey(budgetRowKey(1)), findsNothing);
      expect(find.byKey(budgetRowKey(2)), findsOneWidget);
      expect(find.byKey(budgetRowKey(3)), findsOneWidget);
      // 2,000.00（Hero 总预算）只出现一次；不把分类行限额再汇总一次
      expect(
        find.descendant(
          of: find.byKey(budgetsHeroCardKey),
          matching: find.text('2,000.00'),
        ),
        findsOneWidget,
      );
      // 已支出 500.00 取 Rust 单次聚合，只在 Hero 三列出现
      expect(
        find.descendant(
          of: find.byKey(budgetsHeroCardKey),
          matching: find.text('500.00'),
        ),
        findsOneWidget,
      );
    });
  });

  group('预算 · 无预算空态', () {
    testWidgets('显示事实 + 真实「设置预算」动作', (tester) async {
      var taps = 0;
      final page = _page(
        rows: const <BudgetRowDto>[],
        monthSpent: 12345,
        hasTotal: false,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
        onSetBudget: () => taps++,
      );

      expect(find.byKey(budgetsEmptyCardKey), findsOneWidget);
      expect(find.text('No total budget this month'), findsOneWidget);
      expect(find.text('No budgets this month'), findsOneWidget);
      // 事实：本月已支出 123.45
      expect(find.text('123.45'), findsOneWidget);

      await tester.tap(find.byKey(budgetsSetBudgetKey));
      await tester.pumpAndSettle();
      expect(taps, 1);
    });
  });

  group('预算 · 账期窗口', () {
    test('月起算日 15 日：窗口为 [15 日, 次月 15 日)', () {
      final window = CalendarWindows.billingMonthAt(
        DateTime(2026, 3, 20).millisecondsSinceEpoch,
        15,
      );
      expect(window.startMs, DateTime(2026, 3, 15).millisecondsSinceEpoch);
      expect(window.endMs, DateTime(2026, 4, 15).millisecondsSinceEpoch);
    });

    test('非 1 日起点时「今天」刻度与剩余天数按显式窗口计算', () {
      final window = CalendarWindows.billingMonthAt(
        DateTime(2026, 3, 20).millisecondsSinceEpoch,
        15,
      );
      final progress = budgetWindowProgress(
        startMs: window.startMs,
        endMs: window.endMs,
        now: DateTime(2026, 3, 30),
      );
      // 3/15..4/15 共 31 天；3/30 → 4/15 还有 16 天
      expect(progress.totalDays, 31);
      expect(progress.daysLeft, 16);
      // 3/15 到 3/30 00:00 = 15 天 / 31 天
      expect(progress.todayRatio, closeTo(15 / 31, 1e-6));
    });

    test('12 个账单月可能跨 13 个自然月，窗口连续且不重复', () {
      final current = CalendarWindows.billingMonthAt(
        DateTime(2026, 3, 20).millisecondsSinceEpoch,
        15,
      );
      final windows = CalendarWindows.lastBillingMonths(current, 12, 15);
      expect(windows.length, 12);
      // 首尾：2025-04-15 .. 2026-04-15，共 13 个自然月
      expect(
        windows.first.startMs,
        DateTime(2025, 4, 15).millisecondsSinceEpoch,
      );
      expect(windows.last.endMs, DateTime(2026, 4, 15).millisecondsSinceEpoch);
      // 相邻窗口首尾相接（[start, end)），不漏不重
      for (var i = 1; i < windows.length; i++) {
        expect(windows[i].startMs, windows[i - 1].endMs);
      }
      final firstStart = DateTime.fromMillisecondsSinceEpoch(
        windows.first.startMs,
      );
      final lastEnd = DateTime.fromMillisecondsSinceEpoch(windows.last.endMs);
      // 12 个窗口确实触及 13 个自然月（2025-04 到 2026-04，两端都计）
      final civilMonths =
          (lastEnd.year - firstStart.year) * 12 +
          lastEnd.month -
          firstStart.month +
          1;
      expect(firstStart.month, 4);
      expect(lastEnd.month, 4);
      expect(civilMonths, 13);
    });
  });

  group('预算 · 页面加载', () {
    testWidgets('注入快照加载器后渲染真实 Hero（展示层与 bridge 分离）', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[_row(id: 1, kind: 0, limit: 200000, spent: 50000)],
        monthSpent: 50000,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          locale: const Locale('en'),
          home: BudgetsPage(
            loadSnapshot: () async => BudgetsSnapshot(
              page: page,
              info: const AppInfo(
                bookId: 1,
                bookName: 'Synthetic',
                currencyId: 0,
                monthStart: 1,
                displayCurrencyCode: 'CNY',
                displayCurrencySymbol: '¥',
                displayCurrencyDecimals: 2,
                currencyAudit: 0,
                legacyAuditReadOnly: false,
                pendingMigration: false,
              ),
              monthStartMs: marchStartMs,
              monthEndMs: aprilStartMs,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(budgetsHeroCardKey), findsOneWidget);
      expect(find.text('2026-03'), findsOneWidget);
      // 总预算三列来自注入快照
      expect(find.text('2,000.00'), findsOneWidget);
    });
  });

  group('预算 · 窄屏', () {
    testWidgets('320dp 下长名称与大额金额不横向溢出', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[
          _row(id: 1, kind: 0, limit: 999999999, spent: 123456789),
          _row(
            id: 2,
            kind: 1,
            limit: 888888888,
            spent: 777777777,
            name: 'A very long category budget name for narrow screens',
          ),
        ],
        monthSpent: 123456789,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
        size: const Size(320, 800),
      );
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('周期预算金额输入框不带币种后缀单位', (tester) async {
    await tester.pumpWidget(
      _host(
        Builder(
          builder: (BuildContext context) => Center(
            child: TextButton(
              onPressed: () => showBudgetItemForm(
                context,
                bookId: 1,
                groups: const <BudgetGroupDto>[],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final fields = tester.widgetList<TextField>(find.byType(TextField));
    expect(fields, isNotEmpty);
    for (final field in fields) {
      expect(field.decoration?.suffixText, isNull);
      expect(field.decoration?.suffix, isNull);
    }
  });

  testWidgets('分类预算超支的剩余金额使用主题错误色', (tester) async {
    final page = _page(
      rows: <BudgetRowDto>[
        _row(id: 1, kind: 0, limit: 100000, spent: 0),
        _row(id: 2, kind: 1, limit: 100000, spent: 120000, name: 'Food'),
      ],
      monthSpent: 120000,
    );
    await _pumpView(
      tester,
      page,
      startMs: marchStartMs,
      endMs: aprilStartMs,
      now: DateTime(2026, 3, 20),
    );
    final risk = buildLightTheme().colorScheme.error;
    final money = tester
        .widgetList<MoneyText>(
          find.descendant(
            of: find.byKey(budgetRowKey(2)),
            matching: find.byType(MoneyText),
          ),
        )
        .toList();
    expect(money, isNotEmpty);
    expect(money.any((m) => m.color == risk), isTrue);
  });

  testWidgets('预算表单新建/编辑首帧不弹键盘，点限额行展开', (tester) async {
    tester.view.physicalSize = const Size(393, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final edit in <BudgetRowDto?>[
      null,
      _row(id: 5, kind: 1, limit: 100000, spent: 0, name: 'Food'),
    ]) {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (BuildContext context) => TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                builder: (_) => buildBudgetFormSheetForTest(
                  edit: edit,
                  monthStartMs: marchStartMs,
                  monthText: '2026-03',
                  groups: const <CategoryGroupDto>[],
                  categories: const <CategoryDto>[],
                ),
              ),
              child: const Text('open-budget-form'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-budget-form'));
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsNothing);

      await tester.tap(find.text('Limit').last);
      await tester.pumpAndSettle();
      expect(find.byType(KeyPad), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  group('预算 · 右侧贴右对齐', () {
    testWidgets('总预算剩余天数与分类剩余金额均贴右缘', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[
          _row(id: 1, kind: 0, limit: 100000, spent: 20000),
          _row(id: 2, kind: 1, limit: 100000, spent: 30000, name: 'Food'),
        ],
        monthSpent: 30000,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
      );

      final heroRect = tester.getRect(find.byKey(budgetsHeroCardKey));
      final daysLeft = find.textContaining('days left');
      expect(daysLeft, findsOneWidget);
      expect(
        tester.getRect(daysLeft).right,
        closeTo(heroRect.right - Tokens.s16, 1),
      );

      final rowFinder = find.byKey(budgetRowKey(2));
      final rowRect = tester.getRect(rowFinder);
      final remainingLabel = find.descendant(
        of: rowFinder,
        matching: find.text('Remaining'),
      );
      expect(remainingLabel, findsOneWidget);
      expect(
        tester.getRect(remainingLabel).right,
        closeTo(rowRect.right - Tokens.s16, 1),
      );
      final remainingMoney = find
          .descendant(of: rowFinder, matching: find.byType(MoneyText))
          .first;
      expect(
        tester.getRect(remainingMoney).right,
        closeTo(rowRect.right - Tokens.s16, 1),
      );
    });

    testWidgets('无分类预算时「去添加」贴右，320dp 2.0x 不溢出', (tester) async {
      final page = _page(
        rows: <BudgetRowDto>[_row(id: 1, kind: 0, limit: 100000, spent: 0)],
        monthSpent: 0,
      );
      await _pumpView(
        tester,
        page,
        startMs: marchStartMs,
        endMs: aprilStartMs,
        now: DateTime(2026, 3, 10),
      );
      final addLabel = find.text('Add category budget');
      final chevron = find.byIcon(Icons.chevron_right);
      expect(addLabel, findsOneWidget);
      expect(chevron, findsOneWidget);
      expect(
        tester.getRect(addLabel).right,
        closeTo(tester.getRect(chevron).left - Tokens.s4, 1),
      );

      tester.view.physicalSize = const Size(320, 800);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          locale: const Locale('en'),
          builder: (BuildContext context, Widget? child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2.0)),
            child: child!,
          ),
          home: Scaffold(
            body: BudgetsView(
              page: page,
              monthStartMs: marchStartMs,
              monthEndMs: aprilStartMs,
              now: DateTime(2026, 3, 10),
              onSetBudget: () {},
              onEditTotal: (_) {},
              onAddCategory: () {},
              onOpenRow: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
