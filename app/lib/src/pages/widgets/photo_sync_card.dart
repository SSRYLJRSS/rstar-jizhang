// 冻结区块：照片同步卡（行为与 key 固定，云页重排布局时原样复用）。
//
// 覆盖：开关（`photo-sync-switch`）、三类计数、上次时间、错误、离线排队、
// 进度与「立即同步」（`photo-sync-now`）。
library;

import 'package:material_ui/material_ui.dart';

import '../../cloud/photo_sync_service.dart';
import '../../design/components/app_card.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';

/// 照片同步卡。
class PhotoSyncCard extends StatelessWidget {
  /// 创建。
  const PhotoSyncCard({
    super.key,
    required this.status,
    required this.actionsEnabled,
    required this.onToggle,
    required this.onSyncNow,
  });

  /// 当前同步状态。
  final PhotoSyncStatus status;

  /// 是否允许操作（页面 busy/恢复中时为 false）。
  final bool actionsEnabled;

  /// 开关切换。
  final ValueChanged<bool> onToggle;

  /// 立即同步（禁用时为 null）。
  final VoidCallback? onSyncNow;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    final progress = status.progress;
    final percent = progress != null && progress.total > 0
        ? (progress.done / progress.total).clamp(0.0, 1.0)
        : null;
    final phase = progress?.phase == 'deleting'
        ? s.photoSyncDeleting
        : s.photoSyncRunning;
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          GroupedListTile(
            icon: Icons.photo_library_outlined,
            iconColor: neutral,
            title: s.photoSyncTitle,
            subtitle: s.photoSyncEnableHint,
            trailing: Switch(
              key: const Key('photo-sync-switch'),
              value: status.enabled,
              onChanged: actionsEnabled ? onToggle : null,
            ),
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.check_circle_outline,
            iconColor: neutral,
            title: s.photoSyncStatusSynced(status.synced),
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.cloud_upload_outlined,
            iconColor: neutral,
            title: s.photoSyncStatusPending(status.pending),
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.delete_outline,
            iconColor: neutral,
            title: s.photoSyncStatusPendingDelete(status.pendingDeletes),
          ),
          _divider(context),
          GroupedListTile(
            icon: Icons.schedule_outlined,
            iconColor: neutral,
            title: s.photoSyncLastAt,
            trailing: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  status.lastMs > 0
                      ? localMmddHhmm(status.lastMs)
                      : s.photoSyncNever,
                  style: theme.textTheme.bodyMedium?.copyWith(color: neutral),
                ),
              ),
            ),
          ),
          if (status.lastError.isNotEmpty) ...<Widget>[
            _divider(context),
            GroupedListTile(
              icon: Icons.error_outline,
              iconColor: theme.colorScheme.error,
              title: s.photoSyncFailed,
              subtitle: status.lastError,
            ),
          ],
          if (status.offlineQueued) ...<Widget>[
            _divider(context),
            GroupedListTile(
              icon: Icons.cloud_off_outlined,
              iconColor: neutral,
              title: s.photoSyncOfflineQueued,
            ),
          ],
          if (status.running) ...<Widget>[
            _divider(context),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  LinearProgressIndicator(value: percent, minHeight: 6),
                  const SizedBox(height: Tokens.s8),
                  Text(
                    progress == null
                        ? s.photoSyncRunning
                        : '$phase · ${s.photoSyncProgress(progress.done, progress.total, _sizeText(progress.bytesDone))}',
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ],
              ),
            ),
          ],
          _divider(context),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s4,
              Tokens.s16,
              Tokens.s8,
            ),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.tonal(
                key: const Key('photo-sync-now'),
                onPressed: status.running || !status.enabled || !actionsEnabled
                    ? null
                    : onSyncNow,
                child: Text(s.photoSyncNow),
              ),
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

  static String _sizeText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }
}
