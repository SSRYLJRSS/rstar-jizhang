// 自动记账规则管理页：应用聚合页签与订阅页签共用底部导航和 IndexedStack。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/responsive_body.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../network_gate.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import 'auto_app_aggregator.dart';
import 'auto_app_names.dart';
import 'auto_feed_defaults.dart';
import 'auto_rule_detail_page.dart';
import 'auto_rules_fetch.dart';
import 'auto_rules_gateway.dart';
import 'auto_scene_names.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_page.dart';
import 'auto_subscription_parser.dart';
import 'rules_feed_scheduler.dart';

const List<String> _kCoreAppKeys = <String>[
  'alipay',
  'wechat',
  'jd',
  'taobao',
  'meituan',
];

/// 自动记账规则管理页。
class AutoRulesPage extends StatefulWidget {
  /// 创建规则管理页。
  ///
  /// [rulesGateway]/[subscriptionGateway] 仅供测试注入；null 用真实实现。
  /// [initialTab] 为初始页签（0 应用 / 1 订阅；越界钳到 0..1）。
  const AutoRulesPage({
    super.key,
    this.rulesGateway,
    this.subscriptionGateway,
    this.scheduler,
    this.initialTab = 0,
  });

  /// 规则目录/覆盖/已装检测网关。
  final AutoRulesGateway? rulesGateway;

  /// 订阅页签网关。
  final AutoSubscriptionGateway? subscriptionGateway;

  /// 规则联网调度器（仅测试注入；null 时订阅页签按网关类型自建/复用单例）。
  final RulesFeedScheduler? scheduler;

  /// 初始页签（0 = 应用，1 = 订阅）。
  final int initialTab;

  @override
  State<AutoRulesPage> createState() => _AutoRulesPageState();
}

class _AutoRulesPageState extends State<AutoRulesPage> {
  late final AutoRulesGateway _rulesGateway =
      widget.rulesGateway ?? BridgeAutoRulesGateway();
  late final AutoSubscriptionGateway _subscriptionGateway =
      widget.subscriptionGateway ?? BridgeAutoSubscriptionGateway();

  int _tab = 0;
  RuleCatalogDto? _catalog;
  InstalledMatchResult? _match;
  List<AggregatedRuleApp>? _groups;
  List<SubscriptionEntry> _entries = const <SubscriptionEntry>[];
  RuleSourcePreferenceDto _sourcePreferences = const RuleSourcePreferenceDto(
    preferred: <RuleSourcePreferenceItemDto>[],
    warnings: <String>[],
  );
  Set<String> _disabledKeys = <String>{};
  bool _canWriteDisabledKeys = false;
  Map<String, Uint8List> _icons = const <String, Uint8List>{};
  int _iconsGeneration = 0;
  int _subscriptionTabEpoch = 0;
  final Set<String> _pendingSwitchApps = <String>{};

  final TextEditingController _searchController = TextEditingController();
  bool _searchOpen = false;
  String _searchQuery = '';

