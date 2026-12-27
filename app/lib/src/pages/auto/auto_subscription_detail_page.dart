// 订阅二级页：启用/更新、适用应用预览、来源与记录、共享联网设置与删除。
library;

import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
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

  /// 同意矩阵：未同意/已撤回先弹同意框；拒绝遵循撤回态不写 declineConsent。
  Future<bool> _ensureConsentForAction(RulesFeedScheduler scheduler) async {
    final state = await scheduler.ensureLoaded();
    if (!mounted) return false;
    if (state.hasCurrentConsent) return true;
    if (!NetworkGate.instance.enabled) return false;
    final agree = await showRulesConsentDialog(context);
    if (!mounted) return false;
    if (!NetworkGate.instance.enabled) return false;
    if (agree) {
      await scheduler.acceptConsent(triggerImport: false);
      if (!mounted) return false;
      setState(() {});
      return NetworkGate.instance.enabled && scheduler.state!.hasCurrentConsent;
    }
    final decision = scheduler.state?.consentDecision ?? state.consentDecision;
    if (decision != 'withdrawn') {
      await scheduler.declineConsent();
    }
    if (mounted) setState(() {});
    return false;
  }

  Future<void> _manualCheck() async {
    final scheduler = _scheduler;
    if (scheduler == null || _checking || _busy) return;
    if (!NetworkGate.instance.enabled) return;
    if (!_entry.valid) return;
    final s = stringsOf(context);
    final hadConsent = (await scheduler.ensureLoaded()).hasCurrentConsent;
    if (!mounted) return;
    if (!hadConsent) {
      final ok = await _ensureConsentForAction(scheduler);
      if (!ok || !mounted) return;
    }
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
              () => _actionError =
                  code == 'network_disabled' ||
                      code == 'withdrawn' ||
                      code == 'not_agreed'
                  ? subscriptionErrorText(code, stringsOf(context))
                  : s.autoSubUpdateFailed,
            );
        }
      }
    } catch (e) {
      if (mounted) {
        final code = errorCodeOf(e);
        setState(
          () => _actionError =
              code == 'network_disabled' ||
                  code == 'withdrawn' ||
                  code == 'not_agreed'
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
            _enableUpdateCard(context, s),
            const SizedBox(height: Tokens.s12),
            _appsCard(context, s),
            const SizedBox(height: Tokens.s12),
            _sourceCard(context, s),
            const SizedBox(height: Tokens.s12),
            RuleNetworkSettingsSection(
              key: const ValueKey<String>('auto_sub_detail_network_section'),
              scheduler: _scheduler,
              onChanged: () {
                if (mounted) setState(() {});
              },
            ),
            if (_actionError != null) ...<Widget>[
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
              const SizedBox(height: Tokens.s12),
            ],
            if (_canDelete) ...<Widget>[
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

  Widget _headerCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final author = (_entry.meta.author ?? '').trim();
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
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          _entry.displayName,
                          style: theme.textTheme.titleMedium,
                        ),
                        if (_isValidOfficial)
                          Container(
                            key: const ValueKey<String>(
                              'auto_sub_detail_official_tag',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: Tokens.s8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: Tokens.br8,
                            ),
                            child: Text(
                              s.autoSubOfficialTag,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onPrimaryContainer,
                              ),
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
                    const SizedBox(height: Tokens.s4),
                    Text(
                      _lastSuccessText(s),
                      key: const ValueKey<String>(
                        'auto_sub_detail_last_update',
                      ),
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
        ],
      ),
    );
  }

  Widget _enableUpdateCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final scheduler = _scheduler;
    final gateOn = NetworkGate.instance.enabled;
    final id = _entry.id;
    final subAutoUpdate = id == null
        ? true
        : (scheduler?.state?.subscriptionFor(id).autoUpdate ?? true);
    final canCheck = scheduler != null && gateOn && !_checking && !_busy;
    final checkLabel = _checking
        ? s.rulesOfficialUpdating
        : (entryUpdateAddressInvalid(_entry)
              ? s.autoSubUpdateInvalidUrl
              : s.autoSubDetailCheckNow);
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_update_card'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.autoSubDetailEnable,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              Switch(
                key: const ValueKey<String>('auto_sub_detail_enable_switch'),
                value: _entry.enabled,
                onChanged: _busy
                    ? null
                    : (bool v) => unawaited(_toggleEnabled(v)),
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton(
                  key: const ValueKey<String>('auto_sub_detail_check_btn'),
                  onPressed: canCheck ? () => unawaited(_manualCheck()) : null,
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
            ],
          ),
          if (!gateOn) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Row(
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
                    key: const ValueKey<String>('auto_sub_detail_offline_hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey<String>('auto_sub_detail_go_network_btn'),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (BuildContext _) => const NetworkControlPage(),
                    ),
                  ),
                  child: Text(s.autoSubGoNetworkControl),
                ),
              ],
            ),
          ] else if (entryUpdateAddressInvalid(_entry)) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.autoSubUpdateInvalidUrl,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          if (scheduler != null && id != null) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.rulesOfficialSubAutoUpdate,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                Switch(
                  key: const ValueKey<String>(
                    'auto_sub_detail_auto_update_switch',
                  ),
                  value: subAutoUpdate,
                  onChanged: scheduler.isBusy
                      ? null
                      : (bool v) => unawaited(_setAutoUpdate(v)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _appsCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final apps = widget.applicableApps;
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_apps_card'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.autoSubDetailAppsSection, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s8),
          if (apps.isEmpty)
            Text(
              s.autoSubDetailNoApps,
              key: const ValueKey<String>('auto_sub_detail_no_apps'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            )
          else
            for (final group in apps)
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: ValueKey<String>('auto_sub_detail_app_${group.appKey}'),
                  onTap: widget.fromAppDetail || widget.onOpenAppDetail == null
                      ? null
                      : () => unawaited(_openAppDetail(group)),
                  borderRadius: Tokens.br8,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: Tokens.touchTarget,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          group.builtinApp
                              ? autoAppIcon(group.appKey)
                              : Icons.extension_outlined,
                          size: Tokens.iconMd,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: Tokens.s8),
                        Expanded(
                          child: Text(
                            _appName(group, s),
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                        if (!widget.fromAppDetail &&
                            widget.onOpenAppDetail != null)
                          Icon(
                            Icons.chevron_right,
                            size: Tokens.iconMd,
                            color: scheme.onSurfaceVariant,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
        ],
      ),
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
    final ok = DateTime.now();
    return AppCard(
      key: const ValueKey<String>('auto_sub_detail_source_card'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.autoSubDetailSourceSection,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s8),
          if (sourceLabel.isNotEmpty)
            Text(
              sourceLabel,
              key: const ValueKey<String>('auto_sub_detail_source_summary'),
              style: theme.textTheme.bodyMedium,
            ),
          if (redacted.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              redacted,
              key: const ValueKey<String>('auto_sub_detail_redacted_url'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const ValueKey<String>('auto_sub_detail_copy_btn'),
                onPressed: _copyRedacted,
                child: Text(s.autoSubCopyRedacted),
              ),
            ),
          ],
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
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: Tokens.touchTarget,
                  ),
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
          if (_isValidOfficial) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            if (latest != null &&
                latest.result == 'up_to_date' &&
                latest.version != null &&
                latest.version! < importedVersion)
              Text(
                s.rulesOfficialMirrorStaleNotice,
                key: const ValueKey<String>('rules_official_stale_notice'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            if (latest != null &&
                latest.result == 'restored' &&
                (state?.subscriptionFor(kOfficialPackId).autoUpdate ?? true) ==
                    false)
              Padding(
                padding: const EdgeInsets.only(top: Tokens.s4),
                child: Text(
                  s.rulesOfficialRestoredSuspendNote,
                  key: const ValueKey<String>(
                    'rules_official_restored_suspend_note',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            Row(
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('auto_sub_detail_history_toggle'),
                  onPressed: () =>
                      setState(() => _historyExpanded = !_historyExpanded),
                  child: Text(s.autoSubDetailHistoryToggle),
                ),
                Icon(
                  _historyExpanded ? Icons.expand_less : Icons.expand_more,
                  size: Tokens.iconSm,
                ),
              ],
            ),
            if (_historyExpanded) ...<Widget>[
              if (history.isEmpty)
                Text(
                  s.rulesOfficialHistoryEmpty,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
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
              Row(
                children: <Widget>[
                  TextButton(
                    key: const ValueKey<String>(
                      'auto_sub_detail_archives_toggle',
                    ),
                    onPressed: () =>
                        setState(() => _archivesExpanded = !_archivesExpanded),
                    child: Text(s.autoSubDetailArchivesToggle),
                  ),
                  Icon(
                    _archivesExpanded ? Icons.expand_less : Icons.expand_more,
                    size: Tokens.iconSm,
                  ),
                ],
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
          ],
          if (_isConflictOfficial) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              s.autoSubConflictDeleteHint,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
        ],
      ),
    );
  }
}
