// 恢复备份时的联网总开关策略（Q1-C / ADR-0091）。
//
// 恢复会整库替换 `configs`，`network_enabled` 随备份迁移；若不做保护，本机
// 用户关闭联网的隐私意愿会被备份里的「开」静默反转。统一三段顺序：
// ① 提交前捕获本机意图 → ② 提交 + ensureDb → ③ 本文件单次 reload/attach 后
// 比较、必要时回写 `'0'`，并返回可空 notice key 供页面展示 SnackBar。
library;

import '../l10n.dart';
import '../network_gate.dart';

/// 恢复前捕获的本机联网意图。
enum RestoreNetworkIntent {
  /// 本机开启（或备份缺失/损坏值按默认开）。
  on,

  /// 本机显式关闭（`0` / `false`）。
  off,

  /// 恢复前旧库读取失败，无法确认本机意图。
  unreadable,
}

/// Notice key：本机关闭 + 恢复后开 → 回写 `'0'` 保持关闭。
const String kRestoreKeptNetworkOffNotice = 'restoreKeptNetworkOffNotice';

/// Notice key：恢复前旧库读不到 + 恢复后读取成功 → 采用恢复值。
const String kRestoreAdoptedNetworkSettingNotice =
    'restoreAdoptedNetworkSettingNotice';

/// Notice key：恢复后读取失败 → fail-closed 保持关、不写 `network_enabled`。
const String kRestoreNetworkReadFailedNotice = 'restoreNetworkReadFailedNotice';

/// Notice key：恢复已完成，但回写关闭失败；当前进程继续 fail-closed。
const String kRestoreNetworkSaveFailedNotice = 'restoreNetworkSaveFailedNotice';

RestoreNetworkIntent _parseIntent(String raw) {
  final value = raw.trim().toLowerCase();
  if (value == '0' || value == 'false') return RestoreNetworkIntent.off;
  return RestoreNetworkIntent.on;
}

/// 提交恢复前捕获本机联网意图（必须早于 commit/换库）。
///
/// gate 已加载时直接用其内部状态（不受测试 override 影响）；未加载才经同一
/// config reader 读取恢复前旧库，读取异常记为 [RestoreNetworkIntent.unreadable]。
Future<RestoreNetworkIntent> captureRestoreNetworkIntent({
  NetworkGate? gate,
}) async {
  final g = gate ?? NetworkGate.instance;
  if (g.isLoadedForRestore) {
    return g.wasLoadedOff ? RestoreNetworkIntent.off : RestoreNetworkIntent.on;
  }
  try {
    final raw = await g.readConfigValue(kNetworkEnabledKey);
    return _parseIntent(raw);
  } catch (_) {
    return RestoreNetworkIntent.unreadable;
  }
}

/// 恢复提交并 `ensureDb()` 之后调用：单次刷新 gate，按 Q1-C 比较/回写并返回
/// 可空 notice key（见 [kRestoreKeptNetworkOffNotice] 等）。
///
/// 已 attach 用 `reload()`，未 attach 用 `attachStoreAndReload()`；这里只刷新
/// 一次，调用方不要再次 reload。恢复后读取失败时 gate 已 fail-closed，保持关、
/// 不写 `network_enabled`，返回 [kRestoreNetworkReadFailedNotice]。
Future<String?> finishRestoreNetworkPreference(
  RestoreNetworkIntent intent, {
  NetworkGate? gate,
}) async {
  final g = gate ?? NetworkGate.instance;
  if (g.storeReady) {
    await g.reload();
  } else {
    await g.attachStoreAndReload();
  }
  if (!g.isLoadedForRestore) {
    return kRestoreNetworkReadFailedNotice;
  }
  if (intent == RestoreNetworkIntent.off) {
    if (g.state == NetworkGateState.enabled) {
      try {
        await g.setEnabled(false);
        return kRestoreKeptNetworkOffNotice;
      } catch (_) {
        g.failClosedForRestoreWriteFailure();
        return kRestoreNetworkSaveFailedNotice;
      }
    }
    return null;
  }
  if (intent == RestoreNetworkIntent.unreadable) {
    return kRestoreAdoptedNetworkSettingNotice;
  }
  // 本机开：跟随恢复值（备份关 → 保守跟随关、无提示）。
  return null;
}

/// 把 notice key 映射为当前语言文案；未知/空 key 返回 null。
String? restoreNetworkNoticeText(RstarStrings s, String? noticeKey) {
  return switch (noticeKey) {
    kRestoreKeptNetworkOffNotice => s.restoreKeptNetworkOffNotice,
    kRestoreNetworkSaveFailedNotice => s.restoreNetworkSaveFailedNotice,
    kRestoreAdoptedNetworkSettingNotice => s.restoreAdoptedNetworkSettingNotice,
    kRestoreNetworkReadFailedNotice => s.restoreNetworkReadFailedNotice,
    _ => null,
  };
}
