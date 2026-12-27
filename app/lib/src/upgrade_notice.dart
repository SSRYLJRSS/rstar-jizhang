// 一次性升级提示：schema v11（ADR-0077）与单币种口径提示（ADR-0083）。
//
// 两个提示各用独立配置键，互不清除：
// - `mc_v11_upgrade_notice`：迁移对已有账本的库写入 `1`，升级后首次启动展示一次；
// - `mc_single_currency_notice`：缺失或非 `0` 时展示一次，关闭后写 `0`；不复用
//   v11 的键，避免旧标记吞掉新提示。
library;

import 'package:material_ui/material_ui.dart';

import 'l10n.dart';

/// 一次性升级提示配置键（与 Rust 迁移写入的键一致）。
const String kV11UpgradeNoticeKey = 'mc_v11_upgrade_notice';

/// 单币种口径提示配置键。
const String kSingleCurrencyNoticeKey = 'mc_single_currency_notice';

/// 是否需要展示一次性升级提示：仅配置值为 `'1'` 时为真。
bool shouldShowV11UpgradeNotice(String? raw) => raw == '1';

/// 是否需要展示单币种口径提示：除 `'0'`（已关闭）外均展示，缺键视为未提示。
bool shouldShowSingleCurrencyNotice(String? raw) => raw != '0';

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

/// 若单币种口径提示尚未关闭，则展示对话框并在关闭后清除标记。
///
/// 返回是否实际展示了提示；读取失败按不展示且不写标记处理，写失败吞掉异常
/// （标记仍在，下次启动可能再提示），不阻塞启动其余步骤。
Future<bool> showSingleCurrencyNoticeIfNeeded({
  required BuildContext context,
  required Future<String> Function(String key) readConfig,
  required Future<void> Function(String key, String value) writeConfig,
}) async {
  String? raw;
  try {
    raw = await readConfig(kSingleCurrencyNoticeKey);
  } catch (_) {
    return false;
  }
  if (!shouldShowSingleCurrencyNotice(raw) || !context.mounted) return false;
  final s = stringsOf(context);
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext ctx) => AlertDialog(
      key: const Key('single-currency-notice-dialog'),
      title: Text(s.singleCurrencyNoticeTitle),
      content: Text(s.singleCurrencyNoticeBody),
      actions: <Widget>[
        FilledButton(
          key: const Key('single-currency-notice-close'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(s.singleCurrencyNoticeAction),
        ),
      ],
    ),
  );
  try {
    await writeConfig(kSingleCurrencyNoticeKey, '0');
  } catch (_) {
    // 清除失败不阻断页面；标记仍在，下次启动可能再次提示。
  }
  return true;
}

/// 启动时依次展示一次性提示：v11 升级提示 → 单币种口径提示。
///
/// 两次展示串行 await，避免两个阻塞对话框叠弹；前置提示未触发或关闭后继续下一个。
Future<void> showStartupUpgradeNotices({
  required BuildContext context,
  required Future<String> Function(String key) readConfig,
  required Future<void> Function(String key, String value) writeConfig,
}) async {
  await showV11UpgradeNoticeIfNeeded(
    context: context,
    readConfig: readConfig,
    writeConfig: writeConfig,
  );
  if (!context.mounted) return;
  await showSingleCurrencyNoticeIfNeeded(
    context: context,
    readConfig: readConfig,
    writeConfig: writeConfig,
  );
}
