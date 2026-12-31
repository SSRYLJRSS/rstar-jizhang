// 首页设置页：偏好清洗与即时保存。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
import 'package:rstar_flutter/src/home_quick.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/home_settings_page.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

void main() {
  test('偏好清洗：未知区块丢弃、缺失补齐、天数夹紧、快捷入口去重', () {
    final prefs = normalizeHomePrefs(
      const HomePrefs(
        recentDays: 99,
        cardOrder: <String>['quick', 'unknown', 'quick'],
        quickEntries: <String>['/books', '/books', '/nope'],
      ),
    );
    expect(prefs.recentDays, 5);
    expect(prefs.cardOrder, <String>['quick', 'recent', 'budget']);
    expect(prefs.quickEntries, <String>['/books']);
  });

  test('偏好清洗：空快捷入口保持为空（用户主动全部隐藏）', () {
    final prefs = normalizeHomePrefs(const HomePrefs(quickEntries: <String>[]));
    expect(prefs.quickEntries, isEmpty);
  });

  test('偏好清洗：旧首页快捷入口中的标签与商家/成员管理被静默丢弃', () {
    expect(kHomeQuickRoutes, isNot(contains('/tags-shops')));
    expect(kHomeQuickRoutes, isNot(contains('/members')));
    final prefs = normalizeHomePrefs(
      const HomePrefs(
        quickEntries: <String>['/tags-shops', '/members', '/list', '/charts'],
      ),
    );
    expect(prefs.quickEntries, <String>['/list', '/charts']);
  });

  test('默认快捷入口精确 5 项（B07 去重图表/账户，设置留抽屉）；候选池每个路由都有短标签和专属图标', () {
    expect(kHomeDefaultQuickEntries, <String>[
      '/list',
      '/calendar',
      '/budgets',
      '/categories',
      '/auto-bookkeeping',
    ]);
    const s = RstarStringsZh();
    for (final route in kHomeQuickRoutes) {
      expect(homeQuickLabel(s, route), isNot(route), reason: route);
      expect(homeQuickIcon(route), isNot(Icons.apps), reason: route);
    }
  });

  testWidgets('设置页开关与天数即时写回', (tester) async {
    HomePrefs? saved;
    await tester.pumpWidget(
      _app(
        HomeSettingsPage(
          load: () async => const HomePrefs(),
          save: (value) async => saved = value,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('首页设置'), findsOneWidget);
    expect(find.text(const RstarStringsZh().homeSettingsHint), findsNothing);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(saved?.showBudget, isFalse);

    // 第一个「增加」按钮属于最近记录天数（+1）。
    await tester.tap(find.byTooltip('增加').first);
    await tester.pumpAndSettle();
    expect(saved?.recentDays, 4);
  });
}
