// 备份/照片同步的联网策略（B3b）：全局 NetworkGate 之外，再按「仅 Wi-Fi」
// 设置约束自动云备份、快速同步与照片增量同步；本地备份不受网络限制。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'backup_settings.dart';
import 'platform/channel.dart';

/// 移动网络下执行手动云同步前的稳定错误码。
const String kWifiConfirmationRequiredCode = 'wifi_only_confirmation_required';

/// 非 Wi-Fi 自动/手动同步需要确认时抛出的稳定异常。
class WifiConfirmationRequiredException implements Exception {
  /// 创建异常。
  const WifiConfirmationRequiredException([
    this.message = '当前不在非计费 Wi-Fi 下，需要确认后继续',
  ]);

  /// 稳定错误码。
  static const String code = kWifiConfirmationRequiredCode;

  /// 可读短句。
  final String message;

  @override
  String toString() => '$code: $message';
}

/// 一次网络门控判定结果。
enum BackupNetworkDecision {
  /// 允许执行。
  allowed,

  /// 自动任务在非 Wi-Fi 下静默跳过（不写状态）。
  skippedWifiOnly,

  /// 手动任务需要用户显式确认手机流量后才允许。
  needsWifiConfirmation,
}

/// 备份网络策略（默认走原生 `PlatformChannel.isUnmeteredWifi`）。
class BackupNetworkPolicy {
  BackupNetworkPolicy._();

  /// 测试缝：覆盖原生非计费 Wi-Fi 探测（生产禁止赋值）。
  @visibleForTesting
  static Future<bool> Function()? debugIsUnmeteredWifi;

  /// 当前活动网络是否是非计费 Wi-Fi；异常/平台不支持按 false。
  static Future<bool> isUnmeteredWifi() async {
    final override = debugIsUnmeteredWifi;
    if (override != null) {
      try {
        return await override();
      } catch (_) {
        return false;
      }
    }
    try {
      return await PlatformChannel.isUnmeteredWifi();
    } catch (_) {
      return false;
    }
  }

  /// 统一判定：`wifiOnly` 关闭时不限制网络；打开时自动任务只在非计费
  /// Wi-Fi 执行，手动任务在移动网络下需 `allowCellular` 显式确认。
  static Future<BackupNetworkDecision> decide({
    required bool wifiOnly,
    required bool manual,
    bool allowCellular = false,
  }) async {
    if (!wifiOnly) return BackupNetworkDecision.allowed;
    final wifi = await isUnmeteredWifi();
    if (wifi) return BackupNetworkDecision.allowed;
    if (!manual) return BackupNetworkDecision.skippedWifiOnly;
    return allowCellular
        ? BackupNetworkDecision.allowed
        : BackupNetworkDecision.needsWifiConfirmation;
  }

  /// 按当前统一设置判定。
  static Future<BackupNetworkDecision> decideWithSettings({
    required BackupSettings settings,
    required bool manual,
    bool allowCellular = false,
  }) => decide(
    wifiOnly: settings.wifiOnly,
    manual: manual,
    allowCellular: allowCellular,
  );

  /// 测试复位。
  @visibleForTesting
  static void resetForTest() {
    debugIsUnmeteredWifi = null;
  }
}
