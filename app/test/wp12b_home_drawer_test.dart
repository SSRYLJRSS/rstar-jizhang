// WP-12b 回归：抽屉 /receivable 放开、首页空月「全部明细」、B07 迁移策略与一次性提示、
// 首页回收站 6 页签总计数（8 内部 tab 求和）、首页快捷满 5/5 置灰/上限提示、统一「今日」导航。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/pages/home_page.dart';
import 'package:rstar_flutter/src/pages/home_settings_page.dart';
import 'package:rstar_flutter/src/rust/api.dart';
import 'package:rstar_flutter/src/shell/app_shell.dart';

RecycleRowDto _r(int tab, int id) => RecycleRowDto(
  tab: tab,
  id: id,
  title: 'item-$tab-$id',
  amountText: '',
  timeMs: 0,
  detailType: 0,
  remark: '',
  kind: 0,
  monthStart: 1,
  period: 0,
  isPause: false,
  imported: false,
);

HomeSnapshot _emptySnapshot({
  int recycleCount = 0,
  bool showQuickMigratedHint = false,
}) => HomeSnapshot(
  summary: HomeSummary(
    todayExpenseCents: 0,
    todayIncomeCents: 0,
    monthExpenseCents: 0,
    monthIncomeCents: 0,
    monthTransferCents: 0,
    monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
  ),
  month: MonthDetailDto(
    year: 2026,
    month: 11,
    monthStartMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
    monthEndMs: DateTime(2026, 12, 1).millisecondsSinceEpoch,
    expenseCents: 0,
    incomeCents: 0,
    transferCents: 0,
    days: const <DayGroupDto>[],
  ),
  budgets: const BudgetsPageDto(
    month: '2026-11',
    rows: <BudgetRowDto>[],
    totalLimitCents: 0,
    monthSpentCents: 0,
    hasTotalBudget: false,
    groups: <CategoryGroupDto>[],
    categories: <CategoryDto>[],
  ),
  recycleCount: recycleCount,
  showQuickMigratedHint: showQuickMigratedHint,
);

Widget _host(Widget child, {Map<String, WidgetBuilder>? routes}) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  routes: routes ?? const <String, WidgetBuilder>{},
  home: Scaffold(body: child),
);

void main() {
  test('B07 迁移判定覆盖老库缺键、旧默认、自定义/空串哨兵、新装、待关闭与已完成', () {
    // 1. 老库缺键 -> 迁移并提示
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: null,
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.migrateAndHint,
    );
    // 2. 旧默认（逗号分隔 & JSON 数组）-> 迁移并提示
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '/list,/charts,/accounts,/categories,/settings',
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.migrateAndHint,
    );
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries:
            '["/list","/charts","/accounts","/categories","/settings"]',
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.migrateAndHint,
    );
    // 3. 用户自定义（含显式空数组与空串哨兵）-> 不动
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '["/list","/books"]',
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.none,
    );
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '[]',
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.none,
    );
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '',
        isLegacyDb: true,
        migratedState: '',
      ),
      HomeQuickMigrationAction.none,
    );
    // 4. 全新安装 -> 静默标记完成且不弹提示
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: null,
        isLegacyDb: false,
        migratedState: '',
      ),
      HomeQuickMigrationAction.freshInstallSilent,
    );
    // 5. 已切换待关闭 -> 保留提示；已关闭 -> 不再提示
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '["/list","/calendar","/budgets","/categories","/auto-bookkeeping"]',
        isLegacyDb: true,
        migratedState: 'pending',
      ),
      HomeQuickMigrationAction.keepHintPending,
    );
    expect(
      evaluateHomeQuickMigrationV2(
        rawQuickEntries: '/list,/charts,/accounts,/categories,/settings',
        isLegacyDb: true,
        migratedState: '1',
      ),
      HomeQuickMigrationAction.none,
    );
  });

  test('回收站总计数等于全 6 个 UI 页签（8 个内部 tab）之和', () {
    final recycle = RecycleDto(
      details: <RecycleRowDto>[_r(0, 1), _r(0, 2)],
      accounts: <RecycleRowDto>[_r(1, 1)],
      groups: <RecycleRowDto>[_r(2, 1)],
      categories: <RecycleRowDto>[_r(3, 1), _r(3, 2), _r(3, 3)],
      books: <RecycleRowDto>[_r(4, 1)],
      budgetGroups: <RecycleRowDto>[_r(5, 1)],
      budgets: <RecycleRowDto>[_r(6, 1), _r(6, 2)],
      cycles: <RecycleRowDto>[_r(7, 1)],
    );
    expect(recycleTotalCount(recycle), 12);
  });

  testWidgets('抽屉放开 /receivable（不依赖 showUnfinished）', (tester) async {
    final pushed = <String>[];
    await tester.pumpWidget(
      _host(
        SizedBox(
          width: 320,
          child: AppDrawer(onSelected: pushed.add, showUnfinished: false),
        ),
      ),
    );
    await tester.tap(find.text('应收应付'));
    await tester.pumpAndSettle();
    expect(pushed, <String>['/receivable']);
  });

  testWidgets('首页空月保留「全部明细」入口；点击今日卡统一跳转 /list', (tester) async {
    final visited = <String>[];
    await tester.pumpWidget(
      _host(
        HomePage(bookId: 1, loadSnapshot: () async => _emptySnapshot()),
        routes: <String, WidgetBuilder>{
          '/list': (_) {
            visited.add('/list');
            return const Scaffold(body: Text('LIST'));
          },
          '/calendar': (_) {
            visited.add('/calendar');
            return const Scaffold(body: Text('CALENDAR'));
          },
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(homeAllDetailsKey), findsOneWidget);
    // 点今日卡 -> 统一跳 /list
    await tester.tap(find.byIcon(Icons.calendar_month_outlined).first);
    await tester.pumpAndSettle();
    expect(visited, <String>['/list']);
  });

  testWidgets('首页 B07 迁移提示卡可关闭并触发持久化', (tester) async {
    var dismissed = 0;
    await tester.pumpWidget(
      _host(
        HomePage(
          bookId: 1,
          loadSnapshot: () async =>
              _emptySnapshot(recycleCount: 5, showQuickMigratedHint: true),
          dismissQuickMigratedHint: () async => dismissed++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final card = find.byKey(homeQuickMigratedHintKey);
    expect(card, findsOneWidget);
    expect(find.textContaining('回收站有 5 项'), findsOneWidget);

    await tester.tap(
      find.descendant(of: card, matching: find.byIcon(Icons.close)),
    );
    await tester.pumpAndSettle();

    expect(dismissed, 1);
    expect(find.byKey(homeQuickMigratedHintKey), findsNothing);
  });

  testWidgets('首页设置满 5/5 快捷入口置灰并点击弹上限提示', (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      _host(
        HomeSettingsPage(
          load: () async => const HomePrefs(),
          save: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('最多显示 5 个快捷入口'), findsOneWidget);
    final chipFinder = find.byKey(
      const ValueKey<String>('home-quick-chip-/books'),
    );
    await tester.tap(chipFinder);
    await tester.pumpAndSettle();

    expect(find.text('已达 5 个上限，请先移除一个快捷入口'), findsOneWidget);
  });
}
