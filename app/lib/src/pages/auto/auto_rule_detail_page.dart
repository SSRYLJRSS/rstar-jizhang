// App 规则详情：聚合来源、客户端槽位、版本适配与 scoped 覆盖写入。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/responsive_body.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import 'auto_app_aggregator.dart';
import 'auto_app_names.dart';
import 'auto_feed_defaults.dart';
import 'auto_rules_gateway.dart';
import 'auto_rules_overrides_file.dart';
import 'auto_scene_names.dart';
import 'auto_subscription_models.dart';

/// 应用规则详情页。
class AutoRuleDetailPage extends StatefulWidget {
  /// 创建详情页。
  const AutoRuleDetailPage({
    super.key,
    required this.gateway,
    required this.group,
    required this.installed,
    this.installedStatus,
    this.overridesWarning,
    required this.sourcePreferences,
    required this.disabledKeys,
    this.fromSubDetail = false,
    this.onOpenSubscriptionDetail,
  });

  /// 数据与写入边界。
  final AutoRulesGateway gateway;

  /// 按实测安装状态聚合后的 App 模型。
  final AggregatedRuleApp group;

  /// 是否已检测到安装。
  final bool installed;

  /// 已装版本证据。
  final InstalledAppStatus? installedStatus;

  /// 覆盖文件 warning（页面顶部）。
  final String? overridesWarning;

  /// 进入时的来源偏好。
  final RuleSourcePreferenceDto sourcePreferences;

  /// 进入时的禁用键集合。
  final Set<String> disabledKeys;

  /// 从订阅二级页进入时隐藏回订阅入口以防循环。
  final bool fromSubDetail;

  /// 打开订阅二级页（未接线或为空时隐藏订阅入口）。
  final Future<void> Function(SubscriptionEntry entry)?
  onOpenSubscriptionDetail;

  @override
  State<AutoRuleDetailPage> createState() => _AutoRuleDetailPageState();
}

class _AutoRuleDetailPageState extends State<AutoRuleDetailPage> {
  late AggregatedRuleApp _group = widget.group;
  late RuleSourcePreferenceDto _sourcePrefs = widget.sourcePreferences;
  late Set<String> _disabledKeys = <String>{...widget.disabledKeys};
  late String? _overridesWarning = widget.overridesWarning;
  late final bool _installed = widget.installed;
  late final InstalledAppStatus? _installedStatus = widget.installedStatus;

  RuleCatalogDto? _updatedCatalog;
  int _slotIndex = 0;
  bool _busy = false;
  bool _sourceBusy = false;
  bool _appBusy = false;

  List<AggregatedRuleSource> get _active => _group.activeSources;
  List<AggregatedRuleSource> get _usable => _group.usableSources;
  bool get _emptyMode => !_group.hasEnabledRules;
  bool get _formA => !_emptyMode && _group.hasUniformCoverage;
  bool get _formB => !_emptyMode && !_formA;

  PackageSlot? get _currentSlot {
    final slots = _group.packageSlots;
    if (slots.isEmpty) return null;
    final index = _slotIndex.clamp(0, slots.length - 1);
    return slots[index];
  }

  String? get _formAPreferredPackId {
    for (final slot in _group.packageSlots) {
      if (slot.preferredPackId != null) return slot.preferredPackId;
    }
    return null;
  }

  AggregatedRuleSource? get _formAPreferredActiveSource {
    final preferred = _formAPreferredPackId;
    if (preferred == null) return null;
    for (final source in _active) {
      if (source.packId == preferred) return source;
    }
    return null;
  }

  AggregatedRuleSource? _slotFallbackSource(PackageSlot slot) {
    final covering = _coveringActiveSources(slot);
    if (covering.isEmpty) return null;
    final preferred = slot.preferredPackId;
    if (preferred != null) {
      for (final source in covering) {
        if (source.packId == preferred) return source;
      }
    }
    return covering.first;
  }

  RuleAppDto? get _activeSlice {
    if (_formA) {
      if (_group.packageSlots.isNotEmpty) {
        final effective = _group.packageSlots.first.effectiveSource;
        if (effective != null) return effective.ruleApp;
      }
      final preferred = _formAPreferredActiveSource;
      if (preferred != null) return preferred.ruleApp;
      return _active.isEmpty ? null : _active.first.ruleApp;
    }
    if (_formB) {
      final slot = _currentSlot;
      if (slot == null) return null;
      final effective = slot.effectiveSource;
      if (effective != null) return effective.ruleApp;
      return _slotFallbackSource(slot)?.ruleApp;
    }
    return null;
  }

  List<AggregatedRuleSource> _coveringActiveSources(PackageSlot slot) =>
      <AggregatedRuleSource>[
        for (final source in _active)
          if (source.packages.any(
            (String pkg) => packageSpecContains(pkg, slot.pkgSpec),
          ))
            source,
      ];

  String _appDisplayName(RstarStrings s) {
    if (_group.builtinApp) return autoAppName(_group.appKey, s);
    final custom = _group.customDisplayName?.trim() ?? '';
    return custom.isNotEmpty ? custom : _group.primaryPkg;
  }

