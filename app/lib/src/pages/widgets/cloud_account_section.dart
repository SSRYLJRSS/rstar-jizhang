// 冻结区块：云盘账号（已连接/未连接/需要重新登录）与退出账号。
//
// 退出账号只清本机登录信息，不删除云端备份；确认弹窗由页面负责。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';

/// 云盘账号卡。
class CloudAccountCard extends StatelessWidget {
  /// 创建。
  const CloudAccountCard({
    super.key,
    required this.connected,
    required this.configured,
    required this.needsReauth,
    required this.busy,
    this.enabled = true,
    required this.onConnect,
  });

  /// 是否已连接。
  final bool connected;

  /// 是否内置应用凭据。
  final bool configured;

  /// 登录是否失效。
  final bool needsReauth;

  /// 是否忙。
  final bool busy;

  /// 是否允许联网连接（总开关关闭时为 false）。
  final bool enabled;

  /// 连接/重新登录。
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    if (connected) {
      return AppCard(
        padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
        child: GroupedListTile(
          icon: Icons.account_circle_outlined,
          iconColor: neutral,
          title: s.cloudAccountTitle,
          subtitle: s.backupCloudConnected,
        ),
      );
    }
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            needsReauth
                ? s.alipanNeedsReauth
                : configured
                ? s.backupCloudNotConnected
                : s.backupCloudNotConfigured,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s8),
          Text(
            needsReauth
                ? s.alipanNeedsReauthHint
                : configured
                ? s.backupCloudBuiltinHint
                : s.backupCloudNotConfiguredHint,
            style: theme.textTheme.bodySmall?.copyWith(color: neutral),
          ),
          if (configured) ...<Widget>[
            const SizedBox(height: Tokens.s16),
            FilledButton(
              onPressed: busy || !enabled ? null : onConnect,
              child: Text(
                needsReauth ? s.alipanReconnect : s.backupCloudConnect,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 退出账号（红色图标，放页面最后）。
class CloudLogoutTile extends StatelessWidget {
  /// 创建。
  const CloudLogoutTile({
    super.key,
    required this.busy,
    required this.onLogout,
  });

  /// 是否忙。
  final bool busy;

  /// 退出账号（页面负责确认）。
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: GroupedListTile(
        icon: Icons.logout,
        iconColor: scheme.error,
        title: s.cloudLogout,
        subtitle: s.cloudLogoutHint,
        onTap: busy ? null : onLogout,
      ),
    );
  }
}
