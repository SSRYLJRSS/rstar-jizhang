// 开发者选项页（DevBridge Card 2）回归：
// - 设置页「开发者选项」常驻在「关于」上方（release/debug 门控均可见）；
// - 通道开关默认关，状态以 `devCaptureStatus` 为准；
// - 总开关调用 `devCaptureSetEnabled` 并刷新状态；通知子开关依赖总开关；
// - 无障碍/通知使用权未开给跳转并复用现有平台通道；OCR 不可用一句人话提示；
// - 当前端口来自状态（未监听回落 18765，占用顺延），复制实际端口的 adb 命令。

import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/pages/developer_options_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';

import 'support/network_gate_test_support.dart';

const MethodChannel _platformChannel = MethodChannel(
  'com.cxincx.rstar_flutter/platform',
);

TestDefaultBinaryMessenger _messenger() =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: home,
);

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 模拟 Card 1 `DevCaptureBridge` 三个方法与权限跳转通道。
class _FakeNative {
  bool enabled = false;
  bool noticeEnabled = false;
  int port = 0;
  bool accessibilityRunning = false;
  bool notificationListenerConnected = false;
  bool ocrSupported = true;
  String? ocrUnavailableReason;
  int listeningPort = 18765;

  int statusCalls = 0;
  int openAccessibilityCalls = 0;
  int openNotificationCalls = 0;
  final List<MethodCall> calls = <MethodCall>[];

  Map<String, Object?> status() => <String, Object?>{
    'enabled': enabled,
    'port': port,
    'noticeEnabled': noticeEnabled,
    'accessibilityRunning': accessibilityRunning,
    'notificationListenerConnected': notificationListenerConnected,
    'ocrSupported': ocrSupported,
    'ocrUnavailableReason': ocrUnavailableReason,
  };

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'devCaptureStatus':
        statusCalls++;
        return status();
      case 'devCaptureSetEnabled':
        final args =
            call.arguments as Map<Object?, Object?>? ??
            const <Object?, Object?>{};
        enabled = args['enabled'] == true;
        if (enabled) {
          port = listeningPort;
        } else {
          port = 0;
          noticeEnabled = false;
        }
        return status();
      case 'devCaptureSetNoticeEnabled':
        final args =
            call.arguments as Map<Object?, Object?>? ??
            const <Object?, Object?>{};
        noticeEnabled = args['enabled'] == true && enabled;
        return status();
      case 'openAccessibilityServiceDetails':
        openAccessibilityCalls++;
        return true;
      case 'openNotificationListenerSettings':
        openNotificationCalls++;
        return true;
      default:
        return null;
    }
  }
}

