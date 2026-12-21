// 统一日期时间滚轮选择器（Item 73）：全宽底部弹层，上排年/月/日、下排时/分（24 小时制）。
//
// 记账页与自动记账悬浮窗共用同一实现：调用方必须在推 route 前创建并传入
// [DateTimeWheelExitController]，所有退场入口经 controller 的 one-shot 门收口，
// 结果等 `route.completed` 后才返回；确认值按所选分钟归零到分钟整点毫秒。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../l10n.dart';
import 'date_time_wheel_math.dart';

/// 日期时间滚轮退场原因；退场门对所有原因一视同仁。
enum DateTimeWheelExitReason { confirm, cancel, close, barrier, back, rotation }

/// 日期时间滚轮的唯一退场 owner。
///
/// 调用方在推 route 前创建（悬浮窗用当前 sessionId，记账页本地用 0）并作为必填
/// 参数传给 [showDateTimeWheelPicker]；sheet 用自身精确 `ModalRoute` 调 [bindRoute]，
/// State 就绪后调 [markReady]。就绪前的 [requestExit] 只排队，就绪后校验本 route
/// `isCurrent` 并经 `closingSent`/`popInFlight` one-shot 门只发一次 `onClosing`、
/// 最多一次 `Navigator.maybePop()`；退场 Future 等 `route.completed` 才完成。
class DateTimeWheelExitController {
  /// 创建退场 controller；[sessionId] 为调用方会话标识。
  DateTimeWheelExitController({required this.sessionId});

  /// 调用方会话标识（悬浮窗为当前 sessionId；记账页本地使用 0）。
  final int sessionId;

  final Completer<void> _exitCompleter = Completer<void>();
  ModalRoute<dynamic>? _route;
  VoidCallback? _onClosing;
  DateTimeWheelExitReason? _pendingReason;
  bool _ready = false;
  bool _invalidated = false;
  bool _closingSent = false;
  bool _popInFlight = false;
  bool _exitCompleted = false;

  /// 已绑定的本 sheet route 身份；未绑定为 null。
  ModalRoute<dynamic>? get route => _route;

  /// 是否已经发出过 `closing` 信号（one-shot 门）。
  bool get closingSent => _closingSent;

  /// 是否已经发起过 pop（one-shot 门）。
  bool get popInFlight => _popInFlight;

  /// State 是否已调用 [markReady]。
  bool get isReady => _ready;

  /// 是否已失效（旧会话/宿主直接清理）。
  bool get isInvalidated => _invalidated;

  /// 是否有就绪前排队的唯一退场请求。
  bool get hasPendingExit => _pendingReason != null;

  /// 排队的退场原因（未排队为 null）。
  DateTimeWheelExitReason? get pendingReason => _pendingReason;

  /// 本 sheet 退场完成（`route.completed`）后完成；只完成一次。
  Future<void> get exitFuture => _exitCompleter.future;

  /// 绑定本 sheet 自己的 `ModalRoute`。
  ///
  /// 同一 route 重复调用幂等；绑定后不接受另一个 route，避免旧 sheet 误关新会话。
  void bindRoute(ModalRoute<dynamic> route, {required VoidCallback onClosing}) {
    if (_invalidated) return;
    if (_route != null) return;
    _route = route;
    _onClosing = onClosing;
    unawaited(
      route.popped.then((_) => _handleRoutePopped(route), onError: (_) {}),
    );
  }

  /// State 已挂载、监听与导航回调注册完成、首帧可交互前调用。
  ///
  /// 若 controller 已失效或绑定 route 已不是当前 route，直接丢弃待办，绝不误 pop
  /// 底层页；否则冲刷唯一待办并走 one-shot 退场门。
  void markReady() {
    if (_invalidated) {
      _pendingReason = null;
      return;
    }
    _ready = true;
    if (_pendingReason == null) return;
    final route = _route;
    if (route == null || !route.isCurrent) {
      _pendingReason = null;
      return;
    }
    _startExit(route);
  }

  /// 使当前 controller 失效（旧会话被新会话取代/宿主直接清理）。
  ///
  /// 只丢弃本 controller 的待办并结束等待，不 pop、不触发 `onClosing`。
  void invalidate() {
    if (_invalidated) return;
    _invalidated = true;
    _pendingReason = null;
    _completeExit();
  }

