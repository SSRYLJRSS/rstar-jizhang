// 主题与显示页（WP-21a 新建）：深色模式 / 收支配色 / 字体 / 导航 / 明细样式。
//
// 对照 `build-cache/orig-ui/30-set-display.png` / `.txt`：
// 三个分组（主题外观 / 首页导航 / 数据展示）与各项顺序照抄；
// 原版是「无卡片的分行列表」，按 ADR-0017 B2 新语言改为「分组标题 + 整宽卡片」。
//
// 数据口径（WP-21 §2 / 规格 §9「设置项读写」）：
// - 一律 `getConfig` / `setConfig`（键见 `lib/src/theme_controller.dart` 的
//   `ThemeController.key*`，字面量来源 `crates/rstar-bridge/src/api.rs` CONFIG_KEY_*）；
// - 每次改动「先落库 → 再广播」：写成功后 `ThemeController.settings` 通知，
//   根 `MaterialApp` 立即换主题（深色/浅色/跟随系统当场生效，重启保持）；
// - 写失败弹 SnackBar（不静默丢改动）。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../theme_controller.dart';
import '../design/components/responsive_body.dart';

/// 色盘圆点底色：默认项固定品牌蓝常量，不读取当前主题 `primary`，
/// 避免已选种子色反过来改写「默认」色点的视觉身份。
@visibleForTesting
Color seedDotColor(BuildContext context, int value, Color? color) {
  if (value == 0) {
    return Tokens.isDark(context) ? Tokens.accentDark : Tokens.accentLight;
  }
  return color ?? Tokens.transparent;
}

/// 勾选标记颜色：按圆点底色相对亮度选黑/白中对比度更高的一侧，
/// 保证自选浅色/深色背景下勾都清晰可辨。
@visibleForTesting
Color seedDotCheckColor(Color background) {
  final luminance = background.computeLuminance();
  final contrastWithWhite = 1.05 / (luminance + 0.05);
  final contrastWithBlack = (luminance + 0.05) / 0.05;
  return contrastWithWhite >= contrastWithBlack
      ? Tokens.inkWhite
      : Tokens.inkBlack;
}

/// 主题与显示页。
class ThemeSettingsPage extends StatefulWidget {
  /// 创建主题与显示页。
  const ThemeSettingsPage({super.key});

  @override
  State<ThemeSettingsPage> createState() => _ThemeSettingsPageState();
}

class _ThemeSettingsPageState extends State<ThemeSettingsPage> {
  /// 全局设置控制器（单例）。
  ThemeController get _ctrl => ThemeController.instance;

  /// 滑块拖动中的临时档位下标；松手持久化成功后清空，失败回滚到快照值。
  int? _dragFontIndex;

