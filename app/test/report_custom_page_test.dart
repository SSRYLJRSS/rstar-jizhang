// UI-07 页面测试：自定义报表开关读写、失败回滚、加载失败重试。
//
// 用内存 source 注入，避免依赖 Rust bridge（宿主单测无法加载 .so）。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/pages/charts/report_preferences.dart';
import 'package:rstar_flutter/src/pages/report_custom_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';

/// 内存偏好源：可注入读取/写入失败。
class _FakeSource implements ReportPreferencesSource {
  _FakeSource(this.prefs);

  ReportPreferences prefs;
  bool failLoad = false;
  bool failSave = false;
  int saveCalls = 0;

  @override
  Future<ReportPreferences> load() async {
    if (failLoad) throw StateError('load failed');
    return prefs;
  }

  @override
  Future<void> save(ReportPreferences next) async {
    saveCalls++;
    if (failSave) throw StateError('save failed');
    prefs = next;
  }
}

Widget _app(Widget home, {ReportPreferencesSource? customSource}) =>
    MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(),
      home: home,
      routes: <String, WidgetBuilder>{
        // 设置页用 pushNamed 进入，这里注入内存 source，避免触发 Rust 调用。
        '/report-custom': (_) => ReportCustomPage(
          source: customSource ?? _FakeSource(const ReportPreferences()),
        ),
      },
    );

void main() {
  testWidgets('设置页含自定义报表入口并进入真实页面', (tester) async {
    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: false)));
    expect(find.text('自定义报表'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('自定义报表'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('自定义报表'));
    await tester.pumpAndSettle();
    expect(find.byType(ReportCustomPage), findsOneWidget);
  });

  testWidgets('自定义报表页读取偏好并渲染 7 个卡片开关', (tester) async {
    final source = _FakeSource(const ReportPreferences(budgetVisible: false));
    await tester.pumpWidget(_app(ReportCustomPage(source: source)));
    await tester.pumpAndSettle();

    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches.length, 7);
    // 第 2 个开关 = 本月预算，注入为关闭
    expect(switches[1].value, isFalse);
    expect(switches[0].value, isTrue);
  });

  testWidgets('切换开关写入 source 并保持新状态', (tester) async {
    final source = _FakeSource(const ReportPreferences());
    await tester.pumpWidget(_app(ReportCustomPage(source: source)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();

    expect(source.saveCalls, 1);
    expect(source.prefs.summaryVisible, isFalse);
    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches[0].value, isFalse);
  });

  testWidgets('写入失败恢复原状态并在页面内提示', (tester) async {
    final source = _FakeSource(const ReportPreferences())..failSave = true;
    await tester.pumpWidget(_app(ReportCustomPage(source: source)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();

    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches[0].value, isTrue, reason: '失败后必须恢复原值');
    expect(find.text('保存失败，已恢复原设置'), findsOneWidget);
  });

  testWidgets('加载失败显示重试，重试成功后恢复表单', (tester) async {
    final source = _FakeSource(const ReportPreferences())..failLoad = true;
    await tester.pumpWidget(_app(ReportCustomPage(source: source)));
    await tester.pumpAndSettle();
    expect(find.text('重试'), findsOneWidget);

    source.failLoad = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.byType(Switch), findsNWidgets(7));
  });
}
