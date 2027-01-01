// 悬浮记账面板 app：次入口、会话生命周期、rstar/record_panel 协议与主题外观。
// 每 engine 一个实例；每次 open 以 generation/sessionId 重建 keyed MaterialApp，
// 旧会话/迟到消息按 generation 与 sessionId/requestId 丢弃。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:material_ui/material_ui.dart';

import '../../design/theme.dart';
import '../../l10n.dart';
import 'record_panel_controller.dart';
import 'record_panel_gateway.dart';
import 'record_panel_model.dart';
import 'record_panel_page.dart';

/// 次入口运行器（AOT 由 `main.dart` 的 `@pragma('vm:entry-point')` 保留）。
void runRecordPanelMain() {
  WidgetsFlutterBinding.ensureInitialized();
  configurePanelImageCache();
  runApp(const RecordPanelApp());
}

@visibleForTesting
void configurePanelImageCache() {
  final cache = PaintingBinding.instance.imageCache;
  cache.maximumSizeBytes = 8 << 20;
  cache.maximumSize = 40;
}

class _PanelRouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> _routes = <Route<dynamic>>[];

  bool get hasInternalRoute =>
      _routes.any((Route<dynamic> route) => !route.isFirst && route.isActive);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _routes.remove(oldRoute);
    if (newRoute != null) _routes.add(newRoute);
  }
}

/// 悬浮记账面板根应用。
class RecordPanelApp extends StatefulWidget {
  /// 创建面板应用。
  const RecordPanelApp({
    super.key,
    this.gateway,
    this.engineEpoch,
    this.waitForFirstRaster,
    this.closeAnimationDuration = const Duration(milliseconds: 160),
    this.entranceAnimationDuration = const Duration(milliseconds: 300),
  });

  /// 宿主通道（测试可注入 fake）；缺省走 `MethodChannel('rstar/record_panel')`。
  final RecordPanelGateway? gateway;

  /// 本 engine epoch（overlayReady 携带）；缺省取启动时刻微秒。
  final int? engineEpoch;

  /// 首张真实面板 raster 完成信号（测试可注入）；缺省用 timings rasterFinish。
  final Future<void> Function()? waitForFirstRaster;

  /// 退场动画时长；到点后发唯一一次 closeAck。
  final Duration closeAnimationDuration;

  /// 面板上滑入场动画时长；[Duration.zero] 或系统关闭动画时直接落位。
  final Duration entranceAnimationDuration;

  @override
  State<RecordPanelApp> createState() => _RecordPanelAppState();
}

