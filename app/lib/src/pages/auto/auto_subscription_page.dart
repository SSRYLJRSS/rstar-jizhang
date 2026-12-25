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
import '../../format.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import '../network_control_page.dart';
import 'auto_feed_defaults.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';
import 'rules_feed_scheduler.dart';
import 'rules_update_state.dart';

/// 规则管理页「订阅」页签。
class AutoSubscriptionTab extends StatefulWidget {
  /// 创建订阅页签。
  const AutoSubscriptionTab({
    super.key,
    required this.gateway,
    required this.onImported,
    required this.onChanged,
    this.scheduler,
  });

  /// 订阅数据与写入边界。
  final AutoSubscriptionGateway gateway;

  /// 规则联网调度器（仅测试注入；null 时真实网关复用进程单例）。
  final RulesFeedScheduler? scheduler;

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
  RulesFeedScheduler? _scheduler;
  bool _officialBusy = false;
  bool _withdrawing = false;
  bool _officialDetailsExpanded = false;
  bool _officialHistoryExpanded = false;
  bool _officialArchivesExpanded = false;
  List<RuleSubscriptionArchiveDto> _officialArchives =
      const <RuleSubscriptionArchiveDto>[];
  String? _officialActionError;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onNetworkGateChanged);
    _initScheduler();
    unawaited(_load());
  }

  void _initScheduler() {
    final injected = widget.scheduler;
    RulesFeedScheduler? scheduler;
    if (injected != null) {
      scheduler = injected;
    } else if (widget.gateway is BridgeAutoSubscriptionGateway) {
      scheduler = rulesFeedScheduler;
    } else if (widget.gateway is OfficialRulesGateway) {
      scheduler = RulesFeedScheduler(
        gateway: widget.gateway as OfficialRulesGateway,
      );
    }
    _scheduler = scheduler;
    if (scheduler != null) {
      scheduler.addListener(_onSchedulerChanged);
      unawaited(_loadSchedulerState(scheduler));
    }
  }

  Future<void> _loadSchedulerState(RulesFeedScheduler scheduler) async {
    try {
      await scheduler.ensureLoaded();
    } catch (_) {
      // 状态文件不可用时回落默认值；卡片仍可展示安全默认态。
    }
    if (mounted) setState(() {});
  }

  void _onSchedulerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _scheduler?.removeListener(_onSchedulerChanged);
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
      unawaited(_refreshOfficialArchives());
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

  Future<void> _refreshOfficialArchives() async {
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
    if (mounted) setState(() => _officialArchives = archives);
  }

  String _officialErrorText(String? code, RstarStrings s) {
    switch ((code ?? '').trim()) {
      case 'official_source_migration_not_allowed':
      case 'official_id_source_conflict':
      case 'official_archive_not_allowed':
      case 'archive_not_found':
      case 'archive_corrupt':
        return subscriptionErrorText(code, s);
      default:
        return rulesFeedErrorText(code, s);
    }
  }

  SubscriptionEntry? _officialEntry() {
    for (final entry in _entries ?? const <SubscriptionEntry>[]) {
      if (entry.valid && entry.id == kOfficialPackId) return entry;
    }
    return null;
  }

  bool _needsOfficialMigration(SubscriptionEntry? entry) {
    if (entry == null) return false;
    if (!isOfficialSubscription(entry.id, entry.sourceUrl)) return false;
    final current = normalizeOfficialUrl(entry.sourceUrl);
    final canonical = normalizeOfficialUrl(officialUrl);
    return current != null && canonical != null && current != canonical;
  }

  bool _hasStaleOfficialSource(SubscriptionEntry? entry) {
    if (entry == null) return false;
    return !isOfficialSubscription(entry.id, entry.sourceUrl);
  }

  Future<bool> _confirmOfficialMigration() async {
    if (!mounted) return false;
    final s = stringsOf(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const ValueKey<String>('rules_official_migrate_dialog'),
        title: Text(s.rulesOfficialMigrateTitle),
        content: Text(s.rulesOfficialMigratePrompt),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('rules_official_migrate_cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s.cancel),
          ),
          FilledButton(
            key: const ValueKey<String>('rules_official_migrate_confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s.rulesOfficialMigrateAction),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _migrateOfficialSource(RulesFeedScheduler scheduler) async {
    if (_officialBusy || scheduler.isBusy) return;
    final rawGateway = widget.gateway;
    if (rawGateway is! OfficialArchiveGateway) return;
    final OfficialArchiveGateway gateway = rawGateway as OfficialArchiveGateway;
    final ok = await _confirmOfficialMigration();
    if (!ok || !mounted) return;
    final s = stringsOf(context);
    setState(() {
      _officialBusy = true;
      _officialActionError = null;
    });
    try {
      await gateway.migrateOfficialSubscriptionSource(
        packId: kOfficialPackId,
        newSourceUrl: officialUrl,
      );
      if (!mounted) return;
      widget.onChanged();
      await _load(silent: true);
      final state = await scheduler.reloadFromDisk();
      if (!mounted) return;
      if (NetworkGate.instance.enabled && state.hasCurrentConsent) {
        final result = await scheduler.checkOfficial(manual: true);
        if (!mounted) return;
        if (result.isSuccess) {
          widget.onChanged();
          await _load(silent: true);
          if (!mounted) return;
          _toast(s.rulesOfficialMigrateDoneUpdated);
        } else {
          _toast(s.rulesOfficialMigrateDoneDeferred);
        }
      } else {
        _toast(s.rulesOfficialMigrateDoneDeferred);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _officialBusy = false);
    }
  }

  Future<void> _confirmOfficialRestore(
    RulesFeedScheduler scheduler,
    int currentVersion,
    RuleSubscriptionArchiveDto archive,
  ) async {
    if (_officialBusy || scheduler.isBusy) return;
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
      _officialBusy = true;
      _officialActionError = null;
    });
    try {
      await scheduler.restoreOfficialArchive(
        archiveGateway: gateway,
        version: archive.version,
      );
      if (!mounted) return;
      widget.onChanged();
      await _load(silent: true);
      if (!mounted) return;
      _toast(s.rulesOfficialRestoreDone('${archive.version}'));
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _officialBusy = false);
    }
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

  bool _sameIncomingSource(
    SubscriptionEntry existing,
    String incomingKind,
    String? incomingUrl,
  ) {
    if (existing.sourceKind == 'file' && incomingKind == 'file') return true;
    if (existing.sourceKind == 'link' && incomingKind == 'link') {
      final oldUrl = normalizeOfficialUrl(existing.sourceUrl);
      final newUrl = normalizeOfficialUrl(incomingUrl);
      if (oldUrl != null && newUrl != null) return oldUrl == newUrl;
      return existing.sourceUrl == incomingUrl;
    }
    return false;
  }

  /// 跨来源同 id 与官方来源冲突预检；返回 null 表示同一来源可继续确认更新。
  String? _duplicatePrecheck({
    required SubscriptionEntry existing,
    required String incomingId,
    required String incomingKind,
    String? incomingUrl,
  }) {
    if (incomingId == kOfficialPackId) {
      final existingOfficial = isOfficialSubscription(
        kOfficialPackId,
        existing.sourceUrl,
      );
      final incomingOfficial =
          incomingKind == 'link' && isKnownOfficialSourceUrl(incomingUrl);
      if (!existingOfficial || !incomingOfficial) {
        return 'official_id_source_conflict';
      }
      return null;
    }
    if (!_sameIncomingSource(existing, incomingKind, incomingUrl)) {
      return 'duplicate_cross_source';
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
                  _scheduler != null
                      ? s.rulesNetworkPaused
                      : s.autoSubNetworkDisabledBanner,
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
    // 仅隐藏来源合法的官方订阅（由官方卡单独呈现）；来源异常的同 id 条目留在
    // 下方列表，确保「请删除」提示下用户能找到删除入口。
    final listEntries = _scheduler == null
        ? entries
        : entries
              .where(
                (SubscriptionEntry e) =>
                    !(e.valid &&
                        e.id == kOfficialPackId &&
                        isOfficialSubscription(e.id, e.sourceUrl)),
              )
              .toList(growable: false);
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
          if (_scheduler != null) _officialCard(context, s, _scheduler!),
          _introCard(context, s),
          if (_warnings.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s12),
            _warningCard(context, s.autoSubWarnings(_warnings.join('; '))),
          ],
          if (listEntries.isEmpty) ...<Widget>[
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
            for (final entry in listEntries) _entryCard(context, s, entry),
          ],
        ],
      ),
    );
  }

  Future<void> _setSubscriptionAutoUpdate(String packId, bool enabled) async {
    final scheduler = _scheduler;
    if (scheduler == null) return;
    setState(() => _officialActionError = null);
    try {
      await scheduler.setSubscriptionAutoUpdate(packId, enabled);
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    }
  }

  Future<void> _setGlobalAutoUpdate(bool enabled) async {
    final scheduler = _scheduler;
    if (scheduler == null) return;
    setState(() => _officialActionError = null);
    try {
      await scheduler.setAutoUpdate(enabled);
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    }
  }

  Future<void> _openConsentDialog(RulesFeedScheduler scheduler) async {
    if (_officialBusy || scheduler.isBusy) return;
    if (!NetworkGate.instance.enabled) return;
    final agree = await showRulesConsentDialog(context);
    if (!mounted) return;
    if (!NetworkGate.instance.enabled) return;
    setState(() {
      _officialBusy = true;
      _officialActionError = null;
    });
    try {
      if (agree) {
        await scheduler.acceptConsent(triggerImport: true);
        if (!mounted) return;
        widget.onChanged();
        await _load(silent: true);
      } else {
        await scheduler.declineConsent();
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _officialBusy = false);
    }
  }

  Future<void> _manualOfficialCheck(RulesFeedScheduler scheduler) async {
    if (_officialBusy || scheduler.isBusy) return;
    if (!NetworkGate.instance.enabled) return;
    setState(() {
      _officialBusy = true;
      _officialActionError = null;
    });
    try {
      final result = await scheduler.checkOfficial(manual: true);
      if (!mounted) return;
      if (result.isSuccess) {
        widget.onChanged();
        await _load(silent: true);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _officialBusy = false);
    }
  }

  Future<void> _withdrawRulesConsent(RulesFeedScheduler scheduler) async {
    if (_withdrawing) return;
    setState(() {
      _withdrawing = true;
      _officialActionError = null;
    });
    try {
      await scheduler.withdrawConsent();
      if (!mounted) return;
      widget.onChanged();
      await _load(silent: true);
    } catch (e) {
      if (mounted) {
        setState(
          () => _officialActionError = _officialErrorText(
            errorCodeOf(e),
            stringsOf(context),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _withdrawing = false);
    }
  }

  bool get _rulesConsentActive {
    final scheduler = _scheduler;
    if (scheduler == null) return true;
    return scheduler.state?.hasCurrentConsent ?? false;
  }

  String _rulesConsentBlockedCode() {
    final scheduler = _scheduler;
    if (scheduler == null) return '';
    final state = scheduler.state;
    if (state != null && state.consentDecision == 'withdrawn') {
      return 'withdrawn';
    }
    return state?.hasCurrentConsent == true ? '' : 'not_agreed';
  }

  ConsentGuard? _manualConsentGuard() {
    final scheduler = _scheduler;
    if (scheduler == null) return null;
    return scheduler.createConsentGuard();
  }

  Widget _officialCard(
    BuildContext context,
    RstarStrings s,
    RulesFeedScheduler scheduler,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final state = scheduler.state;
    final gateOn = NetworkGate.instance.enabled;
    final loadResult = scheduler.loadResult;
    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.cloud_download_outlined,
            size: Tokens.iconLg,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.rulesOfficialCardTitle,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  s.rulesOfficialPackName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: Tokens.s8),
    ];
    if (state == null) {
      children.add(const LinearProgressIndicator(minHeight: 2));
      return AppCard(
        key: const ValueKey<String>('official_rules_card'),
        margin: const EdgeInsets.only(bottom: Tokens.s12),
        padding: const EdgeInsets.all(Tokens.s16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      );
    }

    final decision = state.consentDecision;
    final agreed = state.hasCurrentConsent;
    final withdrawn = decision == 'withdrawn';
    final firstPending = state.official.firstImportPending;
    final busy = _officialBusy || scheduler.isBusy;
    final lastError = state.lastErrorCode.trim();
    final history = state.official.updateHistory;
    final latest = history.isEmpty ? null : history.last;
    final latestSourceHost = latest?.sourceHost ?? '';
    final latestVisited = latest?.visitedHosts ?? const <String>[];
    final officialEntry = _officialEntry();
    final validOfficialEntry =
        officialEntry != null &&
        isOfficialSubscription(officialEntry.id, officialEntry.sourceUrl);
    // 官方安装态与版本以磁盘 officialEntry 为第一事实源（链接导入或备份恢复后
    // rules_update_state.json 可能尚未记录 installed/importedVersion）。
    final installed = validOfficialEntry || state.official.installed;
    final importedVersion = validOfficialEntry
        ? officialEntry.version
        : state.official.importedVersion;
    final migrateNeeded = _needsOfficialMigration(officialEntry);
    final staleOfficial = _hasStaleOfficialSource(officialEntry);

    if (withdrawn) {
      children.add(
        Text(
          s.rulesOfficialWithdrawnStatus,
          key: const ValueKey<String>('rules_official_withdrawn_status'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
      children.add(const SizedBox(height: Tokens.s4));
      children.add(
        Text(
          s.rulesWithdrawInFlight,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    } else if (!installed) {
      children.add(
        Text(
          s.rulesOfficialNotInstalled,
          key: const ValueKey<String>('rules_official_not_installed'),
          style: theme.textTheme.bodyMedium,
        ),
      );
      if (firstPending) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Text(
            s.rulesOfficialFirstImportPending,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    } else {
      children.add(
        Text(
          s.rulesOfficialInstalledVersion('$importedVersion'),
          key: const ValueKey<String>('rules_official_installed_version'),
          style: theme.textTheme.bodyMedium,
        ),
      );
      if (state.official.lastSuccessMs > 0) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Text(
            s.rulesOfficialLastSuccess(
              localMmddHhmm(state.official.lastSuccessMs),
            ),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }

    if (staleOfficial) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          s.rulesOfficialStaleSourceWarning,
          key: const ValueKey<String>('rules_official_stale_source_warning'),
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      );
    } else if (migrateNeeded) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          s.rulesOfficialMigratePrompt,
          key: const ValueKey<String>('rules_official_migrate_prompt'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
      if (widget.gateway is OfficialArchiveGateway) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              key: const ValueKey<String>('rules_official_migrate_action'),
              onPressed: busy
                  ? null
                  : () => unawaited(_migrateOfficialSource(scheduler)),
              child: Text(s.rulesOfficialMigrateAction),
            ),
          ),
        );
      }
    }

    if (lastError.isNotEmpty && state.failureCount > 0) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          _officialErrorText(lastError, s),
          key: const ValueKey<String>('rules_official_error_text'),
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      );
    } else if (latest != null && !withdrawn) {
      final daily = rulesHistoryDailyText(latest, importedVersion, s);
      if (latest.result == 'up_to_date' &&
          latest.version != null &&
          latest.version! < importedVersion) {
        children.add(const SizedBox(height: Tokens.s8));
        children.add(
          Text(
            daily,
            key: const ValueKey<String>('rules_official_stale_notice'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }
    if (latest != null &&
        latest.result == 'restored' &&
        !state.subscriptionFor(kOfficialPackId).autoUpdate) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          s.rulesOfficialRestoredSuspendNote,
          key: const ValueKey<String>('rules_official_restored_suspend_note'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }
    if (_officialActionError != null) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          _officialActionError!,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
        ),
      );
    }

    if (!agreed && !withdrawn) {
      children.add(const SizedBox(height: Tokens.s12));
      children.add(
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            key: const ValueKey<String>('rules_consent_open'),
            onPressed: gateOn && !busy
                ? () => unawaited(_openConsentDialog(scheduler))
                : null,
            child: Text(s.rulesOfficialConsentOpen),
          ),
        ),
      );
      if (!gateOn) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Text(
            s.rulesOfficialManualDisabledOffline,
            key: const ValueKey<String>('rules_consent_disabled_offline'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }

    if (withdrawn) {
      children.add(const SizedBox(height: Tokens.s12));
      children.add(
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            key: const ValueKey<String>('rules_official_reagree'),
            onPressed: gateOn && !busy
                ? () => unawaited(_openConsentDialog(scheduler))
                : null,
            child: Text(s.rulesOfficialReagree),
          ),
        ),
      );
      if (!gateOn) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Text(
            s.rulesOfficialManualDisabledOffline,
            key: const ValueKey<String>('rules_reagree_disabled_offline'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
      children.add(const SizedBox(height: Tokens.s4));
      children.add(
        Text(
          s.rulesReagreeKeepSwitches,
          key: const ValueKey<String>('rules_official_reagree_note'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }

    if (agreed) {
      children.add(const SizedBox(height: Tokens.s12));
      final canCheck = gateOn && !busy;
      children.add(
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          children: <Widget>[
            FilledButton(
              key: const ValueKey<String>('rules_official_check_update'),
              onPressed: canCheck
                  ? () => unawaited(_manualOfficialCheck(scheduler))
                  : null,
              child: Text(
                busy
                    ? s.rulesOfficialUpdating
                    : (lastError.isNotEmpty
                          ? s.rulesOfficialRetry
                          : s.rulesOfficialCheckUpdate),
              ),
            ),
            OutlinedButton(
              key: const ValueKey<String>('rules_official_withdraw'),
              onPressed: _withdrawing
                  ? null
                  : () => unawaited(_withdrawRulesConsent(scheduler)),
              child: Text(s.rulesOfficialWithdraw),
            ),
          ],
        ),
      );
      if (!gateOn) {
        children.add(const SizedBox(height: Tokens.s4));
        children.add(
          Text(
            s.rulesOfficialManualDisabledOffline,
            key: const ValueKey<String>('rules_official_manual_disabled'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }

    children.add(const SizedBox(height: Tokens.s8));
    children.add(
      Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.rulesOfficialGlobalAutoUpdate,
                  style: theme.textTheme.bodyMedium,
                ),
                Text(
                  s.rulesOfficialGlobalAutoUpdateSubtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            key: const ValueKey<String>('rules_global_auto_update'),
            value: state.autoUpdate,
            onChanged: busy
                ? null
                : (bool v) => unawaited(_setGlobalAutoUpdate(v)),
          ),
        ],
      ),
    );
    children.add(const SizedBox(height: Tokens.s4));
    children.add(
      Row(
        children: <Widget>[
          Expanded(
            child: Text(
              s.rulesOfficialSubAutoUpdate,
              style: theme.textTheme.bodyMedium,
            ),
          ),
          Switch(
            key: const ValueKey<String>('auto_sub_auto_update_official'),
            value: state.subscriptionFor(kOfficialPackId).autoUpdate,
            onChanged: busy
                ? null
                : (bool v) =>
                      unawaited(_setSubscriptionAutoUpdate(kOfficialPackId, v)),
          ),
        ],
      ),
    );

    children.add(
      Row(
        children: <Widget>[
          TextButton(
            key: const ValueKey<String>('rules_official_history_toggle'),
            onPressed: () => setState(
              () => _officialHistoryExpanded = !_officialHistoryExpanded,
            ),
            child: Text(s.rulesOfficialHistoryTitle),
          ),
          Icon(
            _officialHistoryExpanded ? Icons.expand_less : Icons.expand_more,
            size: Tokens.iconSm,
          ),
        ],
      ),
    );
    if (_officialHistoryExpanded) {
      if (history.isEmpty) {
        children.add(
          Text(
            s.rulesOfficialHistoryEmpty,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      } else {
        for (var i = 0; i < history.length; i++) {
          final entry = history[history.length - 1 - i];
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: Tokens.s4),
              child: Text(
                '${localMmddHhmm(entry.atMs)} · '
                '${rulesHistoryDailyText(entry, importedVersion, s)}',
                key: ValueKey<String>('rules_official_history_$i'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          );
        }
      }
    }

    if (installed &&
        !staleOfficial &&
        widget.gateway is OfficialArchiveGateway &&
        _officialArchives.isNotEmpty) {
      children.add(
        Row(
          children: <Widget>[
            TextButton(
              key: const ValueKey<String>('rules_official_archives_toggle'),
              onPressed: () => setState(
                () => _officialArchivesExpanded = !_officialArchivesExpanded,
              ),
              child: Text(s.rulesOfficialArchivesTitle),
            ),
            Icon(
              _officialArchivesExpanded ? Icons.expand_less : Icons.expand_more,
              size: Tokens.iconSm,
            ),
          ],
        ),
      );
      if (_officialArchivesExpanded) {
        for (final archive in _officialArchives) {
          final isCurrent =
              importedVersion > 0 && archive.version == importedVersion;
          children.add(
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
                          s.rulesOfficialArchiveVersion('${archive.version}'),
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
                    onPressed: busy || isCurrent
                        ? null
                        : () => unawaited(
                            _confirmOfficialRestore(
                              scheduler,
                              importedVersion,
                              archive,
                            ),
                          ),
                    child: Text(
                      isCurrent
                          ? s.rulesOfficialArchiveCurrent
                          : s.rulesOfficialRestoreAction,
                    ),
                  ),
                ],
              ),
            ),
          );
        }
      }
    }

    children.add(
      Row(
        children: <Widget>[
          TextButton(
            key: const ValueKey<String>('rules_official_details_toggle'),
            onPressed: () => setState(
              () => _officialDetailsExpanded = !_officialDetailsExpanded,
            ),
            child: Text(
              _officialDetailsExpanded
                  ? s.rulesOfficialDetailsHide
                  : s.rulesOfficialDetailsToggle,
            ),
          ),
        ],
      ),
    );
    if (_officialDetailsExpanded) {
      children.addAll(_rulesPrivacyDetailsChildren(s));
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          s.rulesOfficialDiagnosticsTitle,
          style: theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      );
      if (lastError.isNotEmpty) {
        children.add(
          Text(
            s.rulesOfficialDiagnosticsErrorCode(lastError),
            key: const ValueKey<String>('rules_official_diag_error_code'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
      if (latest != null &&
          latest.errorCode.isNotEmpty &&
          latest.errorCode != lastError) {
        children.add(
          Text(
            s.rulesOfficialDiagnosticsErrorCode(latest.errorCode),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
      if (latestSourceHost.isNotEmpty) {
        children.add(
          Text(
            s.rulesOfficialDiagnosticsSourceHost(latestSourceHost),
            key: const ValueKey<String>('rules_official_diag_source_host'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
      if (latestVisited.isNotEmpty) {
        children.add(
          Text(
            s.rulesOfficialDiagnosticsVisitedHosts(latestVisited.join(', ')),
            key: const ValueKey<String>('rules_official_diag_visited_hosts'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }
    if (loadResult?.corrupt == true) {
      children.add(const SizedBox(height: Tokens.s8));
      children.add(
        Text(
          s.rulesStateCorruptNotice,
          key: const ValueKey<String>('rules_official_corrupt_notice'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }

    return AppCard(
      key: const ValueKey<String>('official_rules_card'),
      margin: const EdgeInsets.only(bottom: Tokens.s12),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _introCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final gateOn = NetworkGate.instance.enabled;
    final consentOk = _rulesConsentActive;
    final blockedCode = _rulesConsentBlockedCode();
    return AppCard(
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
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
                onPressed: gateOn && consentOk
                    ? () => unawaited(_importFromLink())
                    : null,
                icon: const Icon(Icons.link_outlined, size: Tokens.iconMd),
                label: Text(s.autoSubImportLink),
              ),
            ],
          ),
          if (gateOn && !consentOk && blockedCode.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s8),
            Text(
              subscriptionErrorText(blockedCode, s),
              key: const ValueKey<String>('auto_sub_link_disabled_reason'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: Tokens.s8),
          Text(
            s.autoSubSourcePriorityBackupNote,
            key: const ValueKey<String>('auto_sub_source_priority_note'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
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
                          enabled:
                              NetworkGate.instance.enabled &&
                              _rulesConsentActive,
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
          if (_scheduler != null && !corrupt && entry.id != null) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.rulesOfficialSubAutoUpdate,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Switch(
                  key: ValueKey<String>(
                    'auto_sub_auto_update_${entry.fileKey}',
                  ),
                  value:
                      _scheduler!.state
                          ?.subscriptionFor(entry.id!)
                          .autoUpdate ??
                      true,
                  onChanged: (bool v) =>
                      unawaited(_setSubscriptionAutoUpdate(entry.id!, v)),
                ),
              ],
            ),
          ],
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
    final guard = _manualConsentGuard();
    if (guard != null) {
      final block = await guard();
      if (!mounted) return;
      if (block != null) {
        _toast(subscriptionErrorText(block, s));
        return;
      }
    }
    setState(() => _busyKeys.add(entry.fileKey));
    try {
      final raw = widget.gateway;
      final SubscriptionUpdateResult result;
      if (guard != null && raw is ConsentAwareUpdateGateway) {
        final ConsentAwareUpdateGateway consentGateway =
            raw as ConsentAwareUpdateGateway;
        result = await consentGateway.updateSubscriptionWithConsent(
          entry,
          confirmAnchor: _confirmAnchor,
          consentGuard: guard,
        );
      } else {
        result = await widget.gateway.updateSubscription(
          entry,
          confirmAnchor: _confirmAnchor,
        );
      }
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
            code == 'network_disabled' ||
                    code == 'withdrawn' ||
                    code == 'not_agreed'
                ? subscriptionErrorText(code, s)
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
        code == 'network_disabled' ||
                code == 'withdrawn' ||
                code == 'not_agreed'
            ? subscriptionErrorText(code, s)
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
    if (parsed.id == kOfficialPackId) {
      return _ImportSubmit.error(s.autoSubOfficialConflict);
    }
    SubscriptionEntry? existing = _findExisting(parsed.id);
    var forceUpdate = false;
    if (existing != null) {
      final precheck = _duplicatePrecheck(
        existing: existing,
        incomingId: parsed.id,
        incomingKind: 'file',
        incomingUrl: null,
      );
      if (precheck == 'official_id_source_conflict') {
        return _ImportSubmit.error(s.autoSubOfficialConflict);
      }
      if (precheck != null) {
        return _ImportSubmit.error(s.autoSubDuplicateCrossSource);
      }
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
    final guard = _manualConsentGuard();
    if (guard != null) {
      final block = await guard();
      if (!mounted) return;
      if (block != null) {
        _toast(subscriptionErrorText(block, s));
        return;
      }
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
    final guard = _manualConsentGuard();
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const _ImportSubmit.stay();
      if (block != null) {
        return _ImportSubmit.error(subscriptionErrorText(block, s));
      }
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
      final raw = widget.gateway;
      if (guard != null && raw is ConsentAwareUpdateGateway) {
        final ConsentAwareUpdateGateway consentGateway =
            raw as ConsentAwareUpdateGateway;
        parsed = await consentGateway.fetchLinkPackWithConsent(
          url,
          consentGuard: guard,
        );
      } else {
        parsed = await widget.gateway.fetchLinkPack(url);
      }
    } catch (e) {
      return _ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
    if (!mounted) return const _ImportSubmit.stay();
    if (!NetworkGate.instance.enabled) {
      return _ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const _ImportSubmit.stay();
      if (block != null) {
        return _ImportSubmit.error(subscriptionErrorText(block, s));
      }
    }
    if (parsed.id == kOfficialPackId && !isKnownOfficialSourceUrl(url)) {
      return _ImportSubmit.error(s.autoSubOfficialConflict);
    }
    SubscriptionEntry? existing = _findExisting(parsed.id);
    var forceUpdate = false;
    if (existing != null) {
      final precheck = _duplicatePrecheck(
        existing: existing,
        incomingId: parsed.id,
        incomingKind: 'link',
        incomingUrl: url,
      );
      if (precheck == 'official_id_source_conflict') {
        return _ImportSubmit.error(s.autoSubOfficialConflict);
      }
      if (precheck != null) {
        return _ImportSubmit.error(s.autoSubDuplicateCrossSource);
      }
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
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const _ImportSubmit.stay();
      if (block != null) {
        return _ImportSubmit.error(subscriptionErrorText(block, s));
      }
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

/// 展示版本化规则联网说明弹窗；返回 true=同意并继续，false=暂不同意。
///
/// 首页只用日常语言写清关键事实；host/缓存/请求头等细节仅在可展开区域显示。
Future<bool> showRulesConsentDialog(BuildContext context) async {
  final agreed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (BuildContext _) => const _RulesConsentDialog(),
  );
  return agreed ?? false;
}

List<Widget> _rulesPrivacyDetailsChildren(RstarStrings s) {
  const small = TextStyle(fontSize: 12);
  return <Widget>[
    Text(
      s.rulesOfficialSourceDetailsTitle,
      style: small.copyWith(fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: 4),
    Text(s.rulesOfficialMirrorListTitle, style: small),
    for (var i = 0; i < kOfficialFeedUrls.length; i++)
      Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          '${i + 1}. ${kOfficialFeedUrls[i]}',
          key: ValueKey<String>('rules_official_mirror_$i'),
          style: small,
        ),
      ),
    const SizedBox(height: 6),
    Text(s.rulesOfficialCacheNote, style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialRequestNote, style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialRequestNoIds, style: small),
    const SizedBox(height: 4),
    Text(
      'User-Agent: $kRulesFeedUserAgent',
      key: const ValueKey<String>('rules_official_user_agent'),
      style: small,
    ),
    Text('Accept: $kRulesFeedAccept', style: small),
    const SizedBox(height: 4),
    Text(s.rulesOfficialStorageNote, style: small),
  ];
}

class _RulesConsentDialog extends StatefulWidget {
  const _RulesConsentDialog();

  @override
  State<_RulesConsentDialog> createState() => _RulesConsentDialogState();
}

class _RulesConsentDialogState extends State<_RulesConsentDialog> {
  bool _details = false;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    return AlertDialog(
      key: const ValueKey<String>('rules_consent_dialog'),
      scrollable: true,
      title: Text(s.rulesConsentTitle),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(s.rulesConsentSummary),
            const SizedBox(height: 8),
            Text(s.rulesStopSemantics),
            const SizedBox(height: 8),
            Text(
              s.rulesConsentThirdPartyNotice,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            TextButton(
              key: const ValueKey<String>('rules_consent_details_toggle'),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, Tokens.touchTarget),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => setState(() => _details = !_details),
              child: Text(
                _details
                    ? s.rulesOfficialDetailsHide
                    : s.rulesOfficialDetailsToggle,
              ),
            ),
            if (_details) ..._rulesPrivacyDetailsChildren(s),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('rules_consent_decline'),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s.rulesConsentDecline),
        ),
        FilledButton(
          key: const ValueKey<String>('rules_consent_agree'),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s.rulesConsentAgree),
        ),
      ],
    );
  }
}