  String? _loadError;
  bool _loading = false;
  bool _appsDirty = false;
  bool _queuedReload = false;
  bool _queuedForce = false;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, 1).toInt();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load(forceRefresh: true));
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load({bool forceRefresh = false, bool silent = false}) async {
    if (_loading) {
      _queuedReload = true;
      _queuedForce = _queuedForce || forceRefresh;
      return;
    }
    final hadData = _catalog != null;
    final iconsGeneration = ++_iconsGeneration;
    if (mounted) {
      setState(() {
        _loading = true;
        if (!hadData) _loadError = null;
      });
    }
    try {
      final strings = stringsOf(context);
      final catalog = await _rulesGateway.loadCatalog();
      final entries = await _subscriptionGateway.listSubscriptions();

      var sourcePreferences = _sourcePreferences;
      final rawGateway = _rulesGateway;
      if (rawGateway is RuleSourcePreferenceGateway) {
        final RuleSourcePreferenceGateway preferenceGateway =
            rawGateway as RuleSourcePreferenceGateway;
        sourcePreferences = await preferenceGateway.loadSourcePreferences();
      }

      var disabledKeys = _disabledKeys;
      final canWriteDisabled = rawGateway is AutoDisabledAppsGateway;
      if (rawGateway is AutoDisabledAppsGateway) {
        final AutoDisabledAppsGateway disabledGateway =
            rawGateway as AutoDisabledAppsGateway;
        disabledKeys = <String>{...await disabledGateway.loadDisabledAppKeys()};
      }

      final initialGroups = buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: sourcePreferences,
        disabledKeys: disabledKeys,
      );
      if (!mounted) return;
      final match = await _rulesGateway.matchInstalledApps(
        groups: initialGroups,
        strings: strings,
        forceRefresh: forceRefresh,
      );
      final groups = buildAggregatedRuleApps(
        catalog: catalog,
        entries: entries,
        sourcePreferences: sourcePreferences,
        disabledKeys: disabledKeys,
        match: match,
      );
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        _entries = entries;
        _match = match;
        _groups = groups;
        _sourcePreferences = sourcePreferences;
        _disabledKeys = disabledKeys;
        _canWriteDisabledKeys = canWriteDisabled;
        _pendingSwitchApps.clear();
        _loadError = null;
        _loading = false;
        _appsDirty = false;
      });
      unawaited(
        _loadIcons(
          groups,
          match,
          forceRefresh: forceRefresh,
          generation: iconsGeneration,
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!hadData) _loadError = stringsOf(context).loadFailed;
      });
      if (hadData && !silent) {
        _toast(stringsOf(context).loadFailed);
      }
    } finally {
      if (_queuedReload && mounted) {
        final force = _queuedForce;
        _queuedReload = false;
        _queuedForce = false;
        unawaited(_load(forceRefresh: force));
      }
    }
  }

  Future<void> _loadIcons(
    List<AggregatedRuleApp> groups,
    InstalledMatchResult match, {
    required bool forceRefresh,
    required int generation,
  }) async {
    Map<String, Uint8List> icons;
    try {
      icons = await _rulesGateway.loadAppIcons(
        groups: groups,
        match: match,
        forceRefresh: forceRefresh,
      );
    } catch (_) {
      icons = const <String, Uint8List>{};
    }
    if (!mounted || generation != _iconsGeneration) return;
    setState(() => _icons = icons);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _onTabSelected(int index) {
    if (index == _tab) return;
    setState(() => _tab = index);
    if (index == 0 && _appsDirty) {
      unawaited(_load(forceRefresh: true));
    }
  }

  void _onSubscriptionsChanged() {
    _appsDirty = true;
    unawaited(_load(forceRefresh: true, silent: true));
  }

  Future<void> _onImported() async {
    if (!mounted) return;
    setState(() {
      _tab = 0;
      _appsDirty = false;
      _subscriptionTabEpoch++;
    });
    await _load(forceRefresh: true);
  }

  Future<void> _openDetail(AggregatedRuleApp group) async {
    final match = _match;
    final installed =
        match != null && !match.failed && match.isInstalled(group.appKey);
    final status = match == null || match.failed
        ? null
        : match.apps[group.appKey];
    final result = await Navigator.of(context).push<AppDetailResult>(
      MaterialPageRoute<AppDetailResult>(
        builder: (BuildContext context) => AutoRuleDetailPage(
          gateway: _rulesGateway,
          group: group,
          installed: installed,
          installedStatus: status,
          overridesWarning: _catalog?.overrides.warning,
          sourcePreferences: _sourcePreferences,
          disabledKeys: _disabledKeys,
          fromSubDetail: false,
          onOpenSubscriptionDetail: null,
        ),
      ),
    );
    if (!mounted) return;
    if (result == AppDetailResult.openSubscriptions) {
      setState(() => _tab = 1);
    }
    await _load(forceRefresh: true);
  }

  Future<void> _toggleDisabledApp(AggregatedRuleApp group, bool enabled) async {
    if (_pendingSwitchApps.contains(group.appKey)) return;
    final gateway = _rulesGateway;
    if (gateway is! AutoDisabledAppsGateway) return;
    final AutoDisabledAppsGateway disabledGateway =
        gateway as AutoDisabledAppsGateway;
    setState(() => _pendingSwitchApps.add(group.appKey));
    try {
      final returned = await disabledGateway.setAppKeysEnabled(
        keys: group.switchKeys,
        enabled: enabled,
      );
      if (!mounted) return;
      final disabledKeys = <String>{...returned};
      final catalog = _catalog;
      final match = _match;
      if (catalog == null || match == null) {
        setState(() {
          _disabledKeys = disabledKeys;
          _pendingSwitchApps.remove(group.appKey);
        });
        return;
      }
      final groups = buildAggregatedRuleApps(
        catalog: catalog,
        entries: _entries,
        sourcePreferences: _sourcePreferences,
        disabledKeys: disabledKeys,
        match: match,
      );
      setState(() {
        _disabledKeys = disabledKeys;
        _groups = groups;
        _pendingSwitchApps.remove(group.appKey);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _pendingSwitchApps.remove(group.appKey));
      _toast(stringsOf(context).autoActionFailed);
    }
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen) {
        _searchQuery = '';
        _searchController.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final groups = _groups ?? const <AggregatedRuleApp>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _tab == 0 ? s.autoRulesTabApps : s.autoRulesTabSubscriptions,
        ),
        actions: <Widget>[
          if (_tab == 0 && groups.length > 8)
            IconButton(
              key: const ValueKey<String>('auto_rules_search_btn'),
              tooltip: _searchOpen ? s.clearSearch : s.quickSearch,
              onPressed: _toggleSearch,
              icon: Icon(_searchOpen ? Icons.close : Icons.search),
            )
          else if (_tab == 1)
            IconButton(
              key: const ValueKey<String>('auto_sub_add_button'),
              onPressed: _onAddSubscription,
              icon: const Icon(Icons.add),
            ),
        ],
      ),
      body: ResponsiveBody(
        child: IndexedStack(
          index: _tab,
          children: <Widget>[
            _buildAppsTab(context, s),
            AutoSubscriptionTab(
              key: ValueKey<String>(
                'auto_subscription_tab_$_subscriptionTabEpoch',
              ),
              gateway: _subscriptionGateway,
              scheduler: widget.scheduler,
              onImported: _onImported,
              onChanged: _onSubscriptionsChanged,
            ),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: _onTabSelected,
        destinations: <NavigationDestination>[
          NavigationDestination(
            key: const ValueKey<String>('auto_rules_tab_apps'),
            icon: const Icon(Icons.apps_outlined),
            selectedIcon: const Icon(Icons.apps),
            label: s.autoRulesTabApps,
          ),
          NavigationDestination(
            key: const ValueKey<String>('auto_rules_tab_subscriptions'),
            icon: const Icon(Icons.extension_outlined),
            selectedIcon: const Icon(Icons.extension),
            label: s.autoRulesTabSubscriptions,
          ),
        ],
      ),
    );
  }

  Widget _buildAppsTab(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    if (_groups == null && _loadError == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_groups == null) {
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
                    key: const ValueKey<String>('auto_rules_retry'),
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

    final catalog = _catalog!;
    final match =
        _match ?? const InstalledMatchResult(error: 'installed_apps_failed');
    final groups = _groups!;
    final warning = catalog.overrides.warning;
    final disabledSubscriptions = _entries
        .where((SubscriptionEntry entry) => entry.valid && !entry.enabled)
        .length;
    final anyEnabledRules = groups.any(
      (AggregatedRuleApp group) => group.hasEnabledRules,
    );
    final query = _searchQuery.trim().toLowerCase();
    final visibleGroups = query.isEmpty
        ? groups
        : groups
              .where((group) => _matchesSearch(group, query, s))
              .toList(growable: false);
    final installedGroups = <AggregatedRuleApp>[
      for (final group in visibleGroups)
        if (!match.failed && match.isInstalled(group.appKey)) group,
    ];
    final undetectedGroups = <AggregatedRuleApp>[
      for (final group in visibleGroups)
        if (match.failed ||
            !match.isInstalled(group.appKey) && _showInUndetected(group, s))
          group,
    ];
    final searchEmpty =
        query.isNotEmpty && installedGroups.isEmpty && undetectedGroups.isEmpty;

    return RefreshIndicator(
      onRefresh: () => _load(forceRefresh: true, silent: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          Tokens.s16,
          Tokens.s8,
          Tokens.s16,
          Tokens.s32,
        ),
        children: <Widget>[
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (warning != null && warning.isNotEmpty) ...<Widget>[
            _bannerCard(context, s.autoRulesOverridesWarning(warning)),
            const SizedBox(height: Tokens.s12),
          ],
          if (match.failed) ...<Widget>[
            _bannerCard(
              context,
              s.autoRulesInstalledCheckFailed,
              key: const ValueKey<String>('auto_rules_installed_error'),
            ),
            const SizedBox(height: Tokens.s12),
          ],
          if (match.truncated) ...<Widget>[
            _bannerCard(context, s.autoRulesAppsTruncated),
            const SizedBox(height: Tokens.s12),
          ],
          if (!anyEnabledRules) ...<Widget>[
            _noActiveBanner(
              context,
              s,
              disabledSubscriptions: disabledSubscriptions,
            ),
            const SizedBox(height: Tokens.s12),
          ],
          if (_searchOpen) ...<Widget>[
            TextField(
              key: const ValueKey<String>('auto_rules_search_field'),
              controller: _searchController,
              onChanged: (String value) => setState(() => _searchQuery = value),
              decoration: InputDecoration(
                hintText: s.searchHint,
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _searchQuery.isEmpty
                    ? null
                    : IconButton(
                        key: const ValueKey<String>('auto_rules_search_clear'),
                        tooltip: s.clearSearch,
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _searchQuery = '');
                        },
                        icon: const Icon(Icons.close),
                      ),
              ),
            ),
            const SizedBox(height: Tokens.s8),
          ],
          if (searchEmpty)
            EmptyState(
              key: const ValueKey<String>('auto_rules_search_empty'),
              message: s.autoRulesEmpty,
              compact: true,
            )
          else ...<Widget>[
            if (installedGroups.isNotEmpty) ...<Widget>[
              SectionHeader(s.autoRulesInstalledSection),
              _appsCard(context, s, installedGroups, installed: true),
            ],
            if (undetectedGroups.isNotEmpty) ...<Widget>[
              SectionHeader(s.autoRulesNotInstalledSection),
              _undetectedHint(context, s),
              const SizedBox(height: Tokens.s8),
              _appsCard(context, s, undetectedGroups, installed: false),
            ],
          ],
        ],
      ),
    );
  }

  bool _matchesSearch(AggregatedRuleApp group, String query, RstarStrings s) {
    if (_appDisplayName(group, s).toLowerCase().contains(query)) return true;
    if (group.primaryPkg.toLowerCase().contains(query)) return true;
    for (final spec in group.packages) {
      if (spec.toLowerCase().contains(query)) return true;
    }
    final locale = Localizations.localeOf(context).languageCode;
    for (final source in group.allSources) {
      for (final scene in source.ruleApp.scenes) {
        if (scene.aliases.any(
          (String alias) => alias.toLowerCase().contains(query),
        )) {
          return true;
        }
        if (sceneDisplayName(scene, s, locale).toLowerCase().contains(query)) {
          return true;
        }
      }
    }
    return false;
  }

  bool _showInUndetected(AggregatedRuleApp group, RstarStrings s) {
    if (_kCoreAppKeys.contains(group.appKey)) return true;
    if (!group.builtinApp) return true;
    return group.allSources.isNotEmpty;
  }

  String _appDisplayName(AggregatedRuleApp group, RstarStrings s) {
    if (group.builtinApp) return autoAppName(group.appKey, s);
    final custom = group.customDisplayName?.trim() ?? '';
    return custom.isNotEmpty ? custom : group.primaryPkg;
  }

  String _rowSubtitle(AggregatedRuleApp group, RstarStrings s) {
    if (group.disabledState == AppDisabledState.partial) {
      return s.autoRulesAppPartialDisabled;
    }
    final active = group.activeSources;
    if (active.isNotEmpty) {
      final effective = _rowEffectiveSource(group);
      if (effective != null && !appHasActiveRules(effective.ruleApp)) {
        return s.autoRulesAllScenesDisabled(effective.entry.displayName);
      }
      if (group.disabledState == AppDisabledState.disabled) {
        return s.autoRulesAppPaused(_enabledSummary(active, s));
      }
      return _enabledSummary(active, s);
    }
    if (group.disabledState == AppDisabledState.disabled) {
      return s.autoRulesAppPausedNoRules;
    }
    return s.autoRulesNoRuleSummary;
  }

  String _enabledSummary(List<AggregatedRuleSource> active, RstarStrings s) {
    if (active.length == 1) {
      final source = active.single;
      final enabled = source.ruleApp.scenes
          .where((RuleSceneDto scene) => scene.enabled)
          .length;
      return s.autoRulesSingleSourceSummary(
        source.ruleApp.scenes.length,
        enabled,
        source.entry.displayName,
      );
    }
    var enabled = 0;
    for (final source in active) {
      enabled += source.ruleApp.scenes
          .where((RuleSceneDto scene) => scene.enabled)
          .length;
    }
    return s.autoRulesMultiSourceSummary(active.length, enabled);
  }

  AggregatedRuleSource? _rowEffectiveSource(AggregatedRuleApp group) {
    for (final slot in group.packageSlots) {
      if (slot.effectiveSource != null) return slot.effectiveSource;
    }
    if (group.usableSources.isNotEmpty) return group.usableSources.first;
    if (group.activeSources.isNotEmpty) return group.activeSources.first;
    return null;
  }

  Widget _noActiveBanner(
    BuildContext context,
    RstarStrings s, {
    required int disabledSubscriptions,
  }) {
    final theme = Theme.of(context);
    final text = disabledSubscriptions > 0
        ? '${s.autoRulesNoneAvailable}\n'
              '${s.autoRulesNoActiveBannerDisabled(disabledSubscriptions)}'
        : s.autoRulesNoneAvailable;
    return AppCard(
      key: const ValueKey<String>('auto_rules_no_active_banner'),
      padding: const EdgeInsets.all(Tokens.s12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.info_outline,
            size: Tokens.iconMd,
            color: theme.colorScheme.onSurfaceVariant,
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
          TextButton(
            key: const ValueKey<String>('auto_rules_open_subscriptions'),
            onPressed: () => _onTabSelected(1),
            child: Text(s.autoRulesOpenSubscriptions),
          ),
        ],
      ),
    );
  }

  Widget _bannerCard(BuildContext context, String text, {Key? key}) {
    final theme = Theme.of(context);
    return AppCard(
      key: key,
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

  Widget _undetectedHint(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return Text(
      s.autoRulesUndetectedHint,
      key: const ValueKey<String>('auto_rules_undetected_hint'),
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget _appsCard(
    BuildContext context,
    RstarStrings s,
    List<AggregatedRuleApp> groups, {
    required bool installed,
  }) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (var i = 0; i < groups.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: Tokens.borderWidth,
                thickness: Tokens.borderWidth,
                color: Tokens.hairlineOf(context),
              ),
            _AppRuleRow(
              group: groups[i],
              displayName: _appDisplayName(groups[i], s),
              subtitle: installed
                  ? _rowSubtitle(groups[i], s)
                  : s.autoRulesNoRuleSummary,
              installed: installed,
              iconBytes: _icons[groups[i].appKey],
              switchValue: groups[i].disabledState == AppDisabledState.enabled,
              switchBusy:
                  !_canWriteDisabledKeys ||
                  _pendingSwitchApps.contains(groups[i].appKey),
              onSwitchChanged: installed && _canWriteDisabledKeys
                  ? (bool value) =>
                        unawaited(_toggleDisabledApp(groups[i], value))
                  : null,
              onTap: () => unawaited(_openDetail(groups[i])),
            ),
          ],
        ],
      ),
    );
  }

  RulesFeedScheduler? get _importScheduler {
    if (widget.scheduler != null) return widget.scheduler;
    final gateway = _subscriptionGateway;
    if (gateway is BridgeAutoSubscriptionGateway) return rulesFeedScheduler;
    if (gateway is OfficialRulesGateway) {
      return RulesFeedScheduler(gateway: gateway);
    }
    return null;
  }

  Future<void> _onAddSubscription() async {
    final s = stringsOf(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              key: const ValueKey<String>('auto_sub_add_link'),
              leading: const Icon(Icons.link_outlined),
              title: Text(s.autoSubImportLink),
              onTap: () => Navigator.of(sheetContext).pop('link'),
            ),
            ListTile(
              key: const ValueKey<String>('auto_sub_add_file'),
              leading: const Icon(Icons.file_open_outlined),
              title: Text(s.autoSubImportFile),
              onTap: () => Navigator.of(sheetContext).pop('file'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'file') {
      await _importSubscriptionFile();
    } else if (action == 'link') {
      await _importSubscriptionLink();
    }
  }

  Future<void> _importSubscriptionFile() async {
    final s = stringsOf(context);
    PickedFile picked;
    try {
      picked = await _subscriptionGateway.pickFile();
    } catch (_) {
      _toast(s.autoSubErrorGeneric);
      return;
    }
    if (!mounted || picked.cancelled) return;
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
      final length = await file.length();
      if (length > kMaxPackBytes) {
        readError = 'file_too_large';
      } else {
        bytes = await file.readAsBytes();
      }
    } on FileSystemException {
      readError = 'storage_error';
    } finally {
      if (picked.cacheCopy) {
        try {
          final cacheFile = File(path);
          if (await cacheFile.exists()) await cacheFile.delete();
        } catch (_) {
          // 临时副本清理失败不改变导入结果。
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
    } on AutoSubException catch (error) {
      _toast(subscriptionErrorText(error.code, s));
      return;
    }
    if (parsed.id == kOfficialPackId) {
      _toast(s.autoSubOfficialConflict);
      return;
    }
    final fileName = sanitizeSourceFileName(
      picked.name.isNotEmpty ? picked.name : path,
    );
    await _submitImportedPack(
      parsed: parsed,
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: fileName,
    );
  }

  Future<void> _importSubscriptionLink() async {
    final s = stringsOf(context);
    if (!NetworkGate.instance.enabled) {
      _toast(s.autoSubErrorNetworkDisabled);
      return;
    }
    if (!await _ensureImportConsent()) return;
    if (!mounted) return;
    final url = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => const _LinkImportDialog(),
    );
    if (!mounted || url == null) return;
    final trimmed = url.trim();
    if (!isValidHttpsUrl(trimmed)) {
      _toast(s.autoSubInvalidUrl);
      return;
    }
    ParsedPack parsed;
    try {
      parsed = await _subscriptionGateway.fetchLinkPack(trimmed);
    } catch (error) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(error), s));
      return;
    }
    if (!mounted) return;
    if (!NetworkGate.instance.enabled) {
      _toast(s.autoSubErrorNetworkDisabled);
      return;
    }
    if (parsed.id == kOfficialPackId && !isKnownOfficialSourceUrl(trimmed)) {
      _toast(s.autoSubOfficialConflict);
      return;
    }
    await _submitImportedPack(
      parsed: parsed,
      sourceKind: 'link',
      sourceUrl: trimmed,
      sourceFileName: null,
    );
  }

  Future<bool> _ensureImportConsent() async {
    final scheduler = _importScheduler;
    if (scheduler == null) return true;
    final state = await scheduler.ensureLoaded();
    if (state.hasCurrentConsent) return true;
    if (!mounted) return false;
    final agree = await showRulesConsentDialog(context);
    if (!mounted || !agree) {
      if (state.consentDecision != 'withdrawn') {
        await scheduler.declineConsent();
      }
      return false;
    }
    await scheduler.acceptConsent(triggerImport: false);
    return mounted;
  }

  Future<void> _submitImportedPack({
    required ParsedPack parsed,
    required String sourceKind,
    required String? sourceUrl,
    required String? sourceFileName,
  }) async {
    final s = stringsOf(context);
    try {
      await _subscriptionGateway.importPack(
        packBytes: parsed.rawBytes,
        displayName: null,
        sourceKind: sourceKind,
        sourceUrl: sourceUrl,
        sourceFileName: sourceFileName,
        forceUpdate: false,
      );
    } catch (error) {
      if (!mounted) return;
      _toast(subscriptionErrorText(errorCodeOf(error), s));
      return;
    }
    if (!mounted) return;
    setState(() => _subscriptionTabEpoch++);
    _toast(s.autoSubImported);
    await _load(forceRefresh: true, silent: true);
  }
}

