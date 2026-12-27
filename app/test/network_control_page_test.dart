// 联网控制页回归（#76b / ADR-0091）：
// - 总开关读写 network_enabled，失败保留原态并提示；
// - 节假日开关迁入本页，复用同意弹窗与写配置；
// - 总开关关闭时子开关保留原值只禁用、不写配置、不弹同意、零请求；
// - 各功能静态说明与真实跳转（关于页不走 /about 命名路由，订阅直达订阅页签）；
// - gate 通知即时刷新 UI，不触发网络动作；入口名称与副标题。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
  late bool failHolidayWrite;

  setUp(() async {
    config = <String, String>{
      kNetworkEnabledKey: '1',
      kHolidayOnlineEnabledKey: '0',
    };
    networkWrites = 0;
    holidayWrites = 0;
    failNetworkWrite = false;
    failHolidayWrite = false;
    NetworkGate.instance.resetForTest();
    NetworkGate.instance.configureForTest(
      readConfig: (String key) async => config[key] ?? '',
      writeConfig: (String key, String value) async {
        if (key == kNetworkEnabledKey) {
          if (failNetworkWrite) throw StateError('write failed');
          networkWrites++;
        }
        if (key == kHolidayOnlineEnabledKey) {
          if (failHolidayWrite) throw StateError('write failed');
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

  Widget page({Locale locale = const Locale('zh')}) => _app(
    NetworkControlPage(
      readHolidayOnline: (String key) async => config[key] ?? '',
      writeHolidayOnline: (String key, String value) async {
        if (key == kHolidayOnlineEnabledKey) {
          if (failHolidayWrite) throw StateError('write failed');
          holidayWrites++;
        }
        config[key] = value;
      },
    ),
    locale: locale,
  );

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

    // 关闭总开关不修改节假日子开关配置。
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

  testWidgets('节假日子开关复用同意弹窗；取消不写、同意写 1、关闭写 0', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final holiday = find.byKey(networkHolidaySwitchKey);
    await tester.scrollUntilVisible(holiday, 120);
    expect(tester.widget<SwitchListTile>(holiday).value, isFalse);
    expect(find.text(_zh.holidayOnlineOffHint), findsOneWidget);

    // 打开 → 同意框披露 timor.tech；取消不写配置。
    await tester.tap(holiday);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('timor.tech'), findsOneWidget);
    await tester.tap(find.text(_zh.cancel));
    await tester.pumpAndSettle();
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 0);
    expect(tester.widget<SwitchListTile>(holiday).value, isFalse);

    // 再次打开 → 同意并开启。
    await tester.tap(holiday);
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.holidayOnlineConsentAgree));
    await tester.pumpAndSettle();
    expect(config[kHolidayOnlineEnabledKey], '1');
    expect(holidayWrites, 1);
    expect(tester.widget<SwitchListTile>(holiday).value, isTrue);
    expect(find.text(_zh.holidayOnlineSubtitle), findsOneWidget);

    // 关闭无需弹窗，直接写 0。
    await tester.tap(holiday);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 2);
    expect(tester.widget<SwitchListTile>(holiday).value, isFalse);

    // 写入失败保持关闭并提示。
    failHolidayWrite = true;
    await tester.tap(holiday);
    await tester.pumpAndSettle();
    await tester.tap(find.text(_zh.holidayOnlineConsentAgree));
    await tester.pumpAndSettle();
    expect(config[kHolidayOnlineEnabledKey], '0');
    expect(holidayWrites, 2);
    expect(tester.widget<SwitchListTile>(holiday).value, isFalse);
    expect(find.text(_zh.msgSaveFailed), findsOneWidget);
  });

  testWidgets('总开关关闭时子开关保留原值只禁用；不弹同意、不写配置；gate 通知即时切换', (tester) async {
    config[kHolidayOnlineEnabledKey] = '1';
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    final master = find.byKey(networkMasterSwitchKey);
    final holiday = find.byKey(networkHolidaySwitchKey);
    await tester.scrollUntilVisible(holiday, 120);
    expect(tester.widget<SwitchListTile>(holiday).value, isTrue);
    expect(tester.widget<SwitchListTile>(holiday).onChanged, isNotNull);
    expect(find.text(_zh.holidayOnlineSubtitle), findsOneWidget);

    // 外部翻转总开关：已挂载页面即时切换，不自动补跑/写子开关。
    await NetworkGate.instance.setEnabled(false);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    expect(find.text(_zh.networkMasterSubtitleOff), findsOneWidget);
    expect(find.text(_zh.networkMasterNote), findsOneWidget);
    expect(tester.widget<SwitchListTile>(holiday).value, isTrue);
    expect(tester.widget<SwitchListTile>(holiday).onChanged, isNull);
    expect(find.text(_zh.holidayNetworkDisabledReason), findsOneWidget);
    expect(config[kHolidayOnlineEnabledKey], '1');
    expect(holidayWrites, 0);
    expect(networkWrites, 1);

    // 点禁用的子开关：不弹同意、不写配置。
    await tester.tap(holiday, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(config[kHolidayOnlineEnabledKey], '1');
    expect(holidayWrites, 0);

    // 重新开启：子开关恢复可用且保留原值；页面只刷 UI，不触发任何网络。
    await NetworkGate.instance.setEnabled(true);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(master).value, isTrue);
    expect(tester.widget<SwitchListTile>(holiday).value, isTrue);
    expect(tester.widget<SwitchListTile>(holiday).onChanged, isNotNull);
    expect(find.text(_zh.holidayOnlineSubtitle), findsOneWidget);
    expect(config[kHolidayOnlineEnabledKey], '1');
    expect(holidayWrites, 0);
    expect(networkWrites, 2);
  });

  testWidgets('各功能静态状态说明与真实跳转；关于页不走 /about，订阅直达订阅页签', (tester) async {
    tester.view.physicalSize = const Size(420, 640);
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

    Future<void> openFeature(String key, void Function() check) async {
      final row = find.byKey(ValueKey<String>(key));
      await tester.scrollUntilVisible(
        row,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(row);
      await tester.pumpAndSettle();
      check();
    }

    Future<void> goBack() async {
      // 中文环境下返回按钮 tooltip 不是 'Back'，直接点 BackButton。
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
    }

    await openFeature('network-feature-fx', () {
      expect(find.text('BOOKS_ROUTE_MARKER'), findsOneWidget);
    });
    await goBack();

    await openFeature('network-feature-cloud', () {
      expect(find.text('CLOUD_ROUTE_MARKER'), findsOneWidget);
    });
    await goBack();

    await openFeature('network-feature-update', () {
      expect(find.byType(AboutPage), findsOneWidget);
    });
    await goBack();

    await openFeature('network-feature-subscription', () {
      final rules = tester.widget<AutoRulesPage>(find.byType(AutoRulesPage));
      expect(rules.initialTab, 1);
    });
    await goBack();

    // 节假日功能行滚动定位到本页节假日子开关卡片。
    await openFeature('network-feature-holiday', () {
      final holiday = find.byKey(networkHolidaySwitchKey);
      expect(holiday, findsOneWidget);
      expect(holiday.hitTestable(), findsOneWidget);
    });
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
    expect(find.textContaining('联网权限'), findsNothing);
  });
}
