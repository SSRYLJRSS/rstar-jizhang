// 设置首屏（WP-21a / WP-12a / #76）：大标题「设置」+ 入口卡片（含联网控制入口）。
//
// 对照原版设置界面截图与层级实测（内部截图不入库）：
// 顺序、图标、主标题、副标题逐条照抄；卡片各自独立（原版为 8 张 cardView）。
//
// 路由：
// - 账本管理 → `/books`；主题与显示 → `ThemeSettingsPage`；关于 → `AboutPage`
//   （版本来自原生 PackageManager，RP-34）；
// - 开发者选项 → `DeveloperOptionsPage`（常驻「通用 → 关于」上方，默认关闭）；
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
import '../l10n.dart';
import '../network_gate.dart';
import '../theme_controller.dart';
import '../update/update_checker.dart';
import '../update/update_flow.dart';
import 'about_page.dart';
import 'backup_page.dart';
import 'developer_options_page.dart';
import 'network_control_page.dart';
import 'placeholder_page.dart';
import 'theme_settings_page.dart';
import '../design/components/responsive_body.dart';

/// 设置页「语言」入口 Key（WP-15 B03）。
const Key settingsLanguageEntryKey = ValueKey<String>(
  'settings-language-entry',
);

/// 设置页「联网控制」入口 Key。
const Key settingsNetworkControlEntryKey = ValueKey<String>(
  'settings-network-control-entry',
);

/// 设置页「备份与同步」入口 Key。
const Key settingsBackupEntryKey = ValueKey<String>('settings-backup-entry');

/// 设置页「开发者选项」入口 Key。
const Key settingsDeveloperOptionsEntryKey = ValueKey<String>(
  'settings-developer-options-entry',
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
  });

  /// 是否显示尚未实装的入口（release 默认 false）。
  final bool showUnfinished;

  /// 更新检查结果通知源（null = 全局 [UpdateFlow]）。
  final ValueListenable<UpdateResult?>? updateResult;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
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
            _entry(
              key: settingsNetworkControlEntryKey,
              icon: Icons.wifi_tethering_outlined,
              iconColor: iconColor,
              title: s.networkControlTitle,
              subtitle: s.networkControlEntrySubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => const NetworkControlPage(),
                ),
              ),
            ),
            _entry(
              key: settingsBackupEntryKey,
              icon: Icons.cloud_upload_outlined,
              iconColor: iconColor,
              title: s.backupSyncTitle,
              subtitle: s.settingsBackupSubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => const BackupPage(),
                ),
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
            _entry(
              key: settingsDeveloperOptionsEntryKey,
              icon: Icons.developer_mode_outlined,
              iconColor: iconColor,
              title: s.devOptionsTitle,
              subtitle: s.settingsDeveloperOptionsSubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext _) => const DeveloperOptionsPage(),
                ),
              ),
            ),
            ListenableBuilder(
              listenable: NetworkGate.instance,
              builder: (BuildContext context, _) =>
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

  /// 关于入口副标题：总开关关闭优先显示关闭原因（不显示旧更新失败原因），
  /// 开启时有新版本/无法确定时给出摘要，其余保持原文案。
  String _aboutSubtitle(RstarStrings s, UpdateResult? result) {
    if (!NetworkGate.instance.enabled) return s.updateReasonNetworkDisabled;
    return switch (result) {
      UpdateAvailable(:final version) => s.updateNewVersion('v$version'),
      UpdateUnknown(:final reason) => s.updateLastCheck(
        updateReasonText(s, reason),
      ),
      _ => s.settingsAboutSubtitle,
    };
  }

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
