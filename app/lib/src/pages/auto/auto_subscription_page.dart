// 规则管理页「订阅」页签（ADR-0082 §2.5/§5）。
//
// 列表一行一订阅：合法官方置顶、其余有效按导入序、损坏项最后；右侧显式放
// 检查更新与上次成功时间，复杂配置下沉到订阅二级页。导入成功后留在订阅页并
// 由父页标脏应用页签；同意/拒绝/撤回按状态矩阵分流。
library;

export 'auto_subscription_sheets.dart' show showRulesConsentDialog;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../network_control_page.dart';
import 'auto_app_aggregator.dart';
import 'auto_feed_defaults.dart';
import 'auto_rules_fetch.dart';
import 'auto_subscription_detail_page.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_parser.dart';
import 'auto_subscription_sheets.dart';
import 'official_seed_bootstrap.dart';
import 'rules_feed_scheduler.dart';

/// 规则管理页「订阅」页签。
class AutoSubscriptionTab extends StatefulWidget {
  /// 创建订阅页签。
  const AutoSubscriptionTab({
    super.key,
    required this.gateway,
    required this.onImported,
    required this.onChanged,
    this.scheduler,
    this.rulesSnapshot,
    this.onOpenAppDetail,
    this.onOpenSubscriptionDetail,
  });

  /// 订阅数据与写入边界。
  final AutoSubscriptionGateway gateway;

  /// 规则联网调度器（仅测试注入；null 时真实网关复用进程单例）。
  final RulesFeedScheduler? scheduler;

  /// 导入成功：留在订阅页并通知父页标脏应用页签。
  final Future<void> Function() onImported;

  /// 启停/删除/更新/改名后通知父页（应用页下次进入刷新）。
  final VoidCallback onChanged;

  /// 父页聚合快照：订阅二级页按 `allSources.packId` 过滤适用应用。
  final AutoRulesSnapshot? rulesSnapshot;

  /// 从订阅二级页打开 App 详情（父页负责防循环路由与返回刷新）。
  final Future<void> Function(
    AggregatedRuleApp group, {
    required bool fromSubDetail,
  })?
  onOpenAppDetail;

  /// 打开订阅二级页（父页接线时由父页负责路由与返回刷新）。
  final Future<void> Function(
    SubscriptionEntry entry, {
    required bool fromAppDetail,
  })?
  onOpenSubscriptionDetail;

  @override
  State<AutoSubscriptionTab> createState() => AutoSubscriptionTabState();
}