  /// 关闭「跟随系统」时回到的上一固定档（未选过则回到中档）。
  String _lastFixedFontScaleMode = ThemeController.fontScaleModeFixedM;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      // 二级页统一紧凑标题栏；一级设置总页才保留正文大标题。
      appBar: AppBar(title: Text(s.settingsThemeTitle)),
      body: ResponsiveBody(
        child: ValueListenableBuilder<ThemeSettings>(
          valueListenable: _ctrl.settings,
          builder: (BuildContext context, ThemeSettings settings, Widget? _) {
            final scheme = Theme.of(context).colorScheme;
            final iconColor = scheme.onSurfaceVariant;
            final valueStyle = Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant);

            return ListView(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s32,
              ),
              children: <Widget>[
                // ---- 主题外观 ----
                SectionHeader(s.themeSectionAppearance),
                _card(<Widget>[
                  GroupedListTile(
                    icon: Icons.auto_awesome_outlined,
                    iconColor: iconColor,
                    title: s.themeDynamic,
                    subtitle: s.themeDynamicHint,
                    trailing: Switch(
                      value: settings.dynamicTheme,
                      onChanged: (bool value) =>
                          _save(context, () => _ctrl.setDynamicTheme(value)),
                    ),
                    onTap: () => _save(
                      context,
                      () => _ctrl.setDynamicTheme(!settings.dynamicTheme),
                    ),
                  ),
                  _valueRow(
                    icon: Icons.dark_mode_outlined,
                    iconColor: iconColor,
                    title: s.themeDarkMode,
                    value: _themeModeLabel(s, settings.themeMode),
                    valueStyle: valueStyle,
                    onTap: () => _pickThemeMode(context, s, settings.themeMode),
                  ),
                  _valueRow(
                    icon: Icons.color_lens_outlined,
                    iconColor: iconColor,
                    title: s.themeSeed,
                    value: settings.seedColor == 0
                        ? s.themeSeedDefault
                        : '#${settings.seedColor.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}',
                    valueStyle: valueStyle,
                    onTap: () => _pickSeedColor(context, s, settings.seedColor),
                  ),
                  _valueRow(
                    icon: Icons.palette_outlined,
                    iconColor: iconColor,
                    title: s.themeAmountColor,
                    value: settings.amountColorSwap
                        ? s.themeAmountColorSwapShort
                        : s.themeAmountColorDefaultShort,
                    valueStyle: valueStyle,
                    onTap: () =>
                        _pickAmountColor(context, s, settings.amountColorSwap),
                  ),
                  _fontSizeControl(context, s, settings, iconColor: iconColor),
                ]),

                // ---- 首页导航 ----
                SectionHeader(s.themeSectionHomeNav),
                _card(<Widget>[
                  _valueRow(
                    icon: Icons.dashboard_customize_outlined,
                    iconColor: iconColor,
                    title: s.themeCustomHome,
                    value: null,
                    valueStyle: valueStyle,
                    onTap: () =>
                        Navigator.of(context).pushNamed('/home-settings'),
                  ),
                  ReorderableListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    buildDefaultDragHandles: false,
                    itemCount: 3,
                    onReorderItem: (oldIndex, newIndex) {
                      final order = ThemeController.parseNavOrder(
                        settings.navOrder,
                      );
                      final item = order.removeAt(oldIndex);
                      order.insert(newIndex, item);
                      _save(context, () => _ctrl.setNavOrder(order.join(',')));
                    },
                    itemBuilder: (ctx, i) {
                      final order = ThemeController.parseNavOrder(
                        settings.navOrder,
                      );
                      final key = order[i];
                      final label = switch (key) {
                        'home' => s.tabHome,
                        'account' => s.tabAccount,
                        _ => s.tabReport,
                      };
                      return KeyedSubtree(
                        key: ValueKey<String>('nav-$key'),
                        child: GroupedListTile(
                          icon: Icons.reorder,
                          iconColor: iconColor,
                          title: label,
                          trailing: ReorderableDelayedDragStartListener(
                            index: i,
                            child: const Padding(
                              padding: EdgeInsets.all(Tokens.s12),
                              child: Icon(Icons.drag_handle),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ]),

                // ---- 数据展示 ----
                SectionHeader(s.themeSectionData),
                _card(<Widget>[
                  _valueRow(
                    icon: Icons.view_list_outlined,
                    iconColor: iconColor,
                    title: s.themeDetailStyle,
                    subtitle: s.themeDetailStyleHint,
                    value: _detailStyleLabel(s, settings.detailListStyle),
                    valueStyle: valueStyle,
                    onTap: () =>
                        _pickDetailStyle(context, s, settings.detailListStyle),
                  ),
                  GroupedListTile(
                    icon: Icons.visibility_off_outlined,
                    iconColor: iconColor,
                    title: s.themeHideSystem,
                    subtitle: s.themeHideSystemHint,
                    trailing: Switch(
                      value: settings.hideSystemBill,
                      onChanged: (bool value) =>
                          _save(context, () => _ctrl.setHideSystemBill(value)),
                    ),
                    onTap: () => _save(
                      context,
                      () => _ctrl.setHideSystemBill(!settings.hideSystemBill),
                    ),
                  ),
                ]),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 分组卡片：整宽 16dp 连续圆角，行间不用分隔线（B1「分组卡片代替分隔线」）。
  Widget _card(List<Widget> rows) {
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );
  }

  /// 值型行：右侧当前值 + chevron，点开选择器 Sheet。
  Widget _valueRow({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String? value,
    required TextStyle? valueStyle,
    String? subtitle,
    required VoidCallback onTap,
  }) {
    return GroupedListTile(
      icon: icon,
      iconColor: iconColor,
      title: title,
      subtitle: subtitle,
      trailing: value == null
          ? null
          : Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: valueStyle,
            ),
      trailingMaxWidthFactor: 0.48,
      showChevron: true,
      onTap: onTap,
    );
  }

  /// 字体大小：五档固定滑块 + 跟随系统开关。
  ///
  /// 滑块拖动只更新本地预览标签，松手后才落库；跟随系统开启时滑块禁用，
  /// 并用当前档位标签明确显示系统档，避免误解两者同时生效。
  Widget _fontSizeControl(
    BuildContext context,
    RstarStrings s,
    ThemeSettings settings, {
    required Color iconColor,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final modes = ThemeController.fontScaleFixedModes;
    final isSystem =
        settings.fontScaleMode == ThemeController.fontScaleModeSystem;
    final savedIndex = modes.indexOf(settings.fontScaleMode);
    final fallbackIndex = modes.indexOf(ThemeController.fontScaleModeFixedM);
    final lastIndex = modes.indexOf(_lastFixedFontScaleMode);
    final activeIndex = isSystem
        ? (lastIndex < 0 ? fallbackIndex : lastIndex)
        : (_dragFontIndex ?? (savedIndex < 0 ? fallbackIndex : savedIndex));
    final safeIndex = activeIndex < 0 || activeIndex >= modes.length
        ? fallbackIndex
        : activeIndex;
    final activeMode = modes[safeIndex];
    final activeLabel = _fontScaleModeLabel(s, activeMode);
    final currentLabel = isSystem ? s.themeFontSizeFollowSystem : activeLabel;
    final disabledColor = scheme.onSurface.withValues(alpha: 0.38);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s12,
            Tokens.s16,
            0,
          ),
          child: Row(
            children: <Widget>[
              Icon(Icons.format_size, size: Tokens.iconLg, color: iconColor),
              const SizedBox(width: Tokens.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      s.themeFontSize,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: Tokens.s4),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          currentLabel,
                          key: const ValueKey<String>(
                            'theme-font-size-current-label',
                          ),
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: isSystem
                                ? scheme.onSurfaceVariant
                                : scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Tokens.s8),
          child: Semantics(
            label: s.themeFontSize,
            value: currentLabel,
            child: Tooltip(
              message: s.themeFontSize,
              child: SizedBox(
                height: Tokens.touchTarget,
                child: Slider(
                  key: const ValueKey<String>('theme-font-size-slider'),
                  value: safeIndex.toDouble(),
                  min: 0,
                  max: (modes.length - 1).toDouble(),
                  divisions: modes.length - 1,
                  label: activeLabel,
                  semanticFormatterCallback: (double value) {
                    final raw = value.round();
                    final index = raw < 0
                        ? 0
                        : (raw >= modes.length ? modes.length - 1 : raw);
                    return _fontScaleModeLabel(s, modes[index]);
                  },
                  onChanged: isSystem
                      ? null
                      : (double value) =>
                            setState(() => _dragFontIndex = value.round()),
                  onChangeEnd: isSystem
                      ? null
                      : (double value) => _commitFontIndex(value.round()),
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            0,
            Tokens.s16,
            Tokens.s4,
          ),
          child: Row(
            children: <Widget>[
              for (var i = 0; i < modes.length; i++)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 1),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        _fontScaleModeLabel(s, modes[i]),
                        key: ValueKey<String>(
                          'theme-font-size-tick-${modes[i]}',
                        ),
                        maxLines: 1,
                        softWrap: false,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          fontWeight: !isSystem && i == safeIndex
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: isSystem
                              ? disabledColor
                              : (i == safeIndex
                                    ? scheme.primary
                                    : scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        GroupedListTile(
          icon: Icons.phone_android_outlined,
          iconColor: iconColor,
          title: s.themeFontSizeFollowSystem,
          subtitle: isSystem
              ? s.themeFontSizeFollowSystemHint
              : s.themeFontSizeFixedHint,
          subtitleMaxLines: 4,
          trailing: Semantics(
            label: s.themeFontSizeFollowSystem,
            child: Tooltip(
              message: s.themeFontSizeFollowSystem,
              child: Switch(
                key: const ValueKey<String>('theme-font-size-system-switch'),
                value: isSystem,
                onChanged: (bool value) => _setSystemFontScale(value),
              ),
            ),
          ),
          onTap: () => _setSystemFontScale(!isSystem),
        ),
      ],
    );
  }

  Future<void> _commitFontIndex(int index) async {
    final modes = ThemeController.fontScaleFixedModes;
    final safeIndex = index < 0
        ? 0
        : (index >= modes.length ? modes.length - 1 : index);
    final mode = modes[safeIndex];
    final ok = await _save(context, () => _ctrl.setFontScaleMode(mode));
    if (!mounted) return;
    setState(() {
      _dragFontIndex = null;
      if (ok) _lastFixedFontScaleMode = mode;
    });
  }

  Future<void> _setSystemFontScale(bool enabled) async {
    final current = _ctrl.settings.value.fontScaleMode;
    if (enabled && ThemeController.fontScaleFixedModes.contains(current)) {
      _lastFixedFontScaleMode = current;
    }
    final target = enabled
        ? ThemeController.fontScaleModeSystem
        : (ThemeController.fontScaleFixedModes.contains(_lastFixedFontScaleMode)
              ? _lastFixedFontScaleMode
              : ThemeController.fontScaleModeFixedM);
    await _save(context, () => _ctrl.setFontScaleMode(target));
    if (!mounted) return;
    setState(() => _dragFontIndex = null);
  }

  // ---- 选择器 ----

  /// 通用单选 Sheet：选项左侧勾选圈，点选即 pop 出值（null = 取消）。
  Future<V?> _pick<V>(
    BuildContext context, {
    required String title,
    required V current,
    required List<(V, String)> options,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return PickerSheet.show<V>(
      context: context,
      title: title,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (final (V optionValue, String label) in options)
              GroupedListTile(
                icon: optionValue == current
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                iconColor: optionValue == current
                    ? scheme.primary
                    : scheme.outline,
                title: label,
                onTap: () => Navigator.of(context).pop(optionValue),
              ),
          ],
        ),
      ),
    );
  }

  /// 深色模式：跟随系统 / 浅色 / 深色（三选）。
  Future<void> _pickThemeMode(
    BuildContext context,
    RstarStrings s,
    ThemeMode current,
  ) async {
    final ThemeMode? picked = await _pick<ThemeMode>(
      context,
      title: s.themeDarkMode,
      current: current,
      options: <(ThemeMode, String)>[
        (ThemeMode.system, s.themeModeSystem),
        (ThemeMode.light, s.themeModeLight),
        (ThemeMode.dark, s.themeModeDark),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setThemeMode(picked));
  }

  /// 自选主题色：默认品牌蓝 + 令牌调色板（不引入第三方取色器）。
  Future<void> _pickSeedColor(
    BuildContext context,
    RstarStrings s,
    int current,
  ) async {
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.themeSeed),
        content: Wrap(
          spacing: Tokens.s12,
          runSpacing: Tokens.s12,
          children: <Widget>[
            _seedDot(ctx, 0, current, s.themeSeedDefault),
            for (final color in Tokens.categoryPalette)
              _seedDot(ctx, color.toARGB32(), current, null, color: color),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
        ],
      ),
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setSeedColor(picked));
  }

  Widget _seedDot(
    BuildContext context,
    int value,
    int current,
    String? label, {
    Color? color,
  }) {
    final selected = value == current;
    final dotColor = seedDotColor(context, value, color);
    final colorHex =
        '#${value.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}';
    final semanticsLabel = label ?? colorHex;
    return Semantics(
      button: true,
      selected: selected,
      label: semanticsLabel,
      child: Tooltip(
        message: semanticsLabel,
        child: InkWell(
          onTap: () => Navigator.of(context).pop(value),
          borderRadius: Tokens.brFull,
          child: SizedBox(
            width: Tokens.touchTarget,
            height: Tokens.touchTarget,
            child: Center(
              child: Container(
                width: Tokens.s32,
                height: Tokens.s32,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    width: selected ? 3 : 1,
                    color: selected
                        ? Theme.of(context).colorScheme.onSurface
                        : Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: selected
                    ? Icon(
                        Icons.check,
                        color: seedDotCheckColor(dotColor),
                        size: Tokens.iconSm,
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 收支配色：默认（支出红/收入绿）/ 互换（红涨绿跌）。
  Future<void> _pickAmountColor(
    BuildContext context,
    RstarStrings s,
    bool current,
  ) async {
    final bool? picked = await _pick<bool>(
      context,
      title: s.themeAmountColor,
      current: current,
      options: <(bool, String)>[
        (false, s.themeAmountColorDefault),
        (true, s.themeAmountColorSwap),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setAmountColorSwap(picked));
  }

  /// 明细列表样式：卡片 / 紧凑。
  Future<void> _pickDetailStyle(
    BuildContext context,
    RstarStrings s,
    String current,
  ) async {
    final String? picked = await _pick<String>(
      context,
      title: s.themeDetailStyle,
      current: current,
      options: <(String, String)>[
        (ThemeController.detailStyleCard, s.themeDetailStyleCard),
        (ThemeController.detailStyleCompact, s.themeDetailStyleCompact),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setDetailListStyle(picked));
  }

  // ---- 值 → 文案 ----

  /// 深色模式当前值的短标签。
  String _themeModeLabel(RstarStrings s, ThemeMode mode) => switch (mode) {
    ThemeMode.light => s.themeModeLight,
    ThemeMode.dark => s.themeModeDark,
    ThemeMode.system => s.themeModeSystem,
  };

  /// 字体缩放模式当前值的标签。
  String _fontScaleModeLabel(RstarStrings s, String value) => switch (value) {
    ThemeController.fontScaleModeFixedXs => s.themeFontSizeExtraSmall,
    ThemeController.fontScaleModeFixedS => s.themeFontSizeSmall,
    ThemeController.fontScaleModeFixedM => s.themeFontSizeMedium,
    ThemeController.fontScaleModeFixedL => s.themeFontSizeLarge,
    ThemeController.fontScaleModeFixedXl => s.themeFontSizeExtraLarge,
    ThemeController.fontScaleModeSystem => s.themeFontSizeFollowSystem,
    ThemeController.legacyFontScaleModeFixedSmall => s.themeFontSizeMedium,
    ThemeController.legacyFontScaleModeFixedLarge => s.themeFontSizeLarge,
    _ => s.themeFontSizeMedium,
  };

  /// 明细列表样式当前值的标签。
  String _detailStyleLabel(RstarStrings s, String value) => switch (value) {
    ThemeController.detailStyleCompact => s.themeDetailStyleCompact,
    _ => s.themeDetailStyleCard,
  };

  // ---- 落库 ----

  /// 执行一次写入；失败弹 SnackBar 提示（成功的广播由 [ThemeController] 负责）。
  Future<bool> _save(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
      return true;
    } catch (error) {
      debugPrint('ThemeSettingsPage save failed: ${errorText(error)}');
      if (!context.mounted) return false;
      final s = stringsOf(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(userError(error, s, fallback: s.settingsSaveFailed)),
        ),
      );
      return false;
    }
  }
}
