// 应用规则详情页（ADR-0082 §2.4）。
//
// 只暴露有引擎效果的控件：场景开关、允许方式（至少保留一种）、忽略版本限制
// （所有可见应用均渲染）与应用关闭提示；不做优先顺序/上移下移/自动 OCR 兜底。
// 所有写入以 rule_catalog 读回结果为准。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/section_header.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';
import 'auto_rules_gateway.dart';
import 'auto_rules_overrides_file.dart';
import 'auto_scene_names.dart';
import 'auto_subscription_models.dart';
import '../../design/components/responsive_body.dart';

/// 应用规则详情页。
class AutoRuleDetailPage extends StatefulWidget {
  /// 创建详情页。
  const AutoRuleDetailPage({
    super.key,
    required this.gateway,
    required this.app,
    this.installed,
    this.initialAutoDisabled = false,
    this.initialOverridesWarning,
  });

  /// 数据与写入边界。
  final AutoRulesGateway gateway;

  /// 进入时的应用生效视图。
  final RuleAppDto app;

  /// 原生已装检测结果（版本名用于忽略版本副标题）。
  final InstalledAppStatus? installed;

  /// 该内置应用是否已在自动记账页被关闭。
  final bool initialAutoDisabled;

  /// 覆盖文件 warning（页顶提示）。
  final String? initialOverridesWarning;

  @override
  State<AutoRuleDetailPage> createState() => _AutoRuleDetailPageState();
}

class _AutoRuleDetailPageState extends State<AutoRuleDetailPage> {
  late RuleAppDto _app = widget.app;
  late bool _autoDisabled = widget.initialAutoDisabled;
  late String? _overridesWarning = widget.initialOverridesWarning;
  bool _busy = false;

  Map<String, SceneOverrideValue> _currentSceneValues() =>
      <String, SceneOverrideValue>{
        for (final scene in _app.scenes)
          scene.id: SceneOverrideValue(
            enabled: scene.enabled,
            modesOff: <RuleModeDto>{
              for (final m in scene.modes)
                if (!m.enabled) m.mode,
            },
          ),
      };

  Future<void> _apply({
    bool? ignoreVersion,
    Map<String, SceneOverrideValue>? scenes,
    String? versionGroup,
  }) async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      final catalog = await widget.gateway.writeAppOverride(
        app: _app,
        ignoreVersion: ignoreVersion ?? _app.ignoreVersion,
        scenes: scenes ?? _currentSceneValues(),
        versionGroup: versionGroup,
      );
      if (!mounted) return;
      RuleAppDto? updated;
      for (final app in catalog.apps) {
        if (app.key == _app.key) {
          updated = app;
          break;
        }
      }
      setState(() {
        if (updated != null) _app = updated;
        _overridesWarning = catalog.overrides.warning;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      final code = errorCodeOf(e);
      _toast(
        code == 'overrides_too_large'
            ? s.autoRulesOverridesTooLarge
            : s.autoRulesOverridesWriteFailed,
      );
    }
  }

  Future<void> _toggleIgnoreVersion(bool value) async {
    await _apply(ignoreVersion: value);
  }

  Future<void> _selectVersionGroup(String? versionGroup) async {
    await _apply(versionGroup: versionGroup);
  }

  Future<void> _toggleScene(RuleSceneDto scene, bool value) async {
    final scenes = _currentSceneValues();
    final current = scenes[scene.id]!;
    scenes[scene.id] = SceneOverrideValue(
      enabled: value,
      modesOff: current.modesOff,
    );
    await _apply(scenes: scenes);
  }

  Future<void> _toggleMode(RuleSceneDto scene, RuleModeDto mode) async {
    final enabledCount = scene.modes
        .where((RuleModeStateDto m) => m.enabled)
        .length;
    final isEnabled = scene.modes.any(
      (RuleModeStateDto m) => m.mode == mode && m.enabled,
    );
    // 不允许取消最后一种方式。
    if (isEnabled && enabledCount <= 1) return;
    final scenes = _currentSceneValues();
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
    await _apply(scenes: scenes);
  }

