// 联网控制页（#76b / ADR-0091）：总开关、各功能联网状态与节假日子开关。
//
// UI 名固定「联网控制」，不叫「联网权限」（避免与系统运行时权限混淆）。
// 各功能行只做静态说明与真实跳转，不加载 5 套实时状态；总开关关闭时子开关
// 保留原值只禁用，不弹同意、不写配置、不发请求（Q3 不立即补跑、Q4 不硬杀）。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../holiday_service.dart';
import '../l10n.dart';
import '../network_gate.dart';
import '../rust/api.dart' show setConfig;
import 'about_page.dart';
import 'auto/auto_rules_page.dart';

/// 总开关 Key。
const Key networkMasterSwitchKey = ValueKey<String>('network-master-switch');

/// 节假日子开关 Key（自设置页迁移，保留原 Key 供既有流程定位）。
const Key networkHolidaySwitchKey = ValueKey<String>('holiday-online-switch');

/// 设置入口「联网控制」跳转后的页面。
class NetworkControlPage extends StatefulWidget {
  /// 创建联网控制页。
  const NetworkControlPage({
    super.key,
    this.readHolidayOnline,
    this.writeHolidayOnline,
  });

  /// 节假日联网开关读取（null = 读配置 `holiday_online_enabled`；测试可注入）。
  final HolidayConfigReader? readHolidayOnline;

  /// 节假日联网开关写入（null = 写配置 `holiday_online_enabled`；测试可注入）。
  final HolidayConfigWriter? writeHolidayOnline;

  @override
  State<NetworkControlPage> createState() => _NetworkControlPageState();
}

class _NetworkControlPageState extends State<NetworkControlPage> {
  final GlobalKey _holidayCardKey = GlobalKey();
  bool _holidayOnline = false;
  bool _holidayBusy = false;
  bool _masterBusy = false;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onGateChanged);
    _loadHolidayOnline();
  }

  @override
  void dispose() {
    NetworkGate.instance.removeListener(_onGateChanged);
    super.dispose();
  }

  void _onGateChanged() {
    // gate 通知只刷新 UI，不触发任何网络动作或配置写入。
    if (mounted) setState(() {});
  }

  Future<void> _loadHolidayOnline() async {
    final enabled = await isHolidayOnlineEnabled(
      readConfig: widget.readHolidayOnline,
    );
    if (!mounted) return;
    setState(() => _holidayOnline = enabled);
  }

  Future<void> _toggleMaster(bool next) async {
    if (_masterBusy) return;
    final s = stringsOf(context);
    setState(() => _masterBusy = true);
    try {
      await NetworkGate.instance.setEnabled(next);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
    } finally {
      if (mounted) setState(() => _masterBusy = false);
    }
  }

  Future<void> _toggleHolidayOnline(bool next) async {
    if (_holidayBusy || !NetworkGate.instance.enabled) return;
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
      if (agreed != true || !mounted || !NetworkGate.instance.enabled) return;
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

  Future<void> _revealHolidayCard() async {
    final target = _holidayCardKey.currentContext;
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  void _openRoute(Widget page) {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (BuildContext _) => page));
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    final iconColor = scheme.onSurfaceVariant;
    final masterEnabled = NetworkGate.instance.enabled;

    return Scaffold(
      appBar: AppBar(title: Text(s.networkControlTitle)),
      body: ResponsiveBody(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            Tokens.s16,
            Tokens.s8,
            Tokens.s16,
            Tokens.s32,
          ),
          children: <Widget>[
            AppCard(
              padding: EdgeInsets.zero,
              margin: const EdgeInsets.only(bottom: Tokens.s8),
              child: SwitchListTile(
                key: networkMasterSwitchKey,
                secondary: Icon(
                  Icons.wifi_tethering_outlined,
                  color: iconColor,
                ),
                title: Text(s.networkMasterTitle),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      masterEnabled
                          ? s.networkMasterSubtitleOn
                          : s.networkMasterSubtitleOff,
                    ),
                    if (!masterEnabled) ...<Widget>[
                      const SizedBox(height: Tokens.s4),
                      Text(
                        s.networkMasterNote,
                        style: TextStyle(
                          fontSize: Tokens.fontCaption,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
                value: masterEnabled,
                onChanged: _masterBusy ? null : _toggleMaster,
              ),
            ),
            SectionHeader(s.networkFeaturesSection),
            AppCard(
              padding: EdgeInsets.zero,
              margin: const EdgeInsets.only(bottom: Tokens.s8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-fx'),
                    icon: Icons.currency_exchange_outlined,
                    iconColor: iconColor,
                    title: s.fxSettingsTitle,
                    subtitle: s.networkFeatureFxSubtitle,
                    subtitleMaxLines: 3,
                    showChevron: true,
                    onTap: () => Navigator.of(context).pushNamed('/books'),
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-holiday'),
                    icon: Icons.event_note_outlined,
                    iconColor: iconColor,
                    title: s.holidayOnlineTitle,
                    subtitle: s.networkFeatureHolidaySubtitle,
                    subtitleMaxLines: 3,
                    showChevron: true,
                    onTap: _revealHolidayCard,
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-update'),
                    icon: Icons.system_update_outlined,
                    iconColor: iconColor,
                    title: s.updateCheckTitle,
                    subtitle: s.networkFeatureUpdateSubtitle,
                    subtitleMaxLines: 3,
                    showChevron: true,
                    onTap: () => _openRoute(const AboutPage()),
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-cloud'),
                    icon: Icons.cloud_outlined,
                    iconColor: iconColor,
                    title: s.backupCloudTitle,
                    subtitle: s.networkFeatureCloudSubtitle,
                    subtitleMaxLines: 3,
                    showChevron: true,
                    onTap: () => Navigator.of(context).pushNamed('/cloud'),
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-subscription'),
                    icon: Icons.rss_feed_outlined,
                    iconColor: iconColor,
                    title: s.autoRulesTabSubscriptions,
                    subtitle: s.networkFeatureSubscriptionSubtitle,
                    subtitleMaxLines: 3,
                    showChevron: true,
                    onTap: () => _openRoute(const AutoRulesPage(initialTab: 1)),
                  ),
                ],
              ),
            ),
            AppCard(
              key: _holidayCardKey,
              padding: EdgeInsets.zero,
              margin: const EdgeInsets.only(bottom: Tokens.s8),
              child: SwitchListTile(
                key: networkHolidaySwitchKey,
                secondary: Icon(
                  Icons.event_available_outlined,
                  color: iconColor,
                ),
                title: Text(s.holidayOnlineTitle),
                subtitle: Text(
                  masterEnabled
                      ? (_holidayOnline
                            ? s.holidayOnlineSubtitle
                            : s.holidayOnlineOffHint)
                      : s.holidayNetworkDisabledReason,
                ),
                value: _holidayOnline,
                onChanged: masterEnabled && !_holidayBusy
                    ? _toggleHolidayOnline
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
