// schema v11 升级提示（ADR-0077）。
//
// 迁移对已有账本的库写入 `configs.mc_v11_upgrade_notice=1`；升级后首次启动
// 展示一次，用户关闭后把该键置 `0`（重开不再弹）。备份页另有常驻升级说明。
library;

import 'package:material_ui/material_ui.dart';

import 'l10n.dart';

/// 一次性升级提示配置键（与 Rust 迁移写入的键一致）。
const String kV11UpgradeNoticeKey = 'mc_v11_upgrade_notice';

/// 是否需要展示一次性升级提示：仅配置值为 `'1'` 时为真。
bool shouldShowV11UpgradeNotice(String? raw) => raw == '1';

/// 若存在一次性升级提示标记，则展示对话框并在关闭后清除标记。
///
/// 返回是否实际展示了提示；配置读写由调用方注入（生产为 bridge `get_config`/
/// `set_config`，测试用内存实现），便于验证「展示一次、关闭后清除」。
Future<bool> showV11UpgradeNoticeIfNeeded({
  required BuildContext context,
  required Future<String> Function(String key) readConfig,
  required Future<void> Function(String key, String value) writeConfig,
}) async {
  String? raw;
  try {
    raw = await readConfig(kV11UpgradeNoticeKey);
  } catch (_) {
    return false;
  }
  if (!shouldShowV11UpgradeNotice(raw) || !context.mounted) return false;
  final s = stringsOf(context);
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => AlertDialog(
      key: const Key('v11-upgrade-notice-dialog'),
      title: Text(s.upgradeNoticeTitle),
      content: Text(s.upgradeNoticeBody),
      actions: <Widget>[
        FilledButton(
          key: const Key('v11-upgrade-notice-close'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(s.upgradeNoticeAction),
        ),
      ],
    ),
  );
  try {
    await writeConfig(kV11UpgradeNoticeKey, '0');
  } catch (_) {
    // 清除失败不阻断页面；标记仍在，下次启动可能再次提示。
  }
  return true;
}
