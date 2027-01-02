// 共享 `.rstar` 恢复流程：口令弹窗 → 预检 → 迁移/确认弹窗 → 恢复临界区提交。
//
// 本地文件恢复与云端 `.rstar` 候选共用；密码弹窗控制器由弹窗自身持有，
// 避免 `showDialog` 返回后路由退场动画仍访问已释放控制器。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'cloud/backup_password_store.dart';
import 'cloud/photo_sync_index.dart';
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
import 'theme_controller.dart';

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
    this.missingPhotoKeys = const <String>[],
  });

  /// 是否已提交换库。
  final bool committed;

  /// Q1-C 可空提示键。
  final String? noticeKey;

  /// 可读错误（空 = 无错误/用户取消）。
  final String error;

  /// 已提交但缺图确认时保留的缺失键（供页面提示）。
  final List<String> missingPhotoKeys;
}

/// 未提交且无错误的默认结果（用户取消/未确认）。
const RstarRestoreOutcome rstarRestoreNotCommitted = RstarRestoreOutcome(
  committed: false,
);

/// 把云端共享照片下载到票据私有暂存并挂载。
typedef RstarExternalAttachCallback = Future<RstarExternalAttachDto> Function({
  required String ticket,
  required RstarRestorePreviewDto preview,
  required bool allowMissingPhotos,
});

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
  RstarExternalAttachCallback? attachExternalPhotos,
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
    if (preview.domainSelectionSupported) {
      final owned = ticket;
      ticket = '';
      return await _commitV5Selected(
        context: context,
        preview: preview,
        ticket: owned,
        name: name,
        attachExternalPhotos: attachExternalPhotos,
        afterCommit: afterCommit,
      );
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

const Set<String> _rstarTerminalV5Codes = <String>{
  'invalid_domain_selection',
  'invalid_photos_mode',
  'invalid_photo_manifest',
  'package_version_unsupported',
  'encryption_mode_mismatch',
  'invalid_package_layout',
  'unsupported_encryption',
  'invalid_manifest',
  'invalid_settings',
  'settings_invalid_category',
  'checksum_mismatch',
  'duplicate_entry',
  'unsafe_path',
  'restore_ticket_invalid',
  'restore_ticket_expired',
  'rules_target_changed',
  'preview_changed',
  'invalid_zip',
  'wrong_password',
  'restore_failed',
};

enum _V5PhotoMissingAction { cancel, selectPhotos, allow }

class _V5CommitResult {
  const _V5CommitResult(this.noticeKey, this.missingPhotoKeys);

  final String? noticeKey;
  final List<String> missingPhotoKeys;
}

String _v5DomainLabel(RstarStrings s, RstarBackupDomain domain) =>
    switch (domain) {
      RstarBackupDomain.ledger => s.rstarDomainLedger,
      RstarBackupDomain.settings => s.rstarDomainSettings,
      RstarBackupDomain.rules => s.rstarDomainRules,
      RstarBackupDomain.photos => s.rstarDomainPhotos,
    };

String _v5DomainSubtitle(
  RstarStrings s,
  RstarBackupDomain domain,
  RstarRestorePreviewDto preview,
) => switch (domain) {
  RstarBackupDomain.ledger => s.rstarDomainLedgerSub(
    preview.detailCount.toInt(),
  ),
  RstarBackupDomain.settings => s.rstarDomainSettingsSub,
  RstarBackupDomain.rules => s.rstarDomainRulesSub(
    preview.ruleSubscriptionCount.toInt(),
  ),
  RstarBackupDomain.photos => s.rstarDomainPhotosSub,
};

Future<Set<RstarBackupDomain>?> _showV5DomainDialog(
  BuildContext context,
  RstarRestorePreviewDto preview,
  String name,
) {
  final s = stringsOf(context);
  return showDialog<Set<RstarBackupDomain>>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      final available = preview.domains;
      final hasLedger = available.contains(RstarBackupDomain.ledger);
      final selected = <RstarBackupDomain>{...available};
      return StatefulBuilder(
        builder: (ctx, setLocal) {
          return AlertDialog(
            title: Text(s.rstarSelectDomainsTitle),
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
                  Text(s.rstarV5SelectionHint),
                  if (preview.externalPhotoManifestRequired) ...<Widget>[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(Tokens.s12),
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(Tokens.r12),
                      ),
                      child: Text(
                        s.rstarPhotoExternalPairHint,
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  for (final d in RstarBackupDomain.values)
                    if (available.contains(d) &&
                        (d != RstarBackupDomain.photos || hasLedger))
                      Builder(
                        builder: (BuildContext tileContext) {
                          final isPhotos = d == RstarBackupDomain.photos;
                          final ledgerSelected = selected.contains(
                            RstarBackupDomain.ledger,
                          );
                          final enabled = !isPhotos || ledgerSelected;
                          return CheckboxListTile(
                            key: Key('rstar-domain-${d.name}'),
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: enabled && selected.contains(d),
                            onChanged: enabled
                                ? (v) => setLocal(() {
                                    if (v == true) {
                                      selected.add(d);
                                      if (isPhotos) {
                                        selected.add(RstarBackupDomain.ledger);
                                      }
                                    } else {
                                      selected.remove(d);
                                      if (d == RstarBackupDomain.ledger) {
                                        selected.remove(
                                          RstarBackupDomain.photos,
                                        );
                                      }
                                    }
                                  })
                                : null,
                            title: Text(_v5DomainLabel(s, d)),
                            subtitle: Text(
                              _v5DomainSubtitle(s, d, preview),
                              style: Theme.of(tileContext).textTheme.bodySmall,
                            ),
                          );
                        },
                      ),
                ],
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(s.cancel),
              ),
              FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () =>
                          Navigator.of(ctx)
                              .pop(<RstarBackupDomain>{...selected}),
                child: Text(s.rstarRestoreSelectedCount(selected.length)),
              ),
            ],
          );
        },
      );
    },
  );
}

