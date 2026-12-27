// 冻结区块：上传设置（自动上传 / 节奏 / 云端保留 / 包含加密包）。
//
// 写入键：`alipan_auto` / `alipan_upload_mode` / `alipan_keep` /
// `cloud_include_bundle`；布局重排时只换外层，行为不变。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';

/// 上传设置卡。
class UploadSettingsCard extends StatelessWidget {
  /// 创建。
  const UploadSettingsCard({
    super.key,
    required this.auto,
    required this.uploadMode,
    required this.keep,
    required this.includeBundle,
    required this.hasPassword,
    required this.latestBundleMs,
    required this.enabled,
    required this.onAutoChanged,
    required this.onPickUploadMode,
    required this.onPickKeep,
    required this.onIncludeBundleChanged,
  });

  /// 自动上传开关。
  final bool auto;

  /// `instant` / `daily`。
  final String uploadMode;

  /// 云端保留份数（分池）。
  final int keep;

  /// 包含加密备份包。
  final bool includeBundle;

  /// 是否已设置备份密码。
  final bool hasPassword;

  /// 最新本地加密包时间（0 = 无）。
  final int latestBundleMs;

  /// 是否允许操作。
  final bool enabled;

  /// 自动上传开关变化。
  final ValueChanged<bool> onAutoChanged;

  /// 选择上传节奏。
  final VoidCallback onPickUploadMode;

  /// 选择保留份数。
  final VoidCallback onPickKeep;

  /// 包含加密包开关变化。
  final ValueChanged<bool> onIncludeBundleChanged;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    final bundleHint = !hasPassword
        ? s.cloudIncludeBundleSkip
        : latestBundleMs > 0
        ? s.cloudLatestBundleAt(localMmddHhmm(latestBundleMs))
        : s.cloudIncludeBundleHint;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.sync_outlined,
            iconColor: neutral,
            title: s.backupCloudAuto,
            subtitle: s.backupCloudAutoHint,
            trailing: Switch(
              key: const Key('cloud-auto-upload'),
              value: auto,
              onChanged: enabled ? onAutoChanged : null,
            ),
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.bolt_outlined,
            iconColor: neutral,
            title: s.backupCloudUploadMode,
            subtitle: uploadMode == 'daily'
                ? s.backupCloudUploadDaily
                : s.backupCloudUploadInstant,
            trailing: const Icon(Icons.chevron_right, size: Tokens.iconSm),
            onTap: enabled ? onPickUploadMode : null,
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.inventory_2_outlined,
            iconColor: neutral,
            title: s.backupCloudKeep,
            subtitle: s.cloudKeepSplitHint,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '$keep',
                  style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
                ),
                const Icon(Icons.chevron_right, size: Tokens.iconSm),
              ],
            ),
            onTap: enabled ? onPickKeep : null,
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.lock_outline,
            iconColor: neutral,
            title: s.cloudIncludeBundle,
            subtitle: bundleHint,
            trailing: Switch(
              key: const Key('cloud-include-bundle'),
              value: includeBundle,
              onChanged: enabled ? onIncludeBundleChanged : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}
