// 平台通道封装（WP-23a/23b，ADR-0019 D3）：无障碍状态/设置页、开发者采样通道、
// 浏览器、SAF 选文件/另存为。
//
// Kotlin 实现在 `app/android/app/src/main/kotlin/.../MainActivity.kt`，
// channel 名与 [MainActivity] 常量严格一致；失败一律兜底（不向上抛平台异常）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

import '../network_gate.dart';

/// 平台动作详细结果（ADR-0091 Q2-A）：区分总开关拦截与真正打开失败。
enum PlatformActionResult {
  /// 动作已成功执行（已交给系统浏览器/已启动授权页）。
  ok,

  /// 总开关开启但系统侧失败/超时/平台不可用。
  failed,

  /// 联网总开关关闭或未就绪，未调用原生。
  networkDisabled,
}

/// SAF 另存三态结果：成功 / 用户取消 / 平台失败。
enum SaveFileAsResult {
  /// 已写入用户所选位置。
  saved,

  /// 用户取消选择。
  cancelled,

  /// 平台异常或通道不可用。
  failed,
}

/// 删除备份/恢复/导出过程中产生的临时文件（取消、失败、完成后均调用）。
///
/// 共享实现：路径为空或文件不存在直接忽略；清理失败不抛出。
Future<void> cleanupTempFile(String? path) async {
  if (path == null || path.isEmpty) return;
  try {
    final file = File(path);
    // 同步删：界面收尾后调用方常立即检查临时文件是否已清掉。
    if (file.existsSync()) file.deleteSync();
  } catch (_) {
    // 清理失败不影响主流程。
  }
}

/// SAF 选文件结果：`path != null` 成功；`cancelled` 用户取消；否则带错误码。
class PickedFile {
  /// 创建结果。
  const PickedFile({
    this.path,
    this.name = '',
    this.errorCode = '',
    this.cacheCopy = false,
  });

  /// 应用 cache 内的副本路径（成功时）。
  final String? path;

  /// 原文件名（仅展示；不参与路径拼接）。
  final String name;

  /// 平台错误码（empty_stream/too_large/empty_file/not_readable/copy_failed/unavailable）。
  final String errorCode;

  /// 是否为原生复制出的临时副本（用完由调用方删除；真实路径不删）。
  final bool cacheCopy;

  /// 用户取消（既无路径也无错误）。
  bool get cancelled => path == null && errorCode.isEmpty;
}

/// 原生已装匹配返回的单个应用结果（ADR-0082 §5.7）。
class InstalledAppStatus {
  /// 创建单应用结果。
  const InstalledAppStatus({
    required this.key,
    required this.installed,
    this.versionName,
    this.versionCode,
  });

  /// 候选 key（与 `RuleAppDto.key` 逐字一致）。
  final String key;

  /// 是否可见且已安装。
  final bool installed;

  /// 首个已装 probe 包的 versionName（取不到为 null）。
  final String? versionName;

  /// 首个已装 probe 包的 versionCode（取不到为 null）。
  final int? versionCode;
}

/// 原生 `matchInstalledApps` 返回：有序 key 列表 + 逐项状态，或错误码。
class InstalledAppsMatch {
  /// 创建匹配结果。
  const InstalledAppsMatch({
    this.order = const <String>[],
    this.apps = const <InstalledAppStatus>[],
    this.error = '',
    this.warning = '',
  });

  /// 原生 Collator 排好的 key 顺序（含已装与未检测）。
  final List<String> order;

  /// 逐项安装状态（未知 key 原样透传）。
  final List<InstalledAppStatus> apps;

  /// 非空表示检测失败（`installed_apps_failed` 等）。
  final String error;

  /// 原生附加告警（如候选超限截断），不翻译直出。
  final String warning;

  /// 是否失败。
  bool get failed => error.isNotEmpty;

  /// 按 key 索引。
  Map<String, InstalledAppStatus> get byKey => <String, InstalledAppStatus>{
    for (final app in apps) app.key: app,
  };
}

/// 平台能力的 Dart 门面（全部为静态方法，无需实例）。
class PlatformChannel {
  PlatformChannel._();

  static const MethodChannel _channel = MethodChannel(
    'com.cxincx.rstar_flutter/platform',
  );

  /// 测试可强制视为原生可用（配合 mock MethodChannel handler）。
  @visibleForTesting
  static bool? debugForceNative;

