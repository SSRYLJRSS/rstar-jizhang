// 设置首屏（WP-21a / WP-12a）：大标题「设置」+ 入口卡片 + 节假日联网开关（A16）。
//
// 对照 `build-cache/orig-ui/28-settings.png` / `.txt`（bounds 以 .txt 为准）：
// 顺序、图标、主标题、副标题逐条照抄；卡片各自独立（原版为 8 张 cardView）。
//
// 路由：
// - 账本管理 → `/books`；主题与显示 → `ThemeSettingsPage`；关于 → `AboutPage`
//   （版本来自原生 PackageManager，RP-34）；
// - 成员管理入口保留（成员仅服务借贷对方）；标签与商家已退场（ADR-0081）；
// - 其余 3 项在 release 隐藏（[kShowUnfinishedEntries]），debug 仍落占位页便于继续开发。
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/picker_sheet.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../format.dart';
import '../holiday_service.dart';
import '../l10n.dart';
import '../rust/api.dart' show setConfig;
import '../theme_controller.dart';
import '../update/update_checker.dart';
import '../update/update_flow.dart';
import 'about_page.dart';
import 'placeholder_page.dart';
import 'theme_settings_page.dart';
import '../design/components/responsive_body.dart';

/// 设置页「语言」入口 Key（WP-15 B03）。
const Key settingsLanguageEntryKey = ValueKey<String>(
  'settings-language-entry',
);

/// 语言选择项 Key（`system` / `zh` / `en`）。
Key settingsLanguageOptionKey(String value) =>
    ValueKey<String>('settings-language-option-$value');

/// 设置首屏页面。
class SettingsPage extends StatefulWidget {
  /// 创建设置页。
  const SettingsPage({
    super.key,
    this.showUnfinished = kShowUnfinishedEntries,
    this.updateResult,
    this.readHolidayOnline,
    this.writeHolidayOnline,
  });

  /// 是否显示尚未实装的入口（release 默认 false）。
  final bool showUnfinished;

  /// 更新检查结果通知源（null = 全局 [UpdateFlow]）。
  final ValueListenable<UpdateResult?>? updateResult;

  /// 节假日联网开关读取（null = 读配置 `holiday_online_enabled`；测试可注入）。
  final HolidayConfigReader? readHolidayOnline;

  /// 节假日联网开关写入（null = 写配置 `holiday_online_enabled`；测试可注入）。
  final HolidayConfigWriter? writeHolidayOnline;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _holidayOnline = false;
  bool _holidayBusy = false;

  @override
  void initState() {
    super.initState();
    _loadHolidayOnline();
  }

  Future<void> _loadHolidayOnline() async {
    final enabled = await isHolidayOnlineEnabled(
      readConfig: widget.readHolidayOnline,
    );
    if (!mounted) return;
    setState(() => _holidayOnline = enabled);
  }

