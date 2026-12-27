// 自动记账规则管理页（ADR-0082 §2.2–§2.3）：底部两页签（应用左默认 / 订阅右）
// + IndexedStack。应用页签只展示 visible_in_app_tab=true，已装在前、未检测在后，
// 组内顺序遵循原生 matchInstalledApps 的 order（Dart 只做稳定保序）。
// 内置应用的自动记账开关也在这里逐行管理，避免主设置页重复放一套列表。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';
import 'auto_app_names.dart';
import 'auto_rule_detail_page.dart';
import 'auto_rules_gateway.dart';
import 'auto_scene_names.dart';
import 'auto_subscription_gateway.dart';
import 'auto_subscription_models.dart';
import 'auto_subscription_page.dart';
import 'rules_feed_scheduler.dart';
import '../../design/components/responsive_body.dart';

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
  Map<String, Uint8List> _icons = const <String, Uint8List>{};
  int _iconsGeneration = 0;
  Map<String, bool> _autoAppEnabled = <String, bool>{};
  final Set<String> _autoAppPending = <String>{};
  RuleSourcePreferenceDto _sourcePreferences = const RuleSourcePreferenceDto(
    preferred: <RuleSourcePreferenceItemDto>[],
    warnings: <String>[],
  );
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
      final catalog = await _rulesGateway.loadCatalog();
      Map<String, bool> autoAppStates = <String, bool>{};
      try {
        final autoApps = await _rulesGateway.loadAutoApps();
        autoAppStates = <String, bool>{
          for (final app in autoApps) app.key: app.enabled,
        };
      } catch (_) {}
      RuleSourcePreferenceDto sourcePrefs = _sourcePreferences;
      final rawGateway = _rulesGateway;
      if (rawGateway is RuleSourcePreferenceGateway) {
        final RuleSourcePreferenceGateway rulesGateway =
            rawGateway as RuleSourcePreferenceGateway;
        try {
          sourcePrefs = await rulesGateway.loadSourcePreferences();
        } catch (_) {}
      }
      if (!mounted) return;
      final match = await _rulesGateway.matchInstalledApps(
        catalog: catalog,
        strings: stringsOf(context),
        forceRefresh: forceRefresh,
      );
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        _match = match;
        _autoAppEnabled = autoAppStates;
        _autoAppPending.clear();
        _sourcePreferences = sourcePrefs;
        _loadError = null;
        _loading = false;
        _appsDirty = false;
      });
      unawaited(
        _loadIcons(
          catalog,
          match,
          forceRefresh: forceRefresh,
          generation: iconsGeneration,
        ),
      );
    } catch (e) {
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
    RuleCatalogDto catalog,
    InstalledMatchResult match, {
    required bool forceRefresh,
    required int generation,
  }) async {
    Map<String, Uint8List> icons;
    try {
      icons = await _rulesGateway.loadAppIcons(
        catalog: catalog,
        match: match,
        forceRefresh: forceRefresh,
      );
    } catch (_) {
      icons = const <String, Uint8List>{};
    }
    // 页面已销毁或已有更新一轮加载：丢弃过期图标响应。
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
    // 订阅页/入口种子安装后立即合并刷新，可见的应用页签不必等切页。
    unawaited(_load(forceRefresh: true, silent: true));
  }

  Future<void> _onImported() async {
    if (!mounted) return;
    setState(() {
      _tab = 0;
      _appsDirty = false;
    });
    await _load(forceRefresh: true);
  }

  Future<void> _openDetail(RuleAppDto app) async {
    // 只拦截无场景的系统空壳行；订阅场景全关仍可进详情重新开启。
    if (!appHasScenes(app)) {
      _onTabSelected(1);
      return;
    }
    final installed = _match?.apps[app.key];
    var entries = const <SubscriptionEntry>[];
    try {
      entries = await _subscriptionGateway.listSubscriptions();
    } catch (_) {
      // 订阅列表暂不可用时只隐藏来源选择，不影响规则详情。
    }
    if (!mounted) return;
    final candidates = buildRuleSourceCandidates(
      app: app,
      catalogApps: _catalog?.apps ?? const <RuleAppDto>[],
      entries: entries,
      installed: installed?.installed == true,
      versionName: installed?.versionName,
      versionCode: installed?.versionCode,
    );
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AutoRuleDetailPage(
          gateway: _rulesGateway,
          app: app,
          installed: installed,
          // 应用开关统一由规则列表写回，详情页不再多放一套开启入口。
          initialAutoDisabled: false,
          initialOverridesWarning: _catalog?.overrides.warning,
          sourceCandidates: candidates,
          initialSourcePreferences: _sourcePreferences,
        ),
      ),
    );
    if (!mounted) return;
    await _load(forceRefresh: true);
  }

  Future<void> _toggleAutoApp(String key, bool enabled) async {
    if (_autoAppPending.contains(key)) return;
    final previous = _autoAppEnabled[key];
    if (previous == null) return;
    setState(() {
      _autoAppEnabled = <String, bool>{..._autoAppEnabled, key: enabled};
      _autoAppPending.add(key);
    });
    try {
      await _rulesGateway.setAppEnabled(key: key, enabled: enabled);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _autoAppEnabled = <String, bool>{..._autoAppEnabled, key: previous};
        _autoAppPending.remove(key);
      });
      _toast(stringsOf(context).autoSaveFailed);
      return;
    }
    if (!mounted) return;
    setState(() => _autoAppPending.remove(key));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.autoRulesTitle)),
      body: ResponsiveBody(
        child: IndexedStack(
          index: _tab,
          children: <Widget>[
            _buildAppsTab(context, s),
            AutoSubscriptionTab(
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
    if (_catalog == null && _loadError == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_catalog == null) {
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
    final groups = groupRuleApps(catalog, match);
    final warning = catalog.overrides.warning;
    final hasActiveRules = catalogHasActiveRules(catalog);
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
          if (!hasActiveRules) ...<Widget>[
            _noRulesCard(context, s),
            const SizedBox(height: Tokens.s12),
          ],
          if (groups.installed.isEmpty && groups.notInstalled.isEmpty)
            EmptyState(message: s.autoRulesEmpty)
          else ...<Widget>[
            if (groups.installed.isNotEmpty) ...<Widget>[
              SectionHeader(s.autoRulesInstalledSection),
              _appsCard(
                context,
                s,
                groups.installed,
                installed: true,
                icons: _icons,
              ),
            ],
            if (groups.notInstalled.isNotEmpty) ...<Widget>[
              SectionHeader(s.autoRulesNotInstalledSection),
              _appsCard(
                context,
                s,
                groups.notInstalled,
                installed: false,
                icons: _icons,
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _noRulesCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      key: const ValueKey<String>('auto_rules_no_rules_card'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(s.autoRulesNoneAvailable, style: theme.textTheme.titleMedium),
          const SizedBox(height: Tokens.s8),
          Text(
            s.autoRulesNoneAvailableDetail,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              key: const ValueKey<String>('auto_rules_open_subscriptions'),
              onPressed: () => _onTabSelected(1),
              child: Text(s.autoRulesOpenSubscriptions),
            ),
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

  Widget _appsCard(
    BuildContext context,
    RstarStrings s,
    List<RuleAppDto> apps, {
    required bool installed,
    required Map<String, Uint8List> icons,
  }) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
      child: Column(
        children: <Widget>[
          for (var i = 0; i < apps.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: Tokens.borderWidth,
                thickness: Tokens.borderWidth,
                color: Tokens.hairlineOf(context),
              ),
            _AppRuleRow(
              app: apps[i],
              installed: installed,
              iconBytes: icons[apps[i].key],
              autoEnabled: apps[i].builtin
                  ? _autoAppEnabled[apps[i].key]
                  : null,
              autoBusy: _autoAppPending.contains(apps[i].key),
              onAutoEnabledChanged: apps[i].builtin
                  ? (bool value) =>
                        unawaited(_toggleAutoApp(apps[i].key, value))
                  : null,
              onTap: () => unawaited(_openDetail(apps[i])),
            ),
          ],
        ],
      ),
    );
  }
}

class _AppRuleRow extends StatelessWidget {
  const _AppRuleRow({
    required this.app,
    required this.installed,
    this.iconBytes,
    required this.autoEnabled,
    required this.autoBusy,
    required this.onAutoEnabledChanged,
    required this.onTap,
  });

  final RuleAppDto app;
  final bool installed;
  final Uint8List? iconBytes;
  final bool? autoEnabled;
  final bool autoBusy;
  final ValueChanged<bool>? onAutoEnabledChanged;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final iconColor = installed ? scheme.primary : scheme.onSurfaceVariant;
    final titleColor = installed ? scheme.onSurface : scheme.onSurfaceVariant;
    final total = app.scenes.length;
    final enabled = app.scenes.where((RuleSceneDto sc) => sc.enabled).length;
    final subtitle = appHasActiveRules(app)
        ? s.autoRulesSceneSummary(total, enabled)
        : s.autoRulesNoRuleSummary;
    final icon = app.builtin ? autoAppIcon(app.key) : Icons.extension_outlined;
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
        key: ValueKey<String>('auto_rule_app_${app.key}'),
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
                              ruleAppDisplayName(app, s),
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
                const SizedBox(width: Tokens.s4),
                if (autoEnabled != null) ...<Widget>[
                  const SizedBox(width: Tokens.s4),
                  Switch(
                    key: ValueKey<String>('auto_app_switch_${app.key}'),
                    value: autoEnabled!,
                    onChanged: autoBusy ? null : onAutoEnabledChanged,
                  ),
                ],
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
