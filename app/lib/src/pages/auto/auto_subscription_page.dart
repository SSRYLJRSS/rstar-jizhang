// 规则管理页「订阅」页签（ADR-0082 §2.5/§5）。
//
// 空态说明、列表（启停/来源/脱敏 URL/错误隔离项）、文件与 HTTPS 链接导入
// sheet、溢出菜单（检查更新无地址隐藏/重命名/删除确认）。导入成功后由父页
// 切回「应用」页签并刷新目录与已装列表；其他变更停留在订阅页。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../network_control_page.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';

/// 规则管理页「订阅」页签。
class AutoSubscriptionTab extends StatefulWidget {
  /// 创建订阅页签。
  const AutoSubscriptionTab({
    super.key,
    required this.gateway,
    required this.onImported,
    required this.onChanged,
  });

  /// 订阅数据与写入边界。
  final AutoSubscriptionGateway gateway;

  /// 导入成功：父页切回应用页签并刷新规则目录/已装列表。
  final Future<void> Function() onImported;

  /// 启停/删除/更新/改名后通知父页（应用页下次进入刷新）。
  final VoidCallback onChanged;

  @override
  State<AutoSubscriptionTab> createState() => _AutoSubscriptionTabState();
}

class _AutoSubscriptionTabState extends State<AutoSubscriptionTab> {
  List<SubscriptionEntry>? _entries;
  String? _loadError;
  bool _refreshing = false;
  final Set<String> _busyKeys = <String>{};
  final Map<String, String> _lastErrors = <String, String>{};
  final Set<String> _expanded = <String>{};
  List<String> _warnings = const <String>[];

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onNetworkGateChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    NetworkGate.instance.removeListener(_onNetworkGateChanged);
    super.dispose();
  }

  void _onNetworkGateChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load({bool silent = false}) async {
    if (_refreshing) return;
    if (mounted) {
      setState(() {
        _refreshing = true;
        if (_entries == null) _loadError = null;
      });
    }
    try {
      final list = await widget.gateway.listSubscriptions();
      if (!mounted) return;
      setState(() {
        _entries = list;
        _loadError = null;
        _refreshing = false;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
        _refreshing = false;
        if (_entries == null) _loadError = s.loadFailed;
      });
      if (_entries != null && !silent) {
        _toast(subscriptionErrorText(errorCodeOf(e), s));
      }
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 打开订阅支持链接：总开关关闭时给外链专属提示，不当作普通失败。
  Future<void> _openSupportLink(String uri) async {
    final result = await openHttpsSupportUri(uri);
    if (!mounted) return;
    if (result == PlatformActionResult.networkDisabled) {
      _toast(stringsOf(context).externalLinkNetworkDisabled);
    }
  }

  SubscriptionEntry? _findExisting(String id) {
    for (final entry in _entries ?? const <SubscriptionEntry>[]) {
      if (entry.valid && entry.id == id) return entry;
    }
    return null;
  }

  Widget _networkDisabledBanner(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final neutral = theme.colorScheme.onSurfaceVariant;
    return AppCard(
      key: const ValueKey<String>('auto_sub_network_banner'),
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.wifi_off_outlined, size: Tokens.iconMd, color: neutral),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.autoSubNetworkDisabledBanner,
                  style: theme.textTheme.bodySmall?.copyWith(color: neutral),
                ),
                TextButton(
                  key: const ValueKey<String>('auto_sub.networkControlGo'),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, Tokens.touchTarget),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (BuildContext _) => const NetworkControlPage(),
                    ),
                  ),
                  child: Text(s.networkDisabledGo),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final entries = _entries;
    if (entries == null && _loadError == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (entries == null) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s24,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          AppCard(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _loadError ?? s.loadFailed,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
                const SizedBox(height: Tokens.s12),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.tonal(
                    onPressed: () => unawaited(_load()),
                    child: Text(s.retry),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(silent: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          if (_refreshing) const LinearProgressIndicator(minHeight: 2),
          if (!NetworkGate.instance.enabled) _networkDisabledBanner(context, s),
          _introCard(s),
          if (_warnings.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            _warningCard(context, s.autoSubWarnings(_warnings.join('; '))),
          ],
          if (entries.isEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s24),
            EmptyState(
              illustration: Icon(
                Icons.extension_outlined,
                size: Tokens.iconEmpty,
                color: theme.colorScheme.outline,
              ),
              message: s.autoSubEmpty,
            ),
          ] else ...<Widget>[
            SectionHeader(s.autoSubSectionImported),
            for (final entry in entries) _entryCard(context, s, entry),
          ],
        ],
      ),
    );
  }

  Widget _introCard(RstarStrings s) {
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Wrap(
        spacing: Tokens.s8,
        runSpacing: Tokens.s8,
        children: <Widget>[
          FilledButton.tonalIcon(
            key: const ValueKey<String>('auto_sub_import_file'),
            onPressed: () => unawaited(_importFromFile()),
            icon: const Icon(Icons.file_open_outlined, size: Tokens.iconMd),
            label: Text(s.autoSubImportFile),
          ),
          OutlinedButton.icon(
            key: const ValueKey<String>('auto_sub_import_link'),
            onPressed: NetworkGate.instance.enabled
                ? () => unawaited(_importFromLink())
                : null,
            icon: const Icon(Icons.link_outlined, size: Tokens.iconMd),
            label: Text(s.autoSubImportLink),
          ),
        ],
      ),
    );
  }

  Widget _warningCard(BuildContext context, String text) {
    final theme = Theme.of(context);
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.warning_amber_rounded,
            size: Tokens.iconMd,
            color: theme.colorScheme.error,
          ),
          const SizedBox(width: Tokens.s8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _entryCard(
    BuildContext context,
    RstarStrings s,
    SubscriptionEntry entry,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final busy = _busyKeys.contains(entry.fileKey);
    final corrupt = !entry.valid;
    final title = corrupt ? s.autoSubCorrupt : entry.displayName;
    final sourceLabel = subscriptionSourceLabel(entry, s);
    final author = (entry.meta.author ?? '').trim();
    final expanded = _expanded.contains(entry.fileKey);
    final lastError = _lastErrors[entry.fileKey];
    final updateInvalid = entryUpdateAddressInvalid(entry);
    final canCheckUpdate = !corrupt && entryHasUpdateAddress(entry);

    final subtitleLines = <Widget>[];
    if (!corrupt) {
      final parts = <String>[s.autoSubVersion('${entry.version}')];
      if (author.isNotEmpty) parts.add(s.autoSubAuthor(author));
      subtitleLines.add(
        Text(
          parts.join(' · '),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
      if (entry.sourceKind == 'link') {
        final redacted = subscriptionRedactedUrl(entry);
        subtitleLines.add(
          InkWell(
            key: ValueKey<String>('auto_sub_source_${entry.fileKey}'),
            onTap: () {
              setState(() {
                if (expanded) {
                  _expanded.remove(entry.fileKey);
                } else {
                  _expanded.add(entry.fileKey);
                }
              });
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      sourceLabel,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: Tokens.s4),
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    size: Tokens.iconSm,
                    color: scheme.primary,
                  ),
                ],
              ),
            ),
          ),
        );
        if (expanded && redacted.isNotEmpty) {
          subtitleLines.add(
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                redacted,
                key: ValueKey<String>('auto_sub_redacted_${entry.fileKey}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          );
          subtitleLines.add(
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: ValueKey<String>('auto_sub_copy_${entry.fileKey}'),
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: redacted)));
                  _toast(s.autoSubCopied);
                },
                child: Text(s.autoSubCopyRedacted),
              ),
            ),
          );
        }
      } else if (sourceLabel.isNotEmpty) {
        subtitleLines.add(
          Padding(
            padding: const EdgeInsets.only(top: Tokens.s4),
            child: Text(
              sourceLabel,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      }
      final supportUri = entry.meta.supportUri?.trim() ?? '';
      if (supportUri.isNotEmpty) {
        final clickable = isValidHttpsUrl(supportUri);
        final supportText = Text(
          s.autoSubSupport(supportUri),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: clickable ? scheme.primary : scheme.onSurfaceVariant,
          ),
        );
        subtitleLines.add(
          Padding(
            padding: const EdgeInsets.only(top: Tokens.s4),
            child: clickable
                ? InkWell(
                    onTap: () => unawaited(_openSupportLink(supportUri)),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: Tokens.touchTarget,
                      ),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: supportText,
                      ),
                    ),
                  )
                : supportText,
          ),
        );
      }
    } else {
      subtitleLines.add(
        Text(
          subscriptionErrorText(entry.errorCode, s),
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      );
    }

    final statusChildren = <Widget>[];
    if (corrupt) {
      statusChildren.add(
        Text(
          s.autoSubCorruptHint,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      );
    } else if (busy) {
      statusChildren.add(
        Text(
          s.autoSubStatusUpdating,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.primary),
        ),
      );
    } else {
      statusChildren.add(
        Text(
          entry.enabled ? s.autoSubStatusEnabled : s.autoSubStatusDisabled,
          style: theme.textTheme.bodySmall?.copyWith(
            color: entry.enabled ? scheme.primary : scheme.onSurfaceVariant,
          ),
        ),
      );
      if (lastError != null) {
        statusChildren.add(
          Padding(
            padding: const EdgeInsets.only(top: Tokens.s4),
            child: Text(
              s.autoSubStatusLastError(subscriptionErrorText(lastError, s)),
              key: ValueKey<String>('auto_sub_last_error_${entry.fileKey}'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        );
      }
      if (updateInvalid) {
        statusChildren.add(
          Padding(
            padding: const EdgeInsets.only(top: Tokens.s4),
            child: Text(
              s.autoSubUpdateInvalidUrl,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        );
      }
    }

    return AppCard(
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                corrupt
                    ? Icons.broken_image_outlined
                    : Icons.extension_outlined,
                size: Tokens.iconLg,
                color: corrupt ? scheme.error : scheme.primary,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(title, style: theme.textTheme.titleMedium),
                    const SizedBox(height: Tokens.s4),
                    ...subtitleLines,
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: statusChildren,
                ),
              ),
              if (!corrupt)
                Switch(
                  key: ValueKey<String>('auto_sub_switch_${entry.fileKey}'),
                  value: entry.enabled,
                  onChanged: busy
                      ? null
                      : (bool v) => unawaited(_toggleEnabled(entry, v)),
                ),
              PopupMenuButton<_SubMenuAction>(
                key: ValueKey<String>('auto_sub_menu_${entry.fileKey}'),
                enabled: !busy,
                onSelected: (_SubMenuAction action) =>
                    unawaited(_onMenu(entry, action)),
                itemBuilder: (BuildContext context) =>
                    <PopupMenuEntry<_SubMenuAction>>[
                      if (canCheckUpdate)
                        PopupMenuItem<_SubMenuAction>(
                          key: ValueKey<String>(
                            'auto_sub_check_update_${entry.fileKey}',
                          ),
                          value: _SubMenuAction.checkUpdate,
                          enabled: NetworkGate.instance.enabled,
                          child: Text(s.autoSubMenuCheckUpdate),
                        ),
                      if (!corrupt)
                        PopupMenuItem<_SubMenuAction>(
                          value: _SubMenuAction.rename,
                          child: Text(s.autoSubMenuRename),
                        ),
                      PopupMenuItem<_SubMenuAction>(
                        value: _SubMenuAction.delete,
                        child: Text(s.autoSubMenuDelete),
                      ),
                    ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _onMenu(SubscriptionEntry entry, _SubMenuAction action) async {
    switch (action) {
      case _SubMenuAction.checkUpdate:
        await _runUpdate(entry);
      case _SubMenuAction.rename:
        await _rename(entry);
      case _SubMenuAction.delete:
        await _delete(entry);
    }
  }

  Future<void> _toggleEnabled(SubscriptionEntry entry, bool enabled) async {
    final id = entry.id;
    if (id == null || _busyKeys.contains(entry.fileKey)) return;
    final s = stringsOf(context);
    setState(() => _busyKeys.add(entry.fileKey));
    try {
      final result = await widget.gateway.setSubscriptionEnabled(
        id: id,
        enabled: enabled,
      );
      if (!mounted) return;
      setState(() {
        _warnings = result.warnings;
        _lastErrors.remove(entry.fileKey);
      });
      widget.onChanged();
      await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    } finally {
      if (mounted) setState(() => _busyKeys.remove(entry.fileKey));
    }
  }

  Future<void> _rename(SubscriptionEntry entry) async {
    final id = entry.id;
    if (id == null || _busyKeys.contains(entry.fileKey)) return;
    final s = stringsOf(context);
    final next = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) =>
          _RenameDialog(initialName: entry.displayName),
    );
    if (next == null || !mounted) return;
    setState(() => _busyKeys.add(entry.fileKey));
    try {
      final result = await widget.gateway.renameSubscription(
        id: id,
        displayName: next,
      );
      if (!mounted) return;
      setState(() {
        _warnings = result.warnings;
        _lastErrors.remove(entry.fileKey);
      });
      widget.onChanged();
      await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    } finally {
      if (mounted) setState(() => _busyKeys.remove(entry.fileKey));
    }
  }

  Future<void> _delete(SubscriptionEntry entry) async {
    if (_busyKeys.contains(entry.fileKey)) return;
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s.autoSubDeleteTitle),
        content: Text(
          entry.valid ? s.autoSubDeleteConfirm : s.autoSubCorruptDeleteConfirm,
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            key: const ValueKey<String>('auto_sub_delete_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busyKeys.add(entry.fileKey));
    try {
      final result = entry.valid
          ? await widget.gateway.deleteSubscription(id: entry.id!)
          : await widget.gateway.deleteCorruptSubscription(
              fileKey: entry.fileKey,
            );
      if (!mounted) return;
      setState(() {
        _warnings = result.warnings;
        _lastErrors.remove(entry.fileKey);
      });
      widget.onChanged();
      await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    } finally {
      if (mounted) setState(() => _busyKeys.remove(entry.fileKey));
    }
  }

  Future<void> _runUpdate(SubscriptionEntry entry) async {
    if (_busyKeys.contains(entry.fileKey)) return;
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.autoSubErrorNetworkDisabled);
      return;
    }
    setState(() => _busyKeys.add(entry.fileKey));
    try {
      final result = await widget.gateway.updateSubscription(
        entry,
        confirmAnchor: _confirmAnchor,
      );
      if (!mounted) return;
      switch (result.outcome) {
        case UpdateOutcome.upToDate:
          setState(() => _lastErrors.remove(entry.fileKey));
          _toast(s.autoSubCheckUpdateUpToDate);
        case UpdateOutcome.cancelled:
          break;
        case UpdateOutcome.updated:
          setState(() {
            _lastErrors.remove(entry.fileKey);
            _warnings = result.mutation?.warnings ?? const <String>[];
          });
          _toast(s.autoSubUpdated);
          widget.onChanged();
          await _load(silent: true);
        case UpdateOutcome.failed:
          final code = result.errorCode ?? 'storage_error';
          setState(() {
            _lastErrors[entry.fileKey] = code;
          });
          _toast(
            code == 'network_disabled'
                ? s.autoSubErrorNetworkDisabled
                : s.autoSubUpdateFailed,
          );
      }
    } catch (e) {
      if (!mounted) return;
      final code = errorCodeOf(e);
      setState(() {
        _lastErrors[entry.fileKey] = code;
      });
      _toast(
        code == 'network_disabled'
            ? s.autoSubErrorNetworkDisabled
            : s.autoSubUpdateFailed,
      );
    } finally {
      if (mounted) setState(() => _busyKeys.remove(entry.fileKey));
    }
  }

  Future<bool> _confirmAnchor(UpdateAnchorPrompt prompt) async {
    if (!mounted) return false;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(
          prompt.initial
              ? s.autoSubFileUpdateConfirmTitle
              : s.autoSubAnchorChangeTitle,
        ),
        content: Text(
          prompt.initial
              ? s.autoSubFileUpdateConfirmBody(prompt.newHost)
              : s.autoSubAnchorChangeBody(prompt.oldHost, prompt.newHost),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('auto_sub_anchor_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('auto_sub_anchor_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.confirm),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<bool> _confirmDuplicate(int currentVersion) async {
    if (!mounted) return false;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s.autoSubDuplicateTitle),
        content: Text(s.autoSubDuplicateConfirm(currentVersion)),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('auto_sub_duplicate_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('auto_sub_duplicate_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.confirm),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _importFromFile() async {
    final s = stringsOf(context);
    PickedFile picked;
    try {
      picked = await widget.gateway.pickFile();
    } catch (_) {
      _toast(s.autoSubErrorGeneric);
      return;
    }
    if (!mounted) return;
    if (picked.cancelled) return;
    if (picked.errorCode.isNotEmpty) {
      final code = picked.errorCode == 'too_large'
          ? 'file_too_large'
          : picked.errorCode;
      _toast(subscriptionErrorText(code, s));
      return;
    }
    final path = picked.path;
    if (path == null) {
      _toast(s.autoSubErrorGeneric);
      return;
    }
    List<int>? bytes;
    String? readError;
    try {
      final file = File(path);
      final len = await file.length();
      if (len > kMaxPackBytes) {
        readError = 'file_too_large';
      } else {
        bytes = await file.readAsBytes();
      }
    } on FileSystemException {
      readError = 'storage_error';
    } finally {
      // 读取后立即清理 cache 副本；取消/失败不残留、不触碰原文件。
      if (picked.cacheCopy) {
        try {
          final cacheFile = File(path);
          if (await cacheFile.exists()) await cacheFile.delete();
        } catch (_) {
          // 清理失败不影响导入结果。
        }
      }
    }
    if (!mounted) return;
    if (readError != null || bytes == null) {
      _toast(subscriptionErrorText(readError ?? 'storage_error', s));
      return;
    }
    ParsedPack parsed;
    try {
      parsed = parseSubscriptionPack(bytes);
    } on AutoSubException catch (e) {
      _toast(subscriptionErrorText(e.code, s));
      return;
    }
    final fileName = sanitizeSourceFileName(
      picked.name.isNotEmpty ? picked.name : path,
    );
    final initialName = truncateRunes(parsed.name.trim(), 40);
    final imported = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => _FileImportSheet(
        parsed: parsed,
        fileName: fileName,
        initialName: initialName,
        onSubmit: (String rawName) => _submitFileImport(
          parsed: parsed,
          fileName: fileName,
          initialName: initialName,
          rawName: rawName,
        ),
      ),
    );
    if (imported == true && mounted) {
      await _load(silent: true);
      if (!mounted) return;
      _toast(s.autoSubImported);
      await widget.onImported();
    }
  }

  Future<_ImportSubmit> _submitFileImport({
    required ParsedPack parsed,
    required String fileName,
    required String initialName,
    required String rawName,
  }) async {
    final s = stringsOf(context);
    final trimmed = rawName.trim();
    if (trimmed.isNotEmpty && trimmed.runes.length > 40) {
      return _ImportSubmit.error(s.autoSubInvalidName);
    }
    final displayName = trimmed.isEmpty || trimmed == initialName
        ? null
        : trimmed;
    SubscriptionEntry? existing = _findExisting(parsed.id);
    var forceUpdate = false;
    if (existing != null) {
      final ok = await _confirmDuplicate(existing.version);
      if (!ok) return const _ImportSubmit.stay();
      if (parsed.version <= existing.version) {
        return _ImportSubmit.error(
          subscriptionErrorText('version_not_advanced', s),
        );
      }
      forceUpdate = true;
    }
    if (!mounted) return const _ImportSubmit.stay();
    try {
      final result = await widget.gateway.importPack(
        packBytes: parsed.rawBytes,
        displayName: displayName,
        sourceKind: 'file',
        sourceUrl: null,
        sourceFileName: fileName,
        forceUpdate: forceUpdate,
      );
      if (mounted) setState(() => _warnings = result.warnings);
      return const _ImportSubmit.done();
    } catch (e) {
      return _ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
  }

  Future<void> _importFromLink() async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.autoSubErrorNetworkDisabled);
      return;
    }
    final imported = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) =>
          _LinkImportSheet(onSubmit: _submitLinkImport),
    );
    if (imported == true && mounted) {
      await _load(silent: true);
      if (!mounted) return;
      _toast(s.autoSubImported);
      await widget.onImported();
    }
  }

  Future<_ImportSubmit> _submitLinkImport(String rawName, String rawUrl) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      return _ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    final url = rawUrl.trim();
    if (!isValidHttpsUrl(url)) {
      return _ImportSubmit.error(s.autoSubInvalidUrl);
    }
    final name = rawName.trim();
    if (name.isNotEmpty && name.runes.length > 40) {
      return _ImportSubmit.error(s.autoSubInvalidName);
    }
    ParsedPack parsed;
    try {
      parsed = await widget.gateway.fetchLinkPack(url);
    } catch (e) {
      return _ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
    if (!mounted) return const _ImportSubmit.stay();
    if (!NetworkGate.instance.enabled) {
      return _ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    SubscriptionEntry? existing = _findExisting(parsed.id);
    var forceUpdate = false;
    if (existing != null) {
      final ok = await _confirmDuplicate(existing.version);
      if (!ok) return const _ImportSubmit.stay();
      if (parsed.version <= existing.version) {
        return _ImportSubmit.error(
          subscriptionErrorText('version_not_advanced', s),
        );
      }
      forceUpdate = true;
    }
    if (!mounted) return const _ImportSubmit.stay();
    if (!NetworkGate.instance.enabled) {
      return _ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    try {
      final result = await widget.gateway.importPack(
        packBytes: parsed.rawBytes,
        displayName: name.isEmpty ? null : name,
        sourceKind: 'link',
        sourceUrl: url,
        sourceFileName: null,
        forceUpdate: forceUpdate,
      );
      if (mounted) setState(() => _warnings = result.warnings);
      return const _ImportSubmit.done();
    } catch (e) {
      return _ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
  }
}

enum _SubMenuAction { checkUpdate, rename, delete }

class _ImportSubmit {
  const _ImportSubmit._({this.error, this.close = false});

  const _ImportSubmit.done() : this._(close: true);

  const _ImportSubmit.error(String message) : this._(error: message);

  const _ImportSubmit.stay() : this._();

  final String? error;
  final bool close;
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit(RstarStrings s) {
    final trimmed = _controller.text.trim();
    if (trimmed.isEmpty || trimmed.runes.length > 40) {
      setState(() => _error = s.autoSubInvalidName);
      return;
    }
    Navigator.of(context).pop(trimmed);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.autoSubRenameTitle),
      content: TextField(
        key: const ValueKey<String>('auto_sub_rename_field'),
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        enabled: true,
        decoration: InputDecoration(
          labelText: s.autoSubNameLabel,
          hintText: s.autoSubNameHint,
          errorText: _error,
        ),
        onSubmitted: (_) => _submit(s),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_sub_rename_save'),
          onPressed: () => _submit(s),
          child: Text(s.save),
        ),
      ],
    );
  }
}