Future<_V5PhotoMissingAction?> _showV5PhotoMissingDialog(
  BuildContext context,
  List<String> keys, {
  required bool canSelectPhotos,
}) {
  final s = stringsOf(context);
  final previewKeys = keys.take(20).join(', ');
  return showDialog<_V5PhotoMissingAction>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text(s.rstarPhotoMissingTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s.rstarPhotoMissingBody(keys.length, previewKeys)),
            if (keys.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              for (final key in keys) Text('· $key'),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(_V5PhotoMissingAction.cancel),
          child: Text(s.cancel),
        ),
        if (canSelectPhotos)
          TextButton(
            onPressed: () =>
                Navigator.of(ctx).pop(_V5PhotoMissingAction.selectPhotos),
            child: Text(s.rstarPhotoMissingSelectPhotos),
          ),
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(ctx).colorScheme.error,
          ),
          onPressed: () => Navigator.of(ctx).pop(_V5PhotoMissingAction.allow),
          child: Text(s.rstarPhotoMissingAllow),
        ),
      ],
    ),
  );
}

Future<RstarRestoreOutcome> _commitV5Selected({
  required BuildContext context,
  required RstarRestorePreviewDto preview,
  required String ticket,
  required String name,
  required RstarExternalAttachCallback? attachExternalPhotos,
  required Future<void> Function()? afterCommit,
}) async {
  final s = stringsOf(context);
  var released = false;
  Future<void> cancelTicket() async {
    if (released) return;
    released = true;
    try {
      await cancelRstarRestore(ticket: ticket);
    } catch (_) {
      // 票据已过期/已被终态失败清理：取消幂等忽略。
    }
  }

  try {
    final chosen = await _showV5DomainDialog(context, preview, name);
    if (chosen == null || chosen.isEmpty || !context.mounted) {
      await cancelTicket();
      return rstarRestoreNotCommitted;
    }
    var selected = <RstarBackupDomain>{
      for (final d in preview.domains)
        if (chosen.contains(d)) d,
    };
    if (selected.isEmpty) {
      await cancelTicket();
      return rstarRestoreNotCommitted;
    }
    String? confirmToken;
    if (selected.contains(RstarBackupDomain.ledger) &&
        preview.migrationRequired &&
        preview.migrationPreview != null) {
      final token = preview.confirmToken ?? '';
      final bool migrated;
      try {
        migrated = await showMigrationPreviewDialog(
          context,
          preview: preview.migrationPreview!,
          onConfirm: () async {
            await confirmRstarRestore(ticket: ticket, confirmToken: token);
          },
        );
      } catch (e) {
        await cancelTicket();
        return RstarRestoreOutcome(committed: false, error: userError(e, s));
      }
      if (!migrated || !context.mounted) {
        await cancelTicket();
        return rstarRestoreNotCommitted;
      }
      confirmToken = token;
    }
    RestoreNetworkIntent? intent;
    if (selected.contains(RstarBackupDomain.ledger)) {
      try {
        intent = await captureRestoreNetworkIntent();
      } catch (e) {
        debugPrint('[backup] capture network intent failed: $e');
      }
    }
    var allowMissing = false;
    while (true) {
      if (selected.contains(RstarBackupDomain.ledger) &&
          selected.contains(RstarBackupDomain.photos) &&
          preview.externalPhotoManifestRequired &&
          attachExternalPhotos != null) {
        var attachAllow = allowMissing;
        while (true) {
          try {
            final attached = await attachExternalPhotos(
              ticket: ticket,
              preview: preview,
              allowMissingPhotos: attachAllow,
            );
            if (attached.missingPhotoKeys.isNotEmpty) allowMissing = true;
            break;
          } catch (e) {
            final code = rstarV5ErrorCode(e);
            if (code == 'photo_missing' && !attachAllow) {
              final keys = missingPhotoKeysFromError(e);
              if (!context.mounted) {
                await cancelTicket();
                return rstarRestoreNotCommitted;
              }
              final action = await _showV5PhotoMissingDialog(
                context,
                keys,
                canSelectPhotos: false,
              );
              if (action == _V5PhotoMissingAction.allow) {
                attachAllow = true;
                allowMissing = true;
                continue;
              }
              await cancelTicket();
              return rstarRestoreNotCommitted;
            }
            // attach 校验失败（畸形/缺失 manifest、哈希或路径等）由 Rust 保留
            // 票据与既有挂载；仅显式取消、成功、过期或终态提交失败才清理。
            return RstarRestoreOutcome(
              committed: false,
              error: userError(e, s),
              missingPhotoKeys: missingPhotoKeysFromError(e),
            );
          }
        }
      }
      final domains = <RstarBackupDomain>[
        for (final d in preview.domains)
          if (selected.contains(d)) d,
      ];
      try {
        final result = await runRecoveryExclusive<_V5CommitResult>(() async {
          List<String>? externalKeys;
          if (selected.contains(RstarBackupDomain.ledger) &&
              preview.photosMode == RstarBackupPhotosMode.externalSync) {
            try {
              externalKeys = await rstarExternalPhotoKeys(ticket: ticket);
            } catch (e) {
              debugPrint('[backup] read external photo keys failed: $e');
            }
          }
          final dto = await commitRstarRestoreSelected(
            ticket: ticket,
            nowMs: DateTime.now().millisecondsSinceEpoch,
            domains: domains,
            allowMissingPhotos: allowMissing,
            confirmToken: confirmToken,
          );
          released = true;
          final notice = await _refreshAfterV5Commit(
            dto: dto,
            selected: selected,
            intent: intent,
            externalDetailKeys: externalKeys,
          );
          if (afterCommit != null) await afterCommit();
          return _V5CommitResult(notice, dto.missingPhotoKeys);
        });
        return RstarRestoreOutcome(
          committed: true,
          noticeKey: result.noticeKey,
          missingPhotoKeys: result.missingPhotoKeys,
        );
      } catch (e) {
        final code = rstarV5ErrorCode(e);
        if (code == 'photo_missing') {
          final keys = missingPhotoKeysFromError(e);
          final canSelectPhotos =
              !selected.contains(RstarBackupDomain.photos) &&
              preview.domains.contains(RstarBackupDomain.photos) &&
              preview.domains.contains(RstarBackupDomain.ledger);
          if (!context.mounted) {
            await cancelTicket();
            return rstarRestoreNotCommitted;
          }
          final action = await _showV5PhotoMissingDialog(
            context,
            keys,
            canSelectPhotos: canSelectPhotos,
          );
          if (action == _V5PhotoMissingAction.selectPhotos) {
            selected = <RstarBackupDomain>{
              ...selected,
              RstarBackupDomain.ledger,
              RstarBackupDomain.photos,
            };
            allowMissing = false;
            continue;
          }
          if (action == _V5PhotoMissingAction.allow && !allowMissing) {
            allowMissing = true;
            continue;
          }
          if (action == _V5PhotoMissingAction.cancel || action == null) {
            await cancelTicket();
            return rstarRestoreNotCommitted;
          }
          return RstarRestoreOutcome(committed: false, error: userError(e, s));
        }
        if (code != null && _rstarTerminalV5Codes.contains(code)) {
          await cancelTicket();
        }
        return RstarRestoreOutcome(
          committed: false,
          error: userError(e, s),
          missingPhotoKeys: missingPhotoKeysFromError(e),
        );
      }
    }
  } catch (e) {
    await cancelTicket();
    return RstarRestoreOutcome(committed: false, error: userError(e, s));
  }
}

