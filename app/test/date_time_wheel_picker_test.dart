// Item 73A 共享日期时间滚轮回归：两行五列、预算矩阵、外层安全区快照、手势/边界、
// 24 小时制与 TalkBack 语义、入场/退场信号、controller 排队/one-shot 门、旋转相位。
//
// 所有日期、账目与屏幕尺寸均为合成数据；平台通道与 Rust 均不参与。

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_math.dart';
import 'package:rstar_flutter/src/widgets/date_time_wheel_picker.dart';

// 2026-06-15 是周一；故意取非整点初值给钳位/分钟整点用例。
const int _initialMs = 0;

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

void _setSurface(
  WidgetTester tester,
  Size size, {
  EdgeInsets viewPadding = EdgeInsets.zero,
  EdgeInsets viewInsets = EdgeInsets.zero,
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = FakeViewPadding(
    left: viewPadding.left,
    top: viewPadding.top,
    right: viewPadding.right,
    bottom: viewPadding.bottom,
  );
  tester.view.viewInsets = FakeViewPadding(
    left: viewInsets.left,
    top: viewInsets.top,
    right: viewInsets.right,
    bottom: viewInsets.bottom,
  );
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetViewPadding);
  addTearDown(tester.view.resetViewInsets);
}

Widget _host({
  required Widget home,
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
  ThemeData? theme,
  List<NavigatorObserver> navigatorObservers = const <NavigatorObserver>[],
}) {
  return MaterialApp(
    locale: locale,
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: theme ?? buildLightTheme(),
    navigatorObservers: navigatorObservers,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child ?? const SizedBox.shrink(),
    ),
    home: home,
  );
}

class _PickerHost extends StatefulWidget {
  const _PickerHost({
    super.key,
    required this.initialMs,
    this.insetFallback = EdgeInsets.zero,
    this.transparentBarrier = false,
    this.controllerFactory,
    this.onClosingAction,
    this.eventLog,
  });

  final int initialMs;
  final EdgeInsets insetFallback;
  final bool transparentBarrier;
  final DateTimeWheelExitController Function()? controllerFactory;
  final VoidCallback? onClosingAction;
  final List<String>? eventLog;

  @override
  State<_PickerHost> createState() => _PickerHostState();
}

class _PickerHostState extends State<_PickerHost> {
  final List<DateTimeWheelExitController> controllers =
      <DateTimeWheelExitController>[];
  final List<String> _fallbackEvents = <String>[];

  List<String> get events => widget.eventLog ?? _fallbackEvents;

  DateTimeWheelExitController? get controller =>
      controllers.isEmpty ? null : controllers.last;

  int openCount = 0;
  int closingCount = 0;
  int interactiveCount = 0;
  int shownCount = 0;
  bool completed = false;
  bool hasOutcome = false;
  int? outcome;
  Future<int?>? openFuture;

  Future<int?> open() {
    final exitController =
        widget.controllerFactory?.call() ??
        DateTimeWheelExitController(sessionId: 0);
    controllers.add(exitController);
    openCount += 1;
    closingCount = 0;
    interactiveCount = 0;
    shownCount = 0;
    completed = false;
    hasOutcome = false;
    outcome = null;
    events.clear();
    final future = showDateTimeWheelPicker(
      context: context,
      initialMs: widget.initialMs,
      exitController: exitController,
      insetFallback: widget.insetFallback,
      transparentBarrier: widget.transparentBarrier,
      onInteractive: () => interactiveCount += 1,
      onClosing: () {
        closingCount += 1;
        events.add('closing');
        widget.onClosingAction?.call();
      },
      onShown: () => shownCount += 1,
    );
    openFuture = future;
    unawaited(
      future.then((int? value) {
        outcome = value;
        hasOutcome = true;
        completed = true;
      }),
    );
    return future;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text('base-page', key: ValueKey<String>('test.base')),
            ElevatedButton(
              key: const ValueKey<String>('test.open'),
              onPressed: open,
              child: const Text('open'),
            ),
          ],
        ),
      ),
    );
  }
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

class _RecordingExitController extends DateTimeWheelExitController {
  _RecordingExitController({
    required super.sessionId,
    required this.onTryRequest,
    this.onAccepted,
  });

  final void Function(DateTimeWheelExitReason reason) onTryRequest;
  final void Function(DateTimeWheelExitReason reason, bool accepted)?
  onAccepted;

  @override
  bool tryRequestExit(DateTimeWheelExitReason reason) {
    onTryRequest(reason);
    final accepted = super.tryRequestExit(reason);
    onAccepted?.call(reason, accepted);
    return accepted;
  }
}

const ValueKey<String> _sheetKey = ValueKey<String>('dateTimeWheel.sheet');
const ValueKey<String> _contentKey = ValueKey<String>('dateTimeWheel.content');

Semantics _column(WidgetTester tester, String name) {
  return tester.widget<Semantics>(
    find.byKey(ValueKey<String>('dateTimeWheel.column.$name')),
  );
}

String _columnValue(WidgetTester tester, String name) =>
    _column(tester, name).properties.value!;

Future<void> _open(
  WidgetTester tester,
  GlobalKey<_PickerHostState> hostKey,
) async {
  hostKey.currentState!.open();
  await tester.pumpAndSettle();
}

Future<void> _closeByCancel(
  WidgetTester tester,
  GlobalKey<_PickerHostState> hostKey,
) async {
  await tester.tap(find.byKey(const ValueKey<String>('dateTimeWheel.cancel')));
  await tester.pumpAndSettle();
  expect(find.byKey(_sheetKey), findsNothing);
  expect(hostKey.currentState!.outcome, isNull);
  expect(hostKey.currentState!.completed, isTrue);
}

Finder _wheel(String name) =>
    find.byKey(ValueKey<String>('dateTimeWheel.$name'));

Future<void> _dragWheel(WidgetTester tester, String name, double dy) async {
  await tester.drag(_wheel(name), Offset(0, dy));
  await tester.pumpAndSettle();
}

Future<void> _step(WidgetTester tester, String name, int delta) async {
  final properties = _column(tester, name).properties;
  if (delta > 0) {
    properties.onIncrease!();
  } else {
    properties.onDecrease!();
  }
  await tester.pumpAndSettle();
}

