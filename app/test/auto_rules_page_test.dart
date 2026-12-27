// 规则管理页两页签、详情页与订阅页签 widget 测试（ADR-0082 §2/§5）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/tokens.dart';
import 'package:rstar_flutter/src/l10n.dart';
import 'package:rstar_flutter/src/network_gate.dart';
import 'package:rstar_flutter/src/pages/auto/auto_app_names.dart';
import 'package:rstar_flutter/src/pages/auto/auto_feed_defaults.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rule_detail_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_gateway.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_overrides_file.dart';
import 'package:rstar_flutter/src/pages/auto/auto_rules_page.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_models.dart';
import 'package:rstar_flutter/src/pages/auto/auto_subscription_parser.dart';
import 'package:rstar_flutter/src/pages/auto/official_seed_bootstrap.dart';
import 'package:rstar_flutter/src/pages/auto/rules_update_state.dart';
import 'package:rstar_flutter/src/platform/channel.dart';
import 'package:rstar_flutter/src/rust/api.dart';

import 'official_seed_bootstrap_test.dart' as seedtest;
import 'rules_feed_scheduler_test.dart' as sched;
import 'support/auto_rules_fakes.dart';
import 'support/network_gate_test_support.dart';

const zh = RstarStringsZh();
const en = RstarStringsEn();

/// 1×1 合成 PNG（仅测试用，不含任何真实数据）。
final Uint8List _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

Widget _app(
  Widget home, {
  Locale locale = const Locale('zh'),
  double textScale = 1.0,
}) => MaterialApp(
  locale: locale,
  supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  builder: (BuildContext context, Widget? child) => MediaQuery(
    data: MediaQuery.of(context)
        .copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: home,
);

void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1000, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void _smallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 驱动页面内的真实文件 IO（fake async 区不会自动完成）。
Future<void> _pumpFileIo(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
  }
}

RuleAppDto _wechatApp({
  bool hasVersionConstraints = true,
  bool ignoreVersion = false,
  bool visible = true,
}) => ruleAppDto(
  key: 'wechat',
  packages: const <String>['com.tencent.mm'],
  probePackages: const <String>['com.tencent.mm'],
  overrideKeys: const <String>['com.tencent.mm'],
  visible: visible,
  hasVersionConstraints: hasVersionConstraints,
  ignoreVersion: ignoreVersion,
  scenes: <RuleSceneDto>[
    sceneDto(
      id: 'wechat.pay_success',
      nameKey: 'autoSceneWechatPaySuccess',
      enabled: true,
      modes: const <RuleModeStateDto>[
        RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
        RuleModeStateDto(mode: RuleModeDto.notice, enabled: true),
      ],
      versions: <RuleVersionDto>[
        versionDto(
          ruleId: 'wechat.ocr.pay_detail',
          mode: RuleModeDto.ocr,
          kind: 'prefix',
          prefix: '8.0.',
          summaryKey: 'ruleVersionPrefix',
          summaryArg: '8.0.',
        ),
      ],
    ),
    sceneDto(
      id: 'wechat.bill_detail',
      nameKey: 'autoSceneWechatBillDetail',
      aliases: const <String>['账单', '明细'],
      enabled: true,
      modes: const <RuleModeStateDto>[
        RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
      ],
      versions: <RuleVersionDto>[
        versionDto(
          ruleId: 'wechat.ocr.bill',
          mode: RuleModeDto.ocr,
          kind: 'prefix',
          prefix: '8.1.',
          summaryKey: 'ruleVersionPrefix',
          summaryArg: '8.1.',
        ),
      ],
    ),
  ],
);

RuleAppDto _alipayApp() => ruleAppDto(
  key: 'alipay',
  packages: const <String>['com.eg.android.AlipayGphone'],
  probePackages: const <String>['com.eg.android.AlipayGphone'],
  overrideKeys: const <String>['com.eg.android.AlipayGphone'],
  hasVersionConstraints: false,
  scenes: <RuleSceneDto>[
    sceneDto(
      id: 'alipay.pay_success',
      nameKey: 'autoSceneAlipayPaySuccess',
      enabled: true,
      modes: const <RuleModeStateDto>[
        RuleModeStateDto(mode: RuleModeDto.a11Y, enabled: true),
      ],
    ),
  ],
);

const List<String> _systemAppKeys = <String>[
  'alipay',
  'wechat',
  'jd',
  'taobao',
  'meituan',
  'pdd',
  'dcep',
  'unionpay',
  'douyin',
  'mybank',
];

RuleAppDto _systemApp(String key) => RuleAppDto(
  key: key,
  packages: <String>['com.example.$key'],
  probePackages: <String>['com.example.$key'],
  overrideKeys: <String>['com.example.$key'],
  watched: true,
  visibleInAppTab: true,
  activeModes: const <RuleModeDto>[],
  hasVersionConstraints: false,
  ignoreVersion: false,
  builtin: true,
  versionGroups: const <RuleVersionGroupDto>[],
  versionGroupFallback: false,
  scenes: const <RuleSceneDto>[],
);

List<AutoAppDto> _systemAutoApps() => <AutoAppDto>[
  for (final key in _systemAppKeys)
    AutoAppDto(key: key, pkgs: <String>['com.example.$key'], enabled: true),
];

RuleAppDto _officialSubApp() => _officialSubAppWith(
  scenes: <RuleSceneDto>[
    sceneDto(id: 'rstar.official.scene', name: '官方场景', source: 'subscription'),
  ],
  activeModes: const <RuleModeDto>[RuleModeDto.a11Y, RuleModeDto.notice],
);

RuleAppDto _officialSubAppWith({
  required List<RuleSceneDto> scenes,
  List<RuleModeDto> activeModes = const <RuleModeDto>[],
}) => RuleAppDto(
  key: 'rstar.official.app',
  packages: const <String>['com.example.app'],
  probePackages: const <String>['com.example.app'],
  overrideKeys: const <String>['com.example.app'],
  watched: true,
  visibleInAppTab: true,
  activeModes: activeModes,
  hasVersionConstraints: false,
  ignoreVersion: false,
  builtin: false,
  subscriptionId: kOfficialPackId,
  displayName: 'Official Rules App',
  versionGroups: const <RuleVersionGroupDto>[],
  versionGroupFallback: false,
  scenes: scenes,
);

