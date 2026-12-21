// Item 73B 悬浮窗时间选择器回归：零参入口协议、透明/主题/语言/字号、generation/abort
// 竞态、旋转阶段门、预创建 controller 排队，以及 NavigatorObserver 退场门不变量。
//
// 所有时间、安全区与通道数据均为合成数据；不触碰 Rust/DB/原生。

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/amount_palette.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/widgets/date_time_overlay.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_picker.dart';

int _ms(
  int year,
  int month,
  int day,
  int hour,
  int minute, [
  int second = 0,
  int millisecond = 0,
]) {
  return DateTime(
    year,
    month,
    day,
    hour,
    minute,
    second,
    millisecond,
  ).millisecondsSinceEpoch;
}

void _setSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = FakeViewPadding.zero;
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetViewPadding);
  addTearDown(tester.view.resetViewInsets);
}

class _PopLogObserver extends NavigatorObserver {
  _PopLogObserver(this.events);

  final List<String> events;
  int popCount = 0;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    popCount += 1;
    events.add('didPop');
  }
}

class _OverlayHarness {
  _OverlayHarness(this.channel, this.calls, this.events);

  final MethodChannel channel;
  final List<MethodCall> calls;
  final List<String> events;

  int count(String method) =>
      calls.where((MethodCall call) => call.method == method).length;

  List<MethodCall> of(String method) =>
      calls.where((MethodCall call) => call.method == method).toList();

  Future<void> host(String method, [Object? arguments]) async {
    final ByteData encoded = const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, arguments),
    );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          dateTimeOverlayChannelName,
          encoded,
          (ByteData? _) {},
        );
  }

  Future<void> open({
    int sessionId = 1,
    int? initialMs,
    String lang = 'zh',
    bool swapAmountColors = false,
    bool dark = false,
    Map<String, double>? insetsDp,
  }) {
    return host('open', <String, Object?>{
      'sessionId': sessionId,
      'initialMs': initialMs ?? _ms(2026, 12, 1, 12, 30, 45, 678),
      'lang': lang,
      'swapAmountColors': swapAmountColors,
      'dark': dark,
      'insetsDp':
          insetsDp ??
          const <String, double>{'left': 0, 'top': 0, 'right': 0, 'bottom': 0},
    });
  }

  Future<void> back(int sessionId) =>
      host('back', <String, Object?>{'sessionId': sessionId});

  Future<void> abort(int sessionId) =>
      host('abort', <String, Object?>{'sessionId': sessionId});
}

Future<_OverlayHarness> _pumpOverlay(
  WidgetTester tester, {
  Size size = const Size(393, 852),
  List<NavigatorObserver> observers = const <NavigatorObserver>[],
  List<String>? eventLog,
}) async {
  _setSurface(tester, size);
  final MethodChannel channel = const MethodChannel(dateTimeOverlayChannelName);
  final List<MethodCall> calls = <MethodCall>[];
  final List<String> events = eventLog ?? <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
    calls.add(call);
    events.add('channel:${call.method}');
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  addTearDown(() {
    debugDateTimeOverlayControllerCreated = null;
    debugDateTimeOverlayShowPicker = null;
  });
  await tester.pumpWidget(
    DateTimeOverlayApp(channel: channel, navigatorObservers: observers),
  );
  await tester.pump();
  return _OverlayHarness(channel, calls, events);
}

