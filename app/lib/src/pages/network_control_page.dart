// 联网控制页（#76b / ADR-0091）：总开关与各功能联网范围说明。
//
// UI 名固定「联网控制」，不叫「联网权限」（避免与系统运行时权限混淆）。
// 各功能行只做静态说明，不加载实时状态、不提供跳转或独立开关；总开关关闭时
// 不弹同意、不写配置、不发请求（Q3 不立即补跑、Q4 不硬杀）。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/responsive_body.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../format.dart';
import '../l10n.dart';
import '../network_gate.dart';

/// 总开关 Key。
const Key networkMasterSwitchKey = ValueKey<String>('network-master-switch');

/// 设置入口「联网控制」跳转后的页面。
class NetworkControlPage extends StatefulWidget {
  /// 创建联网控制页。
  const NetworkControlPage({super.key});

  @override
  State<NetworkControlPage> createState() => _NetworkControlPageState();
}

class _NetworkControlPageState extends State<NetworkControlPage> {
  bool _masterBusy = false;

  @override
  void initState() {
    super.initState();
    NetworkGate.instance.addListener(_onGateChanged);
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
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-holiday'),
                    icon: Icons.event_note_outlined,
                    iconColor: iconColor,
                    title: s.holidayOnlineTitle,
                    subtitle: s.networkFeatureHolidaySubtitle,
                    subtitleMaxLines: 3,
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-update'),
                    icon: Icons.system_update_outlined,
                    iconColor: iconColor,
                    title: s.updateCheckTitle,
                    subtitle: s.networkFeatureUpdateSubtitle,
                    subtitleMaxLines: 3,
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-cloud'),
                    icon: Icons.cloud_outlined,
                    iconColor: iconColor,
                    title: s.backupCloudTitle,
                    subtitle: s.networkFeatureCloudSubtitle,
                    subtitleMaxLines: 3,
                  ),
                  GroupedListTile(
                    key: const ValueKey<String>('network-feature-subscription'),
                    icon: Icons.rss_feed_outlined,
                    iconColor: iconColor,
                    title: s.autoRulesTabSubscriptions,
                    subtitle: s.networkFeatureSubscriptionSubtitle,
                    subtitleMaxLines: 3,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
