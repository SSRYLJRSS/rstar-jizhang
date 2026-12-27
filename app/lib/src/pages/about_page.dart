// 关于页（RP-34；UI-10 统一视觉）：真实展示应用名、版本名/构建号、包名、
// 开源许可与 Material 图标许可、本地数据说明，并提供手动检查更新。
//
// 版本信息唯一来源是原生 PackageManager（`PlatformChannel.appVersion`），
// Dart 不硬编码第二份版本号；读取失败显示「版本信息不可用」。
// 许可内容全部来自真实来源：开源许可用 Flutter 许可页（随包注册的各组件许可），
// Material 图标的授权声明为 Apache License 2.0，不自造许可条目。
//
// 更新检查只做查询：拿到结果后由用户点「打开下载页」在浏览器打开 Release 页，
// 应用内不下载、不安装（owner 决策）。

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../platform/channel.dart';
import '../update/update_checker.dart';
import '../update/update_dialogs.dart';
import '../update/update_flow.dart';
import '../design/components/responsive_body.dart';
import 'network_control_page.dart';

/// 版本信息读取函数（测试可注入）。
typedef AppVersionLoader = Future<AppVersion?> Function();

/// 手动检查函数（测试可注入；null = 全局 [UpdateFlow]）。
typedef UpdateCheckRunner = Future<UpdateResult?> Function({
  required bool manual,
});

/// 打开 URL 的函数（测试可注入；null = 系统浏览器；返回详细结果）。
typedef UpdateUrlOpener = Future<PlatformActionResult> Function(String url);

/// 关于页「检查更新」行 Key。
const Key aboutCheckUpdateKey = ValueKey<String>('about-check-update');

/// 关闭态「去联网控制」入口 Key。
const Key aboutNetworkControlGoKey = ValueKey<String>(
  'about-network-control-go',
);

/// 「自动检查更新」开关 Key。
const Key aboutAutoCheckSwitchKey = ValueKey<String>('about-auto-check-switch');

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
    this.autoCheck,
    this.onAutoCheckChanged,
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

  /// 「自动检查更新」开关值（null = 全局 [UpdateFlow]）。
  final ValueListenable<bool>? autoCheck;

  /// 切换自动检查（null = 全局 [UpdateFlow]）。
  final Future<void> Function(bool enabled)? onAutoCheckChanged;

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
    NetworkGate.instance.addListener(_onGateChanged);
    _load();
  }

  @override
  void dispose() {
    NetworkGate.instance.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onGateChanged() {
    // 总开关翻转只刷新禁用态/原因文案，不触发检查或写配置。
    if (mounted) setState(() {});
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

  Future<PlatformActionResult> _openReleasePage(String url) =>
      (widget.openUrl ?? UpdateFlow.instance.openReleasePageResult)(url);

  /// 手动检查更新：三种结果分别走弹窗 / 一句话 / 原因弹窗。
  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    if (!NetworkGate.instance.enabled) return;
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
      case UpToDate(:final skippedVersion):
        final s = stringsOf(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              skippedVersion == null
                  ? s.updateUpToDate
                  : s.updateIgnoredVersion('v$skippedVersion'),
            ),
          ),
        );
      case UpdateUnknown():
        await _showUnknown(outcome);
    }
  }

  String _updateSubtitle(RstarStrings s, UpdateResult? result) {
    if (!NetworkGate.instance.enabled) return s.updateReasonNetworkDisabled;
    if (_checkingUpdate) return s.updateChecking;
    return switch (result) {
      UpdateAvailable(:final version) => s.updateNewVersion('v$version'),
      UpToDate(:final skippedVersion) =>
        skippedVersion == null
            ? s.updateUpToDate
            : s.updateIgnoredVersion('v$skippedVersion'),
      UpdateUnknown(:final reason) => s.updateLastCheck(
        updateReasonText(s, reason),
      ),
      null => s.updateCheckHint,
    };
  }

  Future<void> _showAvailable(UpdateAvailable result) async {
    final action = await showUpdateAvailableDialog(context, result);
    if (!mounted) return;
    switch (action) {
      case UpdateAvailableAction.ignore:
        await _skipVersion(result.version);
        break;
      case UpdateAvailableAction.open:
        await _openDownload();
        break;
      case UpdateAvailableAction.later:
      case null:
        break;
    }
  }

  /// 打开下载页；失败时给可复制链接，不假装成功。
  Future<void> _openDownload() async {
    final result = await _openReleasePage(kReleasePageUrl);
    if (mounted) await showUpdateOpenResultDialog(context, result);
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
              final result = await _openReleasePage(kReleasePageUrl);
              if (mounted) await showUpdateOpenResultDialog(context, result);
            },
            child: Text(s.updateViewRelease),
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
      // 忽略状态写失败不弹错：下次检查最多再提示一次。
    }
  }

  Future<void> _setAutoCheck(bool enabled) async {
    try {
      await (widget.onAutoCheckChanged ?? UpdateFlow.instance.setAutoCheck)(
        enabled,
      );
    } catch (_) {
      // 开关写失败不弹错：界面按未改变处理（通知器没有变）。
    }
  }

  /// 关闭态「去联网控制」：真实页面入口，不走命名路由。
  void _openNetworkControl() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => const NetworkControlPage(),
      ),
    );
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
    final networkEnabled = NetworkGate.instance.enabled;
    final neutral = theme.colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(title: Text(s.settingsAboutTitle)),
      body: ResponsiveBody(
        child: ListView(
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
            ValueListenableBuilder<bool>(
              valueListenable:
                  widget.autoCheck ?? UpdateFlow.instance.autoCheck,
              builder: (BuildContext context, bool enabled, _) => AppCard(
                padding: EdgeInsets.zero,
                child: Column(
                  children: <Widget>[
                    ValueListenableBuilder<UpdateResult?>(
                      valueListenable:
                          widget.updateResult ?? UpdateFlow.instance.result,
                      builder:
                          (BuildContext context, UpdateResult? external, _) =>
                              GroupedListTile(
                                key: aboutCheckUpdateKey,
                                icon: Icons.system_update_alt,
                                iconColor: neutral,
                                title: s.updateCheckTitle,
                                subtitle: _updateSubtitle(
                                  s,
                                  _lastResult ?? external,
                                ),
                                showChevron: true,
                                onTap: networkEnabled && !_checkingUpdate
                                    ? _checkForUpdate
                                    : null,
                              ),
                    ),
                    if (!networkEnabled) ...<Widget>[
                      _divider(),
                      GroupedListTile(
                        key: aboutNetworkControlGoKey,
                        icon: Icons.wifi_tethering_outlined,
                        iconColor: neutral,
                        title: s.networkDisabledGo,
                        showChevron: true,
                        onTap: _openNetworkControl,
                      ),
                    ],
                    _divider(),
                    SwitchListTile(
                      key: aboutAutoCheckSwitchKey,
                      title: Text(s.updateAutoCheckTitle),
                      subtitle: Text(s.updateAutoCheckSubtitle),
                      value: enabled,
                      onChanged: networkEnabled ? _setAutoCheck : null,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: Tokens.s8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Tokens.s4),
              child: Text(
                s.updateAutoCheckBoundary,
                style: theme.textTheme.bodySmall?.copyWith(color: neutral),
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