  /// 请求退场；共享同一个 [exitFuture]。
  ///
  /// 未就绪（含 route 尚未绑定、State 尚未首帧）时只保存唯一待办；
  /// 门已置位/重复请求/`!isCurrent`/已失效一律忽略且不 pop。
  Future<void> requestExit(DateTimeWheelExitReason reason) {
    final future = exitFuture;
    if (_invalidated || _exitCompleted) return future;
    if (_closingSent || _popInFlight) return future;
    if (!_ready) {
      _pendingReason ??= reason;
      return future;
    }
    final route = _route;
    if (route == null || !route.isCurrent) return future;
    _pendingReason ??= reason;
    _startExit(route);
    return future;
  }

  void _startExit(ModalRoute<dynamic> route) {
    if (_invalidated || _closingSent || _popInFlight) return;
    if (!identical(route, _route) || !route.isCurrent) return;
    _closingSent = true;
    _pendingReason = null;
    _notifyClosing();
    if (_popInFlight) return;
    _popInFlight = true;
    final navigator = route.navigator;
    if (navigator != null) {
      unawaited(navigator.maybePop());
    }
  }

  void _handleRoutePopped(ModalRoute<dynamic> route) {
    if (_invalidated || !identical(route, _route)) return;
    if (!_closingSent) {
      // 遮罩/系统返回由 Flutter 直接发起 pop，这里补记同一道门并仍只通知一次。
      _closingSent = true;
      _popInFlight = true;
      _pendingReason = null;
      _notifyClosing();
    }
    unawaited(route.completed.then((_) => _finishExit(route)));
  }

  void _finishExit(ModalRoute<dynamic> route) {
    if (!identical(route, _route)) return;
    _completeExit();
  }

  void _completeExit() {
    if (_exitCompleted) return;
    _exitCompleted = true;
    if (!_exitCompleter.isCompleted) _exitCompleter.complete();
  }

  void _notifyClosing() {
    final onClosing = _onClosing;
    if (onClosing == null) return;
    try {
      onClosing();
    } catch (error, stackTrace) {
      // 宿主回调失败不能阻断退场，否则 sheet 会卡在无法关闭的单向门里。
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'date_time_wheel_picker',
        ),
      );
    }
  }
}

class _DateTimeWheelResult {
  int? value;
}

/// 打开共享日期时间滚轮。
///
/// 在调用 `showModalBottomSheet` 之前从外层 [context] 捕获完整 `viewPadding` 四边快照，
/// 与 [insetFallback] 在 sheet 内逐边取 max；`useSafeArea` 固定为 false，top/bottom 计入
/// 90% 总高预算，left/right 只内缩内容不截断物理全宽。
///
/// 返回确认的本地日历毫秒（秒/毫秒为 0）；取消/关闭按钮/遮罩/系统返回/旋转取消均返回 null。
Future<int?> showDateTimeWheelPicker({
  required BuildContext context,
  required int initialMs,
  required DateTimeWheelExitController exitController,
  int firstYear = 2000,
  int lastYear = 2100,
  String? title,
  EdgeInsets insetFallback = EdgeInsets.zero,
  VoidCallback? onInteractive,
  VoidCallback? onClosing,
  VoidCallback? onShown,
  bool transparentBarrier = false,
}) async {
  assert(firstYear <= lastYear, 'firstYear must not exceed lastYear');
  // showModalBottomSheet(useSafeArea:false) 会以 removePadding(removeTop:true) 包住
  // sheet，sheet 内读到的 top 可能被清零，因此外层快照必须在推 route 前捕获。
  final outerViewPadding = MediaQuery.viewPaddingOf(context);
  final screenWidth = MediaQuery.sizeOf(context).width;
  final result = _DateTimeWheelResult();
  final sheetFuture = showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    useSafeArea: false,
    constraints: BoxConstraints(maxWidth: screenWidth),
    backgroundColor: Tokens.transparent,
    barrierColor: transparentBarrier ? Tokens.transparent : Tokens.scrim,
    isDismissible: true,
    enableDrag: false,
    showDragHandle: false,
    sheetAnimationStyle: const AnimationStyle(
      duration: Tokens.sheetDuration,
      reverseDuration: Tokens.sheetDuration,
      curve: Tokens.pageCurve,
    ),
    builder: (BuildContext sheetContext) => DateTimeWheelSheet(
      initialMs: initialMs,
      exitController: exitController,
      firstYear: firstYear,
      lastYear: lastYear,
      title: title,
      outerViewPadding: outerViewPadding,
      insetFallback: insetFallback,
      onInteractive: onInteractive,
      onClosing: onClosing,
      onShown: onShown,
      onPicked: (int value) => result.value = value,
    ),
  );
  await sheetFuture;
  await exitController.exitFuture;
  return result.value;
}

