// 联网控制页回归（#76b / ADR-0091）：
// - 总开关读写 network_enabled，失败保留原态并提示；
// - 功能行只读展示，不提供跳转或独立开关；旧节假日开关不再渲染；
// - 总开关关闭时不弹同意、不写节假日配置、零请求；
// - gate 通知即时刷新 UI，不触发网络动作；入口名称与副标题。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/holiday_service.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/about_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_page.dart';
import 'package:rstar_flutter/src/pages/network_control_page.dart';
import 'package:rstar_flutter/src/pages/settings_page.dart';

const RstarStringsZh _zh = RstarStringsZh();

Widget _app(Widget home, {Locale locale = const Locale('zh')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  theme: buildLightTheme(),
  home: home,
  routes: <String, WidgetBuilder>{
    '/books': (_) => Scaffold(
      appBar: AppBar(),
      body: const Center(child: Text('BOOKS_ROUTE_MARKER')),
    ),
    '/cloud': (_) => Scaffold(
      appBar: AppBar(),
      body: const Center(child: Text('CLOUD_ROUTE_MARKER')),
    ),
  },
);

void main() {
  late Map<String, String> config;
  late int networkWrites;
  late int holidayWrites;
  late bool failNetworkWrite;

  setUp(() async {
    config = <String, String>{
      kNetworkEnabledKey: '1',
      kHolidayOnlineEnabledKey: '0',
    };
    networkWrites = 0;
    holidayWrites = 0;
    failNetworkWrite = false;
    NetworkGate.instance.resetForTest();
    NetworkGate.instance.configureForTest(
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        if (key == kNetworkEnabledKey) {
          if (failNetworkWrite) throw StateError('write failed');
          networkWrites++;
        }
        if (key == kHolidayOnlineEnabledKey) {
          holidayWrites++;
        }
        config[key] = value;
      },
    );
    await NetworkGate.instance.attachStoreAndReload();
  });

  tearDown(() {
    NetworkGate.instance.resetForTest();
  });

  Widget page({Locale locale = const Locale('zh')}) =>
      _app(const NetworkControlPage(), locale: locale);

  testWidgets('总开关读写 network_enabled；写失败保留原态并提示', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final master = find.byKey(networkMasterSwitchKey);
    expect(tester.widget<SwitchListTile>(master).value, isTrue);
    expect(find.text(_zh.networkMasterSubtitleOn), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsNothing);

    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(config[kNetworkEnabledKey], '0');
    expect(networkWrites, 1);
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    expect(find.text(_zh.networkMasterSubtitleOff), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsOneWidget);
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 0);

    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(config[kNetworkEnabledKey], '1');
    expect(networkWrites, 2);
    expect(tester.widget<SwitchListTile>(master).value, isTrue);
    expect(find.text(_zh.networkMasterSubtitleOn), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsNothing);

    // 写入失败：状态保持开启并显示失败提示，不假装切换成功。
    failNetworkWrite = true;
    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(config[kNetworkEnabledKey], '1');
    expect(networkWrites, 2);
    expect(tester.widget<SwitchListTile>(master).value, isTrue);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text(_zh.msgSaveFailed), findsOneWidget);
  });

  testWidgets('总开关关闭时 gate 通知即时刷新；不弹同意、不写节假日配置', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final master = find.byKey(networkMasterSwitchKey);
    expect(tester.widget<SwitchListTile>(master).value, isTrue);

    // 外部翻转总开关：已挂载页面即时切换，不自动补跑/写节假日配置。
    await NetworkGate.instance.setEnabled(false);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    expect(find.text(_zh.networkMasterSubtitleOff), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 0);
    expect(networkWrites, 1);

    await NetworkGate.instance.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(master).value, isTrue);
    expect(find.text(_zh.networkMasterSubtitleOn), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsNothing);
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 0);
    expect(networkWrites, 2);
  });

  testWidgets('5 行功能只读展示：无 chevron/onTap、点击不跳转、无节假日开关', (tester) async {
    tester.view.physicalSize = const Size(420, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    expect(find.text(_zh.networkFeaturesSection), findsOneWidget);
    expect(find.text(_zh.networkFeatureFxSubtitle), findsOneWidget);
    expect(find.text(_zh.networkFeatureHolidaySubtitle), findsOneWidget);
    expect(find.text(_zh.networkFeatureUpdateSubtitle), findsOneWidget);
    expect(find.text(_zh.networkFeatureCloudSubtitle), findsOneWidget);
    expect(find.text(_zh.networkFeatureSubscriptionSubtitle), findsOneWidget);
    expect(_zh.networkFeatureHolidaySubtitle, '节假日在线数据');

    const featureKeys = <String>[
      'network-feature-fx',
      'network-feature-holiday',
      'network-feature-update',
      'network-feature-cloud',
      'network-feature-subscription',
    ];
    for (final key in featureKeys) {
      final row = find.byKey(ValueKey<String>(key));
      await tester.scrollUntilVisible(
        row,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      final tile = tester.widget<GroupedListTile>(row);
      expect(tile.showChevron, isFalse, reason: key);
      expect(tile.onTap, isNull, reason: key);
      await tester.tap(row, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('BOOKS_ROUTE_MARKER'), findsNothing, reason: key);
      expect(find.text('CLOUD_ROUTE_MARKER'), findsNothing, reason: key);
      expect(find.byType(AboutPage), findsNothing, reason: key);
      expect(find.byType(AutoRulesPage), findsNothing, reason: key);
      expect(find.byType(NetworkControlPage), findsOneWidget, reason: key);
    }

    expect(
      find.byKey(const ValueKey<String>('holiday-online-switch')),
      findsNothing,
    );
  });

  testWidgets('设置入口固定称「联网控制」并带统一管理副标题', (tester) async {
    tester.view.physicalSize = const Size(420, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_app(const SettingsPage(showUnfinished: false)));
    await tester.pumpAndSettle();

    final entry = find.byKey(settingsNetworkControlEntryKey);
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text(_zh.networkControlTitle), findsOneWidget);
    expect(find.text(_zh.networkControlEntrySubtitle), findsOneWidget);
    expect(_zh.networkControlEntrySubtitle, '统一管理联网功能');
    expect(find.textContaining('联网权限'), findsNothing);
  });
}
