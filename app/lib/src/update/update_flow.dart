// 更新检查编排：冷启动、回前台、前台检查点三种触发，自动结果可弹提示、
// 失败静默；检查本身仍是可失败的附加动作，不能阻塞启动或记账。
//
// 为什么只在应用打开时检查：Android 后台执行受系统限制，仓库又禁止引入
// WorkManager/通知类新依赖（ADR-0053 已否决）；App 关闭时即使闹钟醒来也弹不出
// 应用内对话框。因此只做「打开时检查；错过的检查点下次打开补一次」。
//
// 为什么延迟 3 秒：首帧要优先完成建档与首页加载，更新检查不该和启动路径抢
// 主线程与网络；3 秒到点时若已不在前台，就推迟到下一次 resume。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart'
    show
        AppLifecycleState,
        ValueNotifier,
        WidgetsBinding,
        WidgetsBindingObserver;

import '../l10n.dart';
import '../network_gate.dart';
import '../platform/channel.dart';
import 'update_checker.dart';
import 'update_schedule.dart';
import 'update_state.dart';

/// 首帧后的自动检查延迟（≥3s）。
const Duration kAutoCheckDelay = Duration(seconds: 3);

/// 更新检查的应用级编排器。
class UpdateFlow with WidgetsBindingObserver {
  /// 创建编排器（测试可注入 checker 与时钟）。
  UpdateFlow({UpdateChecker? checker, DateTime Function()? now})
    : checker = checker ?? UpdateChecker(),
      _now = now ?? DateTime.now;

  /// 实际检查器。
  final UpdateChecker checker;

  final DateTime Function() _now;

  /// 最近一次有效检查结果（自动/手动都写这里）。
  final ValueNotifier<UpdateResult?> result = ValueNotifier<UpdateResult?>(
    null,
  );

  /// 是否正在检查（UI 用来禁用行/显示进度文案）。
  final ValueNotifier<bool> checking = ValueNotifier<bool>(false);

  /// 等待根级弹窗展示的新版本（null = 没有待展示提示）。
  final ValueNotifier<UpdateAvailable?> pendingPrompt =
      ValueNotifier<UpdateAvailable?>(null);

  /// 「自动检查更新」开关的当前值（关于页展示；真值仍在状态文件）。
  final ValueNotifier<bool> autoCheck = ValueNotifier<bool>(true);

  /// 进程内唯一实例。
  static final UpdateFlow instance = UpdateFlow();

  bool _started = false;
  bool _resumed = true;
  bool _manualInFlight = false;
  Timer? _coldStartTimer;
  Timer? _slotTimer;

