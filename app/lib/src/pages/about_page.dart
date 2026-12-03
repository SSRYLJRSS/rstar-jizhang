// 关于页（RP-34；UI-10 统一视觉）：真实展示应用名、版本名/构建号、包名、
// 开源许可与 Material 图标许可、本地数据说明。
//
// 版本信息唯一来源是原生 PackageManager（`PlatformChannel.appVersion`），
// Dart 不硬编码第二份版本号；读取失败显示「版本信息不可用」。
// 许可内容全部来自真实来源：开源许可用 Flutter 许可页（随包注册的各组件许可），
// Material 图标的授权声明为 Apache License 2.0，不自造许可条目。

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../platform/channel.dart';

/// 版本信息读取函数（测试可注入）。
typedef AppVersionLoader = Future<AppVersion?> Function();

/// 关于页。
class AboutPage extends StatefulWidget {
  /// 创建关于页。
  const AboutPage({super.key, this.loadVersion});

  /// 版本读取（null = `PlatformChannel.appVersion()`）。
  final AppVersionLoader? loadVersion;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  AppVersion? _version;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final loader = widget.loadVersion ?? PlatformChannel.appVersion;
    final version = await loader();
    if (!mounted) return;
    setState(() {
      _version = version;
      _loading = false;
    });
  }

  /// 开源许可：Flutter 许可页只列出真实注册的组件许可，不在这里手写清单。
  void _openLicenses(AppVersion? version) {
    final s = stringsOf(context);
    showLicensePage(
      context: context,
      applicationName: s.appName,
      applicationVersion: version == null
          ? null
          : '${version.versionName} (${version.versionCode})',
    );
  }

  /// Material 图标许可：Apache License 2.0 的简短授权声明。
  Future<void> _showMaterialIconsLicense() async {
    final s = stringsOf(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.aboutMaterialIcons),
        content: Text(s.aboutMaterialIconsBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final version = _version;
    final neutral = theme.colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsAboutTitle)),
      body: ListView(
        padding: const EdgeInsets.all(Tokens.s16),
        children: <Widget>[
          AppCard(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                ClipRRect(
                  borderRadius: Tokens.br12,
                  child: Image.asset(
                    'assets/brand/app_icon.png',
                    width: 56,
                    height: 56,
                    // 图标是静态品牌资源，命中缓存后不重复解码
                    cacheWidth: 112,
                    fit: BoxFit.cover,
                  ),
                ),
                const SizedBox(width: Tokens.s16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(s.appName, style: theme.textTheme.headlineSmall),
                      const SizedBox(height: Tokens.s4),
                      Text(
                        _versionText(s, version),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s16),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                _row(s.aboutVersionName, version?.versionName ?? '—'),
                _divider(),
                _row(
                  s.aboutVersionCode,
                  version?.versionCode.toString() ?? '—',
                ),
                _divider(),
                _row(s.aboutPackageName, version?.packageName ?? '—'),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s24),
          SectionHeader(s.aboutPrivacyTitle),
          const SizedBox(height: Tokens.s8),
          AppCard(
            child: Text(s.aboutPrivacyBody, style: theme.textTheme.bodyMedium),
          ),
          const SizedBox(height: Tokens.s24),
          SectionHeader(s.aboutLicenses),
          const SizedBox(height: Tokens.s8),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                GroupedListTile(
                  icon: Icons.description_outlined,
                  iconColor: neutral,
                  title: s.aboutLicenses,
                  subtitle: s.aboutLicensesHint,
                  showChevron: true,
                  onTap: () => _openLicenses(version),
                ),
                _divider(),
                GroupedListTile(
                  icon: Icons.image_outlined,
                  iconColor: neutral,
                  title: s.aboutMaterialIcons,
                  showChevron: true,
                  onTap: _showMaterialIconsLicense,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _versionText(RstarStrings s, AppVersion? version) {
    if (_loading) return s.aboutVersionLoading;
    if (version == null) return s.aboutVersionUnavailable;
    return '${s.aboutVersion} ${version.versionName} (${version.versionCode})';
  }

  Widget _row(String label, String value) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s12,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ),
          // 包名等长值在窄屏省略，不把行撑破
          Flexible(
            flex: 2,
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider() => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}
