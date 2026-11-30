// 关于页（RP-34）：真实展示应用名、版本名/构建号、包名与本地数据说明。
//
// 版本信息唯一来源是原生 PackageManager（`PlatformChannel.appVersion`），
// Dart 不硬编码第二份版本号；读取失败显示「版本信息不可用」。

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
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

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final theme = Theme.of(context);
    final version = _version;
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsAboutTitle)),
      body: ListView(
        padding: const EdgeInsets.all(Tokens.s16),
        children: <Widget>[
          AppCard(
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
          const SizedBox(height: Tokens.s16),
          AppCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: <Widget>[
                _row(s.aboutVersionName, version?.versionName ?? '—'),
                const Divider(height: 1),
                _row(
                  s.aboutVersionCode,
                  version?.versionCode.toString() ?? '—',
                ),
                const Divider(height: 1),
                _row(s.aboutPackageName, version?.packageName ?? '—'),
              ],
            ),
          ),
          const SizedBox(height: Tokens.s24),
          SectionHeader(s.aboutPrivacyTitle),
          const SizedBox(height: Tokens.s8),
          AppCard(
            child: Text(
              s.aboutPrivacyBody,
              style: theme.textTheme.bodyMedium,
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
          Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
          Text(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
