// 订阅二级页：头部概览、订阅控制、适用应用、来源与记录与删除。
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import '../network_control_page.dart';
import 'auto_app_aggregator.dart';
import 'auto_app_names.dart';
import 'auto_feed_defaults.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_sheets.dart';
import 'rules_feed_scheduler.dart';
import 'rules_update_state.dart';

/// 订阅二级页。
class AutoSubscriptionDetailPage extends StatefulWidget {
  /// 创建订阅二级页。
  const AutoSubscriptionDetailPage({
    super.key,
    required this.gateway,
    required this.scheduler,
    required this.entry,
    required this.applicableApps,
    this.fromAppDetail = false,
    this.onOpenAppDetail,
  });

  /// 订阅数据与写入边界。
  final AutoSubscriptionGateway gateway;

  /// 规则联网调度器；缺省时禁用联网控件。
  final RulesFeedScheduler? scheduler;

  /// 订阅条目快照。
  final SubscriptionEntry entry;

  /// 父页按 `allSources.packId == entry.id` 过滤后的适用应用。
  final List<AggregatedRuleApp> applicableApps;

  /// 从 App 详情进入时为 true：适用应用只读，防循环。
  final bool fromAppDetail;

  /// 打开适用 App 详情（由父页负责路由与返回刷新）。
  final Future<void> Function(AggregatedRuleApp group)? onOpenAppDetail;

  @override
  State<AutoSubscriptionDetailPage> createState() =>
      _AutoSubscriptionDetailPageState();
}