/// 日期时间滚轮弹层卡片；通常经 [showDateTimeWheelPicker] 打开。
class DateTimeWheelSheet extends StatefulWidget {
  /// 创建日期时间滚轮弹层。
  const DateTimeWheelSheet({
    super.key,
    required this.initialMs,
    required this.exitController,
    this.firstYear = 2000,
    this.lastYear = 2100,
    this.title,
    this.outerViewPadding = EdgeInsets.zero,
    this.insetFallback = EdgeInsets.zero,
    this.onInteractive,
    this.onClosing,
    this.onShown,
    this.onPicked,
    this.now,
  });

  /// 初始毫秒；`<= 0` 回退到当前时间，其余按本地日历逐列钳位显示。
  final int initialMs;

  /// 调用方预创建的退场 controller（必填）。
  final DateTimeWheelExitController exitController;

  /// 可滚动年份下限。
  final int firstYear;

  /// 可滚动年份上限。
  final int lastYear;

  /// 标题；null 时使用 `dateTimePickerTitle`。
  final String? title;

  /// 调用方外层 `MediaQuery.viewPadding` 四边快照。
  final EdgeInsets outerViewPadding;

  /// 宿主实测内边距 fallback，与 [outerViewPadding] 逐边取 max。
  final EdgeInsets insetFallback;

  /// 首个可交互帧 post-frame 触发一次（在 [DateTimeWheelExitController.markReady] 之后）。
  final VoidCallback? onInteractive;

  /// 退场门触发时通知一次（先于 pop）。
  final VoidCallback? onClosing;

  /// 入场动画首次到达 completed 时触发一次。
  final VoidCallback? onShown;

  /// 确认时回调分钟整点毫秒（供 [showDateTimeWheelPicker] 捕获结果）。
  final ValueChanged<int>? onPicked;

  /// 可选的当前时间来源（测试用，固定 `<= 0` 初值的回退值）。
  final DateTime? now;

  @override
  State<DateTimeWheelSheet> createState() => _DateTimeWheelSheetState();
}

