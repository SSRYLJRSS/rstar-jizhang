// 更新检查编排：自动检查全进程只调度一次；结果只进可监听的 ValueNotifier，
// 永不弹模态框，不打断启动或记账。
//
// 为什么延迟 3 秒：首帧要优先完成建档与首页加载，更新检查是可失败的附加动作，
// 不该和启动路径抢主线程与网络。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart'
    show ValueNotifier, WidgetsBinding;

import '../l10n.dart';
import '../platform/channel.dart';
import 'update_checker.dart';

/// 首帧后的自动检查延迟（≥3s）。
const Duration kAutoCheckDelay = Duration(seconds: 3);

/// 更新检查的应用级编排器。
class UpdateFlow {
  /// 创建编排器（测试可注入 checker）。
  UpdateFlow({UpdateChecker? checker}) : checker = checker ?? UpdateChecker();

  /// 实际检查器。
  final UpdateChecker checker;

  /// 最近一次有效检查结果（自动/手动都写这里）。
  final ValueNotifier<UpdateResult?> result = ValueNotifier<UpdateResult?>(
    null,
  );

  /// 是否正在检查（UI 用来禁用行/显示进度文案）。
  final ValueNotifier<bool> checking = ValueNotifier<bool>(false);

  /// 进程内唯一实例。
  static final UpdateFlow instance = UpdateFlow();

  bool _autoScheduled = false;

  /// 调度一次自动检查；重复调用无效（进程内只调度一次）。
  void scheduleAutoCheck() {
    if (_autoScheduled) return;
    _autoScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Timer(kAutoCheckDelay, () => unawaited(check(manual: false)));
    });
  }

  /// 执行检查；[manual] 为 true 时绕过节流。
  ///
  /// 返回 null 表示被节流跳过，此时不更新 [result]。
  Future<UpdateResult?> check({required bool manual}) async {
    checking.value = true;
    try {
      final outcome = await checker.check(manual: manual);
      if (outcome != null) result.value = outcome;
      return outcome;
    } finally {
      checking.value = false;
    }
  }

  /// 用系统浏览器打开 Release 页（不做应用内下载/安装）。
  ///
  /// [url] 参与 [UpdateUrlOpener] 签名：默认实现可直接当带参回调传入，
  /// 避免调用方把 URL 传进来时落到零参闭包上。
  Future<bool> openReleasePage([String url = kReleasePageUrl]) =>
      PlatformChannel.openUrl(url);

  /// 记住「跳过此版本」，并把当前结果清空（该版本不再提示）。
  Future<void> skipVersion(String version) async {
    await checker.skipVersion(version);
    result.value = null;
  }

  /// 测试用：清空全局状态，避免用例间串味。
  void resetForTest() {
    result.value = null;
    checking.value = false;
    _autoScheduled = false;
  }
}

/// 把无法确定的原因翻成用户能理解的一句话。
String updateReasonText(RstarStrings s, UpdateUnknownReason reason) =>
    switch (reason) {
      UpdateUnknownReason.network => s.updateReasonNetwork,
      UpdateUnknownReason.rateLimited => s.updateReasonRateLimited,
      UpdateUnknownReason.badResponse => s.updateReasonBadResponse,
      UpdateUnknownReason.versionUnknown => s.updateReasonVersionUnknown,
    };