class _RecordPanelAppState extends State<RecordPanelApp>
    with SingleTickerProviderStateMixin {
  late final RecordPanelGateway _gateway;
  late final AnimationController _closeController;
  late final Animation<Offset> _slideAnimation;

  bool _overlayReadySent = false;
  int _generation = 0;
  int _currentSessionId = 0;
  RecordPanelController? _controller;
  GlobalKey<NavigatorState>? _navigatorKey;
  _PanelRouteObserver _routeObserver = _PanelRouteObserver();
  ThemeAppearance _appearance = const ThemeAppearance();
  int? _systemAccent;
  double? _displayHeightDp;
  double _hostImeBottomPx = 0;
  RecordPanelPayloadError? _failureKind;
  bool _closing = false;
  bool _closeAckSent = false;
  bool _interactiveSent = false;
  int _appRequestSeq = 0;
  bool _failureDismissInFlight = false;

  @override
  void initState() {
    super.initState();
    _gateway = widget.gateway ?? MethodChannelRecordPanelGateway();
    _closeController = AnimationController(
      vsync: this,
      duration: widget.closeAnimationDuration,
    );
    _slideAnimation = Tween<Offset>(begin: Offset.zero, end: const Offset(0, 1))
        .animate(
          CurvedAnimation(parent: _closeController, curve: Curves.easeInCubic),
        );
    _gateway.attach(_handleHostCall);
    _sendOverlayReadyOnce();
  }

  @override
  void dispose() {
    _gateway.detach();
    _controller?.dispose();
    _controller = null;
    _closeController.dispose();
    super.dispose();
  }

  // ---- 出站消息（异常一律吞掉，不让宿主拆除竞态杀进程） ----

  void _sendOverlayReadyOnce() {
    if (_overlayReadySent) return;
    _overlayReadySent = true;
    final epoch = widget.engineEpoch ?? DateTime.now().microsecondsSinceEpoch;
    unawaited(_sendOverlayReady(epoch));
  }

  Future<void> _sendOverlayReady(int epoch) async {
    try {
      await _gateway.sendOverlayReady(engineEpoch: epoch);
    } catch (_) {
      // 宿主拆除中，忽略。
    }
  }

  Future<void> _sendInteractive(int sessionId) async {
    try {
      await _gateway.sendInteractive(sessionId: sessionId);
    } catch (_) {
      // 宿主拆除中，忽略。
    }
  }

  Future<void> _sendBackHandled(int sessionId, Object? backToken) async {
    try {
      await _gateway.sendBackHandled(
        sessionId: sessionId,
        backToken: backToken,
      );
    } catch (_) {
      // 宿主拆除中，忽略。
    }
  }

  Future<void> _sendCloseAck(int sessionId) async {
    try {
      await _gateway.sendCloseAck(sessionId: sessionId);
    } catch (_) {
      // 宿主拆除中，忽略。
    }
  }

  // ---- 宿主 → Dart ----

  Future<void> _handleHostCall(
    String method,
    Map<Object?, Object?> args,
  ) async {
    switch (method) {
      case 'open':
        _handleOpen(args);
      case 'back':
        _handleBack(args);
      case 'abort':
        _handleAbort(args);
      case 'close':
        _handleClose(args);
      case 'commandResult':
        _handleCommandResult(args);
      case 'photoResult':
        _handlePhotoResult(args);
      case 'appearanceChanged':
        _handleAppearanceChanged(args);
      case 'insets':
        _handleInsets(args);
    }
  }

  int _asInt(Object? value) => value is num ? value.toInt() : 0;

  double? _asPositiveDouble(Object? value) {
    if (value is! num) return null;
    final parsed = value.toDouble();
    if (!parsed.isFinite || parsed <= 0) return null;
    return parsed;
  }

  void _handleOpen(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0) return;
    RecordPanelPayloadError? failure;
    final openProtocol = args['protocol'];
    final openPayloadVersion = args['payloadVersion'];
    if (openProtocol is num &&
        openProtocol.toInt() != kRecordPanelProtocolVersion) {
      failure = RecordPanelPayloadError.versionMismatch;
    } else if (openPayloadVersion is num &&
        openPayloadVersion.toInt() != kRecordPanelPayloadVersion) {
      failure = RecordPanelPayloadError.versionMismatch;
    }
    final rawJson = args['payloadJson'];
    RecordPanelPayload? payload;
    if (failure == null) {
      if (rawJson is! String || rawJson.trim().isEmpty) {
        failure = RecordPanelPayloadError.invalidPayload;
      } else {
        try {
          payload = RecordPanelPayload.parseJson(rawJson);
        } on RecordPanelPayloadException catch (error) {
          failure = error.kind;
        } catch (_) {
          failure = RecordPanelPayloadError.invalidPayload;
        }
      }
    }

    _generation += 1;
    final generation = _generation;
    _controller?.dispose();
    _controller = null;
    _closeController.stop();
    _closeController.value = 0;
    _currentSessionId = sessionId;
    _navigatorKey = GlobalKey<NavigatorState>();
    _routeObserver = _PanelRouteObserver();
    _closing = false;
    _closeAckSent = false;
    _interactiveSent = false;
    _hostImeBottomPx = 0;
    _displayHeightDp = _asPositiveDouble(args['displayHeightDp']);
    _failureKind = failure;
    _failureDismissInFlight = false;
    if (payload != null) {
      _appearance = payload.appearance;
      _systemAccent = payload.systemAccent;
      _controller = RecordPanelController(
        gateway: _gateway,
        sessionId: sessionId,
        payload: payload,
      );
    } else {
      _appearance = RecordPanelPayload.readAppearance(rawJson);
      _systemAccent = RecordPanelPayload.readSystemAccent(rawJson);
    }
    if (mounted) setState(() {});
    _armInteractiveGate(generation, sessionId);
  }

  void _handleAbort(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    _generation += 1;
    _controller?.dispose();
    _controller = null;
    _closeController.stop();
    _closeController.value = 0;
    _clearSession();
    if (mounted) setState(() {});
  }

  void _clearSession() {
    _currentSessionId = 0;
    _navigatorKey = null;
    _routeObserver = _PanelRouteObserver();
    _appearance = const ThemeAppearance();
    _systemAccent = null;
    _hostImeBottomPx = 0;
    _displayHeightDp = null;
    _failureKind = null;
    _closing = false;
    _closeAckSent = false;
    _interactiveSent = false;
    _failureDismissInFlight = false;
  }

  // ---- interactive 门：首张真实面板 raster 完成后才发一次 ----

  void _armInteractiveGate(int generation, int sessionId) {
    Future<void> wait;
    try {
      wait = widget.waitForFirstRaster != null
          ? widget.waitForFirstRaster!()
          : _defaultWaitForFirstRaster();
    } catch (_) {
      return;
    }
    unawaited(
      wait.then<void>(
        (_) => _handleFirstRaster(generation, sessionId),
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  Future<void> _defaultWaitForFirstRaster() {
    final completer = Completer<void>();
    late void Function(List<FrameTiming>) callback;
    callback = (List<FrameTiming> timings) {
      if (completer.isCompleted) return;
      for (final timing in timings) {
        if (timing.timestampInMicroseconds(FramePhase.rasterFinish) > 0) {
          SchedulerBinding.instance.removeTimingsCallback(callback);
          if (!completer.isCompleted) completer.complete();
          return;
        }
      }
    };
    SchedulerBinding.instance.addTimingsCallback(callback);
    return completer.future;
  }

  void _handleFirstRaster(int generation, int sessionId) {
    if (!mounted) return;
    if (generation != _generation || sessionId != _currentSessionId) return;
    if (_interactiveSent || _closing || _closeAckSent) return;
    if (_failureKind == null && _controller == null) return;
    _interactiveSent = true;
    unawaited(_sendInteractive(sessionId));
  }

  // ---- back / close ----

  bool get _hasInternalRoute => _routeObserver.hasInternalRoute;

  void _handleBack(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    if (_closing || _closeAckSent) return;
    final backToken = args['backToken'];
    if (_failureKind != null) {
      if (_hasInternalRoute) {
        unawaited(_cancelTopInternalRoute());
        unawaited(_sendBackHandled(sessionId, backToken));
      } else {
        _handleFailureDismiss();
      }
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    if (controller.saving || controller.closingRequested) return;
    if (_hasInternalRoute) {
      unawaited(_cancelTopInternalRoute());
      unawaited(_sendBackHandled(sessionId, backToken));
      return;
    }
    unawaited(controller.requestDismiss());
  }

  Future<void> _cancelTopInternalRoute() async {
    final navigator = _navigatorKey?.currentState;
    if (navigator == null || !navigator.canPop()) return;
    try {
      await navigator.maybePop();
    } catch (_) {
      // route 已不在/正在退场，忽略。
    }
  }

  void _handleClose(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    if (_closing || _closeAckSent) return;
    _closing = true;
    final generation = _generation;
    unawaited(_runClose(generation, sessionId));
  }

  Future<void> _runClose(int generation, int sessionId) async {
    try {
      await _closeInternalRoutes(generation);
    } catch (_) {
      // 弹层退场异常不阻断面板退场。
    }
    if (!mounted || generation != _generation) return;
    if (_currentSessionId != sessionId || !_closing) return;
    try {
      await _closeController.forward(from: 0);
    } catch (_) {
      return;
    }
    if (!mounted || generation != _generation) return;
    if (_currentSessionId != sessionId || !_closing) return;
    if (_closeAckSent) return;
    _closeAckSent = true;
    await _sendCloseAck(sessionId);
  }

  Future<void> _closeInternalRoutes(int generation) async {
    final navigator = _navigatorKey?.currentState;
    if (navigator == null) return;
    var guard = 0;
    while (mounted &&
        generation == _generation &&
        _hasInternalRoute &&
        navigator.canPop() &&
        guard < 12) {
      guard += 1;
      bool popped = false;
      try {
        popped = await navigator.maybePop();
      } catch (_) {
        popped = false;
      }
      if (!mounted || generation != _generation) return;
      if (!popped) {
        // 时间滚轮 route 需要走自身退场动画（取消语义、不改值），等它离栈。
        var frames = 0;
        while (mounted &&
            generation == _generation &&
            _hasInternalRoute &&
            navigator.canPop() &&
            frames < 90) {
          frames += 1;
          await WidgetsBinding.instance.endOfFrame;
        }
        if (!mounted || generation != _generation) return;
        if (_hasInternalRoute || navigator.canPop()) break;
      }
    }
  }

  // ---- 宿主结果 ----

  void _handleCommandResult(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    final controller = _controller;
    if (controller == null) return;
    final requestId = _asInt(args['requestId']);
    final typeRaw = args['type'];
    final codeRaw = args['code'];
    if (requestId <= 0 || typeRaw is! String || typeRaw.isEmpty) return;
    if (codeRaw is! num) return;
    controller.handleCommandResult(
      requestId: requestId,
      type: typeRaw,
      code: codeRaw.toInt(),
      data: args['data'],
    );
  }

  void _handlePhotoResult(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    final controller = _controller;
    if (controller == null) return;
    final requestId = _asInt(args['requestId']);
    final code = RecordPanelPhotoCode.parse(args['code']);
    if (requestId <= 0 || code == null) return;
    final photoIdRaw = args['photoId'];
    final pathRaw = args['path'];
    controller.handlePhotoResult(
      requestId: requestId,
      code: code,
      photoId: photoIdRaw is num ? photoIdRaw.toInt() : null,
      path: pathRaw is String ? pathRaw : null,
    );
  }

  void _handleAppearanceChanged(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    final raw = args['appearance'];
    if (raw is! Map) return;
    final map = Map<String, Object?>.from(raw);
    final next = ThemeAppearance.fromJson(map);
    var accent = _systemAccent;
    final accentRaw = map['systemAccent'] ?? args['systemAccent'];
    if (accentRaw is num && accentRaw.toInt() > 0) {
      accent = accentRaw.toInt();
    }
    final nextHeight = _asPositiveDouble(args['displayHeightDp']);
    if (!mounted) return;
    setState(() {
      _appearance = next;
      _systemAccent = accent;
      if (nextHeight != null) _displayHeightDp = nextHeight;
    });
  }

  void _handleInsets(Map<Object?, Object?> args) {
    final sessionId = _asInt(args['sessionId']);
    if (sessionId <= 0 || sessionId != _currentSessionId) return;
    final raw = args['imeBottomPx'];
    if (raw is! num) return;
    final value = raw.toDouble();
    final next = value.isFinite && value > 0 ? value : 0.0;
    if (next == _hostImeBottomPx) return;
    if (!mounted) return;
    setState(() => _hostImeBottomPx = next);
  }

  // ---- 失败态关闭（payload 无效/版本不符） ----

  void _handleFailureDismiss() {
    if (_currentSessionId <= 0 || _closing || _closeAckSent) return;
    if (_failureDismissInFlight) return;
    _failureDismissInFlight = true;
    final sessionId = _currentSessionId;
    _appRequestSeq += 1;
    final requestId = 900000 + _appRequestSeq;
    unawaited(_sendFailureDismiss(sessionId, requestId));
  }

  Future<void> _sendFailureDismiss(int sessionId, int requestId) async {
    bool accepted;
    try {
      accepted = await _gateway.sendCommand(
        sessionId: sessionId,
        requestId: requestId,
        type: RecordPanelCommandType.dismiss,
        body: <String, Object?>{},
      );
    } catch (_) {
      accepted = false;
    }
    if (!mounted || sessionId != _currentSessionId) return;
    if (!accepted) _failureDismissInFlight = false;
  }

  // ---- 界面 ----

  @override
  Widget build(BuildContext context) {
    final locale = _appearance.locale;
    final strings = RstarStrings.fromTag(locale.languageCode);
    final sessionId = _currentSessionId;
    final navigatorKey = _navigatorKey;
    final controller = _controller;
    final theme = _appearance.lightTheme(systemAccent: _systemAccent);
    final darkTheme = _appearance.darkTheme(systemAccent: _systemAccent);
    if (sessionId == 0 || navigatorKey == null) {
      return MaterialApp(
        key: ValueKey<int>(_generation),
        debugShowCheckedModeBanner: false,
        title: strings.recordPanelAutoTitle,
        theme: theme,
        darkTheme: darkTheme,
        themeMode: _appearance.resolvedThemeMode,
        locale: locale,
        supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: const SizedBox.shrink(),
      );
    }
    final failureKind = _failureKind;
    return MaterialApp(
      key: ValueKey<int>(_generation),
      navigatorKey: navigatorKey,
      navigatorObservers: <NavigatorObserver>[_routeObserver],
      debugShowCheckedModeBanner: false,
      title: strings.recordPanelAutoTitle,
      theme: theme,
      darkTheme: darkTheme,
      themeMode: _appearance.resolvedThemeMode,
      locale: locale,
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (BuildContext context, Widget? child) {
        final media = MediaQuery.of(context);
        final effectiveInset = resolveRecordPanelBottomInset(
          media.viewInsets.bottom,
          _hostImeBottomPx,
          media.devicePixelRatio,
        );
        final adjusted = media.copyWith(
          viewInsets: media.viewInsets.copyWith(bottom: effectiveInset),
          padding: media.padding.copyWith(
            bottom: math.max(0.0, media.viewPadding.bottom - effectiveInset),
          ),
        );
        return MediaQuery(
          data: adjusted,
          child: _appearance.buildScaledContent(
            child: SlideTransition(
              position: _slideAnimation,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: _PanelEntrance(
        duration: widget.entranceAnimationDuration,
        child: failureKind != null
            ? RecordPanelFailurePage(
                title: strings.recordPanelOpenFailedTitle,
                message: failureKind == RecordPanelPayloadError.versionMismatch
                    ? strings.recordPanelVersionMismatch
                    : strings.recordPanelInvalidPayload,
                onDismiss: _handleFailureDismiss,
              )
            : controller != null
            ? RecordPanelPage(
                key: const ValueKey<String>('recordPanel.page'),
                controller: controller,
                displayHeightDp: _displayHeightDp,
              )
            : const SizedBox.shrink(),
      ),
    );
  }
}

class _PanelEntrance extends StatefulWidget {
  const _PanelEntrance({required this.duration, required this.child});

  final Duration duration;
  final Widget child;

  @override
  State<_PanelEntrance> createState() => _PanelEntranceState();
}

class _PanelEntranceState extends State<_PanelEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _offset;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
    _offset = Tween<Offset>(
      begin: const Offset(0, 0.12),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disabled =
        MediaQuery.of(context).disableAnimations ||
        !TickerMode.valuesOf(context).enabled;
    if (widget.duration <= Duration.zero || disabled) {
      if (_controller.value != 1) _controller.value = 1;
    } else if (_controller.isDismissed && !_controller.isAnimating) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SlideTransition(position: _offset, child: widget.child);
  }
}
