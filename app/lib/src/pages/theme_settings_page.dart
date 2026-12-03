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
import '../l10n.dart';
import '../theme_controller.dart';

/// 主题与显示页。
class ThemeSettingsPage extends StatelessWidget {
  /// 创建主题与显示页。
  const ThemeSettingsPage({super.key});

  /// 全局设置控制器（单例）。
  ThemeController get _ctrl => ThemeController.instance;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      // 大标题页（规格 07 开篇）：返回箭头 + 正文大标题。
      appBar: AppBar(),
      body: ValueListenableBuilder<ThemeSettings>(
        valueListenable: _ctrl.settings,
        builder: (BuildContext context, ThemeSettings settings, Widget? _) {
          final scheme = Theme.of(context).colorScheme;
          final iconColor = scheme.onSurfaceVariant;
          final valueStyle = Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant);

          return ListView(
            padding: const EdgeInsets.fromLTRB(
              Tokens.s8,
              Tokens.s8,
              Tokens.s8,
              Tokens.s32,
            ),
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s8,
                  Tokens.s8,
                  Tokens.s8,
                  Tokens.s16,
                ),
                child: Text(
                  s.settingsThemeTitle,
                  style: Theme.of(context).textTheme.headlineLarge,
                ),
              ),

              // ---- 主题外观 ----
              SectionHeader(s.themeSectionAppearance),
              _card(<Widget>[
                GroupedListTile(
                  icon: Icons.auto_awesome_outlined,
                  iconColor: iconColor,
                  title: s.themeDynamic,
                  // 未接线（WP-21c）：动态取色需要接入系统调色板能力，本次只落库不伪造效果。
                  subtitle: '${s.themeDynamicHint} · ${s.settingsNotWired}',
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
                _valueRow(
                  icon: Icons.text_fields,
                  iconColor: iconColor,
                  title: s.themeAmountFont,
                  value: s.themeAmountFontBuiltin,
                  valueStyle: valueStyle,
                  // 未接线（WP-21c）：当前只有「内置」一种字体，无可切换的实际效果。
                  subtitle: s.settingsNotWired,
                  onTap: () => _pickAmountFont(context, s),
                ),
                _valueRow(
                  icon: Icons.format_size,
                  iconColor: iconColor,
                  title: s.themeFontSize,
                  value: _fontSizeLabel(s, settings.fontSize),
                  valueStyle: valueStyle,
                  onTap: () => _pickFontSize(context, s, settings.fontSize),
                ),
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
                _valueRow(
                  icon: Icons.reorder,
                  iconColor: iconColor,
                  title: s.themeNavOrder,
                  value: _navOrderLabel(s, settings.navOrder),
                  valueStyle: valueStyle,
                  onTap: () => _pickNavOrder(context, s, settings.navOrder),
                ),
                GroupedListTile(
                  icon: Icons.view_agenda_outlined,
                  iconColor: iconColor,
                  title: s.themeBottomNav,
                  trailing: Switch(
                    value: settings.bottomNavVisible,
                    onChanged: (bool value) =>
                        _save(context, () => _ctrl.setBottomNavVisible(value)),
                  ),
                  onTap: () => _save(
                    context,
                    () => _ctrl.setBottomNavVisible(!settings.bottomNavVisible),
                  ),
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
                  // 未接线（WP-21c）：明细查询尚无「系统明细」字段过滤，本次只落库不伪造效果。
                  subtitle: s.settingsNotWired,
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
      showChevron: true,
      onTap: onTap,
    );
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
    return InkWell(
      onTap: () => Navigator.of(context).pop(value),
      borderRadius: Tokens.brFull,
      child: Tooltip(
        message: label ?? '',
        child: Container(
          width: Tokens.s32,
          height: Tokens.s32,
          decoration: BoxDecoration(
            color: value == 0 ? Theme.of(context).colorScheme.primary : color,
            shape: BoxShape.circle,
            border: Border.all(
              width: selected ? 3 : 1,
              color: selected
                  ? Theme.of(context).colorScheme.onSurface
                  : Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          child: selected
              ? const Icon(Icons.check, color: Colors.white, size: 16)
              : null,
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

  /// 金额字体：当前仅「内置」（原版同值，无第二档可选）。
  Future<void> _pickAmountFont(BuildContext context, RstarStrings s) async {
    final String? picked = await _pick<String>(
      context,
      title: s.themeAmountFont,
      current: ThemeController.amountFontBuiltin,
      options: <(String, String)>[
        (ThemeController.amountFontBuiltin, s.themeAmountFontBuiltin),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setAmountFont(picked));
  }

  /// 字体大小：小 / 标准 / 大。
  Future<void> _pickFontSize(
    BuildContext context,
    RstarStrings s,
    String current,
  ) async {
    final String? picked = await _pick<String>(
      context,
      title: s.themeFontSize,
      current: current,
      options: <(String, String)>[
        (ThemeController.fontSizeSmall, s.themeFontSizeSmall),
        (ThemeController.fontSizeStandard, s.themeFontSizeStandard),
        (ThemeController.fontSizeLarge, s.themeFontSizeLarge),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setFontSize(picked));
  }

  /// 主页导航顺序：三个 Tab 的全排列（标签用既有 Tab 文案拼接，不自造词）。
  Future<void> _pickNavOrder(
    BuildContext context,
    RstarStrings s,
    String current,
  ) async {
    final String? picked = await _pick<String>(
      context,
      title: s.themeNavOrder,
      current: current,
      options: <(String, String)>[
        for (final String order in ThemeController.navOrderOptions)
          (order, _navOrderLabel(s, order)),
      ],
    );
    if (picked == null || !context.mounted) return;
    await _save(context, () => _ctrl.setNavOrder(picked));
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

  /// 字体大小当前值的标签。
  String _fontSizeLabel(RstarStrings s, String value) => switch (value) {
    ThemeController.fontSizeSmall => s.themeFontSizeSmall,
    ThemeController.fontSizeLarge => s.themeFontSizeLarge,
    _ => s.themeFontSizeStandard,
  };

  /// 明细列表样式当前值的标签。
  String _detailStyleLabel(RstarStrings s, String value) => switch (value) {
    ThemeController.detailStyleCompact => s.themeDetailStyleCompact,
    _ => s.themeDetailStyleCard,
  };

  /// 导航顺序 → `首页-账户-报表`（与原版 30-set-display 的值文案同形）。
  String _navOrderLabel(RstarStrings s, String order) {
    return order
        .split(',')
        .map(
          (String key) => switch (key) {
            'home' => s.tabHome,
            'account' => s.tabAccount,
            _ => s.tabReport,
          },
        )
        .join('-');
  }

  // ---- 落库 ----

  /// 执行一次写入；失败弹 SnackBar 提示（成功的广播由 [ThemeController] 负责）。
  Future<void> _save(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (error) {
      debugPrint('ThemeSettingsPage save failed: $error');
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stringsOf(context).settingsSaveFailed)),
      );
    }
  }
}