void main() {
  late _FakeNative native;

  setUp(() {
    useNetworkGateForTest();
    native = _FakeNative();
    _messenger().setMockMethodCallHandler(_platformChannel, native.handle);
  });

  tearDown(() {
    _messenger().setMockMethodCallHandler(_platformChannel, null);
  });

  testWidgets('设置页「开发者选项」常驻在「关于」上方并可进入开发者选项页', (tester) async {
    _useTallSurface(tester);
    const s = RstarStringsZh();
    for (final showUnfinished in <bool>[false, true]) {
      await tester.pumpWidget(
        _app(SettingsPage(showUnfinished: showUnfinished)),
      );
      await tester.pumpAndSettle();
      final devEntry = find.byKey(settingsDeveloperOptionsEntryKey);
      expect(devEntry, findsOneWidget);
      expect(find.text(s.devOptionsTitle), findsOneWidget);
      final about = find.text(s.settingsAboutTitle);
      expect(about, findsOneWidget);
      expect(
        tester.getTopLeft(devEntry).dy,
        lessThan(tester.getTopLeft(about).dy),
        reason: '开发者选项必须位于「关于」上方（showUnfinished=$showUnfinished）',
      );
    }
    await tester.tap(find.byKey(settingsDeveloperOptionsEntryKey));
    await tester.pumpAndSettle();
    expect(find.byType(DeveloperOptionsPage), findsOneWidget);
    expect(native.statusCalls, 1);
  });

  testWidgets('默认关闭：总开关与通知子开关均关闭，通知子开关不可用', (tester) async {
    _useTallSurface(tester);
    const s = RstarStringsZh();
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();

    final master = find.byKey(devCaptureMasterSwitchKey);
    final notice = find.byKey(devCaptureNoticeSwitchKey);
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    expect(tester.widget<SwitchListTile>(master).onChanged, isNotNull);
    expect(tester.widget<SwitchListTile>(notice).value, isFalse);
    expect(tester.widget<SwitchListTile>(notice).onChanged, isNull);
    expect(find.text(s.devCaptureSubtitleOff), findsOneWidget);
    expect(find.text(s.devCaptureNoticeNeedsMaster), findsOneWidget);
    expect(find.text(s.devCaptureOcrAvailable), findsOneWidget);
    expect(native.statusCalls, 1);
  });

  testWidgets('总开关调用 devCaptureSetEnabled 并刷新 devCaptureStatus；通知子开关联动', (
    tester,
  ) async {
    _useTallSurface(tester);
    const s = RstarStringsZh();
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();
    expect(native.statusCalls, 1);

    await tester.tap(find.byKey(devCaptureMasterSwitchKey));
    await tester.pumpAndSettle();

    expect(native.enabled, isTrue);
    expect(native.port, 18765);
    expect(native.statusCalls, 2);
    final setIndex = native.calls.indexWhere(
      (MethodCall call) => call.method == 'devCaptureSetEnabled',
    );
    expect(setIndex, greaterThanOrEqualTo(0));
    expect(native.calls[setIndex].arguments, <String, Object?>{
      'enabled': true,
    });
    expect(native.calls[setIndex + 1].method, 'devCaptureStatus');
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureMasterSwitchKey))
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureNoticeSwitchKey))
          .onChanged,
      isNotNull,
    );
    expect(find.text(s.devCaptureSubtitleOn), findsOneWidget);

    await tester.tap(find.byKey(devCaptureNoticeSwitchKey));
    await tester.pumpAndSettle();
    expect(native.noticeEnabled, isTrue);
    expect(native.statusCalls, 3);
    final noticeIndex = native.calls.indexWhere(
      (MethodCall call) => call.method == 'devCaptureSetNoticeEnabled',
    );
    expect(noticeIndex, greaterThanOrEqualTo(0));
    expect(native.calls[noticeIndex].arguments, <String, Object?>{
      'enabled': true,
    });
    expect(native.calls[noticeIndex + 1].method, 'devCaptureStatus');
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureNoticeSwitchKey))
          .value,
      isTrue,
    );
    expect(find.text(s.devCaptureNoticeSubtitle), findsOneWidget);

    // 关闭总开关：通知子开关随通道关闭并重新禁用。
    await tester.tap(find.byKey(devCaptureMasterSwitchKey));
    await tester.pumpAndSettle();
    expect(native.enabled, isFalse);
    expect(native.noticeEnabled, isFalse);
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureMasterSwitchKey))
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureNoticeSwitchKey))
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureNoticeSwitchKey))
          .value,
      isFalse,
    );
  });

  testWidgets('通知子开关依赖总开关：关闭时禁用且不调用原生', (tester) async {
    _useTallSurface(tester);
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();

    final notice = find.byKey(devCaptureNoticeSwitchKey);
    expect(tester.widget<SwitchListTile>(notice).onChanged, isNull);
    await tester.tap(notice, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(
      native.calls.where(
        (MethodCall call) => call.method == 'devCaptureSetNoticeEnabled',
      ),
      isEmpty,
    );
    expect(native.statusCalls, 1);
  });

  testWidgets('无障碍/通知权限未开显示未开启并可跳转；已开不显示跳转', (tester) async {
    _useTallSurface(tester);
    const s = RstarStringsZh();
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();

    expect(find.text(s.devCaptureAccessibilityOff), findsNWidgets(2));
    expect(find.text(s.devCaptureNotificationOff), findsNWidgets(2));
    final a11yAction = find.byKey(devCaptureAccessibilityActionKey);
    final notifAction = find.byKey(devCaptureNotificationActionKey);
    expect(a11yAction, findsOneWidget);
    expect(notifAction, findsOneWidget);
    expect(find.text(s.devCaptureGoSettings), findsNWidgets(2));

    await tester.tap(a11yAction);
    await tester.pumpAndSettle();
    expect(native.openAccessibilityCalls, 1);
    await tester.tap(notifAction);
    await tester.pumpAndSettle();
    expect(native.openNotificationCalls, 1);
    // 跳转后重读状态（初始 1 次 + 两次跳转各 1 次）。
    expect(native.statusCalls, 3);

    native.accessibilityRunning = true;
    native.notificationListenerConnected = true;
    // 模拟从系统设置返回前台后重读状态。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text(s.devCaptureAccessibilityRunning), findsOneWidget);
    expect(find.text(s.devCaptureNotificationOn), findsOneWidget);
    expect(a11yAction, findsNothing);
    expect(notifAction, findsNothing);
    expect(find.text(s.devCaptureGoSettings), findsNothing);
  });

  testWidgets('OCR 不可用时显示「本机暂不支持 OCR」', (tester) async {
    _useTallSurface(tester);
    native.ocrSupported = false;
    native.ocrUnavailableReason = 'api_below_31';
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();
    expect(find.text('本机暂不支持 OCR'), findsOneWidget);
    expect(
      find.text(const RstarStringsZh().devCaptureOcrAvailable),
      findsNothing,
    );
  });

  testWidgets('显示当前端口与 adb forward 命令，一键复制实际端口命令', (tester) async {
    _useTallSurface(tester);
    const s = RstarStringsZh();
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();

    // 未监听时回落到默认 18765。
    expect(find.text(s.devCapturePortLabel), findsOneWidget);
    expect(find.text('18765'), findsOneWidget);
    expect(find.text('adb forward tcp:18765 tcp:18765'), findsOneWidget);
    expect(find.text(s.devCapturePrivacyNote), findsOneWidget);

    // 开启后显示占用顺延的实际端口。
    native.enabled = true;
    native.port = 18767;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('18767'), findsOneWidget);
    expect(find.text('adb forward tcp:18767 tcp:18767'), findsOneWidget);
    expect(find.text('18765'), findsNothing);

    final copied = <String>[];
    final messenger = _messenger();
    messenger.setMockMethodCallHandler(SystemChannels.platform, (
      MethodCall call,
    ) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<Object?, Object?>?;
        copied.add(args?['text']?.toString() ?? '');
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.tap(find.byKey(devCaptureCopyCommandKey));
    await tester.pumpAndSettle();
    expect(copied, <String>['adb forward tcp:18767 tcp:18767']);
    expect(find.text(s.devCaptureCopied), findsOneWidget);
  });

  testWidgets('平台异常回退安全默认值，页面不崩', (tester) async {
    _useTallSurface(tester);
    _messenger().setMockMethodCallHandler(_platformChannel, (
      MethodCall call,
    ) async {
      throw PlatformException(code: 'boom');
    });
    const s = RstarStringsZh();
    await tester.pumpWidget(_app(const DeveloperOptionsPage()));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(devCaptureMasterSwitchKey))
          .value,
      isFalse,
    );
    expect(find.text(s.devCaptureOcrUnavailable), findsOneWidget);
    expect(find.text('adb forward tcp:18765 tcp:18765'), findsOneWidget);
  });

  testWidgets('英文文案渲染', (tester) async {
    _useTallSurface(tester);
    await tester.pumpWidget(
      _app(const DeveloperOptionsPage(), locale: const Locale('en')),
    );
    await tester.pumpAndSettle();
    const en = RstarStringsEn();
    expect(find.text(en.devOptionsTitle), findsOneWidget);
    expect(find.text(en.devCaptureTitle), findsOneWidget);
    expect(find.text(en.devCaptureOcrAvailable), findsOneWidget);
    expect(find.text(en.devCapturePortLabel), findsOneWidget);
  });

  testWidgets('320×640 @2.0x 中英文页面不溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Widget page(Locale locale) => MaterialApp(
      locale: locale,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      theme: buildLightTheme(),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: child ?? const SizedBox.shrink(),
      ),
      home: const DeveloperOptionsPage(),
    );
    for (final locale in const <Locale>[Locale('zh'), Locale('en')]) {
      await tester.pumpWidget(page(locale));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '首屏 $locale');
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -1200));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '滚动后 $locale');
    }
  });
}
