// 联网汇率隐私同意：启动首次同意与设置页手动开启共用的判定与弹窗（ADR-0085）。
//
// 判定只读 configs 字符串；`getConfig` 缺键返回空串 `''` 而非 null：
// - `''` 为缺键/未决定，`'0'` 为显式关闭，`'1'` 为已同意，其余损坏值不算同意；
// - 只有未同意且未显式关闭才弹窗；`readConfig` 失败时不弹也不写状态
//   （Rust 复合门仍保证零联网，设置页手动开启路径始终可用）。
// 弹窗用 `PopScope(canPop:false)` + `barrierDismissible:false` + 两按钮，
// 阻止系统返回键与点击遮罩关闭，保证用户必须做出明确决定。
// `acceptOnly=true` 仅用于启动首次同意：同意只写 consent（Rust 读取时自动派生
// enabled=true），不调用 `fx_set_settings`，因此不会覆盖已保存的自托管 URL/源顺序；
// 拒绝写 `fx_enabled=0` 并回传当前 URL/源顺序。`acceptOnly=false` 用于设置页
// 手动开启：同意后仍须显式 `updateSettings(enabled:true, 当前 URL/源顺序)` 写回
// `fx_enabled=1`，否则复合门会因残留的 `fx_enabled="0"` 保持关闭。
library;

import 'package:material_ui/material_ui.dart';

import '../l10n.dart';
import '../network_gate.dart';
import '../rust/api.dart';

/// 隐私同意版本配置键（与 Rust 侧一致）。
const String kFxConsentVersionKey = 'fx_consent_version';

/// 联网开关原始配置键（与 Rust 侧一致）。
const String kFxEnabledKey = 'fx_enabled';

/// 是否需要弹出隐私同意：未同意（`consent_version` 不是 `'1'`）且
/// `fx_enabled` 未显式关闭（不是 `'0'`/`'false'`）。
bool shouldShowFxConsent({
  required String consentVersion,
  required String fxEnabled,
}) {
  final consent = consentVersion.trim() == '1';
  final rawEnabled = fxEnabled.trim();
  final turnedOff = rawEnabled == '0' || rawEnabled.toLowerCase() == 'false';
  return !consent && !turnedOff;
}

/// 共享隐私同意弹窗；仅明确点击同意按钮才返回 true。
Future<bool> showFxConsentDialog(BuildContext context) async {
  final s = stringsOf(context);
  final agreed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => PopScope(
      canPop: false,
      child: AlertDialog(
        key: const ValueKey<String>('fx.consentDialog'),
        title: Text(s.fxConsentTitle),
        content: Text(s.fxConsentBody),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('fx.consentDecline'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('fx.consentAgree'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.fxConsentAgree),
          ),
        ],
      ),
    ),
  );
  return agreed == true;
}

/// 执行一次隐私同意流程；返回同意后的最新设置，未弹窗或拒绝时返回 null。
///
/// [acceptOnly] 区分两条路径：启动首次同意（true，同意只调用 [acceptConsent]）
/// 与设置页手动开启（false，同意后调用 [acceptConsent] 再调用 [updateSettings]
/// 显式写回 enabled=true）。两条路径都不覆盖当前 `self_host_url/source_order`；
/// [currentSettings] 为调用方已加载的设置，未传时通过 [loadSettings] 读取。
Future<FxSettingsDto?> showFxConsentIfNeeded({
  required BuildContext context,
  required bool acceptOnly,
  required Future<String> Function(String key) readConfig,
  required Future<FxSettingsDto> Function() loadSettings,
  required Future<FxSettingsDto> Function() acceptConsent,
  required Future<FxSettingsDto> Function({
    required bool enabled,
    required String selfHostUrl,
    required List<String> sourceOrder,
  })
  updateSettings,
  FxSettingsDto? currentSettings,
}) async {
  // 联网总开关关闭/未就绪时绝不弹同意、不写 consent/fx_enabled（调用方已在
  // 入口检查，这里再兜底一次，避免新调用方绕过）。
  try {
    await NetworkGate.instance.guard();
  } on NetworkDisabledException {
    return null;
  }
  if (acceptOnly) {
    String consentVersion;
    String fxEnabled;
    try {
      consentVersion = await readConfig(kFxConsentVersionKey);
      fxEnabled = await readConfig(kFxEnabledKey);
    } catch (_) {
      return null;
    }
    if (!shouldShowFxConsent(
      consentVersion: consentVersion,
      fxEnabled: fxEnabled,
    )) {
      return null;
    }
  }
  if (!context.mounted) return null;
  final agreed = await showFxConsentDialog(context);
  if (agreed) {
    if (acceptOnly) return acceptConsent();
    final current = currentSettings ?? await loadSettings();
    await acceptConsent();
    return updateSettings(
      enabled: true,
      selfHostUrl: current.selfHostUrl,
      sourceOrder: current.sourceOrder,
    );
  }
  if (!acceptOnly) return null;
  final current = await loadSettings();
  await updateSettings(
    enabled: false,
    selfHostUrl: current.selfHostUrl,
    sourceOrder: current.sourceOrder,
  );
  return null;
}
