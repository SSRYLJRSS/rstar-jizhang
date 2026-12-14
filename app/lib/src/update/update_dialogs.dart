// 更新提示弹窗：关于页手动检查与根级自动提示共用。
//
// 弹窗只负责展示与选择动作；持久化（忽略版本、清待投递）与打开浏览器由调用方
// 处理，保证两条入口的行为口径一致。
library;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';
import '../l10n.dart';
import 'update_checker.dart';

/// 新版本弹窗的动作。
enum UpdateAvailableAction {
  /// 忽略此版本：调用方写入 `skipped_version`。
  ignore,

  /// 下次提醒：等下一个检查点再评估。
  later,

  /// 打开下载页：调用方交给系统浏览器。
  open,
}

/// 展示「发现新版本」弹窗，返回用户选择的动作（点外部/返回键返回 null）。
Future<UpdateAvailableAction?> showUpdateAvailableDialog(
  BuildContext context,
  UpdateAvailable result,
) {
  final s = stringsOf(context);
  final notes = sanitizeReleaseNotes(result.notes ?? '');
  return showDialog<UpdateAvailableAction>(
    context: context,
    builder: (dialogContext) {
      final theme = Theme.of(dialogContext);
      return AlertDialog(
        title: Text(s.updateAvailableTitle),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(s.updateVersionLine('v${result.version}')),
              if (result.sizeBytes != null) ...<Widget>[
                const SizedBox(height: Tokens.s4),
                Text(s.updateSizeLine(formatUpdateSize(result.sizeBytes!))),
              ],
              if (notes.isNotEmpty) ...<Widget>[
                const SizedBox(height: Tokens.s12),
                Text(s.updateNotesTitle, style: theme.textTheme.titleSmall),
                const SizedBox(height: Tokens.s4),
                Text(notes),
              ],
              const SizedBox(height: Tokens.s12),
              Text(s.updateNotAutoInstalled),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(UpdateAvailableAction.ignore),
            child: Text(s.updateSkipVersion),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(UpdateAvailableAction.later),
            child: Text(s.updateLater),
          ),
          TextButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(UpdateAvailableAction.open),
            child: Text(
              result.sizeBytes == null ? s.updateViewRelease : s.updateDownload,
            ),
          ),
        ],
      );
    },
  );
}

/// 浏览器打不开时展示可复制链接；不假装成功。
Future<void> showUpdateOpenFailedDialog(BuildContext context) async {
  final s = stringsOf(context);
  final messenger = ScaffoldMessenger.of(context);
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(s.updateOpenFailedTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.updateOpenFailed),
          const SizedBox(height: Tokens.s8),
          SelectableText(kReleasePageUrl),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () async {
            var copied = true;
            try {
              await Clipboard.setData(
                const ClipboardData(text: kReleasePageUrl),
              );
            } catch (_) {
              // 剪贴板不可用时仍保留可选文本，不阻断关闭。
              copied = false;
            }
            if (!dialogContext.mounted) return;
            Navigator.of(dialogContext).pop();
            if (copied) {
              messenger.showSnackBar(
                SnackBar(content: Text(s.updateLinkCopied)),
              );
            }
          },
          child: Text(s.updateCopyLink),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(s.close),
        ),
      ],
    ),
  );
}

/// 安装包大小文案（纯展示换算，不参与金额/账务口径）。
String formatUpdateSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}