  String? _versionReference() {
    final status = _installedStatus;
    if (status == null) return null;
    final name = (status.versionName ?? '').trim();
    final code = status.versionCode;
    if (name.isNotEmpty && code != null) return '$name ($code)';
    if (name.isNotEmpty) return name;
    if (code != null) return '$code';
    return null;
  }

  String _versionStatusText(AggregatedRuleSource source, RstarStrings s) {
    if (source.installedVersionAvailable == true) {
      return s.autoRulesSourceVersionMatched;
    }
    if (source.installedVersionAvailable == false) {
      return s.autoRulesSourceVersionIncompatibleHint;
    }
    return s.autoRulesSourceVersionPending;
  }

  String? _formAFallbackText(RstarStrings s) {
    final preferred = _formAPreferredPackId;
    if (preferred == null) return null;
    final effective = _group.packageSlots.isEmpty
        ? null
        : _group.packageSlots.first.effectiveSource;
    if (effective?.packId == preferred || _usable.isEmpty) return null;
    return _sourceUnavailableFallbackText(preferred, s);
  }

  String? _sourceNameForPack(String packId) {
    for (final source in _group.allSources) {
      if (source.packId == packId) return source.entry.displayName;
    }
    return null;
  }

  String _sourceUnavailableFallbackText(String packId, RstarStrings s) {
    final name = _sourceNameForPack(packId);
    return name == null
        ? s.autoRulesSourceUnavailableUnknown
        : s.autoRulesSourceUnavailableFallback(name);
  }

  AggregatedRuleApp _refreshGroup({RuleCatalogDto? catalog}) =>
      refreshAggregatedRuleApp(
        group: _group,
        updatedCatalog: catalog ?? _updatedCatalog,
        sourcePreferences: _sourcePrefs,
        disabledKeys: _disabledKeys,
        installed: _installed,
        installedStatus: _installedStatus,
      );

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _writePreferences(Map<String, String?> updates) async {
    if (_sourceBusy || updates.isEmpty) return;
    final raw = widget.gateway;
    if (raw is! RuleSourcePreferenceGateway) return;
    final RuleSourcePreferenceGateway preferenceGateway =
        raw as RuleSourcePreferenceGateway;
    final keys = updates.keys.toList(growable: false);
    final previous = <String, String?>{
      for (final key in keys)
        key: () {
          for (final item in _sourcePrefs.preferred) {
            if (item.pkgKey == key) return item.packId;
          }
          return null;
        }(),
    };
    setState(() => _sourceBusy = true);
    final written = <String>[];
    try {
      RuleSourcePreferenceDto? latest;
      for (final key in keys) {
        latest = await preferenceGateway.setSourcePreference(
          pkgKey: key,
          packId: updates[key],
        );
        written.add(key);
      }
      if (!mounted) return;
      setState(() {
        if (latest != null) _sourcePrefs = latest;
        _group = _refreshGroup();
        _sourceBusy = false;
      });
    } catch (_) {
      RuleSourcePreferenceDto? rolledBack;
      for (final key in written.reversed) {
        try {
          rolledBack = await preferenceGateway.setSourcePreference(
            pkgKey: key,
            packId: previous[key],
          );
        } catch (_) {
          // 尽力回滚其余键，保留原错误提示。
        }
      }
      if (!mounted) return;
      setState(() {
        if (rolledBack != null) {
          _sourcePrefs = rolledBack;
          _group = _refreshGroup();
        }
        _sourceBusy = false;
      });
      _toast(stringsOf(context).autoRulesSourceWriteFailed);
    }
  }

  Future<void> _selectSource(String packId, {required String pkgKey}) =>
      _writePreferences(<String, String?>{pkgKey: packId});

  Future<void> _selectSourceForAllSlots(String? packId) =>
      _writePreferences(<String, String?>{
        for (final slot in _group.packageSlots)
          if (slot.pkgSpec.isNotEmpty) slot.pkgSpec: packId,
      });

  Future<void> _clearShadowedPrefs(PackageSlot slot) {
    final keys = <String>[
      for (final key in slot.shadowedMoreSpecificPrefs)
        if (key != slot.pkgSpec) key,
    ];
    return _writePreferences(<String, String?>{
      for (final key in keys) key: null,
    });
  }

  Map<String, SceneOverrideValue> _currentSceneValues(RuleAppDto app) =>
      <String, SceneOverrideValue>{
        for (final scene in app.scenes)
          scene.id: SceneOverrideValue(
            enabled: scene.enabled,
            modesOff: <RuleModeDto>{
              for (final mode in scene.modes)
                if (!mode.enabled) mode.mode,
            },
          ),
      };

  Future<void> _apply({
    required RuleAppDto slice,
    bool? ignoreVersion,
    Map<String, SceneOverrideValue>? scenes,
    String? versionGroup,
  }) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      final catalog = await widget.gateway.writeAppOverride(
        app: slice,
        ignoreVersion: ignoreVersion ?? slice.ignoreVersion,
        scenes: scenes ?? _currentSceneValues(slice),
        versionGroup: versionGroup,
      );
      if (!mounted) return;
      setState(() {
        _updatedCatalog = catalog;
        _overridesWarning = catalog.overrides.warning;
        _group = _refreshGroup(catalog: catalog);
        _busy = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(
        errorCodeOf(error) == 'overrides_too_large'
            ? s.autoRulesOverridesTooLarge
            : s.autoRulesOverridesWriteFailed,
      );
    }
  }

