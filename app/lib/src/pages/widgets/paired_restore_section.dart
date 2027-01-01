// 冻结区块：云端配对恢复区（候选列表 / 缺 meta 标记 / 进度 / 恢复按钮）。
//
// key `photo-restore-<fileId>` 与恢复行为保持不变，布局重排时原样复用。
library;

import 'package:material_ui/material_ui.dart';

import '../../cloud/cloud_restore.dart';
import '../../cloud/photo_restore_service.dart';
import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';

/// 配对恢复区。
class PairedRestoreSection extends StatelessWidget {
  /// 创建。
  const PairedRestoreSection({
    super.key,
    required this.restoring,
    required this.restoringName,
    required this.progress,
    required this.loading,
    required this.error,
    required this.candidates,
    required this.actionsEnabled,
    required this.onRestore,
    required this.onRetry,
  });

  /// 是否正在恢复。
  final bool restoring;

  /// 正在恢复的账本名。
  final String restoringName;

  /// 当前进度。
  final PhotoRestoreProgress? progress;

  /// 候选列表是否加载中。
  final bool loading;

  /// 候选列表错误。
  final String error;

  /// 候选列表。
  final List<CloudRestoreCandidate> candidates;

  /// 是否允许操作。
  final bool actionsEnabled;

  /// 恢复某个候选。
  final ValueChanged<CloudRestoreCandidate> onRestore;

  /// 重试加载候选。
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    if (restoring) {
      final p = progress;
      final percent = p != null && p.total > 0
          ? (p.done / p.total).clamp(0.0, 1.0)
          : null;
      final phase = p == null
          ? s.photoRestoreCommitting
          : _phaseLabel(s, p.phase);
      return AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              '${s.photoRestoreButton}：$restoringName',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: Tokens.s12),
            LinearProgressIndicator(value: percent, minHeight: 6),
            const SizedBox(height: Tokens.s8),
            Text(
              p == null
                  ? s.photoRestoreCommitting
                  : s.photoRestoreProgress(
                      phase,
                      p.done,
                      p.total,
                      _sizeText(p.bytesDone),
                    ),
              style: theme.textTheme.bodySmall?.copyWith(color: neutral),
            ),
          ],
        ),
      );
    }
    if (loading) {
      return AppCard(
        child: Row(
          children: <Widget>[
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: Tokens.s12),
            Expanded(child: Text(s.photoRestoreLoading)),
          ],
        ),
      );
    }
    if (error.isNotEmpty) {
      return AppCard(
        child: Row(
          children: <Widget>[
            Icon(
              Icons.error_outline,
              size: Tokens.iconMd,
              color: theme.colorScheme.error,
            ),
            const SizedBox(width: Tokens.s8),
            Expanded(
              // 只展示可读的失败提示：详情串由调用方汇总（可能是原始异常文本）。
              child: Text(
                s.loadFailed,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, Tokens.touchTarget),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(s.retry),
            ),
          ],
        ),
      );
    }
    if (candidates.isEmpty) {
      return AppCard(
        padding: EdgeInsets.zero,
        child: EmptyState(
          compact: true,
          message: s.photoRestoreEmpty,
          illustration: Icon(
            Icons.photo_library_outlined,
            size: Tokens.iconEmpty / 2,
            color: theme.colorScheme.outline,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s8,
            0,
            Tokens.s8,
            Tokens.s8,
          ),
          child: Text(
            s.photoRestoreHint,
            style: theme.textTheme.bodySmall?.copyWith(color: neutral),
          ),
        ),
        AppCard(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
          child: Column(
            children: <Widget>[
              for (var i = 0; i < candidates.length; i++) ...<Widget>[
                GroupedListTile(
                  icon: candidates[i].isRstar
                      ? Icons.inventory_2_outlined
                      : Icons.photo_library_outlined,
                  iconColor: neutral,
                  title: candidates[i].ledger.name,
                  subtitle: _subtitle(s, candidates[i]),
                  subtitleMaxLines: 4,
                  trailing: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 112),
                    child: TextButton(
                      key: Key('photo-restore-${candidates[i].ledger.fileId}'),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Tokens.s4,
                        ),
                        minimumSize: const Size(0, Tokens.touchTarget),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: actionsEnabled
                          ? () => onRestore(candidates[i])
                          : null,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          s.photoRestoreButton,
                          style: const TextStyle(fontSize: Tokens.fontLabel),
                        ),
                      ),
                    ),
                  ),
                ),
                if (i < candidates.length - 1) _divider(context),
              ],
            ],
          ),
        ),
      ],
    );
  }

  String _subtitle(RstarStrings s, CloudRestoreCandidate candidate) {
    final String base;
    if (candidate.isRstar) {
      final kind = candidate.kind == CloudRestoreKind.v5Rstar
          ? s.cloudRestoreKindV5Rstar
          : s.cloudRestoreKindLegacyRstar;
      base = '$kind · ${s.photoRestoreSize(_sizeText(candidate.totalBytes))}';
    } else {
      final parts = <String>[
        s.photoRestoreDetails(candidate.detailCount),
        s.photoRestorePhotos(candidate.photoCount),
        s.photoRestoreSize(_sizeText(candidate.totalBytes)),
      ];
      if (candidate.metaMissing) parts.add(s.photoRestoreMetaMissing);
      base = parts.join(' · ');
    }
    return candidate.warning.isEmpty ? base : '$base\n${candidate.warning}';
  }

  String _phaseLabel(RstarStrings s, String phase) => switch (phase) {
    'ledger' => s.photoRestorePhaseLedger,
    'meta' => s.photoRestorePhaseMeta,
    'photos' => s.photoRestorePhasePhotos,
    'commit' => s.photoRestorePhaseCommit,
    _ => phase,
  };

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
