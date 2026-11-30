// 平台通道封装（WP-23a/23b，ADR-0019 D3）：无障碍状态/设置页、浏览器、SAF 选文件/另存为。
//
// Kotlin 实现在 `app/android/app/src/main/kotlin/.../MainActivity.kt`，
// channel 名与 [MainActivity] 常量严格一致；失败一律兜底（不向上抛平台异常）。
library;

import 'dart:async';

import 'package:flutter/services.dart';

/// 平台能力的 Dart 门面（全部为静态方法，无需实例）。
class PlatformChannel {
  PlatformChannel._();

  static const MethodChannel _channel = MethodChannel(
    'com.cxincx.rstar_flutter/platform',
  );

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

  /// 用系统浏览器打开 URL（阿里云盘授权页）。
  static Future<bool> openUrl(String url) async {
    try {
      return await _channel.invokeMethod<bool>('openUrl', <String, Object?>{
            'url': url,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 让用户选一个文件（SAF），成功返回 cache 内的副本路径，取消/失败返回 null。
  static Future<String?> pickFile() async {
    try {
      return await _channel.invokeMethod<String>('pickFile');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 让用户选另存为位置并写入 [srcPath] 的内容；成功返回 true。
  static Future<bool> saveFileAs(String srcPath, String name) async {
    try {
      return await _channel.invokeMethod<bool>('saveFileAs', <String, Object?>{
            'srcPath': srcPath,
            'name': name,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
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

  /// 打开应用内阿里云盘网页授权页（WebView，自动提取 code）。
  ///
  /// [state] 为本次授权会话的一次性随机值，原生侧用它校验回调。
  static Future<bool> startAlipanAuth(String url, {required String state}) async {
    try {
      return await _channel.invokeMethod<bool>(
            'startAlipanAuth',
            <String, Object?>{'url': url, 'state': state},
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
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

  /// 等待阿里云盘授权回调（code + 本次会话 state）。
  ///
  /// 回调由系统 deep link（scheme `ypauth<client_id>`）或应用内 WebView 触发，
  /// 见 `AlipanAuthActivity` / [MainActivity.deliverAuth]。
  static Future<AuthCallback> waitAuthCode({
    Duration timeout = const Duration(minutes: 5),
  }) {
    final completer = Completer<AuthCallback>();
    _authWait = completer;
    _channel.setMethodCallHandler((MethodCall call) async {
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
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _authWait = null;
        throw TimeoutException('授权超时');
      },
    );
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

  /// 设备名（如「Xiaomi 23127PN0CC」），失败返回空串。
  static Future<String> deviceLabel() async {
    try {
      return await _channel.invokeMethod<String>('deviceLabel') ?? '';
    } on PlatformException {
      return '';
    } on MissingPluginException {
      return '';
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

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }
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