  Future<void> _toggleIgnoreVersion(bool value) async {
    final slice = _activeSlice;
    if (slice == null) return;
    await _apply(slice: slice, ignoreVersion: value);
  }

  Future<void> _selectVersionGroup(String group) async {
    final slice = _activeSlice;
    if (slice == null) return;
    await _apply(slice: slice, versionGroup: group);
  }

  Future<void> _toggleScene(
    RuleAppDto slice,
    RuleSceneDto scene,
    bool value,
  ) async {
    final scenes = _currentSceneValues(slice);
    final current = scenes[scene.id]!;
    scenes[scene.id] = SceneOverrideValue(
      enabled: value,
      modesOff: current.modesOff,
    );
    await _apply(slice: slice, scenes: scenes);
  }

  Future<void> _toggleMode(
    RuleAppDto slice,
    RuleSceneDto scene,
    RuleModeDto mode,
  ) async {
    final enabledCount = scene.modes
        .where((RuleModeStateDto item) => item.enabled)
        .length;
    final isEnabled = scene.modes.any(
      (RuleModeStateDto item) => item.mode == mode && item.enabled,
    );
    if (isEnabled && enabledCount <= 1) return;
    final scenes = _currentSceneValues(slice);
    final current = scenes[scene.id]!;
    final nextOff = <RuleModeDto>{...current.modesOff};
    if (isEnabled) {
      nextOff.add(mode);
    } else {
      nextOff.remove(mode);
    }
    scenes[scene.id] = SceneOverrideValue(
      enabled: current.enabled,
      modesOff: nextOff,
    );
    await _apply(slice: slice, scenes: scenes);
  }

