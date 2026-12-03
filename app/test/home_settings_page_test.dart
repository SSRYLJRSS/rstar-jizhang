// 首页设置页：偏好清洗与即时保存。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/home_prefs.dart';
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
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(saved?.showBudget, isFalse);

    // 第一个「上移」按钮属于最近记录天数（+1）。
    await tester.tap(find.byTooltip('上移').first);
    await tester.pumpAndSettle();
    expect(saved?.recentDays, 4);
  });
}