  /// 启动自动检查编排（幂等）：注册生命周期观察、加载开关、挂检查点定时器。
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _resumed = state == null || state == AppLifecycleState.resumed;
    unawaited(_refreshAutoCheck());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _coldStartTimer = Timer(kAutoCheckDelay, () {
        _coldStartTimer = null;
        if (!_started) return;
        // 不在前台就先不查；下一次 resume 会重新触发判定。
        if (!_resumed) return;
        unawaited(maybeAutoCheck());
      });
    });
    _scheduleNextCheckpoint();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_started) return;
    if (state == AppLifecycleState.resumed) {
      _resumed = true;
      _scheduleNextCheckpoint();
      unawaited(maybeAutoCheck());
    } else {
      _resumed = false;
      _slotTimer?.cancel();
      _slotTimer = null;
    }
  }

  /// 自动路径触发一次检查（冷启动、回前台、检查点到点）。
  ///
  /// 是否真的联网由检查点的派生判定与 10 分钟失败退避决定；这里只负责
  /// 拿到结果后更新提示状态。
  Future<void> maybeAutoCheck() async {
    if (!_started || !_resumed || _manualInFlight) return;
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      // 总开关关闭/未就绪：静默跳过，不调用 check、不改 pendingPrompt/result。
      return;
    }
    if (!_started || !_resumed || _manualInFlight) return;
    final outcome = await check(manual: false);
    // 共享到的是同时进行的手动检查结果时，由关于页负责展示，不转成自动提示。
    if (!_started || _manualInFlight) return;
    if (outcome is UpdateAvailable) {
      // 检查器已在成功时写入 pending_prompt_version；这里同步内存提示。
      pendingPrompt.value = outcome;
    } else if (outcome is UpToDate) {
      pendingPrompt.value = null;
    } else if (outcome is UpdateUnknown) {
      if (outcome.reason == UpdateUnknownReason.networkDisabled) {
        // 执行中翻转：保持原待投递提示，不当作失败清掉。
        return;
      }
      // 失败静默，也不展示旧缓存；待下发状态保留，等下一次成功再决定。
      pendingPrompt.value = null;
    } else {
      // 被检查点/退避跳过：如果上次成功留下了待投递提示，补投递。
      await _restorePendingPrompt();
    }
  }

  /// 执行检查；[manual] 为 true 时绕过节流。
  ///
  /// 返回 null 表示被节流跳过，此时不更新 [result]。总开关关闭时返回
  /// `UpdateUnknown(networkDisabled)` 且不改 result / 不清盘；执行中翻转
  /// 恢复检查前的 pendingPrompt 快照，不把 networkDisabled 写入 result。
  Future<UpdateResult?> check({required bool manual}) async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return const UpdateUnknown(UpdateUnknownReason.networkDisabled);
    }
    final pendingSnapshot = pendingPrompt.value;
    if (manual) {
      // 手动结果由关于页自己展示，自动待投递提示不应再冒出来。
      pendingPrompt.value = null;
      _manualInFlight = true;
    }
    checking.value = true;
    try {
      final UpdateResult? outcome;
      try {
        outcome = await checker.check(manual: manual);
      } on NetworkDisabledException {
        pendingPrompt.value = pendingSnapshot;
        return const UpdateUnknown(UpdateUnknownReason.networkDisabled);
      }
      if (outcome is UpdateUnknown &&
          outcome.reason == UpdateUnknownReason.networkDisabled) {
        pendingPrompt.value = pendingSnapshot;
        return outcome;
      }
      if (outcome != null) result.value = outcome;
      return outcome;
    } finally {
      checking.value = false;
      if (manual) _manualInFlight = false;
    }
  }

  /// 保存「自动检查更新」开关；关闭时停止定时器与自动提示，手动检查仍可用。
  Future<void> setAutoCheck(bool enabled) async {
    await checker.setAutoCheck(enabled);
    autoCheck.value = enabled;
    if (enabled) {
      _scheduleNextCheckpoint();
    } else {
      _slotTimer?.cancel();
      _slotTimer = null;
      pendingPrompt.value = null;
    }
  }

  /// 清掉待展示的自动提示（根级弹窗展示或用户处理后调用）。
  Future<void> clearPendingPrompt() async {
    pendingPrompt.value = null;
    await checker.clearPendingPrompt();
  }

  /// 系统日期/时间/时区变化：按新的本地时间重排检查点并视情况补查。
  void onSystemTimeChanged() {
    if (!_started) return;
    _scheduleNextCheckpoint();
    if (_resumed) unawaited(maybeAutoCheck());
  }

  /// 用系统浏览器打开 Release 页（不做应用内下载/安装）。
  ///
  /// [url] 参与 [UpdateUrlOpener] 签名：默认实现可直接当带参回调传入，
  /// 避免调用方把 URL 传进来时落到零参闭包上。
  Future<bool> openReleasePage([String url = kReleasePageUrl]) =>
      openReleasePageResult(url).then(
        (PlatformActionResult result) => result == PlatformActionResult.ok,
      );

  /// 用系统浏览器打开 Release 页并返回详细结果（区分总开关关闭与打开失败）。
  Future<PlatformActionResult> openReleasePageResult([
    String url = kReleasePageUrl,
  ]) => PlatformChannel.openUrlResult(url);

  /// 记住「忽略此版本」，并把当前结果 / 待投递提示清空（该版本不再提示）。
  Future<void> skipVersion(String version) async {
    await checker.skipVersion(version);
    result.value = null;
    pendingPrompt.value = null;
  }

  Future<void> _refreshAutoCheck() async {
    final UpdateState state;
    try {
      state = await checker.readState();
    } catch (_) {
      // 本地状态读取失败不影响启动；autoCheck 保持默认值。
      return;
    }
    if (!_started) return;
    autoCheck.value = state.autoCheck;
    if (!state.autoCheck) {
      _slotTimer?.cancel();
      _slotTimer = null;
    }
  }

  /// 补投递上次成功检查留下、但因弹窗/子页/进程退出没展示的提示。
  Future<void> _restorePendingPrompt() async {
    final UpdateState state;
    try {
      state = await checker.readState();
    } catch (_) {
      return;
    }
    if (!_started || !_resumed || pendingPrompt.value != null) return;
    if (!state.autoCheck) return;
    final version = state.pendingPromptVersion;
    if (version.isEmpty || version == state.skippedVersion) return;
    // 最近一次是失败尝试时先不展示旧缓存，等下一次成功检查刷新。
    if (state.lastAttemptMs > state.lastCheckMs) return;
    pendingPrompt.value = UpdateAvailable(
      version: version,
      tag: state.knownAvailableTag.isEmpty
          ? 'v$version'
          : state.knownAvailableTag,
      sizeBytes: state.knownAvailableSizeBytes,
      notes: state.knownAvailableNotes,
    );
  }

  void _scheduleNextCheckpoint() {
    _slotTimer?.cancel();
    _slotTimer = null;
    if (!_started || !_resumed || !autoCheck.value) return;
    final now = _now().toLocal();
    final next = nextUpdateCheckpoint(now);
    var delay = next.difference(now);
    if (delay.isNegative) delay = Duration.zero;
    _slotTimer = Timer(delay, () {
      _slotTimer = null;
      if (!_started || !_resumed) return;
      unawaited(maybeAutoCheck());
      _scheduleNextCheckpoint();
    });
  }

  /// 测试用：清空全局状态，避免用例间串味。
  void resetForTest() {
    result.value = null;
    checking.value = false;
    pendingPrompt.value = null;
    autoCheck.value = true;
    _coldStartTimer?.cancel();
    _coldStartTimer = null;
    _slotTimer?.cancel();
    _slotTimer = null;
    if (_started) {
      WidgetsBinding.instance.removeObserver(this);
      _started = false;
    }
    _resumed = true;
    _manualInFlight = false;
  }
}

/// 把无法确定的原因翻成用户能理解的一句话。
String updateReasonText(RstarStrings s, UpdateUnknownReason reason) =>
    switch (reason) {
      UpdateUnknownReason.network => s.updateReasonNetwork,
      UpdateUnknownReason.rateLimited => s.updateReasonRateLimited,
      UpdateUnknownReason.badResponse => s.updateReasonBadResponse,
      UpdateUnknownReason.versionUnknown => s.updateReasonVersionUnknown,
      UpdateUnknownReason.networkDisabled => s.updateReasonNetworkDisabled,
    };