/// 订阅页签公开状态：供父页 AppBar `+` 委托打开导入选择。
class AutoSubscriptionTabState extends State<AutoSubscriptionTab> {
  List<SubscriptionEntry>? _entries;
  String? _loadError;
  bool _refreshing = false;
  bool _refreshQueued = false;
  Completer<void>? _loadIdle;
  bool _waitingForSeedRetry = false;
  final Set<String> _checkingKeys = <String>{};
  final Map<String, String> _lastErrors = <String, String>{};
  List<String> _warnings = const <String>[];
  RulesFeedScheduler? _scheduler;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onNetworkGateChanged);
    _initScheduler();
    final scheduler = _scheduler;
    if (scheduler != null) {
      unawaited(_ensureOfficialSeed(scheduler));
    }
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
      // 状态文件不可用时回落默认值；列表仍可展示并回落到条目时间。
    }
    if (mounted) setState(() {});
  }

  void _onSchedulerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_waitingForSeedRetry) {
      _scheduler?.removeListener(_onSchedulerIdleForSeed);
      _waitingForSeedRetry = false;
    }
    _scheduler?.removeListener(_onSchedulerChanged);
    NetworkGate.instance.removeListener(_onNetworkGateChanged);
    super.dispose();
  }

  void _onNetworkGateChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _ensureOfficialSeed(RulesFeedScheduler scheduler) async {
    if (!mounted) return;
    OfficialSeedBootstrapResult result;
    try {
      result = await scheduler.ensureOfficialSeedInstalled();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    if (result.outcome == OfficialSeedBootstrapOutcome.busy) {
      _waitForSchedulerIdleThenRetrySeed(scheduler);
      return;
    }
    await _load(silent: true);
    if (!mounted) return;
    widget.onChanged();
  }

  void _waitForSchedulerIdleThenRetrySeed(RulesFeedScheduler scheduler) {
    if (_waitingForSeedRetry || !mounted) return;
    if (!scheduler.isBusy) {
      unawaited(_ensureOfficialSeed(scheduler));
      return;
    }
    _waitingForSeedRetry = true;
    scheduler.addListener(_onSchedulerIdleForSeed);
  }

  void _onSchedulerIdleForSeed() {
    final scheduler = _scheduler;
    if (scheduler == null) return;
    if (scheduler.isBusy) return;
    scheduler.removeListener(_onSchedulerIdleForSeed);
    _waitingForSeedRetry = false;
    if (!mounted) return;
    unawaited(_ensureOfficialSeed(scheduler));
  }

  Future<void> _load({bool silent = false}) async {
    if (_refreshing) {
      _refreshQueued = true;
      return _loadIdle?.future ?? Future<void>.value();
    }
    _refreshing = true;
    final idle = Completer<void>();
    _loadIdle = idle;
    try {
      var first = true;
      do {
        _refreshQueued = false;
        if (mounted) {
          setState(() {
            if (first && _entries == null) _loadError = null;
          });
        }
        await _loadOnce(silent: silent);
        first = false;
      } while (_refreshQueued && mounted);
    } finally {
      _refreshing = false;
      if (identical(_loadIdle, idle)) _loadIdle = null;
      if (mounted) setState(() {});
      if (!idle.isCompleted) idle.complete();
    }
  }

  Future<void> _loadOnce({required bool silent}) async {
    try {
      final list = await widget.gateway.listSubscriptions();
      if (!mounted) return;
      setState(() {
        _entries = list;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      final s = stringsOf(context);
      setState(() {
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

  void _openNetworkControlPage() {
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => const NetworkControlPage(),
      ),
    );
  }

  void _promptNetworkOff() {
    if (!mounted) return;
    final s = stringsOf(context);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(s.autoSubErrorNetworkDisabled),
          action: SnackBarAction(
            label: s.autoSubGoNetworkControl,
            onPressed: _openNetworkControlPage,
          ),
        ),
      );
  }

  /// 父页/二级页返回后刷新订阅快照。
  Future<void> refresh() => _load(silent: true);

  /// 由父页 AppBar `+` 按钮调用：弹出导入选择表并按需分流。
  Future<void> openAddSheet() async {
    if (!mounted) return;
    final action = await showImportChoiceSheet(context);
    if (!mounted) return;
    if (action == 'file') {
      await _importFromFile();
    } else if (action == 'link') {
      await _importFromLink();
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
                  onPressed: _openNetworkControlPage,
                  child: Text(s.autoSubGoNetworkControl),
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
    final ordered = _orderedEntries(entries);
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
          if (entries.isEmpty)
            _emptyState(context, s)
          else ...<Widget>[
            if (_warnings.isNotEmpty) ...<Widget>[
              _warningCard(context, s.autoSubWarnings(_warnings.join('; '))),
              const SizedBox(height: Tokens.s12),
            ],
            SectionHeader(s.autoSubSectionImported),
            AppCard(
              padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
              child: Column(
                children: <Widget>[
                  for (var i = 0; i < ordered.length; i++) ...<Widget>[
                    if (i > 0)
                      Divider(
                        height: Tokens.borderWidth,
                        thickness: Tokens.borderWidth,
                        color: Tokens.hairlineOf(context),
                      ),
                    _entryRow(context, s, ordered[i]),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<SubscriptionEntry> _orderedEntries(List<SubscriptionEntry> entries) {
    final legalOfficial = <SubscriptionEntry>[];
    final validOther = <SubscriptionEntry>[];
    final corrupt = <SubscriptionEntry>[];
    for (final entry in entries) {
      if (!entry.valid) {
        corrupt.add(entry);
      } else if (entry.id == kOfficialPackId &&
          isOfficialSubscription(entry.id, entry.sourceUrl)) {
        legalOfficial.add(entry);
      } else {
        validOther.add(entry);
      }
    }
    int byImport(SubscriptionEntry a, SubscriptionEntry b) {
      final byTime = a.importedAtMs.compareTo(b.importedAtMs);
      if (byTime != 0) return byTime;
      return (a.id ?? '').compareTo(b.id ?? '');
    }

    legalOfficial.sort(byImport);
    validOther.sort(byImport);
    corrupt.sort((SubscriptionEntry a, SubscriptionEntry b) {
      return a.fileKey.compareTo(b.fileKey);
    });
    return <SubscriptionEntry>[...legalOfficial, ...validOther, ...corrupt];
  }

  Widget _emptyState(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: Tokens.s24),
        EmptyState(
          illustration: Icon(
            Icons.extension_outlined,
            size: Tokens.iconEmpty,
            color: theme.colorScheme.outline,
          ),
          message: s.autoSubEmpty,
        ),
        const SizedBox(height: Tokens.s16),
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          alignment: WrapAlignment.center,
          children: <Widget>[
            FilledButton.tonalIcon(
              key: const ValueKey<String>('auto_sub_import_file'),
              onPressed: () => unawaited(_importFromFile()),
              icon: const Icon(Icons.file_open_outlined, size: Tokens.iconMd),
              label: Text(s.autoSubImportFileLocal),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('auto_sub_import_link'),
              onPressed: () => unawaited(_importFromLink()),
              icon: const Icon(Icons.link_outlined, size: Tokens.iconMd),
              label: Text(s.autoSubImportLink),
            ),
          ],
        ),
        const SizedBox(height: Tokens.s24),
        Center(
          child: TextButton(
            key: const ValueKey<String>('auto_sub_empty_settings_link'),
            onPressed: () => unawaited(
              showRuleNetworkSettingsSheet(
                context,
                scheduler: _scheduler,
                onChanged: () {
                  if (mounted) setState(() {});
                  widget.onChanged();
                },
              ),
            ),
            child: Text(s.autoSubEmptySettingsLink),
          ),
        ),
      ],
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

  bool _isLegalOfficial(SubscriptionEntry entry) =>
      entry.valid &&
      entry.id == kOfficialPackId &&
      isOfficialSubscription(entry.id, entry.sourceUrl);

  String? _stateLastError(SubscriptionEntry entry) {
    final scheduler = _scheduler;
    final state = scheduler?.state;
    if (state == null) return null;
    if (_isLegalOfficial(entry)) {
      final code = state.lastErrorCode.trim();
      return code.isEmpty ? null : code;
    }
    final id = entry.id;
    if (id == null) return null;
    final code = state.subscriptions[id]?.lastErrorCode.trim() ?? '';
    return code.isEmpty ? null : code;
  }

  String _timeText(SubscriptionEntry entry, RstarStrings s) {
    final legalOfficial = _isLegalOfficial(entry);
    var ms = 0;
    final scheduler = _scheduler;
    final state = scheduler?.state;
    if (state != null) {
      if (legalOfficial) {
        ms = state.official.lastSuccessMs;
      } else if (entry.id != null) {
        ms = state.subscriptions[entry.id!]?.lastSuccessMs ?? 0;
      }
    }
    if (ms <= 0) ms = entry.updatedAtMs;
    final base = ms <= 0
        ? s.autoSubNeverUpdated
        : s.autoSubLastUpdate(formatSubscriptionTimestamp(ms));
    final failed =
        _lastErrors.containsKey(entry.fileKey) ||
        _stateLastError(entry) != null;
    return failed ? '$base · ${s.autoSubCheckFailedShort}' : base;
  }

  Widget _entryRow(
    BuildContext context,
    RstarStrings s,
    SubscriptionEntry entry,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final corrupt = !entry.valid;
    final legalOfficial = _isLegalOfficial(entry);
    final conflictOfficial =
        entry.valid && entry.id == kOfficialPackId && !legalOfficial;
    final checking = _checkingKeys.contains(entry.fileKey);
    final canCheck =
        !corrupt && (legalOfficial || entryHasUpdateAddress(entry));
    final gateOn = NetworkGate.instance.enabled;
    final media = MediaQuery.of(context);
    final compact =
        media.size.width < 360 ||
        MediaQuery.textScalerOf(context).scale(1) >= 1.8;
    final title = corrupt ? s.autoSubCorrupt : entry.displayName;
    final sourceLabel = subscriptionSourceLabel(entry, s);
    final errorCode = _lastErrors[entry.fileKey] ?? _stateLastError(entry);
    final timeText = canCheck ? _timeText(entry, s) : '';

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                color: corrupt ? scheme.error : null,
              ),
            ),
            if (legalOfficial)
              Container(
                key: ValueKey<String>('auto_sub_official_tag_${entry.fileKey}'),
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
        if (corrupt)
          Text(
            subscriptionErrorText(entry.errorCode, s),
            key: ValueKey<String>('auto_sub_corrupt_reason_${entry.fileKey}'),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
          )
        else ...<Widget>[
          Text(
            s.autoSubRowSummary(entry.version, entry.appCount, entry.ruleCount),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (sourceLabel.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              sourceLabel,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (conflictOfficial) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.autoSubConflictDeleteHint,
              key: ValueKey<String>('auto_sub_conflict_hint_${entry.fileKey}'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          if (errorCode != null && errorCode.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              s.autoSubStatusLastError(subscriptionErrorText(errorCode, s)),
              key: ValueKey<String>('auto_sub_last_error_${entry.fileKey}'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ],
          if (canCheck && compact) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Text(
              timeText,
              key: ValueKey<String>('auto_sub_time_${entry.fileKey}'),
              style: theme.textTheme.bodySmall?.copyWith(
                color:
                    (_lastErrors.containsKey(entry.fileKey) ||
                        _stateLastError(entry) != null)
                    ? scheme.error
                    : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ],
    );

    final Widget? trailing = canCheck
        ? _checkControl(
            context,
            s,
            entry,
            checking: checking,
            gateOn: gateOn,
            compact: compact,
            timeText: timeText,
          )
        : null;

    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: ValueKey<String>('auto_sub_row_${entry.fileKey}'),
        onTap: () => unawaited(_openDetail(entry)),
        borderRadius: Tokens.br8,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Tokens.s8,
              vertical: Tokens.s12,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const SizedBox(width: Tokens.s4),
                Expanded(child: body),
                if (trailing != null) ...<Widget>[
                  const SizedBox(width: Tokens.s8),
                  trailing,
                ],
                const SizedBox(width: Tokens.s4),
                Padding(
                  padding: const EdgeInsets.only(top: Tokens.s4),
                  child: Icon(
                    Icons.chevron_right,
                    size: Tokens.iconMd,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _checkControl(
    BuildContext context,
    RstarStrings s,
    SubscriptionEntry entry, {
    required bool checking,
    required bool gateOn,
    required bool compact,
    required String timeText,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final disabledColor = scheme.onSurface.withValues(
      alpha: Tokens.alphaDisabled,
    );
    final semanticLabel = checking
        ? s.rulesOfficialUpdating
        : (gateOn
              ? s.rulesOfficialCheckUpdate
              : '${s.rulesOfficialCheckUpdate} ${s.autoSubNetworkOffShort}');
    final onPressed = checking
        ? null
        : () {
            if (!gateOn) {
              _promptNetworkOff();
              return;
            }
            unawaited(_runUpdate(entry));
          };
    if (compact) {
      return Semantics(
        button: true,
        label: semanticLabel,
        child: Tooltip(
          message: semanticLabel,
          child: SizedBox(
            width: Tokens.touchTarget,
            height: Tokens.touchTarget,
            child: IconButton(
              key: ValueKey<String>('auto_sub_check_btn_${entry.fileKey}'),
              onPressed: onPressed,
              color: gateOn ? scheme.primary : disabledColor,
              icon: checking
                  ? const SizedBox(
                      width: Tokens.iconMd,
                      height: Tokens.iconMd,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
            ),
          ),
        ),
      );
    }
    final failed =
        _lastErrors.containsKey(entry.fileKey) ||
        _stateLastError(entry) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Semantics(
          button: true,
          label: semanticLabel,
          child: SizedBox(
            height: Tokens.touchTarget,
            child: OutlinedButton(
              key: ValueKey<String>('auto_sub_check_btn_${entry.fileKey}'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, Tokens.touchTarget),
                padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                foregroundColor: gateOn ? null : disabledColor,
                side: gateOn ? null : BorderSide(color: disabledColor),
              ),
              onPressed: onPressed,
              child: checking
                  ? const SizedBox(
                      width: Tokens.iconMd,
                      height: Tokens.iconMd,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(s.rulesOfficialCheckUpdate),
            ),
          ),
        ),
        const SizedBox(height: Tokens.s4),
        Text(
          timeText,
          key: ValueKey<String>('auto_sub_time_${entry.fileKey}'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: failed ? scheme.error : scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Future<void> _openDetail(SubscriptionEntry entry) async {
    final callback = widget.onOpenSubscriptionDetail;
    if (callback != null) {
      await callback(entry, fromAppDetail: false);
      if (!mounted) return;
      await _load(silent: true);
      return;
    }
    final snapshot = widget.rulesSnapshot;
    final id = entry.id;
    final applicableApps = snapshot == null || id == null
        ? const <AggregatedRuleApp>[]
        : snapshot.groups
              .where(
                (AggregatedRuleApp g) => g.allSources.any(
                  (AggregatedRuleSource s) => s.packId == id,
                ),
              )
              .toList(growable: false);
    final openApp = widget.onOpenAppDetail;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => AutoSubscriptionDetailPage(
          gateway: widget.gateway,
          scheduler: _scheduler,
          entry: entry,
          applicableApps: applicableApps,
          fromAppDetail: false,
          onOpenAppDetail: openApp == null
              ? null
              : (AggregatedRuleApp group) =>
                    openApp(group, fromSubDetail: true),
        ),
      ),
    );
    if (!mounted) return;
    await _load(silent: true);
  }

  ConsentGuard? _manualConsentGuard() {
    final scheduler = _scheduler;
    if (scheduler == null) return null;
    return scheduler.createConsentGuard();
  }

  Future<bool> _ensureConsentForCheckOrLink() async {
    final scheduler = _scheduler;
    if (scheduler == null) return true;
    final state = await scheduler.ensureLoaded();
    if (!mounted) return false;
    if (state.hasCurrentConsent) return true;
    if (!NetworkGate.instance.enabled) {
      _promptNetworkOff();
      return false;
    }
    final agree = await showRulesConsentDialog(context);
    if (!mounted) return false;
    if (!NetworkGate.instance.enabled) {
      _promptNetworkOff();
      return false;
    }
    if (agree) {
      await scheduler.acceptConsent(triggerImport: false);
      if (!mounted) return false;
      final current = scheduler.state;
      return NetworkGate.instance.enabled &&
          current != null &&
          current.hasCurrentConsent;
    }
    final decision = scheduler.state?.consentDecision ?? state.consentDecision;
    if (decision != 'withdrawn') {
      await scheduler.declineConsent();
    }
    if (mounted) setState(() {});
    return false;
  }

  Future<void> _runUpdate(SubscriptionEntry entry) async {
    if (_checkingKeys.contains(entry.fileKey)) return;
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _promptNetworkOff();
      return;
    }
    final scheduler = _scheduler;
    if (scheduler != null) {
      final ok = await _ensureConsentForCheckOrLink();
      if (!ok || !mounted) return;
      if (!NetworkGate.instance.enabled) {
        _promptNetworkOff();
        return;
      }
    }
    setState(() {
      _checkingKeys.add(entry.fileKey);
      _lastErrors.remove(entry.fileKey);
    });
    try {
      if (scheduler != null) {
        if (_isLegalOfficial(entry)) {
          final result = await scheduler.checkOfficial(manual: true);
          if (!mounted) return;
          switch (result.outcome) {
            case 'imported':
            case 'updated':
              setState(() => _lastErrors.remove(entry.fileKey));
              _toast(s.autoSubUpdated);
              widget.onChanged();
              await _load(silent: true);
            case 'up_to_date':
              setState(() => _lastErrors.remove(entry.fileKey));
              _toast(s.autoSubCheckUpdateUpToDate);
              await _load(silent: true);
            case 'failed':
              final code = result.errorCode ?? 'storage_error';
              setState(() => _lastErrors[entry.fileKey] = code);
              _toast(s.autoSubUpdateFailed);
            case 'network_disabled':
            case 'withdrawn':
            case 'not_agreed':
              _toast(subscriptionErrorText(result.outcome, s));
            case 'busy':
              break;
          }
        } else {
          final result = await scheduler.checkThirdParty(
            entry,
            confirmAnchor: _confirmAnchor,
          );
          if (!mounted) return;
          switch (result.outcome) {
            case UpdateOutcome.upToDate:
              setState(() => _lastErrors.remove(entry.fileKey));
              _toast(s.autoSubCheckUpdateUpToDate);
              await _load(silent: true);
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
              if (code == 'busy') break;
              if (code == 'network_disabled' ||
                  code == 'withdrawn' ||
                  code == 'not_agreed') {
                _toast(subscriptionErrorText(code, s));
                break;
              }
              setState(() => _lastErrors[entry.fileKey] = code);
              _toast(s.autoSubUpdateFailed);
          }
        }
        return;
      }
      // 无调度器（例如未注入的测试替身）时保持直接网关更新行为。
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
          if (code == 'network_disabled' ||
              code == 'withdrawn' ||
              code == 'not_agreed') {
            _toast(subscriptionErrorText(code, s));
            break;
          }
          setState(() => _lastErrors[entry.fileKey] = code);
          _toast(s.autoSubUpdateFailed);
      }
    } catch (e) {
      if (!mounted) return;
      final code = errorCodeOf(e);
      if (code == 'network_disabled' ||
          code == 'withdrawn' ||
          code == 'not_agreed') {
        _toast(subscriptionErrorText(code, s));
      } else {
        setState(() => _lastErrors[entry.fileKey] = code);
        _toast(s.autoSubUpdateFailed);
      }
    } finally {
      if (mounted) setState(() => _checkingKeys.remove(entry.fileKey));
    }
  }

  Future<bool> _confirmAnchor(UpdateAnchorPrompt prompt) async {
    if (!mounted) return false;
    return confirmAnchorPromptDialog(context, prompt);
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
      builder: (BuildContext sheetContext) => FileImportSheet(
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

  Future<ImportSubmit> _submitFileImport({
    required ParsedPack parsed,
    required String fileName,
    required String initialName,
    required String rawName,
  }) async {
    final s = stringsOf(context);
    final trimmed = rawName.trim();
    if (trimmed.isNotEmpty && trimmed.runes.length > 40) {
      return ImportSubmit.error(s.autoSubInvalidName);
    }
    final displayName = trimmed.isEmpty || trimmed == initialName
        ? null
        : trimmed;
    if (parsed.id == kOfficialPackId) {
      return ImportSubmit.error(s.autoSubOfficialConflict);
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
        return ImportSubmit.error(s.autoSubOfficialConflict);
      }
      if (precheck != null) {
        return ImportSubmit.error(s.autoSubDuplicateCrossSource);
      }
      final ok = await confirmDuplicateImportDialog(context, existing.version);
      if (!ok) return const ImportSubmit.stay();
      if (parsed.version <= existing.version) {
        return ImportSubmit.error(
          subscriptionErrorText('version_not_advanced', s),
        );
      }
      forceUpdate = true;
    }
    if (!mounted) return const ImportSubmit.stay();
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
      return const ImportSubmit.done();
    } catch (e) {
      return ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
  }

  Future<void> _importFromLink() async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _promptNetworkOff();
      return;
    }
    final scheduler = _scheduler;
    if (scheduler != null) {
      final ok = await _ensureConsentForCheckOrLink();
      if (!ok || !mounted) return;
    }
    if (!NetworkGate.instance.enabled) {
      _promptNetworkOff();
      return;
    }
    final imported = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) =>
          LinkImportSheet(onSubmit: _submitLinkImport),
    );
    if (imported == true && mounted) {
      await _load(silent: true);
      if (!mounted) return;
      _toast(s.autoSubImported);
      await widget.onImported();
    }
  }

  Future<ImportSubmit> _submitLinkImport(String rawName, String rawUrl) async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      return ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    final guard = _manualConsentGuard();
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const ImportSubmit.stay();
      if (block != null) {
        return ImportSubmit.error(subscriptionErrorText(block, s));
      }
    }
    final url = rawUrl.trim();
    if (!isValidHttpsUrl(url)) {
      return ImportSubmit.error(s.autoSubInvalidUrl);
    }
    final name = rawName.trim();
    if (name.isNotEmpty && name.runes.length > 40) {
      return ImportSubmit.error(s.autoSubInvalidName);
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
      return ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
    if (!mounted) return const ImportSubmit.stay();
    if (!NetworkGate.instance.enabled) {
      return ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const ImportSubmit.stay();
      if (block != null) {
        return ImportSubmit.error(subscriptionErrorText(block, s));
      }
    }
    if (parsed.id == kOfficialPackId && !isKnownOfficialSourceUrl(url)) {
      return ImportSubmit.error(s.autoSubOfficialConflict);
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
        return ImportSubmit.error(s.autoSubOfficialConflict);
      }
      if (precheck != null) {
        return ImportSubmit.error(s.autoSubDuplicateCrossSource);
      }
      final ok = await confirmDuplicateImportDialog(context, existing.version);
      if (!ok) return const ImportSubmit.stay();
      if (parsed.version <= existing.version) {
        return ImportSubmit.error(
          subscriptionErrorText('version_not_advanced', s),
        );
      }
      forceUpdate = true;
    }
    if (!mounted) return const ImportSubmit.stay();
    if (!NetworkGate.instance.enabled) {
      return ImportSubmit.error(s.autoSubErrorNetworkDisabled);
    }
    if (guard != null) {
      final block = await guard();
      if (!mounted) return const ImportSubmit.stay();
      if (block != null) {
        return ImportSubmit.error(subscriptionErrorText(block, s));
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
      return const ImportSubmit.done();
    } catch (e) {
      return ImportSubmit.error(subscriptionErrorText(errorCodeOf(e), s));
    }
  }
}
