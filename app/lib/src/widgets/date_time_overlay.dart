// 自动记账悬浮窗时间选择器（Item 73B）：零参次入口 + 透明 Flutter overlay 应用。
//
// 原生宿主（AccessibilityService 窗口内）负责唯一的 32% scrim 与透明 FlutterView；
// Dart 侧只画透明 ModalBarrier 与同一日期时间滚轮卡片，会话状态按 generation/token
// 与阶段门收口，避免旧 route Future/迟到通道消息影响新会话。
library;

import 'dart:async';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:material_ui/material_ui.dart';

import '../design/theme.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import 'date_time_wheel_picker.dart';

/// 原生宿主 ↔ Dart overlay 的 MethodChannel 名称。
const String dateTimeOverlayChannelName = 'rstar/date_time_overlay';

/// 测试钩子：overlay 在推 route 前创建并持有 controller 时回调。
@visibleForTesting
void Function(int sessionId, DateTimeWheelExitController controller)?
debugDateTimeOverlayControllerCreated;

/// 测试钩子：overlay 即将调用共享 `showDateTimeWheelPicker` 时回调。
@visibleForTesting
void Function(int sessionId, DateTimeWheelExitController controller)?
debugDateTimeOverlayShowPicker;

/// 与 Kotlin `PanelTime.normalizeLang` / `RstarStrings.fromTag` 同源的语言归一。
///
/// null/空串（trim 后）→ `zh`，小写以 `zh` 开头 → `zh`，其它（含 `en*` 与未知）→ `en`。
String normalizeLang(String? tag) {
  if (tag == null) return 'zh';
  final trimmed = tag.trim();
  if (trimmed.isEmpty) return 'zh';
  return trimmed.toLowerCase().startsWith('zh') ? 'zh' : 'en';
}

/// 零参次入口（AOT 由 `main.dart` 的 `@pragma('vm:entry-point')` 保留）。
void runDateTimeOverlayMain() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DateTimeOverlayApp());
}

enum _OverlayPhase { idle, launching, interactive, closing }

class _OverlayArgs {
  const _OverlayArgs({
    required this.sessionId,
    required this.initialMs,
    required this.lang,
    required this.swapAmountColors,
    required this.dark,
    required this.insetFallback,
  });

  factory _OverlayArgs.fromMap(Map<Object?, Object?> raw) {
    final sessionId = _asInt(raw['sessionId']);
    final initialMs = _asInt(raw['initialMs']);
    final lang = raw['lang'] is String ? raw['lang'] as String : '';
    final swap = raw['swapAmountColors'];
    final dark = raw['dark'];
    final insetsRaw = raw['insetsDp'];
    var left = 0.0;
    var top = 0.0;
    var right = 0.0;
    var bottom = 0.0;
    if (insetsRaw is Map) {
      left = _asDouble(insetsRaw['left']);
      top = _asDouble(insetsRaw['top']);
      right = _asDouble(insetsRaw['right']);
      bottom = _asDouble(insetsRaw['bottom']);
    }
    return _OverlayArgs(
      sessionId: sessionId,
      initialMs: initialMs,
      lang: lang,
      swapAmountColors: swap is bool ? swap : true,
      dark: dark is bool ? dark : false,
      insetFallback: EdgeInsets.fromLTRB(left, top, right, bottom),
    );
  }

  final int sessionId;
  final int initialMs;
  final String lang;
  final bool swapAmountColors;
  final bool dark;
  final EdgeInsets insetFallback;

  static int _asInt(Object? value) {
    if (value is num) return value.toInt();
    return 0;
  }

  static double _asDouble(Object? value) {
    if (value is num) return value.toDouble();
    return 0;
  }
}

/// 悬浮窗 Dart 应用：每个 engine 启动一次，跨会话复用，按 `sessionId` 重建 keyed MaterialApp。
class DateTimeOverlayApp extends StatefulWidget {
  const DateTimeOverlayApp({
    super.key,
    this.channel = const MethodChannel(dateTimeOverlayChannelName),
    this.navigatorObservers = const <NavigatorObserver>[],
  });

  final MethodChannel channel;
  final List<NavigatorObserver> navigatorObservers;

  @override
  State<DateTimeOverlayApp> createState() => _DateTimeOverlayAppState();
}

