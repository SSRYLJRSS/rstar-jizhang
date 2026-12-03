// 设置首屏（WP-21a 重写）：大标题「设置」+ 8 个入口卡片。
//
// 对照 `build-cache/orig-ui/28-settings.png` / `.txt`（bounds 以 .txt 为准）：
// 顺序、图标、主标题、副标题逐条照抄；卡片各自独立（原版为 8 张 cardView）。
//
// 路由：
// - 账本管理 → `/books`；主题与显示 → `ThemeSettingsPage`；关于 → `AboutPage`
//   （版本来自原生 PackageManager，RP-34）；
// - 其余 5 项在 release 隐藏（[kShowUnfinishedEntries]），debug 仍落占位页便于继续开发。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../l10n.dart';
import 'about_page.dart';
import 'placeholder_page.dart';
import 'theme_settings_page.dart';

/// 设置首屏页面。
class SettingsPage extends StatelessWidget {
  /// 创建设置页。
  const SettingsPage({super.key, this.showUnfinished = kShowUnfinishedEntries});

  /// 是否显示尚未实装的入口（release 默认 false）。
  final bool showUnfinished;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    // 原版图标为中性深灰（非主题主色），这里取 onSurfaceVariant 对齐观感。
    final iconColor = scheme.onSurfaceVariant;

    return Scaffold(
      // 大标题页（规格 07 开篇）：AppBar 只留返回箭头，标题在正文以 32sp 呈现。
      appBar: AppBar(),
      body: ListView(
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
            icon: Icons.sell_outlined,
            iconColor: iconColor,
            title: s.manageTagsShops,
            subtitle: s.tagColor,
            onTap: () => Navigator.of(context).pushNamed('/tags-shops'),
          ),
          _entry(
            icon: Icons.people_outline,
            iconColor: iconColor,
            title: s.manageMembers,
            subtitle: s.memberPickerTitle,
            onTap: () => Navigator.of(context).pushNamed('/members'),
          ),
          _entry(
            icon: Icons.link,
            iconColor: iconColor,
            title: s.linkTitle,
            subtitle: s.newLink,
            onTap: () => Navigator.of(context).pushNamed('/links'),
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
          if (showUnfinished)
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
          _entry(
            icon: Icons.notifications_none,
            iconColor: iconColor,
            title: s.dailyReminderTitle,
            subtitle: s.dailyReminderSubtitle,
            onTap: () => Navigator.of(context).pushNamed('/reminder'),
          ),
          _entry(
            icon: Icons.notifications_active_outlined,
            iconColor: iconColor,
            title: s.settingsNotifyTitle,
            subtitle: s.settingsNotifySubtitle,
            onTap: () => Navigator.of(context).pushNamed('/notifications'),
          ),
          if (showUnfinished) ...<Widget>[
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
            icon: Icons.help_outline,
            iconColor: iconColor,
            title: s.helpTitle,
            subtitle: s.helpIntro,
            onTap: () => Navigator.of(context).pushNamed('/help'),
          ),
          _entry(
            icon: Icons.info_outline,
            iconColor: iconColor,
            title: s.settingsAboutTitle,
            subtitle: s.settingsAboutSubtitle,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (BuildContext _) => const AboutPage(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 单张入口卡：图标 + 主标题 + 副标题 + chevron（B2「设置页加入右侧 chevron」）。
  Widget _entry({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return AppCard(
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