  Future<void> _enableApp() async {
    if (_busy) return;
    final s = stringsOf(context);
    setState(() => _busy = true);
    try {
      await widget.gateway.setAppEnabled(key: _app.key, enabled: true);
      if (!mounted) return;
      setState(() {
        _autoDisabled = false;
        _busy = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy = false);
      _toast(s.autoActionFailed);
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final locale = Localizations.localeOf(context).languageCode;
    return Scaffold(
      appBar: AppBar(title: Text(ruleAppDisplayName(_app, s))),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            if (_overridesWarning != null) ...<Widget>[
              _warningCard(
                context,
                s.autoRulesOverridesWarning(_overridesWarning!),
                key: const ValueKey<String>(
                  'auto_rules_overrides_warning_card',
                ),
              ),
              const SizedBox(height: Tokens.s12),
            ],
            if (widget.installed?.installed != true) ...<Widget>[
              _notInstalledChip(context, s),
              const SizedBox(height: Tokens.s12),
            ],
            if (_autoDisabled) ...<Widget>[
              _autoDisabledCard(context, s),
              const SizedBox(height: Tokens.s12),
            ],
            _ignoreVersionCard(context, s),
            if (_showVersionGroupCard) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              _versionGroupCard(context, s),
            ],
            const SizedBox(height: Tokens.s12),
            SectionHeader(s.autoRulesScenesTitle),
            for (final scene in _app.scenes) ...<Widget>[
              const SizedBox(height: Tokens.s12),
              _sceneCard(context, s, locale, scene),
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

  Widget _notInstalledChip(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey<String>('auto_rules_not_installed_chip'),
        padding: const EdgeInsets.symmetric(horizontal: Tokens.s8, vertical: 2),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: Tokens.br8,
        ),
        child: Text(
          s.autoRulesNotInstalledTag,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Widget _autoDisabledCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    return AppCard(
      key: const ValueKey<String>('auto_rules_auto_disabled_card'),
      padding: const EdgeInsets.all(Tokens.s12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            s.autoRulesAppDisabledHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Tokens.s8),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.tonal(
              key: const ValueKey<String>('auto_rules_enable_app_button'),
              onPressed: _busy ? null : _enableApp,
              child: Text(s.autoRulesGoEnable),
            ),
          ),
        ],
      ),
    );
  }

  Widget _ignoreVersionCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final version = (widget.installed?.versionName ?? '').trim();
    final String hint;
    if (!_app.hasVersionConstraints) {
      hint = s.autoRulesIgnoreVersionHintNone;
    } else {
      final constraint = ignoreVersionConstraintText(_app, s);
      hint = version.isEmpty
          ? s.autoRulesIgnoreVersionHintUnknown(constraint)
          : s.autoRulesIgnoreVersionHint(constraint, version);
    }
    return AppCard(
      key: const ValueKey<String>('auto_rules_ignore_version_card'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s8,
        Tokens.s12,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  s.autoRulesIgnoreVersion,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: Tokens.s4),
                Text(
                  hint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            key: const ValueKey<String>('auto_rules_ignore_version_switch'),
            value: _app.ignoreVersion,
            onChanged: _busy ? null : _toggleIgnoreVersion,
          ),
        ],
      ),
    );
  }

  bool get _showVersionGroupCard =>
      !_app.builtin &&
      (_app.hasVersionConstraints ||
          _app.versionGroups.length > 1 ||
          _app.selectedVersionGroup != null ||
          _app.versionGroupFallback);

  bool get _versionGroupUnknown {
    final installed = widget.installed;
    if (installed == null || !installed.installed) return false;
    final name = (installed.versionName ?? '').trim();
    return name.isEmpty || installed.versionCode == null;
  }

  Widget _versionGroupCard(BuildContext context, RstarStrings s) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final autoSelected =
        _app.selectedVersionGroup == null || _app.versionGroupFallback;
    final storedOrFallback =
        _app.selectedVersionGroup != null || _app.versionGroupFallback;
    final autoEnabled = !_busy && (!_app.ignoreVersion || storedOrFallback);
    final groupEnabled = !_busy && !_app.ignoreVersion;
    return AppCard(
      key: const ValueKey<String>('auto_rules_version_group_card'),
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s16,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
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
          if (_app.versionGroupFallback)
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
          if (_app.ignoreVersion)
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
          for (final group in _app.versionGroups)
            _versionGroupRow(
              context,
              key: ValueKey<String>('auto_rules_version_group_${group.id}'),
              label: versionGroupSummary(group, s),
              selected:
                  !_app.versionGroupFallback &&
                  _app.selectedVersionGroup == group.id,
              enabled: groupEnabled,
              onTap: groupEnabled ? () => _selectVersionGroup(group.id) : null,
            ),
          if (_versionGroupUnknown)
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

  Widget _sceneCard(
    BuildContext context,
    RstarStrings s,
    String locale,
    RuleSceneDto scene,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabledCount = scene.modes
        .where((RuleModeStateDto m) => m.enabled)
        .length;
    final constrainedVersions = scene.versions
        .where((RuleVersionDto v) => v.kind != 'none')
        .toList();
    return AppCard(
      padding: const EdgeInsets.fromLTRB(
        Tokens.s16,
        Tokens.s12,
        Tokens.s8,
        Tokens.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  sceneDisplayName(scene, s, locale),
                  style: theme.textTheme.titleMedium,
                ),
              ),
              Switch(
                key: ValueKey<String>('auto_scene_switch_${scene.id}'),
                value: scene.enabled,
                onChanged: _busy ? null : (bool v) => _toggleScene(scene, v),
              ),
            ],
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
          for (final v in constrainedVersions)
            Padding(
              padding: const EdgeInsets.only(top: Tokens.s4),
              child: Text(
                '${s.autoRulesVersionLine(v.ruleId, versionConstraintText(v, s))}'
                '${_app.ignoreVersion ? ' · ${s.autoRulesVersionIgnored}' : ''}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: _app.ignoreVersion
                      ? scheme.onSurfaceVariant
                      : scheme.onSurface,
                ),
              ),
            ),
          const SizedBox(height: Tokens.s8),
          Wrap(
            spacing: Tokens.s8,
            runSpacing: Tokens.s4,
            children: <Widget>[
              for (final m in scene.modes)
                _modeToggle(context, s, scene, m, enabledCount),
            ],
          ),
        ],
      ),
    );
  }

  Widget _modeToggle(
    BuildContext context,
    RstarStrings s,
    RuleSceneDto scene,
    RuleModeStateDto m,
    int enabledCount,
  ) {
    final theme = Theme.of(context);
    final isLastEnabled = m.enabled && enabledCount <= 1;
    final canToggle = !_busy && scene.enabled && !isLastEnabled;
    final color = scene.enabled ? null : theme.colorScheme.onSurfaceVariant;
    return InkWell(
      key: ValueKey<String>(
        'auto_scene_mode_${scene.id}_${ruleModeToken(m.mode)}',
      ),
      borderRadius: Tokens.br8,
      onTap: canToggle ? () => _toggleMode(scene, m.mode) : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Checkbox(
            value: m.enabled,
            onChanged: canToggle ? (_) => _toggleMode(scene, m.mode) : null,
          ),
          Text(
            ruleModeLabel(m.mode, s),
            style: theme.textTheme.bodyMedium?.copyWith(color: color),
          ),
          const SizedBox(width: Tokens.s4),
        ],
      ),
    );
  }
}
