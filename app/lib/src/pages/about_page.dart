// 关于页（RP-34；UI-10 统一视觉）：真实展示应用名、版本名/构建号、包名、
// 开源许可与 Material 图标许可、本地数据说明，并提供手动检查更新。
//
// 版本信息唯一来源是原生 PackageManager（`PlatformChannel.appVersion`），
// Dart 不硬编码第二份版本号；读取失败显示「版本信息不可用」。
// 许可内容全部来自真实来源：开源许可用 Flutter 许可页（随包注册的各组件许可），
// Material 图标的授权声明为 Apache License 2.0，不自造许可条目。
//
// 更新检查只做查询：拿到结果后由用户点「去下载」在浏览器打开 Release 页，
// 应用内不下载、不安装（owner 决策）。

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../platform/channel.dart';
import '../update/update_checker.dart';
import '../update/update_flow.dart';

/// 版本信息读取函数（测试可注入）。
typedef AppVersionLoader = Future<AppVersion?> Function();

/// 手动检查函数（测试可注入；null = 全局 [UpdateFlow]）。
typedef UpdateCheckRunner = Future<UpdateResult?> Function({
  required bool manual,
});

/// 打开 URL 的函数（测试可注入；null = 系统浏览器）。
typedef UpdateUrlOpener = Future<bool> Function(String url);

/// 记住跳过版本（测试可注入）。
typedef UpdateSkipper = Future<void> Function(String version);

/// 关于页。
class AboutPage extends StatefulWidget {
  /// 创建关于页。
  const AboutPage({
    super.key,
    this.loadVersion,
    this.checkUpdate,
    this.openUrl,
    this.onSkipVersion,
    this.updateResult,
  });

  /// 版本读取（null = `PlatformChannel.appVersion()`）。
  final AppVersionLoader? loadVersion;

  /// 手动检查（null = 全局 [UpdateFlow]）。
  final UpdateCheckRunner? checkUpdate;

  /// 打开 URL（null = 系统浏览器）。
  final UpdateUrlOpener? openUrl;

  /// 记住跳过版本（null = 全局 [UpdateFlow]）。
  final UpdateSkipper? onSkipVersion;

  /// 结果通知源（null = 全局 [UpdateFlow]）。
  final ValueListenable<UpdateResult?>? updateResult;

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  AppVersion? _version;
  bool _loading = true;
  bool _checkingUpdate = false;
  UpdateResult? _lastResult;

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

  Future<bool> _openReleasePage(String url) =>
      (widget.openUrl ?? UpdateFlow.instance.openReleasePage)(url);

  /// 手动检查更新：三种结果分别走弹窗 / 一句话 / 原因弹窗。
  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    UpdateResult? checked;
    try {
      final runner = widget.checkUpdate ?? UpdateFlow.instance.check;
      checked = await runner(manual: true);
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
    if (!mounted || checked == null) return;
    final outcome = checked;
    setState(() => _lastResult = outcome);
    switch (outcome) {
      case UpdateAvailable():
        await _showAvailable(outcome);
      case UpToDate():
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(stringsOf(context).updateUpToDate)),
        );
      case UpdateUnknown():
        await _showUnknown(outcome);
    }
  }

  String _updateSubtitle(RstarStrings s, UpdateResult? result) {
    if (_checkingUpdate) return s.updateChecking;
    return switch (result) {
      UpdateAvailable(:final version) => s.updateNewVersion('v$version'),
      UpToDate() => s.updateUpToDate,
      UpdateUnknown(:final reason) => s.updateLastCheck(
        updateReasonText(s, reason),
      ),
      null => s.updateCheckHint,
    };
  }

  Future<void> _showAvailable(UpdateAvailable result) async {
    final s = stringsOf(context);
    final notes = sanitizeReleaseNotes(result.notes ?? '');
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          title: Text(s.updateAvailableTitle),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(s.updateVersionLine('v${result.version}')),
                if (result.sizeBytes != null) ...<Widget>[
                  const SizedBox(height: Tokens.s4),
                  Text(s.updateSizeLine(formatUpdateSize(result.sizeBytes!))),
                ],
                if (notes.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Tokens.s12),
                  Text(s.updateNotesTitle, style: theme.textTheme.titleSmall),
                  const SizedBox(height: Tokens.s4),
                  Text(notes),
                ],
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                unawaited(_skipVersion(result.version));
              },
              child: Text(s.updateSkipVersion),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(s.updateLater),
            ),
            TextButton(
              onPressed: () async {
                final opened = await _openReleasePage(kReleasePageUrl);
                if (!dialogContext.mounted) return;
                // 无论是否打开成功都先关掉结果弹窗；失败时再用独立的
                // 可复制链接弹窗说明，避免提示被长说明挤到视口之外。
                Navigator.of(dialogContext).pop();
                if (!opened && mounted) await _showOpenFailed();
              },
              child: Text(
                result.sizeBytes == null
                    ? s.updateViewRelease
                    : s.updateDownload,
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _showUnknown(UpdateUnknown result) async {
    final s = stringsOf(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.updateUnknownTitle),
        content: Text(updateReasonText(s, result.reason)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.close),
          ),
          TextButton(
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              final opened = await _openReleasePage(kReleasePageUrl);
              if (!opened && mounted) await _showOpenFailed();
            },
            child: Text(s.updateViewRelease),
          ),
        ],
      ),
    );
  }

  /// 浏览器打不开时展示可复制链接；不假装成功。
  Future<void> _showOpenFailed() async {
    final s = stringsOf(context);
    final messenger = ScaffoldMessenger.of(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(s.updateOpenFailedTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s.updateOpenFailed),
            const SizedBox(height: Tokens.s8),
            SelectableText(kReleasePageUrl),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () async {
              var copied = true;
              try {
                await Clipboard.setData(
                  const ClipboardData(text: kReleasePageUrl),
                );
              } catch (_) {
                // 剪贴板不可用时仍保留可选文本，不阻断关闭。
                copied = false;
              }
              if (!dialogContext.mounted) return;
              Navigator.of(dialogContext).pop();
              if (copied && mounted) {
                messenger.showSnackBar(
                  SnackBar(content: Text(s.updateLinkCopied)),
                );
              }
            },
            child: Text(s.updateCopyLink),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s.close),
          ),
        ],
      ),
    );
  }

  Future<void> _skipVersion(String version) async {
    try {
      await (widget.onSkipVersion ?? UpdateFlow.instance.skipVersion)(version);
      if (mounted) setState(() => _lastResult = null);
    } catch (_) {
      // 跳过状态写失败不弹错：下次检查最多再提示一次。
    }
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
          const SizedBox(height: Tokens.s8),
          ValueListenableBuilder<UpdateResult?>(
            valueListenable: widget.updateResult ?? UpdateFlow.instance.result,
            builder: (BuildContext context, UpdateResult? external, _) =>
                AppCard(
                  padding: EdgeInsets.zero,
                  child: GroupedListTile(
                    icon: Icons.system_update_alt,
                    iconColor: neutral,
                    title: s.updateCheckTitle,
                    subtitle: _updateSubtitle(s, _lastResult ?? external),
                    showChevron: true,
                    onTap: _checkingUpdate ? null : _checkForUpdate,
                  ),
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

/// 安装包大小文案（纯展示换算，不参与金额/账务口径）。
String formatUpdateSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  return '${(kb / 1024).toStringAsFixed(1)} MB';
}