Future<String?> _refreshAfterV5Commit({
  required RstarV5RestoreCommitDto dto,
  required Set<RstarBackupDomain> selected,
  required RestoreNetworkIntent? intent,
  required List<String>? externalDetailKeys,
}) async {
  final hasLedger = selected.contains(RstarBackupDomain.ledger);
  final hasSettings = selected.contains(RstarBackupDomain.settings);
  final hasRules = selected.contains(RstarBackupDomain.rules);
  if (!hasLedger) {
    if (hasSettings) {
      try {
        await ThemeController.instance.reload();
      } catch (e) {
        debugPrint('[backup] reload theme after settings restore failed: $e');
      }
    }
    if (hasRules) await _reloadRulesAfterV5Restore();
    return null;
  }
  syncCurrencySession(dto.appInfo);
  await ensureDb();
  String? notice;
  if (intent != null) notice = await finishRestoreNetworkPreference(intent);
  if (hasSettings) {
    try {
      await ThemeController.instance.reload();
    } catch (e) {
      debugPrint('[backup] reload theme after settings restore failed: $e');
    }
  }
  if (hasRules) await _reloadRulesAfterV5Restore();
  await refreshPhotoPathCacheFromPlatform();
  final keys = externalDetailKeys ?? await _scanDetailPhotoKeys();
  await _rebaseV5PhotoSync(
    epoch: dto.epoch,
    atMs: dto.atMs,
    referencedKeys: keys,
    generation: dto.photosGeneration,
  );
  return notice;
}