void main() {
  setUp(useNetworkGateForTest);

  testWidgets('默认应用页签、底部两页签可切换、订阅空态', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp(), _alipayApp()]),
      match: const InstalledMatchResult(
        order: <String>['wechat', 'alipay'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          'alipay': InstalledAppStatus(key: 'alipay', installed: false),
        },
      ),
    );
    final subs = FakeAutoSubscriptionGateway();
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoRulesTitle), findsOneWidget);
    final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(nav.selectedIndex, 0);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_tab_apps')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsOneWidget,
    );
    expect(rules.forceRefreshCalls, <bool>[true]);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(find.text(zh.autoSubEmpty), findsOneWidget);
    expect(find.textContaining('导入严格 JSON 规则包后'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );
  });

  testWidgets('initialTab=1 直达订阅页签；越界值钳到 0..1', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(
        order: <String>['wechat'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
        },
      ),
    );
    final subs = FakeAutoSubscriptionGateway();
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(find.text(zh.autoSubEmpty), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );

    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          key: const ValueKey<String>('clamp-high'),
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 9,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );

    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          key: const ValueKey<String>('clamp-low'),
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: -3,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
  });

  testWidgets('应用页签：10 个系统空壳行在安装前后都显示无规则状态且不进入空白详情', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        for (final key in _systemAppKeys) _systemApp(key),
      ]),
      match: const InstalledMatchResult(order: _systemAppKeys),
      autoApps: _systemAutoApps(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_rules_card')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesNoneAvailable), findsOneWidget);
    expect(find.text(zh.autoRulesNoneAvailableDetail), findsOneWidget);
    expect(find.text(zh.autoRulesNoRuleSummary), findsNWidgets(10));
    expect(find.text(zh.autoRulesNotInstalledSection), findsOneWidget);
    expect(find.text(zh.autoRulesInstalledSection), findsNothing);
    for (final key in _systemAppKeys) {
      expect(
        find.byKey(ValueKey<String>('auto_rule_app_$key')),
        findsOneWidget,
      );
    }
    expect(
      find.byKey(const ValueKey<String>('auto_app_switch_wechat')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsNothing);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_tab_apps')));
    await tester.pumpAndSettle();
    rules.match = InstalledMatchResult(
      order: _systemAppKeys,
      apps: <String, InstalledAppStatus>{
        for (final key in _systemAppKeys)
          key: InstalledAppStatus(key: key, installed: true),
      },
    );
    final refresh = tester.state<RefreshIndicatorState>(
      find.byType(RefreshIndicator).first,
    );
    // ignore: unawaited_futures
    refresh.show();
    await tester.pumpAndSettle();

    expect(find.text(zh.autoRulesInstalledSection), findsOneWidget);
    expect(find.text(zh.autoRulesNotInstalledSection), findsNothing);
    expect(find.text(zh.autoRulesNoRuleSummary), findsNWidgets(10));
    expect(find.text(zh.autoRulesNoneAvailable), findsOneWidget);
    for (final key in _systemAppKeys) {
      expect(
        find.byKey(ValueKey<String>('auto_rule_app_$key')),
        findsOneWidget,
      );
    }

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_open_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );
  });

  testWidgets('无规则 CTA 打开订阅并走真实文件导入回调，导入后仍保持无规则诚实状态', (tester) async {
    _tallSurface(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-no-rules-import-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final file = File('${dir.path}${Platform.pathSeparator}offline.json')
      ..writeAsBytesSync(syntheticPackBytes(name: '离线规则'));
    final subs = FakeAutoSubscriptionGateway()
      ..picked = PickedFile(path: file.path, name: 'offline.json');
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_systemApp('wechat')]),
      match: const InstalledMatchResult(order: <String>['wechat']),
      autoApps: const <AutoAppDto>[
        AutoAppDto(
          key: 'wechat',
          pkgs: <String>['com.example.wechat'],
          enabled: true,
        ),
      ],
    );
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoRulesNoneAvailable), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_open_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();

    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.kind, 'file');
    expect(subs.imports.single.fileName, 'offline.json');
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
    expect(find.byType(AutoRuleDetailPage), findsNothing);
    expect(find.text(zh.autoRulesNoneAvailable), findsOneWidget);
    expect(rules.loadCalls, greaterThanOrEqualTo(2));
  });

  testWidgets('应用页签：订阅场景全关仍可进详情重新开启；系统无场景行仍跳订阅页', (tester) async {
    _tallSurface(tester);
    final offScene = sceneDto(
      id: 'rstar.official.scene',
      name: '官方场景',
      source: 'subscription',
      enabled: false,
    );
    final rules = _ActiveModesRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        _systemApp('wechat'),
        _officialSubAppWith(scenes: <RuleSceneDto>[offScene]),
      ]),
      match: const InstalledMatchResult(order: <String>['wechat']),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 场景全关时目录无活动规则：无规则提示卡仍显示（catalogHasActiveRules 用 activeModes）。
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_rules_card')),
      findsOneWidget,
    );

    // 系统无场景行仍切到订阅页，不进详情。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsNothing);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_tab_apps')));
    await tester.pumpAndSettle();

    // 有效订阅行所有场景已关闭（activeModes 为空）仍能进入详情。
    expect(find.text(zh.autoRulesNoRuleSummary), findsNWidgets(2));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_rstar.official.app')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(find.text(zh.autoRulesNoneAvailable), findsNothing);
    final switchFinder = find.byKey(
      const ValueKey<String>('auto_scene_switch_rstar.official.scene'),
    );
    expect(switchFinder, findsOneWidget);
    expect(tester.widget<Switch>(switchFinder).value, isFalse);

    // 重新开启后写回场景开启状态，详情不落空态。
    await tester.tap(switchFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(switchFinder).value, isTrue);
    expect(rules.writes, hasLength(1));
    expect(rules.writes.single.scenes['rstar.official.scene']?.enabled, isTrue);

    // 返回列表刷新：目录恢复活动规则，无规则提示卡消失。
    Navigator.of(tester.element(find.byType(AutoRuleDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_rules_card')),
      findsNothing,
    );
    expect(find.text(zh.autoRulesSceneSummary(1, 1)), findsOneWidget);
  });

  testWidgets('详情页：关闭最后一个场景后不替换空态且可重新开启', (tester) async {
    _tallSurface(tester);
    final onScene = sceneDto(
      id: 'rstar.official.scene',
      name: '官方场景',
      source: 'subscription',
    );
    final rules = _ActiveModesRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        _officialSubAppWith(
          scenes: <RuleSceneDto>[onScene],
          activeModes: const <RuleModeDto>[
            RuleModeDto.a11Y,
            RuleModeDto.notice,
          ],
        ),
      ]),
      match: const InstalledMatchResult(order: <String>['rstar.official.app']),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_rules_card')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_rstar.official.app')),
    );
    await tester.pumpAndSettle();
    final switchFinder = find.byKey(
      const ValueKey<String>('auto_scene_switch_rstar.official.scene'),
    );
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(tester.widget<Switch>(switchFinder).value, isTrue);

    // 关闭唯一场景：写回后 activeModes 变空，详情仍保留可操作，不替换为空态。
    await tester.tap(switchFinder);
    await tester.pumpAndSettle();
    expect(find.byType(AutoRuleDetailPage), findsOneWidget);
    expect(find.text(zh.autoRulesNoneAvailable), findsNothing);
    expect(switchFinder, findsOneWidget);
    expect(tester.widget<Switch>(switchFinder).value, isFalse);
    expect(rules.catalog.apps.single.activeModes, isEmpty);
    expect(rules.writes, hasLength(1));
    expect(
      rules.writes.single.scenes['rstar.official.scene']?.enabled,
      isFalse,
    );

    // 仍可重新开启最后一个场景。
    await tester.tap(switchFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(switchFinder).value, isTrue);
    expect(rules.writes, hasLength(2));
    expect(rules.writes.last.scenes['rstar.official.scene']?.enabled, isTrue);
    expect(rules.catalog.apps.single.activeModes, isNotEmpty);

    // 返回列表后目录有活动规则：无规则提示卡不显示。
    Navigator.of(tester.element(find.byType(AutoRuleDetailPage))).pop();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_no_rules_card')),
      findsNothing,
    );
  });

  testWidgets('无规则 CTA：按钮命中区覆盖按钮内部且不被下方应用行遮挡', (tester) async {
    _smallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        for (final key in _systemAppKeys) _systemApp(key),
      ]),
      match: const InstalledMatchResult(order: _systemAppKeys),
      autoApps: _systemAutoApps(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final cta = find.byKey(
      const ValueKey<String>('auto_rules_open_subscriptions'),
    );
    expect(cta, findsOneWidget);
    final rect = tester.getRect(cta);
    expect(rect.height, greaterThanOrEqualTo(40));
    expect(rect.width, greaterThanOrEqualTo(72));

    // 点在按钮上下内缘（不是文字中心）仍命中按钮，切到订阅页且不误触应用行。
    await tester.tapAt(Offset(rect.center.dx, rect.top + 4));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(find.byType(AutoRuleDetailPage), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_tab_apps')));
    await tester.pumpAndSettle();
    final rectAgain = tester.getRect(cta);
    await tester.tapAt(Offset(rectAgain.center.dx, rectAgain.bottom - 4));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(find.byType(AutoRuleDetailPage), findsNothing);
  });

  testWidgets('订阅页监听总开关：即时切换 banner、链接导入与更新入口禁用', (tester) async {
    _tallSurface(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'gate-sub',
          id: 'example.pack',
          displayName: '总开关订阅',
        ),
      ];
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSubNetworkDisabledBanner), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey<String>('auto_sub_import_file')),
          )
          .onPressed,
      isNotNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('auto_sub_import_link')),
          )
          .onPressed,
      isNull,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_menu_gate-sub')),
    );
    await tester.pumpAndSettle();
    final checkItem = find.ancestor(
      of: find.text(zh.autoSubMenuCheckUpdate),
      matching: find.byWidgetPredicate((Widget widget) {
        return widget is PopupMenuItem;
      }),
    );
    expect(tester.widget<PopupMenuItem<dynamic>>(checkItem).enabled, isFalse);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    NetworkGate.instance.overrideForTest(enabled: true);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubNetworkDisabledBanner), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey<String>('auto_sub_import_link')),
          )
          .onPressed,
      isNotNull,
    );

    NetworkGate.instance.overrideForTest(enabled: false);
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubNetworkDisabledBanner), findsOneWidget);
  });

  testWidgets('订阅页总开关关闭时本地文件导入仍可用', (tester) async {
    _tallSurface(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    final dir = Directory.systemTemp.createTempSync('rstar-sub-offline-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final file = File('${dir.path}${Platform.pathSeparator}offline.json')
      ..writeAsBytesSync(syntheticPackBytes(name: '离线订阅'));
    final subs = FakeAutoSubscriptionGateway()
      ..picked = PickedFile(path: file.path, name: 'offline.json');
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.kind, 'file');
    expect(subs.imports.single.fileName, 'offline.json');
    expect(find.text(zh.autoSubImported), findsOneWidget);
  });

  testWidgets('订阅支持链接被总开关拦截时显示专属外链提示', (tester) async {
    _tallSurface(tester);
    NetworkGate.instance.overrideForTest(enabled: false);
    const channel = MethodChannel('com.cxincx.rstar_flutter/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var nativeOpenCalls = 0;
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method == 'openUrl') nativeOpenCalls++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    const supportUri = 'https://example.com/support';
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'support',
          id: 'example.pack',
          meta: const SubscriptionPackMeta(supportUri: supportUri),
        ),
      ];
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubSupport(supportUri)));
    await tester.pumpAndSettle();
    expect(find.text(zh.externalLinkNetworkDisabled), findsOneWidget);
    expect(nativeOpenCalls, 0);
  });

  testWidgets('应用页签：可见性/已装未检测分组/原生排序/标签/告警横幅/逐应用开关', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[
        ruleAppDto(key: 'taobao', displayName: '淘宝订阅'),
        ruleAppDto(key: 'alipay'),
        _wechatApp(),
        ruleAppDto(key: 'hidden', visible: false),
        ruleAppDto(key: 'meituan'),
      ], warning: '2:bad_line'),
      match: const InstalledMatchResult(
        order: <String>['meituan', 'wechat', 'alipay', 'taobao'],
        apps: <String, InstalledAppStatus>{
          'meituan': InstalledAppStatus(key: 'meituan', installed: true),
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          'alipay': InstalledAppStatus(key: 'alipay', installed: false),
          'taobao': InstalledAppStatus(key: 'taobao', installed: false),
        },
        truncated: true,
      ),
      autoApps: const <AutoAppDto>[
        AutoAppDto(
          key: 'wechat',
          pkgs: <String>['com.tencent.mm'],
          enabled: false,
        ),
      ],
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoRulesInstalledSection), findsOneWidget);
    expect(find.text(zh.autoRulesNotInstalledSection), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_hint')),
      findsNothing,
    );
    expect(find.textContaining('未检测到安装可能未授权可见'), findsNothing);
    expect(find.textContaining('修改即时生效'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_hidden')),
      findsNothing,
    );
    expect(
      find.text(zh.autoRulesOverridesWarning('2:bad_line')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesAppsTruncated), findsOneWidget);
    expect(find.text(zh.autoRulesNotInstalledTag), findsNWidgets(2));
    // 逐应用开关只在规则管理的应用行里出现，关闭状态直接由 Switch 表达。
    final wechatSwitch = tester.widget<Switch>(
      find.byKey(const ValueKey<String>('auto_app_switch_wechat')),
    );
    expect(wechatSwitch.value, isFalse);
    expect(
      find.byKey(const ValueKey<String>('auto_app_switch_wechat')),
      findsOneWidget,
    );
    // 已装在前、未检测在后；组内按原生 order。
    final y = <String, double>{
      for (final key in <String>['meituan', 'wechat', 'alipay', 'taobao'])
        key: tester
            .getTopLeft(find.byKey(ValueKey<String>('auto_rule_app_$key')))
            .dy,
    };
    expect(y['meituan']! < y['wechat']!, isTrue);
    expect(y['wechat']! < y['alipay']!, isTrue);
    expect(y['alipay']! < y['taobao']!, isTrue);

    // 已装标题用主文字色，未检测用次要色。
    final scheme = Theme.of(tester.element(find.byType(Scaffold))).colorScheme;
    final installedTitle = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
        matching: find.text(zh.autoAppWechat),
      ),
    );
    final notInstalledTitle = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('auto_rule_app_alipay')),
        matching: find.text(zh.autoAppAlipay),
      ),
    );
    expect(installedTitle.style?.color, scheme.onSurface);
    expect(notInstalledTitle.style?.color, scheme.onSurfaceVariant);
  });

  testWidgets('应用页签：逐应用开关只在规则列表写回，详情不重复提供开启入口', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp(), _alipayApp()]),
      match: const InstalledMatchResult(
        order: <String>['wechat', 'alipay'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          'alipay': InstalledAppStatus(key: 'alipay', installed: true),
        },
      ),
      autoApps: const <AutoAppDto>[
        AutoAppDto(
          key: 'wechat',
          pkgs: <String>['com.tencent.mm'],
          enabled: false,
        ),
        AutoAppDto(
          key: 'alipay',
          pkgs: <String>['com.eg.android.AlipayGphone'],
          enabled: true,
        ),
      ],
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final wechatKey = const ValueKey<String>('auto_app_switch_wechat');
    final alipayKey = const ValueKey<String>('auto_app_switch_alipay');
    expect(tester.widget<Switch>(find.byKey(wechatKey)).value, isFalse);
    expect(tester.widget<Switch>(find.byKey(alipayKey)).value, isTrue);

    await tester.tap(find.byKey(wechatKey));
    await tester.pumpAndSettle();
    expect(rules.appEnabledCalls, <({String key, bool enabled})>[
      (key: 'wechat', enabled: true),
    ]);
    expect(tester.widget<Switch>(find.byKey(wechatKey)).value, isTrue);
    // 点开关不会误入详情页。
    expect(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      findsNothing,
    );

    rules.setAppEnabledError = StateError('failed');
    await tester.tap(find.byKey(alipayKey));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byKey(alipayKey)).value, isTrue);
    expect(find.text(zh.autoSaveFailed), findsOneWidget);
    rules.setAppEnabledError = null;

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_enable_app_button')),
      findsNothing,
    );
    expect(find.text(zh.autoRulesAppDisabledHint), findsNothing);
  });

  testWidgets('应用页签：加载失败可重试；检测失败全部归未检测并显示横幅；空目录空态', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(error: 'installed_apps_failed'),
    )..loadError = StateError('load failed');
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_retry')),
      findsOneWidget,
    );

    rules.loadError = null;
    await tester.tap(find.byKey(const ValueKey<String>('auto_rules_retry')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_installed_error')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesInstalledCheckFailed), findsOneWidget);
    expect(find.text(zh.autoRulesInstalledSection), findsNothing);
    expect(find.text(zh.autoRulesNotInstalledSection), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
      findsOneWidget,
    );
    // 重试走默认 forceRefresh=false；刷新则透传 true。
    expect(rules.iconCalls, hasLength(1));
    expect(rules.iconCalls.single.forceRefresh, isFalse);

    rules.catalog = catalogDto(const <RuleAppDto>[]);
    final loadsBefore = rules.loadCalls;
    final refreshState = tester.state<RefreshIndicatorState>(
      find.byType(RefreshIndicator).first,
    );
    // ignore: unawaited_futures
    refreshState.show();
    await tester.pumpAndSettle();
    expect(rules.loadCalls, loadsBefore + 1);
    expect(find.text(zh.autoRulesEmpty), findsOneWidget);
    expect(rules.forceRefreshCalls.length, greaterThanOrEqualTo(2));
    expect(rules.forceRefreshCalls.last, isTrue);
    expect(rules.iconCalls.last.forceRefresh, isTrue);
  });

  testWidgets('详情页：场景本地化/方式/版本/忽略版本写回/至少保留一种/不出现禁控项', (tester) async {
    _tallSurface(tester);
    final app = _wechatApp();
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[app]),
      match: const InstalledMatchResult(
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
          ),
        },
      ),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();

    expect(find.text(zh.autoSceneWechatPaySuccess), findsOneWidget);
    expect(find.text(zh.autoSceneWechatBillDetail), findsOneWidget);
    expect(find.text(zh.autoRulesAliases('账单, 明细')), findsOneWidget);
    expect(
      find.text(zh.autoRulesVersionLine('wechat.ocr.pay_detail', '8.0.*')),
      findsOneWidget,
    );
    expect(find.textContaining('默认开启全部方式'), findsNothing);
    expect(find.textContaining('支付成功、明确金额'), findsNothing);
    expect(
      find.text(zh.autoRulesIgnoreVersionHint('8.0.*, 8.1.*', '8.0.50')),
      findsOneWidget,
    );
    // 禁止的控件/文案不存在。
    expect(find.textContaining('优先级'), findsNothing);
    expect(find.textContaining('上移'), findsNothing);
    expect(find.textContaining('下移'), findsNothing);
    expect(find.textContaining('兜底'), findsNothing);
    expect(find.byIcon(Icons.arrow_upward), findsNothing);
    expect(find.byIcon(Icons.arrow_downward), findsNothing);

    // 打开忽略版本：写回 ignoreVersion=true，版本行追加已忽略标记。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(
      tester
          .widget<Switch>(
            find.byKey(
              const ValueKey<String>('auto_rules_ignore_version_switch'),
            ),
          )
          .value,
      isTrue,
    );
    expect(
      find.textContaining('· ${zh.autoRulesVersionIgnored}'),
      findsNWidgets(2),
    );

    // 取消一种方式：写回 modesOff 包含 notice；不再显示说明文案。
    await tester.tap(
      find.byKey(
        const ValueKey<String>('auto_scene_mode_wechat.pay_success_notice'),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(2));
    expect(
      rules.writes.last.scenes['wechat.pay_success']!.modesOff,
      contains(RuleModeDto.notice),
    );
    expect(find.textContaining('至少保留一种方式'), findsNothing);
    // 最后一种方式不可取消：再点不产生写回。
    await tester.tap(
      find.byKey(
        const ValueKey<String>('auto_scene_mode_wechat.pay_success_a11y'),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(2));

    // 关闭场景：写回 enabled=false；该场景方式控件禁用。
    await tester.tap(
      find.byKey(
        const ValueKey<String>('auto_scene_switch_wechat.bill_detail'),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(3));
    expect(rules.writes.last.scenes['wechat.bill_detail']!.enabled, isFalse);
    final disabledMode = tester.widget<Checkbox>(
      find.descendant(
        of: find.byKey(
          const ValueKey<String>('auto_scene_mode_wechat.bill_detail_a11y'),
        ),
        matching: find.byType(Checkbox),
      ),
    );
    expect(disabledMode.onChanged, isNull);

    // 写回失败提示且状态保持。
    rules.writeError = StateError('boom');
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesOverridesWriteFailed), findsOneWidget);
    expect(
      tester
          .widget<Switch>(
            find.byKey(
              const ValueKey<String>('auto_rules_ignore_version_switch'),
            ),
          )
          .value,
      isTrue,
    );
    rules.writeError = const AutoOverridesException('overrides_too_large');
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesOverridesTooLarge), findsOneWidget);
  });

  testWidgets('详情页：无版本约束/订阅应用显示忽略版本并可写回；三态副标题；未检测 chip；去开启', (tester) async {
    _tallSurface(tester);
    final app = _alipayApp();
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[app]),
      autoApps: const <AutoAppDto>[
        AutoAppDto(
          key: 'alipay',
          pkgs: <String>['com.eg.android.AlipayGphone'],
          enabled: false,
        ),
      ],
    );
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: app,
          installed: null,
          initialAutoDisabled: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 无版本约束也渲染忽略版本开关，副标题为「当前规则无版本限制」。
    expect(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesIgnoreVersion), findsOneWidget);
    expect(find.text(zh.autoRulesIgnoreVersionHintNone), findsOneWidget);
    // 未检测显示 chip，不再显示旧说明卡。
    expect(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_chip')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesNotInstalledTag), findsOneWidget);
    expect(find.textContaining('未检测到安装可能未授权可见'), findsNothing);
    expect(find.text(zh.autoRulesAppDisabledHint), findsOneWidget);

    // 无约束应用打开忽略版本：写回 ignoreVersion=true。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(rules.writes.last.key, 'alipay');
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(
      tester
          .widget<Switch>(
            find.byKey(
              const ValueKey<String>('auto_rules_ignore_version_switch'),
            ),
          )
          .value,
      isTrue,
    );
    expect(find.text(zh.autoRulesIgnoreVersionHintNone), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_enable_app_button')),
    );
    await tester.pumpAndSettle();
    expect(rules.appEnabledCalls, <({String key, bool enabled})>[
      (key: 'alipay', enabled: true),
    ]);
    expect(find.text(zh.autoRulesAppDisabledHint), findsNothing);

    // 有约束 + 已知版本 → 已知版本副标题；已检测不显示 chip。
    final constrained = _wechatApp();
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          key: UniqueKey(),
          gateway: FakeAutoRulesGateway(
            catalog: catalogDto(<RuleAppDto>[constrained]),
          ),
          app: constrained,
          installed: const InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(zh.autoRulesIgnoreVersionHint('8.0.*, 8.1.*', '8.0.50')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_chip')),
      findsNothing,
    );

    // 有约束但版本名缺失 → 未知版本副标题。
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          key: UniqueKey(),
          gateway: FakeAutoRulesGateway(
            catalog: catalogDto(<RuleAppDto>[constrained]),
          ),
          app: constrained,
          installed: const InstalledAppStatus(key: 'wechat', installed: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(zh.autoRulesIgnoreVersionHintUnknown('8.0.*, 8.1.*')),
      findsOneWidget,
    );

    // 订阅应用（无版本约束）同样显示开关并可写回。
    final subApp = ruleAppDto(
      key: 'sub.pack:0',
      packages: const <String>['com.example.sub'],
      probePackages: const <String>['com.example.sub'],
      overrideKeys: const <String>['com.example.sub'],
      builtin: false,
      subscriptionId: 'pack',
      displayName: '订阅应用',
      hasVersionConstraints: false,
      scenes: <RuleSceneDto>[sceneDto(id: 'sub.pay', name: '订阅支付')],
    );
    final subRules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[subApp]),
    );
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          key: UniqueKey(),
          gateway: subRules,
          app: subApp,
          installed: const InstalledAppStatus(
            key: 'sub.pack:0',
            installed: true,
            versionName: '1.0.0',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesIgnoreVersionHintNone), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(subRules.writes, hasLength(1));
    expect(subRules.writes.last.key, 'sub.pack:0');
    expect(subRules.writes.last.ignoreVersion, isTrue);
  });

  testWidgets('详情页：固定相对顺序 warning→未检测 chip→自动记账关闭→忽略版本→场景', (tester) async {
    _tallSurface(tester);
    final app = _wechatApp();
    final rules = FakeAutoRulesGateway(catalog: catalogDto(<RuleAppDto>[app]));
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: app,
          installed: null,
          initialAutoDisabled: true,
          initialOverridesWarning: '2:bad_line',
        ),
      ),
    );
    await tester.pumpAndSettle();

    double top(Finder finder) => tester.getTopLeft(finder).dy;
    final appBarY = top(find.text(zh.autoAppWechat));
    final warningY = top(
      find.byKey(const ValueKey<String>('auto_rules_overrides_warning_card')),
    );
    final chipY = top(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_chip')),
    );
    final disabledY = top(
      find.byKey(const ValueKey<String>('auto_rules_auto_disabled_card')),
    );
    final ignoreY = top(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_card')),
    );
    final scenesY = top(find.text(zh.autoRulesScenesTitle));
    final sceneCardY = top(
      find.byKey(
        const ValueKey<String>('auto_scene_switch_wechat.pay_success'),
      ),
    );
    expect(appBarY < warningY, isTrue);
    expect(warningY < chipY, isTrue);
    expect(chipY < disabledY, isTrue);
    expect(disabledY < ignoreY, isTrue);
    expect(ignoreY < scenesY, isTrue);
    expect(scenesY < sceneCardY, isTrue);
    // 已删除的说明卡不渲染。
    expect(find.textContaining('默认开启全部方式'), findsNothing);
    expect(find.textContaining('支付成功、明确金额'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_hint')),
      findsNothing,
    );
  });

  testWidgets('详情页：去开启失败提示且保持提示', (tester) async {
    _tallSurface(tester);
    final app = _alipayApp();
    final rules = FakeAutoRulesGateway(catalog: catalogDto(<RuleAppDto>[app]))
      ..setAppEnabledError = StateError('failed');
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: app,
          installed: const InstalledAppStatus(key: 'alipay', installed: true),
          initialAutoDisabled: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_enable_app_button')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoActionFailed), findsOneWidget);
    expect(find.text(zh.autoRulesAppDisabledHint), findsOneWidget);
  });

  testWidgets('订阅页签：列表/损坏项/脱敏 URL 展开复制/菜单按地址显隐/支持链接', (tester) async {
    _tallSurface(tester);
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'kLink',
          id: 'example.pack',
          displayName: '链接规则',
          sourceKind: 'link',
          sourceUrl: 'https://example.com/rules.json?token=SECRET123',
          meta: const SubscriptionPackMeta(
            author: 'Alice',
            supportUri: 'https://example.com/support',
          ),
        ),
        subscriptionEntry(
          fileKey: 'kFile',
          id: 'file.pack',
          displayName: '文件规则',
          sourceKind: 'file',
          sourceUrl: null,
          sourceFileName: 'my-rules.json',
          meta: const SubscriptionPackMeta(
            updateUrl: 'https://example.com/u.json',
          ),
        ),
        subscriptionEntry(
          fileKey: 'kNoUrl',
          id: 'nourl.pack',
          displayName: '无地址规则',
          sourceKind: 'file',
          sourceUrl: null,
          sourceFileName: 'plain.json',
        ),
        subscriptionEntry(
          fileKey: 'kBad',
          id: null,
          displayName: '',
          valid: false,
          enabled: false,
          errorCode: 'invalid_json',
          sourceKind: '',
          sourceUrl: null,
        ),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('订阅是严格 JSON 规则包'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubSectionImported), findsOneWidget);
    expect(find.text('链接规则'), findsOneWidget);
    expect(find.text('文件规则'), findsOneWidget);
    expect(find.text('无地址规则'), findsOneWidget);
    expect(find.text(zh.autoSubSourceFile('my-rules.json')), findsOneWidget);
    expect(find.textContaining(zh.autoSubAuthor('Alice')), findsOneWidget);
    expect(
      find.text(zh.autoSubSupport('https://example.com/support')),
      findsOneWidget,
    );
    // 完整 URL/token 不出现；脱敏值默认折叠。
    expect(find.textContaining('SECRET123'), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_redacted_kLink')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_source_kLink')),
    );
    await tester.pumpAndSettle();
    final redacted = tester.widget<Text>(
      find.byKey(const ValueKey<String>('auto_sub_redacted_kLink')),
    );
    expect(redacted.data, contains('example.com'));
    expect(redacted.data, isNot(contains('SECRET123')));
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_copy_kLink')));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubCopied), findsOneWidget);

    // 损坏项：标题/错误码/提示，无开关，菜单仅删除。
    expect(find.text(zh.autoSubCorrupt), findsOneWidget);
    expect(
      find.text(subscriptionErrorText('invalid_json', zh)),
      findsOneWidget,
    );
    expect(find.text(zh.autoSubCorruptHint), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_switch_kBad')),
      findsNothing,
    );

    // 无更新地址：菜单无「检查更新」。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_menu_kNoUrl')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubMenuCheckUpdate), findsNothing);
    expect(find.text(zh.autoSubMenuRename), findsOneWidget);
    expect(find.text(zh.autoSubMenuDelete), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    // 有更新地址：菜单有「检查更新」。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kFile')));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubMenuCheckUpdate), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    // 损坏项菜单无检查更新/重命名，只有删除。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kBad')));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubMenuCheckUpdate), findsNothing);
    expect(find.text(zh.autoSubMenuRename), findsNothing);
    expect(find.text(zh.autoSubMenuDelete), findsOneWidget);
  });

  testWidgets('订阅页签：启停/重命名校验/删除确认文案/损坏删除', (tester) async {
    _tallSurface(tester);
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'kLink',
          id: 'example.pack',
          displayName: '链接规则',
        ),
        subscriptionEntry(
          fileKey: 'kBad',
          id: null,
          displayName: '',
          valid: false,
          enabled: false,
          errorCode: 'invalid_json',
          sourceKind: '',
          sourceUrl: null,
        ),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_switch_kLink')),
    );
    await tester.pumpAndSettle();
    expect(subs.toggles, <({String id, bool enabled})>[
      (id: 'example.pack', enabled: false),
    ]);
    expect(subs.listCalls, 2);

    // 重命名：空名报错，合法名 trim 后保存。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kLink')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuRename));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_rename_field')),
      '   ',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_rename_save')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubInvalidName), findsOneWidget);
    expect(subs.renames, isEmpty);
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_rename_field')),
      '  新名字  ',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_rename_save')),
    );
    await tester.pumpAndSettle();
    expect(subs.renames, <({String id, String displayName})>[
      (id: 'example.pack', displayName: '新名字'),
    ]);
    expect(find.text('新名字'), findsOneWidget);

    // 删除：取消不删；确认按精确文案删除。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kLink')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuDelete));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubDeleteTitle), findsOneWidget);
    expect(find.text(zh.autoSubDeleteConfirm), findsOneWidget);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();
    expect(subs.deletes, isEmpty);
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kLink')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuDelete));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_delete_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.deletes, <String>['example.pack']);
    expect(find.text('新名字'), findsNothing);

    // 损坏订阅删除走 deleteCorruptSubscription。
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kBad')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuDelete));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubCorruptDeleteConfirm), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_delete_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.corruptDeletes, <String>['kBad']);
    expect(find.text(zh.autoSubCorrupt), findsNothing);
  });

  testWidgets('订阅页签：检查更新已最新/失败行内错误/成功刷新/锚点确认弹窗', (tester) async {
    _tallSurface(tester);
    final entry = subscriptionEntry(
      fileKey: 'kLink',
      id: 'example.pack',
      displayName: '链接规则',
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[entry]
      ..updateResult = const SubscriptionUpdateResult.upToDate();
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();

    Future<void> openCheckUpdate() async {
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_sub_menu_kLink')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(zh.autoSubMenuCheckUpdate));
      await tester.pumpAndSettle();
    }

    await openCheckUpdate();
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);
    expect(subs.updates, hasLength(1));

    subs.updateResult = const SubscriptionUpdateResult.failed('network_error');
    await openCheckUpdate();
    expect(find.text(zh.autoSubUpdateFailed), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_sub_last_error_kLink')),
      findsOneWidget,
    );

    subs.updateResult = SubscriptionUpdateResult.updated(
      const SubscriptionMutationResult(
        warnings: <String>['file 1: invalid_json'],
        snapshotVersion: 5,
      ),
    );
    final beforeLoads = subs.listCalls;
    await openCheckUpdate();
    expect(find.text(zh.autoSubUpdated), findsOneWidget);
    expect(
      find.text(zh.autoSubWarnings('file 1: invalid_json')),
      findsOneWidget,
    );
    expect(subs.listCalls, beforeLoads + 1);
  });

  testWidgets('订阅页签：文件订阅首次更新确认弹窗取消/确认', (tester) async {
    _tallSurface(tester);
    final fileEntry = subscriptionEntry(
      fileKey: 'kFile',
      id: 'file.pack',
      displayName: '文件规则',
      sourceKind: 'file',
      sourceUrl: null,
      sourceFileName: 'rules.json',
      meta: const SubscriptionPackMeta(
        updateUrl: 'https://example.com/rules.json',
      ),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[fileEntry];
    var confirmAnswer = false;
    var promptCalls = 0;
    subs.onUpdate = (SubscriptionEntry e, AnchorConfirm confirm) async {
      final ok = await confirm(
        const UpdateAnchorPrompt(
          initial: true,
          oldHost: '',
          newHost: 'example.com',
        ),
      );
      promptCalls++;
      confirmAnswer = ok;
      return ok
          ? const SubscriptionUpdateResult.upToDate()
          : const SubscriptionUpdateResult.cancelled();
    };
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kFile')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuCheckUpdate));
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubFileUpdateConfirmTitle), findsOneWidget);
    expect(
      find.text(zh.autoSubFileUpdateConfirmBody('example.com')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_anchor_cancel')),
    );
    await tester.pumpAndSettle();
    expect(promptCalls, 1);
    expect(confirmAnswer, isFalse);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('auto_sub_menu_kFile')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(zh.autoSubMenuCheckUpdate));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_anchor_confirm')),
    );
    await tester.pumpAndSettle();
    expect(promptCalls, 2);
    expect(confirmAnswer, isTrue);
    expect(find.text(zh.autoSubCheckUpdateUpToDate), findsOneWidget);
  });

  testWidgets('文件导入：确认 sheet 摘要/改名/清理缓存/成功后切回应用页签并刷新', (tester) async {
    _tallSurface(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-sub-ui-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final cacheFile = File('${dir.path}${Platform.pathSeparator}cache.json');
    cacheFile.writeAsBytesSync(syntheticPackBytes(name: '规则包', version: 3));
    final subs = FakeAutoSubscriptionGateway()
      ..picked = PickedFile(
        path: cacheFile.path,
        name: 'my_rules.json',
        cacheCopy: true,
      );
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    final loadsBefore = rules.loadCalls;
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);

    expect(find.text(zh.autoSubSummaryLine('3', 1, 1)), findsOneWidget);
    expect(find.text(zh.autoSubSourceFile('my_rules.json')), findsOneWidget);
    expect(find.text(zh.autoSubOriginFile), findsOneWidget);
    final nameField = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('auto_sub_file_name_field')),
    );
    expect(nameField.controller!.text, '规则包');
    // 读取后 cache 副本已清理。
    expect(cacheFile.existsSync(), isFalse);

    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_file_name_field')),
      '自定义名',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.kind, 'file');
    expect(subs.imports.single.url, isNull);
    expect(subs.imports.single.fileName, 'my_rules.json');
    expect(subs.imports.single.name, '自定义名');
    expect(subs.imports.single.force, isFalse);
    expect(find.text(zh.autoSubImported), findsOneWidget);
    // 导入成功后切回应用页签并刷新（forceRefresh=true）。
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
    expect(rules.loadCalls, loadsBefore + 1);
    expect(rules.forceRefreshCalls.last, isTrue);
  });

  testWidgets('文件导入：取消不导入；非法包/超大/重复 id 版本前进校验', (tester) async {
    _tallSurface(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-sub-ui2-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    File write(String name, List<int> bytes) {
      final f = File('${dir.path}${Platform.pathSeparator}$name');
      f.writeAsBytesSync(bytes);
      return f;
    }

    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'existing',
          id: 'example.pack',
          version: 3,
          displayName: '已有规则',
          sourceKind: 'file',
          sourceUrl: null,
          sourceFileName: 'old.json',
        ),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();

    // 取消 sheet。
    final cancelFile = write('cancel.json', syntheticPackBytes());
    subs.picked = PickedFile(
      path: cancelFile.path,
      name: 'cancel.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();
    expect(subs.imports, isEmpty);
    expect(cancelFile.existsSync(), isFalse);

    // 非法 JSON。
    final badFile = write('bad.json', '{'.codeUnits);
    subs.picked = PickedFile(
      path: badFile.path,
      name: 'bad.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    expect(find.text(zh.autoSubErrorInvalidJson), findsOneWidget);
    expect(subs.imports, isEmpty);
    expect(badFile.existsSync(), isFalse);

    // 平台错误码 too_large 与超 1MiB 文件。
    subs.picked = const PickedFile(errorCode: 'too_large');
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorFileTooLarge), findsOneWidget);
    final hugeFile = write(
      'huge.json',
      List<int>.filled(kMaxPackBytes + 1, 0x20),
    );
    subs.picked = PickedFile(
      path: hugeFile.path,
      name: 'huge.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    expect(find.text(zh.autoSubErrorFileTooLarge), findsOneWidget);
    expect(hugeFile.existsSync(), isFalse);

    // 重复 id 且版本未前进：确认后报 version_not_advanced，不导入。
    final sameVersion = write('same.json', syntheticPackBytes(version: 3));
    subs.picked = PickedFile(
      path: sameVersion.path,
      name: 'same.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    // sheet 提交中会显示进度圈（无限动画），等待弹窗动画完成而非 pumpAndSettle。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(zh.autoSubDuplicateTitle), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateConfirm(3)), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_cancel')),
    );
    await tester.pumpAndSettle();
    expect(subs.imports, isEmpty);
    // sheet 仍在。
    expect(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubErrorVersionNotAdvanced), findsOneWidget);
    expect(subs.imports, isEmpty);

    // 版本前进：确认后 forceUpdate=true 导入成功。
    final nextVersion = write('next.json', syntheticPackBytes(version: 4));
    subs.picked = PickedFile(
      path: nextVersion.path,
      name: 'next.json',
      cacheCopy: true,
    );
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.force, isTrue);
  });

  testWidgets('链接导入：仅 https 校验、可选名称、抓取错误、成功切回应用页签', (tester) async {
    _tallSurface(tester);
    const url = 'https://example.com/new.json';
    final subs = FakeAutoSubscriptionGateway()
      ..linkPacks[url] = syntheticPackBytes(name: '链接包', version: 3);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      'http://example.com/new.json',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubInvalidUrl), findsOneWidget);
    expect(subs.fetchCalls, 0);
    expect(subs.imports, isEmpty);

    subs.fetchError = const AutoSubException('json5_unsupported');
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      url,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.fetchCalls, 1);
    expect(find.text(zh.autoSubErrorJson5), findsOneWidget);
    expect(subs.imports, isEmpty);

    subs.fetchError = null;
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_name_field')),
      '链接自定义',
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.fetchCalls, 2);
    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.kind, 'link');
    expect(subs.imports.single.url, url);
    expect(subs.imports.single.fileName, isNull);
    expect(subs.imports.single.name, '链接自定义');
    expect(subs.imports.single.force, isFalse);
    expect(find.text(zh.autoSubImported), findsOneWidget);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
  });

  testWidgets('链接导入 fetch 返回后翻关：不弹重复确认也不提交导入', (tester) async {
    _tallSurface(tester);
    const url = 'https://example.com/new.json';
    final subs = FakeAutoSubscriptionGateway()
      ..linkPacks[url] = syntheticPackBytes(name: '链接包', version: 3)
      ..onFetch = (_) async {
        NetworkGate.instance.overrideForTest(enabled: false);
      };
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(),
    );
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      url,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();

    expect(subs.fetchCalls, 1);
    expect(subs.imports, isEmpty);
    expect(find.text(zh.autoSubDuplicateTitle), findsNothing);
    expect(find.text(zh.autoSubErrorNetworkDisabled), findsOneWidget);
  });

  testWidgets('应用图标：已匹配已装显示 24dp 圆角图标，缺项/未检测/订阅回退现有图标', (tester) async {
    _tallSurface(tester);
    final subApp = ruleAppDto(
      key: 'sub.pack:0',
      packages: const <String>['com.example.sub'],
      probePackages: const <String>['com.example.sub'],
      overrideKeys: const <String>['com.example.sub'],
      builtin: false,
      subscriptionId: 'pack',
      displayName: '订阅应用',
    );
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp(), _alipayApp(), subApp]),
      match: const InstalledMatchResult(
        order: <String>['wechat', 'sub.pack:0', 'alipay'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
          'sub.pack:0': InstalledAppStatus(key: 'sub.pack:0', installed: true),
          'alipay': InstalledAppStatus(key: 'alipay', installed: false),
        },
      ),
    )..icons = <String, Uint8List>{'wechat': _pngBytes};
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(rules.iconCalls, hasLength(1));
    expect(rules.iconCalls.single.keys, <String>['wechat', 'sub.pack:0']);
    expect(rules.iconCalls.single.forceRefresh, isTrue);

    // 已装微信：24dp + ClipRRect(Tokens.br8) + Image.memory。
    final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
    final imageFinder = find.descendant(of: row, matching: find.byType(Image));
    expect(imageFinder, findsOneWidget);
    final image = tester.widget<Image>(imageFinder);
    expect(Tokens.iconLg, 24);
    expect(image.width, Tokens.iconLg);
    expect(image.height, Tokens.iconLg);
    expect(image.fit, BoxFit.cover);
    expect(image.gaplessPlayback, isTrue);
    final clip = tester.widget<ClipRRect>(
      find.ancestor(of: imageFinder, matching: find.byType(ClipRRect)).first,
    );
    expect(clip.borderRadius, Tokens.br8);

    // 订阅应用响应缺项：回退 Icons.extension_outlined，无破图。
    final subRow = find.byKey(
      const ValueKey<String>('auto_rule_app_sub.pack:0'),
    );
    expect(
      find.descendant(of: subRow, matching: find.byType(Image)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: subRow,
        matching: find.byIcon(Icons.extension_outlined),
      ),
      findsOneWidget,
    );

    // 未检测应用：内置图标回退。
    final alipayRow = find.byKey(
      const ValueKey<String>('auto_rule_app_alipay'),
    );
    expect(
      find.descendant(of: alipayRow, matching: find.byType(Image)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: alipayRow,
        matching: find.byIcon(autoAppIcon('alipay')),
      ),
      findsOneWidget,
    );
  });

  testWidgets('应用图标：图像字节解码失败由 errorBuilder 回退内置图标', (tester) async {
    _tallSurface(tester);
    final rules =
        FakeAutoRulesGateway(
            catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
            match: const InstalledMatchResult(
              apps: <String, InstalledAppStatus>{
                'wechat': InstalledAppStatus(key: 'wechat', installed: true),
              },
            ),
          )
          ..icons = <String, Uint8List>{
            'wechat': Uint8List.fromList(<int>[1, 2, 3, 4]),
          };
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
    expect(
      find.descendant(of: row, matching: find.byIcon(autoAppIcon('wechat'))),
      findsOneWidget,
    );
  });

  testWidgets('应用图标：整方法失败回退内置图标且不抛错', (tester) async {
    _tallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
        },
      ),
    )..loadIconsError = StateError('icons failed');
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(rules.iconCalls, hasLength(1));
    final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
    expect(
      find.descendant(of: row, matching: find.byType(Image)),
      findsNothing,
    );
    expect(
      find.descendant(of: row, matching: find.byIcon(autoAppIcon('wechat'))),
      findsOneWidget,
    );
  });

  testWidgets('应用图标：过期响应与销毁后不回写；新响应正常显示', (tester) async {
    _tallSurface(tester);
    final first = Completer<Map<String, Uint8List>>();
    final second = Completer<Map<String, Uint8List>>();
    var callIndex = 0;
    final rules =
        FakeAutoRulesGateway(
            catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
            match: const InstalledMatchResult(
              apps: <String, InstalledAppStatus>{
                'wechat': InstalledAppStatus(key: 'wechat', installed: true),
              },
            ),
          )
          ..onLoadIcons = (catalog, match, forceRefresh) {
            callIndex++;
            return callIndex == 1 ? first.future : second.future;
          };
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: rules,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules.iconCalls, hasLength(1));

    // 触发第二轮加载（forceRefresh=true），第一轮图标响应变为过期。
    final refreshState = tester.state<RefreshIndicatorState>(
      find.byType(RefreshIndicator).first,
    );
    // ignore: unawaited_futures
    refreshState.show();
    await tester.pumpAndSettle();
    expect(rules.iconCalls.length, 2);
    expect(rules.iconCalls.last.forceRefresh, isTrue);

    first.complete(<String, Uint8List>{'wechat': _pngBytes});
    await tester.pump();
    await tester.pump();
    final row = find.byKey(const ValueKey<String>('auto_rule_app_wechat'));
    expect(
      find.descendant(of: row, matching: find.byType(Image)),
      findsNothing,
    );

    second.complete(<String, Uint8List>{'wechat': _pngBytes});
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: row, matching: find.byType(Image)),
      findsOneWidget,
    );

    // 页面销毁后完成的响应不回写、不抛错。
    final third = Completer<Map<String, Uint8List>>();
    final rules2 = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      match: const InstalledMatchResult(
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(key: 'wechat', installed: true),
        },
      ),
    )..onLoadIcons = (catalog, match, forceRefresh) => third.future;
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          key: UniqueKey(),
          rulesGateway: rules2,
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(rules2.iconCalls, hasLength(1));
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    await tester.pump();
    third.complete(<String, Uint8List>{'wechat': _pngBytes});
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp + 1.5x 文本：规则页/订阅页/详情页 smoke 不溢出', (tester) async {
    _smallSurface(tester);
    final rules = FakeAutoRulesGateway(
      catalog: catalogDto(<RuleAppDto>[_wechatApp(), _alipayApp()]),
      match: const InstalledMatchResult(
        order: <String>['wechat', 'alipay'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
          ),
          'alipay': InstalledAppStatus(key: 'alipay', installed: false),
        },
      ),
    );
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'kLink',
          displayName: '一个很长很长很长很长很长很长很长的订阅名称',
          meta: const SubscriptionPackMeta(
            author: 'Author With A Long Name',
            supportUri: 'https://example.com/support/path/that/is/long',
          ),
        ),
        subscriptionEntry(
          fileKey: 'kBad',
          id: null,
          displayName: '',
          valid: false,
          enabled: false,
          errorCode: 'invalid_json',
          sourceKind: '',
          sourceUrl: null,
        ),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs),
        textScale: 1.5,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: _wechatApp(),
          installed: const InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
          ),
          initialAutoDisabled: true,
        ),
        textScale: 1.5,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文文案 smoke：场景名/标题/订阅空态', (tester) async {
    _tallSurface(tester);
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
            match: const InstalledMatchResult(),
          ),
          subscriptionGateway: FakeAutoSubscriptionGateway(),
        ),
        locale: const Locale('en'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(en.autoRulesTitle), findsOneWidget);
    expect(find.text(en.autoAppWechat), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_tab_subscriptions')),
    );
    await tester.pumpAndSettle();
    expect(find.text(en.autoSubEmpty), findsOneWidget);
  });
  testWidgets('详情页：版本规则卡显示条件全分支、相对顺序与未知版本提示', (tester) async {
    _tallSurface(tester);
    const namesId =
        '6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0';
    const prefixId =
        'af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128';
    final groups = <RuleVersionGroupDto>[
      versionGroupDto(
        id: namesId,
        kind: 'names',
        namesAny: const <String>['8.0.50'],
      ),
      versionGroupDto(id: prefixId, kind: 'prefix', prefix: '8.0.'),
    ];
    RuleAppDto sub({
      bool builtin = false,
      bool hasConstraints = false,
      List<RuleVersionGroupDto> versionGroups = const <RuleVersionGroupDto>[],
      String? selected,
      bool fallback = false,
    }) => ruleAppDto(
      key: 'sub:example.pack:0',
      packages: const <String>['com.example.pay'],
      probePackages: const <String>['com.example.pay'],
      overrideKeys: const <String>['com.example.pay'],
      builtin: builtin,
      subscriptionId: 'example.pack',
      displayName: '订阅应用',
      hasVersionConstraints: hasConstraints,
      versionGroups: versionGroups,
      selectedVersionGroup: selected,
      versionGroupFallback: fallback,
      scenes: <RuleSceneDto>[sceneDto(id: 'example.pay', name: '示例支付')],
    );
    Future<void> pumpDetail(
      RuleAppDto app, {
      InstalledAppStatus? installed,
      bool autoDisabled = false,
      String? warning,
    }) async {
      await tester.pumpWidget(
        _app(
          AutoRuleDetailPage(
            key: UniqueKey(),
            gateway: FakeAutoRulesGateway(
              catalog: catalogDto(<RuleAppDto>[app]),
            ),
            app: app,
            installed: installed,
            initialAutoDisabled: autoDisabled,
            initialOverridesWarning: warning,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    const cardKey = ValueKey<String>('auto_rules_version_group_card');
    final gPrefixKey = ValueKey<String>('auto_rules_version_group_$prefixId');

    // 内置应用永不显示。
    await pumpDetail(
      sub(
        builtin: true,
        hasConstraints: true,
        versionGroups: groups,
        selected: prefixId,
        fallback: true,
      ),
    );
    expect(find.byKey(cardKey), findsNothing);

    // 非内置但四个触发条件均不满足时不显示。
    await pumpDetail(sub());
    expect(find.byKey(cardKey), findsNothing);

    // 四个条件任一满足即显示。
    await pumpDetail(sub(hasConstraints: true));
    expect(find.byKey(cardKey), findsOneWidget);
    await pumpDetail(sub(versionGroups: groups));
    expect(find.byKey(cardKey), findsOneWidget);
    await pumpDetail(sub(selected: prefixId));
    expect(find.byKey(cardKey), findsOneWidget);
    await pumpDetail(sub(fallback: true));
    expect(find.byKey(cardKey), findsOneWidget);

    // 固定相对顺序：warning → 未检测 → 自动关闭 → 忽略版本 → 版本规则 → 场景。
    await pumpDetail(
      sub(hasConstraints: true, versionGroups: groups),
      autoDisabled: true,
      warning: '2:bad_line',
    );
    double top(Finder finder) => tester.getTopLeft(finder).dy;
    final appBarY = top(find.text('订阅应用'));
    final warningY = top(
      find.byKey(const ValueKey<String>('auto_rules_overrides_warning_card')),
    );
    final chipY = top(
      find.byKey(const ValueKey<String>('auto_rules_not_installed_chip')),
    );
    final disabledY = top(
      find.byKey(const ValueKey<String>('auto_rules_auto_disabled_card')),
    );
    final ignoreY = top(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_card')),
    );
    final versionY = top(find.byKey(cardKey));
    final scenesY = top(find.text(zh.autoRulesScenesTitle));
    expect(appBarY < warningY, isTrue);
    expect(warningY < chipY, isTrue);
    expect(chipY < disabledY, isTrue);
    expect(disabledY < ignoreY, isTrue);
    expect(ignoreY < versionY, isTrue);
    expect(versionY < scenesY, isTrue);

    // 已装但版本名空/版本码缺 → 未知版本提示；均已知/未安装 → 无提示。
    final visibleApp = sub(hasConstraints: true, versionGroups: groups);
    await pumpDetail(
      visibleApp,
      installed: const InstalledAppStatus(
        key: 'sub:example.pack:0',
        installed: true,
        versionName: '',
        versionCode: 100,
      ),
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsOneWidget,
    );
    await pumpDetail(
      visibleApp,
      installed: const InstalledAppStatus(
        key: 'sub:example.pack:0',
        installed: true,
        versionName: '8.0.50',
      ),
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsOneWidget,
    );
    await pumpDetail(
      visibleApp,
      installed: const InstalledAppStatus(
        key: 'sub:example.pack:0',
        installed: true,
        versionName: '8.0.50',
        versionCode: 100,
      ),
    );
    expect(
      find.byKey(
        const ValueKey<String>('auto_rules_version_group_unknown_hint'),
      ),
      findsNothing,
    );
    expect(find.byKey(gPrefixKey), findsOneWidget);
  });

  testWidgets('详情页：版本组选择/自动清除/ignore 禁用/fallback 与 stale orphan', (
    tester,
  ) async {
    _tallSurface(tester);
    const namesId =
        '6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0';
    const prefixId =
        'af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128';
    const staleId =
        'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
    final groups = <RuleVersionGroupDto>[
      versionGroupDto(
        id: namesId,
        kind: 'names',
        namesAny: const <String>['8.0.50'],
      ),
      versionGroupDto(id: prefixId, kind: 'prefix', prefix: '8.0.'),
    ];
    RuleAppDto sub({
      bool ignore = false,
      List<RuleVersionGroupDto> versionGroups = const <RuleVersionGroupDto>[],
      String? selected,
      bool fallback = false,
    }) => ruleAppDto(
      key: 'sub:example.pack:0',
      packages: const <String>['com.example.pay'],
      probePackages: const <String>['com.example.pay'],
      overrideKeys: const <String>['com.example.pay'],
      builtin: false,
      subscriptionId: 'example.pack',
      displayName: '订阅应用',
      hasVersionConstraints: true,
      ignoreVersion: ignore,
      versionGroups: versionGroups,
      selectedVersionGroup: selected,
      versionGroupFallback: fallback,
      scenes: <RuleSceneDto>[sceneDto(id: 'example.pay', name: '示例支付')],
    );
    FakeAutoRulesGateway gatewayFor(RuleAppDto app) =>
        FakeAutoRulesGateway(catalog: catalogDto(<RuleAppDto>[app]));
    const autoKey = ValueKey<String>('auto_rules_version_group_auto');
    final namesKey = ValueKey<String>('auto_rules_version_group_$namesId');
    final prefixKey = ValueKey<String>('auto_rules_version_group_$prefixId');
    const fallbackKey = ValueKey<String>('auto_rules_version_group_fallback');
    const ignoreNoteKey = ValueKey<String>(
      'auto_rules_version_group_ignore_note',
    );
    Future<void> pumpWith(
      FakeAutoRulesGateway gateway,
      RuleAppDto app, {
      InstalledAppStatus? installed,
    }) async {
      await tester.pumpWidget(
        _app(
          AutoRuleDetailPage(
            key: UniqueKey(),
            gateway: gateway,
            app: app,
            installed:
                installed ??
                const InstalledAppStatus(
                  key: 'sub:example.pack:0',
                  installed: true,
                  versionName: '8.0.50',
                  versionCode: 100,
                ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // 初始自动：标题/摘要/无 fallback/无 ignore 提示。
    final app = sub(versionGroups: groups);
    final rules = gatewayFor(app);
    await pumpWith(rules, app);
    expect(find.text(zh.autoRulesVersionGroupTitle), findsOneWidget);
    expect(find.text(zh.autoRulesVersionGroupAuto), findsOneWidget);
    expect(find.text('8.0.50'), findsOneWidget);
    expect(find.text('8.0.*'), findsWidgets);
    expect(find.byKey(fallbackKey), findsNothing);
    expect(find.byKey(ignoreNoteKey), findsNothing);
    expect(tester.widget<InkWell>(find.byKey(autoKey)).onTap, isNotNull);
    expect(tester.widget<InkWell>(find.byKey(namesKey)).onTap, isNotNull);
    expect(tester.widget<InkWell>(find.byKey(prefixKey)).onTap, isNotNull);

    // 点选版本组写回 group id，ignore 状态保持。
    await tester.tap(find.byKey(prefixKey));
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(1));
    expect(rules.writes.last.key, 'sub:example.pack:0');
    expect(rules.writes.last.ignoreVersion, isFalse);
    expect(rules.writes.last.versionGroup, prefixId);

    // 切换 ignore：versionGroup=null 保留手选；组行禁用，自动行可点以清除。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_ignore_version_switch')),
    );
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(2));
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(rules.writes.last.versionGroup, isNull);
    expect(find.byKey(ignoreNoteKey), findsOneWidget);
    expect(tester.widget<InkWell>(find.byKey(namesKey)).onTap, isNull);
    expect(tester.widget<InkWell>(find.byKey(prefixKey)).onTap, isNull);
    expect(tester.widget<InkWell>(find.byKey(autoKey)).onTap, isNotNull);

    // 点自动清除手选存储（即使仍忽略版本）。
    await tester.tap(find.byKey(autoKey));
    await tester.pumpAndSettle();
    expect(rules.writes, hasLength(3));
    expect(rules.writes.last.versionGroup, 'auto');
    expect(rules.writes.last.ignoreVersion, isTrue);
    expect(find.byKey(ignoreNoteKey), findsOneWidget);
    // 清除后 ignore 下无存储/回退：自动行也禁用。
    expect(tester.widget<InkWell>(find.byKey(autoKey)).onTap, isNull);

    // 失效手选（stale）：回退提示 + 自动行选中可点；ignore 下仍可清 orphan。
    final staleApp = sub(
      ignore: true,
      versionGroups: groups,
      selected: staleId,
      fallback: true,
    );
    final staleRules = gatewayFor(staleApp);
    await pumpWith(staleRules, staleApp);
    expect(find.byKey(fallbackKey), findsOneWidget);
    expect(find.text(zh.autoRulesVersionGroupFallback), findsOneWidget);
    expect(find.byKey(ignoreNoteKey), findsOneWidget);
    expect(tester.widget<InkWell>(find.byKey(namesKey)).onTap, isNull);
    expect(tester.widget<InkWell>(find.byKey(prefixKey)).onTap, isNull);
    expect(tester.widget<InkWell>(find.byKey(autoKey)).onTap, isNotNull);
    await tester.tap(find.byKey(autoKey));
    await tester.pumpAndSettle();
    expect(staleRules.writes, hasLength(1));
    expect(staleRules.writes.last.versionGroup, 'auto');
    expect(staleRules.writes.last.ignoreVersion, isTrue);
    expect(find.byKey(fallbackKey), findsNothing);

    // 非 ignore 的 stale：可改选有效组，回退提示消失。
    final staleEditable = sub(
      versionGroups: groups,
      selected: staleId,
      fallback: true,
    );
    final staleEditRules = gatewayFor(staleEditable);
    await pumpWith(staleEditRules, staleEditable);
    expect(find.byKey(fallbackKey), findsOneWidget);
    await tester.tap(find.byKey(prefixKey));
    await tester.pumpAndSettle();
    expect(staleEditRules.writes, hasLength(1));
    expect(staleEditRules.writes.last.versionGroup, prefixId);
    expect(find.byKey(fallbackKey), findsNothing);

    // 不同条目 key 独立写入，不影响另一个 key 的 DTO。
    expect(staleEditRules.writes.last.key, 'sub:example.pack:0');
  });

  testWidgets('来源选择：多来源列表/冲突提示/详情内标识/选中写偏好/自动清除', (tester) async {
    _tallSurface(tester);
    RuleAppDto subApp(
      String packId,
      String displayName, {
      List<RuleVersionGroupDto> versionGroups = const <RuleVersionGroupDto>[],
    }) => ruleAppDto(
      key: 'sub:$packId:0',
      packages: const <String>['com.tencent.mm'],
      probePackages: const <String>['com.tencent.mm'],
      overrideKeys: const <String>['com.tencent.mm'],
      builtin: false,
      subscriptionId: packId,
      displayName: displayName,
      hasVersionConstraints: versionGroups.isNotEmpty,
      versionGroups: versionGroups,
      scenes: <RuleSceneDto>[
        sceneDto(
          id: 'wechat.pay_success',
          nameKey: 'autoSceneWechatPaySuccess',
        ),
      ],
    );
    const futurePrefixId =
        'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
    final catalog = catalogDto(<RuleAppDto>[
      _wechatApp(),
      subApp('pack.a', '甲规则'),
      subApp('pack.b', '乙规则'),
      subApp(
        'pack.c',
        '丙规则',
        versionGroups: <RuleVersionGroupDto>[
          versionGroupDto(id: futurePrefixId, kind: 'prefix', prefix: '9.0.'),
        ],
      ),
    ]);
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'ka',
          id: 'pack.a',
          displayName: '甲规则',
          version: 2,
          meta: const SubscriptionPackMeta(author: 'Alice'),
        ),
        subscriptionEntry(
          fileKey: 'kb',
          id: 'pack.b',
          displayName: '乙规则',
          version: 4,
          meta: const SubscriptionPackMeta(author: 'Bob'),
        ),
        subscriptionEntry(
          fileKey: 'kc',
          id: 'pack.c',
          displayName: '丙规则',
          version: 1,
          meta: const SubscriptionPackMeta(author: 'Carol'),
        ),
      ];
    final rules = _SourceRulesGateway(
      catalog: catalog,
      match: const InstalledMatchResult(
        order: <String>['wechat'],
        apps: <String, InstalledAppStatus>{
          'wechat': InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
            versionCode: 100,
          ),
        },
      ),
    );
    await tester.pumpWidget(
      _app(AutoRulesPage(rulesGateway: rules, subscriptionGateway: subs)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rule_app_wechat')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_card')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceTitle), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_auto')),
      findsOneWidget,
    );
    // 两个来源适用于当前已安装版本，触发冲突提示。
    expect(find.text(zh.autoRulesSourceConflict(2)), findsOneWidget);
    expect(
      find.text(
        '${zh.autoRulesSourceAuthor('Alice')} · ${zh.autoRulesSourceVersion(2)} · '
        '${zh.autoRulesSourceStatusEnabled} · ${zh.autoRulesSourceVersionAvailable}',
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        '${zh.autoRulesSourceAuthor('Carol')} · ${zh.autoRulesSourceVersion(1)} · '
        '${zh.autoRulesSourceStatusEnabled} · ${zh.autoRulesSourceVersionUnavailable}',
      ),
      findsOneWidget,
    );
    // 内部 pack id 默认折叠。
    expect(find.textContaining('pack.a'), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_source_details_toggle')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesSourceInternalId('pack.a')), findsOneWidget);
    expect(find.text(zh.autoRulesSourceBackupNote), findsOneWidget);

    // 选择甲规则：写偏好并保留规则覆盖（不触发 writeAppOverride）。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_source_pack.a')),
    );
    await tester.pumpAndSettle();
    expect(rules.prefCalls, <({String pkgKey, String? packId})>[
      (pkgKey: 'com.tencent.mm', packId: 'pack.a'),
    ]);
    expect(rules.prefs.preferred.single.packId, 'pack.a');
    expect(rules.writes, isEmpty);

    // 不适用于当前版本的来源行不可选。
    expect(
      tester
          .widget<InkWell>(
            find.byKey(const ValueKey<String>('auto_rules_source_pack.c')),
          )
          .onTap,
      isNull,
    );

    // 切回自动：清除偏好 key。
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_source_auto')),
    );
    await tester.pumpAndSettle();
    expect(rules.prefCalls.last, (pkgKey: 'com.tencent.mm', packId: null));
    expect(rules.prefs.preferred, isEmpty);
  });

  testWidgets('来源选择：失效首选回退自动、损坏告警与清空', (tester) async {
    _tallSurface(tester);
    final app = ruleAppDto(
      key: 'sub:pack.x:0',
      packages: const <String>['com.example.pay'],
      probePackages: const <String>['com.example.pay'],
      overrideKeys: const <String>['com.example.pay'],
      builtin: false,
      subscriptionId: 'pack.x',
      displayName: '示例规则',
      scenes: <RuleSceneDto>[sceneDto(id: 'example.pay', name: '示例支付')],
    );
    final rules = _SourceRulesGateway(
      catalog: catalogDto(<RuleAppDto>[app]),
      prefs: const RuleSourcePreferenceDto(
        preferred: <RuleSourcePreferenceItemDto>[
          RuleSourcePreferenceItemDto(
            pkgKey: 'com.example.pay',
            packId: 'pack.disabled',
          ),
        ],
        warnings: <String>['source_priority_invalid_json'],
      ),
    );
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: app,
          installed: const InstalledAppStatus(
            key: 'sub:pack.x:0',
            installed: true,
            versionName: '1.0.0',
            versionCode: 1,
          ),
          initialSourcePreferences: rules.prefs,
          sourceCandidates: const <RuleSourceCandidate>[
            RuleSourceCandidate(
              packId: 'pack.disabled',
              displayName: '停用规则',
              author: '',
              version: 1,
              enabled: false,
              valid: true,
              installedVersionAvailable: true,
            ),
            RuleSourceCandidate(
              packId: 'pack.good',
              displayName: '可用规则',
              author: 'Bob',
              version: 2,
              enabled: true,
              valid: true,
              installedVersionAvailable: true,
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_warning')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_fallback')),
      findsOneWidget,
    );
    expect(find.text(zh.autoRulesSourceFallback), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_conflict_hint')),
      findsNothing,
    );
    // 停用候选不可点，点自动清除失效偏好并移除回退提示。
    expect(
      tester
          .widget<InkWell>(
            find.byKey(
              const ValueKey<String>('auto_rules_source_pack.disabled'),
            ),
          )
          .onTap,
      isNull,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_source_auto')),
    );
    await tester.pumpAndSettle();
    expect(rules.prefCalls.last, (pkgKey: 'com.example.pay', packId: null));
    expect(rules.prefs.preferred, isEmpty);
    expect(
      find.byKey(const ValueKey<String>('auto_rules_source_fallback')),
      findsNothing,
    );
  });

  testWidgets('来源选择：写入失败提示且保持原选择', (tester) async {
    _tallSurface(tester);
    final app = ruleAppDto(
      key: 'wechat',
      packages: const <String>['com.tencent.mm'],
      probePackages: const <String>['com.tencent.mm'],
      overrideKeys: const <String>['com.tencent.mm'],
      builtin: true,
      scenes: <RuleSceneDto>[
        sceneDto(
          id: 'wechat.pay_success',
          nameKey: 'autoSceneWechatPaySuccess',
        ),
      ],
    );
    final rules = _SourceRulesGateway(
      catalog: catalogDto(<RuleAppDto>[app]),
      setError: const AutoSubException('invalid_pkg_key'),
    );
    await tester.pumpWidget(
      _app(
        AutoRuleDetailPage(
          gateway: rules,
          app: app,
          installed: const InstalledAppStatus(
            key: 'wechat',
            installed: true,
            versionName: '8.0.50',
            versionCode: 100,
          ),
          sourceCandidates: const <RuleSourceCandidate>[
            RuleSourceCandidate(
              packId: 'pack.a',
              displayName: '甲规则',
              author: '',
              version: 1,
              enabled: true,
              valid: true,
              installedVersionAvailable: true,
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_rules_source_pack.a')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoRulesSourceWriteFailed), findsOneWidget);
    expect(rules.prefs.preferred, isEmpty);
  });

  testWidgets('导入重复：跨来源拒绝、官方来源冲突与官方白名单同源放行', (tester) async {
    _tallSurface(tester);
    final dir = Directory.systemTemp.createTempSync('rstar-sub-cross-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final subs = FakeAutoSubscriptionGateway()
      ..entries = <SubscriptionEntry>[
        subscriptionEntry(
          fileKey: 'kLink',
          id: 'example.pack',
          sourceKind: 'link',
          sourceUrl: 'https://example.com/a.json',
          version: 2,
        ),
        subscriptionEntry(
          fileKey: 'kFile',
          id: 'file.pack',
          sourceKind: 'file',
          sourceUrl: null,
          sourceFileName: 'old.json',
          version: 2,
        ),
        subscriptionEntry(
          fileKey: 'kOfficial',
          id: kOfficialPackId,
          sourceKind: 'link',
          sourceUrl: officialUrl,
          displayName: kOfficialPackDisplayName,
          version: 3,
        ),
      ];
    await tester.pumpWidget(
      _app(
        AutoRulesPage(
          rulesGateway: FakeAutoRulesGateway(
            catalog: catalogDto(const <RuleAppDto>[]),
          ),
          subscriptionGateway: subs,
          initialTab: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 文件→链接同 id：跨来源拒绝，不弹重复更新确认。
    final crossFile = File('${dir.path}${Platform.pathSeparator}cross.json')
      ..writeAsBytesSync(syntheticPackBytes(id: 'example.pack', version: 5));
    subs.picked = PickedFile(
      path: crossFile.path,
      name: 'cross.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubDuplicateCrossSource), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateTitle), findsNothing);
    expect(subs.imports, isEmpty);

    // 官方 id 用文件/非白名单链接：官方来源冲突，不弹确认。
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();
    final officialFile = File(
      '${dir.path}${Platform.pathSeparator}official.json',
    )..writeAsBytesSync(syntheticPackBytes(id: kOfficialPackId, version: 2));
    subs.picked = PickedFile(
      path: officialFile.path,
      name: 'official.json',
      cacheCopy: true,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_file')),
    );
    await _pumpFileIo(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_file_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubOfficialConflict), findsOneWidget);
    expect(subs.imports, isEmpty);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();

    // 链接→文件跨来源拒绝：已有文件订阅时，同 id 链接抓取后不覆盖。
    const fileOtherUrl = 'https://example.com/file-other.json';
    subs.linkPacks[fileOtherUrl] = syntheticPackBytes(
      id: 'file.pack',
      version: 6,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      fileOtherUrl,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubDuplicateCrossSource), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateTitle), findsNothing);
    expect(subs.imports, isEmpty);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();

    // 同 id 链接换 URL：跨来源拒绝。
    const otherUrl = 'https://example.com/b.json';
    subs.linkPacks[otherUrl] = syntheticPackBytes(
      id: 'example.pack',
      version: 6,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      otherUrl,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubDuplicateCrossSource), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateTitle), findsNothing);
    expect(subs.imports, isEmpty);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();

    // 官方 id + 非白名单链接：冲突提示。
    const fakeOfficialUrl = 'https://example.com/official.json';
    subs.linkPacks[fakeOfficialUrl] = syntheticPackBytes(
      id: kOfficialPackId,
      version: 9,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      fakeOfficialUrl,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.text(zh.autoSubOfficialConflict), findsOneWidget);
    expect(subs.imports, isEmpty);
    await tester.tap(find.text(zh.cancel));
    await tester.pumpAndSettle();

    // 官方 id + 白名单链接：同一官方源，确认后强制更新。
    subs.linkPacks[officialUrl] = syntheticPackBytes(
      id: kOfficialPackId,
      version: 4,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_import_link')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('auto_sub_link_url_field')),
      officialUrl,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_link_confirm')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(zh.autoSubDuplicateTitle), findsOneWidget);
    expect(find.text(zh.autoSubDuplicateConfirm(3)), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('auto_sub_duplicate_confirm')),
    );
    await tester.pumpAndSettle();
    expect(subs.imports, hasLength(1));
    expect(subs.imports.single.kind, 'link');
    expect(subs.imports.single.url, officialUrl);
    expect(subs.imports.single.force, isTrue);
  });

  group('V2-6S 随包种子接入规则页', () {
    testWidgets('initialTab=0：种子安装后不切 Tab 应用页即见官方 v2 规则', (tester) async {
      _tallSurface(tester);
      final mem = _MemRulesStore();
      final h = sched.Harness(
        storeOverride: mem,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      final rules = FakeAutoRulesGateway(
        catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      );
      rules.onLoad = () async {
        final seeded = h.gateway.entries.any(
          (SubscriptionEntry e) => e.valid && e.id == kOfficialPackId,
        );
        return catalogDto(<RuleAppDto>[
          _wechatApp(),
          if (seeded) _officialSubApp(),
        ]);
      };
      await tester.pumpWidget(
        _app(
          AutoRulesPage(
            rulesGateway: rules,
            subscriptionGateway: h.gateway,
            scheduler: h.scheduler,
            initialTab: 0,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(h.gateway.importBytes, hasLength(1));
      expect(find.text('Official Rules App'), findsOneWidget);
      expect(mem.disk.official.seedBootstrapDone, isTrue);
      expect(mem.disk.official.importedVersion, kOfficialSeedVersion);
    });

    testWidgets('initialTab=1：种子安装后订阅页签显示官方 v3', (tester) async {
      _tallSurface(tester);
      final mem = _MemRulesStore();
      final h = sched.Harness(
        storeOverride: mem,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      final rules = FakeAutoRulesGateway(
        catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      );
      await tester.pumpWidget(
        _app(
          AutoRulesPage(
            rulesGateway: rules,
            subscriptionGateway: h.gateway,
            scheduler: h.scheduler,
            initialTab: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(h.gateway.importBytes, hasLength(1));
      final versionText = tester.widget<Text>(
        find.byKey(const ValueKey<String>('rules_official_installed_version')),
      );
      expect(
        versionText.data,
        zh.rulesOfficialInstalledVersion('$kOfficialSeedVersion'),
      );
      expect(mem.disk.official.seedBootstrapDone, isTrue);
    });

    testWidgets('_onSubscriptionsChanged 立即 force load 规则目录（不切 Tab）', (
      tester,
    ) async {
      _tallSurface(tester);
      final state = RulesUpdateState.defaults();
      state.official.seedBootstrapDone = true;
      final mem = _MemRulesStore(state);
      final h = sched.Harness(
        storeOverride: mem,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      h.gateway.entries.add(
        sched.entryOf(
          fileKey: 'third-key',
          id: 'example.pack',
          sourceUrl: 'https://example.com/rules.json',
          version: 1,
          enabled: true,
        ),
      );
      final rules = FakeAutoRulesGateway(
        catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      );
      await tester.pumpWidget(
        _app(
          AutoRulesPage(
            rulesGateway: rules,
            subscriptionGateway: h.gateway,
            scheduler: h.scheduler,
            initialTab: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final before = rules.loadCalls;
      await tester.tap(
        find.byKey(const ValueKey<String>('auto_sub_switch_third-key')),
      );
      await tester.pumpAndSettle();
      expect(rules.loadCalls, greaterThan(before));
      expect(rules.forceRefreshCalls.last, isTrue);
    });

    testWidgets('种子完成时规则目录正在加载：queued reload 合并并最终显示官方规则', (tester) async {
      _tallSurface(tester);
      final gate = Completer<void>();
      var loadIndex = 0;
      final mem = _MemRulesStore();
      final h = sched.Harness(
        storeOverride: mem,
        seedBootstrap: seedtest.syntheticSeedBootstrap(),
      );
      addTearDown(h.dispose);
      final rules = FakeAutoRulesGateway(
        catalog: catalogDto(<RuleAppDto>[_wechatApp()]),
      );
      rules.onLoad = () async {
        final current = loadIndex++;
        if (current == 0) await gate.future;
        final seeded = h.gateway.entries.any(
          (SubscriptionEntry e) => e.valid && e.id == kOfficialPackId,
        );
        return catalogDto(<RuleAppDto>[
          _wechatApp(),
          if (seeded) _officialSubApp(),
        ]);
      };
      await tester.pumpWidget(
        _app(
          AutoRulesPage(
            rulesGateway: rules,
            subscriptionGateway: h.gateway,
            scheduler: h.scheduler,
            initialTab: 0,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      expect(loadIndex, 1);
      expect(h.gateway.importBytes, hasLength(1));
      gate.complete();
      await tester.pumpAndSettle();
      expect(rules.loadCalls, 2);
      expect(find.text('Official Rules App'), findsOneWidget);
    });
  });
}

class _MemRulesStore extends RulesUpdateStateStore {
  _MemRulesStore([RulesUpdateState? initial])
    : disk = (initial ?? RulesUpdateState.defaults()).copy();

  RulesUpdateState disk;

  @override
  Future<String> stateFilePath() async => 'memory://auto-rules-seed-test.json';

  @override
  Future<RulesUpdateLoadResult> load() async =>
      RulesUpdateLoadResult(state: disk.copy());

  @override
  Future<void> save(RulesUpdateState next) async {
    disk = next.copy();
  }
}

class _SourceRulesGateway extends FakeAutoRulesGateway
    implements RuleSourcePreferenceGateway {
  _SourceRulesGateway({
    required super.catalog,
    super.match,
    RuleSourcePreferenceDto? prefs,
    this.setError,
  }) : prefs =
           prefs ??
           const RuleSourcePreferenceDto(
             preferred: <RuleSourcePreferenceItemDto>[],
             warnings: <String>[],
           );

  RuleSourcePreferenceDto prefs;
  Object? setError;
  final List<({String pkgKey, String? packId})> prefCalls =
      <({String pkgKey, String? packId})>[];

  @override
  Future<RuleSourcePreferenceDto> loadSourcePreferences() async => prefs;

  @override
  Future<RuleSourcePreferenceDto> setSourcePreference({
    required String pkgKey,
    String? packId,
  }) async {
    prefCalls.add((pkgKey: pkgKey, packId: packId));
    if (setError != null) throw setError!;
    final map = <String, String>{
      for (final item in prefs.preferred) item.pkgKey: item.packId,
    };
    if (packId == null) {
      map.remove(pkgKey);
    } else {
      map[pkgKey] = packId;
    }
    final keys = map.keys.toList()..sort();
    prefs = RuleSourcePreferenceDto(
      preferred: <RuleSourcePreferenceItemDto>[
        for (final key in keys)
          RuleSourcePreferenceItemDto(pkgKey: key, packId: map[key]!),
      ],
      warnings: prefs.warnings,
    );
    return prefs;
  }
}

/// 写回后按原生目录语义重算 `activeModes`：仅已启用场景的已启用方式计入，全关即空。
class _ActiveModesRulesGateway extends FakeAutoRulesGateway {
  _ActiveModesRulesGateway({required super.catalog, super.match});

  @override
  Future<RuleCatalogDto> writeAppOverride({
    required RuleAppDto app,
    required bool ignoreVersion,
    required Map<String, SceneOverrideValue> scenes,
    String? versionGroup,
  }) async {
    final next = await super.writeAppOverride(
      app: app,
      ignoreVersion: ignoreVersion,
      scenes: scenes,
      versionGroup: versionGroup,
    );
    final rebuilt = <RuleAppDto>[
      for (final a in next.apps)
        if (a.key == app.key)
          RuleAppDto(
            key: a.key,
            packages: a.packages,
            probePackages: a.probePackages,
            overrideKeys: a.overrideKeys,
            watched: a.watched,
            visibleInAppTab: a.visibleInAppTab,
            activeModes: <RuleModeDto>[
              for (final mode in RuleModeDto.values)
                if (a.scenes.any(
                  (RuleSceneDto sc) =>
                      sc.enabled &&
                      sc.modes.any(
                        (RuleModeStateDto m) => m.mode == mode && m.enabled,
                      ),
                ))
                  mode,
            ],
            hasVersionConstraints: a.hasVersionConstraints,
            ignoreVersion: a.ignoreVersion,
            builtin: a.builtin,
            subscriptionId: a.subscriptionId,
            displayName: a.displayName,
            versionGroups: a.versionGroups,
            selectedVersionGroup: a.selectedVersionGroup,
            versionGroupFallback: a.versionGroupFallback,
            scenes: a.scenes,
          )
        else
          a,
    ];
    catalog = catalogDto(rebuilt, warning: next.overrides.warning);
    return catalog;
  }
}
