// RP-34：release 不保留假入口。
//
// - 设置页在 showUnfinished=false（release 门控）下只保留真实入口，
//   不出现 PlaceholderPage /「后续版本接入」文案；
// - 关于页版本来自注入的 PackageManager 结果，且该结果与 pubspec.yaml
//   版本声明一致（原生侧读取同一 PackageManager 值）。

import 'dart:io';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/pages/placeholder_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';

import 'support/network_gate_test_support.dart';

Widget _app(Widget home) => MaterialApp(locale: const Locale('en'), home: home);

({String name, int code}) _pubspecVersion() {
  final text = File('pubspec.yaml').readAsStringSync();
  final match = RegExp(
    r'^version:\s*([0-9]+(?:\.[0-9]+)+)\+([0-9]+)',
    multiLine: true,
  ).firstMatch(text);
  expect(match, isNotNull, reason: 'pubspec.yaml 必须有 name+build 版本');
  return (name: match!.group(1)!, code: int.parse(match.group(2)!));
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  testWidgets('release 设置页不含占位入口，关于页为真实页面', (tester) async {
    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: false)));
    expect(find.text('Books'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Theme & display'), 120);
    expect(find.text('Theme & display'), findsOneWidget);
    // ADR-0081：标签与商家已退场；成员管理入口恢复（仅服务借贷对方）。
    expect(find.text('Tags & merchants'), findsNothing);
    expect(find.text('Manage members'), findsOneWidget);
    // 入口变多后通知与提醒可能不在首屏，滚动到可见再断言（每日提醒已合并进来）。
    await tester.scrollUntilVisible(find.text('Notifications'), 120);
    expect(find.text('Notifications'), findsOneWidget);
    // 关于入口在列表末尾：先滚到底再断言/点击。
    await tester.scrollUntilVisible(find.text('About'), 120);
    expect(find.text('About'), findsOneWidget);
    // 未实装入口全部隐藏
    expect(find.text('Entry settings'), findsNothing);
    expect(find.text('Chart settings'), findsNothing);
    expect(find.byType(PlaceholderPage), findsNothing);
    expect(find.textContaining('coming in a later release'), findsNothing);

    // 关于入口到达真实页面
    await tester.tap(find.text('About'));
    await tester.pumpAndSettle();
    expect(find.byType(AboutPage), findsOneWidget);
  });

  testWidgets('debug 门控仍可看到占位入口（不误伤开发）', (tester) async {
    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: true)));
    await tester.scrollUntilVisible(find.text('App lock'), 200);
    expect(find.text('App lock'), findsOneWidget);
  });

  testWidgets('关于页展示 PackageManager 版本且与 pubspec 一致', (tester) async {
    final version = _pubspecVersion();
    await tester.pumpWidget(
      _app(
        AboutPage(
          loadVersion: () async => AppVersion(
            versionName: version.name,
            versionCode: version.code,
            packageName: 'com.cxincx.rstar_flutter',
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(
      find.text('Version ${version.name} (${version.code})'),
      findsOneWidget,
    );
    expect(find.text(version.name), findsOneWidget);
    expect(find.text('${version.code}'), findsOneWidget);
    expect(find.text('com.cxincx.rstar_flutter'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Privacy & data'), 120);
    expect(find.text('Privacy & data'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.textContaining('stays in this app'),
      120,
    );
    expect(find.textContaining('stays in this app'), findsOneWidget);
  });

  testWidgets('关于页读取失败显示版本不可用', (tester) async {
    await tester.pumpWidget(_app(AboutPage(loadVersion: () async => null)));
    await tester.pump();
    await tester.pump();
    expect(find.text('Version unavailable'), findsOneWidget);
    expect(find.text('—'), findsNWidgets(3));
  });

  testWidgets('release 设置页有联网控制入口；关于页外链在总开关翻关后不调原生并给专属提示', (tester) async {
    const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var nativeOpenCalls = 0;
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method == 'openUrl') nativeOpenCalls++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: false)));
    await tester.scrollUntilVisible(find.text('Network controls'), 120);
    expect(find.text('Network controls'), findsOneWidget);
    expect(
      find.text('Manage network features, including holiday data'),
      findsOneWidget,
    );

    await tester.pumpWidget(
      _app(
        AboutPage(
          loadVersion: () async => null,
          checkUpdate: ({required bool manual}) async => const UpdateAvailable(
            version: '1.2.0',
            tag: 'v1.2.0',
            sizeBytes: 1024,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Check for updates'));
    await tester.pumpAndSettle();
    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open download page'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        "Network master switch is off, so the link wasn't opened. "
        'Turn it on in Settings → Network controls.',
      ),
      findsOneWidget,
    );
    expect(find.text('Cannot open the browser'), findsNothing);
    expect(nativeOpenCalls, 0);
  });
}