class _DateTimeWheelSheetState extends State<DateTimeWheelSheet>
    with WidgetsBindingObserver {
  static const Duration _stepDuration = Duration(milliseconds: 160);
  static const double _fadeFraction = 0.5;

  late DateTimeWheelValue _value;
  late FixedExtentScrollController _yearController;
  late FixedExtentScrollController _monthController;
  late FixedExtentScrollController _dayController;
  late FixedExtentScrollController _hourController;
  late FixedExtentScrollController _minuteController;

  ModalRoute<dynamic>? _boundRoute;
  Animation<double>? _routeAnimation;
  bool _animationListenerAttached = false;
  bool _observerAdded = false;
  bool _readyScheduled = false;
  bool _readyMarked = false;
  bool _interactiveFired = false;
  bool _shownFired = false;
  Size? _launchSize;
  Orientation? _launchOrientation;
  bool _metricsCheckScheduled = false;

  @override
  void initState() {
    super.initState();
    _value = clampInitialWheelValue(
      initialMs: widget.initialMs,
      firstYear: widget.firstYear,
      lastYear: widget.lastYear,
      now: widget.now,
    );
    _yearController = FixedExtentScrollController(
      initialItem: _value.year - widget.firstYear,
    );
    _monthController = FixedExtentScrollController(
      initialItem: _value.month - 1,
    );
    _dayController = FixedExtentScrollController(initialItem: _value.day - 1);
    _hourController = FixedExtentScrollController(initialItem: _value.hour);
    _minuteController = FixedExtentScrollController(initialItem: _value.minute);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final media = MediaQuery.of(context);
    if (_launchSize == null) {
      _launchSize = media.size;
      _launchOrientation = media.orientation;
    }
    if (_boundRoute == null) {
      final route = ModalRoute.of(context);
      if (route != null) {
        _boundRoute = route;
        widget.exitController.bindRoute(route, onClosing: _handleClosing);
        final animation = route.animation;
        if (animation != null) {
          _routeAnimation = animation;
          animation.addStatusListener(_handleAnimationStatus);
          _animationListenerAttached = true;
          if (animation.status == AnimationStatus.completed) {
            _fireShown();
          }
        }
        WidgetsBinding.instance.addObserver(this);
        _observerAdded = true;
      }
    }
    if (!_readyScheduled) {
      _readyScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!_readyMarked) {
          _readyMarked = true;
          widget.exitController.markReady();
        }
        _fireInteractive();
      });
    }
  }

  @override
  void dispose() {
    if (_observerAdded) {
      WidgetsBinding.instance.removeObserver(this);
      _observerAdded = false;
    }
    _detachAnimationListener();
    _yearController.dispose();
    _monthController.dispose();
    _dayController.dispose();
    _hourController.dispose();
    _minuteController.dispose();
    super.dispose();
  }

  void _detachAnimationListener() {
    if (!_animationListenerAttached) return;
    _routeAnimation?.removeStatusListener(_handleAnimationStatus);
    _animationListenerAttached = false;
  }

  void _handleAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _fireShown();
  }

  void _fireShown() {
    if (_shownFired) return;
    _shownFired = true;
    _detachAnimationListener();
    widget.onShown?.call();
  }

  void _fireInteractive() {
    if (_interactiveFired) return;
    _interactiveFired = true;
    widget.onInteractive?.call();
  }

  void _handleClosing() {
    widget.onClosing?.call();
  }

  @override
  void didChangeMetrics() {
    if (_metricsCheckScheduled) return;
    _metricsCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _metricsCheckScheduled = false;
      if (!mounted) return;
      final launchSize = _launchSize;
      if (launchSize == null) return;
      final media = MediaQuery.of(context);
      final changed =
          media.size != launchSize || media.orientation != _launchOrientation;
      if (!changed) return;
      // 真实尺寸/方向变化按取消退场；已发起退场时由 controller 的 one-shot 门忽略。
      unawaited(
        widget.exitController.requestExit(DateTimeWheelExitReason.rotation),
      );
    });
  }

  void _replaceDayController(int initialItem) {
    final old = _dayController;
    _dayController = FixedExtentScrollController(initialItem: initialItem);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old.dispose();
    });
  }

  void _setYear(int year) {
    if (year == _value.year) return;
    final previousDays = daysInMonth(_value.year, _value.month);
    final nextDays = daysInMonth(year, _value.month);
    final nextDay = clampSelectedDay(_value.day, year, _value.month);
    setState(() {
      _value = _value.copyWith(year: year, day: nextDay);
      if (nextDays != previousDays) {
        _replaceDayController(nextDay - 1);
      }
    });
  }

  void _setMonth(int month) {
    if (month == _value.month) return;
    final previousDays = daysInMonth(_value.year, _value.month);
    final nextDays = daysInMonth(_value.year, month);
    final nextDay = clampSelectedDay(_value.day, _value.year, month);
    setState(() {
      _value = _value.copyWith(month: month, day: nextDay);
      if (nextDays != previousDays) {
        _replaceDayController(nextDay - 1);
      }
    });
  }

  void _setDay(int day) {
    final next = clampSelectedDay(day, _value.year, _value.month);
    if (next == _value.day) return;
    setState(() => _value = _value.copyWith(day: next));
  }

  void _setHour(int hour) {
    if (hour == _value.hour) return;
    setState(() => _value = _value.copyWith(hour: hour));
  }

  void _setMinute(int minute) {
    if (minute == _value.minute) return;
    setState(() => _value = _value.copyWith(minute: minute));
  }

  void _stepColumn({
    required FixedExtentScrollController controller,
    required int currentValue,
    required int minValue,
    required int maxValue,
    required int delta,
    required ValueChanged<int> onChanged,
  }) {
    final target = currentValue + delta;
    if (target < minValue || target > maxValue) return;
    if (controller.hasClients) {
      unawaited(
        controller.animateToItem(
          target - minValue,
          duration: _stepDuration,
          curve: Curves.easeOut,
        ),
      );
    }
    onChanged(target);
  }

  void _cancel() {
    unawaited(
      widget.exitController.requestExit(DateTimeWheelExitReason.cancel),
    );
  }

  void _close() {
    unawaited(widget.exitController.requestExit(DateTimeWheelExitReason.close));
  }

  void _confirm() {
    final ms = buildEpochMs(
      year: _value.year,
      month: _value.month,
      day: _value.day,
      hour: _value.hour,
      minute: _value.minute,
    );
    widget.onPicked?.call(ms);
    unawaited(
      widget.exitController.requestExit(DateTimeWheelExitReason.confirm),
    );
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _yearLabel(int year) => year.toString().padLeft(4, '0');

  String _previewText(RstarStrings s) {
    final weekday = s.weekday(
      DateTime(_value.year, _value.month, _value.day).weekday - 1,
    );
    return '${_yearLabel(_value.year)}-${_two(_value.month)}-${_two(_value.day)} '
        '$weekday ${_two(_value.hour)}:${_two(_value.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final media = MediaQuery.of(context);
    final outer = widget.outerViewPadding;
    final fallback = widget.insetFallback;
    final topInset = math.max(outer.top, fallback.top);
    final bottomInset = math.max(outer.bottom, fallback.bottom);
    final leftInset = math.max(outer.left, fallback.left);
    final rightInset = math.max(outer.right, fallback.right);
    final imeBottom = math.max(0.0, media.viewInsets.bottom);
    final layout = DateTimeWheelLayout.compute(
      screenWidth: media.size.width,
      screenHeight: media.size.height,
      topInset: topInset,
      bottomInset: bottomInset,
      leftInset: leftInset,
      rightInset: rightInset,
      imeBottom: imeBottom,
    );
    final title = widget.title ?? s.dateTimePickerTitle;

    return Padding(
      padding: EdgeInsets.only(bottom: imeBottom),
      child: SizedBox(
        width: double.infinity,
        height: layout.contentHeight,
        child: Material(
          key: const ValueKey<String>('dateTimeWheel.sheet'),
          color: scheme.surfaceContainerLow,
          clipBehavior: Clip.antiAlias,
          shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
          child: Padding(
            padding: EdgeInsets.only(
              top: topInset,
              bottom: bottomInset,
              left: leftInset,
              right: rightInset,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
              child: Column(
                key: const ValueKey<String>('dateTimeWheel.content'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const SizedBox(height: DateTimeWheelLayout.outerMargin),
                  _titleRow(title, s, scheme),
                  const SizedBox(height: DateTimeWheelLayout.titleGap),
                  _headerRow(
                    first: _unitHeader(
                      key: const ValueKey<String>('dateTimeWheel.header.year'),
                      columnLabel: s.dateTimeYearUnit,
                      flex: 13,
                      scheme: scheme,
                    ),
                    second: _unitHeader(
                      key: const ValueKey<String>('dateTimeWheel.header.month'),
                      columnLabel: s.dateTimeMonthUnit,
                      flex: 10,
                      scheme: scheme,
                    ),
                    third: _unitHeader(
                      key: const ValueKey<String>('dateTimeWheel.header.day'),
                      columnLabel: s.dateTimeDayUnit,
                      flex: 11,
                      scheme: scheme,
                    ),
                  ),
                  const SizedBox(height: DateTimeWheelLayout.sectionGap),
                  _wheelRow(
                    layout: layout,
                    children: <Widget>[
                      Expanded(
                        flex: 13,
                        child: _wheelColumn(
                          key: const ValueKey<String>(
                            'dateTimeWheel.column.year',
                          ),
                          wheelKey: const ValueKey<String>(
                            'dateTimeWheel.year',
                          ),
                          controller: _yearController,
                          itemCount: widget.lastYear - widget.firstYear + 1,
                          minValue: widget.firstYear,
                          maxValue: widget.lastYear,
                          currentValue: _value.year,
                          formatValue: _yearLabel,
                          columnLabel: s.dateTimeYearUnit,
                          layout: layout,
                          scheme: scheme,
                          onSelected: _setYear,
                        ),
                      ),
                      Expanded(
                        flex: 10,
                        child: _wheelColumn(
                          key: const ValueKey<String>(
                            'dateTimeWheel.column.month',
                          ),
                          wheelKey: const ValueKey<String>(
                            'dateTimeWheel.month',
                          ),
                          controller: _monthController,
                          itemCount: 12,
                          minValue: 1,
                          maxValue: 12,
                          currentValue: _value.month,
                          formatValue: _two,
                          columnLabel: s.dateTimeMonthUnit,
                          layout: layout,
                          scheme: scheme,
                          onSelected: _setMonth,
                        ),
                      ),
                      Expanded(
                        flex: 11,
                        child: _wheelColumn(
                          key: const ValueKey<String>(
                            'dateTimeWheel.column.day',
                          ),
                          wheelKey: const ValueKey<String>('dateTimeWheel.day'),
                          controller: _dayController,
                          itemCount: daysInMonth(_value.year, _value.month),
                          minValue: 1,
                          maxValue: daysInMonth(_value.year, _value.month),
                          currentValue: _value.day,
                          formatValue: _two,
                          columnLabel: s.dateTimeDayUnit,
                          layout: layout,
                          scheme: scheme,
                          onSelected: _setDay,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: DateTimeWheelLayout.sectionGap),
                  _headerRow(
                    first: _unitHeader(
                      key: const ValueKey<String>('dateTimeWheel.header.hour'),
                      columnLabel: s.dateTimeHourUnit,
                      flex: 10,
                      scheme: scheme,
                    ),
                    second: _unitHeader(
                      key: const ValueKey<String>(
                        'dateTimeWheel.header.minute',
                      ),
                      columnLabel: s.dateTimeMinuteUnit,
                      flex: 10,
                      scheme: scheme,
                    ),
                  ),
                  const SizedBox(height: DateTimeWheelLayout.sectionGap),
                  _wheelRow(
                    layout: layout,
                    children: <Widget>[
                      Expanded(
                        flex: 10,
                        child: _wheelColumn(
                          key: const ValueKey<String>(
                            'dateTimeWheel.column.hour',
                          ),
                          wheelKey: const ValueKey<String>(
                            'dateTimeWheel.hour',
                          ),
                          controller: _hourController,
                          itemCount: 24,
                          minValue: 0,
                          maxValue: 23,
                          currentValue: _value.hour,
                          formatValue: _two,
                          columnLabel: s.dateTimeHourUnit,
                          layout: layout,
                          scheme: scheme,
                          onSelected: _setHour,
                        ),
                      ),
                      Expanded(
                        flex: 10,
                        child: _wheelColumn(
                          key: const ValueKey<String>(
                            'dateTimeWheel.column.minute',
                          ),
                          wheelKey: const ValueKey<String>(
                            'dateTimeWheel.minute',
                          ),
                          controller: _minuteController,
                          itemCount: 60,
                          minValue: 0,
                          maxValue: 59,
                          currentValue: _value.minute,
                          formatValue: _two,
                          columnLabel: s.dateTimeMinuteUnit,
                          layout: layout,
                          scheme: scheme,
                          onSelected: _setMinute,
                        ),
                      ),
                    ],
                  ),
                  if (layout.showPreview) ...<Widget>[
                    const SizedBox(height: DateTimeWheelLayout.previewGap),
                    _previewRow(s, scheme),
                  ],
                  const SizedBox(height: DateTimeWheelLayout.sectionGap),
                  _actionsRow(s, scheme),
                  const SizedBox(height: DateTimeWheelLayout.outerMargin),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _titleRow(String title, RstarStrings s, ColorScheme scheme) {
    return SizedBox(
      key: const ValueKey<String>('dateTimeWheel.titleRow'),
      height: Tokens.touchTarget,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              key: const ValueKey<String>('dateTimeWheel.title'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: Tokens.fontCardTitle,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey<String>('dateTimeWheel.close'),
            tooltip: s.cancel,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(
              minWidth: Tokens.touchTarget,
              minHeight: Tokens.touchTarget,
            ),
            onPressed: _close,
            icon: Icon(
              Icons.close,
              size: Tokens.iconMd,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerRow({
    required Widget first,
    required Widget second,
    Widget? third,
  }) {
    return SizedBox(
      height: DateTimeWheelLayout.headerHeight,
      child: Row(children: <Widget>[first, second, ?third]),
    );
  }

  Widget _unitHeader({
    required Key key,
    required String columnLabel,
    required int flex,
    required ColorScheme scheme,
  }) {
    return Expanded(
      flex: flex,
      child: Semantics(
        key: key,
        container: true,
        header: true,
        label: columnLabel,
        child: ExcludeSemantics(
          child: SizedBox(
            height: DateTimeWheelLayout.headerHeight,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  columnLabel,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: Tokens.fontLabel,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _wheelRow({
    required DateTimeWheelLayout layout,
    required List<Widget> children,
  }) {
    return SizedBox(
      height: layout.viewportHeight,
      child: Row(children: children),
    );
  }

  Widget _wheelColumn({
    required Key key,
    required Key wheelKey,
    required FixedExtentScrollController controller,
    required int itemCount,
    required int minValue,
    required int maxValue,
    required int currentValue,
    required String Function(int value) formatValue,
    required String columnLabel,
    required DateTimeWheelLayout layout,
    required ColorScheme scheme,
    required ValueChanged<int> onSelected,
  }) {
    final String valueText = formatValue(currentValue);
    final String increasedValue = currentValue < maxValue
        ? formatValue(currentValue + 1)
        : valueText;
    final String decreasedValue = currentValue > minValue
        ? formatValue(currentValue - 1)
        : valueText;
    return Semantics(
      key: key,
      container: true,
      label: columnLabel,
      value: valueText,
      increasedValue: increasedValue,
      decreasedValue: decreasedValue,
      onIncrease: () => _stepColumn(
        controller: controller,
        currentValue: currentValue,
        minValue: minValue,
        maxValue: maxValue,
        delta: 1,
        onChanged: onSelected,
      ),
      onDecrease: () => _stepColumn(
        controller: controller,
        currentValue: currentValue,
        minValue: minValue,
        maxValue: maxValue,
        delta: -1,
        onChanged: onSelected,
      ),
      child: ExcludeSemantics(
        child: SizedBox(
          height: layout.viewportHeight,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              IgnorePointer(
                child: Center(
                  child: Container(
                    height: layout.itemExtent,
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: Tokens.br12,
                    ),
                  ),
                ),
              ),
              ListWheelScrollView.useDelegate(
                key: wheelKey,
                controller: controller,
                itemExtent: layout.itemExtent,
                diameterRatio: 2.2,
                perspective: 0.002,
                physics: const FixedExtentScrollPhysics(
                  parent: ClampingScrollPhysics(),
                ),
                onSelectedItemChanged: (int index) {
                  if (index < 0 || index >= itemCount) return;
                  onSelected(minValue + index);
                },
                childDelegate: ListWheelChildBuilderDelegate(
                  childCount: itemCount,
                  builder: (BuildContext context, int index) {
                    if (index < 0 || index >= itemCount) return null;
                    final value = minValue + index;
                    final selected = value == currentValue;
                    return SizedBox(
                      height: layout.itemExtent,
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: Tokens.s4,
                          ),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              formatValue(value),
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: Tokens.fontTitle,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: selected
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (layout.rows >= 3) ...<Widget>[
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: layout.itemExtent * _fadeFraction,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            scheme.surfaceContainerLow,
                            scheme.surfaceContainerLow.withValues(alpha: 0),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  height: layout.itemExtent * _fadeFraction,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: <Color>[
                            scheme.surfaceContainerLow,
                            scheme.surfaceContainerLow.withValues(alpha: 0),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _previewRow(RstarStrings s, ColorScheme scheme) {
    return SizedBox(
      key: const ValueKey<String>('dateTimeWheel.preview'),
      height: DateTimeWheelLayout.previewHeight,
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            _previewText(s),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: Tokens.fontLabel,
              fontWeight: FontWeight.w500,
              color: scheme.primary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionsRow(RstarStrings s, ColorScheme scheme) {
    return SizedBox(
      key: const ValueKey<String>('dateTimeWheel.actions'),
      height: Tokens.actionMin,
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextButton(
              key: const ValueKey<String>('dateTimeWheel.cancel'),
              style: TextButton.styleFrom(
                minimumSize: const Size.fromHeight(Tokens.actionMin),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _cancel,
              child: _buttonLabel(s.cancel),
            ),
          ),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: FilledButton(
              key: const ValueKey<String>('dateTimeWheel.confirm'),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(Tokens.actionMin),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _confirm,
              child: _buttonLabel(s.ok),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buttonLabel(String text) {
    return SizedBox(
      height: Tokens.actionMin,
      child: Center(
        child: FittedBox(fit: BoxFit.scaleDown, child: Text(text, maxLines: 1)),
      ),
    );
  }
}
