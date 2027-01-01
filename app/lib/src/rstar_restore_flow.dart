// 共享 `.rstar` 恢复流程：口令弹窗 → 预检 → 迁移/确认弹窗 → 恢复临界区提交。
//
// 本地文件恢复与云端 `.rstar` 候选共用；密码弹窗控制器由弹窗自身持有，
// 避免 `showDialog` 返回后路由退场动画仍访问已释放控制器。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'cloud/backup_password_store.dart';
import 'cloud/recovery_coordinator.dart';
import 'cloud/restore_network_preference.dart';
import 'currency.dart';
import 'db.dart';
import 'design/tokens.dart';
import 'format.dart';
import 'l10n.dart';
import 'migration_preview_dialog.dart';
import 'photo_store.dart';
import 'platform/storage_space.dart';
import 'rust/api.dart';

/// 拼接 v3/v4 规则预检摘要行：l10n 静态标签 + 参数，不在文案值里放占位符。
String rstarPreviewRulesLine(
  RstarStrings s, {
  required bool overridePresent,
  required int subscriptionCount,
  required bool chinese,
}) {
  final override = overridePresent
      ? s.rstarPreviewOverridePresent
      : s.rstarPreviewOverrideAbsent;
  if (chinese) {
    return '${s.rstarPreviewRules}：$override · '
        '${s.rstarPreviewSubscriptionCount} $subscriptionCount'
        '${s.rstarPreviewReplaceNote}';
  }
  return '${s.rstarPreviewRules}: $override · '
      '${s.rstarPreviewSubscriptionCount}: $subscriptionCount'
      '${s.rstarPreviewReplaceNote}';
}

/// `.rstar` 恢复结果：`committed=false` 表示未提交；`error` 非空表示需提示的失败。
class RstarRestoreOutcome {
  /// 创建。
  const RstarRestoreOutcome({
    required this.committed,
    this.noticeKey,
    this.error = '',
  });

  /// 是否已提交换库。
  final bool committed;

  /// Q1-C 可空提示键。
  final String? noticeKey;

  /// 可读错误（空 = 无错误/用户取消）。
  final String error;
}

/// 未提交且无错误的默认结果（用户取消/未确认）。
const RstarRestoreOutcome rstarRestoreNotCommitted = RstarRestoreOutcome(
  committed: false,
);