  /// 原生通道只在 Android 目标存在；宿主测试（Windows/Linux）直接返回兜底值，
  /// 避免未注册通道的调用悬空。
  static bool get _nativeAvailable =>
      debugForceNative ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  /// 本应用的无障碍服务是否已启用（读系统设置）。
  static Future<bool> isAccessibilityEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('isAccessibilityEnabled') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Android 12+ 系统动态主色（ARGB）；不可用/低版本返回 null。
  static Future<int?> dynamicAccentColor() async {
    try {
      return await _channel.invokeMethod<int>('dynamicAccentColor');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 同步 Android 13+ 应用级语言（B03，`android.app.LocaleManager`）。
  ///
  /// [language] 为 `system`（清空应用级覆盖）/ `zh` / `en`；原生侧同步通知与
  /// 无障碍资源语言。Android <13 或平台不可用时原生返回 false，调用方忽略；
  /// 此时原生通知跟随系统语言，Flutter UI 与 Rust 悬浮面板仍跟随配置。
  static Future<bool> setApplicationLanguage(String language) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setApplicationLanguage',
            <String, Object?>{'language': language},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 构建期内置的阿里云盘应用凭据（未配置时返回空表）。
  static Future<Map<String, String>> alipanCredentials() async {
    try {
      final map = await _channel.invokeMapMethod<String, String>(
        'alipanCredentials',
      );
      return map ?? const <String, String>{};
    } on PlatformException {
      return const <String, String>{};
    } on MissingPluginException {
      return const <String, String>{};
    }
  }

  /// 是否可挂精确闹钟（Android 12+ 需系统授权；低版本恒 true）。
  static Future<bool> canScheduleExactAlarms() async {
    try {
      return await _channel.invokeMethod<bool>('canScheduleExactAlarms') ??
          true;
    } on PlatformException {
      return true;
    } on MissingPluginException {
      return true;
    }
  }

  /// 打开系统「允许精确闹钟」设置页。
  static Future<bool> openExactAlarmSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openExactAlarmSettings') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 打开系统「无障碍」设置页（用户手动为本应用开启服务）。
  static Future<bool> openAccessibilitySettings() async {
    try {
      return await _channel.invokeMethod<bool>('openAccessibilitySettings') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 无障碍服务是否已实际连接（启用后系统可能尚未绑定）。
  static Future<bool> isAccessibilityRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isAccessibilityRunning') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 直达本应用的无障碍服务详情页（失败由 Kotlin 退回总列表）。
  static Future<bool> openAccessibilityServiceDetails() async {
    try {
      return await _channel.invokeMethod<bool>(
            'openAccessibilityServiceDetails',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 确保通知权限（Android 13+ 弹系统授权框；已授予/低版本直接 true）。
  ///
  /// 拒绝不影响自动记账入库，只影响「已记账」通知。
  static Future<bool> ensureNotificationPermission() async {
    try {
      return await _channel.invokeMethod<bool>(
            'ensureNotificationPermission',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 系统「通知使用权限」（NotificationListenerService 绑定）是否已授予本应用。
  ///
  /// 与 [ensureNotificationPermission]（POST_NOTIFICATIONS，发通知用）是两件事：
  /// 前者决定能否读取支付宝等应用的支付通知，必须由用户在系统设置里勾选。
  static Future<bool> isNotificationListenerEnabled() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isNotificationListenerEnabled',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 通知监听服务当前是否已实际连接（系统已授权但未绑定为 false）。
  static Future<bool> isNotificationListenerConnected() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isNotificationListenerConnected',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 通知栏入口/暂停/自动镜像与权限/渠道的本地状态（ADR-0069）。
  ///
  /// 平台不可用时返回 null，由调用方按「入口默认开」的回退值处理；
  /// 自动记账门控真值仍在 Rust，这里的 `autoEnabled` 只是卡片显示镜像（-1 未知）。
  static Future<AutoNativeState?> autoNativeState() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'autoNativeState',
      );
      final map = _asMap(raw);
      if (map == null) return null;
      return AutoNativeState(
        entryEnabled: map['entryEnabled'] != false,
        paused: map['paused'] == true,
        autoEnabled: _asInt(map['autoEnabled'], fallback: -1),
        notificationPermissionGranted:
            map['notificationPermissionGranted'] != false,
        keepaliveChannelEnabled: map['keepaliveChannelEnabled'] != false,
        notifAsked: map['notifAsked'] == true,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 通知权限与卡片渠道的只读状态。
  static Future<NotificationState?> notificationState() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'notificationState',
      );
      final map = _asMap(raw);
      if (map == null) return null;
      return NotificationState(
        permissionGranted: map['permissionGranted'] != false,
        channelEnabled: map['channelEnabled'] != false,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 写通知栏总开关（入口）；服务未连接时只保存，等系统绑定后出卡片。
  static Future<bool> setAutoEntryEnabled(bool enabled) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setAutoEntryEnabled',
            <String, Object?>{'enabled': enabled},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 暂停/恢复自动记账（只挡新识别）。
  static Future<bool> setAutoPaused(bool paused) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setAutoPaused',
            <String, Object?>{'paused': paused},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 清除暂停（自动记账从关到开、恢复备份后统一调用）。
  static Future<bool> clearAutoPause() async {
    try {
      return await _channel.invokeMethod<bool>('clearAutoPause') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 同步自动记账显示镜像（-1 未知 / 0 关 / 1 开）；不参与门控。
  static Future<bool> setAutoEnabledMirror(int value) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setAutoEnabledMirror',
            <String, Object?>{'value': value},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 跳系统本应用通知设置（权限/渠道警告的「去开启」）。
  static Future<bool> openNotificationSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openNotificationSettings') ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 首次使用申请通知权限；`notif_asked` 由原生侧持久化，避免每次进页面反复弹。
  static Future<bool> requestNotificationPermissionOnce() async {
    try {
      return await _channel.invokeMethod<bool>(
            'requestNotificationPermissionOnce',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 自动记账诊断快照（授权/运行/保活/每包结果码）。
  ///
  /// 只读、不新增权限；平台不可用或读取失败返回 null，由页面显示空态，
  /// 不向上抛异常。
  static Future<AutoDiagnosticsSnapshot?> autoDiagnostics() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'autoDiagnostics',
      );
      if (raw == null) return null;
      final accessibility = _asMap(raw['accessibility']);
      final notification = _asMap(raw['notification']);
      final keepalive = _asMap(raw['keepalive']);
      final packages = <AutoPackageStats>[];
      final rawApps = raw['apps'];
      if (rawApps is List) {
        for (final item in rawApps) {
          final map = _asMap(item);
          if (map == null) continue;
          final pkg = map['pkg']?.toString() ?? '';
          if (pkg.isEmpty) continue;
          packages.add(
            AutoPackageStats(
              pkg: pkg,
              count: _asInt(map['count']),
              lastEventMs: _asInt(map['lastEventMs']),
              lastResult: _asInt(map['lastResult'], fallback: -1),
            ),
          );
        }
      }
      return AutoDiagnosticsSnapshot(
        accessibilityEnabled: accessibility?['enabled'] == true,
        accessibilityRunning: accessibility?['running'] == true,
        accessibilityTool: _asBoolOrNull(accessibility?['tool']),
        notificationEnabled: notification?['enabled'] == true,
        notificationConnected: notification?['connected'] == true,
        keepaliveAttempted: keepalive?['attempted'] == true,
        keepaliveStarted: keepalive?['started'] == true,
        reconnectCount: _asInt(keepalive?['reconnects']),
        packages: packages,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 追加一行诊断日志到原生 `rstar_diag.log`（仅 Android；失败静默）。
  static Future<bool> writeDiagLog(String message) async {
    if (!_nativeAvailable) return false;
    final text = message.trim();
    if (text.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'writeDiagLog',
            <String, Object?>{'message': text},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 把诊断日志复制到应用 cache；成功返回路径，失败返回错误码。
  ///
  /// 原生侧不会抛异常，这里也把平台异常收敛成 `unavailable`。
  static Future<DiagExportResult> exportDiagLog() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'exportDiagLog',
      );
      if (raw == null) {
        return const DiagExportResult(errorCode: 'unavailable');
      }
      final path = raw['path']?.toString();
      final error =
          raw['error']?.toString() ??
          ((path != null && path.isNotEmpty) ? 'ok' : 'unavailable');
      return DiagExportResult(path: path, errorCode: error);
    } on PlatformException catch (e) {
      return DiagExportResult(errorCode: e.code);
    } on MissingPluginException {
      return const DiagExportResult(errorCode: 'unavailable');
    }
  }

  /// 打开系统「通知使用权限」列表（`ACTION_NOTIFICATION_LISTENER_SETTINGS`）。
  static Future<bool> openNotificationListenerSettings() async {
    try {
      return await _channel.invokeMethod<bool>(
            'openNotificationListenerSettings',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 开发者真机采样通道状态（Card 1 `devCaptureStatus`）。
  ///
  /// 平台不可用/异常时返回 [DevCaptureStatus.disabled] 安全默认值，不向上抛异常。
  static Future<DevCaptureStatus> devCaptureStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'devCaptureStatus',
      );
      return _parseDevCaptureStatus(raw);
    } on PlatformException {
      return const DevCaptureStatus.disabled();
    } on MissingPluginException {
      return const DevCaptureStatus.disabled();
    }
  }

  /// 启停开发者真机采样通道（开启起回环服务与悬浮胶囊，关闭即停并清空）。
  ///
  /// 原生返回最新状态；平台不可用/异常时回退安全默认值，由页面以
  /// [devCaptureStatus] 的返回为准刷新。
  static Future<DevCaptureStatus> devCaptureSetEnabled(bool enabled) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'devCaptureSetEnabled',
        <String, Object?>{'enabled': enabled},
      );
      return _parseDevCaptureStatus(raw);
    } on PlatformException {
      return const DevCaptureStatus.disabled();
    } on MissingPluginException {
      return const DevCaptureStatus.disabled();
    }
  }

  /// 设置通知旁路子开关；总开关关闭时原生保持关闭。
  static Future<DevCaptureStatus> devCaptureSetNoticeEnabled(
    bool enabled,
  ) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'devCaptureSetNoticeEnabled',
        <String, Object?>{'enabled': enabled},
      );
      return _parseDevCaptureStatus(raw);
    } on PlatformException {
      return const DevCaptureStatus.disabled();
    } on MissingPluginException {
      return const DevCaptureStatus.disabled();
    }
  }

  static DevCaptureStatus _parseDevCaptureStatus(Object? raw) {
    final map = _asMap(raw);
    if (map == null) return const DevCaptureStatus.disabled();
    final reason = map['ocrUnavailableReason']?.toString();
    return DevCaptureStatus(
      enabled: map['enabled'] == true,
      port: _asInt(map['port']),
      noticeEnabled: map['noticeEnabled'] == true,
      accessibilityRunning: map['accessibilityRunning'] == true,
      notificationListenerConnected:
          map['notificationListenerConnected'] == true,
      ocrSupported: map['ocrSupported'] == true,
      ocrUnavailableReason: reason == null || reason.isEmpty ? null : reason,
    );
  }

  /// 挂起每日提醒（本地时间 [hour]:[minute]）；成功只代表已交给系统闹钟。
  static Future<bool> scheduleDailyReminder({
    required int hour,
    required int minute,
  }) async {
    try {
      return await _channel.invokeMethod<bool>(
            'scheduleDailyReminder',
            <String, Object?>{'hour': hour, 'minute': minute},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 取消每日提醒。
  static Future<bool> cancelDailyReminder() async {
    try {
      return await _channel.invokeMethod<bool>('cancelDailyReminder') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 系统侧是否已挂起提醒（SharedPreferences 状态）。
  static Future<bool> dailyReminderEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('dailyReminderEnabled') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 打开浏览器的最长等待。
  ///
  /// 个别 ROM 上平台通道可能不返回结果；此时按失败处理，让页面展示
  /// 可复制链接比让按钮一直无响应更可靠。
  static const Duration kOpenUrlTimeout = Duration(seconds: 5);

  /// 用系统浏览器打开 URL（详细结果；总开关关闭时返回 [PlatformActionResult.networkDisabled]）。
  static Future<PlatformActionResult> openUrlResult(
    String url, {
    Duration timeout = kOpenUrlTimeout,
  }) async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return PlatformActionResult.networkDisabled;
    }
    try {
      final opened =
          await _channel
              .invokeMethod<bool>('openUrl', <String, Object?>{'url': url})
              .timeout(timeout) ??
          false;
      return opened ? PlatformActionResult.ok : PlatformActionResult.failed;
    } on TimeoutException {
      return PlatformActionResult.failed;
    } on PlatformException {
      return PlatformActionResult.failed;
    } on MissingPluginException {
      return PlatformActionResult.failed;
    }
  }

  /// 用系统浏览器打开 URL（更新页 Release 页等外部链接）。
  ///
  /// 保留旧 bool 签名兼容既有调用方/测试；内部走 [openUrlResult]。
  static Future<bool> openUrl(
    String url, {
    Duration timeout = kOpenUrlTimeout,
  }) async {
    final result = await openUrlResult(url, timeout: timeout);
    return result == PlatformActionResult.ok;
  }

  /// 让用户选一个文件（SAF），带限额复制到 cache。
  ///
  /// 取消与复制失败可区分：失败带错误码，由页面给出可行动提示。
  static Future<PickedFile> pickFile() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('pickFile');
      if (raw is Map) {
        return PickedFile(
          path: raw['path']?.toString(),
          name: raw['name']?.toString() ?? '',
          cacheCopy: raw['cached'] == true,
        );
      }
      // 兼容旧通道返回值（纯路径）。
      return PickedFile(path: raw?.toString());
    } on PlatformException catch (e) {
      return PickedFile(errorCode: e.code);
    } on MissingPluginException {
      return const PickedFile(errorCode: 'unavailable');
    }
  }

  /// 查询 [path] 所在卷对 App 可用的字节数；平台不可用/异常返回 null。
  ///
  /// Android 侧用 `StatFs.availableBytes`（不新增权限）；[path] 尚未创建时
  /// 原生会沿父目录找到最近的已存在目录再查询。
  static Future<int?> storageFreeBytes(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return null;
    try {
      return await _channel.invokeMethod<int>(
        'storageFreeBytes',
        <String, Object?>{'path': trimmed},
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 原生检测已装应用（ADR-0082 §5.7）。
  ///
  /// [apps] 由 Dart 按当前 `rule_catalog` 生成：`[{key, name, probePackages}]`；
  /// 原生不读订阅文件、不枚举全部应用，只查询传入的 probe 包并返回
  /// `{order, apps, warning?}` 或 `{error}`。平台不可用/异常统一返回错误码，
  /// 由页面显示横幅并按未检测分组，不伪造已安装。
  static Future<InstalledAppsMatch> matchInstalledApps(
    List<Map<String, Object?>> apps, {
    bool forceRefresh = false,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'matchInstalledApps',
        <String, Object?>{'apps': apps, 'forceRefresh': forceRefresh},
      );
      if (raw is! Map) {
        return const InstalledAppsMatch(error: 'installed_apps_failed');
      }
      final error = raw['error']?.toString() ?? '';
      if (error.isNotEmpty) {
        return InstalledAppsMatch(error: error);
      }
      final order = <String>[
        if (raw['order'] is List)
          for (final item in raw['order'] as List) item.toString(),
      ];
      final statuses = <InstalledAppStatus>[];
      final rawApps = raw['apps'];
      if (rawApps is List) {
        for (final item in rawApps) {
          if (item is! Map) continue;
          final key = item['key']?.toString();
          if (key == null || key.isEmpty) continue;
          final rawCode = item['versionCode'];
          final versionCode = rawCode is int
              ? rawCode
              : int.tryParse(rawCode?.toString() ?? '');
          statuses.add(
            InstalledAppStatus(
              key: key,
              installed: item['installed'] == true,
              versionName: item['versionName']?.toString(),
              versionCode: versionCode,
            ),
          );
        }
      }
      return InstalledAppsMatch(
        order: order,
        apps: statuses,
        warning: raw['warning']?.toString() ?? '',
      );
    } on PlatformException catch (e) {
      return InstalledAppsMatch(
        error: e.code.isEmpty ? 'installed_apps_failed' : e.code,
      );
    } on MissingPluginException {
      return const InstalledAppsMatch(error: 'installed_apps_failed');
    } catch (_) {
      return const InstalledAppsMatch(error: 'installed_apps_failed');
    }
  }

  /// 原生加载已匹配已装应用的图标（C2）。
  ///
  /// [items] 为 `[{key, probePackages}]`；原生只按传入的精确包名查询，
  /// 返回 `{icons: {key: bytes}}` 或 `{error}`。任何失败/畸形响应都收敛为
  /// 空 map，由 UI 回退到现有内置图标，不显示破图。
  static Future<Map<String, Uint8List>> loadInstalledAppIcons(
    List<Map<String, Object?>> items, {
    bool forceRefresh = false,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'loadInstalledAppIcons',
        <String, Object?>{'items': items, 'forceRefresh': forceRefresh},
      );
      if (raw is! Map) return const <String, Uint8List>{};
      final error = raw['error']?.toString() ?? '';
      if (error.isNotEmpty) return const <String, Uint8List>{};
      final rawIcons = raw['icons'];
      if (rawIcons is! Map) return const <String, Uint8List>{};
      final icons = <String, Uint8List>{};
      for (final entry in rawIcons.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String || key.isEmpty) return const <String, Uint8List>{};
        if (value is! Uint8List || value.isEmpty) {
          return const <String, Uint8List>{};
        }
        icons[key] = value;
      }
      return icons;
    } on PlatformException {
      return const <String, Uint8List>{};
    } on MissingPluginException {
      return const <String, Uint8List>{};
    } catch (_) {
      return const <String, Uint8List>{};
    }
  }

  /// 标记恢复临界区状态（Android 侧用于让无障碍/通知事件延后重试）。
  ///
  /// 这是纯系统胶水标志，不是 FRB 契约；失败静默——Rust 侧的恢复门才是
  /// 强制门，这里只用于减少自动记账事件的丢失。
  static void setRecoveryInProgress(bool inProgress) {
    if (!_nativeAvailable) return;
    // 尽力而为：不等待原生回执，恢复流程不被平台通道拖住；强制门在 Rust。
    unawaited(
      _channel
          .invokeMethod<void>('setRecoveryInProgress', <String, Object?>{
            'inProgress': inProgress,
          })
          .catchError((Object _) {
            // 原生不可用不影响恢复本身。
          }),
    );
  }

  /// 读取备份密码存储状态：`has` = 可解密；`error` 非空 = 密码不可用。
  static Future<({bool has, String error})> backupPasswordStatus() async {
    if (!_nativeAvailable) return (has: false, error: 'unavailable');
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'backupPasswordStatus',
      );
      return (has: raw?['has'] == true, error: raw?['error']?.toString() ?? '');
    } on PlatformException catch (e) {
      return (has: false, error: e.code);
    } on MissingPluginException {
      return (has: false, error: 'unavailable');
    }
  }

  /// 保存备份密码（原生用 Keystore 包裹后存 SharedPreferences）。
  static Future<bool> setBackupPassword(String password) async {
    if (!_nativeAvailable) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'setBackupPassword',
            <String, Object?>{'password': password},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 取回备份密码明文（仅查看/自动备份调用瞬间）。
  static Future<String?> getBackupPassword() async {
    if (!_nativeAvailable) return null;
    try {
      return await _channel.invokeMethod<String>('getBackupPassword');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 清除备份密码（删除 prefs 密文与 Keystore 别名）。
  static Future<bool> clearBackupPassword() async {
    if (!_nativeAvailable) return false;
    try {
      return await _channel.invokeMethod<bool>('clearBackupPassword') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 查询多槽位凭据存储状态：`has` = 可解密；`error` 非空 = 该槽不可用。
  static Future<({bool has, String error})> secretStatus(String slot) async {
    if (!_nativeAvailable) return (has: false, error: 'unavailable');
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'secretStatus',
        <String, Object?>{'slot': slot},
      );
      return (has: raw?['has'] == true, error: raw?['error']?.toString() ?? '');
    } on PlatformException catch (e) {
      return (has: false, error: e.code.isEmpty ? 'unavailable' : e.code);
    } on MissingPluginException {
      return (has: false, error: 'unavailable');
    }
  }

  /// 读取指定槽位明文；不存在/失败返回 null。
  static Future<String?> secretGet(String slot) async {
    if (!_nativeAvailable) return null;
    try {
      return await _channel.invokeMethod<String>('secretGet', <String, Object?>{
        'slot': slot,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 保存/覆盖指定槽位的值（原生 Keystore 加密后存独立 SharedPreferences）。
  static Future<bool> secretSet(String slot, String value) async {
    if (!_nativeAvailable) return false;
    try {
      return await _channel.invokeMethod<bool>('secretSet', <String, Object?>{
            'slot': slot,
            'value': value,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 只清除指定槽位（未知槽位原生返回 false）。
  static Future<bool> secretClear(String slot) async {
    if (!_nativeAvailable) return false;
    try {
      return await _channel.invokeMethod<bool>('secretClear', <String, Object?>{
            'slot': slot,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 同步多条本地提醒（先撤销旧列表，再按新列表挂起）。
  static Future<bool> syncReminders(List<ScheduledReminder> items) async {
    try {
      return await _channel.invokeMethod<bool>(
            'syncReminders',
            <String, Object?>{
              'items': <Map<String, Object?>>[
                for (final item in items)
                  <String, Object?>{
                    'id': item.id,
                    'timeMs': item.timeMs,
                    'title': item.title,
                    'text': item.text,
                    'route': item.route,
                    'alarm': item.alarm,
                  },
              ],
            },
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 撤销全部本地提醒。
  static Future<bool> cancelAllReminders() async {
    try {
      return await _channel.invokeMethod<bool>('cancelAllReminders') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 用系统分享面板分享一个应用内文件（照片/导出包）。
  static Future<bool> shareFile(
    String path, {
    String mime = 'application/octet-stream',
  }) async {
    try {
      return await _channel.invokeMethod<bool>('shareFile', <String, Object?>{
            'path': path,
            'mime': mime,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 让用户选另存为位置并写入 [srcPath] 的内容；三态区分成功/取消/失败。
  ///
  /// 原生旧协议返回 bool：`true` = saved，`false`/null = cancelled；
  /// `PlatformException`/`MissingPluginException` = failed。
  static Future<SaveFileAsResult> saveFileAsResult(
    String srcPath,
    String name,
  ) async {
    try {
      final ok = await _channel.invokeMethod<bool>(
        'saveFileAs',
        <String, Object?>{'srcPath': srcPath, 'name': name},
      );
      return ok == true ? SaveFileAsResult.saved : SaveFileAsResult.cancelled;
    } on PlatformException {
      return SaveFileAsResult.failed;
    } on MissingPluginException {
      return SaveFileAsResult.failed;
    }
  }

  /// 让用户选另存为位置并写入 [srcPath] 的内容；成功返回 true。
  ///
  /// 保留旧 bool 签名兼容既有调用方；内部委托 [saveFileAsResult]。
  static Future<bool> saveFileAs(String srcPath, String name) async {
    final result = await saveFileAsResult(srcPath, name);
    return result == SaveFileAsResult.saved;
  }

  /// 让无障碍服务弹出自动记账确认面板（服务未启用时静默）。
  static Future<bool> showPreviewPanel(int draftId) async {
    try {
      return await _channel.invokeMethod<bool>(
            'showPreviewPanel',
            <String, Object?>{'draftId': draftId},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 打开应用内阿里云盘网页授权页（详细结果；总开关关闭时不调原生）。
  ///
  /// [state] 为本次授权会话的一次性随机值，原生侧用它校验回调。
  static Future<PlatformActionResult> startAlipanAuthResult(
    String url, {
    required String state,
  }) async {
    try {
      await NetworkGate.instance.guard();
    } on NetworkDisabledException {
      return PlatformActionResult.networkDisabled;
    }
    try {
      final started =
          await _channel.invokeMethod<bool>(
            'startAlipanAuth',
            <String, Object?>{'url': url, 'state': state},
          ) ??
          false;
      return started ? PlatformActionResult.ok : PlatformActionResult.failed;
    } on PlatformException {
      return PlatformActionResult.failed;
    } on MissingPluginException {
      return PlatformActionResult.failed;
    }
  }

  /// 打开应用内阿里云盘网页授权页（WebView，自动提取 code）。
  ///
  /// [state] 为本次授权会话的一次性随机值，原生侧用它校验回调。
  static Future<bool> startAlipanAuth(
    String url, {
    required String state,
  }) async {
    final result = await startAlipanAuthResult(url, state: state);
    return result == PlatformActionResult.ok;
  }

  /// 指定包名是否已安装（保留：后续移动应用一键授权用）。
  static Future<bool> isAppInstalled(String package) async {
    try {
      return await _channel.invokeMethod<bool>(
            'isAppInstalled',
            <String, Object?>{'package': package},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Completer<AuthCallback>? _authWait;

  /// 日期/时间/时区变化监听（F2-03；仅应用存活时由 Android 广播触发）。
  static void Function()? _systemDateListener;
  static bool _handlerInstalled = false;

  /// 注册日期变化监听（会安装统一的平台回调处理器）。
  static set onSystemDateChanged(void Function()? listener) {
    _systemDateListener = listener;
    _ensureHandler();
  }

  /// 统一平台回调：授权码 + 日期变化；只安装一次，避免覆盖已有处理器。
  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'systemDateChanged') {
        _systemDateListener?.call();
        return null;
      }
      if (call.method != 'alipanAuthCode') return null;
      final args = call.arguments;
      String? code;
      String? error;
      String? state;
      if (args is Map) {
        code = args['code']?.toString();
        error = args['error']?.toString();
        state = args['state']?.toString();
      }
      _finishAuth(code, error, state);
      return null;
    });
  }

  /// 等待阿里云盘授权回调（code + 本次会话 state）。
  ///
  /// 回调由系统 deep link（scheme `ypauth<client_id>`）或应用内 WebView 触发，
  /// 见 `AlipanAuthActivity` / [MainActivity.deliverAuth]。
  static Future<AuthCallback> waitAuthCode({
    Duration timeout = const Duration(minutes: 5),
  }) {
    final completer = Completer<AuthCallback>();
    _authWait = completer;
    _ensureHandler();
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _authWait = null;
        throw TimeoutException('授权超时');
      },
    );
  }

  /// 取消尚未到达的授权等待（例如授权页启动前总开关关闭/启动失败）。
  ///
  /// 不触发原生调用；内部完成等待并清理定时器，调用方应先挂好错误处理。
  static void cancelAuthWait() {
    final wait = _authWait;
    _authWait = null;
    if (wait != null && !wait.isCompleted) {
      wait.completeError(StateError('authorization cancelled'));
    }
  }

  /// 进程被杀后重启时取走落地的授权回调（无则 null）。
  static Future<AuthCallback?> takePendingAuthCode() async {
    try {
      final map = await _channel.invokeMethod<Map<Object?, Object?>>(
        'takePendingAuthCode',
      );
      final code = map?['code']?.toString();
      if (code == null || code.isEmpty) return null;
      return AuthCallback(code: code, state: map?['state']?.toString() ?? '');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static void _finishAuth(String? code, String? error, String? state) {
    final wait = _authWait;
    _authWait = null;
    if (wait == null || wait.isCompleted) return;
    if (code != null && code.isNotEmpty) {
      wait.complete(AuthCallback(code: code, state: state ?? ''));
    } else {
      wait.completeError(StateError(error ?? 'authorization failed'));
    }
  }

  /// 设备名（如「`<Brand> <Model>`」），失败返回空串。
  static Future<String> deviceLabel() async {
    try {
      return await _channel.invokeMethod<String>('deviceLabel') ?? '';
    } on PlatformException {
      return '';
    } on MissingPluginException {
      return '';
    }
  }

  /// 当前活动网络是否为非计费 Wi-Fi（自动云备份/照片同步网络门控）。
  ///
  /// 原生只在 Android 提供；无活动网络、非 Wi-Fi、计费网络、低版本、平台
  /// 不可用或读取异常均返回 false，不向上抛异常。
  static Future<bool> isUnmeteredWifi() async {
    if (!_nativeAvailable) return false;
    try {
      return await _channel.invokeMethod<bool>('isUnmeteredWifi') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 应用版本信息（RP-34）：版本名/versionCode 由原生 PackageManager 提供，
  /// 不在 Dart 硬编码第二份；读取失败返回 null（关于页显示未知）。
  static Future<AppVersion?> appVersion() async {
    try {
      final map = await _channel.invokeMethod<Map<Object?, Object?>>(
        'appVersion',
      );
      if (map == null) return null;
      return AppVersion(
        versionName: map['versionName']?.toString() ?? '',
        versionCode: _asInt(map['versionCode']),
        packageName: map['packageName']?.toString() ?? '',
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static int _asInt(Object? value, {int fallback = 0}) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? fallback;
  }

  static bool? _asBoolOrNull(Object? value) => value is bool ? value : null;

  static Map<Object?, Object?>? _asMap(Object? value) =>
      value is Map ? value : null;
}

/// 通知栏入口/暂停/自动镜像的本地状态（ADR-0069）。
class AutoNativeState {
  /// 创建状态快照。
  const AutoNativeState({
    required this.entryEnabled,
    required this.paused,
    required this.autoEnabled,
    required this.notificationPermissionGranted,
    required this.keepaliveChannelEnabled,
    required this.notifAsked,
  });

  /// 通知栏总开关（入口）；缺失按开。
  final bool entryEnabled;

  /// 自动记账暂停（只挡新识别）。
  final bool paused;

  /// 自动记账显示镜像：-1 未知 / 0 关 / 1 开。
  final int autoEnabled;

  /// Android 13+ 通知权限是否已授予。
  final bool notificationPermissionGranted;

  /// 「自动记账运行中」卡片渠道是否未被关闭。
  final bool keepaliveChannelEnabled;

  /// 是否已申请过通知权限（防止每次进页面反复弹）。
  final bool notifAsked;
}

/// 通知权限与卡片渠道的只读状态。
class NotificationState {
  /// 创建状态快照。
  const NotificationState({
    required this.permissionGranted,
    required this.channelEnabled,
  });

  /// POST_NOTIFICATIONS 是否已授予。
  final bool permissionGranted;

  /// 卡片渠道是否未被关闭。
  final bool channelEnabled;
}

/// 一条待挂起的本地提醒。
class ScheduledReminder {
  /// 创建提醒。
  const ScheduledReminder({
    required this.id,
    required this.timeMs,
    required this.title,
    required this.text,
    this.route = '/',
    this.alarm = false,
  });

  /// 稳定 id（同一业务事件重复同步时覆盖旧闹钟）。
  final int id;

  /// 触发时间（毫秒 UTC）。
  final int timeMs;

  /// 通知标题。
  final String title;

  /// 通知正文。
  final String text;

  /// 点击后打开的命名路由。
  final String route;

  /// 是否按「闹钟」发送（高优先级 + 响铃/振动）。
  final bool alarm;
}

/// 应用版本信息（来自 Android PackageManager）。
class AppVersion {
  /// 创建版本信息。
  const AppVersion({
    required this.versionName,
    required this.versionCode,
    required this.packageName,
  });

  /// 版本名（如 `1.0.0`）。
  final String versionName;

  /// 单调递增的 versionCode。
  final int versionCode;

  /// 包名。
  final String packageName;
}

/// 一次授权回调：授权码 + 本次会话的一次性 state。
class AuthCallback {
  /// 创建回调。
  const AuthCallback({required this.code, required this.state});

  /// 授权码。
  final String code;

  /// 原生回传的会话 state（未携带时为空串）。
  final String state;
}

/// 自动记账诊断快照（原生只读汇总；不载荷任何页面/通知文本）。
class AutoDiagnosticsSnapshot {
  /// 创建快照。
  const AutoDiagnosticsSnapshot({
    required this.accessibilityEnabled,
    required this.accessibilityRunning,
    required this.accessibilityTool,
    required this.notificationEnabled,
    required this.notificationConnected,
    required this.keepaliveAttempted,
    required this.keepaliveStarted,
    required this.reconnectCount,
    required this.packages,
  });

  /// 系统无障碍授权是否已勾选本应用。
  final bool accessibilityEnabled;

  /// 无障碍服务是否已实际连接（授权后系统可能尚未绑定）。
  final bool accessibilityRunning;

  /// 系统是否把服务当作 accessibility tool；null = 系统不提供该信息。
  final bool? accessibilityTool;

  /// 系统「通知使用权限」是否已授予。
  final bool notificationEnabled;

  /// 通知监听服务是否已实际连接。
  final bool notificationConnected;

  /// 是否尝试过前台保活。
  final bool keepaliveAttempted;

  /// 最近一次前台保活是否成功。
  final bool keepaliveStarted;

  /// 服务被系统重新连接的次数。
  final int reconnectCount;

  /// 按包名的事件统计（可能为空）。
  final List<AutoPackageStats> packages;
}

/// 单个包名的事件统计。
class AutoPackageStats {
  /// 创建统计。
  const AutoPackageStats({
    required this.pkg,
    required this.count,
    required this.lastEventMs,
    required this.lastResult,
  });

  /// 来源包名。
  final String pkg;

  /// 观察到的事件数。
  final int count;

  /// 最后一次事件时间（毫秒 UTC）。
  final int lastEventMs;

  /// 最后一次处置结果码（0..5；-1 = 尚无结果）。
  final int lastResult;
}

/// 诊断日志导出结果。
class DiagExportResult {
  /// 创建结果。
  const DiagExportResult({this.path, this.errorCode = ''});

  /// cache 中的副本路径（成功时非空）。
  final String? path;

  /// 错误码（ok/no_log/no_external_dir/copy_failed/unavailable）。
  final String errorCode;

  /// 成功拿到可另存的文件。
  bool get ok => path != null && path!.isNotEmpty;

  /// 原生侧没有日志文件（尚未产生诊断行）。
  bool get noLog => errorCode == 'no_log';
}

/// 开发者真机采样通道的只读状态（Card 1 `DevCaptureBridge.status`）。
class DevCaptureStatus {
  /// 创建状态快照。
  const DevCaptureStatus({
    required this.enabled,
    required this.port,
    required this.noticeEnabled,
    required this.accessibilityRunning,
    required this.notificationListenerConnected,
    required this.ocrSupported,
    this.ocrUnavailableReason,
  });

  /// 安全默认：通道关闭、未监听、两项权限未连接、OCR 不可用。
  const DevCaptureStatus.disabled()
    : enabled = false,
      port = 0,
      noticeEnabled = false,
      accessibilityRunning = false,
      notificationListenerConnected = false,
      ocrSupported = false,
      ocrUnavailableReason = 'unavailable';

  /// 默认端口（占用时原生顺延；未监听时页面按此默认值提示）。
  static const int defaultPort = 18765;

  /// 总开关是否开启。
  final bool enabled;

  /// 当前监听端口；0 表示未监听。
  final int port;

  /// 持续监测通知子开关是否开启（总开关关闭时恒为 false）。
  final bool noticeEnabled;

  /// 无障碍服务是否已实际连接。
  final bool accessibilityRunning;

  /// 通知监听服务是否已实际连接。
  final bool notificationListenerConnected;

  /// 本机 OCR 是否可用（Android 12+ 且 arm64 且引擎就绪）。
  final bool ocrSupported;

  /// OCR 不可用原因码（如 `api_below_31` / `no_arm64`）；可用时为 null。
  final String? ocrUnavailableReason;

  /// 用于展示与命令的端口：未监听时回落到默认端口。
  int get displayPort => port > 0 ? port : defaultPort;
}