Future<void> _reloadRulesAfterV5Restore() async {
  try {
    await invalidateRuleCaches();
  } catch (e) {
    debugPrint('[backup] invalidate rule caches after restore failed: $e');
  }
  try {
    await reloadSubscriptions();
  } catch (e) {
    debugPrint('[backup] reload subscriptions after restore failed: $e');
  }
}

Future<List<String>> _scanDetailPhotoKeys() async {
  try {
    final support = await getApplicationSupportDirectory();
    final scan = await photoSnapshotScan(
      dbPath: '${support.path}${Platform.pathSeparator}ledger.db',
      photoRoot: '${support.path}${Platform.pathSeparator}$photoRootName',
    );
    return <String>[for (final photo in scan.photos) photo.key];
  } catch (e) {
    debugPrint('[backup] scan detail photo keys after restore failed: $e');
    return const <String>[];
  }
}

Future<void> _rebaseV5PhotoSync({
  required int epoch,
  required int atMs,
  required List<String> referencedKeys,
  required String generation,
}) async {
  try {
    final support = await getApplicationSupportDirectory();
    final store = PhotoSyncStore.forSupportDir(support);
    await store.rebase(
      epoch: epoch,
      epochAtMs: atMs,
      referencedKeys: referencedKeys,
      generation: generation,
    );
  } catch (e) {
    debugPrint('[backup] rebase photo sync index after restore failed: $e');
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
