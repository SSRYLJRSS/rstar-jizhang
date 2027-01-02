// 精简照片同步卡（B4）：一行简报 + 开关 + 立即同步；进度/错误/离线排队按需展开。
//
// 保留 `photo-sync-switch` 与 `photo-sync-now` 两个稳定 key；云端仅增量同步
// 明细原图，成员头像只随本机 `.rstar`。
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
            title: s.cloudPhotoCardTitle,
            subtitle: s.cloudPhotoCardHint,
            subtitleMaxLines: 3,
            trailing: Switch(
              key: const Key('photo-sync-switch'),
              value: status.enabled,
              onChanged: actionsEnabled ? onToggle : null,
            ),
          ),
          _divider(context),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              Tokens.s8,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.cloudPhotoBriefSynced(status.synced, status.pending),
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ),
                if (status.pendingDeletes > 0) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  Text(
                    s.photoSyncStatusPendingDelete(status.pendingDeletes),
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s16,
              0,
              Tokens.s16,
              Tokens.s4,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    status.lastMs > 0
                        ? '${s.photoSyncLastAt}：${localMmddHhmm(status.lastMs)}'
                        : s.photoSyncNever,
                    style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                  ),
                ),
              ],
            ),
          ),
          if (status.lastError.isNotEmpty) ...<Widget>[
            _divider(context),
            GroupedListTile(
              icon: Icons.error_outline,
              iconColor: theme.colorScheme.error,
              title: s.photoSyncFailed,
              subtitle: status.lastError,
              subtitleMaxLines: 3,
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
