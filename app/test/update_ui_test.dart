// 更新检查 UI 回归：关于页四态与「去下载」、设置页关于入口副标题。
// 全部注入合成检查结果与 opener，不联网、不依赖真实全局状态。

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/update/update_checker.dart';

import 'support/network_gate_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  theme: buildLightTheme(),
  locale: const Locale('en'),
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  home: home,
);

const AppVersion _version = AppVersion(
  versionName: '1.1.0',
  versionCode: 4,
  packageName: 'com.example.rstar',
);

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpAbout(
  WidgetTester tester, {
  required Future<UpdateResult?> Function({required bool manual}) check,
  Future<PlatformActionResult> Function(String url)? opener,
  Future<void> Function(String version)? skipper,
  ValueListenable<UpdateResult?>? source,
  ValueListenable<bool>? autoCheck,
  Future<void> Function(bool enabled)? onAutoCheckChanged,
}) async {
  _tallSurface(tester);
  await tester.pumpWidget(
    _app(
      AboutPage(
        loadVersion: () async => _version,
        checkUpdate: check,
        openUrl: opener,
        onSkipVersion: skipper,
        updateResult: source ?? ValueNotifier<UpdateResult?>(null),
        autoCheck: autoCheck ?? ValueNotifier<bool>(true),
        onAutoCheckChanged: onAutoCheckChanged,
      ),
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() {
    useNetworkGateForTest();
  });

  group('关于页更新检查', () {
    testWidgets('初始态显示检查入口而不是结果', (tester) async {
      await _pumpAbout(tester, check: ({required bool manual}) async => null);

      expect(find.text('Check for updates'), findsOneWidget);
      expect(find.text('Look up the latest version on GitHub'), findsOneWidget);
    });

    testWidgets('有新版本：弹窗展示版本/大小/说明，去下载调用常量 URL', (tester) async {
      final opened = <String>[];
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpdateAvailable(
          version: '1.2.0',
          tag: 'v1.2.0',
          sizeBytes: 1048576,
          notes: '- Fixed a crash',
        ),
        opener: (String url) async {
          opened.add(url);
          return PlatformActionResult.ok;
        },
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();

      expect(find.text('New version available'), findsOneWidget);
      expect(find.text('Version v1.2.0'), findsOneWidget);
      expect(find.text('Package size: 1.0 MB'), findsOneWidget);
      expect(find.text('Fixed a crash'), findsOneWidget);

      await tester.tap(find.text('Open download page'));
      await tester.pumpAndSettle();

      expect(opened, <String>[kReleasePageUrl]);
      expect(find.text('New version available'), findsNothing);
      // 行副标题同步为新版本。
      expect(find.text('New version v1.2.0'), findsOneWidget);
    });

    testWidgets('资产缺失时按钮降级为查看 Release 页', (tester) async {
      final opened = <String>[];
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async =>
            const UpdateAvailable(version: '1.2.0', tag: 'v1.2.0'),
        opener: (String url) async {
          opened.add(url);
          return PlatformActionResult.ok;
        },
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();
      expect(find.text('View release page'), findsOneWidget);

      await tester.tap(find.text('View release page'));
      await tester.pumpAndSettle();
      expect(opened, <String>[kReleasePageUrl]);
    });

    testWidgets('浏览器打不开时弹独立弹窗，可复制链接', (tester) async {
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (
            MethodCall call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copied.add(
                ((call.arguments as Map<Object?, Object?>)['text'] ?? '')
                    as String,
              );
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpdateAvailable(
          version: '1.2.0',
          tag: 'v1.2.0',
          sizeBytes: 1024,
        ),
        opener: (String url) async => PlatformActionResult.failed,
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open download page'));
      await tester.pumpAndSettle();

      // 结果弹窗关闭，独立的失败弹窗展示链接并给出复制入口。
      expect(find.text('New version available'), findsNothing);
      expect(find.text('Cannot open the browser'), findsOneWidget);
      expect(
        find.text('Could not open the browser. Copy this link:'),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (Widget widget) =>
              widget is SelectableText && widget.data == kReleasePageUrl,
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Copy link'));
      await tester.pumpAndSettle();
      expect(copied, <String>[kReleasePageUrl]);
      expect(find.text('Link copied'), findsOneWidget);
    });

    testWidgets('默认 opener：平台通道失败也弹可复制链接', (tester) async {
      // 不注入 opener，走 UpdateFlow 的默认实现；平台通道返回失败。
      const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (MethodCall call) async => call.method == 'openUrl' ? false : null,
          );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpdateAvailable(
          version: '1.2.0',
          tag: 'v1.2.0',
          sizeBytes: 1024,
        ),
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open download page'));
      await tester.pumpAndSettle();

      expect(find.text('Cannot open the browser'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (Widget widget) =>
              widget is SelectableText && widget.data == kReleasePageUrl,
        ),
        findsOneWidget,
      );
    });

    testWidgets('已是最新：给一句话', (tester) async {
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpToDate(),
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pump();
      await tester.pump();

      expect(find.text('You are on the latest version'), findsWidgets);
    });

    testWidgets('无法确定：原因弹窗可进 Release 页', (tester) async {
      final opened = <String>[];
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async =>
            const UpdateUnknown(UpdateUnknownReason.rateLimited),
        opener: (String url) async {
          opened.add(url);
          return PlatformActionResult.ok;
        },
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();

      expect(find.text('Cannot determine the latest version'), findsOneWidget);
      expect(find.text('Too many requests'), findsOneWidget);

      await tester.tap(find.text('View release page'));
      await tester.pumpAndSettle();
      expect(opened, <String>[kReleasePageUrl]);
    });

    testWidgets('弹窗三按钮与「不会自动安装」正文（英文）', (tester) async {
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpdateAvailable(
          version: '1.2.0',
          tag: 'v1.2.0',
          sizeBytes: 1024,
        ),
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pumpAndSettle();

      expect(find.text('Ignore this version'), findsOneWidget);
      expect(find.text('Remind me later'), findsOneWidget);
      expect(find.text('Open download page'), findsOneWidget);
      expect(
        find.text(
          'Updates are never installed automatically; '
          'you can keep using the app as is.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('已忽略版本：手动检查显示被忽略的版本号而不是「已是最新」', (tester) async {
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async =>
            const UpToDate(skippedVersion: '1.2.0'),
      );

      await tester.tap(find.text('Check for updates'));
      await tester.pump();
      await tester.pump();

      expect(find.text('Ignored v1.2.0'), findsWidgets);
      expect(find.text('You are on the latest version'), findsNothing);
    });

    testWidgets('自动检查开关展示当前值并可切换', (tester) async {
      final enabled = ValueNotifier<bool>(true);
      addTearDown(enabled.dispose);
      final changes = <bool>[];
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => null,
        autoCheck: enabled,
        onAutoCheckChanged: (bool value) async {
          changes.add(value);
          enabled.value = value;
        },
      );

      expect(find.text('Automatically check for updates'), findsOneWidget);
      expect(
        find.text('Checks at 09:00 and 16:00; only while the app is open'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Automatic checks run only while the app is open '
          '(checkpoints at 09:00 and 16:00); a missed check runs the next '
          'time you open the app.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(changes, <bool>[false]);
      expect(enabled.value, isFalse);
    });

    testWidgets('外链三分支：总开关关闭给专属提示，不弹可复制链接失败框', (tester) async {
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async => const UpdateAvailable(
          version: '1.2.0',
          tag: 'v1.2.0',
          sizeBytes: 1024,
        ),
        opener: (String url) async => PlatformActionResult.networkDisabled,
      );

      await tester.tap(find.text('Check for updates'));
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
    });

    testWidgets('总开关关闭：检查更新禁用并就地说明；自动检查开关保留原值只禁用；去联网控制进入真实页面', (tester) async {
      NetworkGate.instance.overrideForTest(enabled: false);
      var checks = 0;
      final changes = <bool>[];
      final auto = ValueNotifier<bool>(true);
      addTearDown(auto.dispose);
      final source = ValueNotifier<UpdateResult?>(
        const UpdateUnknown(UpdateUnknownReason.network),
      );
      addTearDown(source.dispose);
      await _pumpAbout(
        tester,
        check: ({required bool manual}) async {
          checks++;
          return null;
        },
        source: source,
        autoCheck: auto,
        onAutoCheckChanged: (bool value) async => changes.add(value),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          "Network master switch is off, so updates weren't checked. "
          'Turn it on in Settings → Network controls.',
        ),
        findsOneWidget,
      );
      expect(find.text('Last check: Network unavailable'), findsNothing);

      await tester.tap(find.byKey(aboutCheckUpdateKey), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(checks, 0);
      expect(find.text('New version available'), findsNothing);

      final autoSwitch = tester.widget<SwitchListTile>(
        find.byKey(aboutAutoCheckSwitchKey),
      );
      expect(autoSwitch.value, isTrue, reason: '保持配置原值，不显示成已关');
      expect(autoSwitch.onChanged, isNull);
      await tester.tap(
        find.byKey(aboutAutoCheckSwitchKey),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      expect(changes, isEmpty);
      expect(auto.value, isTrue);

      await tester.tap(find.byKey(aboutNetworkControlGoKey));
      await tester.pumpAndSettle();
      expect(find.byType(NetworkControlPage), findsOneWidget);

      // 返回关于页，外部重开总开关：按钮与开关即时恢复可用。
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      NetworkGate.instance.overrideForTest(enabled: true);
      await tester.pumpAndSettle();
      expect(find.byKey(aboutNetworkControlGoKey), findsNothing);
      expect(
        tester
            .widget<SwitchListTile>(find.byKey(aboutAutoCheckSwitchKey))
            .onChanged,
        isNotNull,
      );
      expect(find.text('Last check: Network unavailable'), findsOneWidget);
    });
  });

  group('设置页关于入口副标题', () {
    testWidgets('有新版本时显示版本号', (tester) async {
      _tallSurface(tester);
      final source = ValueNotifier<UpdateResult?>(
        const UpdateAvailable(version: '1.2.0', tag: 'v1.2.0'),
      );
      addTearDown(source.dispose);
      await tester.pumpWidget(
        _app(SettingsPage(showUnfinished: false, updateResult: source)),
      );

      expect(find.text('New version v1.2.0'), findsOneWidget);
    });

    testWidgets('无法确定时显示上次检查原因', (tester) async {
      _tallSurface(tester);
      final source = ValueNotifier<UpdateResult?>(
        const UpdateUnknown(UpdateUnknownReason.network),
      );
      addTearDown(source.dispose);
      await tester.pumpWidget(
        _app(SettingsPage(showUnfinished: false, updateResult: source)),
      );

      expect(find.text('Last check: Network unavailable'), findsOneWidget);
    });

    testWidgets('已是最新时保持原文案', (tester) async {
      _tallSurface(tester);
      final source = ValueNotifier<UpdateResult?>(const UpToDate());
      addTearDown(source.dispose);
      await tester.pumpWidget(
        _app(SettingsPage(showUnfinished: false, updateResult: source)),
      );

      expect(find.text('App info and privacy'), findsOneWidget);
    });

    testWidgets('总开关关闭：副标题优先显示关闭原因，不展示旧更新结果', (tester) async {
      _tallSurface(tester);
      NetworkGate.instance.overrideForTest(enabled: false);
      final source = ValueNotifier<UpdateResult?>(
        const UpdateAvailable(version: '1.2.0', tag: 'v1.2.0'),
      );
      addTearDown(source.dispose);
      await tester.pumpWidget(
        _app(SettingsPage(showUnfinished: false, updateResult: source)),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          "Network master switch is off, so updates weren't checked. "
          'Turn it on in Settings → Network controls.',
        ),
        findsOneWidget,
      );
      expect(find.text('New version v1.2.0'), findsNothing);

      NetworkGate.instance.overrideForTest(enabled: true);
      await tester.pumpAndSettle();
      expect(find.text('New version v1.2.0'), findsOneWidget);
    });
  });
}