void _expectNoOverflow(WidgetTester tester) {
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('320×568 top=24 bottom=48：外层快照计入预算，509dp 且无外层滚动', (tester) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);

    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('选择日期时间'), findsOneWidget);
    final sheetRect = tester.getRect(find.byKey(_sheetKey));
    expect(sheetRect.width, 320);
    expect(sheetRect.height, 509);
    expect(sheetRect.height, lessThanOrEqualTo((568 * 0.9).floorToDouble()));
    expect(sheetRect.bottom, 568);

    // 外层 top=24 不能被 showModalBottomSheet 的 removePadding 吃掉。
    final contentRect = tester.getRect(find.byKey(_contentKey));
    expect(contentRect.left, 16);
    expect(contentRect.right, 320 - 16);
    expect(contentRect.width, 288);
    expect(contentRect.top, sheetRect.top + 24);

    // 两层视口严格为 rows×itemExtent=2×46，不用余量拉伸。
    for (final wheel in <String>['year', 'month', 'day', 'hour', 'minute']) {
      expect(tester.getSize(_wheel(wheel)).height, 92, reason: wheel);
    }
    // 常规竖屏按黄金分割阶梯 8/13/21 留白，标题、日期组、时间组、预览与按钮
    // 之间互不紧贴。
    final titleRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.titleRow')),
    );
    final yearHeaderRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.header.year')),
    );
    final yearWheelRect = tester.getRect(_wheel('year'));
    final hourHeaderRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.header.hour')),
    );
    final hourWheelRect = tester.getRect(_wheel('hour'));
    final previewRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
    );
    final actionsRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.actions')),
    );
    expect(
      yearHeaderRect.top - titleRect.bottom,
      dateTimeWheelTightGap,
      reason: '标题→日期列头',
    );
    expect(
      yearWheelRect.top - yearHeaderRect.bottom,
      dateTimeWheelTightGap,
      reason: '日期列头→滚轮',
    );
    expect(
      hourHeaderRect.top - yearWheelRect.bottom,
      dateTimeWheelSectionGap,
      reason: '日期组→时间组',
    );
    expect(
      hourWheelRect.top - hourHeaderRect.bottom,
      dateTimeWheelTightGap,
      reason: '时间列头→滚轮',
    );
    expect(
      previewRect.top - hourWheelRect.bottom,
      dateTimeWheelMediumGap,
      reason: '时间滚轮→预览',
    );
    expect(
      actionsRect.top - previewRect.bottom,
      dateTimeWheelSectionGap,
      reason: '预览→按钮',
    );
    expect(find.byType(ListWheelScrollView), findsNWidgets(5));
    expect(
      find.descendant(
        of: find.byKey(_sheetKey),
        matching: find.byType(SingleChildScrollView),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(_sheetKey),
        matching: find.byType(ListView),
      ),
      findsNothing,
    );

    expect(
      tester
          .getSize(find.byKey(const ValueKey<String>('dateTimeWheel.preview')))
          .height,
      22,
    );
    expect(
      tester
          .getSize(find.byKey(const ValueKey<String>('dateTimeWheel.actions')))
          .height,
      48,
    );

    for (final name in <String>['year', 'month', 'day', 'hour', 'minute']) {
      expect(_wheel(name).hitTestable(), findsOneWidget, reason: name);
    }
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')).hitTestable(),
      findsOneWidget,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('320×568 top=32 bottom=48：509dp，两层 2×44', (tester) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 32, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(tester.getSize(find.byKey(_sheetKey)).height, 509);
    expect(tester.getSize(_wheel('hour')).height, 88);
    expect(tester.getSize(_wheel('minute')).height, 88);
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('568×320 横屏 cutout=24 bottom=48：288dp 全宽、内容内缩、隐藏预览', (
    tester,
  ) async {
    _setSurface(
      tester,
      const Size(568, 320),
      viewPadding: const EdgeInsets.only(left: 24, right: 24, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);

    final sheetRect = tester.getRect(find.byKey(_sheetKey));
    expect(sheetRect.width, 568, reason: '物理表面贴屏宽，不被 cutout 截断');
    expect(sheetRect.height, 288);
    final contentRect = tester.getRect(find.byKey(_contentKey));
    expect(contentRect.left, 24 + 16);
    expect(contentRect.right, 568 - 24 - 16);
    expect(contentRect.width, 488);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
      findsNothing,
    );
    expect(tester.getSize(_wheel('year')).height, 44);
    expect(tester.getSize(_wheel('minute')).height, 44);
    final yearHeaderRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.header.year')),
    );
    final yearWheelRect = tester.getRect(_wheel('year'));
    final hourHeaderRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.header.hour')),
    );
    final hourWheelRect = tester.getRect(_wheel('hour'));
    final actionsRect = tester.getRect(
      find.byKey(const ValueKey<String>('dateTimeWheel.actions')),
    );
    expect(
      yearWheelRect.top - yearHeaderRect.bottom,
      DateTimeWheelSpacing.compact.headerGap,
      reason: '横屏列头→滚轮',
    );
    expect(
      hourHeaderRect.top - yearWheelRect.bottom,
      DateTimeWheelSpacing.compact.groupGap,
      reason: '横屏日期组→时间组仍需可见分组',
    );
    expect(
      hourWheelRect.top - hourHeaderRect.bottom,
      DateTimeWheelSpacing.compact.headerGap,
      reason: '横屏时间列头→滚轮',
    );
    expect(
      actionsRect.top - hourWheelRect.bottom,
      DateTimeWheelSpacing.compact.actionsGap,
      reason: '横屏末轮→按钮',
    );
    for (final name in <String>['year', 'month', 'day', 'hour', 'minute']) {
      expect(_wheel(name).hitTestable(), findsOneWidget, reason: name);
    }
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')).hitTestable(),
      findsOneWidget,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('568×320 横屏 cutout=32 bottom=24：272dp，48dp 行高', (tester) async {
    _setSurface(
      tester,
      const Size(568, 320),
      viewPadding: const EdgeInsets.only(left: 32, right: 32, bottom: 24),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(tester.getSize(find.byKey(_sheetKey)).height, 272);
    final contentRect = tester.getRect(find.byKey(_contentKey));
    expect(contentRect.width, 472);
    expect(tester.getSize(_wheel('day')).height, 48);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
      findsNothing,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('360×720 top=32 bottom=48：621dp，targetRows=4 取 3×48', (
    tester,
  ) async {
    _setSurface(
      tester,
      const Size(360, 720),
      viewPadding: const EdgeInsets.only(top: 32, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(tester.getSize(find.byKey(_sheetKey)).height, 621);
    expect(tester.getSize(_wheel('hour')).height, 144);
    expect(tester.getSize(_wheel('minute')).height, 144);
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
      findsOneWidget,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('outerViewPadding 与 insetFallback 逐边取 max，且推 route 前快照', (
    tester,
  ) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 24, left: 10, right: 10),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 21, 14, 5),
          insetFallback: const EdgeInsets.fromLTRB(24, 0, 24, 48),
        ),
      ),
    );
    await _open(tester, hostKey);
    final sheetRect = tester.getRect(find.byKey(_sheetKey));
    expect(sheetRect.width, 320);
    expect(
      sheetRect.height,
      509,
      reason: 'top=24 bottom=48，left/right 24 只内缩内容',
    );
    final contentRect = tester.getRect(find.byKey(_contentKey));
    expect(contentRect.left, 24 + 16);
    expect(contentRect.right, 320 - 24 - 16);
    expect(contentRect.width, 240);
    await _closeByCancel(tester, hostKey);

    // fallback 的 top/bottom 更大时覆盖外层快照（top=32 bottom=48 → 509）。
    final hostKey2 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey2,
          initialMs: _ms(2026, 12, 21, 14, 5),
          insetFallback: const EdgeInsets.only(top: 32, bottom: 48),
        ),
      ),
    );
    await _open(tester, hostKey2);
    expect(tester.getSize(find.byKey(_sheetKey)).height, 509);
    await _closeByCancel(tester, hostKey2);
  });

  testWidgets('宽屏超过 640dp 仍贴屏宽', (tester) async {
    _setSurface(tester, const Size(800, 600));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    final size = tester.getSize(find.byKey(_sheetKey));
    expect(size.width, 800);
    final expected = DateTimeWheelLayout.compute(
      screenWidth: 800,
      screenHeight: 600,
      topInset: 0,
      bottomInset: 0,
      leftInset: 0,
      rightInset: 0,
    );
    expect(size.height, expected.contentHeight);
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets(
    '320×568、568×320 与 360×720 在 1x/1.5x/2.0x、zh/en 下无 overflow 且全可点',
    (tester) async {
      final cases =
          <
            ({
              Size size,
              EdgeInsets padding,
              Locale locale,
              double scale,
              double height,
            })
          >[
            for (final scale in <double>[1.0, 1.5, 2.0])
              for (final locale in <Locale>[
                const Locale('zh'),
                const Locale('en'),
              ])
                (
                  size: const Size(320, 568),
                  padding: const EdgeInsets.only(top: 24, bottom: 48),
                  locale: locale,
                  scale: scale,
                  height: 509,
                ),
            for (final scale in <double>[1.0, 1.5, 2.0])
              for (final locale in <Locale>[
                const Locale('zh'),
                const Locale('en'),
              ])
                (
                  size: const Size(568, 320),
                  padding: const EdgeInsets.only(
                    left: 24,
                    right: 24,
                    bottom: 48,
                  ),
                  locale: locale,
                  scale: scale,
                  height: 288,
                ),
            for (final scale in <double>[1.0, 1.5, 2.0])
              for (final locale in <Locale>[
                const Locale('zh'),
                const Locale('en'),
              ])
                (
                  size: const Size(360, 720),
                  padding: const EdgeInsets.only(top: 32, bottom: 48),
                  locale: locale,
                  scale: scale,
                  height: 621,
                ),
          ];

      for (final c in cases) {
        _setSurface(tester, c.size, viewPadding: c.padding);
        final hostKey = GlobalKey<_PickerHostState>();
        await tester.pumpWidget(
          _host(
            locale: c.locale,
            textScale: c.scale,
            home: _PickerHost(
              key: hostKey,
              initialMs: _ms(2026, 12, 21, 14, 5),
            ),
          ),
        );
        await _open(tester, hostKey);
        final sheetSize = tester.getSize(find.byKey(_sheetKey));
        expect(
          sheetSize.height,
          c.height,
          reason: '${c.size} ${c.locale} ${c.scale}',
        );
        expect(
          sheetSize.height,
          lessThanOrEqualTo((c.size.height * 0.9).floorToDouble()),
        );
        for (final name in <String>['year', 'month', 'day', 'hour', 'minute']) {
          expect(
            _wheel(name).hitTestable(),
            findsOneWidget,
            reason: '${c.size} ${c.locale} ${c.scale} $name',
          );
        }
        expect(
          find
              .byKey(const ValueKey<String>('dateTimeWheel.cancel'))
              .hitTestable(),
          findsOneWidget,
        );
        expect(
          find
              .byKey(const ValueKey<String>('dateTimeWheel.confirm'))
              .hitTestable(),
          findsOneWidget,
        );
        _expectNoOverflow(tester);
        await _closeByCancel(tester, hostKey);
      }
    },
  );

  testWidgets('英文无 AM/PM 且小时列为 24 小时制 00–23', (tester) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        locale: const Locale('en'),
        textScale: 2.0,
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 0, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(find.text('Select date & time'), findsOneWidget);
    expect(_columnValue(tester, 'hour'), '00');

    // 小时列恰好 24 项（00–23），没有 AM/PM。
    final hourWheel = tester.widget<ListWheelScrollView>(_wheel('hour'));
    expect(hourWheel.childDelegate.estimatedChildCount, 24);
    expect(find.textContaining(RegExp(r'AM|PM|上午|下午')), findsNothing);

    // 下边界停住。
    await _step(tester, 'hour', -1);
    expect(_columnValue(tester, 'hour'), '00');
    // 拖到最底再继续拖：仍停在 23。
    await _dragWheel(tester, 'hour', -4000);
    expect(_columnValue(tester, 'hour'), '23');
    await _dragWheel(tester, 'hour', -1000);
    expect(_columnValue(tester, 'hour'), '23');
    expect(find.byKey(_sheetKey), findsOneWidget, reason: '拖到边界不关 sheet');
    // 回到 00 也停住。
    await _dragWheel(tester, 'hour', 4000);
    expect(_columnValue(tester, 'hour'), '00');
    await _dragWheel(tester, 'hour', 1000);
    expect(_columnValue(tester, 'hour'), '00');
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('初值 0/负值/1999/2101 逐列钳位且确认前不改原值', (tester) async {
    _setSurface(tester, const Size(393, 852));

    // 1999-12-31 → 2000-12-31。
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(1999, 12, 31, 23, 59)),
      ),
    );
    await _open(tester, hostKey);
    expect(_columnValue(tester, 'year'), '2000');
    expect(_columnValue(tester, 'month'), '12');
    expect(_columnValue(tester, 'day'), '31');
    expect(_columnValue(tester, 'hour'), '23');
    expect(_columnValue(tester, 'minute'), '59');
    expect(find.textContaining('2000-12-31'), findsOneWidget);
    expect(hostKey.currentState!.hasOutcome, isFalse);

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      hostKey.currentState!.outcome,
      DateTime(2000, 12, 31, 23, 59).millisecondsSinceEpoch,
    );

    // 2101-01-01 → 2100-01-01。
    final hostKey2 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey2, initialMs: _ms(2101, 1, 1, 0, 0)),
      ),
    );
    await _open(tester, hostKey2);
    expect(_columnValue(tester, 'year'), '2100');
    expect(_columnValue(tester, 'month'), '01');
    expect(_columnValue(tester, 'day'), '01');
    await _closeByCancel(tester, hostKey2);

    // 0 / 负值回退到当前时间，不显示 1970。
    for (final raw in <int>[_initialMs, -86400000]) {
      final hostKey3 = GlobalKey<_PickerHostState>();
      await tester.pumpWidget(
        _host(
          home: _PickerHost(key: hostKey3, initialMs: raw),
        ),
      );
      final now = DateTime.now();
      await _open(tester, hostKey3);
      expect(_columnValue(tester, 'year'), now.year.toString());
      expect(find.textContaining('1970'), findsNothing);
      await _closeByCancel(tester, hostKey3);
    }
  });

  testWidgets('五列独立滑动均改值且不关 sheet；竖滑不触发退场', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 6, 15, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(hostKey.currentState!.closingCount, 0);

    final before = <String, String>{
      for (final n in <String>['year', 'month', 'day', 'hour', 'minute'])
        n: _columnValue(tester, n),
    };
    for (final name in <String>['year', 'month', 'day', 'hour', 'minute']) {
      await _dragWheel(tester, name, -150);
      expect(_columnValue(tester, name), isNot(before[name]), reason: name);
      expect(
        find.byKey(_sheetKey),
        findsOneWidget,
        reason: '$name 拖动后 sheet 仍在',
      );
    }
    expect(hostKey.currentState!.closingCount, 0);
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('年月变化钳位日列：1/31→2/28、闰年 2/29→平年 2/28', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 1, 31, 10, 0)),
      ),
    );
    await _open(tester, hostKey);
    expect(_columnValue(tester, 'day'), '31');

    await _step(tester, 'month', 1);
    expect(_columnValue(tester, 'month'), '02');
    expect(_columnValue(tester, 'day'), '28');
    expect(find.textContaining('2026-02-28 周六 10:00'), findsOneWidget);
    // 时/分保持。
    expect(_columnValue(tester, 'hour'), '10');
    expect(_columnValue(tester, 'minute'), '00');
    await _closeByCancel(tester, hostKey);

    final hostKey2 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey2, initialMs: _ms(2024, 2, 29, 8, 7)),
      ),
    );
    await _open(tester, hostKey2);
    expect(_columnValue(tester, 'day'), '29');
    await _step(tester, 'year', 1);
    expect(_columnValue(tester, 'year'), '2025');
    expect(_columnValue(tester, 'day'), '28');
    expect(_columnValue(tester, 'hour'), '08');
    expect(_columnValue(tester, 'minute'), '07');
    await _closeByCancel(tester, hostKey2);
  });

  testWidgets(
    'TalkBack 语义：value/increasedValue/decreasedValue 与 onIncrease/onDecrease',
    (tester) async {
      _setSurface(tester, const Size(393, 852));
      final hostKey = GlobalKey<_PickerHostState>();
      await tester.pumpWidget(
        _host(
          home: _PickerHost(key: hostKey, initialMs: _ms(2026, 6, 15, 14, 5)),
        ),
      );
      await _open(tester, hostKey);

      final hour = _column(tester, 'hour').properties;
      expect(hour.label, '时');
      expect(hour.value, '14');
      expect(hour.increasedValue, '15');
      expect(hour.decreasedValue, '13');
      expect(hour.onIncrease, isNotNull);
      expect(hour.onDecrease, isNotNull);

      hour.onIncrease!();
      await tester.pumpAndSettle();
      expect(_columnValue(tester, 'hour'), '15');
      expect(_column(tester, 'hour').properties.decreasedValue, '14');
      _column(tester, 'hour').properties.onDecrease!();
      await tester.pumpAndSettle();
      expect(_columnValue(tester, 'hour'), '14');

      // 分钟补零与单位独立 key。
      final minute = _column(tester, 'minute').properties;
      expect(minute.label, '分');
      expect(minute.value, '05');
      expect(minute.increasedValue, '06');
      expect(minute.decreasedValue, '04');

      // 五列各有独立单位语义节点。
      for (final entry in <String, String>{
        'year': '年',
        'month': '月',
        'day': '日',
        'hour': '时',
        'minute': '分',
      }.entries) {
        final semantics = tester.widget<Semantics>(
          find.byKey(ValueKey<String>('dateTimeWheel.header.${entry.key}')),
        );
        expect(semantics.properties.label, entry.value);
      }
      await _closeByCancel(tester, hostKey);
    },
  );

  testWidgets('英文列头语义为完整 Year/Month/Day/Hour/Minute', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        locale: const Locale('en'),
        textScale: 2.0,
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 6, 15, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    for (final entry in <String, String>{
      'year': 'Year',
      'month': 'Month',
      'day': 'Day',
      'hour': 'Hour',
      'minute': 'Minute',
    }.entries) {
      final semantics = tester.widget<Semantics>(
        find.byKey(ValueKey<String>('dateTimeWheel.header.${entry.key}')),
      );
      expect(semantics.properties.label, entry.value);
      expect(_column(tester, entry.key).properties.label, entry.value);
    }
    // 列头视觉文本均在 FittedBox(scaleDown) 内。
    for (final entry in <String, String>{
      'year': 'Year',
      'month': 'Month',
      'day': 'Day',
      'hour': 'Hour',
      'minute': 'Minute',
    }.entries) {
      final textFinder = find.descendant(
        of: find.byKey(ValueKey<String>('dateTimeWheel.header.${entry.key}')),
        matching: find.text(entry.value),
      );
      expect(textFinder, findsOneWidget);
      final fitted = tester.widget<FittedBox>(
        find.ancestor(of: textFinder, matching: find.byType(FittedBox)).first,
      );
      expect(fitted.fit, BoxFit.scaleDown);
    }
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('预览与按钮文字 2.0x 在 FittedBox(scaleDown) 内不裁切', (tester) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        locale: const Locale('en'),
        textScale: 2.0,
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    final previewText = find.descendant(
      of: find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
      matching: find.byType(Text),
    );
    expect(previewText, findsOneWidget);
    expect(
      find.ancestor(of: previewText, matching: find.byType(FittedBox)),
      findsWidgets,
    );
    for (final key in <String>[
      'dateTimeWheel.cancel',
      'dateTimeWheel.confirm',
    ]) {
      final label = find.descendant(
        of: find.byKey(ValueKey<String>(key)),
        matching: find.byType(Text),
      );
      expect(label, findsOneWidget);
      final box = tester.widget<FittedBox>(
        find.ancestor(of: label, matching: find.byType(FittedBox)).first,
      );
      expect(box.fit, BoxFit.scaleDown);
    }
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.preview')),
      findsOneWidget,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('确认写分钟整点毫秒且等 route.completed 才返回；取消/关闭/遮罩/返回为 null', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey);
    expect(hostKey.currentState!.closingCount, 0);
    expect(hostKey.currentState!.completed, isFalse);

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pump();
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.completed, isFalse, reason: '反向动画未结束不返回');
    await tester.pump(const Duration(milliseconds: 120));
    expect(hostKey.currentState!.completed, isFalse);
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.completed, isTrue);
    expect(
      hostKey.currentState!.outcome,
      DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
    );
    expect(hostKey.currentState!.outcome! % 60000, 0);
    expect(find.text('base-page'), findsOneWidget);
    expect(find.byKey(_sheetKey), findsNothing);

    // 取消：null，原值不写回。
    final hostKey2 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey2,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey2);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pump();
    expect(hostKey2.currentState!.closingCount, 1);
    expect(hostKey2.currentState!.completed, isFalse);
    await tester.pumpAndSettle();
    expect(hostKey2.currentState!.outcome, isNull);
    expect(hostKey2.currentState!.completed, isTrue);

    // 关闭按钮：null。
    final hostKey3 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey3,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey3);
    await tester.tap(find.byKey(const ValueKey<String>('dateTimeWheel.close')));
    await tester.pump();
    expect(hostKey3.currentState!.closingCount, 1);
    await tester.pumpAndSettle();
    expect(hostKey3.currentState!.outcome, isNull);
    expect(hostKey3.currentState!.completed, isTrue);

    // 遮罩点击：null 且只触发一次 onClosing。
    final hostKey4 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey4,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey4);
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(hostKey4.currentState!.closingCount, 1);
    expect(hostKey4.currentState!.completed, isFalse);
    await tester.pumpAndSettle();
    expect(hostKey4.currentState!.outcome, isNull);
    expect(hostKey4.currentState!.closingCount, 1);
    expect(find.text('base-page'), findsOneWidget);

    // 系统返回：null，只触发一次 onClosing，不误 pop 底层页。
    final hostKey5 = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey5,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey5);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(hostKey5.currentState!.closingCount, 1);
    await tester.pumpAndSettle();
    expect(hostKey5.currentState!.outcome, isNull);
    expect(hostKey5.currentState!.closingCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('transparentBarrier 遮罩透明但仍拦截并返回 null', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          transparentBarrier: true,
        ),
      ),
    );
    await _open(tester, hostKey);
    // 透明 barrier 用 ModalBarrier（不绘制颜色）而不是 AnimatedModalBarrier。
    expect(find.byType(ModalBarrier), findsWidgets);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.completed, isTrue);
  });

  testWidgets('首次遮罩不 pop：route 门交 controller，closing 先于唯一 didPop', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final reasons = <DateTimeWheelExitReason>[];
    final controller = _RecordingExitController(
      sessionId: 0,
      onTryRequest: reasons.add,
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
          controllerFactory: () => controller,
        ),
      ),
    );
    await _open(tester, hostKey);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);

    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(reasons, <DateTimeWheelExitReason>[DateTimeWheelExitReason.barrier]);
    expect(hostKey.currentState!.closingCount, 1);
    expect(controller.closingSent, isTrue);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);
    expect(events, <String>['closing']);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(controller.popGate.value, isTrue);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(events, <String>['closing', 'didPop']);
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.completed, isTrue);
    expect(find.byKey(_sheetKey), findsNothing);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('首次系统 BACK 不 pop：route 门交 controller，closing 先于唯一 didPop', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final reasons = <DateTimeWheelExitReason>[];
    final controller = _RecordingExitController(
      sessionId: 0,
      onTryRequest: reasons.add,
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
          controllerFactory: () => controller,
        ),
      ),
    );
    await _open(tester, hostKey);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(reasons, <DateTimeWheelExitReason>[DateTimeWheelExitReason.back]);
    expect(hostKey.currentState!.closingCount, 1);
    expect(controller.closingSent, isTrue);
    expect(controller.popGate.value, isFalse);
    expect(observer.popCount, 0);
    expect(events, <String>['closing']);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(controller.popGate.value, isTrue);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(events, <String>['closing', 'didPop']);
    expect(hostKey.currentState!.outcome, isNull);
    expect(find.byKey(_sheetKey), findsNothing);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('反向动画中重复遮罩/BACK/旋转不增信号或 pop，底层路由仍在', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pump();
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);
    expect(controller.popGate.value, isFalse);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(10, 10));
    await tester.binding.handlePopRoute();
    tester.view.physicalSize = const Size(852, 393);
    await tester.pump(const Duration(milliseconds: 100));
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);
    expect(events, <String>['closing']);
    expect(controller.popGate.value, isFalse);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(events, <String>['closing', 'didPop']);
    expect(
      hostKey.currentState!.outcome,
      DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
    );
    expect(find.byKey(_sheetKey), findsNothing);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('入场 onShown 仅在 animation 首次 completed 时一次；onInteractive 首帧一次', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 1, 12, 30)),
      ),
    );
    hostKey.currentState!.open();
    await tester.pump();
    expect(hostKey.currentState!.interactiveCount, 1);
    expect(hostKey.currentState!.shownCount, 0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(hostKey.currentState!.shownCount, 0);
    await tester.pump(const Duration(milliseconds: 250));
    expect(hostKey.currentState!.shownCount, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(hostKey.currentState!.shownCount, 1);
    expect(hostKey.currentState!.interactiveCount, 1);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('animation 注册时已 completed（零时长）也立即触发 onShown 恰好一次', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    var shownCount = 0;
    await tester.pumpWidget(
      _host(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                key: const ValueKey<String>('test.open'),
                onPressed: () {
                  final controller = DateTimeWheelExitController(sessionId: 0);
                  showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    useSafeArea: false,
                    sheetAnimationStyle: AnimationStyle.noAnimation,
                    builder: (BuildContext sheetContext) => DateTimeWheelSheet(
                      initialMs: _ms(2026, 12, 1, 12, 30),
                      exitController: controller,
                      onShown: () => shownCount += 1,
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey<String>('test.open')));
    await tester.pump();
    await tester.pump();
    expect(shownCount, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(shownCount, 1);
  });

  testWidgets('requestExit：markReady 前排队，就绪后只发一次 closing/maybePop，重复请求忽略', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 1, 12, 30)),
      ),
    );
    final future = hostKey.currentState!.open();
    final controller = hostKey.currentState!.controller!;
    // 首帧前：route 已推入但 sheet 尚未 build/markReady，只排队。
    final pending = controller.requestExit(DateTimeWheelExitReason.back);
    expect(controller.closingSent, isFalse);
    expect(controller.popInFlight, isFalse);
    expect(controller.hasPendingExit, isTrue);
    expect(controller.pendingReason, DateTimeWheelExitReason.back);
    expect(hostKey.currentState!.closingCount, 0);

    await tester.pump();
    // 首帧 post-frame：bindRoute + markReady 冲刷唯一待办。
    expect(controller.isReady, isTrue);
    expect(controller.closingSent, isTrue);
    expect(controller.popInFlight, isTrue);
    expect(controller.hasPendingExit, isFalse);
    expect(hostKey.currentState!.closingCount, 1);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    await pending;
    expect(hostKey.currentState!.completed, isTrue);
    expect(hostKey.currentState!.closingCount, 1);
    expect(find.text('base-page'), findsOneWidget);

    // 退场后再次请求共享同一 Future，不重发 closing、不误 pop。
    unawaited(controller.requestExit(DateTimeWheelExitReason.cancel));
    expect(hostKey.currentState!.closingCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('首帧前旋转在 markReady 前排队，就绪后只退场一次', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final attempts = <DateTimeWheelExitReason>[];
    final queuedBeforeReady = <DateTimeWheelExitReason>[];
    late _RecordingExitController controller;
    controller = _RecordingExitController(
      sessionId: 0,
      onTryRequest: attempts.add,
      onAccepted: (DateTimeWheelExitReason reason, bool accepted) {
        if (accepted && !controller.isReady) {
          expect(controller.hasPendingExit, isTrue);
          expect(controller.pendingReason, DateTimeWheelExitReason.rotation);
          queuedBeforeReady.add(reason);
        }
      },
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          controllerFactory: () => controller,
        ),
      ),
    );
    final future = hostKey.currentState!.open();
    expect(controller.isReady, isFalse);
    // open() 同步捕获竖屏 launch 快照；首帧构建前已横屏，发现旋转并先排队。
    tester.view.physicalSize = const Size(852, 393);
    await tester.pump();
    expect(controller.isReady, isTrue);
    expect(attempts.first, DateTimeWheelExitReason.rotation);
    expect(queuedBeforeReady, <DateTimeWheelExitReason>[
      DateTimeWheelExitReason.rotation,
    ]);
    expect(hostKey.currentState!.closingCount, 1);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.closingCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('requestExit 重复调用与 confirm 后旋转/重复 BACK 不二次 closing/maybePop', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 1, 12, 30)),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;

    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pump();
    expect(hostKey.currentState!.closingCount, 1);
    // 反向动画中重复请求（含旋转原因）全部被 one-shot 门忽略。
    unawaited(controller.requestExit(DateTimeWheelExitReason.cancel));
    unawaited(controller.requestExit(DateTimeWheelExitReason.rotation));
    unawaited(controller.requestExit(DateTimeWheelExitReason.back));
    tester.view.physicalSize = const Size(852, 393);
    await tester.pump(const Duration(milliseconds: 100));
    expect(hostKey.currentState!.closingCount, 1);
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.outcome, isNull);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('invalidate 丢弃待办、不误 pop；旧 controller 不关新 route', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 1, 12, 30)),
      ),
    );
    hostKey.currentState!.open();
    final controller = hostKey.currentState!.controller!;
    controller.requestExit(DateTimeWheelExitReason.back);
    controller.invalidate();
    expect(controller.pendingReason, isNull);
    await tester.pump();
    await tester.pump();
    expect(controller.closingSent, isFalse);
    expect(controller.popInFlight, isFalse);
    expect(hostKey.currentState!.closingCount, 0);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);
    // 清理现场：手动关闭。
    Navigator.of(tester.element(find.byKey(_sheetKey))).pop();
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 0);
    expect(hostKey.currentState!.completed, isTrue);
  });

  testWidgets('!isCurrent 忽略 requestExit，不误 pop 上层 route，不替换绑定', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 1, 12, 30)),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    final sheetRoute = controller.route!;

    // 上层推一个 dialog，sheet 不再是 current route。
    BuildContext? dialogContext;
    final dialogFuture = showDialog<void>(
      context: tester.element(find.byKey(_sheetKey)),
      builder: (BuildContext context) {
        dialogContext = context;
        return const AlertDialog(content: Text('covered'));
      },
    );
    await tester.pumpAndSettle();
    expect(find.text('covered'), findsOneWidget);
    final dialogRoute = ModalRoute.of(dialogContext!)!;
    expect(dialogRoute, isNot(same(sheetRoute)));
    expect(sheetRoute.isCurrent, isFalse);

    // 尝试绑定不同 route：拒绝；仍保留原 sheet route 身份。
    var otherClosing = 0;
    controller.bindRoute(dialogRoute, onClosing: () => otherClosing += 1);
    expect(controller.route, same(sheetRoute));
    // 此时 requestExit 被忽略：不误 pop dialog 或底层页。
    unawaited(controller.requestExit(DateTimeWheelExitReason.cancel));
    await tester.pump();
    expect(controller.closingSent, isFalse);
    expect(hostKey.currentState!.closingCount, 0);
    expect(otherClosing, 0);
    expect(find.text('covered'), findsOneWidget);

    // 关掉 dialog，sheet 重新 current；再取消只关 sheet，底层页仍在。
    Navigator.of(dialogContext!).pop();
    await dialogFuture;
    await tester.pumpAndSettle();
    expect(find.byKey(_sheetKey), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.outcome, isNull);
    expect(find.text('base-page'), findsOneWidget);
    expect(controller.route, same(sheetRoute));
  });

  testWidgets('!isCurrent 时确认被拒绝，不提交结果也不 pop 上层 route', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    final sheetRoute = controller.route!;
    BuildContext? dialogContext;
    final dialogFuture = showDialog<void>(
      context: tester.element(find.byKey(_sheetKey)),
      builder: (BuildContext context) {
        dialogContext = context;
        return const AlertDialog(content: Text('covered'));
      },
    );
    await tester.pumpAndSettle();
    expect(sheetRoute.isCurrent, isFalse);
    final popBefore = observer.popCount;

    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    confirm.onPressed!.call();
    await tester.pump();
    expect(controller.closingSent, isFalse);
    expect(hostKey.currentState!.closingCount, 0);
    expect(observer.popCount, popBefore);
    expect(find.text('covered'), findsOneWidget);
    expect(find.byKey(_sheetKey), findsOneWidget);

    Navigator.of(dialogContext!).pop();
    await dialogFuture;
    await tester.pumpAndSettle();
    expect(observer.popCount, popBefore + 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, popBefore + 2);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('门已置位时确认被拒绝，仍返回原取消结果且不二次 pop', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')),
    );
    await tester.pump();
    expect(controller.closingSent, isTrue);
    expect(observer.popCount, 0);

    _column(tester, 'minute').properties.onIncrease!.call();
    final confirm = tester.widget<FilledButton>(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    confirm.onPressed!.call();
    await tester.pump(const Duration(milliseconds: 80));
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);
    expect(find.byKey(_sheetKey), findsOneWidget);

    await tester.pumpAndSettle();
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('门已置位时二次确认不改写已接受结果且不二次 pop', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    await _step(tester, 'minute', 1);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pump();
    expect(controller.closingSent, isTrue);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);

    _column(tester, 'minute').properties.onIncrease!.call();
    tester
        .widget<FilledButton>(
          find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
        )
        .onPressed!
        .call();
    await tester.pump(const Duration(milliseconds: 80));
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);

    await tester.pumpAndSettle();
    expect(
      hostKey.currentState!.outcome,
      DateTime(2026, 12, 1, 12, 31).millisecondsSinceEpoch,
    );
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('onClosing 后 controller 失效则不 pop，外部清理才关闭', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
          onClosingAction: () => hostKey.currentState!.controller!.invalidate(),
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pump();
    expect(controller.isInvalidated, isTrue);
    expect(controller.closingSent, isTrue);
    expect(controller.popInFlight, isFalse);
    expect(controller.popGate.value, isFalse);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 0);
    expect(events, <String>['closing']);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);

    Navigator.of(tester.element(find.byKey(_sheetKey))).pop();
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, 1);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('onClosing 后 sheet 非当前 route 则不 pop，上层与底层 route 都保留', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final events = <String>[];
    final observer = _PopLogObserver(events);
    final hostKey = GlobalKey<_PickerHostState>();
    BuildContext? dialogContext;
    late Future<void> dialogFuture;
    await tester.pumpWidget(
      _host(
        navigatorObservers: <NavigatorObserver>[observer],
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30),
          eventLog: events,
          onClosingAction: () {
            if (dialogContext != null) return;
            dialogFuture = showDialog<void>(
              context: tester.element(find.byKey(_sheetKey)),
              builder: (BuildContext context) {
                dialogContext = context;
                return const AlertDialog(content: Text('overlay'));
              },
            );
          },
        ),
      ),
    );
    await _open(tester, hostKey);
    final controller = hostKey.currentState!.controller!;
    final popBefore = observer.popCount;
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pumpAndSettle();
    expect(controller.route!.isCurrent, isFalse);
    expect(controller.closingSent, isTrue);
    expect(controller.popInFlight, isFalse);
    expect(controller.popGate.value, isFalse);
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, popBefore);
    expect(events, <String>['closing']);
    expect(find.text('overlay'), findsOneWidget);
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(find.text('base-page'), findsOneWidget);

    Navigator.of(dialogContext!).pop();
    await dialogFuture;
    await tester.pumpAndSettle();
    expect(observer.popCount, popBefore + 1);
    expect(find.byKey(_sheetKey), findsOneWidget);
    Navigator.of(tester.element(find.byKey(_sheetKey))).pop();
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(observer.popCount, popBefore + 2);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('打开中真实 size/方向变化经 controller 取消返回 null；非旋转 metrics 不关闭', (
    tester,
  ) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey);
    expect(hostKey.currentState!.interactiveCount, 1);
    expect(hostKey.currentState!.shownCount, 1);

    // 仅 viewPadding 变化（size/方向未变）不关闭。
    tester.view.viewPadding = const FakeViewPadding(top: 24);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(_sheetKey), findsOneWidget);
    expect(hostKey.currentState!.closingCount, 0);

    // 真实方向变化：按取消退场，返回 null。
    tester.view.physicalSize = const Size(852, 393);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byKey(_sheetKey), findsNothing);
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.outcome, isNull);
    expect(hostKey.currentState!.completed, isTrue);
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('确认后反向动画中旋转保持 picked 终态，不二次 closing', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(
          key: hostKey,
          initialMs: _ms(2026, 12, 1, 12, 30, 45, 678),
        ),
      ),
    );
    await _open(tester, hostKey);
    await tester.tap(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')),
    );
    await tester.pump();
    expect(hostKey.currentState!.closingCount, 1);
    expect(hostKey.currentState!.completed, isFalse);

    tester.view.physicalSize = const Size(852, 393);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pumpAndSettle();
    expect(hostKey.currentState!.closingCount, 1);
    expect(
      hostKey.currentState!.outcome,
      DateTime(2026, 12, 1, 12, 30).millisecondsSinceEpoch,
    );
    expect(find.text('base-page'), findsOneWidget);
  });

  testWidgets('setState 后关闭再开重新按新方向捕获 viewPadding 快照', (tester) async {
    _setSurface(
      tester,
      const Size(320, 568),
      viewPadding: const EdgeInsets.only(top: 24, bottom: 48),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    expect(tester.getSize(find.byKey(_sheetKey)).height, 509);
    await _closeByCancel(tester, hostKey);

    // 切到横屏 cutout 后重开：新快照生效（288dp）。
    tester.view.physicalSize = const Size(568, 320);
    tester.view.viewPadding = const FakeViewPadding(
      left: 24,
      right: 24,
      bottom: 48,
    );
    await tester.pumpAndSettle();
    await _open(tester, hostKey);
    final rect = tester.getRect(find.byKey(_sheetKey));
    expect(rect.width, 568);
    expect(rect.height, 288);
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('IME 打开时整块上移让位且不溢出', (tester) async {
    _setSurface(
      tester,
      const Size(393, 852),
      viewInsets: const EdgeInsets.only(bottom: 320),
    );
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    final sheetRect = tester.getRect(find.byKey(_sheetKey));
    expect(sheetRect.bottom, lessThanOrEqualTo(852 - 320));
    expect(sheetRect.height, lessThanOrEqualTo((852 * 0.9).floorToDouble()));
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.cancel')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('dateTimeWheel.confirm')).hitTestable(),
      findsOneWidget,
    );
    _expectNoOverflow(tester);
    await _closeByCancel(tester, hostKey);
  });

  testWidgets('控制器 bindRoute 同一 route 幂等、不同 route 拒绝', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final controller = DateTimeWheelExitController(sessionId: 7);
    expect(controller.sessionId, 7);
    expect(controller.route, isNull);

    final hostKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: hostKey,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        locale: const Locale('zh'),
        home: const Scaffold(body: Text('home')),
      ),
    );
    BuildContext? firstContext;
    BuildContext? secondContext;
    ModalRoute<dynamic>? firstRoute;
    ModalRoute<dynamic>? secondRoute;
    unawaited(
      showModalBottomSheet<void>(
        context: hostKey.currentContext!,
        builder: (BuildContext context) {
          firstContext = context;
          firstRoute = ModalRoute.of(context);
          return const SizedBox(height: 100, child: Text('first'));
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(firstContext, isNotNull);
    expect(firstRoute, isNotNull);
    var closingA = 0;
    controller.bindRoute(firstRoute!, onClosing: () => closingA += 1);
    expect(controller.route, same(firstRoute));
    // 同一 route 幂等，不覆盖/重复注册。
    controller.bindRoute(firstRoute!, onClosing: () => closingA += 100);
    expect(controller.route, same(firstRoute));

    unawaited(
      showModalBottomSheet<void>(
        context: hostKey.currentContext!,
        builder: (BuildContext context) {
          secondContext = context;
          secondRoute = ModalRoute.of(context);
          return const SizedBox(height: 100, child: Text('second'));
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(secondRoute, isNotNull);
    expect(secondRoute, isNot(same(firstRoute)));
    var closingB = 0;
    controller.bindRoute(secondRoute!, onClosing: () => closingB += 1);
    expect(controller.route, same(firstRoute));
    // 当前 route 是 second；first 的 controller 不得误 pop。
    controller.markReady();
    unawaited(controller.requestExit(DateTimeWheelExitReason.cancel));
    expect(closingA, 0);
    expect(closingB, 0);
    expect(find.text('second'), findsOneWidget);
    expect(find.text('home'), findsOneWidget);

    Navigator.of(secondContext!).pop();
    await tester.pumpAndSettle();
    Navigator.of(firstContext!).pop();
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('中文单位语义与 24 小时制标题一致（l10n 不借图表明细页签）', (tester) async {
    _setSurface(tester, const Size(393, 852));
    final hostKey = GlobalKey<_PickerHostState>();
    await tester.pumpWidget(
      _host(
        locale: const Locale('zh'),
        home: _PickerHost(key: hostKey, initialMs: _ms(2026, 12, 21, 14, 5)),
      ),
    );
    await _open(tester, hostKey);
    const zh = RstarStringsZh();
    expect(zh.dateTimePickerTitle, '选择日期时间');
    expect(find.text(zh.dateTimePickerTitle), findsOneWidget);
    for (final unit in <String>[
      zh.dateTimeYearUnit,
      zh.dateTimeMonthUnit,
      zh.dateTimeDayUnit,
      zh.dateTimeHourUnit,
      zh.dateTimeMinuteUnit,
    ]) {
      expect(find.text(unit), findsWidgets);
    }
    expect(find.text(zh.cancel), findsOneWidget);
    expect(find.text(zh.ok), findsOneWidget);
    await _closeByCancel(tester, hostKey);
  });
}