class _AppRuleRow extends StatelessWidget {
  const _AppRuleRow({
    required this.group,
    required this.displayName,
    required this.subtitle,
    required this.installed,
    this.iconBytes,
    required this.switchValue,
    required this.switchBusy,
    required this.onSwitchChanged,
    required this.onTap,
  });

  final AggregatedRuleApp group;
  final String displayName;
  final String subtitle;
  final bool installed;
  final Uint8List? iconBytes;
  final bool switchValue;
  final bool switchBusy;
  final ValueChanged<bool>? onSwitchChanged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final iconColor = installed ? scheme.primary : scheme.onSurfaceVariant;
    final titleColor = installed ? scheme.onSurface : scheme.onSurfaceVariant;
    final icon = group.builtinApp
        ? autoAppIcon(group.appKey)
        : Icons.extension_outlined;
    final fallbackIcon = Icon(icon, size: Tokens.iconLg, color: iconColor);
    final bytes = iconBytes;
    final Widget leading;
    if (bytes != null && bytes.isNotEmpty) {
      leading = ClipRRect(
        borderRadius: Tokens.br8,
        child: Image.memory(
          bytes,
          width: Tokens.iconLg,
          height: Tokens.iconLg,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (
            BuildContext context,
            Object error,
            StackTrace? stackTrace,
          ) => fallbackIcon,
        ),
      );
    } else {
      leading = fallbackIcon;
    }
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: ValueKey<String>('auto_rule_app_${group.appKey}'),
        onTap: onTap,
        borderRadius: Tokens.br12,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Tokens.s16,
            vertical: Tokens.s12,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: Tokens.touchMin),
            child: Row(
              children: <Widget>[
                leading,
                const SizedBox(width: Tokens.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              displayName,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: titleColor,
                              ),
                            ),
                          ),
                          if (!installed) ...<Widget>[
                            const SizedBox(width: Tokens.s8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: Tokens.s8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHighest,
                                borderRadius: Tokens.br8,
                              ),
                              child: Text(
                                s.autoRulesNotInstalledTag,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (installed) ...<Widget>[
                  const SizedBox(width: Tokens.s4),
                  Switch(
                    key: ValueKey<String>('auto_app_switch_${group.appKey}'),
                    value: switchValue,
                    onChanged: switchBusy ? null : onSwitchChanged,
                  ),
                ],
                const SizedBox(width: Tokens.s4),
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
    );
  }
}

class _LinkImportDialog extends StatefulWidget {
  const _LinkImportDialog();

  @override
  State<_LinkImportDialog> createState() => _LinkImportDialogState();
}

class _LinkImportDialogState extends State<_LinkImportDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit(RstarStrings s) {
    final url = _controller.text.trim();
    if (!isValidHttpsUrl(url)) {
      setState(() => _error = s.autoSubInvalidUrl);
      return;
    }
    Navigator.of(context).pop(url);
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return AlertDialog(
      title: Text(s.autoSubImportLink),
      content: TextField(
        key: const ValueKey<String>('auto_sub_add_link_field'),
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.url,
        decoration: InputDecoration(hintText: 'https://', errorText: _error),
        onSubmitted: (_) => _submit(s),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.cancel),
        ),
        FilledButton(
          key: const ValueKey<String>('auto_sub_add_link_confirm'),
          onPressed: () => _submit(s),
          child: Text(s.confirm),
        ),
      ],
    );
  }
}