/// 对已下载到本地路径的 `.rstar` 走完整恢复流程。
///
/// 预检/确认在恢复门外；只有提交换库进入恢复临界区。[afterCommit] 在标准
/// 恢复后处理（ensureDb/联网意图/照片代/订阅）之后、仍处于临界区内执行。
Future<RstarRestoreOutcome> commitRstarRestoreFromPath({
  required BuildContext context,
  required String path,
  required String name,
  bool? encryptedHint,
  bool cloudPasswordHint = false,
  Future<void> Function()? afterCommit,
  StorageFreeBytesFn? freeBytes,
}) async {
  final s = stringsOf(context);
  try {
    final file = File(path);
    if (file.existsSync()) {
      await ensureStorageSpace(
        path: path,
        requiredBytes: file.lengthSync(),
        freeBytes: freeBytes,
      );
    }
  } catch (e) {
    return RstarRestoreOutcome(committed: false, error: userError(e, s));
  }
  bool encrypted;
  try {
    encrypted = encryptedHint ?? await rstarPackageEncrypted(path: path);
  } catch (e) {
    return RstarRestoreOutcome(committed: false, error: userError(e, s));
  }
  String? password;
  if (encrypted) {
    if (!context.mounted) return rstarRestoreNotCommitted;
    password = await showDialog<String>(
      context: context,
      builder: (_) => RestorePasswordDialog(cloudHint: cloudPasswordHint),
    );
    if (password == null || !context.mounted) return rstarRestoreNotCommitted;
  }
  var ticket = '';
  try {
    final preview = await inspectRstarBackup(
      path: path,
      password: password,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    ticket = preview.ticket;
    if (!context.mounted) {
      await cancelRstarRestore(ticket: ticket);
      ticket = '';
      return rstarRestoreNotCommitted;
    }
    final migrationPreview = preview.migrationPreview;
    if (preview.migrationRequired && migrationPreview != null) {
      final migrated = await showMigrationPreviewDialog(
        context,
        preview: migrationPreview,
        onConfirm: () async {
          await confirmRstarRestore(
            ticket: ticket,
            confirmToken: preview.confirmToken ?? '',
          );
        },
      );
      if (!migrated || !context.mounted) {
        await cancelRstarRestore(ticket: ticket);
        ticket = '';
        return rstarRestoreNotCommitted;
      }
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.rstarPreviewTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(name, style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 8),
              Text(
                '${s.rstarPreviewDetails}: ${preview.detailCount}'
                ' · ${s.rstarPreviewPhotos}: ${preview.photoCount}',
              ),
              Text(
                '${s.rstarPreviewTarget}: '
                '${preview.targetBookCount} / ${preview.targetDetailCount}',
              ),
              const SizedBox(height: 4),
              Text(
                preview.rulesInBackup
                    ? rstarPreviewRulesLine(
                        s,
                        overridePresent: preview.ruleOverridePresent,
                        subscriptionCount: preview.ruleSubscriptionCount
                            .toInt(),
                        chinese: s is RstarStringsZh,
                      )
                    : s.rstarPreviewRulesLegacy,
              ),
              if (preview.warnings.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Text(s.rstarPreviewWarnings),
                for (final w in preview.warnings) Text('· $w'),
              ],
              const SizedBox(height: 8),
              Text(
                preview.rulesRestoreMode == RstarRulesRestoreMode.replace
                    ? s.rstarRestoreConfirmWithRules
                    : s.rstarRestoreConfirmLegacy,
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(s.backupRestore),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) {
      await cancelRstarRestore(ticket: ticket);
      ticket = '';
      return rstarRestoreNotCommitted;
    }
    final pending = ticket;
    ticket = '';
    // Q1-C ①：提交前捕获本机联网意图（早于 commitRstarRestore 换库）。
    final intent = await captureRestoreNetworkIntent();
    final noticeKey = await runRecoveryExclusive<String?>(() async {
      final info = await commitRstarRestore(
        ticket: pending,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      syncCurrencySession(info);
      await ensureDb();
      // Q1-C ③：ensureDb() 后只经共享 helper 刷新/比较/回写一次。
      final notice = await finishRestoreNetworkPreference(intent);
      // 恢复提交切了照片代；并发 ensureDb 可能复用恢复前发起的请求，
      // 这里再显式刷新一次，保证缓存指向新代。
      await refreshPhotoPathCacheFromPlatform();
      try {
        // bridge 已在提交内重载并重建快照；这里幂等刷新订阅/规则缓存。
        await reloadSubscriptions();
      } catch (e) {
        debugPrint('[backup] reload subscriptions after restore failed: $e');
      }
      if (afterCommit != null) await afterCommit();
      return notice;
    });
    return RstarRestoreOutcome(committed: true, noticeKey: noticeKey);
  } catch (e) {
    if (ticket.isNotEmpty) {
      try {
        await cancelRstarRestore(ticket: ticket);
      } catch (_) {}
    }
    return RstarRestoreOutcome(committed: false, error: userError(e, s));
  }
}

/// 密码输入/设置弹窗。
///
/// 控制器由弹窗自身持有：`showDialog` 的 Future 在路由退场动画结束前就会
/// 完成，若在调用方立即 dispose，退场中的 TextField 会继续访问已释放的控制器。
class RestorePasswordDialog extends StatefulWidget {
  /// 创建。
  const RestorePasswordDialog({
    super.key,
    this.setMode = false,
    this.cloudHint = false,
  });

  /// 设置密码（两次输入 + 抄下确认）；false = 恢复时输入密码。
  final bool setMode;

  /// 云端恢复：显示「密码只保存在原手机」提示。
  final bool cloudHint;

  @override
  State<RestorePasswordDialog> createState() => _RestorePasswordDialogState();
}

class _RestorePasswordDialogState extends State<RestorePasswordDialog> {
  final TextEditingController _first = TextEditingController();
  final TextEditingController _second = TextEditingController();
  String _error = '';
  bool _acknowledged = false;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  void _submit() {
    final s = stringsOf(context);
    final value = _first.text;
    if (value.length < kBackupPasswordMinLength) {
      setState(() => _error = s.rstarPasswordTooShort);
      return;
    }
    if (widget.setMode && value != _second.text) {
      setState(() => _error = s.rstarPasswordMismatch);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AlertDialog(
      title: Text(
        widget.setMode ? s.backupPasswordSetTitle : s.rstarPasswordPrompt,
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (widget.cloudHint) ...<Widget>[
              Text(
                s.cloudRestorePasswordHint,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            TextField(
              controller: _first,
              obscureText: true,
              autofocus: true,
              decoration: InputDecoration(
                labelText: widget.setMode
                    ? s.backupPasswordTitle
                    : s.rstarPasswordPrompt,
                helperText: s.rstarPasswordHint,
                errorText: _error.isEmpty ? null : _error,
              ),
            ),
            if (widget.setMode) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              TextField(
                controller: _second,
                obscureText: true,
                decoration: InputDecoration(labelText: s.rstarPasswordConfirm),
              ),
              const SizedBox(height: Tokens.s8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _acknowledged,
                onChanged: (value) =>
                    setState(() => _acknowledged = value ?? false),
                title: Text(
                  s.backupPasswordConfirmCopied,
                  style: theme.textTheme.bodySmall,
                ),
              ),
              Text(
                s.backupPasswordHardHint,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          onPressed: widget.setMode && !_acknowledged ? null : _submit,
          child: Text(widget.setMode ? s.save : s.backupRestore),
        ),
      ],
    );
  }
}
