// 悬浮记账面板宿主协议：rstar/record_panel 强类型 MethodChannel 适配。
// Dart 只负责 UI 状态与同步命令回执；重活结果由宿主用 commandResult/photoResult 回传。
library;

import 'package:flutter/services.dart';

/// 面板进程内通道名。
const String kRecordPanelChannelName = 'rstar/record_panel';

/// 协议版本（与宿主/Rust 固定口径）。
const int kRecordPanelProtocolVersion = 1;

/// payload schema 版本（89-2 起的 v2 合同）。
const int kRecordPanelPayloadVersion = 2;

/// Dart → 宿主命令类型。
abstract final class RecordPanelCommandType {
  static const String save = 'save';
  static const String discardAndClose = 'discardAndClose';
  static const String dismiss = 'dismiss';
  static const String saveDraftClose = 'saveDraftClose';
  static const String createGroup = 'createGroup';
  static const String createCategory = 'createCategory';
  static const String pickPhoto = 'pickPhoto';
}

/// 宿主 `photoResult.code` 取值。
///
/// 该映射未由冻结方案钉死；Dart 侧同时接受数字码与防御性字符串名，
/// 宿主 89-4 需按同一组整数码回传：
/// 0=已取图、1=取消、2=不可用、3=空图/不可读、4=过大、5=处理失败。
abstract final class RecordPanelPhotoCode {
  static const int picked = 0;
  static const int canceled = 1;
  static const int unavailable = 2;
  static const int empty = 3;
  static const int tooLarge = 4;
  static const int failed = 5;

  /// 解析宿主传入的 code（数字或字符串名）；无法识别返回 null。
  static int? parse(Object? raw) {
    if (raw is num) {
      final code = raw.toInt();
      if (code >= picked && code <= failed) return code;
      return null;
    }
    if (raw is String) {
      switch (raw.trim().toLowerCase()) {
        case 'picked':
        case 'ok':
        case 'success':
          return picked;
        case 'canceled':
        case 'cancelled':
        case 'cancel':
          return canceled;
        case 'unavailable':
        case 'no_activity':
        case 'register_failed':
          return unavailable;
        case 'empty':
        case 'empty_photo':
          return empty;
        case 'too_large':
        case 'toolarge':
        case 'oversize':
          return tooLarge;
        case 'failed':
        case 'error':
          return failed;
      }
    }
    return null;
  }
}

/// 宿主 → Dart 消息回调。
typedef RecordPanelHostCallHandler = Future<void> Function(
  String method,
  Map<Object?, Object?> args,
);

/// 面板与宿主之间的通道抽象（测试可注入 fake）。
abstract class RecordPanelGateway {
  /// 注册宿主消息处理器（每 engine 一次）。
  void attach(RecordPanelHostCallHandler handler);

  /// 注销宿主消息处理器。
  void detach();

  /// 入口就绪；每 engine 一次。
  Future<void> sendOverlayReady({required int engineEpoch});

  /// 首张真实面板 raster 完成后上报；每会话一次。
  Future<void> sendInteractive({required int sessionId});

  /// 发送命令并读取宿主同步接受回执。
  Future<bool> sendCommand({
    required int sessionId,
    required int requestId,
    required String type,
    required Map<String, Object?> body,
  });

  /// 内部 sheet 已由 Flutter pop。
  Future<void> sendBackHandled({
    required int sessionId,
    required Object? backToken,
  });

  /// 退场动画完成；每个 closing token 只应发送一次。
  Future<void> sendCloseAck({required int sessionId});
}

/// 解析 `command` 宿主同步回执：接受 bool 或 `{accepted: bool}`；
/// 其他值（含 null/异常）一律视为拒绝。
bool parseRecordPanelCommandAccepted(Object? raw) {
  if (raw is bool) return raw;
  if (raw is Map) {
    final accepted = raw['accepted'];
    if (accepted is bool) return accepted;
  }
  return false;
}

/// 生产实现：`MethodChannel('rstar/record_panel')`。
class MethodChannelRecordPanelGateway implements RecordPanelGateway {
  /// 创建通道适配器。
  MethodChannelRecordPanelGateway({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(kRecordPanelChannelName);

  final MethodChannel _channel;
  RecordPanelHostCallHandler? _handler;

  @override
  void attach(RecordPanelHostCallHandler handler) {
    _handler = handler;
    _channel.setMethodCallHandler(_handleCall);
  }

  @override
  void detach() {
    _handler = null;
    _channel.setMethodCallHandler(null);
  }

  Future<Object?> _handleCall(MethodCall call) async {
    final raw = call.arguments;
    final args = raw is Map
        ? Map<Object?, Object?>.from(raw)
        : <Object?, Object?>{};
    final handler = _handler;
    if (handler != null) {
      await handler(call.method, args);
    }
    return null;
  }

  Future<Object?> _invoke(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> sendOverlayReady({required int engineEpoch}) async {
    await _invoke('overlayReady', <String, Object?>{
      'engineEpoch': engineEpoch,
    });
  }

  @override
  Future<void> sendInteractive({required int sessionId}) async {
    await _invoke('interactive', <String, Object?>{'sessionId': sessionId});
  }

  @override
  Future<bool> sendCommand({
    required int sessionId,
    required int requestId,
    required String type,
    required Map<String, Object?> body,
  }) async {
    final raw = await _invoke('command', <String, Object?>{
      'sessionId': sessionId,
      'requestId': requestId,
      'type': type,
      'body': body,
    });
    return parseRecordPanelCommandAccepted(raw);
  }

  @override
  Future<void> sendBackHandled({
    required int sessionId,
    required Object? backToken,
  }) async {
    await _invoke('backHandled', <String, Object?>{
      'sessionId': sessionId,
      'backToken': backToken,
    });
  }

  @override
  Future<void> sendCloseAck({required int sessionId}) async {
    await _invoke('closeAck', <String, Object?>{'sessionId': sessionId});
  }
}