class _AutoSubscriptionDetailPageState
    extends State<AutoSubscriptionDetailPage> {
  late SubscriptionEntry _entry = widget.entry;
  bool _busy = false;
  bool _checking = false;
  bool _historyExpanded = false;
  bool _archivesExpanded = false;
  bool _privacyExpanded = false;
  String? _actionError;
  String? _warningsText;
  List<RuleSubscriptionArchiveDto> _archives =
      const <RuleSubscriptionArchiveDto>[];

  RulesFeedScheduler? get _scheduler => widget.scheduler;

  bool get _corrupt => !_entry.valid;

  bool get _isOfficialPack => _entry.valid && _entry.id == kOfficialPackId;

  bool get _isValidOfficial =>
      _isOfficialPack && isOfficialSubscription(_entry.id, _entry.sourceUrl);

  bool get _isConflictOfficial => _isOfficialPack && !_isValidOfficial;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onExternalChanged);
    _scheduler?.addListener(_onExternalChanged);
    final scheduler = _scheduler;
    if (scheduler != null) {
      unawaited(_loadScheduler(scheduler));
    }
    unawaited(_refreshArchives());
  }

  @override
  void didUpdateWidget(covariant AutoSubscriptionDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scheduler != widget.scheduler) {
      oldWidget.scheduler?.removeListener(_onExternalChanged);
      widget.scheduler?.addListener(_onExternalChanged);
      final scheduler = widget.scheduler;
      if (scheduler != null) {
        unawaited(_loadScheduler(scheduler));
      }
    }
    if (oldWidget.entry != widget.entry) {
      _entry = widget.entry;
    }
  }

  @override
  void dispose() {
    _scheduler?.removeListener(_onExternalChanged);
    NetworkGate.instance.removeListener(_onExternalChanged);
    super.dispose();
  }

  void _onExternalChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadScheduler(RulesFeedScheduler scheduler) async {
    try {
      await scheduler.ensureLoaded();
    } catch (_) {
      // 状态文件不可用时保持默认安全态。
    }
    if (mounted) setState(() {});
  }

  Future<void> _refreshArchives() async {
    if (!_isValidOfficial) return;
    final raw = widget.gateway;
    if (raw is! OfficialArchiveGateway) return;
    final OfficialArchiveGateway gateway = raw as OfficialArchiveGateway;
    List<RuleSubscriptionArchiveDto> archives =
        const <RuleSubscriptionArchiveDto>[];
    try {
      archives = await gateway.listOfficialSubscriptionArchives(
        packId: kOfficialPackId,
      );
    } catch (_) {
      archives = const <RuleSubscriptionArchiveDto>[];
    }
    if (mounted) setState(() => _archives = archives);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _officialErrorText(String? code, RstarStrings s) {
    switch ((code ?? '').trim()) {
      case 'official_id_source_conflict':
      case 'official_archive_not_allowed':
      case 'archive_not_found':
      case 'archive_corrupt':
        return subscriptionErrorText(code, s);
      default:
        return rulesFeedErrorText(code, s);
    }
  }

  Future<void> _reloadEntry() async {
    try {
      final list = await widget.gateway.listSubscriptions();
      if (!mounted) return;
      for (final item in list) {
        if (item.fileKey == _entry.fileKey) {
          setState(() => _entry = item);
          unawaited(_refreshArchives());
          return;
        }
      }
    } catch (_) {
      // 刷新失败保留当前快照。
    }
  }

  SubscriptionEntry _copyEntry({String? displayName, bool? enabled}) =>
      SubscriptionEntry(
        fileKey: _entry.fileKey,
        id: _entry.id,
        displayName: displayName ?? _entry.displayName,
        packName: _entry.packName,
        version: _entry.version,
        enabled: enabled ?? _entry.enabled,
        valid: _entry.valid,
        errorCode: _entry.errorCode,
        sourceKind: _entry.sourceKind,
        sourceUrl: _entry.sourceUrl,
        sourceFileName: _entry.sourceFileName,
        updateBaseUrl: _entry.updateBaseUrl,
        importedAtMs: _entry.importedAtMs,
        updatedAtMs: _entry.updatedAtMs,
        appCount: _entry.appCount,
        ruleCount: _entry.ruleCount,
        meta: _entry.meta,
      );

  Future<void> _rename() async {
    final id = _entry.id;
    if (id == null || _busy) return;
    final s = stringsOf(context);
    final next = await showDialog<String>(
      context: context,
      builder: (BuildContext _) =>
          RenameSubscriptionDialog(initialName: _entry.displayName),
    );
    if (next == null || !mounted) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final result = await widget.gateway.renameSubscription(
        id: id,
        displayName: next,
      );
      if (!mounted) return;
      setState(() {
        _warningsText = result.warnings.isEmpty
            ? null
            : s.autoSubWarnings(result.warnings.join('; '));
        _entry = _copyEntry(displayName: next);
      });
      await _reloadEntry();
    } catch (e) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleEnabled(bool enabled) async {
    final id = _entry.id;
    if (id == null || _busy) return;
    final s = stringsOf(context);
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final result = await widget.gateway.setSubscriptionEnabled(
        id: id,
        enabled: enabled,
      );
      if (!mounted) return;
      setState(() {
        _warningsText = result.warnings.isEmpty
            ? null
            : s.autoSubWarnings(result.warnings.join('; '));
        _entry = _copyEntry(enabled: enabled);
      });
      await _reloadEntry();
    } catch (e) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setAutoUpdate(bool enabled) async {
    final scheduler = _scheduler;
    final id = _entry.id;
    if (scheduler == null || id == null) return;
    setState(() => _actionError = null);
    try {
      await scheduler.setSubscriptionAutoUpdate(id, enabled);
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) {
        setState(
          () => _actionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    }
  }

  Future<bool> _confirmAnchor(UpdateAnchorPrompt prompt) async {
    if (!mounted) return false;
    return confirmAnchorPromptDialog(context, prompt);
  }

  Future<void> _manualCheck() async {
    final scheduler = _scheduler;
    if (scheduler == null || _checking || _busy) return;
    if (!NetworkGate.instance.enabled) return;
    if (!_entry.valid) return;
    final s = stringsOf(context);
    setState(() {
      _checking = true;
      _actionError = null;
    });
    try {
      if (_isValidOfficial) {
        final result = await scheduler.checkOfficial(manual: true);
        if (!mounted) return;
        if (result.isSuccess) {
          await _reloadEntry();
          if (!mounted) return;
          if (result.outcome == 'up_to_date') {
            _toast(s.autoSubCheckUpdateUpToDate);
          } else {
            _toast(s.autoSubUpdated);
          }
        } else if (result.outcome == 'failed') {
          setState(
            () => _actionError = _officialErrorText(
              result.errorCode,
              stringsOf(context),
            ),
          );
        } else if (result.outcome == 'network_disabled') {
          setState(
            () => _actionError = subscriptionErrorText(
              result.outcome,
              stringsOf(context),
            ),
          );
        }
      } else if (_entry.id != null) {
        final result = await scheduler.checkThirdParty(
          _entry,
          confirmAnchor: _confirmAnchor,
        );
        if (!mounted) return;
        switch (result.outcome) {
          case UpdateOutcome.updated:
            await _reloadEntry();
            if (mounted) _toast(s.autoSubUpdated);
          case UpdateOutcome.upToDate:
            await _reloadEntry();
            if (mounted) _toast(s.autoSubCheckUpdateUpToDate);
          case UpdateOutcome.cancelled:
            break;
          case UpdateOutcome.failed:
            final code = result.errorCode ?? 'storage_error';
            setState(
              () => _actionError = code == 'network_disabled'
                  ? subscriptionErrorText(code, stringsOf(context))
                  : s.autoSubUpdateFailed,
            );
        }
      }
    } catch (e) {
      if (mounted) {
        final code = errorCodeOf(e);
        setState(
          () => _actionError = code == 'network_disabled'
              ? subscriptionErrorText(code, stringsOf(context))
              : _officialErrorText(code, stringsOf(context)),
        );
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _confirmRestore(
    RulesFeedScheduler scheduler,
    int currentVersion,
    RuleSubscriptionArchiveDto archive,
  ) async {
    if (_busy || scheduler.isBusy) return;
    if (currentVersion > 0 && archive.version == currentVersion) return;
    final rawGateway = widget.gateway;
    if (rawGateway is! OfficialArchiveGateway) return;
    final OfficialArchiveGateway gateway = rawGateway as OfficialArchiveGateway;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const ValueKey<String>('rules_official_restore_dialog'),
        title: Text(s.rulesOfficialRestoreTitle),
        content: Text(
          s.rulesOfficialRestoreConfirm(
            '$currentVersion',
            '${archive.version}',
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('rules_official_restore_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('rules_official_restore_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.rulesOfficialRestoreAction),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      await scheduler.restoreOfficialArchive(
        archiveGateway: gateway,
        version: archive.version,
      );
      if (!mounted) return;
      await _reloadEntry();
      if (!mounted) return;
      _toast(s.rulesOfficialRestoreDone('${archive.version}'));
    } catch (e) {
      if (mounted) {
        setState(
          () => _actionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    if (_busy) return;
    final s = stringsOf(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s.autoSubDeleteTitle),
        content: Text(
          _entry.valid ? s.autoSubDeleteConfirm : s.autoSubCorruptDeleteConfirm,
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
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      if (_entry.valid) {
        await widget.gateway.deleteSubscription(id: _entry.id!);
      } else {
        await widget.gateway.deleteCorruptSubscription(fileKey: _entry.fileKey);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _actionError = subscriptionErrorText(errorCodeOf(e), s);
      });
      _toast(subscriptionErrorText(errorCodeOf(e), s));
    }
  }

  void _copyRedacted() {
    final s = stringsOf(context);
    final redacted = subscriptionRedactedUrl(_entry);
    if (redacted.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: redacted)));
    _toast(s.autoSubCopied);
  }

  Future<void> _openSupportLink(String uri) async {
    final result = await openHttpsSupportUri(uri);
    if (!mounted) return;
    if (result == PlatformActionResult.networkDisabled) {
      _toast(stringsOf(context).externalLinkNetworkDisabled);
    }
  }

  Future<void> _openAppDetail(AggregatedRuleApp group) async {
    if (widget.fromAppDetail) return;
    final callback = widget.onOpenAppDetail;
    if (callback == null) return;
    await callback(group);
    if (!mounted) return;
    await _reloadEntry();
  }

  int _lastSuccessMs() {
    final scheduler = _scheduler;
    if (scheduler != null) {
      final state = scheduler.state;
      if (state != null) {
        final id = _entry.id;
        final ms = _isValidOfficial
            ? state.official.lastSuccessMs
            : (id == null ? 0 : (state.subscriptions[id]?.lastSuccessMs ?? 0));
        if (ms > 0) return ms;
      }
    }
    return _entry.updatedAtMs;
  }

  String _lastSuccessText(RstarStrings s) {
    final ms = _lastSuccessMs();
    if (ms <= 0) return s.autoSubNeverUpdated;
    return s.autoSubLastUpdate(formatSubscriptionTimestamp(ms));
  }

  String _appName(AggregatedRuleApp group, RstarStrings s) {
    if (group.builtinApp) return autoAppName(group.appKey, s);
    final custom = group.customDisplayName?.trim() ?? '';
    return custom.isNotEmpty ? custom : group.primaryPkg;
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    if (_corrupt) {
      return _buildCorrupt(context, s);
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(_entry.displayName)),
      body: RefreshIndicator(
        onRefresh: () async {
          await _reloadEntry();
          await _refreshArchives();
        },
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_busy || _checking) const LinearProgressIndicator(minHeight: 2),
            if (_warningsText != null) ...<Widget>[
              AppCard(
                padding: const EdgeInsets.all(Tokens.s12),
                child: Text(
                  _warningsText!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            _headerCard(context, s),
            const SizedBox(height: Tokens.s12),
            _controlCard(context, s),
            const SizedBox(height: Tokens.s12),
            _appsCard(context, s),
            const SizedBox(height: Tokens.s12),
            _sourceCard(context, s),
            if (_actionError != null) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              AppCard(
                padding: const EdgeInsets.all(Tokens.s12),
                child: Text(
                  _actionError!,
                  key: const ValueKey<String>('auto_sub_detail_error'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.error,
                  ),
                ),
              ),
            ],
            if (_canDelete) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              OutlinedButton.icon(
                key: const ValueKey<String>('auto_sub_detail_delete_btn'),
                onPressed: _busy ? null : () => unawaited(_delete()),
                icon: Icon(
                  Icons.delete_outline,
                  color: scheme.error,
                  size: Tokens.iconMd,
                ),
                label: Text(s.delete, style: TextStyle(color: scheme.error)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  bool get _canDelete => !_isValidOfficial && (widget.entry.valid || _corrupt);

  Widget _buildCorrupt(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(s.autoSubCorrupt)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s16,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          AppCard(
            padding: const EdgeInsets.all(Tokens.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      Icons.broken_image_outlined,
                      size: Tokens.iconLg,
                      color: scheme.error,
                    ),
                    const SizedBox(width: Tokens.s12),
                    Expanded(
                      child: Text(
                        _entry.displayName,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Tokens.s8),
                Text(
                  subscriptionErrorText(_entry.errorCode, s),
                  key: const ValueKey<String>('auto_sub_detail_corrupt_reason'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.error,
                  ),
                ),
                const SizedBox(height: Tokens.s8),
                Text(
                  s.autoSubDetailCorruptOnly,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s12),
          OutlinedButton.icon(
            key: const ValueKey<String>('auto_sub_detail_delete_btn'),
            onPressed: _busy ? null : () => unawaited(_delete()),
            icon: Icon(Icons.delete_outline, color: scheme.error),
            label: Text(
              s.autoSubMenuDelete,
              style: TextStyle(color: scheme.error),
            ),
          ),
        ],
      ),
    );
  }

  Widget _tagChip(
    BuildContext context,
    String text, {
    required Color background,
    required Color foreground,
    Key? key,
  }) {
    final theme = Theme.of(context);
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s8, vertical: 2),
      decoration: BoxDecoration(color: background, borderRadius: Tokens.br8),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }

  Widget _headerCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final author = (_entry.meta.author ?? '').trim();
    final scheduler = _scheduler;
    final gateOn = NetworkGate.instance.enabled;
    final canCheck = scheduler != null && gateOn && !_checking && !_busy;
    final checkLabel = _checking
        ? s.rulesOfficialUpdating
        : (entryUpdateAddressInvalid(_entry)
              ? s.autoSubUpdateInvalidUrl
              : s.autoSubDetailCheckNow);
    final neutralContainer = scheme.surfaceContainerHighest;
    final neutralForeground = scheme.onSurfaceVariant;
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_header'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                _isValidOfficial
                    ? Icons.cloud_download_outlined
                    : Icons.extension_outlined,
                size: Tokens.iconLg,
                color: scheme.primary,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: Tokens.s8,
                      runSpacing: Tokens.s4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          _entry.displayName,
                          style: theme.textTheme.titleMedium,
                        ),
                        if (_isValidOfficial)
                          _tagChip(
                            context,
                            s.autoSubOfficialTag,
                            background: scheme.primaryContainer,
                            foreground: scheme.onPrimaryContainer,
                            key: const ValueKey<String>(
                              'auto_sub_detail_official_tag',
                            ),
                          )
                        else
                          _tagChip(
                            context,
                            s.autoSubThirdPartyTag,
                            background: neutralContainer,
                            foreground: neutralForeground,
                            key: const ValueKey<String>(
                              'auto_sub_detail_third_party_tag',
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      s.autoSubRowSummary(
                        _entry.version,
                        _entry.appCount,
                        _entry.ruleCount,
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (author.isNotEmpty)
                      Text(
                        s.autoSubAuthor(author),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey<String>('auto_sub_detail_rename_btn'),
                tooltip: s.autoSubMenuRename,
                onPressed: _busy ? null : () => unawaited(_rename()),
                icon: const Icon(Icons.edit_outlined),
              ),
            ],
          ),
          if (_isConflictOfficial) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.autoSubConflictDeleteHint,
              key: const ValueKey<String>('auto_sub_detail_conflict_hint'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          if (gateOn && entryUpdateAddressInvalid(_entry)) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.autoSubUpdateInvalidUrl,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          const SizedBox(height: Tokens.s12),
          Divider(
            height: Tokens.borderWidth,
            thickness: Tokens.borderWidth,
            color: Tokens.hairlineOf(context),
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _lastSuccessText(s),
                  key: const ValueKey<String>('auto_sub_detail_last_update'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: Tokens.s8),
              SizedBox(
                height: Tokens.touchTarget,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: OutlinedButton(
                    key: const ValueKey<String>('auto_sub_detail_check_btn'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 36),
                      maximumSize: const Size(double.infinity, 36),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s12,
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: canCheck
                        ? () => unawaited(_manualCheck())
                        : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (_checking) ...<Widget>[
                          const SizedBox(
                            width: Tokens.iconSm,
                            height: Tokens.iconSm,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: Tokens.s8),
                        ],
                        Flexible(child: Text(checkLabel)),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _switchRow(
    BuildContext context, {
    required String title,
    required String subtitle,
    required Key switchKey,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: theme.textTheme.bodyMedium),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Tokens.s8),
          Switch(key: switchKey, value: value, onChanged: onChanged),
        ],
      ),
    );
  }

  Widget _controlCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final scheduler = _scheduler;
    final gateOn = NetworkGate.instance.enabled;
    final id = _entry.id;
    final subAutoUpdate = id == null
        ? true
        : (scheduler?.state?.subscriptionFor(id).autoUpdate ?? true);
    final hairline = Divider(
      height: Tokens.borderWidth,
      thickness: Tokens.borderWidth,
      color: Tokens.hairlineOf(context),
    );
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_update_card'),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s4,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _switchRow(
            context,
            title: s.autoSubDetailEnable,
            subtitle: s.autoSubDetailEnableSubtitle,
            switchKey: const ValueKey<String>('auto_sub_detail_enable_switch'),
            value: _entry.enabled,
            onChanged: _busy ? null : (bool v) => unawaited(_toggleEnabled(v)),
          ),
          hairline,
          if (scheduler != null && id != null) ...<Widget>[
            _switchRow(
              context,
              title: s.rulesOfficialSubAutoUpdate,
              subtitle: s.autoSubDetailAutoUpdateSubtitle,
              switchKey: const ValueKey<String>(
                'auto_sub_detail_auto_update_switch',
              ),
              value: subAutoUpdate,
              onChanged: scheduler.isBusy
                  ? null
                  : (bool v) => unawaited(_setAutoUpdate(v)),
            ),
          ],
          if (!gateOn) ...<Widget>[
            hairline,
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.wifi_off_outlined,
                    size: Tokens.iconMd,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: Tokens.s8),
                  Expanded(
                    child: Text(
                      s.autoSubDetailCheckOffline,
                      key: const ValueKey<String>(
                        'auto_sub_detail_offline_hint',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey<String>(
                      'auto_sub_detail_go_network_btn',
                    ),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Tokens.s8,
                      ),
                      minimumSize: const Size(0, Tokens.touchMin),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) => const NetworkControlPage(),
                      ),
                    ),
                    child: Text(s.autoSubGoNetworkControl),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  int _sceneCountFor(AggregatedRuleApp group) {
    final id = _entry.id;
    if (id == null) return 0;
    var count = 0;
    for (final source in group.allSources) {
      if (source.packId == id) count += source.ruleApp.scenes.length;
    }
    return count;
  }

  Widget _appsCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final apps = widget.applicableApps;
    final canOpen = !widget.fromAppDetail && widget.onOpenAppDetail != null;
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_apps_card'),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.autoSubDetailAppsSection, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s4),
          if (apps.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
              child: Text(
                s.autoSubDetailNoApps,
                key: const ValueKey<String>('auto_sub_detail_no_apps'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            )
          else
            for (var i = 0; i < apps.length; i++) ...<Widget>[
              if (i > 0)
                Divider(
                  height: Tokens.borderWidth,
                  thickness: Tokens.borderWidth,
                  color: Tokens.hairlineOf(context),
                ),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: ValueKey<String>(
                    'auto_sub_detail_app_${apps[i].appKey}',
                  ),
                  onTap: canOpen
                      ? () => unawaited(_openAppDetail(apps[i]))
                      : null,
                  borderRadius: Tokens.br12,
                  child: GroupedListTile(
                    icon: apps[i].builtinApp
                        ? autoAppIcon(apps[i].appKey)
                        : Icons.extension_outlined,
                    title: _appName(apps[i], s),
                    iconColor: scheme.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 0,
                      vertical: Tokens.s12,
                    ),
                    trailing: Text(
                      s.autoSubDetailSceneCount(_sceneCountFor(apps[i])),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    showChevron: canOpen,
                  ),
                ),
              ),
            ],
        ],
      ),
    );
  }

  Widget _expandableRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required bool expanded,
    required VoidCallback onTap,
    Key? key,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return GroupedListTile(
      key: key,
      icon: icon,
      title: title,
      padding: const EdgeInsets.symmetric(horizontal: 0, vertical: Tokens.s12),
      trailing: Icon(
        expanded ? Icons.expand_less : Icons.expand_more,
        size: Tokens.iconMd,
        color: scheme.onSurfaceVariant,
      ),
      onTap: onTap,
    );
  }

  Widget _sourceCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final scheduler = _scheduler;
    final state = scheduler?.state;
    final scheduledHistory =
        state?.official.updateHistory ?? const <OfficialUpdateHistoryEntry>[];
    final history = _isValidOfficial
        ? scheduledHistory
        : const <OfficialUpdateHistoryEntry>[];
    final latest = history.isEmpty ? null : history.last;
    final importedVersion = _entry.version;
    final sourceLabel = subscriptionSourceLabel(_entry, s);
    final redacted = subscriptionRedactedUrl(_entry);
    final supportUri = _entry.meta.supportUri?.trim() ?? '';
    final canArchives =
        _isValidOfficial &&
        widget.gateway is OfficialArchiveGateway &&
        _archives.isNotEmpty;
    final lastError = state?.lastErrorCode.trim() ?? '';
    final latestSourceHost = latest?.sourceHost ?? '';
    final latestVisited = latest?.visitedHosts ?? const <String>[];
    final corruptState = scheduler?.loadResult?.corrupt == true;
    final ok = DateTime.now();
    final hairline = Divider(
      height: Tokens.borderWidth,
      thickness: Tokens.borderWidth,
      color: Tokens.hairlineOf(context),
    );
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_source_card'),
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.autoSubDetailSourceSection,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s8),
          if (sourceLabel.isNotEmpty || redacted.isNotEmpty)
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (sourceLabel.isNotEmpty)
                        Text(
                          sourceLabel,
                          key: const ValueKey<String>(
                            'auto_sub_detail_source_summary',
                          ),
                          style: theme.textTheme.bodyMedium,
                        ),
                      if (redacted.isNotEmpty) ...<Widget>[
                        if (sourceLabel.isNotEmpty)
                          const SizedBox(height: Tokens.s4),
                        Text(
                          redacted,
                          key: const ValueKey<String>(
                            'auto_sub_detail_redacted_url',
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (redacted.isNotEmpty)
                  IconButton(
                    key: const ValueKey<String>('auto_sub_detail_copy_btn'),
                    tooltip: s.autoSubCopyRedacted,
                    onPressed: _copyRedacted,
                    icon: const Icon(Icons.copy_outlined),
                  ),
              ],
            ),
          if (_entry.sourceKind == 'file' &&
              _entry.sourceFileName != null &&
              _entry.sourceFileName!.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.autoSubSourceFile(_entry.sourceFileName!),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (supportUri.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            if (isValidHttpsUrl(supportUri))
              InkWell(
                key: const ValueKey<String>('auto_sub_detail_support_link'),
                onTap: () => unawaited(_openSupportLink(supportUri)),
                borderRadius: Tokens.br8,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: Tokens.touchMin),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      s.autoSubSupport(supportUri),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ),
              )
            else
              Text(
                s.autoSubSupport(supportUri),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
          ],
          if (_isConflictOfficial) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.autoSubConflictDeleteHint,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          const SizedBox(height: Tokens.s8),
          hairline,
          if (_isValidOfficial) ...<Widget>[
            if (latest != null &&
                latest.result == 'up_to_date' &&
                latest.version != null &&
                latest.version! < importedVersion) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              Text(
                s.rulesOfficialMirrorStaleNotice,
                key: const ValueKey<String>('rules_official_stale_notice'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            if (latest != null &&
                latest.result == 'restored' &&
                (state?.subscriptionFor(kOfficialPackId).autoUpdate ?? true) ==
                    false) ...<Widget>[
              const SizedBox(height: Tokens.s8),
              Text(
                s.rulesOfficialRestoredSuspendNote,
                key: const ValueKey<String>(
                  'rules_official_restored_suspend_note',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            _expandableRow(
              context,
              icon: Icons.history,
              title: s.autoSubDetailHistoryToggle,
              expanded: _historyExpanded,
              onTap: () => setState(() => _historyExpanded = !_historyExpanded),
              key: const ValueKey<String>('auto_sub_detail_history_toggle'),
            ),
            if (_historyExpanded) ...<Widget>[
              if (history.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: Tokens.s8),
                  child: Text(
                    s.rulesOfficialHistoryEmpty,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                for (var i = 0; i < history.length && i < 20; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s4),
                    child: Text(
                      '${formatSubscriptionTimestamp(history[history.length - 1 - i].atMs, now: ok)} · '
                      '${rulesHistoryDailyText(history[history.length - 1 - i], importedVersion, s)}',
                      key: ValueKey<String>('rules_official_history_$i'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
            ],
            if (canArchives) ...<Widget>[
              hairline,
              _expandableRow(
                context,
                icon: Icons.inventory_2_outlined,
                title: s.autoSubDetailArchivesToggle,
                expanded: _archivesExpanded,
                onTap: () =>
                    setState(() => _archivesExpanded = !_archivesExpanded),
                key: const ValueKey<String>('auto_sub_detail_archives_toggle'),
              ),
              if (_archivesExpanded)
                for (final archive in _archives)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Tokens.s4),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: <Widget>[
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                s.rulesOfficialArchiveVersion(
                                  '${archive.version}',
                                ),
                                key: ValueKey<String>(
                                  'rules_official_archive_${archive.version}',
                                ),
                                style: theme.textTheme.bodySmall,
                              ),
                              Text(
                                s.rulesOfficialArchiveSummary(
                                  archive.appCount,
                                  archive.ruleCount,
                                ),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        TextButton(
                          key: ValueKey<String>(
                            'rules_official_restore_${archive.version}',
                          ),
                          onPressed:
                              scheduler == null ||
                                  _busy ||
                                  scheduler.isBusy ||
                                  (importedVersion > 0 &&
                                      archive.version == importedVersion)
                              ? null
                              : () => unawaited(
                                  _confirmRestore(
                                    scheduler,
                                    importedVersion,
                                    archive,
                                  ),
                                ),
                          child: Text(
                            importedVersion > 0 &&
                                    archive.version == importedVersion
                                ? s.rulesOfficialArchiveCurrent
                                : s.rulesOfficialRestoreAction,
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
            hairline,
            _expandableRow(
              context,
              icon: Icons.privacy_tip_outlined,
              title: _privacyExpanded
                  ? s.rulesOfficialDetailsHide
                  : s.rulesOfficialDetailsToggle,
              expanded: _privacyExpanded,
              onTap: () => setState(() => _privacyExpanded = !_privacyExpanded),
              key: const ValueKey<String>('rules_official_details_toggle'),
            ),
            if (_privacyExpanded) ...<Widget>[
              const SizedBox(height: Tokens.s4),
              ...rulesPrivacyDetailsChildren(s),
              const SizedBox(height: Tokens.s8),
              Text(
                s.rulesOfficialDiagnosticsTitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (lastError.isNotEmpty)
                Text(
                  s.rulesOfficialDiagnosticsErrorCode(lastError),
                  key: const ValueKey<String>('rules_official_diag_error_code'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (latest != null &&
                  latest.errorCode.isNotEmpty &&
                  latest.errorCode != lastError)
                Text(
                  s.rulesOfficialDiagnosticsErrorCode(latest.errorCode),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (latestSourceHost.isNotEmpty)
                Text(
                  s.rulesOfficialDiagnosticsSourceHost(latestSourceHost),
                  key: const ValueKey<String>(
                    'rules_official_diag_source_host',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (latestVisited.isNotEmpty)
                Text(
                  s.rulesOfficialDiagnosticsVisitedHosts(
                    latestVisited.join(', '),
                  ),
                  key: const ValueKey<String>(
                    'rules_official_diag_visited_hosts',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              const SizedBox(height: Tokens.s8),
            ],
            if (corruptState) ...<Widget>[
              const SizedBox(height: Tokens.s4),
              Text(
                s.rulesStateCorruptNotice,
                key: const ValueKey<String>('rules_official_corrupt_notice'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}