class _DateTimeOverlayAppState extends State<DateTimeOverlayApp>
    with WidgetsBindingObserver {
  int _currentSessionId = 0;
  int _generation = 0;
  _OverlayPhase _phase = _OverlayPhase.idle;
  Object? _pendingToken;
  bool _hasRoute = false;
  DateTimeWheelExitController? _activeExitController;
  _OverlayArgs? _args;
  GlobalKey<NavigatorState>? _navigatorKey;
  Size? _launchSize;
  Orientation? _launchOrientation;
  bool _overlayReadySent = false;
  bool _metricsCheckScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.channel.setMethodCallHandler(_handleHostCall);
    _sendOverlayReadyOnce();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _activeExitController?.invalidate();
    _activeExitController = null;
    widget.channel.setMethodCallHandler(null);
    super.dispose();
  }

  void _sendOverlayReadyOnce() {
    if (_overlayReadySent) return;
    _overlayReadySent = true;
    unawaited(_invoke('overlayReady'));
  }

  Future<void> _invoke(String method, [Map<String, Object?>? args]) async {
    try {
      await widget.channel.invokeMethod<void>(method, args);
    } catch (_) {
      // Host removal during shutdown can race an in-flight message; state guards
      // prevent a later session from consuming any stale reply.
    }
  }

  Future<Object?> _handleHostCall(MethodCall call) async {
    switch (call.method) {
      case 'open':
        final raw = call.arguments;
        if (raw is Map) {
          _handleOpen(Map<Object?, Object?>.from(raw));
        }
      case 'back':
        _handleBack(_sessionIdOf(call.arguments));
      case 'abort':
        _handleAbort(_sessionIdOf(call.arguments));
    }
    return null;
  }

  int _sessionIdOf(Object? args) {
    if (args is Map) {
      final value = args['sessionId'];
      if (value is num) return value.toInt();
    }
    return 0;
  }

  void _handleOpen(Map<Object?, Object?> raw) {
    final args = _OverlayArgs.fromMap(raw);
    if (args.sessionId <= 0) return;
    _activeExitController?.invalidate();
    _generation += 1;
    final generation = _generation;
    final token = Object();
    _pendingToken = token;
    _currentSessionId = args.sessionId;
    _args = args;
    _phase = _OverlayPhase.launching;
    _hasRoute = false;
    _activeExitController = null;
    _navigatorKey = GlobalKey<NavigatorState>();
    final size = _viewSize();
    _launchSize = size;
    _launchOrientation = _orientationOf(size);
    if (mounted) setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _launchIfCurrent(args.sessionId, generation, token);
    });
  }

  Size _viewSize() {
    final view = View.of(context);
    final dpr = view.devicePixelRatio;
    if (dpr <= 0) return Size.zero;
    return Size(view.physicalSize.width / dpr, view.physicalSize.height / dpr);
  }

  Orientation _orientationOf(Size size) =>
      size.width > size.height ? Orientation.landscape : Orientation.portrait;

  void _launchIfCurrent(int sessionId, int generation, Object token) {
    if (!mounted) return;
    if (generation != _generation ||
        sessionId != _currentSessionId ||
        !identical(token, _pendingToken) ||
        _phase != _OverlayPhase.launching) {
      return;
    }
    final args = _args;
    final overlayContext = _navigatorKey?.currentState?.overlay?.context;
    if (args == null || overlayContext == null) return;
    final controller = DateTimeWheelExitController(sessionId: sessionId);
    _activeExitController = controller;
    debugDateTimeOverlayControllerCreated?.call(sessionId, controller);
    final strings = RstarStrings.fromTag(normalizeLang(args.lang));
    _hasRoute = true;
    try {
      debugDateTimeOverlayShowPicker?.call(sessionId, controller);
      final future = showDateTimeWheelPicker(
        context: overlayContext,
        initialMs: args.initialMs,
        exitController: controller,
        title: strings.dateTimePickerTitle,
        insetFallback: args.insetFallback,
        transparentBarrier: true,
        onInteractive: () {
          if (generation == _generation &&
              sessionId == _currentSessionId &&
              _phase == _OverlayPhase.launching) {
            _phase = _OverlayPhase.interactive;
            unawaited(
              _invoke('interactive', <String, Object?>{'sessionId': sessionId}),
            );
          }
        },
        onClosing: () => _handleClosingFromPicker(sessionId, generation),
        onShown: () {
          if (generation == _generation &&
              sessionId == _currentSessionId &&
              (_phase == _OverlayPhase.launching ||
                  _phase == _OverlayPhase.interactive)) {
            unawaited(
              _invoke('shown', <String, Object?>{'sessionId': sessionId}),
            );
          }
        },
      );
      unawaited(
        future.then(
          (int? picked) =>
              _handlePickerResult(sessionId, generation, token, picked),
          onError: (Object _, StackTrace _) =>
              _handlePickerError(sessionId, generation, token),
        ),
      );
    } catch (_) {
      _handlePickerError(sessionId, generation, token);
    }
  }

  void _handleClosingFromPicker(int sessionId, int generation) {
    if (generation != _generation || sessionId != _currentSessionId) return;
    if (_phase != _OverlayPhase.launching &&
        _phase != _OverlayPhase.interactive) {
      return;
    }
    _phase = _OverlayPhase.closing;
    unawaited(_invoke('closing', <String, Object?>{'sessionId': sessionId}));
  }

  void _handlePickerResult(
    int sessionId,
    int generation,
    Object token,
    int? picked,
  ) {
    if (generation != _generation ||
        sessionId != _currentSessionId ||
        !identical(token, _pendingToken)) {
      return;
    }
    if (_phase != _OverlayPhase.closing) return;
    _hasRoute = false;
    _activeExitController = null;
    if (picked != null && picked > 0) {
      unawaited(
        _invoke('picked', <String, Object?>{
          'sessionId': sessionId,
          'occurredMs': picked,
        }),
      );
    } else {
      unawaited(
        _invoke('cancelled', <String, Object?>{'sessionId': sessionId}),
      );
    }
    _clearSession();
  }

  void _handlePickerError(int sessionId, int generation, Object token) {
    if (generation != _generation ||
        sessionId != _currentSessionId ||
        !identical(token, _pendingToken)) {
      return;
    }
    _hasRoute = false;
    _activeExitController = null;
    unawaited(_invoke('cancelled', <String, Object?>{'sessionId': sessionId}));
    _clearSession();
  }

  void _handleBack(int sessionId) {
    if (sessionId != _currentSessionId) return;
    if (_phase != _OverlayPhase.launching &&
        _phase != _OverlayPhase.interactive) {
      return;
    }
    if (!_hasRoute) {
      _pendingToken = null;
      _phase = _OverlayPhase.idle;
      unawaited(
        _invoke('cancelled', <String, Object?>{'sessionId': sessionId}),
      );
      _clearSession();
      return;
    }
    final controller = _activeExitController;
    if (controller != null) {
      unawaited(controller.requestExit(DateTimeWheelExitReason.back));
    }
  }

  void _handleAbort(int sessionId) {
    if (sessionId != _currentSessionId) return;
    _activeExitController?.invalidate();
    _pendingToken = null;
    _clearSession();
  }

  void _clearSession() {
    _generation += 1;
    _currentSessionId = 0;
    _pendingToken = null;
    _phase = _OverlayPhase.idle;
    _hasRoute = false;
    _activeExitController = null;
    _args = null;
    _navigatorKey = null;
    _launchSize = null;
    _launchOrientation = null;
    if (mounted) setState(() {});
  }

  @override
  void didChangeMetrics() {
    if (_currentSessionId == 0 || _metricsCheckScheduled) return;
    if (_phase != _OverlayPhase.launching &&
        _phase != _OverlayPhase.interactive) {
      return;
    }
    _metricsCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _metricsCheckScheduled = false;
      if (!mounted || _currentSessionId == 0) return;
      if (_phase != _OverlayPhase.launching &&
          _phase != _OverlayPhase.interactive) {
        return;
      }
      final launchSize = _launchSize;
      if (launchSize == null) return;
      final size = _viewSize();
      final orientation = _orientationOf(size);
      if (size == launchSize && orientation == _launchOrientation) return;
      final sessionId = _currentSessionId;
      if (!_hasRoute) {
        _pendingToken = null;
        _phase = _OverlayPhase.idle;
        unawaited(
          _invoke('cancelled', <String, Object?>{'sessionId': sessionId}),
        );
        _clearSession();
        return;
      }
      final controller = _activeExitController;
      if (controller != null) {
        unawaited(controller.requestExit(DateTimeWheelExitReason.rotation));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final args = _args;
    final navigatorKey = _navigatorKey;
    if (args == null || navigatorKey == null || _currentSessionId == 0) {
      return const SizedBox.shrink();
    }
    final lang = normalizeLang(args.lang);
    final strings = RstarStrings.fromTag(lang);
    return MaterialApp(
      key: ValueKey<int>(_currentSessionId),
      navigatorKey: navigatorKey,
      navigatorObservers: widget.navigatorObservers,
      debugShowCheckedModeBanner: false,
      title: strings.dateTimePickerTitle,
      theme: buildLightTheme(
        swapAmountColors: args.swapAmountColors,
        seedColor: null,
      ),
      darkTheme: buildDarkTheme(
        swapAmountColors: args.swapAmountColors,
        seedColor: null,
      ),
      themeMode: args.dark ? ThemeMode.dark : ThemeMode.light,
      locale: Locale(lang),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      builder: (BuildContext context, Widget? child) {
        return MediaQuery.withClampedTextScaling(
          minScaleFactor: 0.85,
          maxScaleFactor: 2.0,
          child: Material(
            type: MaterialType.transparency,
            child: child ?? const SizedBox.shrink(),
          ),
        );
      },
      home: const Scaffold(
        backgroundColor: Tokens.transparent,
        body: SizedBox.shrink(),
      ),
    );
  }
}
