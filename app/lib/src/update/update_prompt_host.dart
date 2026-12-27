// 根级更新提示宿主：监听待展示的新版本，在合适的时机弹出共享弹窗。
//
// 只在外壳可见（没有子页/模态框）、前台、且没有恢复任务时展示；否则保持待投递
// 状态并定时重试，不抢数据安全/确认类弹窗。自动检查失败不会走到这里。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../cloud/recovery_coordinator.dart';
import '../platform/channel.dart';
import 'update_checker.dart';
import 'update_dialogs.dart';
import 'update_flow.dart';

/// 根级更新提示宿主。
class UpdatePromptHost extends StatefulWidget {
  /// 创建宿主（默认接到全局 [UpdateFlow]）。
  const UpdatePromptHost({
    super.key,
    required this.child,
    this.pendingPrompt,
    this.clearPending,
    this.skipVersion,
    this.openReleasePage,
    this.canShow,
    this.retryInterval = const Duration(seconds: 2),
  });

  /// 被包裹的外壳页面。
  final Widget child;

  /// 待展示提示的通知源（null = 全局 [UpdateFlow]）。
  final ValueListenable<UpdateAvailable?>? pendingPrompt;

  /// 清掉待投递提示（null = 全局 [UpdateFlow]）。
  final Future<void> Function()? clearPending;

  /// 忽略版本（null = 全局 [UpdateFlow]）。
  final Future<void> Function(String version)? skipVersion;

  /// 打开下载页（null = 全局 [UpdateFlow]；返回详细结果以区分总开关关闭）。
  final Future<PlatformActionResult> Function(String url)? openReleasePage;

  /// 是否允许现在展示（测试可注入；null = 前台 + 无子页/模态 + 无恢复）。
  final bool Function(BuildContext context)? canShow;

  /// 暂时不能展示时的重试间隔。
  final Duration retryInterval;

  @override
  State<UpdatePromptHost> createState() => _UpdatePromptHostState();
}

class _UpdatePromptHostState extends State<UpdatePromptHost> {
  late ValueListenable<UpdateAvailable?> _source;
  Timer? _retryTimer;
  bool _attemptScheduled = false;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    _source = widget.pendingPrompt ?? UpdateFlow.instance.pendingPrompt;
    _source.addListener(_onPendingChanged);
    _scheduleAttempt();
  }

  @override
  void didUpdateWidget(UpdatePromptHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.pendingPrompt ?? UpdateFlow.instance.pendingPrompt;
    if (!identical(next, _source)) {
      _source.removeListener(_onPendingChanged);
      _source = next;
      _source.addListener(_onPendingChanged);
      _scheduleAttempt();
    }
  }

  @override
  void dispose() {
    _source.removeListener(_onPendingChanged);
    _retryTimer?.cancel();
    super.dispose();
  }

  void _onPendingChanged() {
    if (_source.value == null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    _scheduleAttempt();
  }

  void _scheduleAttempt() {
    if (_attemptScheduled) return;
    _attemptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attemptScheduled = false;
      unawaited(_attempt());
    });
    // addPostFrameCallback 本身不会触发帧；提示可能来自 Idle 期间的异步检查，
    // 不主动排帧会导致回调一直不执行。
    WidgetsBinding.instance.scheduleFrame();
  }

  Future<void> _attempt() async {
    if (!mounted || _showing) return;
    final value = _source.value;
    if (value == null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      return;
    }
    final allowed = widget.canShow?.call(context) ?? _defaultCanShow();
    if (!allowed) {
      _retryTimer?.cancel();
      _retryTimer = Timer(widget.retryInterval, () {
        _retryTimer = null;
        _scheduleAttempt();
      });
      return;
    }
    _showing = true;
    try {
      try {
        await (widget.clearPending ?? UpdateFlow.instance.clearPendingPrompt)();
      } catch (_) {
        // 清状态失败不应挡住提示本身；最多下次触发时再清一次。
      }
      if (!mounted) return;
      final action = await showUpdateAvailableDialog(context, value);
      if (!mounted) return;
      switch (action) {
        case UpdateAvailableAction.ignore:
          await (widget.skipVersion ?? UpdateFlow.instance.skipVersion)(
            value.version,
          );
          break;
        case UpdateAvailableAction.open:
          final result =
              await (widget.openReleasePage ??
                  UpdateFlow.instance.openReleasePageResult)(kReleasePageUrl);
          if (!mounted) return;
          await showUpdateOpenResultDialog(context, result);
          break;
        case UpdateAvailableAction.later:
        case null:
          // 下次提醒 / 点外部关闭：当前检查点已查过，下一个检查点再评估。
          break;
      }
    } finally {
      _showing = false;
      // 弹窗打开期间若又写入了新的待投递版本，关掉后补一次尝试。
      if (_source.value != null) _scheduleAttempt();
    }
  }

  bool _defaultCanShow() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      return false;
    }
    if (RecoveryCoordinator.instance.inProgress) return false;
    final navigator = Navigator.maybeOf(context);
    // canPop() = 已有子页/对话框/底部弹层；更新提示不插队。
    if (navigator == null || navigator.canPop()) return false;
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