Future<void> _openAndSettle(
  WidgetTester tester,
  _OverlayHarness harness, {
  int sessionId = 1,
  int? initialMs,
  String lang = 'zh',
  bool swapAmountColors = false,
  bool dark = false,
  Map<String, double>? insetsDp,
}) async {
  await harness.open(
    sessionId: sessionId,
    initialMs: initialMs,
    lang: lang,
    swapAmountColors: swapAmountColors,
    dark: dark,
    insetsDp: insetsDp,
  );
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

void main() {
  test('normalizeLang 与 RstarStrings.fromTag/locale 同源', () {
    expect(normalizeLang(null), 'zh');
    expect(normalizeLang(''), 'zh');
    expect(normalizeLang('   '), 'zh');
    expect(normalizeLang('zh'), 'zh');
    expect(normalizeLang('zh-CN'), 'zh');
    expect(normalizeLang('ZH-tw'), 'zh');
    expect(normalizeLang('en'), 'en');
    expect(normalizeLang('en-US'), 'en');
    expect(normalizeLang('fr'), 'en');
    expect(normalizeLang('unknown'), 'en');
    for (final String tag in <String>['', 'zh-CN', 'en-US', 'fr', 'ZZ']) {
      final String normalized = normalizeLang(tag);
      final RstarStrings strings = RstarStrings.fromTag(normalized);
      expect(
        strings.dateTimePickerTitle,
        normalized == 'zh'
            ? const RstarStringsZh().dateTimePickerTitle
            : const RstarStringsEn().dateTimePickerTitle,
      );
    }
  });

  testWidgets('启动只发一次 overlayReady；open 建 keyed MaterialApp、主题/语言/字号/安全区生效', (
    WidgetTester tester,
  ) async {
    final _OverlayHarness harness = await _pumpOverlay(tester);
    expect(harness.count('overlayReady'), 1);
    expect(harness.count('open'), 0);

    await _openAndSettle(
      tester,
      harness,
      sessionId: 7,
      lang: 'en-US',
      swapAmountColors: true,
      dark: true,
      insetsDp: const <String, double>{
        'left': 24,
        'top': 32,
        'right': 24,
        'bottom': 48,
      },
    );

    final MaterialApp app = tester.widget<MaterialApp>(
      find.byType(MaterialApp),
    );
    expect(app.key, const ValueKey<int>(7));
    expect(app.themeMode, ThemeMode.dark);
    expect(app.locale, const Locale('en'));
    expect(app.theme!.brightness, Brightness.light);
    expect(app.darkTheme!.brightness, Brightness.dark);
    expect(app.theme!.extension<AmountPalette>()!.expense, Tokens.incomeLight);
    expect(
      app.darkTheme!.extension<AmountPalette>()!.expense,
      Tokens.incomeDark,
    );

    final DateTimeWheelSheet sheet = tester.widget<DateTimeWheelSheet>(
      find.byType(DateTimeWheelSheet),
    );
    expect(sheet.insetFallback, const EdgeInsets.fromLTRB(24, 32, 24, 48));
    final BuildContext sheetContext = tester.element(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
    );
    expect(Theme.of(sheetContext).brightness, Brightness.dark);
    expect(MediaQuery.of(sheetContext).size, const Size(393, 852));
    expect(
      find.text(const RstarStringsEn().dateTimePickerTitle),
      findsOneWidget,
    );

    expect(harness.count('interactive'), 1);
    expect(harness.count('shown'), 1);
    expect(
      harness.events.indexOf('channel:interactive'),
      lessThan(harness.events.indexOf('channel:shown')),
    );

    // 透明根与透明 barrier：没有满屏 Tokens.scrim 绘制层。
    final Iterable<Scaffold> scaffolds = tester.widgetList<Scaffold>(
      find.byType(Scaffold),
    );
    expect(
      scaffolds.every((Scaffold s) => s.backgroundColor == Tokens.transparent),
      isTrue,
    );
    final Iterable<Material> materials = tester.widgetList<Material>(
      find.byType(Material),
    );
    expect(
      materials.any((Material m) => m.type == MaterialType.transparency),
      isTrue,
    );
    final Iterable<ModalBarrier> barriers = tester.widgetList<ModalBarrier>(
      find.byType(ModalBarrier),
    );
    expect(barriers, isNotEmpty);
    expect(
      barriers.every(
        (ModalBarrier barrier) =>
            barrier.color == null || barrier.color == Tokens.transparent,
      ),
      isTrue,
    );
  });

  testWidgets('系统字号放大钳制到 2.0，缩小钳制到 0.85', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 3.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final _OverlayHarness harness = await _pumpOverlay(tester);
    await _openAndSettle(tester, harness);
    BuildContext sheetContext = tester.element(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
    );
    expect(MediaQuery.of(sheetContext).textScaler.scale(10), 20.0);

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();

    tester.platformDispatcher.textScaleFactorTestValue = 0.5;
    await _openAndSettle(tester, harness, sessionId: 2);
    sheetContext = tester.element(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
    );
    expect(MediaQuery.of(sheetContext).textScaler.scale(10), 8.5);
  });

  testWidgets('浅色 + 不交换收支配色时主题与 MaterialApp/darkTheme 对应', (tester) async {
    final _OverlayHarness harness = await _pumpOverlay(tester);
    await _openAndSettle(tester, harness, lang: 'zh-CN');
    final MaterialApp app = tester.widget<MaterialApp>(
      find.byType(MaterialApp),
    );
    expect(app.themeMode, ThemeMode.light);
    expect(app.locale, const Locale('zh'));
    expect(app.theme!.brightness, Brightness.light);
    expect(app.darkTheme!.brightness, Brightness.dark);
    expect(app.theme!.extension<AmountPalette>()!.expense, Tokens.expenseLight);
    expect(app.theme!.extension<AmountPalette>()!.income, Tokens.incomeLight);
    final BuildContext sheetContext = tester.element(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
    );
    expect(Theme.of(sheetContext).brightness, Brightness.light);
  });

  testWidgets('确认：closing 先于 picked，route.completed 后才发 picked 且只发一次', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await tester.tapAt(const Offset(10, 10)); // no route yet: ignored
    await _openAndSettle(
      tester,
      harness,
      initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
    );
    harness.events.clear();

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await _flush(tester);
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 0);
    expect(harness.count('cancelled'), 0);
    expect(observer.popCount, 0);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );

    await tester.pump(const Duration(milliseconds: 100));
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 0);

    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 1);
    expect(harness.count('cancelled'), 0);
    expect(observer.popCount, 1);
    expect(
      harness.events.indexOf('channel:closing'),
      lessThan(harness.events.indexOf('channel:picked')),
    );
    final MethodCall picked = harness.of('picked').single;
    final Map<Object?, Object?> args =
        picked.arguments as Map<Object?, Object?>;
    expect(args['sessionId'], 1);
    expect(args['occurredMs'], _ms(2026, 12, 1, 12, 30));
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsNothing,
    );
    expect(find.byType(MaterialApp), findsNothing);
    // 底层 route（overlay 自身的 home Navigator 根）在 sheet 退场后仍在。
    expect(observer.popCount, 1);
  });

  testWidgets('首次遮罩：pop 计数 0/门未置位；接管后 closing 恰一次先于唯一 didPop，取消后底层仍在', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int sessionId, DateTimeWheelExitController controller) {
          expect(sessionId, 1);
          controllers.add(controller);
          expect(controller.sessionId, 1);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness);
    expect(controllers, hasLength(1));
    final DateTimeWheelExitController controller = controllers.single;
    expect(controller.popGate.value, isFalse);
    expect(controller.closingSent, isFalse);
    expect(observer.popCount, 0);
    harness.events.clear();

    await tester.tapAt(const Offset(10, 10));
    await _flush(tester);
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 0);
    expect(controller.closingSent, isTrue);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);
    expect(harness.events, <String>['channel:closing']);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );

    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(harness.count('picked'), 0);
    expect(controller.popGate.value, isTrue);
    expect(observer.popCount, 1);
    expect(harness.events, <String>['channel:closing', 'channel:cancelled']);
    expect(find.byType(MaterialApp), findsNothing);
  });

  testWidgets('首次系统 BACK：pop 计数 0/门未置位；接管后 closing 先于唯一 didPop', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int _, DateTimeWheelExitController c) {
          controllers.add(c);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness);
    final DateTimeWheelExitController controller = controllers.single;
    expect(controller.popGate.value, isFalse);
    harness.events.clear();

    await tester.binding.handlePopRoute();
    await _flush(tester);
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 0);
    expect(controller.closingSent, isTrue);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);
    expect(harness.events, <String>['channel:closing']);

    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(observer.popCount, 1);
    expect(harness.events, <String>['channel:closing', 'channel:cancelled']);
  });

  testWidgets('反向动画中重复遮罩/BACK/旋转不增加信号或 pop，底层路由仍在', (tester) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int _, DateTimeWheelExitController c) {
          controllers.add(c);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness);
    harness.events.clear();

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await _flush(tester);
    expect(harness.count('closing'), 1);
    expect(observer.popCount, 0);
    expect(controllers.single.popGate.value, isFalse);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(10, 10));
    await tester.binding.handlePopRoute();
    tester.view.physicalSize = const Size(852, 393);
    await tester.pump(const Duration(milliseconds: 100));
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 0);
    expect(harness.count('cancelled'), 0);
    expect(observer.popCount, 0);
    expect(controllers.single.popGate.value, isFalse);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.sheet')),
      findsOneWidget,
    );
    expect(find.byType(Scaffold), findsOneWidget);

    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 1);
    expect(harness.count('cancelled'), 0);
    expect(observer.popCount, 1);
    expect(harness.events, <String>['channel:closing', 'channel:picked']);
  });

  testWidgets(
    'route 未推入时 back 先失效 pending token 再只回一次 cancelled，多 pump 不出现 route',
    (tester) async {
      final List<String> events = <String>[];
      final _PopLogObserver observer = _PopLogObserver(events);
      final _OverlayHarness harness = await _pumpOverlay(
        tester,
        observers: <NavigatorObserver>[observer],
      );
      await harness.open(sessionId: 1);
      await harness.back(1); // post-frame 尚未执行，hasRoute=false
      await _flush(tester);
      expect(harness.count('cancelled'), 1);
      expect(harness.count('closing'), 0);
      expect(harness.count('picked'), 0);
      expect(observer.popCount, 0);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.byType(DateTimeWheelSheet), findsNothing);
      expect(observer.popCount, 0);
    },
  );

  testWidgets('首帧前 abort：不推 route、无终态消息、controller 失效；随后新 open 正常', (
    tester,
  ) async {
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int _, DateTimeWheelExitController c) {
          controllers.add(c);
        };
    final _OverlayHarness harness = await _pumpOverlay(tester);
    await harness.open(sessionId: 1);
    await harness.abort(1);
    await _flush(tester);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.byType(DateTimeWheelSheet), findsNothing);
    expect(harness.count('cancelled'), 0);
    expect(harness.count('picked'), 0);
    expect(harness.count('closing'), 0);

    await _openAndSettle(tester, harness, sessionId: 2);
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
    final MaterialApp app = tester.widget<MaterialApp>(
      find.byType(MaterialApp),
    );
    expect(app.key, const ValueKey<int>(2));
    expect(harness.count('interactive'), 1);
    expect(harness.count('shown'), 1);
  });

  testWidgets('abort 已推入 route 的会话后不回报终态；旧 sessionId 消息被忽略', (tester) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int _, DateTimeWheelExitController c) {
          controllers.add(c);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness);
    final DateTimeWheelExitController first = controllers.single;
    await harness.abort(1);
    await _flush(tester);
    expect(first.isInvalidated, isTrue);
    expect(find.byType(DateTimeWheelSheet), findsNothing);
    expect(harness.count('cancelled'), 0);
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 0);

    await _openAndSettle(tester, harness, sessionId: 2);
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
    final int interactiveBefore = harness.count('interactive');
    final int shownBefore = harness.count('shown');
    await harness.back(1);
    await harness.abort(1);
    await _flush(tester);
    expect(harness.count('closing'), 0);
    expect(harness.count('interactive'), interactiveBefore);
    expect(harness.count('shown'), shownBefore);
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
  });

  testWidgets('新 open 使旧 controller 待办失效，旧 route Future 迟到不清新会话', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final List<DateTimeWheelExitController> controllers =
        <DateTimeWheelExitController>[];
    debugDateTimeOverlayControllerCreated =
        (int _, DateTimeWheelExitController c) {
          controllers.add(c);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness, sessionId: 1);
    final DateTimeWheelExitController first = controllers.single;
    await harness.open(sessionId: 2);
    await _flush(tester);
    expect(first.isInvalidated, isTrue);
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).key,
      const ValueKey<int>(2),
    );
    expect(harness.count('cancelled'), 0);
    expect(harness.count('picked'), 0);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(controllers, hasLength(2));
    expect(controllers.last.sessionId, 2);
    expect(controllers.last.isReady, isTrue);

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 1);
  });

  testWidgets('requestExit(rotation) 在 markReady 前排队的直接用例：只退场一次且不误 pop', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    DateTimeWheelExitController? captured;
    debugDateTimeOverlayControllerCreated =
        (int sessionId, DateTimeWheelExitController c) {
          expect(sessionId, 1);
          captured = c;
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await harness.open(sessionId: 1);
    await tester
        .pump(); // MaterialApp 首帧 + post-frame 推 route；sheet 尚未 build/markReady
    expect(captured, isNotNull);
    final DateTimeWheelExitController controller = captured!;
    expect(controller.isReady, isFalse);
    expect(controller.route, isNull);

    unawaited(controller.requestExit(DateTimeWheelExitReason.rotation));
    expect(controller.hasPendingExit, isTrue);
    expect(controller.pendingReason, DateTimeWheelExitReason.rotation);
    expect(controller.closingSent, isFalse);
    expect(controller.popInFlight, isFalse);
    expect(harness.count('closing'), 0);
    expect(observer.popCount, 0);

    await tester.pump();
    expect(controller.isReady, isTrue);
    expect(controller.closingSent, isTrue);
    expect(controller.popInFlight, isTrue);
    expect(harness.count('closing'), 1);

    unawaited(controller.requestExit(DateTimeWheelExitReason.rotation));
    await tester.pump(const Duration(milliseconds: 100));
    expect(harness.count('closing'), 1);
    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 1);
  });

  testWidgets('BACK 在 route 已推入但 sheet 未 markReady 时排队，就绪后只退场一次', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    DateTimeWheelExitController? created;
    DateTimeWheelExitController? shownController;
    debugDateTimeOverlayControllerCreated =
        (int sessionId, DateTimeWheelExitController controller) {
          expect(sessionId, 1);
          created = controller;
        };
    debugDateTimeOverlayShowPicker =
        (int sessionId, DateTimeWheelExitController controller) {
          expect(sessionId, 1);
          shownController = controller;
          expect(controller.route, isNull);
          expect(controller.isReady, isFalse);
        };
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await harness.open(sessionId: 1);
    await tester
        .pump(); // MaterialApp 首帧 + post-frame 推 route；sheet 尚未 build/markReady
    expect(created, isNotNull);
    expect(identical(created, shownController), isTrue);
    final DateTimeWheelExitController controller = created!;
    expect(controller.route, isNull);
    expect(controller.isReady, isFalse);

    await harness.back(1);
    expect(controller.hasPendingExit, isTrue);
    expect(controller.pendingReason, DateTimeWheelExitReason.back);
    expect(controller.closingSent, isFalse);
    expect(controller.popInFlight, isFalse);
    expect(harness.count('closing'), 0);
    expect(observer.popCount, 0);

    await tester.pump();
    expect(controller.isReady, isTrue);
    expect(controller.closingSent, isTrue);
    expect(harness.count('closing'), 1);
    await harness.back(1);
    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 1);
    expect(find.byType(DateTimeWheelSheet), findsNothing);
  });

  testWidgets('打开中真实 size/方向变化经 controller 取消；仅 viewPadding 变化不关闭', (
    tester,
  ) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(tester, harness, sessionId: 1);
    harness.events.clear();

    tester.view.viewPadding = const FakeViewPadding(top: 24);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(harness.count('closing'), 0);
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
    expect(observer.popCount, 0);

    tester.view.physicalSize = const Size(852, 393);
    await tester.pump();
    await _flush(tester);
    expect(harness.count('closing'), 1);
    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
    expect(harness.count('picked'), 0);
    expect(observer.popCount, 1);

    // 关闭后 idle 中再旋转不发信号。
    tester.view.physicalSize = const Size(393, 852);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(harness.count('closing'), 1);
    expect(harness.count('cancelled'), 1);
  });

  testWidgets('确认后反向动画中旋转保持 picked 终态，不二次 closing/pop', (tester) async {
    final List<String> events = <String>[];
    final _PopLogObserver observer = _PopLogObserver(events);
    final _OverlayHarness harness = await _pumpOverlay(
      tester,
      observers: <NavigatorObserver>[observer],
    );
    await _openAndSettle(
      tester,
      harness,
      initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
    );
    harness.events.clear();
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await _flush(tester);
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 0);

    tester.view.physicalSize = const Size(852, 393);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pumpAndSettle();
    expect(harness.count('closing'), 1);
    expect(harness.count('picked'), 1);
    expect(harness.count('cancelled'), 0);
    expect(observer.popCount, 1);
    final Map<Object?, Object?> args =
        harness.of('picked').single.arguments as Map<Object?, Object?>;
    expect(args['occurredMs'], _ms(2026, 12, 1, 12, 30));
  });

  testWidgets('关窗后立即重开只出现新 session，旧 session 不残留', (tester) async {
    final _OverlayHarness harness = await _pumpOverlay(tester);
    await _openAndSettle(tester, harness, sessionId: 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(harness.count('cancelled'), 1);

    await _openAndSettle(
      tester,
      harness,
      sessionId: 2,
      initialMs: _ms(2026, 12, 2, 8, 15),
    );
    expect(find.byType(DateTimeWheelSheet), findsOneWidget);
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).key,
      const ValueKey<int>(2),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(harness.count('picked'), 1);
    expect(harness.count('cancelled'), 1);
    final MethodCall picked = harness.of('picked').single;
    expect(
      (picked.arguments as Map<Object?, Object?>)['occurredMs'],
      _ms(2026, 12, 2, 8, 15),
    );
  });
}