  Future<void> _toggleAppEnabled(bool enabled) async {
    if (_appBusy) return;
    final raw = widget.gateway;
    if (raw is! AutoDisabledAppsGateway) return;
    final AutoDisabledAppsGateway disabledGateway =
        raw as AutoDisabledAppsGateway;
    setState(() => _appBusy = true);
    try {
      final returned = await disabledGateway.setAppKeysEnabled(
        keys: _group.switchKeys,
        enabled: enabled,
      );
      if (!mounted) return;
      setState(() {
        _disabledKeys = <String>{...returned};
        _group = _refreshGroup();
        _appBusy = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _appBusy = false);
      _toast(stringsOf(context).autoActionFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final slice = _activeSlice;
    return Scaffold(
      appBar: AppBar(title: Text(_appDisplayName(s))),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_overridesWarning != null &&
                _overridesWarning!.isNotEmpty) ...<Widget>[
              _warningCard(
                context,
                s.autoRulesOverridesWarning(_overridesWarning!),
                key: const ValueKey<String>(
                  'auto_rules_overrides_warning_card',
                ),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            _headerCard(context, s),
            if (_group.disabledState == AppDisabledState.disabled) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              _hintCard(
                context,
                s.autoRulesAppDisabledHint,
                key: const ValueKey<String>('auto_detail_disabled_hint'),
              ),
            ] else if (_group.disabledState ==
                AppDisabledState.partial) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              _hintCard(
                context,
                s.autoRulesPartialDisabledDetail,
                key: const ValueKey<String>(
                  'auto_detail_partial_disabled_hint',
                ),
              ),
            ],
            if (_emptyMode) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              EmptyState(
                key: const ValueKey<String>('auto_detail_empty'),
                message: s.autoRulesNoRuleDetailEmpty,
                compact: true,
                action: widget.fromSubDetail
                    ? null
                    : FilledButton.tonal(
                        key: const ValueKey<String>(
                          'auto_detail_go_subscriptions',
                        ),
                        onPressed: () =>
                            Navigator.of(context)
                                .pop(AppDetailResult.openSubscriptions),
                        child: Text(s.autoRulesGoSubscriptions),
                      ),
              ),
            ] else ...<Widget>[
              if (_formA) _formACard(context, s) else _formBCard(context, s),
              if (slice != null) ...<Widget>[
                if (_showVersionCard(slice)) ...<Widget>[
                  SectionHeader(
                    s.autoRulesVersionSectionTitle,
                    key: const ValueKey<String>('auto_detail_version_header'),
                  ),
                  _versionCard(context, s, slice),
                ],
                _scenesSection(context, s, slice),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _warningCard(BuildContext context, String text, {Key? key}) {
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

  Widget _hintCard(BuildContext context, String text, {required Key key}) {
    final theme = Theme.of(context);
    return AppCard(
      key: key,
      padding: const EdgeInsets.all(Tokens.s12),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _headerCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final raw = widget.gateway;
    final canToggle = _installed && raw is AutoDisabledAppsGateway;
    final versionRef = _versionReference();
    return AppCard(
      key: const ValueKey<String>('auto_detail_header'),
      padding: const EdgeInsets.all(Tokens.s16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(
            _group.builtinApp
                ? autoAppIcon(_group.appKey)
                : Icons.extension_outlined,
            size: Tokens.iconLg,
            color: scheme.primary,
          ),
          const SizedBox(width: Tokens.s12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(_appDisplayName(s), style: theme.textTheme.titleMedium),
                const SizedBox(height: Tokens.s4),
                if (!_installed)
                  Text(
                    s.autoRulesUndetectedHint,
                    key: const ValueKey<String>('auto_detail_undetected_hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                else if (versionRef != null)
                  Text(
                    s.rulesOfficialInstalledVersion(versionRef),
                    key: const ValueKey<String>('auto_detail_version_ref'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          if (_installed)
            Switch(
              key: const ValueKey<String>('auto_detail_app_switch'),
              value: _group.disabledState == AppDisabledState.enabled,
              onChanged: !canToggle || _appBusy ? null : _toggleAppEnabled,
            ),
        ],
      ),
    );
  }

  bool get _canOpenSubscription =>
      !widget.fromSubDetail && widget.onOpenSubscriptionDetail != null;

  String _sourceMetaLine(AggregatedRuleSource source, RstarStrings s) {
    final scenes = source.ruleApp.scenes;
    final enabled = scenes.where((RuleSceneDto scene) => scene.enabled).length;
    return <String>[
      s.autoRulesSourceVersion(source.entry.version),
      s.autoRulesSceneSummary(scenes.length, enabled),
      s.autoRulesSourceUpdatedAt(
        formatSubscriptionTimestamp(source.entry.updatedAtMs),
      ),
    ].join(' · ');
  }

  Widget _capsule(
    BuildContext context,
    String text, {
    Key? key,
    required Color background,
    required Color foreground,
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

  Widget _officialTag(BuildContext context, RstarStrings s, {Key? key}) {
    final scheme = Theme.of(context).colorScheme;
    return _capsule(
      context,
      s.autoSubOfficialTag,
      key: key,
      background: scheme.primaryContainer,
      foreground: scheme.onPrimaryContainer,
    );
  }

  Widget _thirdPartyTag(BuildContext context, RstarStrings s, {Key? key}) {
    final theme = Theme.of(context);
    return _capsule(
      context,
      s.autoRulesSourceThirdPartyTag,
      key: key,
      background: Tokens.fillOf(context),
      foreground: theme.colorScheme.onSurfaceVariant,
    );
  }

  Widget _versionStatusTag(
    BuildContext context,
    AggregatedRuleSource source,
    RstarStrings s, {
    Key? key,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final Color background;
    final Color foreground;
    if (source.installedVersionAvailable == true) {
      background = scheme.secondaryContainer;
      foreground = scheme.onSecondaryContainer;
    } else if (source.installedVersionAvailable == false) {
      background = scheme.errorContainer;
      foreground = scheme.onErrorContainer;
    } else {
      background = Tokens.fillOf(context);
      foreground = scheme.onSurfaceVariant;
    }
    return _capsule(
      context,
      _versionStatusText(source, s),
      key: key,
      background: background,
      foreground: foreground,
    );
  }

  Widget _optionRow({
    required BuildContext context,
    required Key rowKey,
    required bool selected,
    required bool enabled,
    required VoidCallback? onTap,
    required Widget content,
    Widget? trailing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final background = selected
        ? scheme.primary.withValues(alpha: Tokens.alphaSoft)
        : Tokens.transparent;
    final radioColor = enabled
        ? (selected ? scheme.primary : scheme.onSurfaceVariant)
        : scheme.onSurfaceVariant.withValues(alpha: 0.5);
    return Material(
      type: MaterialType.transparency,
      child: Ink(
        decoration: BoxDecoration(color: background, borderRadius: Tokens.br8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Expanded(
              child: InkWell(
                key: rowKey,
                borderRadius: Tokens.br8,
                onTap: enabled ? onTap : null,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: Tokens.touchTarget,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s8,
                      vertical: Tokens.s8,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: <Widget>[
                        Icon(
                          selected
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          size: Tokens.iconMd,
                          color: radioColor,
                        ),
                        const SizedBox(width: Tokens.s8),
                        Expanded(child: content),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (trailing != null)
              Padding(
                padding: const EdgeInsets.only(right: Tokens.s4),
                child: trailing,
              ),
          ],
        ),
      ),
    );
  }

  Widget _sourceOptionRow(
    BuildContext context,
    RstarStrings s,
    AggregatedRuleSource source, {
    required Key rowKey,
    required bool selected,
    required bool enabled,
    required VoidCallback? onTap,
    bool showOpen = false,
    Key? openKey,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canOpen = showOpen && _canOpenSubscription;
    final trailing = canOpen
        ? IconButton(
            key: openKey,
            tooltip: s.autoRulesViewSubscription,
            icon: const Icon(Icons.open_in_new, size: Tokens.iconMd),
            onPressed: () =>
                unawaited(widget.onOpenSubscriptionDetail!(source.entry)),
          )
        : null;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text(
              source.entry.displayName,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (_isOfficialSource(source))
              _officialTag(
                context,
                s,
                key: ValueKey<String>(
                  'auto_detail_official_tag_${source.packId}',
                ),
              )
            else
              _thirdPartyTag(
                context,
                s,
                key: ValueKey<String>(
                  'auto_detail_third_party_tag_${source.packId}',
                ),
              ),
            _versionStatusTag(
              context,
              source,
              s,
              key: ValueKey<String>(
                'auto_detail_source_status_${source.packId}',
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          _sourceMetaLine(source, s),
          key: ValueKey<String>('auto_detail_source_meta_${source.packId}'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: enabled
                ? scheme.onSurfaceVariant
                : scheme.onSurfaceVariant.withValues(alpha: 0.7),
          ),
        ),
      ],
    );
    return _optionRow(
      context: context,
      rowKey: rowKey,
      selected: selected,
      enabled: enabled,
      onTap: onTap,
      content: content,
      trailing: trailing,
    );
  }

  Widget _autoOptionRow(
    BuildContext context,
    RstarStrings s, {
    required bool selected,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return _optionRow(
      context: context,
      rowKey: const ValueKey<String>('auto_detail_source_auto'),
      selected: selected,
      enabled: enabled,
      onTap: onTap,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            s.autoRulesSourceAuto,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            s.autoRulesPriorityFallbackNote,
            key: const ValueKey<String>('auto_detail_priority_fallback_note'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _formACard(BuildContext context, RstarStrings s) {
    if (_active.isEmpty) return const SizedBox.shrink();
    return _active.length == 1
        ? _singleSourceCard(context, s, _active.single)
        : _multiSourceCard(context, s);
  }

  Widget _singleSourceCard(
    BuildContext context,
    RstarStrings s,
    AggregatedRuleSource source,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fallbackText = _formAFallbackText(s);
    final canOpen = _canOpenSubscription;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SectionHeader(
          s.autoRulesSourceTitle,
          key: const ValueKey<String>('auto_detail_source_header'),
          trailing: canOpen
              ? TextButton(
                  key: ValueKey<String>(
                    'auto_detail_open_sub_${source.packId}',
                  ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s8,
                      vertical: Tokens.s4,
                    ),
                  ),
                  onPressed: () =>
                      unawaited(widget.onOpenSubscriptionDetail!(source.entry)),
                  child: Text('${s.autoRulesViewSubscription} ›'),
                )
              : null,
        ),
        AppCard(
          key: const ValueKey<String>('auto_detail_source_card'),
          padding: const EdgeInsets.all(Tokens.s12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _sourceOptionRow(
                context,
                s,
                source,
                rowKey: ValueKey<String>('auto_detail_source_${source.packId}'),
                selected: true,
                enabled: true,
                onTap: null,
              ),
              if (fallbackText != null) ...<Widget>[
                const SizedBox(height: Tokens.s4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  child: Text(
                    fallbackText,
                    key: const ValueKey<String>(
                      'auto_detail_source_fallback_note',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _multiSourceCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final preferred = _formAPreferredPackId;
    final preferredUsable =
        preferred != null &&
        _usable.any(
          (AggregatedRuleSource source) => source.packId == preferred,
        );
    final autoSelected = preferred == null || !preferredUsable;
    final fallbackText = _formAFallbackText(s);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SectionHeader(
          s.autoRulesSourceTitle,
          key: const ValueKey<String>('auto_detail_source_header'),
        ),
        AppCard(
          key: const ValueKey<String>('auto_detail_source_card'),
          padding: const EdgeInsets.all(Tokens.s12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (_sourcePrefs.warnings.isNotEmpty) ...<Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  child: Text(
                    s.autoRulesSourceWarning,
                    key: const ValueKey<String>('auto_rules_source_warning'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
                const SizedBox(height: Tokens.s4),
              ],
              if (fallbackText != null) ...<Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
                  child: Text(
                    fallbackText,
                    key: const ValueKey<String>(
                      'auto_detail_source_fallback_note',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
                const SizedBox(height: Tokens.s4),
              ],
              _autoOptionRow(
                context,
                s,
                selected: autoSelected,
                enabled: !_sourceBusy,
                onTap: () => unawaited(_selectSourceForAllSlots(null)),
              ),
              for (final source in _active) ...<Widget>[
                const SizedBox(height: Tokens.s4),
                _sourceOptionRow(
                  context,
                  s,
                  source,
                  rowKey: ValueKey<String>(
                    'auto_detail_source_${source.packId}',
                  ),
                  selected: preferred == source.packId && source.versionUsable,
                  enabled: !_sourceBusy && source.versionUsable,
                  onTap: () =>
                      unawaited(_selectSourceForAllSlots(source.packId)),
                  showOpen: true,
                  openKey: ValueKey<String>(
                    'auto_detail_open_sub_${source.packId}',
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  bool _isOfficialSource(AggregatedRuleSource source) =>
      source.packId == kOfficialPackId;

  Widget _formBCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final slots = _group.packageSlots;
    if (slots.isEmpty) return const SizedBox.shrink();
    final index = _slotIndex.clamp(0, slots.length - 1);
    final slot = slots[index];
    final covering = _coveringActiveSources(slot);
    final usableCovering = <AggregatedRuleSource>[
      for (final source in covering)
        if (source.versionUsable) source,
    ];
    final fallbackText =
        slot.preferredPackId != null &&
            slot.effectiveSource?.packId != slot.preferredPackId &&
            usableCovering.isNotEmpty
        ? _sourceUnavailableFallbackText(slot.preferredPackId!, s)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SectionHeader(
          s.autoRulesSourceTitle,
          key: const ValueKey<String>('auto_detail_source_header'),
        ),
        AppCard(
          key: const ValueKey<String>('auto_detail_source_card'),
          padding: const EdgeInsets.all(Tokens.s12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    for (var i = 0; i < slots.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(right: Tokens.s8),
                        child: ChoiceChip(
                          key: ValueKey<String>(
                            'auto_detail_client_tab_${slots[i].pkgSpec}',
                          ),
                          selected: i == index,
                          onSelected: (_) => setState(() => _slotIndex = i),
                          label: Text(_packageLabel(s, slots[i])),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: Tokens.s8),
              if (covering.isEmpty) ...<Widget>[
                Text(
                  s.autoRulesNoRuleSummary,
                  key: const ValueKey<String>('auto_detail_slot_no_rules'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                _shadowingBlock(context, s, slot),
              ] else ...<Widget>[
                if (_sourcePrefs.warnings.isNotEmpty) ...<Widget>[
                  Text(
                    s.autoRulesSourceWarning,
                    key: const ValueKey<String>('auto_rules_source_warning'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                ],
                if (fallbackText != null) ...<Widget>[
                  Text(
                    fallbackText,
                    key: const ValueKey<String>(
                      'auto_detail_source_fallback_note',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                ],
                if (usableCovering.length >= 2) ...<Widget>[
                  Text(
                    s.autoRulesPriorityFallbackNote,
                    key: const ValueKey<String>(
                      'auto_detail_priority_fallback_note',
                    ),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                ],
                for (final source in covering) ...<Widget>[
                  _sourceOptionRow(
                    context,
                    s,
                    source,
                    rowKey: ValueKey<String>(
                      'auto_detail_source_${source.packId}',
                    ),
                    selected: slot.effectiveSource?.packId == source.packId,
                    enabled: !_sourceBusy && source.versionUsable,
                    onTap: () => unawaited(
                      _selectSource(source.packId, pkgKey: slot.pkgSpec),
                    ),
                    showOpen: true,
                    openKey: ValueKey<String>(
                      'auto_detail_open_sub_${source.packId}',
                    ),
                  ),
                  const SizedBox(height: Tokens.s4),
                ],
                _shadowingBlock(context, s, slot),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _shadowingBlock(
    BuildContext context,
    RstarStrings s,
    PackageSlot slot,
  ) {
    if (slot.shadowedMoreSpecificPrefs.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    var anyValid = false;
    final lines = <String>[];
    for (final key in slot.shadowedMoreSpecificPrefs) {
      final preferred = preferredPackIdForPackage(_sourcePrefs.preferred, key);
      AggregatedRuleSource? selected;
      if (preferred != null) {
        for (final source in _group.allSources) {
          if (source.packId == preferred &&
              source.enabled &&
              source.valid &&
              source.versionUsable &&
              appHasScenes(source.ruleApp) &&
              source.packages.any(
                (String pkg) => packageSpecContains(pkg, key),
              )) {
            selected = source;
            break;
          }
        }
      }
      final client = _packageLabelForSpec(
        context,
        s,
        key,
        isPrefix: key.endsWith('.'),
      );
      if (selected != null) {
        anyValid = true;
        lines.add(
          s.autoRulesSourceShadowedValid(client, selected.entry.displayName),
        );
      } else {
        lines.add(s.autoRulesSourceShadowedStale(client));
      }
    }
    return Padding(
      key: const ValueKey<String>('auto_detail_shadowing_hint'),
      padding: const EdgeInsets.only(top: Tokens.s8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: Tokens.s4),
              child: Text(
                line,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const ValueKey<String>('auto_detail_clear_shadowing_btn'),
              onPressed: _sourceBusy
                  ? null
                  : () => unawaited(_clearShadowedPrefs(slot)),
              child: Text(
                anyValid
                    ? s.autoRulesClearShadowing
                    : s.autoRulesClearStaleShadowing,
              ),
            ),
          ),
        ],
      ),
    );
  }

  bool _versionCardApplies(RuleAppDto slice) =>
      slice.hasVersionConstraints ||
      slice.versionGroups.length > 1 ||
      slice.selectedVersionGroup != null ||
      slice.versionGroupFallback;

  bool _showVersionCard(RuleAppDto slice) => _versionCardApplies(slice);

  String _ignoreVersionHint(RuleAppDto slice, RstarStrings s) {
    if (!slice.hasVersionConstraints) {
      return s.autoRulesIgnoreVersionHintNone;
    }
    final constraint = ignoreVersionConstraintText(slice, s);
    final version = (_installedStatus?.versionName ?? '').trim();
    return version.isEmpty
        ? s.autoRulesIgnoreVersionHintUnknown(constraint)
        : s.autoRulesIgnoreVersionHint(constraint, version);
  }

  Widget _versionCard(BuildContext context, RstarStrings s, RuleAppDto slice) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final exact = _group.hasExactSinglePackageVersion;
    final ref = _versionReference();
    final autoSelected =
        slice.selectedVersionGroup == null || slice.versionGroupFallback;
    final storedOrFallback =
        slice.selectedVersionGroup != null || slice.versionGroupFallback;
    final autoEnabled = !_busy && (!slice.ignoreVersion || storedOrFallback);
    final groupEnabled = !_busy && !slice.ignoreVersion;
    final versionUnknown =
        _installed && _installedStatus != null && (ref == null);
    return AppCard(
      key: const ValueKey<String>('auto_detail_version_card'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!exact) ...<Widget>[
            Text(
              ref == null
                  ? s.autoRulesVersionUnverifiedNoRef
                  : s.autoRulesVersionUnverified(ref),
              key: const ValueKey<String>('auto_detail_version_unverified'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Tokens.s8),
          ],
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      s.autoRulesIgnoreVersion,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: Tokens.s4),
                    Text(
                      _ignoreVersionHint(slice, s),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                key: const ValueKey<String>('auto_rules_ignore_version_switch'),
                value: slice.ignoreVersion,
                onChanged: _busy ? null : _toggleIgnoreVersion,
              ),
            ],
          ),
          const SizedBox(height: Tokens.s8),
          Text(
            s.autoRulesVersionGroupTitle,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: Tokens.s8),
          _versionGroupRow(
            context,
            key: const ValueKey<String>('auto_rules_version_group_auto'),
            label: s.autoRulesVersionGroupAuto,
            selected: autoSelected,
            enabled: autoEnabled,
            onTap: autoEnabled ? () => _selectVersionGroup('auto') : null,
          ),
          if (slice.versionGroupFallback)
            Padding(
              key: const ValueKey<String>('auto_rules_version_group_fallback'),
              padding: const EdgeInsets.only(
                left: Tokens.s24,
                bottom: Tokens.s4,
              ),
              child: Text(
                s.autoRulesVersionGroupFallback,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ),
          if (slice.ignoreVersion)
            Padding(
              key: const ValueKey<String>(
                'auto_rules_version_group_ignore_note',
              ),
              padding: const EdgeInsets.only(bottom: Tokens.s4),
              child: Text(
                s.autoRulesVersionGroupIgnoreNote,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          for (final group in slice.versionGroups)
            _versionGroupRow(
              context,
              key: ValueKey<String>('auto_rules_version_group_${group.id}'),
              label: versionGroupSummary(group, s),
              selected:
                  !slice.versionGroupFallback &&
                  slice.selectedVersionGroup == group.id,
              enabled: groupEnabled,
              onTap: groupEnabled ? () => _selectVersionGroup(group.id) : null,
            ),
          if (exact && versionUnknown)
            Padding(
              key: const ValueKey<String>(
                'auto_rules_version_group_unknown_hint',
              ),
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                s.autoRulesVersionGroupUnknownHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _versionGroupRow(
    BuildContext context, {
    required Key key,
    required String label,
    required bool selected,
    required bool enabled,
    required VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final color = enabled ? scheme.onSurface : scheme.onSurfaceVariant;
    return InkWell(
      key: key,
      borderRadius: Tokens.br8,
      onTap: enabled ? onTap : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
          child: Row(
            children: <Widget>[
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: Tokens.iconMd,
                color: enabled
                    ? (selected ? scheme.primary : scheme.onSurfaceVariant)
                    : scheme.onSurfaceVariant.withValues(alpha: 0.5),
              ),
              const SizedBox(width: Tokens.s8),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(color: color),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String? _displayedSourceName(RuleAppDto slice) {
    for (final source in _group.allSources) {
      if (source.ruleApp.key == slice.key) return source.entry.displayName;
    }
    return null;
  }

  Widget _scenesSection(
    BuildContext context,
    RstarStrings s,
    RuleAppDto slice,
  ) {
    final locale = Localizations.localeOf(context).languageCode;
    final disabled = _group.disabledState == AppDisabledState.disabled;
    final currentName = _active.length > 1 ? _displayedSourceName(slice) : null;
    final headerTitle = currentName != null && currentName.isNotEmpty
        ? s.autoRulesScenesCurrentSource(currentName)
        : s.autoRulesScenesTitle;
    final children = <Widget>[
      SectionHeader(
        headerTitle,
        key: const ValueKey<String>('auto_detail_scenes_header'),
      ),
      for (final scene in slice.scenes) ...<Widget>[
        const SizedBox(height: Tokens.s12),
        _sceneCard(context, s, locale, slice, scene),
      ],
    ];
    return Opacity(
      opacity: disabled ? 0.65 : 1,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _sceneCard(
    BuildContext context,
    RstarStrings s,
    String locale,
    RuleAppDto slice,
    RuleSceneDto scene,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabledCount = scene.modes
        .where((RuleModeStateDto mode) => mode.enabled)
        .length;
    final constrainedVersions = scene.versions
        .where((RuleVersionDto version) => version.kind != 'none')
        .toList(growable: false);
    final singleMode = scene.modes.length <= 1;
    return AppCard(
      key: ValueKey<String>('auto_detail_scene_${scene.id}'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            key: ValueKey<String>('auto_scene_header_${scene.id}'),
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Column(
                  key: ValueKey<String>('auto_scene_info_${scene.id}'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      sceneDisplayName(scene, s, locale),
                      style: theme.textTheme.titleMedium,
                    ),
                    if (scene.aliases.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: Tokens.s4),
                        child: Text(
                          s.autoRulesAliases(scene.aliases.join(', ')),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    for (final version in constrainedVersions)
                      Padding(
                        padding: const EdgeInsets.only(top: Tokens.s4),
                        child: Text(
                          '${s.autoRulesVersionLine(version.ruleId, versionConstraintText(version, s))}'
                          '${slice.ignoreVersion ? ' · ${s.autoRulesVersionIgnored}' : ''}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: slice.ignoreVersion
                                ? scheme.onSurfaceVariant
                                : scheme.onSurface,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: Tokens.s8),
              Switch(
                key: ValueKey<String>('auto_scene_switch_${scene.id}'),
                value: scene.enabled,
                onChanged: _busy
                    ? null
                    : (bool value) =>
                          unawaited(_toggleScene(slice, scene, value)),
              ),
            ],
          ),
          if (scene.modes.isNotEmpty) ...<Widget>[
            const SizedBox(height: Tokens.s4),
            Container(
              height: Tokens.borderWidth,
              color: Tokens.hairlineOf(context),
            ),
            const SizedBox(height: Tokens.s4),
            for (final mode in scene.modes)
              _modeToggle(
                context,
                s,
                slice,
                scene,
                mode,
                enabledCount,
                singleMode: singleMode,
              ),
          ],
        ],
      ),
    );
  }

  Widget _modeCheckbox(
    BuildContext context, {
    required Key key,
    required bool checked,
    required bool active,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final color = active
        ? (checked ? scheme.primary : scheme.onSurfaceVariant)
        : scheme.onSurfaceVariant.withValues(alpha: 0.5);
    return SizedBox(
      key: key,
      width: Tokens.iconMd,
      height: Tokens.iconMd,
      child: Icon(
        checked ? Icons.check_box : Icons.check_box_outline_blank,
        size: Tokens.iconMd,
        color: color,
      ),
    );
  }

  Widget _modeToggle(
    BuildContext context,
    RstarStrings s,
    RuleAppDto slice,
    RuleSceneDto scene,
    RuleModeStateDto mode,
    int enabledCount, {
    required bool singleMode,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isLastEnabled = mode.enabled && enabledCount <= 1;
    final canToggle = !_busy && scene.enabled && !isLastEnabled;
    final color = scene.enabled ? scheme.onSurface : scheme.onSurfaceVariant;
    final hint = singleMode
        ? s.autoRulesSceneSingleMode
        : (isLastEnabled ? s.autoRulesSceneKeepOneMode : null);
    final token = ruleModeToken(mode.mode);
    return InkWell(
      key: ValueKey<String>('auto_scene_mode_${scene.id}_$token'),
      borderRadius: Tokens.br8,
      onTap: canToggle
          ? () => unawaited(_toggleMode(slice, scene, mode.mode))
          : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Tokens.touchTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              _modeCheckbox(
                context,
                key: ValueKey<String>(
                  'auto_scene_mode_check_${scene.id}_$token',
                ),
                checked: mode.enabled,
                active: scene.enabled,
              ),
              const SizedBox(width: Tokens.s12),
              Expanded(
                flex: 3,
                child: Text(
                  ruleModeLabel(mode.mode, s),
                  style: theme.textTheme.bodyMedium?.copyWith(color: color),
                ),
              ),
              if (hint != null) ...<Widget>[
                const SizedBox(width: Tokens.s8),
                Flexible(
                  flex: 2,
                  child: Text(
                    hint,
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _packageLabel(RstarStrings s, PackageSlot slot) =>
      _packageLabelForSpec(
        context,
        s,
        slot.pkgSpec,
        isPrefix: slot.isPrefixFallback,
      );

  String _packageLabelForSpec(
    BuildContext context,
    RstarStrings s,
    String spec, {
    required bool isPrefix,
  }) {
    final explicit = switch (spec) {
      'com.taobao.taobao' => s.autoClientTaobao,
      'com.tmall.wireless' => s.autoClientTmall,
      'com.sankuai.meituan' => s.autoClientMeituan,
      'com.dianping.v1' => s.autoClientDianping,
      'com.sankuai.' => s.autoClientMeituanOther,
      'com.jingdong.app.mall' => s.autoAppJd,
      'com.jd.jrapp' => s.autoClientJdJr,
      'com.jd.waimai' => s.autoClientJdWaimai,
      'com.ss.android.ugc.aweme' => s.autoAppDouyin,
      'com.ss.android.ugc.' => s.autoClientDouyinOther,
      _ => null,
    };
    if (explicit != null) return explicit;
    final base = _group.builtinApp
        ? autoAppName(_group.appKey, s)
        : ((_group.customDisplayName?.trim().isNotEmpty ?? false)
              ? _group.customDisplayName!.trim()
              : _group.primaryPkg);
    return isPrefix ? s.autoClientOtherApps(base) : base;
  }
}