  Future<void> _toggleHolidayOnline(bool next) async {
    final s = stringsOf(context);
    if (next) {
      final agreed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(s.holidayOnlineConsentTitle),
          content: Text(s.holidayOnlineConsentBody),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(s.holidayOnlineConsentAgree),
            ),
          ],
        ),
      );
      if (agreed != true || !mounted) return;
    }
    setState(() => _holidayBusy = true);
    try {
      await (widget.writeHolidayOnline ??
          ((String k, String v) => setConfig(key: k, value: v)))(
        kHolidayOnlineEnabledKey,
        next ? '1' : '0',
      );
      if (!mounted) return;
      setState(() {
        _holidayOnline = next;
        _holidayBusy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _holidayBusy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
    }
  }

  /// 应用语言选择（B03）：写 `configs.app_language`、广播根 MaterialApp，
  /// 并由 ThemeController 同步 Android 13+ 原生语言（低版本如实降级）。
  Future<void> _pickLanguage(RstarStrings s, String current) async {
    final scheme = Theme.of(context).colorScheme;
    final picked = await PickerSheet.show<String>(
      context: context,
      title: s.settingsLanguageTitle,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Tokens.s8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (final value in ThemeController.appLanguageOptions)
              GroupedListTile(
                key: settingsLanguageOptionKey(value),
                icon: value == current
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked,
                iconColor: value == current ? scheme.primary : scheme.outline,
                title: s.appLanguageLabel(value),
                onTap: () => Navigator.of(context).pop(value),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s12,
                Tokens.s16,
                Tokens.s8,
              ),
              child: Text(
                s.settingsLanguageHint,
                style: TextStyle(
                  fontSize: Tokens.fontLabel,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted || picked == current) return;
    try {
      await ThemeController.instance.setAppLanguage(picked);
    } catch (e) {
      if (!mounted) return;
      final strings = stringsOf(context);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              userError(e, strings, fallback: strings.settingsSaveFailed),
            ),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    // 原版图标为中性深灰（非主题主色），这里取 onSurfaceVariant 对齐观感。
    final iconColor = scheme.onSurfaceVariant;

    return Scaffold(
      // 大标题页（规格 07 开篇）：AppBar 只留返回箭头，标题在正文以 32sp 呈现。
      appBar: AppBar(),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(0, Tokens.s8, 0, Tokens.s16),
              child: Text(
                s.entrySettings,
                style: Theme.of(context).textTheme.headlineLarge,
              ),
            ),
            SectionHeader(s.settingsSectionLedger),
            _entry(
              icon: Icons.book_outlined,
              iconColor: iconColor,
              title: s.settingsBooksTitle,
              subtitle: s.settingsBooksSubtitle,
              onTap: () => Navigator.of(context).pushNamed('/books'),
            ),
            _entry(
              icon: Icons.category_outlined,
              iconColor: iconColor,
              title: s.categoryManage,
              subtitle: s.settingsCategoriesSubtitle,
              onTap: () => Navigator.of(context).pushNamed('/categories'),
            ),
            _entry(
              icon: Icons.link,
              iconColor: iconColor,
              title: s.linkTitle,
              subtitle: s.settingsLinksSubtitle,
              onTap: () => Navigator.of(context).pushNamed('/links'),
            ),
            _entry(
              icon: Icons.people_outline,
              iconColor: iconColor,
              title: s.manageMembers,
              subtitle: s.settingsMembersSubtitle,
              onTap: () => Navigator.of(context).pushNamed('/members'),
            ),
            _entry(
              icon: Icons.edit_note,
              iconColor: iconColor,
              title: s.createDefaultsTitle,
              subtitle: s.defaultKind,
              onTap: () => Navigator.of(context).pushNamed('/create-settings'),
            ),
            SectionHeader(s.settingsSectionReport),
            _entry(
              icon: Icons.insights_outlined,
              iconColor: iconColor,
              title: s.settingsReportCustomTitle,
              subtitle: s.settingsReportCustomSubtitle,
              onTap: () => Navigator.of(context).pushNamed('/report-custom'),
            ),
            if (widget.showUnfinished)
              _entry(
                icon: Icons.pie_chart_outline,
                iconColor: iconColor,
                title: s.settingsChartTitle,
                subtitle: s.settingsChartSubtitle,
                onTap: () => _openPlaceholder(context, s.settingsChartTitle),
              ),
            SectionHeader(s.settingsSectionGeneral),
            _entry(
              icon: Icons.palette_outlined,
              iconColor: iconColor,
              title: s.settingsThemeTitle,
              subtitle: s.settingsThemeSubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => const ThemeSettingsPage(),
                ),
              ),
            ),
            ValueListenableBuilder<ThemeSettings>(
              valueListenable: ThemeController.instance.settings,
              builder: (BuildContext context, ThemeSettings settings, _) =>
                  _entry(
                    key: settingsLanguageEntryKey,
                    icon: Icons.translate_outlined,
                    iconColor: iconColor,
                    title: s.settingsLanguageTitle,
                    subtitle: s.appLanguageLabel(settings.appLanguage),
                    onTap: () => _pickLanguage(s, settings.appLanguage),
                  ),
            ),
            _entry(
              icon: Icons.notifications_active_outlined,
              iconColor: iconColor,
              title: s.settingsNotifyTitle,
              subtitle: s.settingsNotifySubtitle,
              onTap: () => Navigator.of(context).pushNamed('/reminder'),
            ),
            AppCard(
              padding: EdgeInsets.zero,
              margin: const EdgeInsets.only(bottom: Tokens.s8),
              child: SwitchListTile(
                key: const ValueKey<String>('holiday-online-switch'),
                secondary: Icon(Icons.event_note_outlined, color: iconColor),
                title: Text(s.holidayOnlineTitle),
                subtitle: Text(
                  _holidayOnline
                      ? s.holidayOnlineSubtitle
                      : s.holidayOnlineOffHint,
                ),
                value: _holidayOnline,
                onChanged: _holidayBusy ? null : _toggleHolidayOnline,
              ),
            ),
            if (widget.showUnfinished) ...<Widget>[
              _entry(
                icon: Icons.lock_outline,
                iconColor: iconColor,
                title: s.settingsLockTitle,
                subtitle: s.settingsLockSubtitle,
                onTap: () => _openPlaceholder(context, s.settingsLockTitle),
              ),
              _entry(
                icon: Icons.widgets_outlined,
                iconColor: iconColor,
                title: s.settingsMoreTitle,
                subtitle: s.settingsMoreSubtitle,
                onTap: () => _openPlaceholder(context, s.settingsMoreTitle),
              ),
            ],
            ValueListenableBuilder<UpdateResult?>(
              valueListenable:
                  widget.updateResult ?? UpdateFlow.instance.result,
              builder: (BuildContext context, UpdateResult? result, _) =>
                  _entry(
                    icon: Icons.info_outline,
                    iconColor: iconColor,
                    title: s.settingsAboutTitle,
                    subtitle: _aboutSubtitle(s, result),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) => const AboutPage(),
                      ),
                    ),
                  ),
            ),
          ],
        ),
      ),
    );
  }

  /// 单张入口卡：图标 + 主标题 + 副标题 + chevron（B2「设置页加入右侧 chevron」）。
  Widget _entry({
    Key? key,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return AppCard(
      key: key,
      padding: EdgeInsets.zero,
      margin: const EdgeInsets.only(bottom: Tokens.s8),
      onTap: onTap,
      child: GroupedListTile(
        icon: icon,
        iconColor: iconColor,
        title: title,
        subtitle: subtitle,
        showChevron: true,
      ),
    );
  }

  /// 关于入口副标题：有新版本/无法确定时给出摘要，其余保持原文案。
  String _aboutSubtitle(RstarStrings s, UpdateResult? result) =>
      switch (result) {
        UpdateAvailable(:final version) => s.updateNewVersion('v$version'),
        UpdateUnknown(:final reason) => s.updateLastCheck(
          updateReasonText(s, reason),
        ),
        _ => s.settingsAboutSubtitle,
      };

  /// 未实装二级页统一落占位页（标题用设置项文案，不新增 PageKey）。
  void _openPlaceholder(BuildContext context, String title) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            PlaceholderPage(pageKey: PageKey.settings, title: title),
      ),
    );
  }
}