class _FileImportSheet extends StatefulWidget {
  const _FileImportSheet({
    required this.parsed,
    required this.fileName,
    required this.initialName,
    required this.onSubmit,
  });

  final ParsedPack parsed;
  final String fileName;
  final String initialName;
  final Future<_ImportSubmit> Function(String rawName) onSubmit;

  @override
  State<_FileImportSheet> createState() => _FileImportSheetState();
}

class _FileImportSheetState extends State<_FileImportSheet> {
  late final TextEditingController _nameController = TextEditingController(
    text: widget.initialName,
  );
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.onSubmit(_nameController.text);
    if (!mounted) return;
    if (result.close) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final parsed = widget.parsed;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(s.autoSubImportFile, style: theme.textTheme.titleMedium),
              const SizedBox(height: Tokens.s12),
              TextField(
                key: const ValueKey<String>('auto_sub_file_name_field'),
                controller: _nameController,
                maxLength: 40,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: s.autoSubNameLabel,
                  hintText: s.autoSubNameHint,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              Text(
                s.autoSubSummaryLine(
                  '${parsed.version}',
                  parsed.appCount,
                  parsed.ruleCount,
                ),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.autoSubSourceFile(widget.fileName),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: Tokens.s4),
              Text(
                s.autoSubOriginFile,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(s.cancel),
                  ),
                  const SizedBox(width: Tokens.s8),
                  FilledButton(
                    key: const ValueKey<String>('auto_sub_file_confirm'),
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            width: Tokens.iconSm,
                            height: Tokens.iconSm,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(s.autoSubImportAction),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LinkImportSheet extends StatefulWidget {
  const _LinkImportSheet({required this.onSubmit});

  final Future<_ImportSubmit> Function(String rawName, String rawUrl) onSubmit;

  @override
  State<_LinkImportSheet> createState() => _LinkImportSheetState();
}

class _LinkImportSheetState extends State<_LinkImportSheet> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _urlController = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await widget.onSubmit(
      _nameController.text,
      _urlController.text,
    );
    if (!mounted) return;
    if (result.close) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _busy = false;
      _error = result.error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Tokens.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(s.autoSubImportLink, style: theme.textTheme.titleMedium),
              const SizedBox(height: Tokens.s12),
              TextField(
                key: const ValueKey<String>('auto_sub_link_name_field'),
                controller: _nameController,
                maxLength: 40,
                enabled: !_busy,
                decoration: InputDecoration(
                  labelText: s.autoSubLinkNameLabel,
                  hintText: s.autoSubLinkNameHint,
                ),
              ),
              const SizedBox(height: Tokens.s8),
              TextField(
                key: const ValueKey<String>('auto_sub_link_url_field'),
                controller: _urlController,
                enabled: !_busy,
                keyboardType: TextInputType.url,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: s.autoSubLinkUrlLabel,
                  hintText: s.autoSubLinkUrlHint,
                ),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: Tokens.s8),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: Tokens.s16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(s.cancel),
                  ),
                  const SizedBox(width: Tokens.s8),
                  FilledButton(
                    key: const ValueKey<String>('auto_sub_link_confirm'),
                    onPressed: _busy ? null : _submit,
                    child: _busy
                        ? const SizedBox(
                            width: Tokens.iconSm,
                            height: Tokens.iconSm,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(s.autoSubImportAction),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
