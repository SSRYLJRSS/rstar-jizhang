// B4 关键确认弹窗：快速同步二选一、移动网络确认、无密码明文上传确认。
//
// 只复用 Material 3 AlertDialog，不新增基础组件；文案全部来自 l10n。
library;

import 'package:material_ui/material_ui.dart';

import '../../l10n.dart';

/// 快速同步二选一结果。
enum QuickSyncDialogAction {
  /// 下载云端快照并进入分域恢复预览。
  restore,

  /// 立即以本机数据覆盖云端最新快照。
  keepLocal,

  /// 本次跳过，不上传也不覆盖。
  later,
}

/// 快速同步二选一弹窗（主按钮恢复云端）。
Future<QuickSyncDialogAction?> showQuickSyncDecisionDialog({
  required BuildContext context,
  required String targetName,
  required String deviceName,
  required String timeText,
}) {
  final s = stringsOf(context);
  return showDialog<QuickSyncDialogAction>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        key: const ValueKey<String>('quick-sync-dialog'),
        title: Row(
          children: <Widget>[
            Icon(
              Icons.bolt_outlined,
              size: 22,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(s.quickSyncDialogTitle)),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                s.quickSyncDialogBody(targetName, deviceName, timeText),
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      s.quickSyncBulletRestore,
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      s.quickSyncBulletKeep,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('quick-sync-later'),
            onPressed: () => Navigator.of(ctx).pop(QuickSyncDialogAction.later),
            child: Text(s.quickSyncLaterAction),
          ),
          OutlinedButton(
            key: const ValueKey<String>('quick-sync-keep'),
            onPressed: () =>
                Navigator.of(ctx).pop(QuickSyncDialogAction.keepLocal),
            child: Text(s.quickSyncKeepLocalAction),
          ),
          FilledButton(
            key: const ValueKey<String>('quick-sync-restore'),
            onPressed: () =>
                Navigator.of(ctx).pop(QuickSyncDialogAction.restore),
            child: Text(s.quickSyncRestoreAction),
          ),
        ],
      );
    },
  );
}

/// 移动网络手动上传/同步确认（授权仅本次生效）。
Future<bool> showMobileUploadConfirmDialog({
  required BuildContext context,
  required String targetName,
}) async {
  final s = stringsOf(context);
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final neutral = theme.colorScheme.onSurfaceVariant;
      return AlertDialog(
        key: const ValueKey<String>('mobile-upload-confirm-dialog'),
        title: Row(
          children: <Widget>[
            Icon(
              Icons.wifi_off_outlined,
              size: 22,
              color: theme.colorScheme.tertiary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(s.backupWifiConfirmTitle)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              s.backupWifiConfirmBodyTarget(targetName),
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 10),
            Text(
              s.backupWifiConfirmOnceHint,
              style: theme.textTheme.bodySmall?.copyWith(color: neutral),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('mobile-upload-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.backupWifiConfirmContinue),
          ),
        ],
      );
    },
  );
  return ok == true;
}

/// 无密码云上传选择结果。
enum PlainUploadDialogAction {
  /// 取消上传。
  cancel,

  /// 先去设置备份密码（启用 AES-256）。
  goPassword,

  /// 了解风险并明文上传，本机记一次 ack。
  acceptPlain,
}

/// 未设置备份密码时的云上传风险弹窗（主按钮先去设密码）。
Future<PlainUploadDialogAction?> showPlainUploadRiskDialog(
  BuildContext context,
) {
  final s = stringsOf(context);
  return showDialog<PlainUploadDialogAction>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        key: const ValueKey<String>('plain-upload-dialog'),
        title: Row(
          children: <Widget>[
            Icon(
              Icons.lock_open_outlined,
              size: 22,
              color: theme.colorScheme.tertiary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(s.cloudPlainUploadRiskTitle)),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                s.cloudPlainUploadRiskBody,
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      s.cloudPlainUploadGoPasswordHint,
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      s.cloudPlainUploadRiskConfirmHint,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('plain-upload-cancel'),
            onPressed: () =>
                Navigator.of(ctx).pop(PlainUploadDialogAction.cancel),
            child: Text(s.cancel),
          ),
          OutlinedButton(
            key: const ValueKey<String>('plain-upload-accept'),
            onPressed: () =>
                Navigator.of(ctx).pop(PlainUploadDialogAction.acceptPlain),
            child: Text(s.cloudPlainUploadRiskConfirm),
          ),
          FilledButton(
            key: const ValueKey<String>('plain-upload-go-password'),
            onPressed: () =>
                Navigator.of(ctx).pop(PlainUploadDialogAction.goPassword),
            child: Text(s.cloudPlainUploadGoPassword),
          ),
        ],
      );
    },
  );
}
